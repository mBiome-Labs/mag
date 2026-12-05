process BOWTIE2_REMOVAL_BUILD {
    tag "${fasta}"

    conda "${moduleDir}/environment.yml"
    container "${workflow.containerEngine in ['singularity', 'apptainer'] && !task.ext.singularity_pull_docker_container
        ? 'https://community-cr-prod.seqera.io/docker/registry/v2/blobs/sha256/70/7093a62c894ad3337cabda5efadce78a3ecdb5ba34cf8646743c6d43d8c4b77d/data'
        : 'community.wave.seqera.io/library/bowtie2_htslib_samtools_pigz:e1c7af09e1513a6c'}"

    input:
    path fasta

    output:
    path "*.{bt2,bt2l}", emit: index
    path "versions.yml", emit: versions

    script:
    """
    mkdir bowtie
    bowtie2-build --threads ${task.cpus} ${fasta} ${fasta.simpleName}

    cat <<-END_VERSIONS > versions.yml
    "${task.process}":
        bowtie2: \$(echo \$(bowtie2 --version 2>&1) | sed 's/^.*bowtie2-align-s version //; s/ .*\$//')
    END_VERSIONS
    """
}
