#!/usr/bin/env bash
#
# megahit_checkpoint.sh: run MEGAHIT so that it can resume after the host is lost (e.g. a spot
# reclamation) by keeping its checkpoints in a fixed location outside the task directory.
#
# Usage: megahit_checkpoint.sh <dest-or-empty> <threads> <memory_bytes> -- megahit <args...>
#
#   dest     s3://bucket/prefix (production) or a local directory (tests only). Empty: run the
#            command unchanged, with no checkpointing.
#   threads  CPUs of the current attempt; written into options.json on resume, because
#            `megahit --continue` ignores -t on the command line.
#   memory   memory (bytes) of the current attempt; written into options.json on resume, for the
#            same reason (this is what makes a bigger-memory retry after an OOM actually use it).
#
# Environment:
#   MEGAHIT_CKPT_AWS          AWS CLI executable (default: aws)
#   MEGAHIT_CKPT_INTERVAL     seconds between checks for a new MEGAHIT checkpoint (default: 30)
#   MEGAHIT_CKPT_SETTLE       seconds to wait before re-reading checkpoints.txt (default: 5)
#   MEGAHIT_CKPT_S3_REQUESTS  concurrent S3 requests when no AWS config file exists (default: 32)
#
# How it works:
#   MEGAHIT (1.2.9) appends "N<TAB>done" to megahit_out/checkpoints.txt after each step. A watcher
#   copies the output directory to `dest` whenever that file changes. On start, any state in
#   `dest` is pulled back and MEGAHIT is run with --continue, so it skips the completed steps.
#
#   Each push is a consistent snapshot of "steps <= C done":
#     1. read checkpoints.txt, hardlink-copy megahit_out (instant, survives later deletions),
#        wait a few seconds and re-read checkpoints.txt; if it changed a step boundary raced the snapshot,
#        so discard it and try again on the next tick;
#     2. drop files newer than checkpoints.txt (partial output of the step in progress) and FIFOs;
#     3. add:    upload new/changed files, never checkpoints.txt;
#        commit: upload checkpoints.txt;
#        prune:  delete remote files MEGAHIT has already deleted locally.
#   At every instant `dest` holds a superset of what its checkpoints.txt needs, so losing the host
#   in the middle of a push still leaves a resumable state.
#
#   `dest` also holds a fingerprint of the MEGAHIT command (without -t/-m). Remote state from a
#   different command line (e.g. `-resume` after changing --megahit_options) is discarded rather
#   than resumed.

set -euo pipefail

if [ $# -lt 5 ] || [ "$4" != "--" ]; then
    echo "Usage: $(basename "$0") <dest-or-empty> <threads> <memory_bytes> -- megahit <args...>" >&2
    exit 2
fi

DEST=${1%/}
THREADS=$2
MEMORY=$3
shift 4

# Checkpointing disabled: behave exactly like the plain command.
if [ -z "$DEST" ]; then
    exec "$@"
fi

log() { echo "[megahit_checkpoint] $(date '+%Y-%m-%d %H:%M:%S') $*" >&2; }

# A --tmp-dir outside megahit_out would not be captured by the snapshots.
for a in "$@"; do
    if [[ $a == --tmp-dir* ]]; then
        log "WARNING: --tmp-dir is not supported with checkpointing; running without checkpoints."
        exec "$@"
    fi
done

OUT=megahit_out
SNAP=.ckpt_snap
REF=.ckpt_ref
PUSHED=.ckpt_pushed
STOP=.ckpt_stop
AWS=${MEGAHIT_CKPT_AWS:-aws}
INTERVAL=${MEGAHIT_CKPT_INTERVAL:-30}
SETTLE=${MEGAHIT_CKPT_SETTLE:-5}

# Fingerprint: the MEGAHIT command line without the per-attempt thread and memory values.
fingerprint() {
    local skip=0 a out=()
    for a in "$@"; do
        if [ $skip = 1 ]; then skip=0; continue; fi
        case $a in
            -t|-m|--num-cpu-threads|--memory) skip=1 ;;
            --num-cpu-threads=*|--memory=*) ;;
            *) out+=("$a") ;;
        esac
    done
    printf '%s\n' "${out[*]}"
}
FP=$(fingerprint "$@")

# ---------------------------------------------------------------------------------------------
# Transport: S3 through the AWS CLI, or a local directory (only for tests without S3)
# ---------------------------------------------------------------------------------------------
if [[ $DEST == s3://* ]]; then
    S3_OPTS=(--only-show-errors --no-progress)
    # Large files (reads.lib.bin, graph shards) need parallel multipart uploads. Only tune the CLI
    # when the user has not configured it, so their own settings (region, profiles) always win.
    if [ -z "${AWS_CONFIG_FILE:-}" ] && [ ! -f "${HOME:-/nonexistent}/.aws/config" ]; then
        printf '[default]\ns3 =\n    max_concurrent_requests = %s\n    multipart_chunksize = 64MB\n' \
            "${MEGAHIT_CKPT_S3_REQUESTS:-32}" > .ckpt_aws_config
        export AWS_CONFIG_FILE=$PWD/.ckpt_aws_config
    fi
    remote_has_checkpoint() { "$AWS" s3 ls "$DEST/checkpoints.txt" 2>/dev/null | grep -q ' checkpoints\.txt$'; }
    remote_fingerprint()    { "$AWS" s3 cp "$DEST/.ckpt_fingerprint" - 2>/dev/null || true; }
    remote_wipe()           { "$AWS" s3 rm --recursive "$DEST/" "${S3_OPTS[@]}"; }
    pull()                  { "$AWS" s3 sync "$DEST/" "$OUT/" "${S3_OPTS[@]}"; }
    upload_add()            { "$AWS" s3 sync "$SNAP/" "$DEST/" --exclude checkpoints.txt "${S3_OPTS[@]}"; }
    upload_commit()         { "$AWS" s3 cp "$SNAP/checkpoints.txt" "$DEST/checkpoints.txt" "${S3_OPTS[@]}"; }
    upload_prune()          { "$AWS" s3 sync "$SNAP/" "$DEST/" --delete --exclude checkpoints.txt "${S3_OPTS[@]}"; }
else
    remote_has_checkpoint() { [ -f "$DEST/checkpoints.txt" ]; }
    remote_fingerprint()    { cat "$DEST/.ckpt_fingerprint" 2>/dev/null || true; }
    remote_wipe()           { rm -rf "$DEST"; }
    pull()                  { mkdir -p "$OUT" && cp -a "$DEST/." "$OUT/"; }
    upload_add()            { mkdir -p "$DEST" && (cd "$SNAP" && tar cf - --exclude=./checkpoints.txt .) | (cd "$DEST" && tar xf -); }
    upload_commit()         { cp "$SNAP/checkpoints.txt" "$DEST/.checkpoints.tmp" && mv -f "$DEST/.checkpoints.tmp" "$DEST/checkpoints.txt"; }
    upload_prune()          {
        local f
        (cd "$DEST" && find . -type f ! -path ./checkpoints.txt ! -path ./.checkpoints.tmp) | while IFS= read -r f; do
            [ -e "$SNAP/$f" ] || rm -f "$DEST/$f"
        done
        find "$DEST" -mindepth 1 -type d -empty -delete
    }
fi

# ---------------------------------------------------------------------------------------------
# push <live|failed|finished>
#   live:     MEGAHIT is running; guard against racing a step boundary.
#   failed:   MEGAHIT exited non-zero; keep the remote superset (no prune).
#   finished: MEGAHIT succeeded; tmp/ is gone and `done` exists, upload everything and prune.
# Called from `if`, where `set -e` does not apply, so every step checks its own status.
# ---------------------------------------------------------------------------------------------
push() {
    local mode=$1 c1 c2 f
    [ -f "$OUT/checkpoints.txt" ] || return 0
    rm -rf "$SNAP"

    c1=$(cat "$OUT/checkpoints.txt") || return 1
    touch -r "$OUT/checkpoints.txt" "$REF" || return 1
    if ! cp -al "$OUT" "$SNAP" 2>/dev/null; then
        rm -rf "$SNAP"; log "snapshot failed (files changed while copying), retrying later"; return 1
    fi
    if [ "$mode" = live ]; then
        sleep "$SETTLE"
        c2=$(cat "$OUT/checkpoints.txt") || return 1
        if [ "$c1" != "$c2" ]; then
            rm -rf "$SNAP"; log "checkpoint changed during snapshot, retrying later"; return 1
        fi
    fi

    # Keep only what "steps <= C done" needs.
    if [ "$mode" != finished ]; then
        find "$SNAP" -type f -newer "$REF" ! -name '*.log' ! -name log ! -name options.json -delete || return 1
    fi
    find "$SNAP" -type p -delete || return 1

    # Replace hardlinks to files MEGAHIT keeps appending to with real copies.
    rm -f "$SNAP/checkpoints.txt" "$SNAP/.ckpt_fingerprint"
    printf '%s\n' "$c1" > "$SNAP/checkpoints.txt" || return 1
    printf '%s\n' "$FP" > "$SNAP/.ckpt_fingerprint" || return 1
    for f in "$OUT"/*.log "$OUT"/log; do
        [ -f "$f" ] || continue
        rm -f "$SNAP/${f##*/}" && cp "$f" "$SNAP/${f##*/}" || return 1
    done

    local t0=$SECONDS
    if ! upload_add || ! upload_commit; then
        rm -rf "$SNAP"; log "WARNING: upload to $DEST failed, retrying later"; return 1
    fi
    if [ "$mode" != failed ] && ! upload_prune; then
        log "WARNING: pruning $DEST failed (harmless, retried on the next push)"
    fi
    printf '%s' "$c1" > "$PUSHED"
    rm -rf "$SNAP"
    log "pushed checkpoint $(tail -n1 <<< "$c1" | cut -f1) to $DEST in $((SECONDS - t0)) s"
}

watch() {
    local i
    while [ ! -e "$STOP" ]; do
        for ((i = 0; i < INTERVAL; i++)); do
            [ -e "$STOP" ] && return 0
            sleep 1
        done
        [ -f "$OUT/checkpoints.txt" ] || continue
        if [ "$(cat "$OUT/checkpoints.txt")" != "$(cat "$PUSHED" 2>/dev/null || true)" ]; then
            push live || true
        fi
    done
}

patch_options() {
    # Rewrite the restored options for this attempt:
    #  - num_cpu_threads/memory: `megahit --continue` ignores -t/-m on the command line;
    #  - absolute paths of the previous task directory (out_dir, temp_dir, reads) -> this one,
    #    also inside tmp/reads.lib, which the library-building step reads.
    python3 - "$OUT" "$THREADS" "$MEMORY" <<'PY'
import json, os, sys
out, threads, memory = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
path = os.path.join(out, "options.json")
with open(path) as f:
    opts = json.load(f)
old, new = os.path.dirname(opts["out_dir"].rstrip("/")), os.getcwd()
def fix(v):
    if isinstance(v, str) and (v == old or v.startswith(old + "/")):
        return new + v[len(old):]
    return [fix(x) for x in v] if isinstance(v, list) else v
opts = {k: fix(v) for k, v in opts.items()}
if threads > 0:
    opts["num_cpu_threads"] = threads
if memory > 0:
    opts["memory"] = memory
with open(path, "w") as f:
    json.dump(opts, f)
lib = os.path.join(out, "tmp", "reads.lib")
if old != new and os.path.exists(lib):
    with open(lib) as f:
        text = f.read()
    with open(lib, "w") as f:
        f.write(text.replace(old + "/", new + "/"))
print(f"options.json: threads={opts['num_cpu_threads']} memory={opts['memory']} paths {old} -> {new}", file=sys.stderr)
PY
}

# ---------------------------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------------------------
rm -f "$STOP" "$PUSHED"
cmd=("$@")

if remote_has_checkpoint; then
    if [ "$(remote_fingerprint)" != "$FP" ]; then
        log "state in $DEST was made by a different MEGAHIT command line; discarding it"
        remote_wipe
    else
        log "resuming from $DEST"
        ok=0
        for attempt in 1 2 3; do
            if pull; then ok=1; break; fi
            log "WARNING: pull attempt $attempt failed"
            rm -rf "$OUT"
            sleep $((attempt * 10))
        done
        [ $ok = 1 ] || { log "ERROR: could not pull checkpoint state from $DEST"; exit 1; }

        if [ -e "$OUT/done" ]; then
            log "MEGAHIT already finished in an earlier attempt"
            exit 0
        fi
        patch_options
        cat "$OUT/checkpoints.txt" > "$PUSHED"
        cmd=("$1" --continue -o "$OUT")
    fi
else
    # Leftovers from a push that never committed its first checkpoint: start clean.
    remote_wipe
fi

watch &
WATCHER=$!
trap 'touch "$STOP"' EXIT

status=0
"${cmd[@]}" || status=$?

touch "$STOP"
wait "$WATCHER" || true

if [ $status = 0 ] && [ -e "$OUT/done" ]; then
    push finished || log "WARNING: final push failed"
else
    # After a failure (e.g. exit 250, out of memory) save the latest completed step, so the retry
    # with more memory resumes instead of starting over.
    push failed || log "WARNING: final push failed"
fi

exit $status
