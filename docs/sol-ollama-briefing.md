# Generate or retry a WINGS briefing on Sol

The optional **Knowledge for action** briefing can be regenerated from an existing
`surveillance_explorer.json`. Keep the completed run directory and launch Ollama
inside a Sol compute allocation. A model listed by `/api/tags` is installed.
Use a small `/api/chat` request to verify that it can generate a response.

## Check the runtime

On Sol, use a GPU allocation when CPU warm-up exceeds the request timeout.
An interactive ARM job with a GH200 and Ollama 0.40.13 served
`gpt-oss:20b` successfully during validation. Confirm the allocation with
`scontrol show job -o "$SLURM_JOB_ID"`. Check Ollama's startup log for the
device and any layer offload if you need to verify actual GPU use.

On the allocated node, start a server with a log. Keep the server and WINGS
client on the same node.

```bash
module load ollama/0.40.13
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
retry file. The timeout below is per model request and was used on Sol to allow
time for the larger assessment and review prompts.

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
