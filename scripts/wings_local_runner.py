#!/usr/bin/env python3
from __future__ import annotations

import argparse
import csv
import hashlib
from http.client import HTTPConnection, HTTPException
import json
import os
import platform
import sys
import re
import importlib.util
from types import SimpleNamespace
import shutil
import subprocess
import tempfile
import threading
import time
import uuid
import webbrowser
from datetime import datetime, timezone
from functools import lru_cache
from http import HTTPStatus
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlparse

# Context helpers live beside this launcher (also supports import-by-path tests).
sys.path.insert(0, str(Path(__file__).resolve().parent))
import context_setup
import context_runner
from wings_credentials import runtime_environment
import wings_ollama
import wings_memory

try:
    import yaml
except ImportError as error:  # pragma: no cover
    raise SystemExit("PyYAML is required. Run this inside the WINGS Snakemake environment.") from error

REPO_ROOT = Path(__file__).resolve().parents[1]
RUNS_ROOT = Path(os.environ.get("WINGS_RUNS_DIR", "~/.wings/runs")).expanduser().resolve()
RUN_ID_RE = re.compile(r"^[A-Za-z0-9._-]+$")
PROCESSES: dict[str, subprocess.Popen[str]] = {}
LOCK = threading.RLock()
# Bind known run IDs to their original storage for this server session.
RUN_LOCATIONS: dict[str, Path] = {}
STORAGE_REVISION = uuid.uuid4().hex
CURRENT_CACHE_DIR: str | None = None

STAGE_ORDER = [
    "inputs", "read_qc", "assembly", "polishing", "characterization", "phylogeny", "surveillance", "reporting"
]
RULE_STAGE = {
    "validate_metadata": "inputs",
    "porechop": "read_qc", "fastplong": "read_qc", "nanoplot": "read_qc",
    "irma": "assembly", "normalize_irma_outputs": "assembly", "check_coverage": "assembly", "coverage_table": "assembly", "concat_consensus": "assembly",
    "medaka_inference": "polishing", "medaka_consensus": "polishing", "medaka_vcf": "polishing",
    "summarize_blast": "characterization", "vadr_annotate": "characterization", "summarize_vadr": "characterization", "genoflu": "characterization", "detect_h5_with_na": "characterization",
    "phylogeny_align": "phylogeny", "phylogeny_segment_input": "phylogeny", "phylogeny_tree": "phylogeny",
    "surveillance_explorer_data": "surveillance", "genomic_ecological_concordance": "surveillance", "attach_genomic_ecological_concordance": "surveillance",
    "sample_summary": "reporting", "sample_summary_html": "reporting", "run_summary_html": "reporting", "archive_interpretation_outputs": "reporting",
    "effective_run_config": "inputs", "sample_metadata": "inputs",
    "seqtk_rename": "read_qc", "resolve_medaka_model": "read_qc",
    "prepare_vadr_input": "characterization",
    "contextual_phylogeny_inputs": "phylogeny", "contextual_phylogeny_align": "phylogeny",
    "contextual_phylogeny_tree": "phylogeny", "phylogeny_complete": "phylogeny",
    "phylogeny_ready_segments": "phylogeny", "select_contextual_references": "phylogeny",
    "finalize_contextual_references": "phylogeny",
    "phylodynamic_reference_snapshot": "phylogeny", "phylodynamic_reference_selection": "phylogeny",
    "phylodynamic_replicate": "phylogeny", "phylodynamic_sensitivity": "phylogeny",
    "phylogeography_results_preflight": "reporting", "phylogeography_results_fast": "reporting",
    "phylogeography_results": "reporting",
    "bayesian_dating_preflight": "phylogeny", "bayesian_dating_chain": "phylogeny",
    "bayesian_dating_summary": "phylogeny", "posterior_phylogeography_preflight": "phylogeny",
    "posterior_phylogeography_gate": "phylogeny", "posterior_phylogeography_map": "phylogeny",
    "posterior_phylogeography_publish": "reporting",
    "ebirdst_phenology": "surveillance", "metadata_ecological_context": "surveillance",
    "run_provenance": "reporting", "archive_replay_inputs": "reporting",
    "select_historical_baseline": "reporting", "historical_stability": "reporting",
    "wings_report_bundle": "reporting",
}
RULE_RE = re.compile(
    r"^(?:\[[^\n]+\]\s*)?\s*(?:(?:local)?rule|(?:local)?checkpoint)\s+([A-Za-z0-9_]+):\s*$",
    re.MULTILINE,
)
MILESTONE_RE = re.compile(r"^\[(\d{4}-\d{2}-\d{2}\s+\d{1,2}:\d{2}:\d{2})\]\s+(.+)$")
PROGRESS_LOG_BYTES = 128 * 1024
PROGRESS_MILESTONES = 20
STATUS_LOG_CACHE = {}
STATUS_LOG_LOCK = threading.Lock()


def log_milestones(text: str) -> list[dict]:
    """Read recorded milestones; gaps are wall time, not per-task CPU time."""
    milestones = []
    previous = None
    for line in text.splitlines():
        match = MILESTONE_RE.fullmatch(line.strip())
        if not match:
            continue
        stamp, message = match.groups()
        try:
            # IRMA uses space-padded hours before 10:00. Normalize whitespace
            # before parsing, including nonbreaking spaces in copied logs.
            current = datetime.strptime(" ".join(stamp.split()), "%Y-%m-%d %H:%M:%S")
        except ValueError:
            continue
        gap = (current - previous).total_seconds() if previous is not None else None
        milestones.append({
            "timestamp": current.strftime("%Y-%m-%d %H:%M:%S"),
            "message": message,
            "seconds_since_previous": gap if gap is not None and gap >= 0 else None,
        })
        previous = current
    return milestones


def irma_log_progress(directory: Path) -> list[dict]:
    """Report bounded log tails without invoking tools or modifying run outputs."""
    progress = []
    root = directory.resolve()
    for path in sorted((directory / "results").glob("*/irma/irma.log")):
        sample_id = path.parent.parent.name
        try:
            # A result-directory symlink must not expose files outside this run.
            path = path.resolve()
            path.relative_to(root)
            with path.open("rb") as handle:
                stat = os.fstat(handle.fileno())
                offset = max(0, stat.st_size - PROGRESS_LOG_BYTES)
                handle.seek(offset)
                raw = handle.read(PROGRESS_LOG_BYTES)
            if offset:
                raw = raw.partition(b"\n")[2]
            # A writer may still be emitting the last line.
            if raw and not raw.endswith(b"\n"):
                raw = raw.rpartition(b"\n")[0]
            milestones = log_milestones(raw.decode("utf-8", errors="replace"))
            progress.append({
                "sample_id": sample_id,
                "last_modified": datetime.fromtimestamp(stat.st_mtime, timezone.utc).isoformat(),
                "log_size_bytes": stat.st_size,
                "recent_milestones": milestones[-PROGRESS_MILESTONES:],
                "earlier_milestones_omitted": bool(offset) or len(milestones) > PROGRESS_MILESTONES,
            })
        except (OSError, ValueError):
            continue
    return progress


def utc_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def atomic_json(path: Path, payload: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_name(f".{path.name}.tmp-{os.getpid()}")
    temp.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    temp.replace(path)


def run_dir(run_id: str) -> Path:
    if not RUN_ID_RE.fullmatch(run_id):
        raise ValueError("Invalid run ID")
    with LOCK:
        root = RUN_LOCATIONS.get(run_id, RUNS_ROOT)
        path = (root / run_id).resolve()
        path.relative_to(root)
        if path.is_dir():
            RUN_LOCATIONS.setdefault(run_id, root)
    return path


def state_path(run_id: str) -> Path:
    return run_dir(run_id) / "state.json"


def bundle_path(run_id: str) -> Path:
    directory = run_dir(run_id)
    path = (directory / "results" / "wings_report_bundle.wings").resolve()
    path.relative_to(directory)
    return path


def read_state(run_id: str) -> dict:
    return json.loads(state_path(run_id).read_text(encoding="utf-8"))


def write_state(run_id: str, state: dict) -> None:
    atomic_json(state_path(run_id), state)


def strip_fastq(name: str) -> tuple[str, str]:
    lower = name.lower()
    for suffix in (".fastq.gz", ".fq.gz", ".fastq", ".fq"):
        if lower.endswith(suffix):
            return name[: -len(suffix)], name[-len(suffix):]
    raise ValueError(f"Unsupported FASTQ filename: {name}")


def metadata_ids(path: Path) -> list[str]:
    with path.open(newline="", encoding="utf-8") as handle:
        reader = csv.DictReader(handle, delimiter="\t")
        if not reader.fieldnames or "sample_id" not in reader.fieldnames:
            raise ValueError("Metadata must contain a sample_id column")
        values = [str(row.get("sample_id", "")).strip() for row in reader]
    values = [value for value in values if value]
    if not values:
        raise ValueError("Metadata contains no sample_id values")
    if len(values) != len(set(values)):
        raise ValueError("Metadata contains duplicate sample_id values")
    return values



def validate_setup_metadata(payload: dict) -> dict:
    """Run the production validator in temporary files; never create a run."""
    if not isinstance(payload, dict) or not isinstance(payload.get('metadata'), str):
        raise ValueError('Provide metadata TSV text.')
    text = payload['metadata']
    if len(text.encode('utf-8')) > 10 * 1024 * 1024:
        raise ValueError('Metadata exceeds the 10 MB setup validation limit.')
    samples = payload.get('sample_ids', [])
    if not isinstance(samples, list) or len(samples) > 10000 or any(
        not isinstance(v, str) or not v or ',' in v or '\n' in v or '\r' in v for v in samples
    ):
        raise ValueError('Provide valid FASTQ sample IDs.')
    if len(set(samples)) != len(samples):
        return {'ok': False, 'errors': ['FASTQ filenames produce duplicate sample IDs.'], 'warnings': []}
    with tempfile.TemporaryDirectory(prefix='wings-metadata-check-') as temporary:
        root = Path(temporary)
        source, validated, report = root/'metadata.tsv', root/'validated.tsv', root/'validation.tsv'
        source.write_text(text, encoding='utf-8')
        if not samples:
            try:
                with source.open(encoding='utf-8-sig', newline='') as handle:
                    samples = sorted(set((row.get('sample_id') or '').strip() for row in csv.DictReader(handle, delimiter='\t')) - {''})
            except csv.Error as exc:
                raise ValueError('Cannot parse metadata TSV: ' + str(exc)) from None
        if any(',' in sample for sample in samples):
            return {'ok': False, 'errors': ['Sample IDs cannot contain commas.'], 'warnings': []}
        runtime = SimpleNamespace(input=SimpleNamespace(metadata=str(source)),
            output=SimpleNamespace(validated=str(validated), report=str(report)),
            params=SimpleNamespace(samples=','.join(samples), require_all_samples='true'))
        errors, warnings = [], []
        try:
            spec = importlib.util.spec_from_file_location('wings_setup_validation', REPO_ROOT/'scripts/validate_metadata.py')
            validator = importlib.util.module_from_spec(spec)
            validator.snakemake = runtime
            spec.loader.exec_module(validator)
            validator.main()
        except (ValueError, csv.Error) as exc:
            if not report.exists():
                errors.append(str(exc).replace(str(source), 'metadata.tsv'))
        if report.exists():
            for line in report.read_text().splitlines():
                kind, _, message = line.partition('\t')
                if kind == 'ERROR': errors.append(message)
                elif kind == 'WARNING': warnings.append(message)
        if not samples and not errors:
            errors.append('Metadata contains no sample_id values.')
        return {'ok': not errors, 'errors': errors, 'warnings': warnings, 'sample_count': len(samples)}


BRIEFING_URL = "http://127.0.0.1:11434/api/chat"


def briefing_options(options: dict) -> dict:
    """Translate browser controls into the existing interpretation configuration."""
    enabled = options.get("briefing", False)
    if not isinstance(enabled, bool):
        raise ValueError("Briefing selection must be true or false")
    if not enabled:
        return {"enabled": False}
    ollama = wings_ollama.settings()
    model = str(options.get("briefing_model", ollama["model"])).strip()
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._:/-]{0,199}", model):
        raise ValueError("Enter a valid local Ollama model name")
    audience = options.get("briefing_audience", "wildlife")
    if audience not in {"wildlife", "animal_health", "public_health"}:
        raise ValueError("Choose a valid briefing audience")
    return {"enabled": True, "provider": "ollama", "mode": "staged",
            "model": model, "audience": audience, "url": ollama["url"],
            "timeout_seconds": 180, "allow_remote": False}


def check_briefing_model(model: str, url: str | None = None) -> dict:
    """Check the same endpoint used by a briefing, without downloading a model."""
    if url is None:
        url = wings_ollama.settings()["url"]
    return wings_ollama.check_model(model, url, connection_factory=HTTPConnection)


def require_briefing_model(config: dict) -> None:
    interpretation = config.get("public_health_interpretation") or {}
    if interpretation.get("enabled") is not True:
        return
    result = check_briefing_model(interpretation.get("model", ""), interpretation.get("url"))
    if not result["ready"]:
        raise ValueError(result["detail"])


def build_config(run_id: str) -> tuple[Path, int]:
    directory = run_dir(run_id)
    state = read_state(run_id)
    reads_dir = directory / "inputs" / "reads"
    metadata = directory / "inputs" / "metadata.tsv"
    reads = sorted(path for path in reads_dir.iterdir() if path.is_file())
    if not reads:
        raise ValueError("No FASTQ files were provided")
    samples_and_ext = [strip_fastq(path.name) for path in reads]
    extensions = {ext.lower() for _, ext in samples_and_ext}
    if len(extensions) != 1:
        raise ValueError("All FASTQ files must use the same extension")
    sample_ids = [sample for sample, _ in samples_and_ext]
    if len(sample_ids) != len(set(sample_ids)):
        raise ValueError("FASTQ filenames produce duplicate sample IDs")
    metadata_sample_ids = metadata_ids(metadata)
    if set(sample_ids) != set(metadata_sample_ids):
        missing_metadata = sorted(set(sample_ids) - set(metadata_sample_ids))
        missing_reads = sorted(set(metadata_sample_ids) - set(sample_ids))
        details = []
        if missing_metadata:
            details.append(f"missing metadata: {', '.join(missing_metadata[:8])}")
        if missing_reads:
            details.append(f"missing reads: {', '.join(missing_reads[:8])}")
        raise ValueError("Sample mismatch (" + "; ".join(details) + ")")

    validation = validate_setup_metadata({'metadata': metadata.read_text(encoding='utf-8-sig'), 'sample_ids': sample_ids})
    if not validation['ok']:
        raise ValueError('Metadata validation failed:\n' + '\n'.join(validation['errors']))

    example = REPO_ROOT / "config" / "config.example.yaml"
    config = yaml.safe_load(example.read_text(encoding="utf-8")) or {}
    # Snakemake's --cores is only a ceiling; Porechop needs its own allocation.
    # Budget for concurrent samples while preserving an explicit local override.
    cores, jobs = execution_limits(state)
    config["porechop_threads"] = max(1, cores // min(jobs, len(sample_ids)))
    # Share the opt-in Porechop backend with terminal runs without copying other settings.
    local_config_path = REPO_ROOT / "config.yaml"
    if local_config_path.is_file():
        local_config = yaml.safe_load(local_config_path.read_text(encoding="utf-8")) or {}
        if not isinstance(local_config, dict):
            raise ValueError("Local config.yaml must contain a YAML mapping")
        for key in ("porechop_counter_build", "porechop_threads", "porechop_adapter_search_threads"):
            if key in local_config:
                config[key] = local_config[key]
    results = directory / "results"
    config["reads_dir"] = str(reads_dir)
    config["reads_pattern"] = "{sample}" + next(iter(extensions))
    config["results_dir"] = str(results)
    config["metadata_file"] = str(metadata)
    config["phylogeny_dir"] = str(results / "phylogeny")
    options = state.get("options") or {}
    config["run_genoflu"] = bool(options.get("genoflu", True))
    config["run_vadr"] = bool(options.get("vadr", True))
    config["run_surveillance_explorer"] = bool(options.get("explorer", True))
    interpretation = dict(config.get("public_health_interpretation") or {})
    interpretation.update(briefing_options(options))
    config["public_health_interpretation"] = interpretation
    if interpretation["enabled"]:
        config["run_surveillance_explorer"] = True
    phylogeny = dict(config.get("phylogeny") or {})
    phylogeny["enabled"] = bool(options.get("phylogeny", False))
    config["phylogeny"] = phylogeny
    from phylodynamics_job_options import apply_options as apply_phylodynamics_options
    apply_phylodynamics_options(config, options, REPO_ROOT)
    if options.get("context_setup"):
        context_setup.configure(config, directory / "context", metadata)

    config_path = directory / "execution_config.yaml"
    config_path.write_text(yaml.safe_dump(config, sort_keys=False), encoding="utf-8")
    return config_path, len(sample_ids)


def execution_limits(payload: dict) -> tuple[int, int]:
    """Keep CPU capacity separate from the number of simultaneous tasks."""
    cores = max(1, min(64, int(payload.get("cores", 1))))
    jobs = max(1, min(64, int(payload.get("max_parallel_jobs", 1))))
    return cores, jobs



def check_docker(config: dict | None = None, run_vadr: bool | None = None) -> dict:
    """Match workflow runtime selection and probe the engine only when required."""
    if config is None:
        config = yaml.safe_load((REPO_ROOT / 'config/config.example.yaml').read_text(encoding='utf-8')) or {}
    if not isinstance(config, dict):
        raise ValueError('Workflow configuration must be a mapping')
    if run_vadr is not None and type(run_vadr) is not bool:
        raise ValueError('VADR selection must be true or false')
    runtimes = {}
    missing = []
    for label, key, choices in [('IRMA', 'irma_runtime', [('apptainer','apptainer'),('singularity','singularity'),('docker','docker'),('local','IRMA')]),
                                 ('VADR', 'vadr_runtime', [('local','v-annotate.pl'),('docker','docker'),('apptainer','apptainer'),('singularity','singularity')])]:
        if label == 'VADR' and not (run_vadr if run_vadr is not None else config.get('run_vadr', True)):
            continue
        selected = str(config.get(key, 'auto')).lower()
        if selected not in {'auto','local','docker','apptainer','singularity'}:
            raise ValueError('Unsupported '+key)
        if selected == 'auto':
            selected = next((runtime for runtime, executable in choices if shutil.which(executable)), 'unavailable')
        executable = dict(choices).get(selected)
        runtimes[label] = selected
        if not executable or not shutil.which(executable):
            missing.append(label+' ('+selected+')')
    required = [name for name, runtime in runtimes.items() if runtime == 'docker']
    result = {'required': bool(required), 'required_by': required, 'runtimes': runtimes, 'checked_at': utc_now()}
    if missing:
        return {**result, 'ready': False, 'status': 'missing_runtime',
                'message': 'Runtime not found for '+', '.join(missing)+'. Install the configured runtime and restart the runner if PATH changed.'}
    if not required:
        return {**result, 'ready': True, 'status': 'not_required',
                'message': 'Docker is not required: '+', '.join(name+' uses '+runtime for name,runtime in runtimes.items())+'.'}
    try:
        probe = subprocess.run([shutil.which('docker'), 'info', '--format', '{{.ServerVersion}}'],
                               capture_output=True, text=True, timeout=8)
    except subprocess.TimeoutExpired:
        return {**result, 'ready': False, 'status': 'timeout', 'message': 'Docker did not respond. Start Docker Desktop or the Docker service, wait until ready, then check again.'}
    except OSError:
        return {**result, 'ready': False, 'status': 'unavailable', 'message': 'Docker could not be started from the runner environment. Check Docker installation and access.'}
    if probe.returncode:
        return {**result, 'ready': False, 'status': 'engine_unavailable',
                'message': 'Docker engine is unavailable to WINGS. Start Docker Desktop or the Docker service and check access, then check again.'}
    return {**result, 'ready': True, 'status': 'ready',
            'message': 'Docker engine is responding. Required by '+', '.join(required)+'.'}


def require_docker(config: dict) -> None:
    result = check_docker(config)
    if not result['ready']:
        raise ValueError(result['message'])


def runtime_preflight() -> str:
    """Validate the actual executables before creating workflow environments."""
    machine = platform.machine().lower()
    if platform.system() == "Darwin" and machine == "x86_64":
        probe = subprocess.run(["/usr/sbin/sysctl", "-n", "hw.optional.arm64"],
                               capture_output=True, text=True, timeout=10)
        if probe.stdout.strip() == "1":
            raise ValueError("Apple Silicon is running Intel Python. Start WINGS from a native ARM64 environment; see docs/native-runner.md.")
    executable = shutil.which("snakemake")
    if not executable:
        raise ValueError("snakemake was not found in PATH")
    if Path(executable).resolve().parent != Path(sys.executable).resolve().parent:
        raise ValueError("Runner Python and Snakemake come from different environments. Use scripts/start_wings.sh; see docs/native-runner.md.")
    conda = shutil.which("conda")
    if not conda:
        raise ValueError("conda was not found in PATH")
    info = subprocess.run([conda, "info", "--json"], capture_output=True, text=True, timeout=30)
    if info.returncode:
        raise ValueError("Conda health check failed. Check the Conda installation selected by PATH.")
    conda_info = json.loads(info.stdout)
    root = Path(conda_info["root_prefix"]).resolve()
    prefix = Path(sys.prefix).resolve()
    if prefix != root and root not in prefix.parents:
        raise ValueError(f"PATH selects Conda from {root}, but runner Python is in {prefix}. Use scripts/start_wings.sh with the matching Conda installation.")
    expected = {("Darwin", "arm64"): "osx-arm64", ("Darwin", "x86_64"): "osx-64",
                ("Linux", "x86_64"): "linux-64", ("Linux", "aarch64"): "linux-aarch64"}.get((platform.system(), machine))
    target = conda_info.get("platform") or conda_info.get("subdir")
    if expected and target != expected:
        raise ValueError(f"Conda target platform must be {expected}; Conda reports {target or 'unknown'}. Check CONDA_SUBDIR and your Conda configuration.")
    return executable

def conda_environment_prefix() -> Path:
    """Keep desktop environments independent of release paths and host spaces."""
    configured = os.environ.get('WINGS_DESKTOP_CONDA_PREFIX')
    if configured:
        base = Path(configured)
        if not base.is_absolute() or any(c.isspace() for c in configured) or '..' in base.parts:
            raise ValueError('WINGS_DESKTOP_CONDA_PREFIX must be an absolute path without whitespace or parent traversal')
    else:
        # Preserve the existing native/CLI runner layout.
        base = REPO_ROOT / '.snakemake' / 'conda-platforms'
    return base / (platform.system().lower() + '-' + platform.machine().lower())


def workflow_command(executable: str, config_path: Path, state: dict) -> list[str]:
    cores, jobs = execution_limits(state)
    command = [
        executable,
        "--snakefile", str(REPO_ROOT / "Snakefile"),
        "--configfile", str(config_path),
        "--use-conda",
        "--conda-prefix", str(conda_environment_prefix()),
        "--cores", str(cores),
        "--resources", f"wings_task_slots={jobs}",
        "--default-resources", "wings_task_slots=1",
        "--set-resource-scopes", "wings_task_slots=global",
        "--rerun-incomplete",
        "--printshellcmds",
    ]

    memory = state.get("memory_plan")
    if memory:
        budget = int(memory["budget_mb"])
        position = command.index("--default-resources")
        command[position:position] = [f"mem_mb={budget}", "wings_porechop_slots=1"]
        position = command.index("--set-resource-scopes")
        command[position:position] = ["mem_mb=1000"]
        position = command.index("--rerun-incomplete")
        command[position:position] = ["mem_mb=global", "wings_porechop_slots=global",
                                     "--set-resources", f"porechop:mem_mb={budget}",
                                     "porechop:wings_porechop_slots=1"]
    return command


def stage_progress(state: dict, log_text: str) -> dict[str, dict]:
    """Count recorded jobs, without assuming that samples advance together.

    Checkpoints can introduce or remove downstream jobs. Their stage totals
    remain unknown until the workflow finishes; observed counts are exact.
    Counts describe this launcher attempt, not cached work from an earlier one.
    """
    expected = {}
    table = re.search(r"^Job stats:\s*\n(.*?)(?:\n\s*\n|\Z)", log_text, re.MULTILINE | re.DOTALL)
    if table:
        for rule, count in re.findall(r"^\s*([A-Za-z0-9_]+)\s+(\d+)\s*$", table[1], re.MULTILINE):
            if rule != "total":
                expected[rule] = int(count)

    jobs = {}
    anonymous = set()
    errors = set()
    events = []
    for match in RULE_RE.finditer(log_text):
        # A rule's metadata ends before its shell command or the next rule.
        following = log_text[match.end():match.end() + 16384]
        following = following.split("Shell command:", 1)[0]
        next_rule = RULE_RE.search(following)
        if next_rule:
            following = following[:next_rule.start()]
        job = re.search(r"^\s*jobid:\s*(\d+)\s*$", following, re.MULTILINE)
        events.append((match.start(), "start", job[1] if job else None, match[1]))
    for match in re.finditer(r"^Finished jobid:\s*(\d+)\s*\(Rule:\s*([A-Za-z0-9_]+)\)", log_text, re.MULTILINE):
        events.append((match.start(), "complete", match[1], match[2]))
    for match in re.finditer(r"^Error in (?:rule|checkpoint)\s+([A-Za-z0-9_]+):", log_text, re.MULTILINE):
        following = log_text[match.end():match.end() + 16384]
        boundary = re.search(r"^(?:\s*(?:local)?(?:rule|checkpoint) |Finished jobid:|Error in )", following, re.MULTILINE)
        if boundary:
            following = following[:boundary.start()]
        job = re.search(r"^\s*jobid:\s*(\d+)\s*$", following, re.MULTILINE)
        events.append((match.start(), "error", job[1] if job else None, match[1]))
    for _, event, job_id, rule in sorted(events):
        if event == "error" and job_id is None:
            errors.add(rule)
        elif job_id is None:
            anonymous.add(rule)
        else:
            jobs[job_id] = (rule, event)

    dynamic = "normalize_irma_outputs" in expected or bool(re.search(r"^\s*(?:local)?checkpoint\s", log_text, re.MULTILINE))
    provisional_stages = set(STAGE_ORDER[2:]) if dynamic else set()
    finished = state.get("status") == "complete"
    terminal = state.get("status") in {"failed", "stopped", "interrupted"}
    details = {}
    for stage in STAGE_ORDER:
        rules = {rule for rule in expected if RULE_STAGE.get(rule) == stage}
        rules.update(rule for rule, _ in jobs.values() if RULE_STAGE.get(rule) == stage)
        rules.update(rule for rule in anonymous | errors if RULE_STAGE.get(rule) == stage)
        completed = sum(event == "complete" for rule, event in jobs.values() if RULE_STAGE.get(rule) == stage)
        active = sum(event == "start" for rule, event in jobs.values() if RULE_STAGE.get(rule) == stage)
        active += sum(RULE_STAGE.get(rule) == stage for rule in anonymous)
        failed_rules = sorted(
            {rule for rule in errors if RULE_STAGE.get(rule) == stage}
            | {rule for rule, event in jobs.values() if event == "error" and RULE_STAGE.get(rule) == stage}
        )
        counts_known = bool(table) and all(rule in expected for rule in rules) and stage not in provisional_stages
        total = sum(expected.get(rule, 0) for rule in rules) if counts_known else None
        if finished:
            options = state.get("options") or {}
            disabled = (stage == "phylogeny" and options.get("phylogeny") is False) or (
                stage == "surveillance" and options.get("explorer") is False
            )
            status = "skipped" if disabled and not rules else "complete"
        elif failed_rules:
            status = "failed"
        elif terminal and active:
            status = "interrupted"
        elif active:
            status = "running"
        elif total is not None and total > 0 and completed == total:
            status = "complete"
        elif completed:
            status = "partial"
        else:
            status = "waiting"
        if stage == "inputs" and not rules and state.get("sample_count", 0) > 0:
            status = "complete"  # Input validation performed before launch.
        detail = {"status": status, "completed": completed, "expected": total,
                  "active": 0 if terminal or finished else active,
                  "totals_provisional": stage in provisional_stages,
                  "failed_rules": failed_rules}
        if finished:
            # Scheduling may omit cached jobs; a successful attempt verifies
            # the workflow but does not give a fresh count for those jobs.
            detail["cached_work_possible"] = True
        if stage == "assembly":
            detail["irma_completed"] = sum(rule == "irma" and event == "complete" for rule, event in jobs.values())
            detail["irma_expected"] = expected.get("irma")
        details[stage] = detail
    return details


def infer_stages(state: dict, log_text: str) -> dict[str, str]:
    return {stage: detail["status"] for stage, detail in stage_progress(state, log_text).items()}


def failure_details(directory: Path, log_text: str) -> list[dict]:
    """Describe recorded failures without reading sequence inputs or changing outputs."""
    failures = []
    root = directory.resolve()
    blocks = list(re.finditer(
        r"^Error in (?:rule|checkpoint)\s+([A-Za-z0-9_]+):", log_text, re.MULTILINE
    ))
    for index, match in enumerate(blocks):
        end = blocks[index + 1].start() if index + 1 < len(blocks) else len(log_text)
        block = log_text[match.end():end].split("Shell command:", 1)[0]
        block = block[:16384]
        rule = match[1]
        job = re.search(r"^\s*jobid:\s*(\d+)\s*$", block, re.MULTILINE)
        sample = re.search(r"^\s*wildcards:.*?\bsample=([^,\s]+)", block, re.MULTILINE)
        detail = {"rule": rule, "stage": RULE_STAGE.get(rule),
                  "job_id": job[1] if job else None,
                  "sample_id": sample[1] if sample else None,
                  "message": f"Task {rule} failed.", "logs": []}
        log_line = re.search(r"^\s*log:\s*(.+)$", block, re.MULTILINE)
        if log_line:
            for name in log_line[1].split(","):
                # Snakemake may append '(check log file(s) for error details)'.
                name = name.strip().split(" (check log", 1)[0]
                try:
                    path = Path(name)
                    path = (path if path.is_absolute() else directory / path).resolve()
                    relative = path.relative_to(root)
                    if not path.is_file():
                        continue
                    with path.open("rb") as handle:
                        handle.seek(max(0, path.stat().st_size - PROGRESS_LOG_BYTES))
                        tail = handle.read(PROGRESS_LOG_BYTES).decode("utf-8", errors="replace")
                    invalid = re.search(r"^\s*Line\s+(\d+):\s*illegal character\s+(\S+)", tail, re.MULTILINE)
                    if invalid:
                        detail["category"] = "input_validation"
                        detail["message"] = (
                            f"Task {rule}: input validation failed on line {invalid[1]} "
                            f"(illegal character {invalid[2][:32]!r})."
                        )
                    detail["logs"].append(relative.as_posix())
                except (OSError, ValueError):
                    continue
        failures.append(detail)
    # Snakemake can repeat the same failed-job block during shutdown.
    # Keep its latest details without merging different jobs or sample logs.
    unique = {}
    for detail in failures:
        key = (detail["rule"], detail["job_id"], detail["sample_id"], tuple(detail["logs"]))
        unique[key] = detail
    return list(unique.values())


def launcher_status_log(log_path: Path) -> tuple[str, str]:
    """Read scheduler records and a bounded tail; skip verbose shell output.

    Cache only an unchanged, fully read log. A bounded readline also prevents
    a very long shell-output line from becoming an enormous temporary string.
    """
    try:
        with STATUS_LOG_LOCK:
            stat = log_path.stat()
            signature = (stat.st_dev, stat.st_ino, stat.st_size, stat.st_mtime_ns)
            cached = STATUS_LOG_CACHE.get(log_path)
            if cached and cached[0] == signature:
                return cached[1], cached[2]
            records = []
            table = False
            metadata = False
            with log_path.open("rb") as handle:
                while True:
                    raw = handle.readline(16384)
                    if not raw:
                        break
                    long_line = not raw.endswith(b"\n") and len(raw) == 16384
                    if long_line:
                        while raw and not raw.endswith(b"\n"):
                            raw = handle.readline(16384)
                        continue
                    if not raw.endswith(b"\n"):
                        # A writer may still be appending this scheduler record.
                        break
                    line = raw.decode("utf-8", errors="replace")
                    stripped = line.strip()
                    if stripped == "Job stats:":
                        table = True
                        metadata = False
                        records.append(line)
                    elif table:
                        records.append(line)
                        if not stripped:
                            table = False
                    elif RULE_RE.fullmatch(line.rstrip("\r\n")) or re.match(
                        r"^Error in (?:rule|checkpoint)\s+[A-Za-z0-9_]+:", line
                    ):
                        metadata = True
                        records.append(line)
                    elif re.search(r"(?:exit (?:status|code)|exited with (?:status|code))\s*[:=]?\s*137\b", line, re.I):
                        records.append(line)
                    elif line.startswith("Finished jobid:"):
                        metadata = False
                        records.append(line)
                    elif metadata and stripped.startswith("Shell command:"):
                        records.append("Shell command:\n")
                        metadata = False
                    elif metadata and re.match(r"^\s*(?:jobid|wildcards|log):", line):
                        records.append(line)
                handle.seek(max(0, stat.st_size - PROGRESS_LOG_BYTES))
                raw_tail = handle.read(PROGRESS_LOG_BYTES)
            if stat.st_size > PROGRESS_LOG_BYTES:
                raw_tail = raw_tail.partition(b"\n")[2]
            progress = "".join(records)
            tail = "\n".join(raw_tail.decode("utf-8", errors="replace").splitlines()[-120:])
            after = log_path.stat()
            after_signature = (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns)
            if after_signature == signature:
                # Keep memory bounded when users open many saved runs.
                if len(STATUS_LOG_CACHE) >= 16:
                    STATUS_LOG_CACHE.pop(next(iter(STATUS_LOG_CACHE)))
                STATUS_LOG_CACHE[log_path] = (signature, progress, tail)
            return progress, tail
    except OSError:
        return "", ""


def recorded_process_alive(state: dict) -> bool | None:
    """False means gone/unrelated; None means identity could not be verified."""
    pid = state.get("pid")
    if not isinstance(pid, int) or pid <= 0:
        return None
    try:
        result = subprocess.run(
            ["ps", "-ww", "-p", str(pid), "-o", "stat=", "-o", "command="],
            capture_output=True, text=True, timeout=5,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode == 1 and not result.stdout.strip():
        return False
    if result.returncode != 0 or not result.stdout.strip():
        return None
    status, _, command = result.stdout.strip().partition(" ")
    if status.startswith("Z"):
        return False
    config = state.get("execution_config")
    if not config:
        return None
    # Do not confuse a reused PID belonging to another program/run with ours.
    return "snakemake" in command and str(config) in command


def reconcile_state(run_id: str) -> dict:
    """Recover orphaned launcher attempts without rerunning or altering results."""
    with LOCK:
        state = read_state(run_id)
        if state.get("status") not in {"running", "stopping"}:
            return state
        process = PROCESSES.get(run_id)
        code = process.poll() if process is not None else None
        if process is not None and code is None:
            return state
        if process is None:
            alive = recorded_process_alive(state)
            if alive is not False:
                return state
        attempt = next((a for a in state.get("attempts", [])
                        if a.get("attempt_id") == state.get("active_attempt")), None)
        # A process exit code is authoritative when this server still owns it.
        finished = None
        if code is not None:
            status = "stopped" if state["status"] == "stopping" else ("complete" if code == 0 else "failed")
            finished = utc_now()
            basis = "observed_process_exit"
        else:
            text = ""
            log_name = attempt.get("log_path") if attempt else state.get("launcher_log")
            if log_name:
                directory = run_dir(run_id)
                path = (directory / log_name).resolve()
                try:
                    path.relative_to(directory)
                    with path.open("rb") as stream:
                        stream.seek(0, 2)
                        stream.seek(max(0, stream.tell() - 262144))
                        text = stream.read().decode("utf-8", errors="replace")
                except (OSError, ValueError):
                    pass
            complete = re.search(
                r"\[([^\]]+)\]\s*Finished jobid: \d+ \(Rule: all\)\s*"
                r"(\d+) of (\d+) steps \(100%\) done", text)
            failed = re.search(r"(?m)^(?:WorkflowError:|Error in rule |Exiting because a job execution failed)", text)
            if complete and complete[2] == complete[3] and not failed:
                status, basis = "complete", "log_verified_completion"
                try:
                    finished = datetime.strptime(complete[1], "%a %b %d %H:%M:%S %Y").astimezone(timezone.utc).isoformat()
                except ValueError:
                    pass
            elif failed:
                status, basis = "failed", "log_verified_failure"
            else:
                status, basis = "interrupted", "process_absent_outcome_unknown"
        # Preserve the original record for diagnosis. Never invent an exit code.
        stamp = utc_now()
        backup = state_path(run_id).with_name(f"state.before-recovery-{uuid.uuid4().hex}.json")
        atomic_json(backup, state)
        state.update(status=status, finished_at=finished, exit_code=code,
                     status_recovery={"basis": basis, "recovered_at": stamp})
        if attempt is not None:
            attempt.update(status=status, finished_at=finished, exit_code=code,
                           status_recovery=state["status_recovery"])
        capture_memory_end(state)
        write_state(run_id, state)
        PROCESSES.pop(run_id, None)
        return state


def enriched_state(run_id: str) -> dict:
    state = reconcile_state(run_id)
    directory = run_dir(run_id)
    log_path = (directory / state.get("launcher_log", "snakemake.log")).resolve()
    log_path.relative_to(directory)
    log_text, state["log_tail"] = launcher_status_log(log_path)
    state["stage_progress"] = stage_progress(state, log_text)
    state["stages"] = {stage: detail["status"] for stage, detail in state["stage_progress"].items()}
    state["status_scope"] = "launcher_attempt"
    state["failures"] = failure_details(run_dir(run_id), log_text)
    attempt = next((a for a in state.get("attempts", []) if a.get("attempt_id") == state.get("active_attempt")), {})
    memory_failure = wings_memory.failure(log_text, attempt.get("memory_before"), attempt.get("memory_after")) if state.get("status") in {"failed", "interrupted"} else None
    state["memory_failure"] = memory_failure
    if memory_failure:
        state["failures"].insert(0, {"rule": "memory", "logs": [], **memory_failure})
    for index, failure in enumerate(state["failures"]):
        failure["log_urls"] = [
            f"/api/runs/{run_id}/failure-log?failure={index}&log={log_index}"
            for log_index in range(len(failure["logs"]))
        ]
    state["irma_progress"] = irma_log_progress(run_dir(run_id))
    state["can_resume"] = state.get("status") in {"failed", "stopped", "interrupted"} and (
        directory / "execution_config.yaml"
    ).is_file()
    for attempt in state.get("attempts", []):
        attempt["log_url"] = f"/api/runs/{run_id}/attempt-log?attempt={attempt['attempt_id']}"
    return state


def capture_memory_end(state: dict) -> None:
    """Persist diagnostics without changing completion status if the probe fails."""
    attempt = next((a for a in state.get("attempts", [])
                    if a.get("attempt_id") == state.get("active_attempt")), None)
    if attempt is None or "memory_before" not in attempt or "memory_after" in attempt:
        return
    try:
        attempt["memory_after"] = wings_memory.snapshot()
    except ValueError as error:
        attempt["memory_after"] = {"error": str(error)}


def reserved_memory_mb(run_id: str) -> int:
    """Avoid promising the same free memory to two launches in this service."""
    reserved = 0
    known_ids = set(PROCESSES) | set(RUN_LOCATIONS)
    known_ids.update(path.parent.name for path in RUNS_ROOT.glob("*/state.json"))
    for other_id in known_ids - {run_id}:
        process = PROCESSES.get(other_id)
        try:
            other = read_state(other_id)
        except FileNotFoundError:
            if process is None or process.poll() is not None:
                continue
            raise ValueError("An active WINGS analysis has no saved memory budget. Wait for it to finish.")
        active = process.poll() is None if process is not None else (
            other.get("status") in {"running", "stopping"} and recorded_process_alive(other) is not False)
        if active:
            memory = other.get("memory_plan")
            if not memory:
                raise ValueError("Another WINGS analysis is running without a memory budget. Wait for it to finish.")
            reserved += int(memory["budget_mb"])
    return reserved


def wait_for_process(run_id: str, process: subprocess.Popen[str], log_handle) -> None:
    code = process.wait()
    log_handle.close()
    with LOCK:
        if PROCESSES.get(run_id) is not process:
            return
        PROCESSES.pop(run_id, None)
        state = read_state(run_id)
        if state.get("status") == "stopping":
            state["status"] = "stopped"
        else:
            state["status"] = "complete" if code == 0 else "failed"
        state["exit_code"] = code
        state["finished_at"] = utc_now()
        for attempt in state.get("attempts", []):
            if attempt["attempt_id"] == state.get("active_attempt"):
                attempt.update({"status": state["status"], "finished_at": state["finished_at"], "exit_code": code})
        capture_memory_end(state)
        write_state(run_id, state)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def capture_attempt_provenance(attempt_dir: Path, command: list[str], config_path: Path,
                               started_at: str, resumed: bool) -> Path:
    """Freeze launcher state before starting Snakemake without modifying the repository."""
    def run(args: list[str]) -> tuple[int, str]:
        try:
            result = subprocess.run(args, cwd=REPO_ROOT, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, text=True, timeout=30)
            return result.returncode, result.stdout
        except (OSError, subprocess.SubprocessError) as error:
            return 127, f"NOT_CAPTURED: {error}"

    git = {}
    for key, args in {
        "commit": ["git", "rev-parse", "HEAD"],
        "branch": ["git", "rev-parse", "--abbrev-ref", "HEAD"],
        "describe": ["git", "describe", "--tags", "--always", "--dirty"],
        "status_porcelain": ["git", "status", "--porcelain", "--untracked-files=all"],
    }.items():
        code, output = run(args)
        git[key] = output.strip() if code == 0 else "NOT_CAPTURED"

    diff_path = attempt_dir / "tracked-source.diff"
    code, diff = run(["git", "diff", "--binary", "HEAD", "--"])
    diff_path.write_text(diff if code == 0 else "", encoding="utf-8")

    packages = {}
    conda = shutil.which("conda")
    if conda:
        for filename, args in {
            "conda-list.json": [conda, "list", "--json"],
            "conda-explicit.txt": [conda, "list", "--explicit"],
        }.items():
            result_code, output = run(args)
            path = attempt_dir / filename
            path.write_text(output if result_code == 0 else "", encoding="utf-8")
            packages[filename] = {"sha256": sha256_file(path), "captured": result_code == 0,
                                  "content": output if result_code == 0 else None}
    else:
        packages["status"] = "conda not found on PATH"

    record = {
        "schema_version": 1,
        "captured_at_utc": started_at,
        "resumed": resumed,
        "command": command,
        "working_directory": str(REPO_ROOT),
        "effective_config": {
            "path": str(config_path),
            "sha256": sha256_file(config_path),
            "content": config_path.read_text(encoding="utf-8"),
        },
        "git": {
            **git,
            "dirty": git.get("status_porcelain") not in {"", "NOT_CAPTURED"},
            "tracked_diff": {"path": diff_path.name, "sha256": sha256_file(diff_path),
                             "size_bytes": diff_path.stat().st_size,
                             "content": diff if code == 0 else None},
        },
        "launcher_environment": packages,
    }
    path = attempt_dir / "attempt-provenance.json"
    path.write_text(json.dumps(record, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return path


def launch_attempt(run_id: str, resume: bool = False, serial: bool = False) -> dict:
    """Launch one browser-owned attempt, preserving existing configuration and logs."""
    with LOCK:
        state = read_state(run_id)
        if context_runner.busy(run_id):
            raise ValueError("Wait for context preparation and uploads to finish")
        process = PROCESSES.get(run_id)
        if process and process.poll() is None:
            raise ValueError("This run already has an active launcher process")
        if state.get("status") not in {"created", "failed", "stopped", "interrupted"}:
            raise ValueError(f"Run cannot start from status {state.get('status')}")
        if resume and state.get("status") not in {"failed", "stopped", "interrupted"}:
            raise ValueError("Resume requires a failed or stopped run")
        if serial and state.get("status") not in {"failed", "stopped", "interrupted"}:
            raise ValueError("Resume with one task requires an inactive, previously launched run")
        resume = resume or state.get("status") in {"failed", "stopped", "interrupted"}
        executable = runtime_preflight()
        directory = run_dir(run_id)
        if resume and (state.get("options") or {}).get("context_setup"):
            context_setup.configure({}, directory / "context", directory / "inputs" / "metadata.tsv")
        if resume:
            config_path = (directory / "execution_config.yaml").resolve()
            config_path.relative_to(directory)
            if not config_path.is_file():
                raise ValueError("Saved execution_config.yaml is missing; this run cannot resume")
            sample_count = state.get("sample_count", 0)
        else:
            config_path, sample_count = build_config(run_id)
        saved_config = yaml.safe_load(config_path.read_text(encoding="utf-8")) or {}
        if (state.get("options") or {}).get("context_setup"):
            context_setup.validate_config(saved_config, directory / "inputs" / "metadata.tsv")
        require_briefing_model(saved_config)
        require_docker(saved_config)
        memory_before = wings_memory.snapshot()
        memory_plan = wings_memory.plan(saved_config, memory_before, reserved_memory_mb(run_id))
        state["memory_plan"] = memory_plan
        if serial:
            state["max_parallel_jobs"] = 1
        attempts = list(state.get("attempts") or [])
        if resume and not attempts:
            attempts.append({
                "attempt_id": "legacy", "status": state["status"],
                "started_at": state.get("started_at"), "finished_at": state.get("finished_at"),
                "exit_code": state.get("exit_code"),
                "log_path": state.get("launcher_log", "snakemake.log"),
            })
        attempt_id = time.strftime("%Y%m%d-%H%M%S") + "-" + uuid.uuid4().hex[:6]
        attempt_dir = directory / "attempts" / attempt_id
        attempt_dir.mkdir(parents=True, exist_ok=False)
        log_path = attempt_dir / "snakemake.log"
        command = workflow_command(executable, config_path, state)
        started = utc_now()
        attempt_provenance = capture_attempt_provenance(
            attempt_dir, command, config_path, started, resume
        )
        atomic_json(attempt_dir / "memory-plan.json", {"plan": memory_plan, "observed": memory_before,
                    "cores": execution_limits(state)[0], "max_parallel_jobs": execution_limits(state)[1]})
        environment = wings_ollama.runtime_environment(runtime_environment())
        apply_run_conda_cache(environment, state)
        environment["WINGS_ATTEMPT_PROVENANCE"] = str(attempt_provenance)
        log_handle = log_path.open("x", encoding="utf-8")
        log_handle.write(f"WINGS memory budget: {memory_plan['budget_mb']} MB; Porechop runs alone within this analysis.\n")
        log_handle.flush()
        try:
            process = subprocess.Popen(command, cwd=REPO_ROOT, stdout=log_handle,
                                       stderr=subprocess.STDOUT, text=True, start_new_session=True,
                                       env=environment)
        except BaseException:
            log_handle.close()
            raise
        relative_log = log_path.relative_to(directory).as_posix()
        relative_provenance = attempt_provenance.relative_to(directory).as_posix()
        attempts.append({"attempt_id": attempt_id, "status": "running", "started_at": started,
                         "finished_at": None, "exit_code": None, "log_path": relative_log,
                         "provenance_path": relative_provenance, "resumed": resume,
                         "memory_before": memory_before, "memory_plan": memory_plan,
                         "serial_retry": serial, "max_parallel_jobs": execution_limits(state)[1]})
        state.update({"status": "running", "started_at": started, "finished_at": None,
                      "exit_code": None, "pid": process.pid, "sample_count": sample_count,
                      "command": command, "execution_config": str(config_path),
                      "launcher_log": relative_log, "active_attempt": attempt_id, "attempts": attempts})
        try:
            write_state(run_id, state)
        except BaseException:
            process.terminate()
            process.wait()
            log_handle.close()
            raise
        PROCESSES[run_id] = process
    threading.Thread(target=wait_for_process, args=(run_id, process, log_handle), daemon=True).start()
    return {"status": "running", "run_id": run_id, "attempt_id": attempt_id}


class Handler(SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(REPO_ROOT), **kwargs)

    def log_message(self, fmt: str, *args) -> None:
        print(f"[wings-runner] {self.address_string()} - {fmt % args}")

    def json_response(self, payload: dict | list, status: int = 200) -> None:
        body = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def error_response(self, message: str, status: int = 400) -> None:
        self.json_response({"error": message}, status)

    def read_json(self, limit=1024 * 1024) -> dict:
        length = int(self.headers.get("Content-Length", "0"))
        if length < 0 or length > limit:
            raise ValueError("JSON request too large")
        raw = self.rfile.read(length)
        return json.loads(raw.decode("utf-8")) if raw else {}

    def parsed(self):
        return urlparse(self.path)

    def do_GET(self) -> None:  # noqa: N802
        parsed = self.parsed()
        try:
            if context_runner.handle_get(self, globals()):
                return
            if parsed.path == "/api/health":
                credentials = runtime_environment()
                snakemake = shutil.which("snakemake")
                storage = storage_settings()
                self.json_response({
                    "status": "ready",
                    "repo_root": str(REPO_ROOT),
                    **storage,
                    "snakemake": snakemake,
                    "snakemake_available": bool(snakemake),
                    "config_yaml_present": (REPO_ROOT / "config.yaml").is_file(),
                    "config_yaml_path": str(REPO_ROOT / "config.yaml"),
                    "docker_check_available": True,
                    "phylodynamics_ready": bool(credentials.get("NCBI_EMAIL", "").strip()),
                    "ebirdst_key_configured": bool(credentials.get("EBIRDST_ACCESS_KEY", "").strip()),
                    "metadata_validation_available": True,
                    "desktop_mode": bool(os.environ.get("WINGS_DESKTOP_WORKSPACE")),
                    "ollama": wings_ollama.public_settings(),
                    "phylodynamics_available": True,
                    "phylodynamics_methods": __import__("phylodynamics_job_options").supported_methods(REPO_ROOT),
                })
                return
            if parsed.path == "/api/runs":
                with LOCK:
                    root = RUNS_ROOT
                    root.mkdir(parents=True, exist_ok=True)
                    register_runs(root)
                rows = []
                for path in sorted(root.glob("*/state.json"), reverse=True):
                    try:
                        rows.append(reconcile_state(path.parent.name))
                    except (OSError, json.JSONDecodeError):
                        continue
                self.json_response(rows)
                return
            match = re.fullmatch(r"/api/runs/([^/]+)/bundle", parsed.path)
            if match:
                run_id = unquote(match.group(1))
                directory = run_dir(run_id)
                if not directory.is_dir():
                    self.error_response("Unknown run", HTTPStatus.NOT_FOUND)
                    return

                state = reconcile_state(run_id)
                if state.get("status") != "complete":
                    self.error_response(
                        "Run results are not available until the run is complete",
                        HTTPStatus.CONFLICT,
                    )
                    return

                bundle = bundle_path(run_id)
                if not bundle.is_file():
                    self.error_response(
                        "WINGS report bundle is not available",
                        HTTPStatus.NOT_FOUND,
                    )
                    return

                body = bundle.read_bytes()
                self.send_response(HTTPStatus.OK)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", "no-store")
                self.send_header("X-Content-Type-Options", "nosniff")
                self.end_headers()
                self.wfile.write(body)
                return

            match = re.fullmatch(r"/api/runs/([^/]+)/(failure-log|attempt-log)", parsed.path)
            if match:
                run_id = unquote(match.group(1))
                query = parse_qs(parsed.query)
                directory = run_dir(run_id)
                if match.group(2) == "attempt-log":
                    attempt_id = query.get("attempt", [""])[0]
                    attempt = next((a for a in read_state(run_id).get("attempts", [])
                                    if a["attempt_id"] == attempt_id), None)
                    if not attempt:
                        raise ValueError("Unknown attempt")
                    relative = attempt["log_path"]
                else:
                    failure_index = int(query.get("failure", ["0"])[0])
                    log_index = int(query.get("log", ["0"])[0])
                    failures = enriched_state(run_id)["failures"]
                    if not 0 <= failure_index < len(failures):
                        raise ValueError("Unknown failure")
                    logs = failures[failure_index]["logs"]
                    if not 0 <= log_index < len(logs):
                        raise ValueError("Unknown failure log")
                    relative = logs[log_index]
                path = (directory / relative).resolve()
                path.relative_to(directory)
                with path.open("rb") as handle:
                    handle.seek(max(0, path.stat().st_size - PROGRESS_LOG_BYTES))
                    body = handle.read(PROGRESS_LOG_BYTES)
                self.send_response(HTTPStatus.OK)
                self.send_header("Content-Type", "text/plain; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", "no-store")
                self.send_header("X-Content-Type-Options", "nosniff")
                self.end_headers()
                self.wfile.write(body)
                return
            match = re.fullmatch(r"/api/runs/([^/]+)", parsed.path)
            if match:
                self.json_response(enriched_state(unquote(match.group(1))))
                return
        except (OSError, ValueError, json.JSONDecodeError) as error:
            self.error_response(str(error), 400)
            return
        super().do_GET()

    def do_PUT(self) -> None:  # noqa: N802
        parsed = self.parsed()
        match = re.fullmatch(r"/api/runs/([^/]+)/files", parsed.path)
        if not match:
            self.error_response("Unknown endpoint", 404)
            return
        reserved_run = None
        try:
            run_id = unquote(match.group(1))
            directory = run_dir(run_id)
            if not directory.is_dir():
                raise ValueError("Unknown run")
            query = parse_qs(parsed.query)
            kind = (query.get("kind") or [""])[0]
            filename = Path(unquote((query.get("filename") or [""])[0])).name
            if kind not in {"reads", "metadata"}:
                raise ValueError("kind must be reads or metadata")
            if not filename:
                raise ValueError("filename is required")
            length = int(self.headers.get("Content-Length", "-1"))
            if length < 0:
                raise ValueError("Content-Length is required")
            if kind == "metadata" and length > 25 * 1024 * 1024:
                raise ValueError("Metadata file is unexpectedly large")
            context_runner.reserve_upload(run_id, globals())
            reserved_run = run_id
            destination = directory / "inputs" / ("reads" if kind == "reads" else "") / (filename if kind == "reads" else "metadata.tsv")
            destination.parent.mkdir(parents=True, exist_ok=True)
            temp = destination.with_name(f".{destination.name}.upload-{os.getpid()}")
            remaining = length
            with temp.open("wb") as handle:
                while remaining:
                    chunk = self.rfile.read(min(1024 * 1024, remaining))
                    if not chunk:
                        raise ValueError("Upload ended before Content-Length bytes were received")
                    handle.write(chunk)
                    remaining -= len(chunk)
            temp.replace(destination)
            self.json_response({"stored": str(destination), "size_bytes": destination.stat().st_size})
        except (OSError, ValueError) as error:
            self.error_response(str(error), 400)
        finally:
            if reserved_run is not None:
                context_runner.finish_upload(reserved_run, globals())

    def do_POST(self) -> None:  # noqa: N802
        parsed = self.parsed()
        try:
            if context_runner.handle_post(self, globals()):
                return
            if parsed.path == '/api/metadata/validate':
                origin = self.headers.get('Origin')
                if self.headers.get_content_type() != 'application/json' or (origin and origin != f"http://{self.headers.get('Host', '')}"):
                    self.error_response('Use the local WINGS portal to validate metadata.', 403)
                    return
                self.json_response(validate_setup_metadata(self.read_json(limit=25 * 1024 * 1024)))
                return
            if parsed.path == '/api/docker/check':
                origin = self.headers.get('Origin')
                if self.headers.get_content_type() != 'application/json' or (origin and origin != f"http://{self.headers.get('Host', '')}"):
                    self.error_response('Use the local WINGS portal to check Docker.', 403)
                    return
                payload = self.read_json()
                if not isinstance(payload, dict):
                    raise ValueError('Expected a JSON object')
                self.json_response(check_docker(run_vadr=payload.get('vadr')))
                return
            if parsed.path in {"/api/storage", "/api/storage/directories", "/api/storage/directories/create"}:
                origin = self.headers.get("Origin")
                expected_origin = f"http://{self.headers.get('Host', '')}"
                if self.headers.get_content_type() != "application/json" or (origin and origin != expected_origin):
                    self.error_response("Use the local WINGS portal to browse or change storage settings.", 403)
                    return
                if parsed.path == "/api/storage/directories/create":
                    self.json_response(create_storage_folder(self.read_json()))
                    return
                if parsed.path == "/api/storage/directories":
                    self.json_response(browse_storage_directories(self.read_json()))
                    return
                self.json_response(update_storage(self.read_json()))
                return
            if parsed.path == "/api/briefing/check":
                payload = self.read_json()
                self.json_response(check_briefing_model(payload.get("model", "")))
                return
            if parsed.path == "/api/runs":
                payload = self.read_json()
                options = payload.get("options") or {}
                if not isinstance(options, dict):
                    raise ValueError("Run options must be an object")
                from phylodynamics_job_options import validate_options as validate_phylodynamics_options
                validate_phylodynamics_options(options, REPO_ROOT)
                interpretation = briefing_options(options)
                require_briefing_model({"public_health_interpretation": interpretation})
                name = str(payload.get("name", "")).strip() or "WINGS run"
                cores, max_parallel_jobs = execution_limits(payload)
                with LOCK:
                    if payload.get("storage_revision", STORAGE_REVISION) != STORAGE_REVISION:
                        raise ValueError("Storage settings changed in another tab. Reload and review storage before starting.")
                    run_id = time.strftime("%Y%m%d-%H%M%S") + "-" + uuid.uuid4().hex[:6]
                    directory = run_dir(run_id)
                    (directory / "inputs" / "reads").mkdir(parents=True, exist_ok=False)
                    RUN_LOCATIONS[run_id] = RUNS_ROOT
                    cache = CURRENT_CACHE_DIR or os.environ.get("CONDA_PKGS_DIRS")
                state = {
                    "format": "WINGS_LOCAL_RUN",
                    "schema_version": 1,
                    "run_id": run_id,
                    "name": name,
                    "status": "created",
                    "created_at": utc_now(),
                    "started_at": None,
                    "finished_at": None,
                    "cores": cores,
                    "max_parallel_jobs": max_parallel_jobs,
                    "options": payload.get("options") or {},
                    "sample_count": 0,
                    "results_dir": str(directory / "results"),
                    "conda_pkgs_dirs": cache,
                }
                write_state(run_id, state)
                self.json_response({"run_id": run_id}, HTTPStatus.CREATED)
                return

            match = re.fullmatch(r"/api/runs/([^/]+)/(start|stop|resume|resume-serial)", parsed.path)
            if match:
                run_id, action = unquote(match.group(1)), match.group(2)
                state = read_state(run_id)
                if action == "stop":
                    with LOCK:
                        process = PROCESSES.get(run_id)
                    if process and process.poll() is None:
                        state["status"] = "stopping"
                        write_state(run_id, state)
                        process.terminate()
                    self.json_response({"status": "stopping"})
                    return

                self.json_response(launch_attempt(run_id, resume=action in {"resume", "resume-serial"}, serial=action == "resume-serial"))
                return
        except (OSError, ValueError, json.JSONDecodeError, subprocess.SubprocessError) as error:
            self.error_response(str(error), 400)
            return
        self.error_response("Unknown endpoint", 404)


def desktop_storage_path(path: Path) -> Path:
    """Keep desktop outputs on the persistent host mount, including symlinks."""
    path = path.resolve()
    root = os.environ.get("WINGS_DESKTOP_WORKSPACE")
    if root and not path.is_relative_to(Path(root).resolve()):
        raise ValueError("Choose a folder inside your WINGS Workspace so files remain on this Mac.")
    return path


def browse_storage_directories(payload: dict) -> dict:
    """List folders on this runner without creating directories or changing storage."""
    if not isinstance(payload, dict):
        raise ValueError("Folder selection must be an object")
    value = payload.get("path", "")
    query = payload.get("query", "")
    offset = payload.get("offset", 0)
    hidden = payload.get("show_hidden", False)
    if not isinstance(value, str) or len(value) > 4096 or "\x00" in value:
        raise ValueError("Invalid folder path")
    if not isinstance(query, str) or len(query) > 255:
        raise ValueError("Invalid folder search")
    if type(offset) is not int or offset < 0 or offset > 1000000 or type(hidden) is not bool:
        raise ValueError("Invalid folder listing options")
    path = Path(value).expanduser() if value else Path.home()
    if not path.is_absolute():
        raise ValueError("Choose an absolute path on the runner machine.")
    path = path.resolve()
    path = desktop_storage_path(path)
    requested = path
    while not path.exists() and path.parent != path:
        path = path.parent
    if path.is_file():
        path = path.parent
    if not path.is_dir():
        raise ValueError("This location is not a directory")
    folders = []
    with os.scandir(path) as entries:
        for entry in entries:
            if (not hidden and entry.name.startswith(".")) or query.casefold() not in entry.name.casefold():
                continue
            try:
                if entry.is_dir():
                    desktop_storage_path(Path(entry.path))
                    folders.append({"name": entry.name, "path": str(path / entry.name)})
            except (OSError, ValueError):
                continue
    folders.sort(key=lambda item: (item["name"].casefold(), item["name"]))
    limit = 200
    shortcuts = []
    for label, target in [("Home", Path.home()), ("Current runs", RUNS_ROOT), ("WINGS project", REPO_ROOT),
                          ("Volumes", Path("/Volumes")), ("Mounts", Path("/mnt")),
                          ("Media", Path("/media")), ("Filesystem", Path(path.anchor))]:
        if target.is_dir():
            try:
                desktop_storage_path(target)
                shortcuts.append({"name": label, "path": str(target.resolve())})
            except ValueError:
                pass
    desktop_root = os.environ.get("WINGS_DESKTOP_WORKSPACE")
    parent = path.parent
    if desktop_root:
        root = Path(desktop_root).resolve()
        shortcuts.insert(0, {"name": "WINGS Workspace", "path": str(root)})
        if path == root:
            parent = root
    return {"path": str(path), "parent": str(parent), "directories": folders[offset:offset + limit],
            "total": len(folders), "offset": offset, "limit": limit, "shortcuts": shortcuts,
            "notice": "Showing the nearest existing folder." if path != requested else ""}


def create_storage_folder(payload: dict) -> dict:
    """Create one explicitly named child folder; never replace an existing path."""
    if not isinstance(payload, dict):
        raise ValueError("Folder creation must be an object")
    value, name = payload.get("path"), payload.get("name")
    if not isinstance(value, str) or not value or len(value) > 4096 or "\x00" in value:
        raise ValueError("Choose a parent folder first")
    if not isinstance(name, str) or not name.strip() or name != name.strip() or len(name) > 255 or name in {".", ".."} or any(c in name for c in ("/", "\\", "\x00", "\n", "\r")):
        raise ValueError("Enter one folder name without slashes or surrounding spaces")
    parent = Path(value).expanduser()
    if not parent.is_absolute():
        raise ValueError("Choose an absolute parent folder")
    parent = desktop_storage_path(parent)
    if not parent.is_dir():
        raise ValueError("The parent folder no longer exists")
    destination = parent / name
    destination.mkdir(exist_ok=False)
    return {"path": str(destination), "status": "CREATED"}



def apply_run_conda_cache(environment, state):
    if managed_conda_cache():
        # A resumed run may retain a legacy Mac cache path in state.json.
        environment["CONDA_PKGS_DIRS"] = managed_conda_cache()
    elif "conda_pkgs_dirs" in state:
        if state["conda_pkgs_dirs"]:
            environment["CONDA_PKGS_DIRS"] = state["conda_pkgs_dirs"]
        else:
            environment.pop("CONDA_PKGS_DIRS", None)


def managed_conda_cache() -> str:
    """Desktop dependency cache is app-managed, never a user-selected Mac folder."""
    if not os.environ.get('WINGS_DESKTOP_WORKSPACE'):
        return ''
    configured = os.environ.get('WINGS_DESKTOP_CONDA_PKGS_DIR', '')
    if configured and configured != '/opt/wings-conda-pkgs':
        raise ValueError('Unexpected managed desktop Conda cache path')
    return configured


def prepare_conda_cache(value: str | None) -> str | None:
    managed = managed_conda_cache()
    if managed:
        if value and value != managed:
            raise ValueError('WINGS Desktop manages its Linux dependency cache automatically. '
                             'Keep the current cache setting; choose a workspace folder only for results.')
        directory = Path(managed)
        if directory.resolve() != directory or not directory.is_dir():
            raise ValueError('Desktop dependency storage is unavailable. Reopen WINGS to run setup.')
        with tempfile.TemporaryFile(dir=directory) as probe:
            probe.write(b'WINGS cache check')
            probe.flush()
        return managed
    return str(prepare_storage_directory(value)) if value else None


def prepare_storage_directory(value: str) -> Path:
    """Resolve, create and check a writable directory without moving existing data."""
    directory = desktop_storage_path(Path(value).expanduser())
    directory.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryFile(dir=directory) as probe:
        probe.write(b"WINGS storage check\n")
        probe.flush()
    return directory


def register_runs(root: Path) -> None:
    """Reject copied IDs rather than silently switching an existing run's files."""
    runs = [path.parent.name for path in root.glob("*/state.json")]
    for run_id in runs:
        if run_id in RUN_LOCATIONS and RUN_LOCATIONS[run_id] != root:
            raise ValueError(f"Run ID {run_id} also exists in another selected directory. Restart the runner with the intended --runs-dir.")
    for run_id in runs:
        RUN_LOCATIONS[run_id] = root


@lru_cache(maxsize=8)
def configured_conda_cache(conda_executable: str) -> tuple[str, ...]:
    """Ask Conda for its configured cache paths once per runner session."""
    try:
        result = subprocess.run([conda_executable, "info", "--json"],
                                capture_output=True, text=True, timeout=5, check=True)
        paths = json.loads(result.stdout).get("pkgs_dirs", [])
        if not isinstance(paths, list):
            return ()
        return tuple(str(Path(path).expanduser()) for path in paths
                     if isinstance(path, str) and path.strip())
    except (OSError, subprocess.SubprocessError, ValueError, AttributeError):
        return ()


def conda_cache_default() -> str:
    inherited = os.environ.get("CONDA_PKGS_DIRS")
    if inherited:
        return inherited
    executable = os.environ.get("CONDA_EXE") or shutil.which("conda")
    paths = configured_conda_cache(executable) if executable else ()
    return "; ".join(paths) if paths else ""


def storage_settings() -> dict:
    cache_default = conda_cache_default()
    with LOCK:
        root = RUNS_ROOT
        parent = root
        while not parent.exists():
            parent = parent.parent
        return {"runs_root": str(root), "conda_pkgs_dir": CURRENT_CACHE_DIR or "",
                "ebird_cache_dir": str(context_setup.cache_root() / "ebird"),
                "conda_pkgs_default": cache_default,
                "storage_revision": STORAGE_REVISION, "free_bytes": shutil.disk_usage(parent).free}


def update_storage(payload: dict) -> dict:
    global RUNS_ROOT, CURRENT_CACHE_DIR, STORAGE_REVISION
    if not isinstance(payload, dict):
        raise ValueError("Storage settings must be an object")
    paths = []
    for key in ("runs_dir", "conda_pkgs_dir"):
        value = payload.get(key, "")
        if not isinstance(value, str):
            raise ValueError("Storage paths must be text")
        value = value.strip()
        if not value and key == "conda_pkgs_dir":
            paths.append(None)
            continue
        if not value or not Path(value).expanduser().is_absolute():
            raise ValueError("Enter an absolute path on the runner machine (or a path starting with ~/).")
        paths.append(value)
    with LOCK:
        if payload.get("storage_revision") != STORAGE_REVISION:
            raise ValueError("Storage settings changed. Reload the page and review the current paths.")
        root = prepare_storage_directory(paths[0])
        cache = prepare_conda_cache(paths[1])
        # Keep uploads, monitoring and completion callbacks bound to their original paths.
        register_runs(RUNS_ROOT)
        register_runs(root)
        RUNS_ROOT, CURRENT_CACHE_DIR = root, cache
        STORAGE_REVISION = uuid.uuid4().hex
        return storage_settings()


def main() -> int:
    global RUNS_ROOT, CURRENT_CACHE_DIR
    parser = argparse.ArgumentParser(description="Run the local-first WINGS portal and Snakemake launcher.")
    parser.add_argument("--host", default="127.0.0.1", help="Bind address. Keep 127.0.0.1 for local-only operation.")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--no-browser", action="store_true")
    parser.add_argument("--runs-dir", default=str(RUNS_ROOT),
                        help="Run storage directory; overrides WINGS_RUNS_DIR (default: ~/.wings/runs). Existing runs are not moved.")
    parser.add_argument("--conda-pkgs-dir",
                        help="Conda download cache directory; overrides CONDA_PKGS_DIRS for this runner and its subprocesses.")
    args = parser.parse_args()

    if args.host not in {"127.0.0.1", "localhost"}:
        raise SystemExit("For safety, the WINGS local runner only binds to localhost.")

    try:
        RUNS_ROOT = prepare_storage_directory(args.runs_dir)
        if args.conda_pkgs_dir or managed_conda_cache():
            cache_directory = prepare_conda_cache(args.conda_pkgs_dir)
            os.environ["CONDA_PKGS_DIRS"] = str(cache_directory)
            CURRENT_CACHE_DIR = str(cache_directory)
    except OSError as error:
        parser.error(f"Cannot prepare storage directory: {error}")
    for saved in RUNS_ROOT.glob("*/state.json"):
        try:
            reconcile_state(saved.parent.name)
        except (OSError, ValueError):
            pass  # A damaged record must not prevent the server from starting.
    server = ThreadingHTTPServer((args.host, args.port), Handler)
    url = f"http://127.0.0.1:{args.port}/run.html"
    print(f"WINGS local runner: {url}")
    print(f"Repository: {REPO_ROOT}")
    print(f"Run storage: {RUNS_ROOT}")
    print(f"Conda package cache: {conda_cache_default() or 'Not detected; run conda info to view cache paths'}")
    print("Sequence data remain on this computer; the server is bound to localhost only.")
    if not args.no_browser:
        threading.Timer(0.5, lambda: webbrowser.open(url)).start()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nStopping WINGS local runner.")
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
