#!/usr/bin/env python3
"""Acquire a frozen public reference pool from study geography and collection dates.

NCBI search is deliberately broader than selection: public subtype/country terms
are sent remotely; collection-date windows are checked against source qualifiers
locally, never publication or accession dates. No private sample identifiers,
coordinates, or collection dates enter the NCBI query. Existing GenoFLU selection
then prioritizes matching genotypes/segment types, state, and temporal distance.
"""
from __future__ import annotations

import argparse
from collections import Counter
import csv
from datetime import date, datetime, timedelta, timezone
import hashlib
import json
import os
from pathlib import Path
import re

from phylodynamic_references import (
    REFERENCE_DEFAULTS, atomic, matches_subtype, remote_records, save, serotypes,
)
from select_contextual_references import SEGMENTS, normalize_country, read_tsv

DEFAULTS = dict(lookback_days=365, lookahead_days=30, subtypes=[],
                snapshot='initial', offline=False, max_records=250000,
                batch_size=100, email_env='NCBI_EMAIL', api_key_env='NCBI_API_KEY')
MISSING = {'', 'unknown', 'n/a', 'na', 'none', 'null', 'nan'}


def exact_date(value):
    value = str(value or '').strip()
    if not re.fullmatch(r'\d{4}-\d{2}-\d{2}', value):
        return None
    try:
        return date.fromisoformat(value)
    except ValueError:
        return None


def nation(value):
    text = str(value or '').strip()
    if text.casefold() in MISSING:
        return ''
    return normalize_country({'USA': 'USA', 'CAN': 'Canada', 'MEX': 'Mexico'}.get(text.upper(), text))


def settings(raw):
    cfg = dict(DEFAULTS, **{k: raw[k] for k in DEFAULTS if k in raw})
    for key in ('lookback_days', 'lookahead_days'):
        if type(cfg[key]) is not int or not 0 <= cfg[key] <= 3650:
            raise ValueError(key + ' must be an integer between 0 and 3650')
    # Reuse transport validation without changing the phylodynamics defaults.
    from phylodynamic_references import reference_configuration
    transport = {k: cfg[k] for k in cfg if k in REFERENCE_DEFAULTS}
    cfg.update(reference_configuration(transport))
    cfg['cache_dir'] = str(Path(raw.get('cache_dir') or
        Path(os.environ.get('XDG_CACHE_HOME', str(Path.home()/'.cache'))) /
        'wings/public-references').expanduser())
    return cfg


def study_scope(metadata, results, raw):
    cfg = settings(raw)
    rows = read_tsv(Path(metadata))
    if not rows:
        raise ValueError('Study metadata has no samples')
    strata = {}
    calls = set(cfg['subtypes'])
    for row in rows:
        sid = (row.get('sample_id') or '').strip()
        when = exact_date(row.get('collection_date'))
        country = nation(row.get('country'))
        if not sid or not when or not country:
            raise ValueError('Automatic contextual references require sample_id, exact '
                             'collection_date (YYYY-MM-DD), and country for every study row')
        state = (row.get('state') or '').strip()
        if state.casefold() in MISSING:
            state = ''
        start = (when - timedelta(days=cfg['lookback_days'])).isoformat()
        end = (when + timedelta(days=cfg['lookahead_days'])).isoformat()
        key = (country, state.casefold(), start, end)
        if key not in strata:
            strata[key] = dict(country=country, state=state, start=start, end=end, samples=[])
        strata[key]['samples'].append(sid)
        if not cfg['subtypes']:
            values = [row.get(k, '') for k in ('subtype', 'potential_subtype', 'ha_call')]
            coverage = Path(results)/sid/'coverage/coverage.tsv'
            if coverage.is_file():
                values += [r.get('contig', '').replace('_', ' ') for r in read_tsv(coverage)]
            for value in values:
                calls.update(re.match(r'H\d+', t)[0] for t in serotypes(value))
    if not calls:
        raise ValueError('No recorded H subtype found in study metadata or coverage; '
                         'set public_references.subtypes explicitly, e.g. [H5]')
    return dict(schema_version=1, strata=[strata[k] for k in sorted(strata)],
                segments=list(SEGMENTS), subtypes=sorted(calls),
                metadata_sha256=hashlib.sha256(Path(metadata).read_bytes()).hexdigest(),
                lookback_days=cfg['lookback_days'], lookahead_days=cfg['lookahead_days'],
                geography_policy='Same country and per-sample collection window are required; '
                    'same state is preferred by downstream genotype selection. Other states '
                    'in the same country are explicit country-level background, not local matches.',
                date_policy='Only exact source collection dates are retained; no date imputation.')


def query_for_scope(scope):
    # NCBI does not reliably index collection dates in nuccore: qualify locally.
    terms = []
    for subtype in scope['subtypes']:
        values = [subtype] if 'N' in subtype else [subtype] + [subtype+'N'+str(n) for n in range(1, 12)]
        terms.extend('"'+v+'"[All Fields]' for v in values)
    countries = set()
    for s in scope['strata']:
        name = s['country']
        if not re.fullmatch(r"[\w .'-]+", name, re.UNICODE):
            raise ValueError('Unsupported characters in study country')
        countries.add(name)
        if name == 'USA':
            countries.add('United States')
    return ('txid11320[Organism:exp] AND (' + ' OR '.join(sorted(set(terms))) +
            ') AND (' + ' OR '.join('"'+c+'"[All Fields]' for c in sorted(countries)) + ')')


def match_scope(row, scope):
    when = exact_date(row.get('collection_date'))
    if not when:
        return []
    country = nation(row.get('country'))
    return [s for s in scope['strata'] if country.casefold() == s['country'].casefold()
            and s['start'] <= when.isoformat() <= s['end']]


FIELDS = ['Accession', 'Segment', 'Isolate', 'Geo_Location', 'Country', 'USA',
          'Host', 'Collection_Date']


def acquire(metadata, results, output, raw, records=None):
    cfg = settings(raw)
    scope = study_scope(metadata, results, raw)
    query = query_for_scope(scope)
    output = Path(output)
    output.mkdir(parents=True, exist_ok=True)
    (output/'acquisition.json').unlink(missing_ok=True)
    fetched_remotely = records is None
    if fetched_remotely:
        records = remote_records(scope, cfg, query=query)
    counts = Counter()
    seen = set()
    # Stream the pool so a large NCBI snapshot does not require all sequences in RAM.
    fasta_tmp = output/'source.fasta.tmp'
    table_tmp = output/'metadata.tsv.tmp'
    audit_tmp = output/'selection_audit.tsv.tmp'
    with fasta_tmp.open('w') as fasta, table_tmp.open('w', newline='') as table, audit_tmp.open('w', newline='') as audit:
        writer = csv.DictWriter(table, fieldnames=FIELDS, delimiter='\t', lineterminator='\n')
        writer.writeheader()
        audit_writer = csv.DictWriter(audit, fieldnames=['accession', 'decision', 'reason', 'matching_sample_ids', 'geography'], delimiter='\t', lineterminator='\n')
        audit_writer.writeheader()
        for row, seq in records:
            acc = row['accession']
            if acc in seen or not re.fullmatch(r'[A-Za-z_]+\d+\.\d+', acc):
                raise ValueError('Duplicate or unversioned public accession: ' + acc)
            seen.add(acc)
            matched = match_scope(row, scope)
            reason = ''
            if row.get('segment') not in SEGMENTS:
                reason = 'unresolved_segment'
            elif not matches_subtype(row.get('subtype', ''), scope['subtypes']):
                reason = 'different_or_unresolved_subtype'
            elif not exact_date(row.get('collection_date')):
                reason = 'missing_partial_or_invalid_collection_date'
            elif not matched:
                reason = 'outside_paired_location_date_scope'
            elif not seq or not set(seq) <= set('ACGTRYSWKMBDHVN'):
                reason = 'missing_or_invalid_nucleotide_sequence'
            counts['source_records'] += 1
            if reason:
                counts['excluded_'+reason] += 1
                audit_writer.writerow(dict(accession=acc, decision='EXCLUDED', reason=reason))
                continue
            state = str(row.get('state') or '').strip()
            local = any(s['state'] and s['state'].casefold() == state.casefold() for s in matched)
            tier = 'same_state' if local else 'same_country_background'
            counts[tier] += 1
            counts['retained_records'] += 1
            fasta.write('>'+acc+'\n'+seq+'\n')
            writer.writerow(dict(Accession=acc, Segment=row['segment'], Isolate=row.get('isolate', ''),
                Geo_Location=nation(row['country']) + (': '+state if state else ''),
                Country=nation(row['country']), USA=state, Host=row.get('host', ''),
                Collection_Date=row['collection_date']))
            audit_writer.writerow(dict(accession=acc, decision='RETAINED', reason='paired_location_date_match',
                matching_sample_ids=';'.join(sorted({sid for s in matched for sid in s['samples']})), geography=tier))
    if not counts['retained_records']:
        raise ValueError('No references match the study location/date/subtype scope; '
                         'inspect selection_audit.tsv.tmp. No broader dates or countries were substituted.')
    for name, tmp in [('source.fasta', fasta_tmp), ('metadata.tsv', table_tmp), ('selection_audit.tsv', audit_tmp)]:
        os.replace(tmp, output/name)
    hashes = {p: hashlib.sha256((output/p).read_bytes()).hexdigest()
              for p in ('source.fasta', 'metadata.tsv', 'selection_audit.tsv')}
    source_manifest = None
    if fetched_remotely:
        manifest_path = Path(cfg['cache_dir'])/cfg['snapshot']/hashlib.sha256(query.encode()).hexdigest()[:20]/'accessions.json'
        manifest = json.loads(manifest_path.read_text())
        source_manifest = {k: manifest[k] for k in
            ('query', 'query_translation', 'count', 'retrieved_at', 'accessions_sha256')}
    record = dict(schema='wings.contextual-acquisition.v1',
        prepared_at=datetime.now(timezone.utc).isoformat(),
        retrieved_at=source_manifest['retrieved_at'] if source_manifest else datetime.now(timezone.utc).isoformat(),
        source_manifest=source_manifest,
        query=query, snapshot=cfg['snapshot'], scope=scope, counts=dict(counts), files_sha256=hashes,
        cache_dir=cfg['cache_dir'], limitations=[
            'Public metadata are not independently verified.',
            'Country background is not evidence of local circulation or transmission.',
            'The existing GenoFLU selector requires assigned avian genomes; acquisition does not guarantee eligible references.'])
    save(output/'acquisition.json', record)
    return record


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for name in ('metadata', 'results', 'output', 'settings'):
        p.add_argument('--'+name, type=Path, required=True)
    args = p.parse_args()
    result = acquire(args.metadata, args.results, args.output, json.loads(args.settings.read_text()))
    print(json.dumps(result['counts'], indent=2))


if __name__ == '__main__':
    main()
