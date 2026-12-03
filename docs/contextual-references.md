# Contextual references in WINGS

WINGS can select public references for the Surveillance Explorer using the country,
state when available, and collection date in your sample metadata. Add this opt-in block to your local `config.yaml`.

```yaml
public_references:
  enabled: true
  build_contextual: true
  source: ncbi
```

Each
sample needs a country and a collection date in `YYYY-MM-DD` format.

Export your NCBI contact email as `NCBI_EMAIL` in the environment running
Snakemake. On an HPC system that uses Slurm, pass it to your WINGS job
with `sbatch --export=NCBI_EMAIL run_snakemake.job`, substituting your local
job script name as needed. If you use an NCBI API key, also pass
`NCBI_API_KEY` in the export list. The job needs network access for a new
reference snapshot.

By default, eligible references come from the same country and fall within the
window from 365 days before to 30 days after a sample's collection date. Set
`public_references.lookback_days` and `public_references.lookahead_days` to
change the window. Within the applicable selection tiers, the selector uses state
and date proximity alongside the recorded genotype and segment assignments.

WINGS reuses the reference snapshot from the configured cache. The default cache
is `$XDG_CACHE_HOME/wings/public-references`, with `~/.cache` used when
`XDG_CACHE_HOME` is unset. Change `public_references.snapshot` to refresh the
snapshot. For the default results directory, look for `acquisition.json` and
`selection_audit.tsv` under `results/run_summary/public_references/acquired/`.

If a segment tree is skipped, the finalization summary and provenance record
that status. The Explorer displays the segment trees that were produced.
