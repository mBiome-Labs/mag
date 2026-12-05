/*
 * Bowtie2 for read removal (PhiX and host)
 *
 * The bowtie2 Perl wrapper's --un-conc-gz/--al-conc-gz options funnel every kept read through a
 * single-threaded Perl loop and a single-threaded `gzip`, which leaves the aligner threads idle.
 * Instead, bowtie2 writes SAM to stdout, `samtools fastq` selects the reads to keep, and `pigz`
 * compresses each mate in parallel:
 *
 *   bowtie2 (-p N) -> SAM -> samtools fastq -F 0x902 -> FIFO -> pigz -> _1.fastq.gz
 *                                                    -> FIFO -> pigz -> _2.fastq.gz
 *
 * bowtie2 sets flag 0x2 exactly when a pair aligns concordantly, so `-F 0x902` keeps the same reads
 * as `--un-conc`: pairs that did not align concordantly, including pairs where only one mate aligned.
 */
process BOWTIE2_REMOVAL_ALIGN {
    tag "$meta.id"

    conda "${moduleDir}/environment.yml"
    container "${ workflow.containerEngine in ['singularity', 'apptainer'] && !task.ext.singularity_pull_docker_container ?
        'https://community-cr-prod.seqera.io/docker/registry/v2/blobs/sha256/70/7093a62c894ad3337cabda5efadce78a3ecdb5ba34cf8646743c6d43d8c4b77d/data' :
        'community.wave.seqera.io/library/bowtie2_htslib_samtools_pigz:e1c7af09e1513a6c' }"

    input:
    tuple val(meta), path(reads)
    path  index

    output:
    tuple val(meta), path("*.unmapped*.fastq.gz") , emit: reads
    path  "*.mapped*.read_ids.txt", optional:true , emit: read_ids
    tuple val(meta), path("*.bowtie2.log")        , emit: log
    path "versions.yml"                           , emit: versions

    script:
    def args      = task.ext.args  ?: ''      // bowtie2 options
    def args2     = task.ext.args2 ?: ''      // pipeline flags (--host_removal_save_ids)
    def args3     = task.ext.args3 ?: ''      // pigz options, e.g. '-1' for faster, larger intermediates
    def prefix    = task.ext.prefix ?: "${meta.id}"
    def save_ids  = args2.contains('--host_removal_save_ids')
    // Two pigz processes (one per mate) share the CPUs. Against PhiX the aligner threads are mostly
    // idle, so the small oversubscription is deliberate.
    def pigz_cpus = meta.single_end ? task.cpus : Math.max(1, task.cpus.intdiv(2))

    // Read IDs of the removed reads, taken from the same SAM stream through a third FIFO.
    // Mates share a name, so one sorted, de-duplicated list covers both.
    def ids_filter = meta.single_end ? '-F 0x904' : '-f 2 -F 0x900'
    def ids_setup  = save_ids ? """
    mkfifo ids.fifo
    ( samtools view ${ids_filter} ids.fifo | cut -f1 | LC_ALL=C sort -u -T . > ${prefix}.mapped.read_ids.txt ) &
    PIDS="\$PIDS \$!"
    """ : ''
    def ids_tee    = save_ids ? '| tee ids.fifo' : ''

    def bowtie2_input = meta.single_end ? "-U \"${reads}\"" : "-1 \"${reads[0]}\" -2 \"${reads[1]}\""
    def keep_reads    = meta.single_end ?
        "| samtools fastq -n -f 4 -F 0x900 - | pigz -p ${pigz_cpus} --no-name ${args3} > ${prefix}.unmapped.fastq.gz" :
        "| samtools fastq -n -F 0x902 -1 r1.fifo -2 r2.fifo -0 /dev/null -s /dev/null -"
    def mate_setup    = meta.single_end ? '' : """
    mkfifo r1.fifo r2.fifo
    pigz -p ${pigz_cpus} --no-name ${args3} < r1.fifo > ${prefix}.unmapped_1.fastq.gz &
    PIDS="\$PIDS \$!"
    pigz -p ${pigz_cpus} --no-name ${args3} < r2.fifo > ${prefix}.unmapped_2.fastq.gz &
    PIDS="\$PIDS \$!"
    """
    """
    INDEX=`find -L ./ -name "*.rev.1.bt2" | sed "s/\\.rev.1.bt2\$//"`
    [ -z "\$INDEX" ] && INDEX=`find -L ./ -name "*.rev.1.bt2l" | sed "s/\\.rev.1.bt2l\$//"`
    [ -z "\$INDEX" ] && echo "Bowtie2 index files not found" 1>&2 && exit 1

    # Background FIFO readers. If the pipeline below fails before opening a FIFO, its reader would
    # block forever on open(), so kill any that are still running when the script exits.
    PIDS=""
    trap 'for p in \$PIDS; do kill \$p 2>/dev/null || true; done' EXIT
    ${mate_setup}
    ${ids_setup}

    bowtie2 \\
        -p ${task.cpus} \\
        -x "\$INDEX" \\
        ${bowtie2_input} \\
        ${args} \\
        2> ${prefix}.bowtie2.log \\
        ${ids_tee} \\
        ${keep_reads}

    for p in \$PIDS; do wait \$p; done
    trap - EXIT
    rm -f *.fifo

    cat <<-END_VERSIONS > versions.yml
    "${task.process}":
        bowtie2: \$(echo \$(bowtie2 --version 2>&1) | sed 's/^.*bowtie2-align-s version //; s/ .*\$//')
        samtools: \$(echo \$(samtools --version 2>&1) | sed 's/^.*samtools //; s/Using.*\$//')
        pigz: \$( pigz --version 2>&1 | sed 's/pigz //g' )
    END_VERSIONS
    """

    stub:
    def args2  = task.ext.args2 ?: ''
    def prefix = task.ext.prefix ?: "${meta.id}"
    def outputs = meta.single_end ? "${prefix}.unmapped.fastq.gz" : "${prefix}.unmapped_1.fastq.gz ${prefix}.unmapped_2.fastq.gz"
    """
    for f in ${outputs}; do echo "" | gzip > \$f; done
    touch ${prefix}.bowtie2.log
    ${args2.contains('--host_removal_save_ids') ? "touch ${prefix}.mapped.read_ids.txt" : ''}

    cat <<-END_VERSIONS > versions.yml
    "${task.process}":
        bowtie2: \$(echo \$(bowtie2 --version 2>&1) | sed 's/^.*bowtie2-align-s version //; s/ .*\$//')
        samtools: \$(echo \$(samtools --version 2>&1) | sed 's/^.*samtools //; s/Using.*\$//')
        pigz: \$( pigz --version 2>&1 | sed 's/pigz //g' )
    END_VERSIONS
    """
}
