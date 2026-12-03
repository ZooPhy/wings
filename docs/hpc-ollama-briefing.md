# Generate or retry a WINGS briefing on an HPC system

The optional **Knowledge for action** briefing can be regenerated from an existing
`surveillance_explorer.json`. Keep the completed run directory and launch Ollama
inside a compute allocation on your high-performance computing (HPC) system.
Use a small `/api/chat` request to verify generation after confirming that
`/api/tags` lists the model.

## Check the runtime

Follow your HPC site's instructions for requesting an interactive compute
allocation and loading or installing Ollama. Request memory appropriate for
your model. Use a GPU allocation if CPU warm-up or generation exceeds your
request timeout. On Slurm, `scontrol show job -o "$SLURM_JOB_ID"` shows the
requested and allocated resources. Check Ollama's log for device detection
and layer offload to verify GPU use.

On the allocated node, start the server with a log. If your site uses
environment modules, run `module avail ollama` to find the available module
and load the version your site provides. Keep the server and WINGS client on
the same node for the loopback address in this example.

```bash
ollama_log=$(mktemp "${TMPDIR:-/tmp}/wings-ollama.XXXXXX")
OLLAMA_HOST=127.0.0.1:11436 ollama serve >"$ollama_log" 2>&1 &
```

When `curl -fsS http://127.0.0.1:11436/api/tags` lists the expected model, test
structured generation.

```bash
curl -sS --max-time 180 -w '\nHTTP %{http_code}\n' \
  http://127.0.0.1:11436/api/chat \
  -H 'Content-Type: application/json' \
  --data-binary '{"model":"gpt-oss:20b","stream":false,"think":"low","format":{"type":"object","properties":{"status":{"type":"string"}},"required":["status"]},"messages":[{"role":"user","content":"Return status ok."}]}'
```

A timeout with no response can occur during model warm-up. Check
`tail -n 60 "$ollama_log"` for startup and request details. WINGS also writes a
brief error from a JSON HTTP error response to stderr when Ollama provides one.
Review diagnostic logs before sharing them.

## Retry and rebuild the report

From the WINGS checkout, use your existing Explorer JSON and write a separate
retry file. The timeout below is an example per model request. Adjust it to
your model, hardware and allocation wall time. Replace `gpt-oss:20b` in both
examples if you use a different installed model.

```bash
python -u scripts/generate_public_health_interpretation.py \
  --explorer-json results/run_summary/surveillance_explorer.json \
  --host-map resources/ebird_host_codes_2025.tsv \
  --output results/run_summary/public_health_interpretation.retry.json \
  --enabled true --mode staged --audience wildlife \
  --provider ollama --model gpt-oss:20b \
  --url http://127.0.0.1:11436/api/chat \
  --timeout 2400 --fail-on-error
```

After the command reports `GENERATED`, preserve the earlier interpretation and
copy the accepted retry into the path used by the report.

```bash
cp -p results/run_summary/public_health_interpretation.json \
  results/run_summary/public_health_interpretation.before-retry.json
cp results/run_summary/public_health_interpretation.retry.json \
  results/run_summary/public_health_interpretation.json
```

Activate the Snakemake environment used for the original run. Use the same
configuration and command-line overrides. The example below uses local VADR.

```bash
report_args=(
  wings_report_bundle --configfile config.yaml
  --config run_vadr=true vadr_runtime=local
  --sdm conda --cores 1 --resources kaleido=1 --latency-wait 300
  --allowed-rules normalize_irma_outputs run_summary_html wings_report_bundle
)
snakemake "${report_args[@]}" --dry-run
```

If the preview schedules only `run_summary_html` and `wings_report_bundle`,
run `snakemake "${report_args[@]}"`. Open `results/wings_report_bundle.wings`
and check **Overview → Knowledge for action** and the segment tree count.

Review the briefing before sharing. Describe APHIS overlap using the recorded
state and date window. Establishing an outbreak link requires separate evidence.
