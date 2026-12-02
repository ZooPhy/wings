################################################################################
# Avian influenza Nanopore workflow
#
#                             -> NanoPlot (raw-read QC; enabled by default)
# FASTQ -> Porechop -> fastplong -> IRMA -> coverage filtering
#       -> Medaka consensus/VCF -> BLAST -> VADR -> summary -> H5+NA screen -> GenoFLU
#
# The workflow is architecture-neutral. Tool portability is controlled through
# Conda environments plus an IRMA runtime that can use Apptainer/Singularity on
# Linux clusters or Docker on laptops.
################################################################################

configfile: "config.yaml"

import csv
import json
import os
import re
import shlex
import shutil
import statistics as stats
import subprocess
import sys
import platform
from pathlib import Path
from types import SimpleNamespace
from importlib.metadata import version, PackageNotFoundError

try:
    SNAKEMAKE_VERSION = version("snakemake")
except PackageNotFoundError:
    SNAKEMAKE_VERSION = "Not captured"

from snakemake.io import glob_wildcards

shell.executable("/bin/bash")
IS_LINUX_ARM64 = (
    sys.platform.startswith("linux")
    and platform.machine().lower() in {"aarch64", "arm64"}
)

REPORTING_ENV = (
    "envs/reporting-linux-arm64.yaml"
    if IS_LINUX_ARM64
    else "envs/reporting.yaml"
)

QUARTO_ARM64 = Path(workflow.basedir) / "software" / "quarto-1.9.38" / "bin" / "quarto"
QUARTO_CMD = (
    str(QUARTO_ARM64)
    if IS_LINUX_ARM64 and QUARTO_ARM64.is_file()
    else "quarto"
)

# -----------------------------------------------------------------------------
# Configuration helpers
# -----------------------------------------------------------------------------
def as_bool(value):
    """Parse YAML booleans and common string representations safely."""
    if isinstance(value, bool):
        return value
    if value is None:
        return False
    if isinstance(value, str):
        normalized = value.strip().lower()
        if normalized in {"true", "yes", "y", "1", "on"}:
            return True
        if normalized in {"false", "no", "n", "0", "off", ""}:
            return False
    return bool(value)


def config_path(key, default):
    """Return a normalized path string while preserving relative-path behavior."""
    return os.path.normpath(str(config.get(key, default)))


# Historical re-execution may pin selected contextual artifacts to archived
# copies while the analytical workflow itself runs under the current code.
HISTORICAL_REEXECUTION_CONFIG = (
    config.get("historical_reexecution", {}) or {}
)
if not isinstance(HISTORICAL_REEXECUTION_CONFIG, dict):
    raise ValueError("historical_reexecution must be a mapping")

HISTORICAL_REEXECUTION_ENABLED = as_bool(
    HISTORICAL_REEXECUTION_CONFIG.get("enabled", False)
)

HISTORICAL_FROZEN_INPUTS = (
    HISTORICAL_REEXECUTION_CONFIG.get("frozen_inputs", {}) or {}
)
if not isinstance(HISTORICAL_FROZEN_INPUTS, dict):
    raise ValueError(
        "historical_reexecution.frozen_inputs must be a mapping"
    )


def frozen_reexecution_input(label):
    """Return an explicitly frozen historical input, when configured."""
    if not HISTORICAL_REEXECUTION_ENABLED:
        return ""
    return str(HISTORICAL_FROZEN_INPUTS.get(label, "") or "").strip()


# WINGS_METADATA_CONTEXT_SETUP_V1
CONTEXT_SELECTION = frozen_reexecution_input("context_setup") or str(
    (config.get("context_setup") or {}).get("selection") or ""
)
FROZEN_PHENOLOGY = frozen_reexecution_input("phenology") or str(
    (config.get("phenology") or {}).get("snapshot") or ""
)
FROZEN_EBIRD_CONTEXT = frozen_reexecution_input("ebird_context")
FROZEN_EBIRD_TERMS = frozen_reexecution_input("ebird_terms")
FROZEN_EBIRD_CITATION = frozen_reexecution_input("ebird_citation")


READS = config_path("reads_dir", "data")
RESULTS = config_path("results_dir", "results")
REPLAY_ARCHIVE_DIR = f"{RESULTS}/replay_archive"
REPLAY_ARCHIVE_CURRENT = f"{REPLAY_ARCHIVE_DIR}/current.json"
INTERPRETATION_ARCHIVE_CURRENT = (
    f"{REPLAY_ARCHIVE_DIR}/interpretations/current.json"
)

# Historical re-execution writes its new archive inside RESULTS, but may read
# the comparison baseline from the original archive that produced the frozen
# historical snapshot.
HISTORICAL_BASELINE_ARCHIVE_ROOT = str(
    HISTORICAL_REEXECUTION_CONFIG.get(
        "baseline_archive_root",
        "",
    )
    or ""
).strip()

HISTORICAL_BASELINE_SNAPSHOT_ID = str(
    HISTORICAL_REEXECUTION_CONFIG.get(
        "baseline_snapshot_id",
        "",
    )
    or ""
).strip()

HISTORICAL_STABILITY_ARCHIVE_ROOT = (
    HISTORICAL_BASELINE_ARCHIVE_ROOT
    or REPLAY_ARCHIVE_DIR
)

HISTORICAL_BASELINE_JSON = (
    f"{RESULTS}/run_summary/historical_baseline.json"
)
INTERPRETATION_STABILITY_JSON = (
    f"{RESULTS}/run_summary/interpretation_stability.json"
)
INTERPRETATION_STABILITY_TSV = (
    f"{RESULTS}/run_summary/interpretation_stability.tsv"
)
VARIANT_STABILITY_TSV = (
    f"{RESULTS}/run_summary/variant_stability.tsv"
)
EFFECTIVE_CONFIG_JSON = (
    f"{RESULTS}/run_summary/effective_config.json"
)
METADATA_FILE = config_path("metadata_file", "metadata.tsv")
METADATA_REQUIRE_ALL = as_bool(config.get("metadata_require_all_samples", True))
READ_PATTERN = str(config.get("reads_pattern", "{sample}.fastq.gz"))

if "{sample}" not in READ_PATTERN:
    raise ValueError("config key 'reads_pattern' must contain the wildcard {sample}")


def _discover_fastq_files(reads_dir: str, read_pattern: str):
    """Discover FASTQ inputs from the configured Snakemake-style sample pattern."""
    pattern = os.path.join(reads_dir, read_pattern)
    samples = sorted(set(glob_wildcards(pattern).sample))

    return {
        sample: pattern.format(sample=sample)
        for sample in samples
    }


SAMPLE_FASTQ = _discover_fastq_files(READS, READ_PATTERN)
SAMPLES = sorted(SAMPLE_FASTQ)
if CONTEXT_SELECTION and not HISTORICAL_REEXECUTION_ENABLED:
    import runpy
    runpy.run_path(str(Path(workflow.basedir) / "scripts/context_setup.py"))["validate_config"](
        config, Path(METADATA_FILE), SAMPLES
    )

COVERAGE_MIN = float(config.get("coverage_min_depth", 50.0))
COVERAGE_MIN_BREADTH = float(config.get("coverage_min_breadth", 0.95))
SEGMENT_MAX_N_FRACTION = float(config.get("segment_max_n_fraction", 0.01))

if not 0.0 <= COVERAGE_MIN_BREADTH <= 1.0:
    raise ValueError("coverage_min_breadth must be between 0 and 1")
if not 0.0 <= SEGMENT_MAX_N_FRACTION <= 1.0:
    raise ValueError("segment_max_n_fraction must be between 0 and 1")

# Segment-length bounds are QC guardrails. The lower bound is a hard minimum;
# the upper bound is a review threshold only and does not block downstream analysis.
DEFAULT_SEGMENT_EXPECTED_LENGTHS = {
    "PB2": (2200, 2400),
    "PB1": (2200, 2400),
    "PA": (2100, 2300),
    "HA": (1600, 1800),
    "NP": (1450, 1600),
    "NA": (1300, 1500),
    "MP": (950, 1050),
    "NS": (800, 950),
}

configured_expected_lengths = config.get("segment_expected_lengths", {}) or {}
if not isinstance(configured_expected_lengths, dict):
    raise ValueError("segment_expected_lengths must be a YAML mapping")
unknown_length_segments = set(configured_expected_lengths) - set(DEFAULT_SEGMENT_EXPECTED_LENGTHS)
if unknown_length_segments:
    raise ValueError(
        "segment_expected_lengths contains unsupported segment(s): "
        + ", ".join(sorted(unknown_length_segments))
    )

SEGMENT_EXPECTED_LENGTHS = {}
for segment, default_bounds in DEFAULT_SEGMENT_EXPECTED_LENGTHS.items():
    bounds = configured_expected_lengths.get(segment, default_bounds)
    if not isinstance(bounds, (list, tuple)) or len(bounds) != 2:
        raise ValueError(
            f"segment_expected_lengths[{segment!r}] must contain [minimum, maximum]"
        )
    minimum, maximum = (int(bounds[0]), int(bounds[1]))
    if minimum <= 0 or maximum < minimum:
        raise ValueError(
            f"invalid segment-length bounds for {segment}: {minimum}-{maximum}"
        )
    SEGMENT_EXPECTED_LENGTHS[segment] = (minimum, maximum)

IRMA_IMAGE = str(config.get("irma_image", "docker://ghcr.io/cdcgov/irma:v1.3.5"))
IRMA_MODULE = str(config.get("irma_module", "FLU-minion"))
IRMA_RUNTIME = str(config.get("irma_runtime", "auto")).strip().lower()

BLAST_DB = config_path("blast_db", "data/flu_db/flu")
BLAST_MIN_IDENTITY = float(config.get("blast_min_identity", 95.0))
BLAST_MIN_QUERY_COVERAGE = float(config.get("blast_min_query_coverage", 90.0))
BLAST_MAX_TARGET_SEQS = int(config.get("blast_max_target_seqs", 10))
BLAST_MAX_HSPS = int(config.get("blast_max_hsps", 1))
if not 0.0 <= BLAST_MIN_IDENTITY <= 100.0:
    raise ValueError("blast_min_identity must be between 0 and 100")
if not 0.0 <= BLAST_MIN_QUERY_COVERAGE <= 100.0:
    raise ValueError("blast_min_query_coverage must be between 0 and 100")
if BLAST_MAX_TARGET_SEQS < 1:
    raise ValueError("blast_max_target_seqs must be at least 1")
if BLAST_MAX_HSPS < 1:
    raise ValueError("blast_max_hsps must be at least 1")
PORECHOP_CMD = config.get("porechop_command", "porechop_abi")
PORECHOP_COUNTER_BUILD = str(config.get("porechop_counter_build", "") or "").strip()
PORECHOP_COUNTER_BUILD = str(Path(PORECHOP_COUNTER_BUILD).expanduser().resolve()) if PORECHOP_COUNTER_BUILD else ""
if PORECHOP_COUNTER_BUILD and PORECHOP_CMD != "porechop_abi":
    raise ValueError("porechop_counter_build requires porechop_command: porechop_abi")

FASTPLONG_MEAN_QUAL = int(config.get("fastplong_mean_quality", 10))
FASTPLONG_MIN_LENGTH = int(config.get("fastplong_min_length", 500))

MEDAKA_MODEL = config.get("medaka_model")
if MEDAKA_MODEL is not None:
    MEDAKA_MODEL = str(MEDAKA_MODEL).strip() or None

MEDAKA_MODEL_RECORDS = int(config.get("medaka_model_records", 100))
if MEDAKA_MODEL_RECORDS < 1:
    raise ValueError("medaka_model_records must be at least 1")

MEDAKA_FAIL_SOFT = as_bool(config.get("medaka_fail_soft", True))

NANOPLOT_INSTALL_CHROME = as_bool(
    config.get("nanoplot_install_chrome", True)
)
# Include NanoPlot raw-read QC in the default rule-all workflow.
# Set run_nanoplot: false in config.yaml to disable it.
RUN_NANOPLOT = as_bool(config.get("run_nanoplot", True))
RUN_GENOFLU = as_bool(config.get("run_genoflu", True))
RUN_VADR = as_bool(config.get("run_vadr", True))
RUN_SUMMARY = as_bool(config.get("run_summary", True))
RUN_SURVEILLANCE_EXPLORER = as_bool(config.get("run_surveillance_explorer", True))
PUBLIC_HEALTH_INTERPRETATION = config.get("public_health_interpretation", {}) or {}
if not isinstance(PUBLIC_HEALTH_INTERPRETATION, dict):
    raise ValueError("public_health_interpretation must be a mapping")
PUBLIC_HEALTH_INTERPRETATION_ENABLED = as_bool(PUBLIC_HEALTH_INTERPRETATION.get("enabled", False))
PUBLIC_HEALTH_INTERPRETATION_PROVIDER = str(PUBLIC_HEALTH_INTERPRETATION.get("provider", "ollama"))
PUBLIC_HEALTH_INTERPRETATION_MODEL = str(PUBLIC_HEALTH_INTERPRETATION.get("model", "") or "")
PUBLIC_HEALTH_INTERPRETATION_URL = str(PUBLIC_HEALTH_INTERPRETATION.get("url", "http://127.0.0.1:11434/api/chat"))
PUBLIC_HEALTH_INTERPRETATION_TIMEOUT = int(PUBLIC_HEALTH_INTERPRETATION.get("timeout_seconds", 180))
PUBLIC_HEALTH_INTERPRETATION_ALLOW_REMOTE = as_bool(PUBLIC_HEALTH_INTERPRETATION.get("allow_remote", False))
PUBLIC_HEALTH_INTERPRETATION_MODE = str(PUBLIC_HEALTH_INTERPRETATION.get("mode", "staged"))
PUBLIC_HEALTH_INTERPRETATION_AUDIENCE = str(PUBLIC_HEALTH_INTERPRETATION.get("audience", "wildlife"))
PUBLIC_HEALTH_INTERPRETATION_QUESTION = str(PUBLIC_HEALTH_INTERPRETATION.get("decision_question", "") or "")
PUBLIC_HEALTH_INTERPRETATION_CONTEXT = str(PUBLIC_HEALTH_INTERPRETATION.get("context_json", "") or "")
if PUBLIC_HEALTH_INTERPRETATION_MODE not in {"legacy", "staged"}:
    raise ValueError("interpretation mode must be legacy or staged")
if PUBLIC_HEALTH_INTERPRETATION_AUDIENCE not in {"wildlife", "animal_health", "public_health"}:
    raise ValueError("interpretation audience must be wildlife, animal_health or public_health")


PHYLOGENY_CONFIG = config.get("phylogeny", {}) or {}
if not isinstance(PHYLOGENY_CONFIG, dict):
    raise ValueError("config key 'phylogeny' must be a mapping")

RUN_PHYLOGENY = as_bool(PHYLOGENY_CONFIG.get("enabled", False))
PHYLOGENY_THREADS = int(PHYLOGENY_CONFIG.get("threads", 4))
if PHYLOGENY_THREADS < 1:
    raise ValueError("phylogeny.threads must be at least 1")
PHYLOGENY_MIN_SEQUENCES = int(PHYLOGENY_CONFIG.get("min_sequences", 5))
if PHYLOGENY_MIN_SEQUENCES < 5:
    raise ValueError("phylogeny.min_sequences must be at least 5")

PHYLOGENY_DIR = config_path("phylogeny_dir", "phylogeny")
PHYLOGENY_PATTERN = str(config.get("phylogeny_pattern", "{segment}_Tree.newick"))
if "{segment}" not in PHYLOGENY_PATTERN:
    raise ValueError("config key 'phylogeny_pattern' must contain {segment}")

# Public reference metadata can either annotate externally supplied contextual
# trees or drive the reproducible WINGS contextual-reference workflow.
REFERENCE_CONFIG = config.get("public_references", {}) or {}
if not isinstance(REFERENCE_CONFIG, dict):
    raise ValueError("public_references must be a mapping")

REFERENCE_ENABLED = as_bool(REFERENCE_CONFIG.get("enabled", False))
REFERENCE_BUILD_CONTEXTUAL = as_bool(
    REFERENCE_CONFIG.get("build_contextual", False)
)

REFERENCE_WORK_DIR = os.path.normpath(
    str(
        REFERENCE_CONFIG.get(
            "work_dir",
            f"{RESULTS}/run_summary/public_references",
        )
    )
)

REFERENCE_SOURCE_FASTA = str(
    Path(str(REFERENCE_CONFIG["source_fasta"])).expanduser()
) if REFERENCE_CONFIG.get("source_fasta") else ""

REFERENCE_SOURCE_METADATA = str(
    Path(str(REFERENCE_CONFIG["source_metadata"])).expanduser()
) if REFERENCE_CONFIG.get("source_metadata") else ""

REFERENCE_RETRIEVED_ON = str(
    REFERENCE_CONFIG.get("retrieved_on", "")
)
REFERENCE_COUNTRIES = str(
    REFERENCE_CONFIG.get("countries", "USA,Canada,Mexico")
)
REFERENCE_MIN_YEAR = int(
    REFERENCE_CONFIG.get("min_year", 2021)
)
REFERENCE_GENOFLU_WORKERS = int(
    REFERENCE_CONFIG.get("genotype_workers", 4)
)
REFERENCE_MAX_PER_SEGMENT = int(
    REFERENCE_CONFIG.get("max_per_segment", 250)
)
REFERENCE_SAME_GENOTYPE_QUOTA = int(
    REFERENCE_CONFIG.get("same_genotype_quota", 160)
)
REFERENCE_SAME_SEGMENT_TYPE_QUOTA = int(
    REFERENCE_CONFIG.get("same_segment_type_quota", 60)
)
REFERENCE_BACKGROUND_QUOTA = int(
    REFERENCE_CONFIG.get("background_quota", 30)
)
REFERENCE_MIN_TOTAL_SEQUENCES = int(
    REFERENCE_CONFIG.get("min_total_sequences", 5)
)
REFERENCE_CONTEXT_THREADS = int(
    REFERENCE_CONFIG.get("contextual_threads", PHYLOGENY_THREADS)
)

REFERENCE_PREPARED_DIR = os.path.join(
    REFERENCE_WORK_DIR, "prepared"
)
REFERENCE_GENOTYPE_DIR = os.path.join(
    REFERENCE_WORK_DIR, "genotype_assignment"
)
REFERENCE_SELECTED_DIR = os.path.join(
    REFERENCE_WORK_DIR, "selected"
)
REFERENCE_CONTEXT_DIR = os.path.join(
    RESULTS, "run_summary", "contextual_phylogeny"
)
REFERENCE_DISPLAY_DIR = os.path.join(
    REFERENCE_WORK_DIR, "contextual_display"
)

REFERENCE_TREE_PATTERN = str(
    REFERENCE_CONFIG.get("tree_pattern", "{segment}_Tree.newick")
)
if "{segment}" not in REFERENCE_TREE_PATTERN:
    raise ValueError("public_references.tree_pattern must contain {segment}")

# Automatic acquisition defaults to NCBI unless explicit local inputs are supplied.
REFERENCE_SOURCE = str(REFERENCE_CONFIG.get(
    "source", "local" if REFERENCE_SOURCE_FASTA or REFERENCE_SOURCE_METADATA else "ncbi"
))
if REFERENCE_SOURCE not in {"ncbi", "local"}:
    raise ValueError("public_references.source must be ncbi or local")
REFERENCE_AUTO_FETCH = REFERENCE_BUILD_CONTEXTUAL and REFERENCE_SOURCE == "ncbi"
REFERENCE_ACQUISITION_DIR = os.path.join(REFERENCE_WORK_DIR, "acquired")
REFERENCE_ACQUISITION_JSON = os.path.join(REFERENCE_ACQUISITION_DIR, "acquisition.json")
if REFERENCE_AUTO_FETCH:
    if REFERENCE_SOURCE_FASTA or REFERENCE_SOURCE_METADATA:
        raise ValueError("NCBI acquisition does not accept source_fasta/source_metadata; use source: local")
    REFERENCE_SOURCE_FASTA = os.path.join(REFERENCE_ACQUISITION_DIR, "source.fasta")
    REFERENCE_SOURCE_METADATA = os.path.join(REFERENCE_ACQUISITION_DIR, "metadata.tsv")
    # Acquisition already applies exact paired study-country/collection windows.
    REFERENCE_COUNTRIES = ""
    REFERENCE_MIN_YEAR = 1

if REFERENCE_BUILD_CONTEXTUAL:
    if not REFERENCE_ENABLED:
        raise ValueError(
            "public_references.build_contextual requires enabled: true"
        )
    if not RUN_GENOFLU:
        raise ValueError(
            "public_references.build_contextual requires run_genoflu: true"
        )
    if not REFERENCE_SOURCE_FASTA or not REFERENCE_SOURCE_METADATA:
        raise ValueError(
            "public_references.build_contextual requires source_fasta "
            "and source_metadata"
        )
    if not REFERENCE_AUTO_FETCH and not REFERENCE_RETRIEVED_ON:
        raise ValueError(
            "public_references.build_contextual requires retrieved_on"
        )

    REFERENCE_MANIFEST = os.path.join(
        REFERENCE_DISPLAY_DIR, "manifest.tsv"
    )
    REFERENCE_PROVENANCE = os.path.join(
        REFERENCE_DISPLAY_DIR, "provenance.json"
    )
    REFERENCE_TREE_DIR = os.path.join(
        REFERENCE_DISPLAY_DIR, "trees"
    )
else:
    REFERENCE_MANIFEST = str(
        REFERENCE_CONFIG.get(
            "manifest",
            "resources/references/manifest.tsv",
        )
    )
    REFERENCE_PROVENANCE = str(
        REFERENCE_CONFIG.get(
            "provenance",
            "resources/references/provenance.json",
        )
    )
    REFERENCE_TREE_DIR = REFERENCE_CONFIG.get("tree_dir")

# Public genotype context is refreshed only while rendering a run report.
GENOTYPE_FREQUENCY_CONFIG = config.get("genotype_frequencies", {}) or {}
if not isinstance(GENOTYPE_FREQUENCY_CONFIG, dict):
    raise ValueError("genotype_frequencies must be a mapping")
GENOTYPE_FREQUENCY_SEED = str(
    frozen_reexecution_input("genotype_frequencies")
    or GENOTYPE_FREQUENCY_CONFIG.get("snapshot", "assets/data/genotype-frequencies.json")
)
GENOTYPE_FREQUENCY_OFFLINE = (
    HISTORICAL_REEXECUTION_ENABLED
    or as_bool(GENOTYPE_FREQUENCY_CONFIG.get("offline", False))
    or not as_bool(GENOTYPE_FREQUENCY_CONFIG.get("auto_refresh", True))
)

# Ecological context can use a supplied snapshot or run-specific acquisition.
ECOLOGY_CONFIG = config.get("ecological_context", {}) or {}
if not isinstance(ECOLOGY_CONFIG, dict):
    raise ValueError("ecological_context must be a mapping")
ECOLOGY_SOURCE_JSON = str(ECOLOGY_CONFIG.get("snapshot", "resources/ecology/ecological-context.json"))
ECOLOGY_AUTO_BIRDCAST = as_bool(ECOLOGY_CONFIG.get("auto_birdcast", False))
ECOLOGY_AUTO_JSON = f"{RESULTS}/run_summary/ecology/ecological-context.json"
ECOLOGY_JSON = ECOLOGY_AUTO_JSON if ECOLOGY_AUTO_BIRDCAST else ECOLOGY_SOURCE_JSON
ECOLOGY_ENABLED = as_bool(ECOLOGY_CONFIG.get("enabled", ECOLOGY_AUTO_BIRDCAST or Path(ECOLOGY_SOURCE_JSON).is_file()))
ECOLOGY_CACHE = str(Path(str(ECOLOGY_CONFIG.get("cache_dir", "~/.cache/wings/ecology"))).expanduser())
ECOLOGY_NIGHT_OFFSET = int(ECOLOGY_CONFIG.get("birdcast_night_offset", -1))
ECOLOGY_WEATHER_DAYS = int(ECOLOGY_CONFIG.get("weather_days", 30))
if not 1 <= ECOLOGY_WEATHER_DAYS <= 365:
    raise ValueError("ecological_context.weather_days must be between 1 and 365")
if ECOLOGY_NIGHT_OFFSET not in (-1, 0):
    raise ValueError("ecological_context.birdcast_night_offset must be -1 or 0")

# WINGS_DYNAMIC_PHENOLOGY_CONFIG_BEGIN
# Metadata-driven eBird Status & Trends reference annual cycle.
PHENOLOGY_CONFIG = config.get("phenology", {}) or {}
if not isinstance(PHENOLOGY_CONFIG, dict):
    raise ValueError("phenology must be a mapping")
PHENOLOGY_ENABLED = as_bool(PHENOLOGY_CONFIG.get("enabled", False))
PHENOLOGY_VERSION_YEAR = int(PHENOLOGY_CONFIG.get("version_year", 2023))
PHENOLOGY_RESOLUTION = str(PHENOLOGY_CONFIG.get("resolution", "27km")).strip().lower()
PHENOLOGY_REGIONAL_FALLBACK = str(PHENOLOGY_CONFIG.get("regional_fallback", "state")).strip().lower()
if PHENOLOGY_REGIONAL_FALLBACK not in {"none", "state"}:
    raise ValueError("phenology.regional_fallback must be one of: none, state")
if PHENOLOGY_RESOLUTION not in {"3km", "9km", "27km"}:
    raise ValueError("phenology.resolution must be one of: 3km, 9km, 27km")
PHENOLOGY_CACHE = Path(str(
    PHENOLOGY_CONFIG.get("cache_dir")
    or os.environ.get("WINGS_EBIRDST_CACHE")
    or "~/.cache/wings/ebirdst"
)).expanduser().resolve()
if Path(workflow.basedir).resolve() in (PHENOLOGY_CACHE, *PHENOLOGY_CACHE.parents):
    raise ValueError("phenology.cache_dir must be outside the WINGS repository")
PHENOLOGY_HOST_MAP = str(PHENOLOGY_CONFIG.get(
    "host_map_file", "resources/ebird_host_codes_2025.tsv"
))
if not Path(PHENOLOGY_HOST_MAP).is_absolute():
    PHENOLOGY_HOST_MAP = str(Path(workflow.basedir) / PHENOLOGY_HOST_MAP)
PHENOLOGY_TAXONOMY_FILE = str(PHENOLOGY_CONFIG.get("taxonomy_file") or "").strip()
if PHENOLOGY_TAXONOMY_FILE:
    PHENOLOGY_TAXONOMY_FILE = str(Path(PHENOLOGY_TAXONOMY_FILE).expanduser().resolve())
PHENOLOGY_OUTPUT = f"{RESULTS}/run_summary/phenology/wings_phenology.json"
# WINGS_DYNAMIC_PHENOLOGY_CONFIG_END

# WINGS_SIGNAL_SAMPLING_CONFIG_BEGIN
SURVEILLANCE_EFFORT_CONFIG = config.get("surveillance_effort", {}) or {}
if not isinstance(SURVEILLANCE_EFFORT_CONFIG, dict):
    raise ValueError("surveillance_effort must be a mapping")
SURVEILLANCE_EFFORT_FILE = config_path(
    "surveillance_effort_file",
    SURVEILLANCE_EFFORT_CONFIG.get("file", "resources/surveillance_effort.tsv"),
)
SURVEILLANCE_EFFORT_ENABLED = as_bool(
    SURVEILLANCE_EFFORT_CONFIG.get("enabled", Path(SURVEILLANCE_EFFORT_FILE).is_file())
)
# WINGS_SIGNAL_SAMPLING_CONFIG_END








# WINGS_GENOMIC_ECOLOGICAL_CONCORDANCE_CONFIG_BEGIN
# Zero-configuration, metadata-driven post-analysis research module.
# Ordinary users do not need a config block; overrides below are advanced only.
CONCORDANCE_CONFIG = config.get("genomic_ecological_concordance", {}) or {}
if not isinstance(CONCORDANCE_CONFIG, dict):
    raise ValueError("genomic_ecological_concordance must be a mapping")
RUN_CONCORDANCE = as_bool(CONCORDANCE_CONFIG.get(
    "enabled", RUN_SURVEILLANCE_EXPLORER and RUN_PHYLOGENY
))
CONCORDANCE_PERMUTATIONS = int(CONCORDANCE_CONFIG.get("permutations", 999))
CONCORDANCE_SEED = int(CONCORDANCE_CONFIG.get("seed", 20261001))
CONCORDANCE_MIN_UNIQUE_SAMPLES = int(CONCORDANCE_CONFIG.get("min_unique_samples", 8))
if CONCORDANCE_PERMUTATIONS < 0:
    raise ValueError("genomic_ecological_concordance.permutations must be >= 0")
if CONCORDANCE_MIN_UNIQUE_SAMPLES < 4:
    raise ValueError("genomic_ecological_concordance.min_unique_samples must be >= 4")
CONCORDANCE_DIR = f"{RESULTS}/run_summary/concordance"
CONCORDANCE_REPORT_EXPLORER_JSON = f"{RESULTS}/run_summary/surveillance_explorer.concordance.json"

# Existing WINGS ecological context is preferred. If none is enabled, the
# concordance module creates a run-specific ERA5 snapshot automatically.
ECOLOGY_EXPLICITLY_DISABLED = (
    "enabled" in ECOLOGY_CONFIG and not as_bool(ECOLOGY_CONFIG.get("enabled"))
)
CONCORDANCE_AUTO_WEATHER = as_bool(CONCORDANCE_CONFIG.get(
    "auto_weather", not ECOLOGY_EXPLICITLY_DISABLED
))
CONCORDANCE_WEATHER_CACHE = Path(str(
    CONCORDANCE_CONFIG.get("weather_cache_dir")
    or os.environ.get("WINGS_WEATHER_CACHE")
    or "~/.cache/wings/ecology-weather"
)).expanduser().resolve()
if Path(workflow.basedir).resolve() in (
    CONCORDANCE_WEATHER_CACHE, *CONCORDANCE_WEATHER_CACHE.parents
):
    raise ValueError("genomic_ecological_concordance.weather_cache_dir must be outside the WINGS repository")
CONCORDANCE_AUTO_ECOLOGY_JSON = f"{CONCORDANCE_DIR}/ecological-context.json"
CONCORDANCE_ECOLOGY_INPUT = (
    [ECOLOGY_JSON]
    if RUN_CONCORDANCE and ECOLOGY_ENABLED
    else [CONCORDANCE_AUTO_ECOLOGY_JSON]
    if RUN_CONCORDANCE and CONCORDANCE_AUTO_WEATHER
    else []
)

# Embedded phenology is preferred. Otherwise use an existing run-level file;
# with EBIRDST_ACCESS_KEY present, Snakemake may build the standard WINGS
# phenology output automatically using the existing phenology rule/defaults.
CONCORDANCE_AUTO_PHENOLOGY = as_bool(CONCORDANCE_CONFIG.get("auto_phenology", True))
CONCORDANCE_PHENOLOGY_INPUT = (
    [FROZEN_PHENOLOGY]
    if RUN_CONCORDANCE and FROZEN_PHENOLOGY
    else [PHENOLOGY_OUTPUT]
    if RUN_CONCORDANCE and (
        PHENOLOGY_ENABLED
        or Path(PHENOLOGY_OUTPUT).is_file()
        or (
            CONCORDANCE_AUTO_PHENOLOGY
            and bool(os.environ.get("EBIRDST_ACCESS_KEY"))
        )
    )
    else []
)
if RUN_CONCORDANCE and not RUN_SURVEILLANCE_EXPLORER:
    raise ValueError("genomic_ecological_concordance requires run_surveillance_explorer: true")
# Initial credential warning; species-specific cache checks occur in the builder.
if (PHENOLOGY_ENABLED or PHENOLOGY_OUTPUT in CONCORDANCE_PHENOLOGY_INPUT) and not FROZEN_PHENOLOGY and not os.environ.get("EBIRDST_ACCESS_KEY", "").strip():
    print("WARNING: Phenology downloads unavailable: EBIRDST_ACCESS_KEY is not set. "
          "Cached rasters remain usable; uncached species will be reported as "
          "'Unavailable: missing data/access key'. The workflow will continue.", file=sys.stderr)
# WINGS_GENOMIC_ECOLOGICAL_CONCORDANCE_CONFIG_END

# APHIS context uses a pinned local CSV; report builds never fetch live data.
OUTBREAK_CONFIG = config.get("outbreak_context", {}) or {}
if not isinstance(OUTBREAK_CONFIG, dict):
    raise ValueError("config key 'outbreak_context' must be a mapping")
APHIS_CSV = str(OUTBREAK_CONFIG.get("csv", "resources/aphis/hpai-wild-birds.csv"))
APHIS_PROVENANCE = str(OUTBREAK_CONFIG.get("provenance", str(Path(APHIS_CSV).with_suffix(".provenance.json"))))
OUTBREAK_ENABLED = as_bool(OUTBREAK_CONFIG.get("enabled", Path(APHIS_CSV).is_file()))

# eBird is opt-in; raw and cached EBD records stay outside the repository.
EBIRD_DECLARED = "ebird" in config
EBIRD_CONFIG = config.get("ebird", {}) or {}
if not isinstance(EBIRD_CONFIG, dict):
    raise ValueError("config key 'ebird' must be a mapping")
EBIRD_ENABLED = as_bool(EBIRD_CONFIG.get("enabled", False))
EBIRD_BUILD_CACHE = as_bool(EBIRD_CONFIG.get("build_cache", False))
# WINGS_EBIRD_PACKAGE_V1
# Explicit package modes never schedule original-download cache builders.
import runpy as _ebird_runpy
EBIRD_PACKAGE_API = _ebird_runpy.run_path(
    str(Path(workflow.basedir) / "scripts/ebird_context_package.py")
)
EBIRD_PACKAGE_MODE = str(EBIRD_CONFIG.get("mode", "legacy")).lower()
if EBIRD_PACKAGE_MODE not in {"legacy", "reuse", "off"}:
    raise ValueError("ebird.mode must be legacy, reuse, or off")
FROZEN_EBIRD_STATUS = frozen_reexecution_input("ebird_status")
EBIRD_PACKAGE_STATUS = None
if FROZEN_EBIRD_CONTEXT or FROZEN_EBIRD_STATUS:
    EBIRD_PACKAGE_MODE = "frozen"
    EBIRD_ENABLED = False
    EBIRD_BUILD_CACHE = False
    EBIRD_DECLARED = True
elif EBIRD_PACKAGE_MODE != "legacy":
    EBIRD_PACKAGE_STATUS = EBIRD_PACKAGE_API["resolve_context"](
        EBIRD_CONFIG, Path(METADATA_FILE), Path(workflow.basedir)
    )
    EBIRD_ENABLED = EBIRD_PACKAGE_STATUS["status"] == "READY"
    EBIRD_BUILD_CACHE = False
    EBIRD_DECLARED = True
    if EBIRD_PACKAGE_STATUS["status"] == "UNAVAILABLE":
        print("WARNING: eBird context unavailable: " + EBIRD_PACKAGE_STATUS["reason"], file=sys.stderr)
EBIRD_PACKAGE_REUSE = EBIRD_PACKAGE_MODE == "reuse"
EBIRD_STATUS_FILE = FROZEN_EBIRD_STATUS or f"{RESULTS}/run_summary/ebird/context_status.json"
EBIRD_STATUS_INPUT = [EBIRD_STATUS_FILE] if (EBIRD_PACKAGE_STATUS is not None or FROZEN_EBIRD_STATUS) else []

if EBIRD_BUILD_CACHE and not EBIRD_ENABLED:
    raise ValueError("ebird.build_cache requires ebird.enabled: true")

if EBIRD_ENABLED:
    if EBIRD_PACKAGE_REUSE:
        EBIRD_CACHE = Path(EBIRD_PACKAGE_STATUS["context_dir"])
        EBIRD_SOURCE = EBIRD_SAMPLING = ""
        EBIRD_RELEASE_DIR = EBIRD_CACHE
    else:
        EBIRD_CACHE = Path(str(EBIRD_CONFIG.get("cache_dir") or "")).expanduser().resolve()
        EBIRD_SOURCE = str(EBIRD_CONFIG.get("observations_file") or "")
        EBIRD_SAMPLING = str(EBIRD_CONFIG.get("sampling_file") or "")
        EBIRD_RELEASE_DIR = Path(str(EBIRD_CONFIG.get("release_dir") or "")).expanduser().resolve()
        if (not EBIRD_CONFIG.get("cache_dir") or not EBIRD_SAMPLING
                or not EBIRD_CONFIG.get("release_dir")):
            raise ValueError("eBird requires cache_dir, sampling_file, and release_dir")
        if EBIRD_BUILD_CACHE and not EBIRD_SOURCE:
            raise ValueError("ebird.build_cache requires observations_file")
        if not all(Path(str(EBIRD_CONFIG[key])).expanduser().is_absolute()
                   for key in ("cache_dir", "sampling_file", "release_dir")):
            raise ValueError("eBird paths must be absolute (use /Users/... instead of ~)")
        if EBIRD_BUILD_CACHE and not Path(EBIRD_SOURCE).expanduser().is_absolute():
            raise ValueError("ebird.observations_file must be an absolute path")
        if Path(workflow.basedir).resolve() in (EBIRD_CACHE, *EBIRD_CACHE.parents):
            raise ValueError("ebird.cache_dir must be outside the WINGS repository")
        if EBIRD_CACHE == EBIRD_RELEASE_DIR:
            raise ValueError("ebird.cache_dir must differ from release_dir")
        if Path(EBIRD_SAMPLING).expanduser().resolve() == EBIRD_CACHE / "sampling.txt":
            raise ValueError("ebird.sampling_file must be a source outside cache_dir")
        if EBIRD_RELEASE_DIR == Path(f"{RESULTS}/run_summary/ebird").resolve():
            raise ValueError("ebird.release_dir must differ from the output directory")
    EBIRD_DAYS = int(EBIRD_CONFIG.get("days", 30))
    if not 0 <= EBIRD_DAYS <= 365:
        raise ValueError("ebird.days must be between 0 and 365")
    EBIRD_RADIUS = EBIRD_CONFIG.get("radius_km")
    if EBIRD_RADIUS is not None:
        EBIRD_RADIUS = float(EBIRD_RADIUS)
        if not 0 < EBIRD_RADIUS <= 1000:
            raise ValueError("ebird.radius_km must be greater than 0 and at most 1000")
    EBIRD_MAP = EBIRD_CONFIG.get("host_map", {}) or {}
    if not isinstance(EBIRD_MAP, dict):
        raise ValueError("ebird.host_map must be a mapping of host codes to species names")
    EBIRD_HOST_MAP_FILE = str(EBIRD_CONFIG.get("host_map_file") or
                              "resources/ebird_host_codes_2025.tsv")
    if not Path(EBIRD_HOST_MAP_FILE).is_absolute():
        EBIRD_HOST_MAP_FILE = str(Path(workflow.basedir) / EBIRD_HOST_MAP_FILE)
    EBIRD_MAP_ARGS = " ".join(
        "--map " + shlex.quote(f"{code}={name}") for code, name in EBIRD_MAP.items()
    )
    if EBIRD_HOST_MAP_FILE:
        EBIRD_MAP_ARGS = ("--host-map " + shlex.quote(EBIRD_HOST_MAP_FILE)
                          + " " + EBIRD_MAP_ARGS)
    EBIRD_RADIUS_ARGS = f"--radius-km {EBIRD_RADIUS}" if EBIRD_RADIUS is not None else ""
    EBIRD_OBS_CACHE = str(EBIRD_CACHE / "observations.txt.gz")
    EBIRD_CATALOG = str(EBIRD_CACHE / "species_catalog.tsv")
    EBIRD_MANIFEST = str(EBIRD_CACHE / "cache_manifest.json")
    EBIRD_SED_CACHE = str(EBIRD_CACHE / "sampling.txt")
    EBIRD_SED_MANIFEST = str(EBIRD_CACHE / "sampling_manifest.json")
    EBIRD_OUTPUT = f"{RESULTS}/run_summary/ebird"
    EBIRD_RELEASE = (EBIRD_PACKAGE_STATUS["release"] if EBIRD_PACKAGE_REUSE
                     else str(EBIRD_CONFIG.get("release", "unspecified")))

VADR_IMAGE = str(config.get("vadr_image", "docker://staphb/vadr:1.7"))
VADR_RUNTIME = str(config.get("vadr_runtime", "auto")).strip().lower()
VADR_MKEY = str(config.get("vadr_mkey", "flu"))
VADR_THREADS = int(config.get("vadr_threads", 1))
VADR_FAIL_SOFT = as_bool(config.get("vadr_fail_soft", False))
VADR_MODEL_DIR = config_path(
    "vadr_model_dir",
    "resources/vadr-models/vadr-models-flu-1.7-1",
)
VADR_FORCEGENE = as_bool(config.get("vadr_forcegene", True))

# Rule-level threads can be overridden in config or by a Snakemake profile.
NANOPLOT_THREADS = int(config.get("nanoplot_threads", 1))
FASTPLONG_THREADS = int(config.get("fastplong_threads", 4))
IRMA_THREADS = int(config.get("irma_threads", 4))
MEDAKA_THREADS = int(config.get("medaka_threads", 2))
BLAST_THREADS = int(config.get("blast_threads", 2))

# Canonical influenza A segment families and deterministic reporting order.
SEGSET = {"PB2", "PB1", "PA", "NP", "MP", "NS"}
SEGMENT_ORDER = {
    "HA": 0,
    "NA": 1,
    "PB2": 2,
    "PB1": 3,
    "PA": 4,
    "NP": 5,
    "MP": 6,
    "NS": 7,
}

# Discover samples directly from the FASTQ files in reads_dir.
if not SAMPLES:
    print(
        f"WARNING: no *.fastq.gz files matched {READS!r}. "
        "Check reads_dir in config.yaml."
    )


# -----------------------------------------------------------------------------
# Stable normalized IRMA interface
# -----------------------------------------------------------------------------
SEGMENT_SEQUENCE = ("HA", "NA", "PB2", "PB1", "PA", "NP", "MP", "NS")


def ready_phylogeny_segments(wildcards):
    """Return only segments with enough QC-qualified sequences for a tree."""
    manifest = Path(
        str(checkpoints.phylogeny_ready_segments.get().output.manifest)
    )

    ready = set()

    with manifest.open(newline="", encoding="utf-8") as handle:
        for row in csv.DictReader(handle, delimiter="\t"):
            segment = str(row.get("segment", "")).strip().upper()
            status = str(row.get("status", "")).strip().upper()

            if status == "READY" and segment in SEGMENT_SEQUENCE:
                ready.add(segment)

    return [
        segment
        for segment in SEGMENT_SEQUENCE
        if segment in ready
    ]


def generated_phylogeny_tree_inputs(wildcards):
    """Return expected trees only for phylogeny-eligible segments."""
    return [
        str(
            Path(PHYLOGENY_DIR)
            / PHYLOGENY_PATTERN.format(segment=segment)
        )
        for segment in ready_phylogeny_segments(wildcards)
    ]


def surveillance_tree_inputs(_wildcards):
    """Return segment trees used by the Surveillance Explorer."""
    if not RUN_SURVEILLANCE_EXPLORER:
        return []

    if REFERENCE_ENABLED and REFERENCE_TREE_DIR:
        paths = [
            Path(REFERENCE_TREE_DIR)
            / REFERENCE_TREE_PATTERN.format(segment=segment)
            for segment in SEGMENT_SEQUENCE
        ]

        # Contextual trees generated by this workflow may not exist yet when
        # Snakemake constructs the DAG. Return their expected paths so the
        # upstream rules become explicit dependencies.
        if REFERENCE_BUILD_CONTEXTUAL:
            return [str(path) for path in paths]

        existing = [
            str(path)
            for path in paths
            if path.is_file() and path.stat().st_size
        ]
        if not existing:
            raise ValueError(
                "No contextual trees found in public_references.tree_dir"
            )
        return existing

    if RUN_PHYLOGENY:
        return generated_phylogeny_tree_inputs(_wildcards)

    paths = []
    for segment in SEGMENT_SEQUENCE:
        candidate = (
            Path(PHYLOGENY_DIR)
            / PHYLOGENY_PATTERN.format(segment=segment)
        )
        if candidate.is_file() and candidate.stat().st_size > 0:
            paths.append(str(candidate))
    return paths


def irma_segments_dir(wildcards):
    """Return the normalized segment directory after the IRMA checkpoint."""
    return str(checkpoints.normalize_irma_outputs.get(sample=wildcards.sample).output.segments)


def irma_manifest_path(wildcards):
    """Return the normalized IRMA manifest after the checkpoint."""
    return str(checkpoints.normalize_irma_outputs.get(sample=wildcards.sample).output.manifest)


def _manifest_rows(wildcards):
    manifest = Path(irma_manifest_path(wildcards))
    if not manifest.is_file():
        return []
    with manifest.open(encoding="utf-8", errors="replace") as handle:
        return list(csv.DictReader(handle, delimiter="\t"))


def segments_for_sample(wildcards):
    """Return segments with both a normalized FASTA and BAM."""
    segments_dir = Path(irma_segments_dir(wildcards))
    ready = []
    for row in _manifest_rows(wildcards):
        segment = row.get("segment", "")
        if row.get("status") != "READY" or segment not in SEGMENT_SEQUENCE:
            continue
        fasta = segments_dir / segment / "consensus.fasta"
        bam = segments_dir / segment / "alignment.bam"
        if fasta.is_file() and fasta.stat().st_size > 0 and bam.is_file() and bam.stat().st_size > 0:
            ready.append(segment)
    return sorted(ready, key=lambda segment: SEGMENT_SEQUENCE.index(segment))


def run_medaka_status_inputs(_wildcards, status_filename):
    """Schedule report statuses only for normalized, available segments.

    Use the IRMA checkpoint for each sample so Snakemake re-evaluates these
    inputs after assembly. QC-failed but available segments remain included;
    truly absent segments remain represented in the coverage summary.
    """
    return [
        f"{RESULTS}/{sample}/medaka/{segment}/{status_filename}"
        for sample in SAMPLES
        for segment in segments_for_sample(SimpleNamespace(sample=sample))
    ]


def bam_path(wildcards):
    path = Path(irma_segments_dir(wildcards)) / wildcards.segment / "alignment.bam"
    if not path.is_file():
        raise ValueError(
            f"No normalized BAM found for sample={wildcards.sample}, "
            f"segment={wildcards.segment}: {path}"
        )
    return str(path)


def fasta_path(wildcards):
    path = Path(irma_segments_dir(wildcards)) / wildcards.segment / "consensus.fasta"
    if not path.is_file():
        raise ValueError(
            f"No normalized FASTA found for sample={wildcards.sample}, "
            f"segment={wildcards.segment}: {path}"
        )
    return str(path)


def optional_genoflu_input(wildcards):
    """Schedule GenoFLU output only when GenoFLU is enabled."""
    if RUN_GENOFLU:
        return f"{RESULTS}/{wildcards.sample}/genoflu/GenoFLU.tsv"
    return []


def optional_vadr_log_input(wildcards):
    """Schedule the VADR log only when VADR is enabled."""
    if RUN_VADR:
        return f"{RESULTS}/{wildcards.sample}/vadr/{wildcards.sample}.vadr.log"
    return []


def blast_db_files(_wildcards):
    """Stage all files belonging to the configured BLAST database prefix."""
    prefix = Path(BLAST_DB)
    files = sorted(prefix.parent.glob(f"{prefix.name}.*"), key=lambda path: path.name)
    if not files:
        raise ValueError(
            f"No BLAST database files found for prefix {BLAST_DB!r}. "
            "Build the database or update blast_db in config.yaml."
        )
    return [str(path) for path in files]


# -----------------------------------------------------------------------------
# Sample metadata
# -----------------------------------------------------------------------------
rule validate_metadata:
    input:
        metadata=METADATA_FILE
    output:
        validated=f"{RESULTS}/metadata/validated_metadata.tsv",
        report=f"{RESULTS}/metadata/metadata_validation.tsv"
    params:
        samples=",".join(SAMPLES),
        require_all_samples="true" if METADATA_REQUIRE_ALL else "false"
    conda:
        "envs/py-tools.yaml"
    script:
        "scripts/validate_metadata.py"


rule sample_metadata:
    input:
        metadata=f"{RESULTS}/metadata/validated_metadata.tsv"
    output:
        tsv=f"{RESULTS}/{{sample}}/metadata/{{sample}}.metadata.tsv"
    conda:
        "envs/py-tools.yaml"
    script:
        "scripts/extract_sample_metadata.py"


# -----------------------------------------------------------------------------
# Final targets
# -----------------------------------------------------------------------------
# WINGS_AMINO_ACIDS_CONFIG_V1_BEGIN
AA_ENABLED = as_bool(config.get("run_amino_acids", True))
AA_PANEL = str(Path(str(config.get("amino_acid_reference_panel", "resources/amino_acids/reference_panel.json"))).expanduser())
AA_EVIDENCE = str(Path(str(config.get("amino_acid_evidence", "resources/amino_acids/evidence.json"))).expanduser())
AA_MIN_IDENTITY = float(config.get("amino_acid_min_identity", 0.90))
AA_MIN_COVERAGE = float(config.get("amino_acid_min_coverage", 0.90))
# WINGS_AMINO_ACIDS_CONFIG_V1_END

FINAL_TARGETS = [
    f"{RESULTS}/run_summary/amino_acids/report.html",
    f"{RESULTS}/metadata/validated_metadata.tsv",
    f"{RESULTS}/metadata/metadata_validation.tsv",
    expand(f"{RESULTS}/{{sample}}/metadata/{{sample}}.metadata.tsv", sample=SAMPLES),
    expand(f"{RESULTS}/{{sample}}/irma/project", sample=SAMPLES),
    expand(f"{RESULTS}/{{sample}}/irma/manifest.tsv", sample=SAMPLES),
    expand(f"{RESULTS}/{{sample}}/coverage/coverage.tsv", sample=SAMPLES),
    expand(f"{RESULTS}/{{sample}}/summary/blast_top_hits.csv", sample=SAMPLES),
    expand(
        f"{RESULTS}/{{sample}}/merged/consensus_all_segments.fasta",
        sample=SAMPLES,
    ),
    expand(
        f"{RESULTS}/{{sample}}/summary/{{sample}}.sample_summary.tsv",
        sample=SAMPLES,
    ),
    expand(
        f"{RESULTS}/{{sample}}/summary/{{sample}}.sample_summary.html",
        sample=SAMPLES,
    ),
]

if RUN_NANOPLOT:
    FINAL_TARGETS.extend(
        expand(
            f"{RESULTS}/{{sample}}/nanoplot/done.txt",
            sample=SAMPLES,
        )
    )

if RUN_GENOFLU:
    FINAL_TARGETS.extend(
        expand(
            f"{RESULTS}/{{sample}}/genoflu/GenoFLU.tsv",
            sample=SAMPLES,
        )
    )

if RUN_VADR:
    FINAL_TARGETS.extend(
        [
            expand(
                f"{RESULTS}/{{sample}}/vadr/{{sample}}.vadr_summary.tsv",
                sample=SAMPLES,
            ),
            expand(
                f"{RESULTS}/{{sample}}/vadr/{{sample}}.vadr.done",
                sample=SAMPLES,
            ),
        ]
    )

if RUN_PHYLOGENY:
    FINAL_TARGETS.append(
        f"{RESULTS}/run_summary/phylogeny/complete.done"
    )

if RUN_SUMMARY:
    FINAL_TARGETS.extend([
        f"{RESULTS}/run_summary/run_summary.html",
        f"{RESULTS}/run_summary/run_provenance.tsv",
        f"{RESULTS}/run_summary/run_provenance.json",
        REPLAY_ARCHIVE_CURRENT,
        HISTORICAL_BASELINE_JSON,
        INTERPRETATION_STABILITY_JSON,
        INTERPRETATION_STABILITY_TSV,
        VARIANT_STABILITY_TSV,
    ])











# WINGS_GENOMIC_ECOLOGICAL_CONCORDANCE_TARGETS_BEGIN
if RUN_CONCORDANCE:
    FINAL_TARGETS.extend([
        f"{CONCORDANCE_DIR}/sample_features.tsv",
        f"{CONCORDANCE_DIR}/pairs.tsv",
        f"{CONCORDANCE_DIR}/models.tsv",
        f"{CONCORDANCE_DIR}/concordance.json",
    ])
# WINGS_GENOMIC_ECOLOGICAL_CONCORDANCE_TARGETS_END



include: "rules/phylodynamics.smk"

# Freeze the completed analytical target set before adding the interpretation
# archive itself. This ensures archival occurs only after the scientific
# outputs for the run are complete.
INTERPRETATION_ARCHIVE_INPUTS = list(FINAL_TARGETS)

if RUN_SUMMARY:
    FINAL_TARGETS.extend([
        INTERPRETATION_ARCHIVE_CURRENT,
        f"{RESULTS}/wings_report_bundle.wings",
    ])


rule all:
    input:
        FINAL_TARGETS
    default_target: True

# -----------------------------------------------------------------------------
# NanoPlot
# -----------------------------------------------------------------------------
rule nanoplot:
    input:
        fastq=lambda wildcards: SAMPLE_FASTQ[wildcards.sample]
    output:
        done=touch(f"{RESULTS}/{{sample}}/nanoplot/done.txt")
    log:
        f"{RESULTS}/{{sample}}/nanoplot/nanoplot.log"
    conda:
        "envs/nanoplot.yaml"
    threads:
        NANOPLOT_THREADS
    resources:
        kaleido=1
    params:
        install_chrome="true" if NANOPLOT_INSTALL_CHROME else "false"
    shell:
        r"""
        set -euo pipefail
        mkdir -p "$(dirname {output.done:q})"
        exec > >(tee -a {log:q}) 2>&1

        if [[ {params.install_chrome:q} == "true" ]]; then
            python - <<'PY'
try:
    from choreographer.cli._cli_utils import get_chrome_sync
    get_chrome_sync()
except Exception as exc:
    print(f"Chrome setup skipped: {{exc}}")
PY
        fi

        NanoPlot \
            --fastq {input.fastq:q} \
            --threads {threads} \
            --tsv_stats \
            -o "$(dirname {output.done:q})" \
            -p {wildcards.sample:q}

        echo done > {output.done:q}
        """


# -----------------------------------------------------------------------------
# Porechop
# -----------------------------------------------------------------------------
rule porechop:
    input:
        fastq=lambda wildcards: SAMPLE_FASTQ[wildcards.sample],
        runner="scripts/run_porechop_accelerated.py",
        installed_runner="scripts/run_porechop_abi.py",
        counter_build=([PORECHOP_COUNTER_BUILD] if PORECHOP_COUNTER_BUILD else [])
    output:
        trimmed=f"{RESULTS}/{{sample}}/porechop/trimmed.fastq"
    log:
        f"{RESULTS}/{{sample}}/porechop/porechop.log"
    conda:
        "envs/porechop.yaml"
    threads:
        max(1, int(config.get("porechop_threads", 1)))
    resources:
        mem_mb=int(config.get("porechop_mem_mb", 64000)),
        time_min=int(config.get("porechop_time_min", 240))
    params:
        accelerated=int(bool(PORECHOP_COUNTER_BUILD)),
        installed_abi=int(PORECHOP_CMD == "porechop_abi"),
        adapter_search_threads=max(1, int(config.get("porechop_adapter_search_threads", 1)))
    shell:
        r"""
        set -euo pipefail
        mkdir -p "$(dirname {output.trimmed:q})"
        exec > >(tee -a {log:q}) 2>&1
        if [ {params.accelerated} -eq 1 ]; then
            python {input.runner:q} \
              --counter-build {input.counter_build:q} \
              --threads {threads} \
              --adapter-search-threads {params.adapter_search_threads} \
              --input {input.fastq:q} \
              --output {output.trimmed:q}
        elif [ {params.installed_abi} -eq 1 ]; then
            python {input.installed_runner:q} --threads {threads} \
              --input {input.fastq:q} --output {output.trimmed:q}
        else
            {PORECHOP_CMD} -abi --threads {threads} -i {input.fastq:q} -o {output.trimmed:q}
        fi
        """


# -----------------------------------------------------------------------------
# fastplong
# -----------------------------------------------------------------------------
rule fastplong:
    input:
        trimmed=f"{RESULTS}/{{sample}}/porechop/trimmed.fastq"
    output:
        filtered=f"{RESULTS}/{{sample}}/fastplong/filtered.fastq.gz",
        html=f"{RESULTS}/{{sample}}/fastplong/report.html",
        json=f"{RESULTS}/{{sample}}/fastplong/report.json"
    log:
        f"{RESULTS}/{{sample}}/fastplong/fastplong.log"
    conda:
        "envs/fastplong.yaml"
    threads:
        FASTPLONG_THREADS
    params:
        mean_quality=FASTPLONG_MEAN_QUAL,
        minimum_length=FASTPLONG_MIN_LENGTH
    shell:
        r"""
        set -euo pipefail
        mkdir -p "$(dirname {output.filtered:q})"
        exec > >(tee -a {log:q}) 2>&1

        fastplong \
            -i {input.trimmed:q} \
            -o {output.filtered:q} \
            --mean_qual {params.mean_quality} \
            --length_required {params.minimum_length} \
            --disable_adapter_trimming \
            -h {output.html:q} \
            --thread {threads} \
            -j {output.json:q}
        """


# -----------------------------------------------------------------------------
# Rename FASTQ reads with seqtk
# -----------------------------------------------------------------------------
rule seqtk_rename:
    input:
        filtered=f"{RESULTS}/{{sample}}/fastplong/filtered.fastq.gz"
    output:
        renamed=f"{RESULTS}/{{sample}}/fastplong/filtered_renamed.fastq.gz"
    log:
        f"{RESULTS}/{{sample}}/fastplong/seqtk_rename.log"
    conda:
        "envs/seqtk.yaml"
    threads:
        1
    shell:
        r"""
        set -euo pipefail
        mkdir -p "$(dirname {output.renamed:q})"
        exec > >(tee -a {log:q}) 2>&1
        seqtk rename {input.filtered:q} | gzip -c > {output.renamed:q}
        """


# -----------------------------------------------------------------------------
# IRMA
#
# Runtime selection:
#   auto        -> Apptainer, Singularity, Docker, then local IRMA
#   apptainer   -> require apptainer
#   singularity -> require singularity
#   docker      -> require Docker
#   local       -> require IRMA on PATH
# -----------------------------------------------------------------------------
rule irma:
    input:
        renamed=f"{RESULTS}/{{sample}}/fastplong/filtered_renamed.fastq.gz"
    output:
        project=directory(f"{RESULTS}/{{sample}}/irma/project")
    log:
        f"{RESULTS}/{{sample}}/irma/irma.log"
    threads:
        IRMA_THREADS
    params:
        image=IRMA_IMAGE,
        module=IRMA_MODULE,
        runtime=IRMA_RUNTIME
    run:
        input_path = Path(str(input.renamed)).resolve()
        project_path = Path(str(output.project)).resolve()
        log_path = Path(str(log[0])).resolve()

        project_path.parent.mkdir(parents=True, exist_ok=True)
        log_path.parent.mkdir(parents=True, exist_ok=True)

        if project_path.exists():
            shutil.rmtree(project_path)

        runtime = str(params.runtime).lower()
        allowed = {"auto", "apptainer", "singularity", "docker", "local"}
        if runtime not in allowed:
            raise ValueError(
                f"Unsupported irma_runtime={runtime!r}; choose one of {sorted(allowed)}"
            )

        if runtime == "auto":
            if shutil.which("apptainer"):
                runtime = "apptainer"
            elif shutil.which("singularity"):
                runtime = "singularity"
            elif shutil.which("docker"):
                runtime = "docker"
            elif shutil.which("IRMA"):
                runtime = "local"
            else:
                raise RuntimeError(
                    "No IRMA runtime found. Install Apptainer/Singularity, Docker, "
                    "or IRMA locally; alternatively set irma_runtime in config.yaml."
                )

        mount_root = Path(
            os.path.commonpath([str(input_path.parent), str(project_path.parent)])
        )

        if runtime in {"apptainer", "singularity"}:
            executable = shutil.which(runtime)
            if executable is None:
                raise RuntimeError(f"Requested {runtime}, but it is not on PATH")
            command = [
                executable,
                "exec",
                "--bind",
                f"{mount_root}:{mount_root}",
                str(params.image),
                "IRMA",
                str(params.module),
                str(input_path),
                str(project_path),
            ]
        elif runtime == "docker":
            executable = shutil.which("docker")
            if executable is None:
                raise RuntimeError("Requested Docker, but docker is not on PATH")
            docker_image = str(params.image)
            if docker_image.startswith("docker://"):
                docker_image = docker_image[len("docker://"):]
            command = [
                executable,
                "run",
                "--rm",
                # Keep bind-mounted outputs owned by the process running Snakemake.
                "--user", f"{os.getuid()}:{os.getgid()}",
                "--env", "HOME=/tmp",
                "--env", "TMPDIR=/tmp",
                "-v",
                f"{mount_root}:{mount_root}",
                "-w",
                str(mount_root),
                docker_image,
                "IRMA",
                str(params.module),
                str(input_path),
                str(project_path),
            ]
        else:
            executable = shutil.which("IRMA")
            if executable is None:
                raise RuntimeError("Requested local IRMA, but IRMA is not on PATH")
            command = [
                executable,
                str(params.module),
                str(input_path),
                str(project_path),
            ]

        def remove_partial_project():
            if project_path.exists():
                shutil.rmtree(project_path, ignore_errors=True)

        with log_path.open("w") as log_handle:
            log_handle.write(f"IRMA runtime: {runtime}\n")
            log_handle.write("Command: " + shlex.join(command) + "\n\n")
            log_handle.flush()
            try:
                subprocess.run(
                    command,
                    check=True,
                    stdout=log_handle,
                    stderr=subprocess.STDOUT,
                )
            except subprocess.CalledProcessError as exc:
                log_handle.write(
                    f"\nESCAPE_STATUS=IRMA_EXECUTION_FAILED\n"
                    f"IRMA_RETURN_CODE={exc.returncode}\n"
                )
                log_handle.flush()
                remove_partial_project()
                raise RuntimeError(
                    f"IRMA failed for sample {wildcards.sample} with return code "
                    f"{exc.returncode}. See {log_path}."
                ) from exc

        # IRMA can occasionally return exit code 0 even when an internal process
        # was killed or no QC-passing reads were available. Treat those messages
        # as execution failures so infrastructure problems cannot be reported
        # downstream as biological negatives.
        log_text = log_path.read_text(encoding="utf-8", errors="replace")
        fatal_patterns = {
            "process killed": r"(?im)^.*\bKilled\b.*$",
            "no QC-passing data": r"(?i)found no QC[’']?d data",
            "out of memory": r"(?i)(out of memory|oom-kill|oom killed|cannot allocate memory)",
            "segmentation fault": r"(?i)segmentation fault",
        }
        fatal_matches = [
            label for label, pattern in fatal_patterns.items()
            if re.search(pattern, log_text)
        ]
        if fatal_matches:
            with log_path.open("a") as log_handle:
                log_handle.write(
                    "\nESCAPE_STATUS=IRMA_INTERNAL_FAILURE\n"
                    "ESCAPE_FAILURE_REASONS=" + ", ".join(fatal_matches) + "\n"
                )
            remove_partial_project()
            raise RuntimeError(
                f"IRMA reported an internal failure for sample {wildcards.sample}: "
                f"{', '.join(fatal_matches)}. See {log_path}."
            )

        if not project_path.is_dir():
            raise RuntimeError(
                f"IRMA did not create the expected project directory for "
                f"sample {wildcards.sample}. See {log_path}."
            )

        with log_path.open("a") as log_handle:
            log_handle.write("\nESCAPE_STATUS=IRMA_COMPLETED\n")


# -----------------------------------------------------------------------------
# Normalize IRMA outputs
#
# This is intentionally a checkpoint separate from the expensive IRMA assembly.
# Changes to normalization or candidate-selection logic therefore rerun only
# normalization and downstream analysis, while the completed IRMA project is reused.
# -----------------------------------------------------------------------------
checkpoint normalize_irma_outputs:
    input:
        project=f"{RESULTS}/{{sample}}/irma/project",
        normalizer="scripts/normalize_irma_outputs.py"
    output:
        segments=directory(f"{RESULTS}/{{sample}}/irma/segments"),
        manifest=f"{RESULTS}/{{sample}}/irma/manifest.tsv"
    log:
        f"{RESULTS}/{{sample}}/irma/normalize.log"
    params:
        sample=lambda wildcards: wildcards.sample
    conda:
        "envs/pysam.yaml"
    script:
        "scripts/run_normalize_irma_checkpoint.py"

# -----------------------------------------------------------------------------
# Pre-polishing segment QC
#
# The legacy coverage_flags path is retained for compatibility, but the flag now
# represents the overall segment QC decision: coverage + expected length +
# consensus N content.
# -----------------------------------------------------------------------------
rule check_coverage:
    input:
        segments_dir=irma_segments_dir,
        manifest=irma_manifest_path
    output:
        flag=f"{RESULTS}/{{sample}}/coverage_flags/{{segment}}.flag",
        stats=f"{RESULTS}/{{sample}}/coverage_stats/{{segment}}.tsv"
    params:
        min_median_depth=COVERAGE_MIN,
        min_breadth=COVERAGE_MIN_BREADTH,
        max_n_fraction=SEGMENT_MAX_N_FRACTION,
        expected_length_min=lambda wildcards: SEGMENT_EXPECTED_LENGTHS[wildcards.segment][0],
        expected_length_max=lambda wildcards: SEGMENT_EXPECTED_LENGTHS[wildcards.segment][1]
    conda:
        "envs/coverage.yaml"
    script:
        "scripts/check_coverage.py"


# -----------------------------------------------------------------------------
# Per-sample segment QC summary
# -----------------------------------------------------------------------------
rule coverage_table:
    input:
        manifest=irma_manifest_path,
        flags=lambda wildcards: [
            f"{RESULTS}/{wildcards.sample}/coverage_flags/{segment}.flag"
            for segment in SEGMENT_SEQUENCE
        ],
        stats=lambda wildcards: [
            f"{RESULTS}/{wildcards.sample}/coverage_stats/{segment}.tsv"
            for segment in SEGMENT_SEQUENCE
        ]
    output:
        tsv=f"{RESULTS}/{{sample}}/coverage/coverage.tsv"
    conda:
        "envs/pysam.yaml"
    script:
        "scripts/coverage_table.py"


# -----------------------------------------------------------------------------
# Resolve Medaka model from original FASTQ metadata
# -----------------------------------------------------------------------------
rule resolve_medaka_model:
    input:
        fastq=lambda wildcards: SAMPLE_FASTQ[wildcards.sample],
        resolver="scripts/resolve_medaka_model.py"
    output:
        model=f"{RESULTS}/{{sample}}/medaka/model.tsv"
    log:
        f"{RESULTS}/{{sample}}/medaka/resolve_model.log"
    params:
        max_records=MEDAKA_MODEL_RECORDS
    conda:
        "envs/py-tools.yaml"
    shell:
        r"""
        set -euo pipefail
        mkdir -p "$(dirname {output.model:q})"

        # `set -e` is relaxed only around the resolver so its exit code can be
        # inspected. `if cmd; then` would collapse every non-zero code into one
        # branch, which is what previously hid unrelated failures.
        set +e
        python {input.resolver:q} \
            --fastq {input.fastq:q} \
            --output {output.model:q} \
            --max-records {params.max_records} \
            > {log:q} 2>&1
        resolver_status=$?
        set -e

        if [[ $resolver_status -eq 0 ]]; then
            echo "RESOLUTION=fastq_metadata" >> {log:q}
        elif [[ $resolver_status -eq 3 ]]; then
            echo "RESOLUTION=unavailable" >> {log:q}
            echo "No basecall_model_version_id in the first {params.max_records} records." >> {log:q}
            echo "Set medaka_model in config.yaml to polish reads from public archives." >> {log:q}
            printf 'fastq\tbasecaller_model\tmedaka_consensus_selector\tmedaka_variant_selector\trecords_with_model\n%s\t\t\t\t0\n' \
                {input.fastq:q} > {output.model:q}
        else
            echo "RESOLUTION=failed (exit $resolver_status)" >> {log:q}
            exit $resolver_status
        fi

        test -s {output.model:q}
        """


# -----------------------------------------------------------------------------
# Medaka inference
# -----------------------------------------------------------------------------
rule medaka_inference:
    input:
        bam=bam_path,
        fasta=fasta_path,
        flag=f"{RESULTS}/{{sample}}/coverage_flags/{{segment}}.flag",
        # Resolving the model from FASTQ headers is unnecessary, and the header
        # fields are often absent, when the model is asserted in config.
        model=(
            []
            if MEDAKA_MODEL
            else f"{RESULTS}/{{sample}}/medaka/model.tsv"
        )
    output:
        features=f"{RESULTS}/{{sample}}/medaka/{{segment}}/features.hdf",
        status=f"{RESULTS}/{{sample}}/medaka/{{segment}}/inference.status.tsv"
    log:
        f"{RESULTS}/{{sample}}/medaka/{{segment}}/medaka_inference.log"
    conda:
        "envs/medaka.yaml"
    threads:
        MEDAKA_THREADS
    resources:
        mem_mb=int(config.get("medaka_inference_mem_mb", 16000)),
        time_min=int(config.get("medaka_inference_time_min", 240))
    params:
        model_override=MEDAKA_MODEL or "",
        use_override="true" if MEDAKA_MODEL else "false",
        model_table=lambda wildcards: f"{RESULTS}/{wildcards.sample}/medaka/model.tsv",
        fail_soft="true" if MEDAKA_FAIL_SOFT else "false"
    shell:
        r"""
        set -euo pipefail
        mkdir -p "$(dirname {output.features:q})"

        # Model resolution is tiered so that the provenance records how the
        # model was determined, not only which model was used:
        #   config_override -> asserted by the user
        #   fastq_metadata  -> inferred from basecaller headers
        #   unavailable     -> neither; polishing is skipped, not failed
        if [[ {params.use_override:q} == "true" ]]; then
            model={params.model_override:q}
            model_source="config_override"
        elif [[ -s {params.model_table:q} ]]; then
            model="$(awk -F '\t' 'NR == 2 {{print $3}}' {params.model_table:q})"
            model_source="fastq_metadata"
        else
            model=""
            model_source="unavailable"
        fi

        if [[ -z "$model" ]]; then
            model_source="unavailable"
            echo "No Medaka model could be resolved for this sample." > {log:q}
            echo "Set medaka_model in config.yaml to polish archived reads." >> {log:q}
            : > {output.features:q}
            echo -e "status\tmodel_source\tmodel\treason\nSKIPPED_NO_MODEL\t$model_source\t\tno_basecall_model_available" > {output.status:q}
            exit 0
        fi

        echo "Medaka consensus selector: $model" > {log:q}
        echo "Medaka model source: $model_source" >> {log:q}

        if ! grep -q '^PASS$' {input.flag:q}; then
            echo "Segment did not pass segment QC; Medaka inference skipped." >> {log:q}
            : > {output.features:q}
            echo -e "status\tmodel_source\tmodel\treason\nSKIPPED_QC\t$model_source\t$model\tsegment_qc_failed" > {output.status:q}
        elif medaka inference {input.bam:q} {output.features:q} \
                --threads {threads} \
                --model "$model" \
                >> {log:q} 2>&1 && [[ -s {output.features:q} ]]; then
            echo -e "status\tmodel_source\tmodel\treason\nSUCCESS\t$model_source\t$model\tinference_completed" > {output.status:q}
        elif [[ {params.fail_soft:q} == "true" ]]; then
            echo "Medaka inference failed; continuing with explicit FAILED status because medaka_fail_soft=true." >> {log:q}
            : > {output.features:q}
            echo -e "status\tmodel_source\tmodel\treason\nFAILED\t$model_source\t$model\tmedaka_inference_failed" > {output.status:q}
        else
            echo "Medaka inference failed and medaka_fail_soft=false." >> {log:q}
            exit 1
        fi
        """


# -----------------------------------------------------------------------------
# Medaka consensus
# -----------------------------------------------------------------------------
rule medaka_consensus:
    input:
        features=f"{RESULTS}/{{sample}}/medaka/{{segment}}/features.hdf",
        inference_status=f"{RESULTS}/{{sample}}/medaka/{{segment}}/inference.status.tsv",
        fasta=fasta_path,
        flag=f"{RESULTS}/{{sample}}/coverage_flags/{{segment}}.flag"
    output:
        consensus=f"{RESULTS}/{{sample}}/medaka/{{segment}}/consensus.fasta",
        status=f"{RESULTS}/{{sample}}/medaka/{{segment}}/consensus.status.tsv"
    log:
        f"{RESULTS}/{{sample}}/medaka/{{segment}}/medaka_sequence.log"
    conda:
        "envs/medaka.yaml"
    threads:
        MEDAKA_THREADS
    params:
        fail_soft="true" if MEDAKA_FAIL_SOFT else "false"
    shell:
        r"""
        set -euo pipefail
        mkdir -p "$(dirname {output.consensus:q})"

        inference_status="$(awk -F '\t' 'NR == 2 {{print $1}}' {input.inference_status:q})"

        if ! grep -q '^PASS$' {input.flag:q}; then
            echo "Segment did not pass segment QC; consensus skipped." > {log:q}
            : > {output.consensus:q}
            echo -e "status\tconsensus_source\treason\nSKIPPED_QC\tNONE\tsegment_qc_failed" > {output.status:q}
        elif [[ "$inference_status" == "SUCCESS" && -s {input.features:q} ]]; then
            if medaka sequence \
                --threads {threads} \
                {input.features:q} \
                {input.fasta:q} \
                {output.consensus:q} \
                > {log:q} 2>&1 && [[ -s {output.consensus:q} ]]; then
                echo -e "status\tconsensus_source\treason\nSUCCESS\tMEDAKA\tpolishing_completed" > {output.status:q}
            elif [[ {params.fail_soft:q} == "true" ]]; then
                echo "Medaka polishing failed; falling back to the QC-passing IRMA consensus because medaka_fail_soft=true." >> {log:q}
                cp {input.fasta:q} {output.consensus:q}
                echo -e "status\tconsensus_source\treason\nFAILED\tIRMA_FALLBACK\tmedaka_consensus_failed" > {output.status:q}
            else
                echo "Medaka polishing failed and medaka_fail_soft=false." >> {log:q}
                exit 1
            fi
        elif [[ "$inference_status" == "FAILED" && {params.fail_soft:q} == "true" ]]; then
            echo "Medaka inference failed; falling back to the QC-passing IRMA consensus because medaka_fail_soft=true." > {log:q}
            cp {input.fasta:q} {output.consensus:q}
            echo -e "status\tconsensus_source\treason\nFAILED\tIRMA_FALLBACK\tmedaka_inference_failed" > {output.status:q}
        elif [[ "$inference_status" == "FAILED" ]]; then
            echo "Medaka inference failed and medaka_fail_soft=false." > {log:q}
            exit 1
        elif [[ "$inference_status" == "SKIPPED_NO_MODEL" ]]; then
            echo "No Medaka model was available; using the QC-passing IRMA consensus unpolished." > {log:q}
            cp {input.fasta:q} {output.consensus:q}
            echo -e "status\tconsensus_source\treason\nUNPOLISHED\tIRMA_FALLBACK\tmedaka_model_unavailable" > {output.status:q}
        elif [[ "$inference_status" == "SKIPPED_QC" ]]; then
            echo "Medaka inference was skipped because segment QC failed; no consensus generated." > {log:q}
            : > {output.consensus:q}
            echo -e "status\tconsensus_source\treason\nSKIPPED_QC\tNONE\tinference_skipped_qc" > {output.status:q}
        elif [[ {params.fail_soft:q} == "true" ]]; then
            echo "Medaka inference status or features were invalid; falling back to the QC-passing IRMA consensus because medaka_fail_soft=true." > {log:q}
            cp {input.fasta:q} {output.consensus:q}
            echo -e "status\tconsensus_source\treason\nFAILED\tIRMA_FALLBACK\tinvalid_inference_state" > {output.status:q}
        else
            echo "Medaka inference status or features were invalid and medaka_fail_soft=false." > {log:q}
            exit 1
        fi
        """


# -----------------------------------------------------------------------------
# Medaka VCF
# -----------------------------------------------------------------------------
rule medaka_vcf:
    input:
        features=f"{RESULTS}/{{sample}}/medaka/{{segment}}/features.hdf",
        inference_status=f"{RESULTS}/{{sample}}/medaka/{{segment}}/inference.status.tsv",
        fasta=fasta_path,
        flag=f"{RESULTS}/{{sample}}/coverage_flags/{{segment}}.flag"
    output:
        vcf=f"{RESULTS}/{{sample}}/medaka/{{segment}}/variants.vcf",
        status=f"{RESULTS}/{{sample}}/medaka/{{segment}}/variants.status.tsv"
    log:
        f"{RESULTS}/{{sample}}/medaka/{{segment}}/medaka_variant.log"
    conda:
        "envs/medaka.yaml"
    threads:
        1
    resources:
        mem_mb=int(config.get("medaka_variant_mem_mb", 8000)),
        time_min=int(config.get("medaka_variant_time_min", 60))
    params:
        fail_soft="true" if MEDAKA_FAIL_SOFT else "false"
    shell:
        r"""
        set -euo pipefail
        mkdir -p "$(dirname {output.vcf:q})"

        medaka --version >> {log:q} 2>&1 || true
        python -c "import medaka; print('python medaka __version__ =', getattr(medaka, '__version__', '<no __version__>'))" \
            >> {log:q} 2>&1 || true

        inference_status="$(awk -F '\t' 'NR == 2 {{print $1}}' {input.inference_status:q})"

        if ! grep -q '^PASS$' {input.flag:q}; then
            echo "Segment did not pass segment QC; VCF generation skipped." >> {log:q}
            : > {output.vcf:q}
            echo -e "status\treason\nSKIPPED_QC\tsegment_qc_failed" > {output.status:q}
        elif [[ "$inference_status" == "FAILED" ]]; then
            echo "Medaka inference failed; VCF generation skipped." >> {log:q}
            : > {output.vcf:q}
            echo -e "status\treason\nFAILED\tmedaka_inference_failed" > {output.status:q}
        elif [[ "$inference_status" == "SUCCESS" && -s {input.features:q} ]]; then
            rm -f {output.vcf:q}

            if medaka vcf \
                {input.features:q} \
                {input.fasta:q} \
                {output.vcf:q} \
                >> {log:q} 2>&1; then

                if [[ ! -s {output.vcf:q} ]]; then
                    found_vcf="$(
                        find "$(dirname {output.vcf:q})" \
                            -type f \
                            -name '*.vcf' \
                            -size +0c \
                            | LC_ALL=C sort \
                            | head -n 1 || true
                    )"

                    if [[ -n "$found_vcf" && "$found_vcf" != {output.vcf:q} ]]; then
                        cp "$found_vcf" {output.vcf:q}
                    fi
                fi

                if [[ -s {output.vcf:q} ]]; then
                    echo -e "status\treason\nSUCCESS\tvcf_generated" > {output.status:q}
                elif [[ {params.fail_soft:q} == "true" ]]; then
                    echo "Medaka VCF command completed without producing a non-empty VCF; continuing with explicit FAILED status because medaka_fail_soft=true." >> {log:q}
                    : > {output.vcf:q}
                    echo -e "status\treason\nFAILED\tmedaka_vcf_empty_output" > {output.status:q}
                else
                    echo "Medaka VCF command completed without producing a non-empty VCF and medaka_fail_soft=false." >> {log:q}
                    exit 1
                fi

            elif [[ {params.fail_soft:q} == "true" ]]; then
                echo "Medaka VCF generation failed; continuing with explicit FAILED status because medaka_fail_soft=true." >> {log:q}
                : > {output.vcf:q}
                echo -e "status\treason\nFAILED\tmedaka_vcf_failed" > {output.status:q}
            else
                echo "Medaka VCF generation failed and medaka_fail_soft=false." >> {log:q}
                exit 1
            fi
        elif [[ "$inference_status" == "SKIPPED_NO_MODEL" ]]; then
            echo "No Medaka model was available; VCF generation skipped." >> {log:q}
            : > {output.vcf:q}
            echo -e "status\treason\nSKIPPED_NO_MODEL\tmedaka_model_unavailable" > {output.status:q}
        elif [[ "$inference_status" == "SKIPPED_QC" ]]; then
            echo "Medaka inference was skipped because segment QC failed; VCF generation skipped." >> {log:q}
            : > {output.vcf:q}
            echo -e "status\treason\nSKIPPED_QC\tinference_skipped_qc" > {output.status:q}
        elif [[ {params.fail_soft:q} == "true" ]]; then
            echo "Medaka inference state or features were invalid; VCF generation recorded as FAILED." >> {log:q}
            : > {output.vcf:q}
            echo -e "status\treason\nFAILED\tinvalid_inference_output" > {output.status:q}
        else
            echo "Medaka inference state or features were invalid and medaka_fail_soft=false." >> {log:q}
            exit 1
        fi
        """

# -----------------------------------------------------------------------------
# Prepare segment-QC-qualified polished consensuses for VADR
# -----------------------------------------------------------------------------
rule prepare_vadr_input:
    input:
        consensus=lambda wildcards: [
            f"{RESULTS}/{wildcards.sample}/medaka/{segment}/consensus.fasta"
            for segment in segments_for_sample(wildcards)
        ],
        flags=lambda wildcards: [
            f"{RESULTS}/{wildcards.sample}/coverage_flags/{segment}.flag"
            for segment in segments_for_sample(wildcards)
        ]
    output:
        fasta=f"{RESULTS}/{{sample}}/vadr/{{sample}}.vadr_input.fasta"
    conda:
        "envs/py-tools.yaml"
    script:
        "scripts/prepare_vadr_input.py"


# -----------------------------------------------------------------------------
# VADR influenza annotation
#
# Runtime selection:
#   auto        -> local v-annotate.pl, Docker, Apptainer, then Singularity
#   local       -> require v-annotate.pl on PATH
#   docker      -> run the staphb/vadr image (amd64 emulation on Apple Silicon)
#   apptainer   -> run the configured image with Apptainer
#   singularity -> run the configured image with Singularity
# -----------------------------------------------------------------------------
rule vadr_annotate:
    input:
        fasta=f"{RESULTS}/{{sample}}/vadr/{{sample}}.vadr_input.fasta"
    output:
        outdir=directory(f"{RESULTS}/{{sample}}/vadr/output"),
        done=touch(f"{RESULTS}/{{sample}}/vadr/{{sample}}.vadr.done")
    log:
        f"{RESULTS}/{{sample}}/vadr/{{sample}}.vadr.log"
    threads:
        VADR_THREADS
    resources:
        mem_mb=int(config.get("vadr_mem_mb", 8000)),
        time_min=int(config.get("vadr_time_min", 120))
    params:
        image=VADR_IMAGE,
        runtime=VADR_RUNTIME,
        mkey=VADR_MKEY,
        model_dir=VADR_MODEL_DIR,
        forcegene="true" if VADR_FORCEGENE else "false",
        fail_soft="true" if VADR_FAIL_SOFT else "false"
    run:
        input_path = Path(str(input.fasta)).resolve()
        outdir = Path(str(output.outdir)).resolve()
        done_path = Path(str(output.done)).resolve()
        log_path = Path(str(log[0])).resolve()
        
        outdir.parent.mkdir(parents=True, exist_ok=True)
        log_path.parent.mkdir(parents=True, exist_ok=True)
        if outdir.exists():
            shutil.rmtree(outdir)
        outdir.mkdir(parents=True)

        # An empty input is a legitimate result when no segment passes coverage.
        if input_path.stat().st_size == 0:
            log_path.write_text("No segment-QC-qualified consensus sequences; VADR skipped.\n")
            done_path.touch()
        else:
            model_dir = Path(str(params.model_dir)).resolve()

            if not model_dir.is_dir():
                raise RuntimeError(
                    f"VADR model directory not found: {model_dir}. "
                    "Install the pinned influenza models or update vadr_model_dir."
                )

            required_model_files = [
                model_dir / f"{params.mkey}.minfo",
                model_dir / f"{params.mkey}.cm",
                model_dir / f"{params.mkey}.fa",
            ]
            missing_model_files = [
                str(path) for path in required_model_files if not path.is_file()
            ]
            if missing_model_files:
                raise RuntimeError(
                    "VADR model directory is incomplete; missing: "
                    + ", ".join(missing_model_files)
                )

            runtime = str(params.runtime).lower()
            allowed = {"auto", "local", "docker", "apptainer", "singularity"}
            if runtime not in allowed:
                raise ValueError(
                    f"Unsupported vadr_runtime={runtime!r}; choose one of {sorted(allowed)}"
                )
            if runtime == "auto":
                if shutil.which("v-annotate.pl"):
                    runtime = "local"
                elif shutil.which("docker"):
                    runtime = "docker"
                elif shutil.which("apptainer"):
                    runtime = "apptainer"
                elif shutil.which("singularity"):
                    runtime = "singularity"
                else:
                    raise RuntimeError(
                        "No VADR runtime found. Install VADR locally or provide Docker, "
                        "Apptainer, or Singularity; alternatively set vadr_runtime."
                    )

            prefix = wildcards.sample
            vadr_args = [
                "v-annotate.pl", "-f", "--split", "--cpu", str(threads),
                "-r", "--atgonly", "--xnocomp", "--nomisc",
                "--alt_fail", "extrant5,extrant3",
                "--mkey", str(params.mkey),
            ]

            if str(params.forcegene).lower() == "true":
                vadr_args.append("--forcegene")
            mount_root = Path(
                os.path.commonpath([str(input_path.parent), str(outdir.parent)])
            )

            if runtime == "local":
                command = [
                    *vadr_args,
                    "--mdir", str(model_dir),
                    str(input_path), prefix,
                ]

            elif runtime == "docker":
                image = str(params.image)
                if image.startswith("docker://"):
                    image = image[len("docker://"):]

                command = [
                    "docker", "run", "--rm",
                    # Keep bind-mounted outputs owned by the process running Snakemake.
                    "--user", f"{os.getuid()}:{os.getgid()}",
                    "--env", "HOME=/tmp",
                    "--env", "TMPDIR=/tmp",
                    "--platform", "linux/amd64",
                    # VADR builds internal shell commands without quoting paths.
                    # Keep host workspace names out of all container-side paths.
                    "-v", f"{input_path}:/input.fa:ro",
                    "-v", f"{outdir}:/work",
                    "-v", f"{model_dir}:/models:ro",
                    "-w", "/work",
                    image,
                    *vadr_args,
                    "--mdir", "/models",
                    "/input.fa", prefix,
                ]

            else:
                executable = shutil.which(runtime)
                if executable is None:
                    raise RuntimeError(
                        f"Requested {runtime}, but it is not on PATH"
                    )

                command = [
                    executable, "exec",
                    "--bind", f"{mount_root}:{mount_root}",
                    "--bind", f"{model_dir}:/models:ro",
                    str(params.image),
                    *vadr_args,
                    "--mdir", "/models",
                    str(input_path), prefix,
                ]
            with log_path.open("w") as log_handle:
                completed = subprocess.run(
                    command, cwd=outdir, stdout=log_handle,
                    stderr=subprocess.STDOUT, text=True,
                )
            if completed.returncode != 0:
                if str(params.fail_soft).lower() == "true":
                    with log_path.open("a") as log_handle:
                        log_handle.write(
                            f"VADR exited with code {completed.returncode}; "
                            "continuing because vadr_fail_soft=true.\n"
                        )
                else:
                    raise RuntimeError(
                        f"VADR failed with exit code {completed.returncode}; see {log_path}"
                    )

            nested = outdir / prefix
            if nested.is_dir():
                for path in nested.glob(f"{prefix}.vadr.*"):
                    shutil.move(str(path), str(outdir / path.name))
                shutil.rmtree(nested, ignore_errors=True)
            done_path.touch()


# -----------------------------------------------------------------------------
# Compact VADR status table for reporting
# -----------------------------------------------------------------------------
rule summarize_vadr:
    input:
        done=f"{RESULTS}/{{sample}}/vadr/{{sample}}.vadr.done",
        outdir=f"{RESULTS}/{{sample}}/vadr/output"
    output:
        tsv=f"{RESULTS}/{{sample}}/vadr/{{sample}}.vadr_summary.tsv"
    conda:
        "envs/py-tools.yaml"
    script:
        "scripts/summarize_vadr.py"

# -----------------------------------------------------------------------------
# BLAST
# -----------------------------------------------------------------------------
rule blastn:
    input:
        fasta=f"{RESULTS}/{{sample}}/medaka/{{segment}}/consensus.fasta",
        flag=f"{RESULTS}/{{sample}}/coverage_flags/{{segment}}.flag",
        database=blast_db_files
    output:
        txt=f"{RESULTS}/{{sample}}/blast/{{segment}}.blast.txt"
    log:
        f"{RESULTS}/{{sample}}/blast/{{segment}}.log"
    conda:
        "envs/blast.yaml"
    threads:
        BLAST_THREADS
    params:
        database_prefix=BLAST_DB,
        max_target_seqs=BLAST_MAX_TARGET_SEQS,
        max_hsps=BLAST_MAX_HSPS
    shell:
        r"""
        set -euo pipefail
        mkdir -p "$(dirname {output.txt:q})"

        if [[ ! -s {input.fasta:q} ]] || ! grep -q '^PASS$' {input.flag:q}; then
            echo "Segment did not pass segment QC or consensus is empty; BLAST skipped." > {log:q}
            : > {output.txt:q}
            exit 0
        fi

        query_path="$(cd "$(dirname {input.fasta:q})" && pwd)/$(basename {input.fasta:q})"
        database_name="$(basename {params.database_prefix:q})"
        (
        cd "$(dirname {params.database_prefix:q})"
        blastn \
            -query "$query_path" \
            -db "$database_name" \
            -outfmt '6 qseqid sacc stitle pident length qlen qstart qend sstart send evalue bitscore' \
            -max_target_seqs {params.max_target_seqs} \
            -max_hsps {params.max_hsps} \
            -num_threads {threads}
        ) 2> {log:q} \
          | LC_ALL=C sort -t $'\t' -k12,12gr -k11,11g -k4,4gr \
          > {output.txt:q}
        """


# -----------------------------------------------------------------------------
# BLAST summary
# -----------------------------------------------------------------------------
rule summarize_blast:
    input:
        blast_files=lambda wildcards: [
            f"{RESULTS}/{wildcards.sample}/blast/{segment}.blast.txt"
            for segment in segments_for_sample(wildcards)
        ],
        flags=lambda wildcards: [
            f"{RESULTS}/{wildcards.sample}/coverage_flags/{segment}.flag"
            for segment in SEGMENT_SEQUENCE
        ]
    output:
        csv=f"{RESULTS}/{{sample}}/summary/blast_top_hits.csv"
    params:
        min_identity=BLAST_MIN_IDENTITY,
        min_query_coverage=BLAST_MIN_QUERY_COVERAGE
    conda:
        "envs/py-tools.yaml"
    script:
        "scripts/summarize_blast.py"


# -----------------------------------------------------------------------------
# Concatenate polished segment consensuses
#
# The VCF list is an explicit dependency so variant files are generated during
# a normal rule-all run, even though only consensus FASTAs are concatenated.
# -----------------------------------------------------------------------------
rule concat_consensus:
    input:
        consensus=lambda wildcards: [
            f"{RESULTS}/{wildcards.sample}/medaka/{segment}/consensus.fasta"
            for segment in segments_for_sample(wildcards)
        ],
        vcfs=lambda wildcards: [
            f"{RESULTS}/{wildcards.sample}/medaka/{segment}/variants.vcf"
            for segment in segments_for_sample(wildcards)
        ]
    output:
        merged=f"{RESULTS}/{{sample}}/merged/consensus_all_segments.fasta"
    log:
        f"{RESULTS}/{{sample}}/merged/concat_consensus.log"
    run:
        output_path = Path(str(output.merged))
        log_path = Path(str(log[0]))
        output_path.parent.mkdir(parents=True, exist_ok=True)
        log_path.parent.mkdir(parents=True, exist_ok=True)

        consensus_paths = [Path(str(path)) for path in input.consensus]
        with output_path.open("wb") as destination:
            for consensus_path in consensus_paths:
                if not consensus_path.exists() or consensus_path.stat().st_size == 0:
                    continue
                with consensus_path.open("rb") as source:
                    shutil.copyfileobj(source, destination)

        log_path.write_text(
            "Concatenated consensus files:\n"
            + "".join(f"- {path}\n" for path in consensus_paths)
        )


# -----------------------------------------------------------------------------
# H5 + QC-passing NA screen
#
# GenoFLU eligibility is based on a QC-passing H5 HA together with a
# QC-passing, subtype-resolved NA segment of any neuraminidase subtype.
# The NA subtype is retained for reporting but does not need to be N1.
# DETECTED means the sample is eligible for GenoFLU; NOT_DETECTED means HA and
# NA are both informative but HA is not H5; INDETERMINATE means HA or NA lacks
# sufficient QC-qualified evidence.
# -----------------------------------------------------------------------------
rule detect_h5_with_na:
    input:
        ha_flag=f"{RESULTS}/{{sample}}/coverage_flags/HA.flag",
        na_flag=f"{RESULTS}/{{sample}}/coverage_flags/NA.flag",
        ha_stats=f"{RESULTS}/{{sample}}/coverage_stats/HA.tsv",
        na_stats=f"{RESULTS}/{{sample}}/coverage_stats/NA.tsv"
    output:
        flag=f"{RESULTS}/{{sample}}/genoflu/h5.flag"
    log:
        f"{RESULTS}/{{sample}}/genoflu/detect_h5_with_na.log"
    params:
        threshold=COVERAGE_MIN,
        min_breadth=COVERAGE_MIN_BREADTH,
        max_n_fraction=SEGMENT_MAX_N_FRACTION
    run:
        def read_flag(path):
            try:
                return Path(str(path)).read_text().strip()
            except OSError:
                return "MISSING"

        def selected_contig(path):
            try:
                with Path(str(path)).open() as handle:
                    reader = csv.DictReader(handle, delimiter="\t")
                    row = next(reader, None)
                    if not row:
                        return "NA"
                    return row.get("selected_contig") or row.get("chosen_table", "NA")
            except OSError:
                return "NA"

        ha_status = read_flag(input.ha_flag)
        na_status = read_flag(input.na_flag)
        ha_contig = selected_contig(input.ha_stats)
        na_contig = selected_contig(input.na_stats)

        is_h5 = ha_contig.startswith("A_HA_H5")
        ha_informative = (
            ha_status == "PASS"
            and ha_contig not in {"", "NA", "MISSING"}
        )
        na_informative = (
            na_status == "PASS"
            and na_contig not in {"", "NA", "MISSING"}
            and na_contig.startswith("A_NA_N")
        )

        if not ha_informative or not na_informative:
            screen_status = "INDETERMINATE"
            reasons = []
            if not ha_informative:
                reasons.append(
                    f"HA_not_informative(status={ha_status},contig={ha_contig})"
                )
            if not na_informative:
                reasons.append(
                    f"NA_not_informative_or_unresolved(status={na_status},contig={na_contig})"
                )
            screen_reason = ";".join(reasons)
        elif is_h5:
            screen_status = "DETECTED"
            screen_reason = (
                "QC-passing H5-associated HA and QC-passing subtype-resolved NA detected"
            )
        else:
            screen_status = "NOT_DETECTED"
            screen_reason = (
                "QC-passing HA and NA were informative, but HA was not identified as H5"
            )

        output_path = Path(str(output.flag))
        log_path = Path(str(log[0]))
        output_path.parent.mkdir(parents=True, exist_ok=True)
        log_path.parent.mkdir(parents=True, exist_ok=True)

        output_path.write_text(f"{screen_status}\n")
        log_path.write_text(
            f"sample={wildcards.sample}\n"
            f"segment_qc_depth_threshold={params.threshold}\n"
            f"segment_qc_minimum_breadth={params.min_breadth}\n"
            f"segment_qc_max_n_fraction={params.max_n_fraction}\n"
            f"HA_status={ha_status}\n"
            f"HA_selected_contig={ha_contig}\n"
            f"HA_informative={ha_informative}\n"
            f"HA_is_H5={is_h5}\n"
            f"NA_status={na_status}\n"
            f"NA_selected_contig={na_contig}\n"
            f"NA_informative={na_informative}\n"
            f"H5_with_NA_screen={screen_status}\n"
            f"H5_with_NA_reason={screen_reason}\n"
        )


# -----------------------------------------------------------------------------
# Produce the summary of the individual samples
# -----------------------------------------------------------------------------
rule sample_summary:
    input:
        metadata=f"{RESULTS}/{{sample}}/metadata/{{sample}}.metadata.tsv",
        fastplong=f"{RESULTS}/{{sample}}/fastplong/report.json",
        coverage=f"{RESULTS}/{{sample}}/coverage/coverage.tsv",
        blast=f"{RESULTS}/{{sample}}/summary/blast_top_hits.csv",
        h5=f"{RESULTS}/{{sample}}/genoflu/h5.flag",  # compatibility key; H5+NA gate
        genoflu=optional_genoflu_input,
        consensus=f"{RESULTS}/{{sample}}/merged/consensus_all_segments.fasta"
    output:
        tsv=f"{RESULTS}/{{sample}}/summary/{{sample}}.sample_summary.tsv"
    params:
        genoflu_file=lambda wildcards: (
            f"{RESULTS}/{wildcards.sample}/genoflu/GenoFLU.tsv"
            if RUN_GENOFLU
            else ""
        )
    conda:
        REPORTING_ENV
    script:
        "scripts/sample_summary.py"


# -----------------------------------------------------------------------------
# Produce the summary of the individual samples in HTML
# -----------------------------------------------------------------------------
rule sample_summary_html:
    input:
        summary=f"{RESULTS}/{{sample}}/summary/{{sample}}.sample_summary.tsv",
        coverage=f"{RESULTS}/{{sample}}/coverage/coverage.tsv",
        blast=f"{RESULTS}/{{sample}}/summary/blast_top_hits.csv",
        template="scripts/sample_summary.qmd",
        report_logo="assets/wings_logo.jpg",
        genoflu=optional_genoflu_input,
        vadr_log=optional_vadr_log_input,
        medaka_inference_status=lambda wildcards: [
            f"{RESULTS}/{wildcards.sample}/medaka/{segment}/inference.status.tsv"
            for segment in segments_for_sample(wildcards)
        ],
        medaka_consensus_status=lambda wildcards: [
            f"{RESULTS}/{wildcards.sample}/medaka/{segment}/consensus.status.tsv"
            for segment in segments_for_sample(wildcards)
        ],
        medaka_variant_status=lambda wildcards: [
            f"{RESULTS}/{wildcards.sample}/medaka/{segment}/variants.status.tsv"
            for segment in segments_for_sample(wildcards)
        ],
        css="scripts/report/sample-report.css",
        report_html="scripts/report/escape-report.html",
        report_js="scripts/report/escape-report.js",
        constellation_css="scripts/report/genome-constellation.css",
        constellation_js="scripts/report/genome-constellation.js",
        navigation_css="scripts/report/sample-navigation.css",
        navigation_js="scripts/report/sample-navigation.js"
    output:
        html=f"{RESULTS}/{{sample}}/summary/{{sample}}.sample_summary.html"
    params:
        coverage_threshold=COVERAGE_MIN,
        coverage_breadth_threshold=COVERAGE_MIN_BREADTH,
        max_n_fraction=SEGMENT_MAX_N_FRACTION,
        snakemake_version=SNAKEMAKE_VERSION,
        genoflu_file=lambda wildcards: (
            f"{RESULTS}/{wildcards.sample}/genoflu/GenoFLU.tsv"
            if RUN_GENOFLU
            else ""
        ),
        vadr_log_file=lambda wildcards: (
            f"{RESULTS}/{wildcards.sample}/vadr/{wildcards.sample}.vadr.log"
            if RUN_VADR
            else ""
        ),
        quarto=QUARTO_CMD,
    conda:
        REPORTING_ENV
    shell:
        r"""
        set -euo pipefail

        output_dir="$(cd "$(dirname {output.html:q})" && pwd)"
        summary_abs="$(cd "$(dirname {input.summary:q})" && pwd)/$(basename {input.summary:q})"
        coverage_abs="$(cd "$(dirname {input.coverage:q})" && pwd)/$(basename {input.coverage:q})"
        blast_abs="$(cd "$(dirname {input.blast:q})" && pwd)/$(basename {input.blast:q})"
        genoflu_path={params.genoflu_file:q}
        if [[ -n "$genoflu_path" ]]; then
            genoflu_abs="$(cd "$(dirname "$genoflu_path")" && pwd)/$(basename "$genoflu_path")"
        else
            genoflu_abs=""
        fi

        vadr_log_path={params.vadr_log_file:q}
        if [[ -n "$vadr_log_path" ]]; then
            vadr_log_abs="$(cd "$(dirname "$vadr_log_path")" && pwd)/$(basename "$vadr_log_path")"
        else
            vadr_log_abs=""
        fi
        template_abs="$(cd "$(dirname {input.template:q})" && pwd)/$(basename {input.template:q})"
        css_abs="$(cd "$(dirname {input.css:q})" && pwd)/$(basename {input.css:q})"
        report_html_abs="$(cd "$(dirname {input.report_html:q})" && pwd)/$(basename {input.report_html:q})"
        report_js_abs="$(cd "$(dirname {input.report_js:q})" && pwd)/$(basename {input.report_js:q})"
        constellation_css_abs="$(cd "$(dirname {input.constellation_css:q})" && pwd)/$(basename {input.constellation_css:q})"
        constellation_js_abs="$(cd "$(dirname {input.constellation_js:q})" && pwd)/$(basename {input.constellation_js:q})"
        navigation_css_abs="$(cd "$(dirname {input.navigation_css:q})" && pwd)/$(basename {input.navigation_css:q})"
        navigation_js_abs="$(cd "$(dirname {input.navigation_js:q})" && pwd)/$(basename {input.navigation_js:q})"

        report_logo_abs="$(cd "$(dirname {input.report_logo:q})" && pwd)/$(basename {input.report_logo:q})"

        temp_qmd="$output_dir/.sample_summary.qmd"
        temp_report_dir="$output_dir/report"

        mkdir -p "$temp_report_dir"

        cp "$report_logo_abs" "$temp_report_dir/wings_logo.jpg"
        cp "$template_abs" "$temp_qmd"
        cp "$css_abs" "$temp_report_dir/sample-report.css"
        cp "$report_html_abs" "$temp_report_dir/escape-report.html"
        cp "$report_js_abs" "$temp_report_dir/escape-report.js"
        cp "$constellation_css_abs" "$temp_report_dir/genome-constellation.css"
        cp "$constellation_js_abs" "$temp_report_dir/genome-constellation.js"
        cp "$navigation_css_abs" "$temp_report_dir/sample-navigation.css"
        cp "$navigation_js_abs" "$temp_report_dir/sample-navigation.js"

        (
            cd "$output_dir"
            runtime_dir="${{TMPDIR:-/tmp}}/wings-jupyter-{wildcards.sample}"
            mkdir -p "$runtime_dir"
            export XDG_RUNTIME_DIR="$runtime_dir"
            export JUPYTER_RUNTIME_DIR="$runtime_dir"
            export DENO_DIR="$output_dir/.deno-cache"
            export REPORT_SNAKEMAKE_VERSION={params.snakemake_version:q}
            {params.quarto:q} render ".sample_summary.qmd" \
              --to html \
              --output "{wildcards.sample}.sample_summary.html" \
              -P "sample_id:{wildcards.sample}" \
              -P "summary_file:${{summary_abs}}" \
              -P "coverage_file:${{coverage_abs}}" \
              -P "blast_file:${{blast_abs}}" \
              -P "genoflu_file:${{genoflu_abs}}" \
              -P "vadr_log_file:${{vadr_log_abs}}" \
              -P "coverage_threshold:{params.coverage_threshold}" \
              -P "coverage_breadth_threshold:{params.coverage_breadth_threshold}" \
              -P "max_n_fraction:{params.max_n_fraction}"
            rm -rf "$runtime_dir"
            )

        rm -f "$temp_qmd"
        rm -rf "$output_dir/.sample_summary_files"
        rm -rf "$temp_report_dir"
        """



# -----------------------------------------------------------------------------
# Automatic public contextual-reference workflow.
#
# NCBI sequences/metadata are acquired from study metadata at runtime unless
# source: local explicitly supplies an existing FASTA/metadata pair. Lightweight
# normalized metadata, GenoFLU assignments, selected references, contextual
# alignments/trees, and Explorer display inputs are generated under the
# configured public_references.work_dir.
# -----------------------------------------------------------------------------
if REFERENCE_ENABLED and REFERENCE_BUILD_CONTEXTUAL:

    if REFERENCE_AUTO_FETCH:
        rule contextual_acquisition_settings:
            output:
                json=os.path.join(REFERENCE_ACQUISITION_DIR, "settings.json")
            params:
                settings=json.dumps(REFERENCE_CONFIG, sort_keys=True)
            run:
                Path(output.json).parent.mkdir(parents=True, exist_ok=True)
                Path(output.json).write_text(params.settings + "\n")

        rule fetch_contextual_references:
            input:
                metadata=f"{RESULTS}/metadata/validated_metadata.tsv",
                coverage=expand(f"{RESULTS}/{{sample}}/coverage/coverage.tsv", sample=SAMPLES),
                settings=os.path.join(REFERENCE_ACQUISITION_DIR, "settings.json"),
                code=["scripts/fetch_contextual_references.py",
                      "scripts/phylodynamic_references.py", "scripts/select_contextual_references.py"]
            output:
                fasta=REFERENCE_SOURCE_FASTA,
                metadata=REFERENCE_SOURCE_METADATA,
                provenance=REFERENCE_ACQUISITION_JSON,
                audit=os.path.join(REFERENCE_ACQUISITION_DIR, "selection_audit.tsv")
            conda:
                "envs/py-tools.yaml"
            shell:
                "python scripts/fetch_contextual_references.py --metadata {input.metadata:q} "
                "--results {RESULTS:q} --output {REFERENCE_ACQUISITION_DIR:q} --settings {input.settings:q}"

    rule prepare_public_references:
        input:
            fasta=REFERENCE_SOURCE_FASTA,
            metadata=REFERENCE_SOURCE_METADATA,
            script="scripts/prepare_public_references.py"
        output:
            metadata=os.path.join(
                REFERENCE_PREPARED_DIR,
                "normalized_metadata.tsv",
            ),
            fasta_index=os.path.join(
                REFERENCE_PREPARED_DIR,
                "fasta_index.tsv",
            ),
            candidates=os.path.join(
                REFERENCE_PREPARED_DIR,
                "public_reference_candidates.tsv",
            ),
            validation=os.path.join(
                REFERENCE_PREPARED_DIR,
                "validation.tsv",
            ),
            summary=os.path.join(
                REFERENCE_PREPARED_DIR,
                "summary.json",
            )
        conda:
            "envs/py-tools.yaml"
        shell:
            r"""
            set -euo pipefail
            python {input.script:q} \
              --fasta {input.fasta:q} \
              --metadata {input.metadata:q} \
              --output-dir {REFERENCE_PREPARED_DIR:q}
            """


    rule assign_public_reference_genotypes:
        input:
            candidates=os.path.join(
                REFERENCE_PREPARED_DIR,
                "public_reference_candidates.tsv",
            ),
            fasta=REFERENCE_SOURCE_FASTA,
            script="scripts/assign_public_reference_genotypes.py"
        output:
            genotypes=os.path.join(
                REFERENCE_GENOTYPE_DIR,
                "public_reference_genotypes.tsv",
            ),
            groups=os.path.join(
                REFERENCE_GENOTYPE_DIR,
                "public_genome_groups.tsv",
            ),
            issues=os.path.join(
                REFERENCE_GENOTYPE_DIR,
                "grouping_issues.tsv",
            ),
            summary=os.path.join(
                REFERENCE_GENOTYPE_DIR,
                "summary.json",
            )
        threads:
            REFERENCE_GENOFLU_WORKERS
        conda:
            "envs/genoflu.yaml"
        shell:
            r"""
            set -euo pipefail
            python {input.script:q} \
              --candidates {input.candidates:q} \
              --fasta {input.fasta:q} \
              --output-dir {REFERENCE_GENOTYPE_DIR:q} \
              --genoflu-exe genoflu.py \
              --workers {threads} \
              --min-year {REFERENCE_MIN_YEAR} \
              --countries {REFERENCE_COUNTRIES:q}
            """


    rule select_contextual_references:
        input:
            public_genotypes=os.path.join(
                REFERENCE_GENOTYPE_DIR,
                "public_reference_genotypes.tsv",
            ),
            fasta=REFERENCE_SOURCE_FASTA,
            metadata=(f"{RESULTS}/metadata/validated_metadata.tsv" if REFERENCE_AUTO_FETCH else METADATA_FILE),
            genoflu=expand(
                f"{RESULTS}/{{sample}}/genoflu/GenoFLU.tsv",
                sample=SAMPLES,
            ),
            script="scripts/select_contextual_references.py",
            scope=([REFERENCE_ACQUISITION_JSON] if REFERENCE_AUTO_FETCH else []),
            scope_code=(["scripts/fetch_contextual_references.py", "scripts/phylodynamic_references.py"] if REFERENCE_AUTO_FETCH else [])
        params:
            scope=("--study-scope " + shlex.quote(REFERENCE_ACQUISITION_JSON)) if REFERENCE_AUTO_FETCH else ""
        output:
            table=os.path.join(
                REFERENCE_SELECTED_DIR,
                "selected_references.tsv",
            ),
            summary=os.path.join(
                REFERENCE_SELECTED_DIR,
                "selection_summary.json",
            ),
            fasta=expand(
                os.path.join(
                    REFERENCE_SELECTED_DIR,
                    "selected_{segment}.fasta",
                ),
                segment=SEGMENT_SEQUENCE,
            ),
            accessions=expand(
                os.path.join(
                    REFERENCE_SELECTED_DIR,
                    "selected_{segment}.txt",
                ),
                segment=SEGMENT_SEQUENCE,
            )
        conda:
            "envs/py-tools.yaml"
        shell:
            r"""
            set -euo pipefail

            # Exit-code contract (mirrors resolve_medaka_model):
            #   0  -> references selected; outputs written normally.
            #   3  -> expected empty: no GenoFLU assignment available (H5 QC
            #         gate or unassigned genotype). Write placeholder outputs
            #         so downstream rules receive their declared inputs and the
            #         pipeline completes. The run report records the reason.
            #   >0 -> genuine failure; propagate and stop the workflow.
            set +e
            python {input.script:q} \
              --public-genotypes {input.public_genotypes:q} \
              --results-dir {RESULTS:q} \
              --metadata {input.metadata:q} \
              --fasta {input.fasta:q} \
              --output-dir {REFERENCE_SELECTED_DIR:q} \
              --max-per-segment {REFERENCE_MAX_PER_SEGMENT} \
              --same-genotype-quota {REFERENCE_SAME_GENOTYPE_QUOTA} \
              --same-segment-type-quota {REFERENCE_SAME_SEGMENT_TYPE_QUOTA} \
              --background-quota {REFERENCE_BACKGROUND_QUOTA} {params.scope}
            rc=$?
            set -e

            if [[ $rc -eq 0 ]]; then
                echo "Contextual references selected."
            elif [[ $rc -eq 3 ]]; then
                echo "WARNING: no GenoFLU assignments; contextual phylogeny will be skipped." >&2
                mkdir -p {REFERENCE_SELECTED_DIR:q}
                for seg in HA NA PB2 PB1 PA NP MP NS; do
                    : > {REFERENCE_SELECTED_DIR:q}/selected_${{seg}}.fasta
                    : > {REFERENCE_SELECTED_DIR:q}/selected_${{seg}}.txt
                done
                printf 'sample\tgenotype\tsegment\taccession\n' \
                    > {REFERENCE_SELECTED_DIR:q}/selected_references.tsv
                printf '{{"skipped": true, "reason": "no_genoflu_assignments"}}\n' \
                    > {REFERENCE_SELECTED_DIR:q}/selection_summary.json
            else
                exit $rc
            fi
            """


    rule contextual_phylogeny_inputs:
        input:
            selected=os.path.join(
                REFERENCE_SELECTED_DIR,
                "selected_references.tsv",
            ),
            selected_fastas=expand(
                os.path.join(
                    REFERENCE_SELECTED_DIR,
                    "selected_{segment}.fasta",
                ),
                segment=SEGMENT_SEQUENCE,
            ),
            merged=expand(
                f"{RESULTS}/{{sample}}/merged/consensus_all_segments.fasta",
                sample=SAMPLES,
            ),
            coverage=expand(
                f"{RESULTS}/{{sample}}/coverage/coverage.tsv",
                sample=SAMPLES,
            ),
            metadata=METADATA_FILE,
            script="scripts/build_contextual_phylogeny_inputs.py"
        output:
            fasta=expand(
                os.path.join(
                    REFERENCE_CONTEXT_DIR,
                    "{segment}.contextual.input.fasta",
                ),
                segment=SEGMENT_SEQUENCE,
            ),
            tip_manifest=os.path.join(
                REFERENCE_CONTEXT_DIR,
                "contextual_tip_manifest.tsv",
            ),
            status=os.path.join(
                REFERENCE_CONTEXT_DIR,
                "segment_status.tsv",
            ),
            summary=os.path.join(
                REFERENCE_CONTEXT_DIR,
                "build_summary.json",
            )
        conda:
            "envs/py-tools.yaml"
        shell:
            r"""
            set -euo pipefail
            python {input.script:q} \
              --results-dir {RESULTS:q} \
              --selected-dir {REFERENCE_SELECTED_DIR:q} \
              --metadata {input.metadata:q} \
              --output-dir {REFERENCE_CONTEXT_DIR:q} \
              --min-total-sequences {REFERENCE_MIN_TOTAL_SEQUENCES}
            """


    rule contextual_phylogeny_align:
        input:
            fasta=os.path.join(
                REFERENCE_CONTEXT_DIR,
                "{segment}.contextual.input.fasta",
            ),
            status=os.path.join(
                REFERENCE_CONTEXT_DIR,
                "segment_status.tsv",
            )
        output:
            alignment=os.path.join(
                REFERENCE_CONTEXT_DIR,
                "{segment}.contextual.aligned.fasta",
            )
        log:
            os.path.join(
                REFERENCE_CONTEXT_DIR,
                "{segment}.mafft.log",
            )
        threads:
            REFERENCE_CONTEXT_THREADS
        conda:
            "envs/phylogeny.yaml"
        shell:
            r"""
            set -euo pipefail
            if [[ ! -s {input.fasta:q} ]]; then
                echo "Input FASTA is empty; contextual alignment skipped for {wildcards.segment}." \
                    | tee {log:q} >&2
                : > {output.alignment:q}
            else
                mafft --auto --thread {threads} \
                  {input.fasta:q} \
                  > {output.alignment:q} \
                  2> {log:q}
                test -s {output.alignment:q}
            fi
            """


    rule contextual_phylogeny_tree:
        input:
            alignment=os.path.join(
                REFERENCE_CONTEXT_DIR,
                "{segment}.contextual.aligned.fasta",
            )
        output:
            tree=os.path.join(
                REFERENCE_CONTEXT_DIR,
                "{segment}.contextual.treefile",
            )
        log:
            os.path.join(
                REFERENCE_CONTEXT_DIR,
                "{segment}.iqtree.log",
            )
        threads:
            REFERENCE_CONTEXT_THREADS
        params:
            prefix=lambda wildcards: os.path.join(
                REFERENCE_CONTEXT_DIR,
                f"{wildcards.segment}.contextual",
            )
        conda:
            "envs/phylogeny.yaml"
        shell:
            r"""
            set -euo pipefail
            if [[ ! -s {input.alignment:q} ]]; then
                echo "Alignment is empty; tree skipped for {wildcards.segment}." \
                    | tee {log:q} >&2
                : > {output.tree:q}
            else
                n_seqs=$(grep -c '^>' {input.alignment:q} || true)
                if [[ $n_seqs -lt 3 ]]; then
                    echo "Only $n_seqs sequence(s); IQ-TREE requires at least 3, tree skipped for {wildcards.segment}." \
                        | tee {log:q} >&2
                    : > {output.tree:q}
                else
                    iqtree2 \
                      -s {input.alignment:q} \
                      -m MFP \
                      -B 1000 \
                      -nt {threads} \
                      -seed 1 \
                      -redo \
                      -pre {params.prefix:q} \
                      > {log:q} 2>&1
                    test -s {output.tree:q}
                fi
            fi
            """


    rule finalize_contextual_references:
        input:
            tip_manifest=os.path.join(
                REFERENCE_CONTEXT_DIR,
                "contextual_tip_manifest.tsv",
            ),
            trees=expand(
                os.path.join(
                    REFERENCE_CONTEXT_DIR,
                    "{segment}.contextual.treefile",
                ),
                segment=SEGMENT_SEQUENCE,
            ),
            script="scripts/finalize_contextual_references.py",
            acquisition=([REFERENCE_ACQUISITION_JSON] if REFERENCE_AUTO_FETCH else [])
        params:
            acquisition=("--acquisition-provenance " + shlex.quote(REFERENCE_ACQUISITION_JSON)) if REFERENCE_AUTO_FETCH else "",
            retrieved=("--retrieved-on " + shlex.quote(REFERENCE_RETRIEVED_ON)) if not REFERENCE_AUTO_FETCH else ""
        output:
            manifest=os.path.join(
                REFERENCE_DISPLAY_DIR,
                "manifest.tsv",
            ),
            provenance=os.path.join(
                REFERENCE_DISPLAY_DIR,
                "provenance.json",
            ),
            config=os.path.join(
                REFERENCE_DISPLAY_DIR,
                "public_references.config.yaml",
            ),
            summary=os.path.join(
                REFERENCE_DISPLAY_DIR,
                "finalize_summary.json",
            ),
            trees=expand(
                os.path.join(
                    REFERENCE_DISPLAY_DIR,
                    "trees",
                    "{segment}_Tree.newick",
                ),
                segment=SEGMENT_SEQUENCE,
            )
        conda:
            "envs/py-tools.yaml"
        shell:
            r"""
            set -euo pipefail
            python {input.script:q} \
              --context-dir {REFERENCE_CONTEXT_DIR:q} \
              --output-dir {REFERENCE_DISPLAY_DIR:q} \
              {params.retrieved} {params.acquisition}
            """


# -----------------------------------------------------------------------------
# Collect QC-qualified final consensus sequences for optional phylogeny
# inference. The merged per-sample FASTA provides the final Medaka-polished
# sequence (or explicit IRMA fallback), while coverage.tsv supplies the
# existing WINGS segment QC decision and selected contig.
# -----------------------------------------------------------------------------

rule phylogeny_segment_input:
    input:
        merged=expand(
            f"{RESULTS}/{{sample}}/merged/consensus_all_segments.fasta",
            sample=SAMPLES,
        ),
        coverage=expand(
            f"{RESULTS}/{{sample}}/coverage/coverage.tsv",
            sample=SAMPLES,
        )
    output:
        fasta=f"{RESULTS}/run_summary/phylogeny/{{segment}}.input.fasta",
        status=f"{RESULTS}/run_summary/phylogeny/{{segment}}.status.tsv"
    params:
        samples=",".join(SAMPLES),
        min_sequences=PHYLOGENY_MIN_SEQUENCES
    conda:
        "envs/py-tools.yaml"
    script:
        "scripts/build_phylogeny_input.py"


# Determine which segments have enough QC-qualified consensus sequences
# for phylogenetic inference. Missing or underrepresented segments are
# valid outcomes and should not fail the workflow.
checkpoint phylogeny_ready_segments:
    input:
        statuses=expand(
            f"{RESULTS}/run_summary/phylogeny/{{segment}}.status.tsv",
            segment=SEGMENT_SEQUENCE,
        )
    output:
        manifest=f"{RESULTS}/run_summary/phylogeny/ready_segments.tsv"
    run:
        manifest = Path(str(output.manifest))
        manifest.parent.mkdir(parents=True, exist_ok=True)

        fieldnames = [
            "segment",
            "status",
            "sequence_count",
            "min_sequences",
        ]

        rows = []

        for status_path in input.statuses:
            with Path(str(status_path)).open(
                newline="",
                encoding="utf-8",
            ) as handle:
                row = next(csv.DictReader(handle, delimiter="\t"))

            rows.append(
                {
                    key: row.get(key, "")
                    for key in fieldnames
                }
            )

        order = {
            segment: index
            for index, segment in enumerate(SEGMENT_SEQUENCE)
        }

        rows.sort(
            key=lambda row: order.get(
                row["segment"],
                len(SEGMENT_SEQUENCE),
            )
        )

        with manifest.open(
            "w",
            newline="",
            encoding="utf-8",
        ) as handle:
            writer = csv.DictWriter(
                handle,
                fieldnames=fieldnames,
                delimiter="\t",
            )
            writer.writeheader()
            writer.writerows(rows)


# Align QC-qualified segment consensus sequences and infer maximum-likelihood
# trees with ultrafast bootstrap support. Only READY segments are scheduled.
rule phylogeny_align:
    input:
        fasta=f"{RESULTS}/run_summary/phylogeny/{{segment}}.input.fasta",
        status=f"{RESULTS}/run_summary/phylogeny/{{segment}}.status.tsv"
    output:
        alignment=f"{RESULTS}/run_summary/phylogeny/{{segment}}.aligned.fasta"
    log:
        f"{RESULTS}/run_summary/phylogeny/{{segment}}.mafft.log"
    conda:
        "envs/phylogeny.yaml"
    threads:
        PHYLOGENY_THREADS
    shell:
        r"""
        set -euo pipefail
        python -c 'import csv,sys; row=next(csv.DictReader(open(sys.argv[1]), delimiter="\t")); assert row["status"] == "READY", "Insufficient QC-qualified sequences for " + row["segment"] + ": " + row["sequence_count"] + " < " + row["min_sequences"]' {input.status:q}
        mafft --auto --thread {threads} {input.fasta:q} > {output.alignment:q} 2> {log:q}
        test -s {output.alignment:q}
        """


rule phylogeny_tree:
    input:
        alignment=f"{RESULTS}/run_summary/phylogeny/{{segment}}.aligned.fasta"
    output:
        tree=str(Path(PHYLOGENY_DIR) / PHYLOGENY_PATTERN)
    log:
        f"{RESULTS}/run_summary/phylogeny/{{segment}}.iqtree.log"
    conda:
        "envs/phylogeny.yaml"
    threads:
        PHYLOGENY_THREADS
    params:
        prefix=lambda wildcards: f"{RESULTS}/run_summary/phylogeny/{wildcards.segment}.iqtree"
    shell:
        r"""
        set -euo pipefail
        mkdir -p "$(dirname {output.tree:q})"
        if [[ ! -s {input.alignment:q} ]]; then
            echo "Alignment is empty; tree skipped for {wildcards.segment}." | tee {log:q} >&2
            : > {output.tree:q}
        else
            n_seqs=$(grep -c '^>' {input.alignment:q} || true)
            if [[ $n_seqs -lt 3 ]]; then
                echo "Only $n_seqs sequence(s); IQ-TREE requires at least 3, tree skipped for {wildcards.segment}." | tee {log:q} >&2
                : > {output.tree:q}
            else
                iqtree2 -s {input.alignment:q} -m MFP -B 1000 -nt {threads} -seed 1 -redo -pre {params.prefix:q} > {log:q} 2>&1
                test -s {params.prefix:q}.treefile
                cp {params.prefix:q}.treefile {output.tree:q}
            fi
        fi
        """


rule phylogeny_complete:
    input:
        trees=generated_phylogeny_tree_inputs
    output:
        done=f"{RESULTS}/run_summary/phylogeny/complete.done"
    run:
        done = Path(str(output.done))
        done.parent.mkdir(parents=True, exist_ok=True)
        done.write_text("complete\n", encoding="utf-8")


# -----------------------------------------------------------------------------
# Build the linked map/timeline/phylogeny data bundle used by the run report.
# Generated trees are dependencies when phylogeny is enabled; otherwise,
# existing external trees are included when available.
# -----------------------------------------------------------------------------
# WINGS_EBIRD_PACKAGE_STATUS_RULE_V1
if EBIRD_PACKAGE_STATUS is not None:
    rule ebird_context_status:
        input:
            metadata=METADATA_FILE,
            script="scripts/ebird_context_package.py",
            filter="scripts/filter_ebird_for_wings.py",
            package=(
                [str(EBIRD_CACHE / name) for name in (*EBIRD_PACKAGE_API["FILES"], EBIRD_PACKAGE_API["MANIFEST"])]
                if EBIRD_ENABLED else []
            )
        output:
            json=EBIRD_STATUS_FILE
        params:
            serialized=lambda wildcards: json.dumps(EBIRD_PACKAGE_STATUS, sort_keys=True),
            settings=lambda wildcards: json.dumps(EBIRD_CONFIG, sort_keys=True)
        run:
            expected = json.loads(params.serialized)
            current = EBIRD_PACKAGE_API["resolve_context"](
                json.loads(params.settings), Path(input.metadata), Path(workflow.basedir)
            )
            if current != expected:
                raise ValueError("eBird context changed after preflight; restart the workflow")
            path = Path(output.json)
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(json.dumps(current, indent=2, sort_keys=True) + "\n", encoding="utf-8")


if EBIRD_ENABLED:
    if not EBIRD_PACKAGE_REUSE:
        if EBIRD_BUILD_CACHE:
            rule ebird_observation_cache:
                input:
                    metadata=METADATA_FILE,
                    observations=EBIRD_SOURCE,
                    script="scripts/build_ebird_cache.py"
                output:
                    observations=EBIRD_OBS_CACHE,
                    catalog=EBIRD_CATALOG,
                    manifest=EBIRD_MANIFEST
                params:
                    cache=str(EBIRD_CACHE),
                    days=EBIRD_DAYS
                threads: 1
                resources: mem_mb=4000
                log:
                    f"{RESULTS}/run_summary/ebird/cache.log"
                shell:
                    r"""
                    set -euo pipefail
                    mkdir -p "$(dirname {log:q})"
                    python {input.script:q} --metadata {input.metadata:q} \
                      --observations {input.observations:q} --cache-dir {params.cache:q} \
                      --days {params.days} 2>&1 | tee {log:q}
                    """

        rule ebird_sampling_cache:
            input:
                metadata=METADATA_FILE,
                sampling=EBIRD_SAMPLING,
                observations=EBIRD_OBS_CACHE,
                catalog=EBIRD_CATALOG,
                manifest=EBIRD_MANIFEST,
                script="scripts/build_ebird_cache.py"
            output:
                sampling=EBIRD_SED_CACHE,
                manifest=EBIRD_SED_MANIFEST
            params:
                cache=str(EBIRD_CACHE),
                days=EBIRD_DAYS
            threads: 1
            resources: mem_mb=4000
            log:
                f"{RESULTS}/run_summary/ebird/sampling.log"
            shell:
                r"""
                set -euo pipefail
                mkdir -p "$(dirname {log:q})"
                python {input.script:q} --metadata {input.metadata:q} \
                  --sampling {input.sampling:q} --sampling-only --replace-sampling \
                  --cache-dir {params.cache:q} --days {params.days} 2>&1 | tee {log:q}
                """

    rule ebird_summary:
        input:
            context_status=EBIRD_STATUS_INPUT,
            metadata=f"{RESULTS}/metadata/validated_metadata.tsv",
            observations=EBIRD_OBS_CACHE,
            sampling=EBIRD_SED_CACHE,
            catalog=EBIRD_CATALOG,
            manifest=EBIRD_MANIFEST,
            sampling_manifest=EBIRD_SED_MANIFEST,
            terms=str(EBIRD_RELEASE_DIR / "terms_of_use.txt"),
            citation=str(EBIRD_RELEASE_DIR / "recommended_citation.txt"),
            script="scripts/filter_ebird_for_wings.py",
            host_map=([EBIRD_HOST_MAP_FILE] if EBIRD_HOST_MAP_FILE else [])
        output:
            samples=f"{EBIRD_OUTPUT}/ebird_samples.tsv",
            monthly=f"{EBIRD_OUTPUT}/ebird_monthly.tsv",
            species=f"{EBIRD_OUTPUT}/ebird_species.tsv",
            malformed=f"{EBIRD_OUTPUT}/ebird_malformed_rows.tsv",
            terms=f"{EBIRD_OUTPUT}/terms_of_use.txt",
            citation=f"{EBIRD_OUTPUT}/recommended_citation.txt"
        params:
            days=EBIRD_DAYS,
            release=EBIRD_RELEASE,
            maps=EBIRD_MAP_ARGS,
            radius=EBIRD_RADIUS_ARGS,
            output=EBIRD_OUTPUT
        threads: 1
        resources: mem_mb=4000
        log:
            f"{EBIRD_OUTPUT}/filter.log"
        shell:
            r"""
            set -euo pipefail
            test -s {input.terms:q}
            test -s {input.citation:q}
            python {input.script:q} --metadata {input.metadata:q} \
              --observations {input.observations:q} \
              --sampling {input.sampling:q} \
              --species-catalog {input.catalog:q} \
              --release {params.release:q} --days {params.days} \
              --output-dir {params.output:q} {params.maps} {params.radius} \
              > {log:q} 2>&1
            cp {input.terms:q} {output.terms:q}
            cp {input.citation:q} {output.citation:q}
            """

# WINGS_DYNAMIC_PHENOLOGY_RULE_BEGIN
rule ebirdst_phenology:
    input:
        metadata=f"{RESULTS}/metadata/validated_metadata.tsv",
        host_map=PHENOLOGY_HOST_MAP,
        script="scripts/build_ebirdst_phenology.py",
        taxonomy=([PHENOLOGY_TAXONOMY_FILE] if PHENOLOGY_TAXONOMY_FILE else []),
    output:
        json=PHENOLOGY_OUTPUT
    log:
        f"{RESULTS}/run_summary/phenology/phenology.log"
    conda:
        "envs/phenology.yaml"
    params:
        cache=str(PHENOLOGY_CACHE),
        version=PHENOLOGY_VERSION_YEAR,
        resolution=PHENOLOGY_RESOLUTION,
        regional_fallback=PHENOLOGY_REGIONAL_FALLBACK,
        taxonomy=(
            "--taxonomy-file " + shlex.quote(PHENOLOGY_TAXONOMY_FILE)
            if PHENOLOGY_TAXONOMY_FILE else ""
        ),
    shell:
        r"""
        python {input.script:q} \
          --metadata {input.metadata:q} \
          --host-map {input.host_map:q} \
          --output {output.json:q} \
          --cache-dir {params.cache:q} \
          --version-year {params.version} \
          --resolution {params.resolution:q} \
          --regional-fallback {params.regional_fallback:q} \
          {params.taxonomy} \
          > {log:q} 2>&1
        """
# WINGS_DYNAMIC_PHENOLOGY_RULE_END

rule metadata_ecological_context:
    input:
        metadata=f"{RESULTS}/metadata/validated_metadata.tsv",
        script="scripts/build_ecological_context.py",
        birdcast_parser="scripts/birdcast_data.py",
        base=([ECOLOGY_SOURCE_JSON] if Path(ECOLOGY_SOURCE_JSON).is_file() or "snapshot" in ECOLOGY_CONFIG else [])
    output:
        json=ECOLOGY_AUTO_JSON
    log:
        f"{RESULTS}/run_summary/ecology/ecological-context.log"
    conda:
        "envs/py-tools.yaml"
    params:
        cache=ECOLOGY_CACHE,
        offset=ECOLOGY_NIGHT_OFFSET,
        days=ECOLOGY_WEATHER_DAYS,
        birdcast=("--birdcast-cache" if as_bool(ECOLOGY_CONFIG.get("offline", False)) else "--fetch-birdcast"),
        weather=("--fetch-weather" if as_bool(ECOLOGY_CONFIG.get("auto_weather", True)) and not as_bool(ECOLOGY_CONFIG.get("offline", False)) else ""),
        base=("--base-snapshot " + shlex.quote(ECOLOGY_SOURCE_JSON) if Path(ECOLOGY_SOURCE_JSON).is_file() or "snapshot" in ECOLOGY_CONFIG else "")
    shell:
        r"""
        set -euo pipefail
        mkdir -p "$(dirname {output.json:q})"
        python {input.script:q} --metadata {input.metadata:q} \
          --output {output.json:q} --cache-dir {params.cache:q} --days {params.days} \
          {params.birdcast} --birdcast-night-offset {params.offset} \
          {params.weather} {params.base} > {log:q} 2>&1
        """


rule surveillance_explorer_data:
    input:
        phylodynamics=([PHYLODYNAMIC_SUMMARY] if RUN_PHYLODYNAMICS else []),
        phylodynamics_results=([PHYLOGEOGRAPHY_RESULTS_OUTPUT+"/results.json"] if RUN_PHYLODYNAMICS and PHYLOGEOGRAPHY_RESULTS_CONFIG["enabled"] else []),
        phylodynamics_loader="scripts/explorer_phylodynamics.py",
        context_setup=([CONTEXT_SELECTION] if CONTEXT_SELECTION else []),
        ebird_status=EBIRD_STATUS_INPUT,
        ebird_package_loader="scripts/ebird_context_package.py",
        explorer_builder="scripts/build_surveillance_explorer.py",
        reference_manifest=([REFERENCE_MANIFEST] if REFERENCE_ENABLED else []),
        reference_provenance=([REFERENCE_PROVENANCE] if REFERENCE_ENABLED else []),
        reference_loader="scripts/public_reference_context.py",
        ecological_context=([ECOLOGY_JSON] if ECOLOGY_ENABLED else []),
        ecological_loader="scripts/build_ecological_context.py",
        phenology=(
            [FROZEN_PHENOLOGY]
            if FROZEN_PHENOLOGY
            else ([PHENOLOGY_OUTPUT] if PHENOLOGY_ENABLED else [])
        ),
        surveillance_effort=([SURVEILLANCE_EFFORT_FILE] if SURVEILLANCE_EFFORT_ENABLED else []),
        aphis_csv=([APHIS_CSV] if OUTBREAK_ENABLED else []),
        aphis_provenance=([APHIS_PROVENANCE] if OUTBREAK_ENABLED and ("provenance" in OUTBREAK_CONFIG or Path(APHIS_PROVENANCE).is_file()) else []),
        metadata=f"{RESULTS}/metadata/validated_metadata.tsv",
        summaries=expand(
            f"{RESULTS}/{{sample}}/summary/{{sample}}.sample_summary.tsv",
            sample=SAMPLES,
        ),
        trees=surveillance_tree_inputs,
        coverage=expand(
            f"{RESULTS}/{{sample}}/coverage/coverage.tsv",
            sample=SAMPLES,
        ),
        genoflu=(
            expand(f"{RESULTS}/{{sample}}/genoflu/GenoFLU.tsv", sample=SAMPLES)
            if RUN_GENOFLU else []
        ),
        ebird_samples=(
            [FROZEN_EBIRD_CONTEXT]
            if FROZEN_EBIRD_CONTEXT
            else (
                [f"{RESULTS}/run_summary/ebird/ebird_samples.tsv"]
                if EBIRD_ENABLED or (
                    not EBIRD_DECLARED
                    and Path(
                        f"{RESULTS}/run_summary/ebird/ebird_samples.tsv"
                    ).is_file()
                )
                else []
            )
        ),
        ebird_terms=(
            [FROZEN_EBIRD_TERMS]
            if FROZEN_EBIRD_TERMS
            else (
                [f"{RESULTS}/run_summary/ebird/terms_of_use.txt"]
                if EBIRD_ENABLED or (
                    not EBIRD_DECLARED
                    and Path(
                        f"{RESULTS}/run_summary/ebird/terms_of_use.txt"
                    ).is_file()
                )
                else []
            )
        ),
        ebird_citation=(
            [FROZEN_EBIRD_CITATION]
            if FROZEN_EBIRD_CITATION
            else (
                [
                    f"{RESULTS}/run_summary/ebird/"
                    "recommended_citation.txt"
                ]
                if EBIRD_ENABLED or (
                    not EBIRD_DECLARED
                    and Path(
                        f"{RESULTS}/run_summary/ebird/"
                        "recommended_citation.txt"
                    ).is_file()
                )
                else []
            )
        )
    output:
        json=f"{RESULTS}/run_summary/surveillance_explorer.json"
    script:
        "scripts/build_surveillance_explorer.py"









# WINGS_GENOMIC_ECOLOGICAL_CONCORDANCE_RULE_BEGIN
rule concordance_ecological_context:
    input:
        metadata=f"{RESULTS}/metadata/validated_metadata.tsv",
        script="scripts/build_ecological_context.py"
    output:
        json=CONCORDANCE_AUTO_ECOLOGY_JSON
    log:
        f"{CONCORDANCE_DIR}/ecological-context.log"
    conda:
        "envs/py-tools.yaml"
    params:
        cache=str(CONCORDANCE_WEATHER_CACHE)
    shell:
        r"""
        set -euo pipefail
        mkdir -p "$(dirname {output.json:q})"
        python {input.script:q} \
          --metadata {input.metadata:q} \
          --output {output.json:q} \
          --cache-dir {params.cache:q} \
          --days 7 \
          --fetch-weather \
          > {log:q} 2>&1
        """


rule genomic_ecological_concordance:
    input:
        explorer=f"{RESULTS}/run_summary/surveillance_explorer.json",
        script="scripts/build_genomic_ecological_concordance.py",
        ecological_context=CONCORDANCE_ECOLOGY_INPUT,
        phenology=CONCORDANCE_PHENOLOGY_INPUT
    output:
        samples=f"{CONCORDANCE_DIR}/sample_features.tsv",
        pairs=f"{CONCORDANCE_DIR}/pairs.tsv",
        models=f"{CONCORDANCE_DIR}/models.tsv",
        json=f"{CONCORDANCE_DIR}/concordance.json"
    conda:
        "envs/py-tools.yaml"
    params:
        permutations=CONCORDANCE_PERMUTATIONS,
        seed=CONCORDANCE_SEED,
        min_samples=CONCORDANCE_MIN_UNIQUE_SAMPLES,
        output_dir=CONCORDANCE_DIR,
        ecology_arg=(
            "--ecological-context " + shlex.quote(CONCORDANCE_ECOLOGY_INPUT[0])
            if CONCORDANCE_ECOLOGY_INPUT else ""
        ),
        phenology_arg=(
            "--phenology " + shlex.quote(CONCORDANCE_PHENOLOGY_INPUT[0])
            if CONCORDANCE_PHENOLOGY_INPUT else ""
        )
    shell:
        r"""
        set -euo pipefail
        python {input.script:q} \
          --explorer {input.explorer:q} \
          --output-dir {params.output_dir:q} \
          --permutations {params.permutations} \
          --seed {params.seed} \
          --min-unique-samples {params.min_samples} \
          {params.ecology_arg} \
          {params.phenology_arg}
        """


rule attach_genomic_ecological_concordance:
    input:
        explorer=f"{RESULTS}/run_summary/surveillance_explorer.json",
        concordance=f"{CONCORDANCE_DIR}/concordance.json",
        script="scripts/attach_genomic_ecological_concordance.py"
    output:
        json=CONCORDANCE_REPORT_EXPLORER_JSON
    conda:
        "envs/py-tools.yaml"
    shell:
        r"""
        set -euo pipefail
        python {input.script:q} \
          --explorer {input.explorer:q} \
          --concordance {input.concordance:q} \
          --output {output.json:q}
        """
# WINGS_GENOMIC_ECOLOGICAL_CONCORDANCE_RULE_END

# -----------------------------------------------------------------------------
# Historical interpretation stability
# -----------------------------------------------------------------------------
rule select_historical_baseline:
    input:
        provenance=f"{RESULTS}/run_summary/run_provenance.json",
        script="scripts/select_previous_interpretation.py"
    output:
        json=HISTORICAL_BASELINE_JSON
    params:
        archive_root=HISTORICAL_STABILITY_ARCHIVE_ROOT,
        snapshot_arg=("--snapshot-id " + shlex.quote(str(HISTORICAL_BASELINE_SNAPSHOT_ID)) if HISTORICAL_BASELINE_SNAPSHOT_ID else "")
    conda:
        "envs/py-tools.yaml"
    shell:
        r"""
        set -euo pipefail
        python {input.script:q} \
          --provenance {input.provenance:q} \
          --archive-root {params.archive_root:q} \
          {params.snapshot_arg} \
          --output {output.json:q}
        """


rule historical_stability:
    input:
        selection=HISTORICAL_BASELINE_JSON,
        provenance=f"{RESULTS}/run_summary/run_provenance.json",
        summaries=expand(
            f"{RESULTS}/{{sample}}/summary/{{sample}}.sample_summary.tsv",
            sample=SAMPLES,
        ),
        blast=expand(
            f"{RESULTS}/{{sample}}/summary/blast_top_hits.csv",
            sample=SAMPLES,
        ),
        coverage=expand(
            f"{RESULTS}/{{sample}}/coverage/coverage.tsv",
            sample=SAMPLES,
        ),
        consensus=expand(
            f"{RESULTS}/{{sample}}/merged/consensus_all_segments.fasta",
            sample=SAMPLES,
        ),
        genoflu=(
            expand(
                f"{RESULTS}/{{sample}}/genoflu/GenoFLU.tsv",
                sample=SAMPLES,
            )
            if RUN_GENOFLU
            else []
        ),
        variant_status=lambda wildcards: run_medaka_status_inputs(
            wildcards, "variants.status.tsv"
        ),
        explorer=(
            CONCORDANCE_REPORT_EXPLORER_JSON
            if RUN_CONCORDANCE
            else f"{RESULTS}/run_summary/surveillance_explorer.json"
        ),
        runner="scripts/run_historical_stability.py",
        comparator="scripts/compare_historical_interpretation.py",
        artifact_helper="scripts/archive_interpretation_outputs.py"
    output:
        json=INTERPRETATION_STABILITY_JSON,
        variants=VARIANT_STABILITY_TSV,
        summary=INTERPRETATION_STABILITY_TSV
    params:
        archive_root=HISTORICAL_STABILITY_ARCHIVE_ROOT,
        results_root=RESULTS
    conda:
        "envs/py-tools.yaml"
    shell:
        r"""
        set -euo pipefail
        python {input.runner:q} \
          --selection {input.selection:q} \
          --archive-root {params.archive_root:q} \
          --results-root {params.results_root:q} \
          --current-provenance {input.provenance:q} \
          --output-json {output.json:q} \
          --variant-tsv {output.variants:q} \
          --summary-tsv {output.summary:q}
        """


# Produce a run-level report across all FASTQ-derived samples
# -----------------------------------------------------------------------------
rule public_health_interpretation:
    input:
        explorer=(CONCORDANCE_REPORT_EXPLORER_JSON if RUN_CONCORDANCE else f"{RESULTS}/run_summary/surveillance_explorer.json"),
        concordance=(f"{CONCORDANCE_DIR}/concordance.json" if RUN_CONCORDANCE else []),
        host_map=PHENOLOGY_HOST_MAP,
        generator="scripts/generate_public_health_interpretation.py",
        briefing="scripts/agency_briefing.py",
        brief_context=([PUBLIC_HEALTH_INTERPRETATION_CONTEXT] if PUBLIC_HEALTH_INTERPRETATION_CONTEXT else [])
    output:
        json=f"{RESULTS}/run_summary/public_health_interpretation.json"
    params:
        enabled="true" if PUBLIC_HEALTH_INTERPRETATION_ENABLED else "false",
        mode=PUBLIC_HEALTH_INTERPRETATION_MODE,
        audience=PUBLIC_HEALTH_INTERPRETATION_AUDIENCE,
        context_arg=("--brief-context-json " + shlex.quote(PUBLIC_HEALTH_INTERPRETATION_CONTEXT) if PUBLIC_HEALTH_INTERPRETATION_CONTEXT else ""),
        provider=PUBLIC_HEALTH_INTERPRETATION_PROVIDER,
        model=PUBLIC_HEALTH_INTERPRETATION_MODEL,
        url=PUBLIC_HEALTH_INTERPRETATION_URL,
        timeout=PUBLIC_HEALTH_INTERPRETATION_TIMEOUT,
        allow_remote="--allow-remote" if PUBLIC_HEALTH_INTERPRETATION_ALLOW_REMOTE else "",
        concordance_arg=("--concordance-json " + shlex.quote(f"{CONCORDANCE_DIR}/concordance.json") if RUN_CONCORDANCE else ""),
        decision_question_arg=(
            "--decision-question " + shlex.quote(PUBLIC_HEALTH_INTERPRETATION_QUESTION)
            if PUBLIC_HEALTH_INTERPRETATION_QUESTION
            else ""
        ),
    conda:
        REPORTING_ENV
    shell:
        r"""
        python {input.generator:q} \
           --explorer-json {input.explorer:q} \
           --host-map {input.host_map:q} \
           --output {output.json:q} \
           --enabled {params.enabled:q} \
           --mode {params.mode:q} --audience {params.audience:q} \
           {params.decision_question_arg} \
           --provider {params.provider:q} \
           --model {params.model:q} \
           --url {params.url:q} \
           --timeout {params.timeout:q} {params.allow_remote} {params.concordance_arg}
        """


rule public_genotype_snapshot:
    input:
        seed=GENOTYPE_FREQUENCY_SEED,
        script="scripts/prepare_public_genotype_snapshot.py",
        refresh="scripts/refresh_genotype_frequencies.py",
        importer="scripts/build_genotype_frequencies.py"
    output:
        json=f"{RESULTS}/run_summary/public_genotype_frequencies.json"
    params:
        cache=str(Path(str(GENOTYPE_FREQUENCY_CONFIG.get("cache_dir", "~/.cache/wings/genotype-frequencies"))).expanduser()),
        ref=str(GENOTYPE_FREQUENCY_CONFIG.get("ref", "master")),
        age=float(GENOTYPE_FREQUENCY_CONFIG.get("max_age_days", 7)),
        offline="--offline" if GENOTYPE_FREQUENCY_OFFLINE else "",
        prepared="--prepared" if CONTEXT_SELECTION or frozen_reexecution_input("genotype_frequencies") or as_bool(GENOTYPE_FREQUENCY_CONFIG.get("prepared_snapshot", False)) else ""
    conda:
        "envs/py-tools.yaml"
    shell:
        r"""
        python {input.script:q} --seed {input.seed:q} --output {output.json:q} \
          --cache-dir {params.cache:q} --ref {params.ref:q} --max-age-days {params.age} {params.offline} {params.prepared}
        """


rule run_summary_html:
    input:
        amino_acids=f"{RESULTS}/run_summary/amino_acids/report.html",
        amino_script="scripts/wings_amino_acids.py",
        metadata=f"{RESULTS}/metadata/validated_metadata.tsv",
        stability_summary=INTERPRETATION_STABILITY_TSV,
        summaries=expand(
            f"{RESULTS}/{{sample}}/summary/{{sample}}.sample_summary.tsv",
            sample=SAMPLES,
        ),
        reports=expand(
            f"{RESULTS}/{{sample}}/summary/{{sample}}.sample_summary.html",
            sample=SAMPLES,
        ),
        coverage=expand(
            f"{RESULTS}/{{sample}}/coverage/coverage.tsv",
            sample=SAMPLES,
        ),
        genoflu=(
            expand(
                f"{RESULTS}/{{sample}}/genoflu/GenoFLU.tsv",
                sample=SAMPLES,
            )
            if RUN_GENOFLU
            else []
        ),
        vadr_logs=(
            expand(
                f"{RESULTS}/{{sample}}/vadr/{{sample}}.vadr.log",
                sample=SAMPLES,
            )
            if RUN_VADR
            else []
        ),
        medaka_inference_status=lambda wildcards: run_medaka_status_inputs(
            wildcards, "inference.status.tsv"
        ),
        medaka_consensus_status=lambda wildcards: run_medaka_status_inputs(
            wildcards, "consensus.status.tsv"
        ),
        medaka_variant_status=lambda wildcards: run_medaka_status_inputs(
            wildcards, "variants.status.tsv"
        ),
        # WINGS_STAGED_REPORT_LOGO_V1
        report_logo="assets/wings_logo.jpg",
        template="scripts/run_summary.qmd",
        css="scripts/report/sample-report.css",
        report_html="scripts/report/escape-report.html",
        report_js="scripts/report/escape-report.js",
        explorer_json=(CONCORDANCE_REPORT_EXPLORER_JSON if RUN_CONCORDANCE else f"{RESULTS}/run_summary/surveillance_explorer.json"),
        interpretation=f"{RESULTS}/run_summary/public_health_interpretation.json",
        run_report_html="scripts/report/run-report.html",
        genotype_builder="scripts/build_genotype_dashboard.py",
        genotype_page="genotypes.html",
        genotype_styles=["assets/wings-portal.css", "assets/wings-genotypes.css"],
        genotype_js="assets/wings-genotypes.js",
        genotype_snapshot=f"{RESULTS}/run_summary/public_genotype_frequencies.json",
        explorer_css="scripts/report/surveillance-explorer.css",
        map_boundaries_js="scripts/report/map-boundaries.js",
        explorer_js="scripts/report/surveillance-explorer.js"
    output:
        html=f"{RESULTS}/run_summary/run_summary.html",
        tsv=f"{RESULTS}/run_summary/run_summary.tsv",
        review=f"{RESULTS}/run_summary/samples_requiring_review.tsv"
    params:
        samples=",".join(SAMPLES),
        snakemake_version=SNAKEMAKE_VERSION,
        results_dir=RESULTS,
        coverage_threshold=COVERAGE_MIN,
        coverage_breadth_threshold=COVERAGE_MIN_BREADTH,
        max_n_fraction=SEGMENT_MAX_N_FRACTION,
        explorer_enabled="true" if RUN_SURVEILLANCE_EXPLORER else "false",
        genoflu_enabled="true" if RUN_GENOFLU else "false",
        genotype_cache=str(Path(str(GENOTYPE_FREQUENCY_CONFIG.get("cache_dir", "~/.cache/wings/genotype-frequencies"))).expanduser()),
        genotype_ref=str(GENOTYPE_FREQUENCY_CONFIG.get("ref", "master")),
        genotype_age=float(GENOTYPE_FREQUENCY_CONFIG.get("max_age_days", 7)),
        genotype_offline="--offline" if GENOTYPE_FREQUENCY_OFFLINE else "",
        quarto=QUARTO_CMD,
    conda:
        REPORTING_ENV
    shell:
        r"""
        set -euo pipefail

        output_dir="$(cd "$(dirname {output.html:q})" && pwd)"
        results_abs="$(cd {params.results_dir:q} && pwd)"
        template_abs="$(cd "$(dirname {input.template:q})" && pwd)/$(basename {input.template:q})"
        css_abs="$(cd "$(dirname {input.css:q})" && pwd)/$(basename {input.css:q})"
        report_html_abs="$(cd "$(dirname {input.report_html:q})" && pwd)/$(basename {input.report_html:q})"
        report_js_abs="$(cd "$(dirname {input.report_js:q})" && pwd)/$(basename {input.report_js:q})"
        explorer_json_abs="$(cd "$(dirname {input.explorer_json:q})" && pwd)/$(basename {input.explorer_json:q})"
        interpretation_json_abs="$(cd "$(dirname {input.interpretation:q})" && pwd)/$(basename {input.interpretation:q})"
        run_report_html_abs="$(cd "$(dirname {input.run_report_html:q})" && pwd)/$(basename {input.run_report_html:q})"
        explorer_css_abs="$(cd "$(dirname {input.explorer_css:q})" && pwd)/$(basename {input.explorer_css:q})"
        explorer_js_abs="$(cd "$(dirname {input.explorer_js:q})" && pwd)/$(basename {input.explorer_js:q})"
        map_boundaries_js_abs="$(cd "$(dirname {input.map_boundaries_js:q})" && pwd)/$(basename {input.map_boundaries_js:q})"

        report_logo_abs="$(cd "$(dirname {input.report_logo:q})" && pwd)/$(basename {input.report_logo:q})"

        temp_qmd="$output_dir/.run_summary.qmd"
        temp_report_dir="$output_dir/report"

        mkdir -p "$temp_report_dir"
        cp "$report_logo_abs" "$temp_report_dir/wings_logo.jpg"
        cp "$template_abs" "$temp_qmd"
        cp "$css_abs" "$temp_report_dir/sample-report.css"
        cp "$report_html_abs" "$temp_report_dir/escape-report.html"
        cp "$report_js_abs" "$temp_report_dir/escape-report.js"
        cp "$run_report_html_abs" "$temp_report_dir/run-report.html"
        cp "$explorer_css_abs" "$temp_report_dir/surveillance-explorer.css"
        cp "$explorer_js_abs" "$temp_report_dir/surveillance-explorer.js"
        cp "$map_boundaries_js_abs" "$temp_report_dir/map-boundaries.js"

        python {input.genotype_builder:q} \
          --page {input.genotype_page:q} \
          --styles {input.genotype_styles:q} \
          --script {input.genotype_js:q} \
          --snapshot {input.genotype_snapshot:q} \
          --explorer-json {input.explorer_json:q} \
          --output "$temp_report_dir/genotype-frequencies.html"

        (
            cd "$output_dir"
            runtime_dir="${{TMPDIR:-/tmp}}/wings-jupyter-run-summary"
            mkdir -p "$runtime_dir"
            export XDG_RUNTIME_DIR="$runtime_dir"
            export JUPYTER_RUNTIME_DIR="$runtime_dir"
            export REPORT_SNAKEMAKE_VERSION={params.snakemake_version:q}
            {params.quarto:q} render ".run_summary.qmd" \
              --to html \
              --output "run_summary.html" \
              -P "results_dir:${{results_abs}}" \
              -P "samples:{params.samples}" \
              -P "run_summary_tsv:run_summary.tsv" \
              -P "review_tsv:samples_requiring_review.tsv" \
              -P "stability_summary:interpretation_stability.tsv" \
              -P "explorer_json:${{explorer_json_abs}}" \
              -P "interpretation_json:${{interpretation_json_abs}}" \
              -P "genotype_dashboard_html:report/genotype-frequencies.html" \
              -P "explorer_enabled:{params.explorer_enabled}" \
              -P "genoflu_enabled:{params.genoflu_enabled}" \
              -P "coverage_threshold:{params.coverage_threshold}" \
              -P "coverage_breadth_threshold:{params.coverage_breadth_threshold}" \
              -P "max_n_fraction:{params.max_n_fraction}"
            rm -rf "$runtime_dir"
        )

        rm -f "$temp_qmd"
        rm -rf "$output_dir/.run_summary_files"
        rm -rf "$temp_report_dir"
        python {input.amino_script:q} embed --report {output.html:q} --amino {input.amino_acids:q}
        """


# -----------------------------------------------------------------------------
# GenoFLU, gated by QC-passing H5 HA plus a QC-passing resolved NA subtype
# -----------------------------------------------------------------------------
rule genoflu:
    input:
        flag=f"{RESULTS}/{{sample}}/genoflu/h5.flag",
        fasta=f"{RESULTS}/{{sample}}/merged/consensus_all_segments.fasta",
        summary=f"{RESULTS}/{{sample}}/summary/blast_top_hits.csv",
        runner="scripts/run_genoflu_safe.py"
    output:
        tsv=f"{RESULTS}/{{sample}}/genoflu/GenoFLU.tsv"
    log:
        f"{RESULTS}/{{sample}}/genoflu/genoflu.log"
    conda:
        "envs/genoflu.yaml"
    shell:
        r"""
        set -euo pipefail
        mkdir -p "$(dirname {output.tsv:q})"

        h5_status="$(tr -d '\r\n' < {input.flag:q})"

        if [[ "$h5_status" == "DETECTED" ]]; then
            python {input.runner:q} --fasta {input.fasta:q} \
              --output {output.tsv:q} --log {log:q}
        elif [[ "$h5_status" == "NOT_DETECTED" ]]; then
            printf "sample\tstatus\n%s\tH5_NOT_DETECTED\n" {wildcards.sample:q} \
              | tee {log:q} > {output.tsv:q}
        elif [[ "$h5_status" == "INDETERMINATE" ]]; then
            printf "sample\tstatus\n%s\tH5_OR_NA_INDETERMINATE\n" {wildcards.sample:q} \
              | tee {log:q} > {output.tsv:q}
        else
            echo "Unexpected H5+NA screen status: '$h5_status'" > {log:q}
            exit 1
        fi
        """

# -----------------------------------------------------------------------------
# Run-level provenance
# -----------------------------------------------------------------------------

# Primary sequencing inputs used to generate the genomic result.
# These are recorded by path, size, and SHA-256 but are not copied into the
# replay archive because raw-read files may be very large.
PRIMARY_INPUT_SPECS = [
    (sample, SAMPLE_FASTQ[sample])
    for sample in SAMPLES
]

# Replay-sensitive scientific inputs used to interpret a WINGS run.
# These are recorded by path and SHA-256 in run_provenance.json so that a
# historical interpretation can be tied to the exact contextual snapshots
# available at the time of analysis.
REPLAY_INPUT_SPECS = [
    ("metadata", METADATA_FILE),
    ("validated_metadata", f"{RESULTS}/metadata/validated_metadata.tsv"),
    ("genotype_frequencies", f"{RESULTS}/run_summary/public_genotype_frequencies.json"),
]

if CONTEXT_SELECTION:
    REPLAY_INPUT_SPECS.append(("context_setup", CONTEXT_SELECTION))

if REFERENCE_ENABLED and REFERENCE_AUTO_FETCH:
    REPLAY_INPUT_SPECS.extend([
        ("public_reference_acquisition", REFERENCE_ACQUISITION_JSON),
        ("public_reference_acquisition_audit", os.path.join(REFERENCE_ACQUISITION_DIR, "selection_audit.tsv")),
    ])

if REFERENCE_ENABLED:
    REPLAY_INPUT_SPECS.extend([
        ("public_reference_manifest", REFERENCE_MANIFEST),
        ("public_reference_provenance", REFERENCE_PROVENANCE),
    ])

    # Preserve the exact contextual trees used by the historical run.
    # Generated contextual-reference trees are required dependencies; for
    # externally supplied trees, archive each segment that actually exists.
    if REFERENCE_TREE_DIR:
        for segment in SEGMENT_SEQUENCE:
            tree_path = str(
                Path(REFERENCE_TREE_DIR)
                / REFERENCE_TREE_PATTERN.format(segment=segment)
            )
            if REFERENCE_BUILD_CONTEXTUAL or Path(tree_path).is_file():
                REPLAY_INPUT_SPECS.append(
                    (
                        f"public_reference_tree_{segment}",
                        tree_path,
                    )
                )

if RUN_CONCORDANCE and CONCORDANCE_ECOLOGY_INPUT:
    REPLAY_INPUT_SPECS.append(
        ("ecological_context", CONCORDANCE_ECOLOGY_INPUT[0])
    )
elif ECOLOGY_ENABLED:
    REPLAY_INPUT_SPECS.append(
        ("ecological_context", ECOLOGY_JSON)
    )

REPLAY_PHENOLOGY_INPUT = (
    FROZEN_PHENOLOGY or PHENOLOGY_OUTPUT
)

if FROZEN_PHENOLOGY or PHENOLOGY_ENABLED or (
    RUN_CONCORDANCE and bool(CONCORDANCE_PHENOLOGY_INPUT)
):
    REPLAY_INPUT_SPECS.append(
        ("phenology", REPLAY_PHENOLOGY_INPUT)
    )

if SURVEILLANCE_EFFORT_ENABLED:
    REPLAY_INPUT_SPECS.append(
        ("surveillance_effort", SURVEILLANCE_EFFORT_FILE)
    )

if OUTBREAK_ENABLED:
    REPLAY_INPUT_SPECS.append(
        ("aphis_snapshot", APHIS_CSV)
    )
    if "provenance" in OUTBREAK_CONFIG or Path(APHIS_PROVENANCE).is_file():
        REPLAY_INPUT_SPECS.append(
            ("aphis_provenance", APHIS_PROVENANCE)
        )

if EBIRD_STATUS_INPUT:
    REPLAY_INPUT_SPECS.append(("ebird_status", EBIRD_STATUS_FILE))

REPLAY_EBIRD_CONTEXT = (
    FROZEN_EBIRD_CONTEXT
    or f"{RESULTS}/run_summary/ebird/ebird_samples.tsv"
)
REPLAY_EBIRD_TERMS = (
    FROZEN_EBIRD_TERMS
    or f"{RESULTS}/run_summary/ebird/terms_of_use.txt"
)
REPLAY_EBIRD_CITATION = (
    FROZEN_EBIRD_CITATION
    or f"{RESULTS}/run_summary/ebird/recommended_citation.txt"
)

if FROZEN_EBIRD_CONTEXT or EBIRD_ENABLED or (
    not EBIRD_DECLARED and Path(REPLAY_EBIRD_CONTEXT).is_file()
):
    REPLAY_INPUT_SPECS.append(
        ("ebird_context", REPLAY_EBIRD_CONTEXT)
    )

    if (
        FROZEN_EBIRD_TERMS
        or EBIRD_ENABLED
        or Path(REPLAY_EBIRD_TERMS).is_file()
    ):
        REPLAY_INPUT_SPECS.append(
            ("ebird_terms", REPLAY_EBIRD_TERMS)
        )

    if (
        FROZEN_EBIRD_CITATION
        or EBIRD_ENABLED
        or Path(REPLAY_EBIRD_CITATION).is_file()
    ):
        REPLAY_INPUT_SPECS.append(
            ("ebird_citation", REPLAY_EBIRD_CITATION)
        )


# WINGS_PROVENANCE_ACCURACY_V1_BEGIN
# These are environment definitions, not proof that every tool executed.
# Keep the declared DAG inputs and recorded definitions in one mapping.
PROVENANCE_ENVIRONMENTS = {
    "blast": "envs/blast.yaml",
    "coverage": "envs/coverage.yaml",
    "fastplong": "envs/fastplong.yaml",
    "genoflu": "envs/genoflu.yaml",
    "medaka": "envs/medaka.yaml",
    "nanoplot": "envs/nanoplot.yaml",
    "phenology": "envs/phenology.yaml",
    "phylogeny": "envs/phylogeny.yaml",
    "porechop": "envs/porechop.yaml",
    "py-tools": "envs/py-tools.yaml",
    "pysam": "envs/pysam.yaml",
    "reporting": REPORTING_ENV,
    "seqtk": "envs/seqtk.yaml",
}
BLAST_DB_MANIFEST = str(Path(str(
    config.get("blast_db_manifest")
    or (Path(BLAST_DB).parent / "database_manifest.tsv")
)).expanduser())
# WINGS_PROVENANCE_ACCURACY_V1_END


rule effective_run_config:
    output:
        json=EFFECTIVE_CONFIG_JSON
    params:
        # Snakemake tracks this value, including nested and CLI overrides.
        serialized=lambda wildcards: json.dumps(dict(config), indent=2, sort_keys=True)
    run:
        path = Path(output.json)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(params.serialized + "\n", encoding="utf-8")


rule run_provenance:
    input:
        config=EFFECTIVE_CONFIG_JSON,
        attempt_provenance=(
            [os.environ["WINGS_ATTEMPT_PROVENANCE"]]
            if os.environ.get("WINGS_ATTEMPT_PROVENANCE")
            else []
        ),
        snakefile="Snakefile",
        blast_manifest=BLAST_DB_MANIFEST,
        blast_database=blast_db_files,
        script="scripts/write_run_provenance.py",
        primary_inputs=[
            path for _, path in PRIMARY_INPUT_SPECS
        ],
        replay_inputs=[path for _, path in REPLAY_INPUT_SPECS],
        envs=list(PROVENANCE_ENVIRONMENTS.values())
    output:
        tsv=f"{RESULTS}/run_summary/run_provenance.tsv",
        json=f"{RESULTS}/run_summary/run_provenance.json"
    params:
        repo_root=".",
        sample_count=len(SAMPLES),
        snakemake_version=SNAKEMAKE_VERSION,
        irma_image=IRMA_IMAGE,
        irma_module=IRMA_MODULE,
        irma_runtime=IRMA_RUNTIME,
        vadr_image=VADR_IMAGE,
        vadr_mkey=VADR_MKEY,
        vadr_runtime=VADR_RUNTIME,
        medaka_model=MEDAKA_MODEL or "AUTO",
        medaka_model_records=MEDAKA_MODEL_RECORDS,
        medaka_fail_soft="true" if MEDAKA_FAIL_SOFT else "false",
        coverage_min_depth=COVERAGE_MIN,
        coverage_min_breadth=COVERAGE_MIN_BREADTH,
        segment_max_n_fraction=SEGMENT_MAX_N_FRACTION,
        blast_min_identity=BLAST_MIN_IDENTITY,
        blast_min_query_coverage=BLAST_MIN_QUERY_COVERAGE,
        blast_max_target_seqs=BLAST_MAX_TARGET_SEQS,
        blast_max_hsps=BLAST_MAX_HSPS,
        blast_db_prefix=BLAST_DB,
        env_args=" ".join(
            "--env " + shlex.quote(f"{label}={path}")
            for label, path in PROVENANCE_ENVIRONMENTS.items()
        ),
        replay_args=" ".join(
            "--replay-input " + shlex.quote(f"{label}={path}")
            for label, path in REPLAY_INPUT_SPECS
        ),
        primary_args=" ".join(
            "--primary-input " + shlex.quote(f"{label}={path}")
            for label, path in PRIMARY_INPUT_SPECS
        )
    conda:
        "envs/py-tools.yaml"
    shell:
        r"""
        set -euo pipefail
        python {input.script:q} \
          --output-tsv {output.tsv:q} \
          --output-json {output.json:q} \
          --repo-root {params.repo_root:q} \
          --config {input.config:q} \
          --snakefile {input.snakefile:q} \
          --blast-manifest {input.blast_manifest:q} \
          --blast-db-prefix {params.blast_db_prefix:q} \
          {params.primary_args} \
          {params.replay_args} \
          --sample-count {params.sample_count} \
          --snakemake-version {params.snakemake_version:q} \
          --irma-image {params.irma_image:q} \
          --irma-module {params.irma_module:q} \
          --irma-runtime {params.irma_runtime:q} \
          --vadr-image {params.vadr_image:q} \
          --vadr-mkey {params.vadr_mkey:q} \
          --vadr-runtime {params.vadr_runtime:q} \
          --medaka-model {params.medaka_model:q} \
          --medaka-model-records {params.medaka_model_records} \
          --medaka-fail-soft {params.medaka_fail_soft:q} \
          --coverage-min-depth {params.coverage_min_depth} \
          --coverage-min-breadth {params.coverage_min_breadth} \
          --segment-max-n-fraction {params.segment_max_n_fraction} \
          --blast-min-identity {params.blast_min_identity} \
          --blast-min-query-coverage {params.blast_min_query_coverage} \
          --blast-max-target-seqs {params.blast_max_target_seqs} \
          --blast-max-hsps {params.blast_max_hsps} \
          {params.env_args}
        """


# -----------------------------------------------------------------------------
# Historical replay archive
# -----------------------------------------------------------------------------
rule archive_replay_inputs:
    input:
        provenance=f"{RESULTS}/run_summary/run_provenance.json",
        script="scripts/archive_replay_inputs.py"
    output:
        current=REPLAY_ARCHIVE_CURRENT
    params:
        repo_root=".",
        archive_root=REPLAY_ARCHIVE_DIR
    conda:
        "envs/py-tools.yaml"
    shell:
        r"""
        set -euo pipefail
        python {input.script:q} \
          --manifest {input.provenance:q} \
          --repo-root {params.repo_root:q} \
          --archive-root {params.archive_root:q} \
          --output-index {output.current:q}
        """


# -----------------------------------------------------------------------------
# Historical interpretation archive
# -----------------------------------------------------------------------------
rule archive_interpretation_outputs:
    input:
        provenance=f"{RESULTS}/run_summary/run_provenance.json",
        replay_snapshot=REPLAY_ARCHIVE_CURRENT,
        artifacts=INTERPRETATION_ARCHIVE_INPUTS,
        script="scripts/archive_interpretation_outputs.py"
    output:
        current=INTERPRETATION_ARCHIVE_CURRENT
    params:
        results_root=RESULTS,
        archive_root=REPLAY_ARCHIVE_DIR
    conda:
        "envs/py-tools.yaml"
    shell:
        r"""
        set -euo pipefail
        python {input.script:q} \
          --provenance {input.provenance:q} \
          --results-root {params.results_root:q} \
          --archive-root {params.archive_root:q}
        test -s {output.current:q}
        """


# -----------------------------------------------------------------------------
# Portable WINGS report bundle
# -----------------------------------------------------------------------------
rule wings_report_bundle:
    input:
        run_summary=f"{RESULTS}/run_summary/run_summary.html",
        provenance_tsv=f"{RESULTS}/run_summary/run_provenance.tsv",
        provenance_json=f"{RESULTS}/run_summary/run_provenance.json",
        reports=expand(
            f"{RESULTS}/{{sample}}/summary/{{sample}}.sample_summary.html",
            sample=SAMPLES,
        ),
        builder="scripts/build_report_bundle.py",
        codec="scripts/wings_bundle_format.py"
    output:
        bundle=f"{RESULTS}/wings_report_bundle.wings"
    shell:
        r"""
        set -euo pipefail
        python {input.builder:q} \
          --run-summary {input.run_summary:q} \
          --provenance {input.provenance_json:q} \
          --output {output.bundle:q} \
          {input.reports:q}
        """

# WINGS_AMINO_ACIDS_RULES_V1
include: "scripts/amino_acids.smk"
