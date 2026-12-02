"""Behavioral checks for metadata-driven acquisition, without network access."""
import csv
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/'scripts'))
import fetch_contextual_references as fetch
import phylodynamic_references as remote
import select_contextual_references as select
from prepare_public_references import prepare


class AcquisitionTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.metadata = self.root/'study.tsv'
        self.metadata.write_text('sample_id\tcollection_date\tcountry\tstate\tsubtype\n'
            'A\t2025-10-22\tUSA\tMassachusetts\tH5N1\n'
            'B\t2026-05-13\tCanada\tOntario\tH5N1\n')
        self.cfg = dict(lookback_days=7, lookahead_days=7, cache_dir=str(self.root/'cache'))

    def row(self, accession='AB123.1', **kwargs):
        return dict(dict(accession=accession, country='USA', state='Massachusetts',
            collection_date='2025-10-20', segment='HA', subtype='H5N1',
            isolate='A/goose/example/2025', host='Anas platyrhynchos'), **kwargs)

    def test_paired_country_date_windows_not_global_envelope(self):
        scope = fetch.study_scope(self.metadata, self.root, self.cfg)
        self.assertTrue(fetch.match_scope(self.row(), scope))
        self.assertFalse(fetch.match_scope(self.row(collection_date='2026-05-13'), scope))
        self.assertFalse(fetch.match_scope(self.row(country='Canada'), scope))
        self.assertFalse(fetch.match_scope(self.row(collection_date='2025-10'), scope))
        self.assertFalse(fetch.match_scope(self.row(country='Mexico'), scope))
        self.assertTrue(fetch.match_scope(self.row(country='CAN', collection_date='2026-05-14'), scope))

    def test_acquisition_outputs_join_existing_preparation_and_audit_exclusions(self):
        rows = [(self.row(), 'ACGT'),
                (self.row('AB124.1', state='Maine'), 'ACGT'),
                (self.row('AB125.1', collection_date='2009-01-01'), 'ACGT'),
                (self.row('AB126.1', collection_date='2025'), 'ACGT'),
                (self.row('AB127.1', subtype='H1N1'), 'ACGT'),
                (self.row('AB128.1', segment=''), 'ACGT')]
        result = fetch.acquire(self.metadata, self.root, self.root/'out', self.cfg, records=rows)
        self.assertEqual(result['counts']['retained_records'], 2)
        self.assertEqual(result['counts']['same_state'], 1)
        self.assertEqual(result['counts']['same_country_background'], 1)
        prepared = prepare(self.root/'out/source.fasta', self.root/'out/metadata.tsv', self.root/'prepared')
        self.assertEqual(prepared['join']['matched_records'], 2)
        self.assertEqual(prepared['issues']['errors'], 0)
        self.assertIn('AB123.1', (self.root/'out/selection_audit.tsv').read_text())
        self.assertEqual(len(result['scope']['metadata_sha256']), 64)

    def test_query_no_private_sample_ids_dates_or_states(self):
        scope = fetch.study_scope(self.metadata, self.root, self.cfg)
        query = fetch.query_for_scope(scope)
        self.assertIn('H5N1', query)
        self.assertIn('Canada', query)
        self.assertNotIn('2025', query)
        self.assertNotIn('Massachusetts', query)
        self.assertNotIn('Ontario', query)

    def test_scope_changes_when_metadata_changes(self):
        old = fetch.study_scope(self.metadata, self.root, self.cfg)
        self.metadata.write_text(self.metadata.read_text().replace('2025-10-22', '2024-10-22'))
        new = fetch.study_scope(self.metadata, self.root, self.cfg)
        self.assertNotEqual(old['metadata_sha256'], new['metadata_sha256'])
        self.assertFalse(fetch.match_scope(self.row(), new))

    def test_subtype_inferred_from_coverage_no_filename_dates(self):
        self.metadata.write_text('sample_id\tcollection_date\tcountry\tstate\nA\t2025-10-22\tUSA\tMaine\n')
        p = self.root/'A/coverage/coverage.tsv'
        p.parent.mkdir(parents=True)
        p.write_text('contig\nA_HA_H5\nA_NA_N1\n')
        self.assertEqual(fetch.study_scope(self.metadata, self.root, self.cfg)['subtypes'], ['H5'])

    def test_bad_study_metadata_stops_before_network(self):
        self.metadata.write_text('sample_id\tcollection_date\tcountry\nA\t\tUSA\n')
        with patch.object(fetch, 'remote_records') as request:
            with self.assertRaisesRegex(ValueError, 'exact collection_date'):
                fetch.acquire(self.metadata, self.root, self.root/'out', self.cfg)
            request.assert_not_called()

    def test_empty_match_does_not_leave_success_manifest(self):
        out = self.root/'out'
        fetch.acquire(self.metadata, self.root, out, self.cfg, records=[(self.row(), 'ACGT')])
        with self.assertRaisesRegex(ValueError, 'No references match'):
            fetch.acquire(self.metadata, self.root, out, self.cfg,
                records=[(self.row(collection_date='2000-01-01'), 'ACGT')])
        self.assertFalse((out/'acquisition.json').exists())

    def test_duplicate_accessions_rejected(self):
        with self.assertRaisesRegex(ValueError, 'Duplicate'):
            fetch.acquire(self.metadata, self.root, self.root/'out', self.cfg,
                records=[(self.row(), 'ACGT'), (self.row(), 'ACGT')])

    def test_country_background_priority_follows_local_reference(self):
        target = dict(genotype='D1.1', state='Massachusetts', country='USA',
                      collection_date='2025-10-22', sample_id='A', segment_calls={})
        local = dict(genotype='D1.1', state='Massachusetts', country='USA',
                     collection_date='2025-10-20', reference_id='LOCAL')
        background = dict(local, state='Maine', collection_date='2025-10-22')
        self.assertLess(select.candidate_priority(local, target, 'HA'),
                        select.candidate_priority(background, target, 'HA'))

    def test_frozen_ncbi_responses_reused_offline(self):
        xml = b"""<GBSet><GBSeq><GBSeq_accession-version>AB123.1</GBSeq_accession-version>
        <GBSeq_definition>Influenza A virus H5N1 segment 4</GBSeq_definition>
        <GBSeq_sequence>acgt</GBSeq_sequence><GBSeq_feature-table><GBFeature>
        <GBFeature_key>source</GBFeature_key><GBFeature_quals>
        <GBQualifier><GBQualifier_name>country</GBQualifier_name><GBQualifier_value>USA: Massachusetts</GBQualifier_value></GBQualifier>
        <GBQualifier><GBQualifier_name>collection_date</GBQualifier_name><GBQualifier_value>20-Oct-2025</GBQualifier_value></GBQualifier>
        <GBQualifier><GBQualifier_name>segment</GBQualifier_name><GBQualifier_value>4</GBQualifier_value></GBQualifier>
        <GBQualifier><GBQualifier_name>isolate</GBQualifier_name><GBQualifier_value>example</GBQualifier_value></GBQualifier>
        </GBFeature_quals></GBFeature></GBSeq_feature-table></GBSeq></GBSet>"""
        class FakeNCBI:
            def request(self, utility, params):
                if utility == 'esearch':
                    return b'<eSearchResult><Count>1</Count><QueryKey>1</QueryKey><WebEnv>x</WebEnv><QueryTranslation>test</QueryTranslation></eSearchResult>'
                if params['rettype'] == 'acc':
                    return b'AB123.1\n'
                return xml
        with patch.object(remote, 'NCBI', return_value=FakeNCBI()):
            first = fetch.acquire(self.metadata, self.root, self.root/'out', self.cfg)
        with patch.object(remote.NCBI, 'request', side_effect=AssertionError('Network used in offline mode')):
            second = fetch.acquire(self.metadata, self.root, self.root/'out2', dict(self.cfg, offline=True))
        self.assertEqual(first['files_sha256']['source.fasta'], second['files_sha256']['source.fasta'])
        self.assertEqual(first['retrieved_at'], second['retrieved_at'])
        self.assertEqual(first['source_manifest']['count'], 1)
        self.assertTrue(first['source_manifest']['accessions_sha256'])

    def test_skipped_display_keeps_legacy_json_and_records_supplied_acquisition(self):
        from contextlib import redirect_stderr
        from io import StringIO
        import finalize_contextual_references as final

        context = self.root / 'context'
        context.mkdir()
        (context / 'contextual_tip_manifest.tsv').write_text('tip_label\ttip_kind\tsegment\n')
        display = self.root / 'display'
        args = ['--context-dir', str(context), '--output-dir', str(display)]
        legacy = {'skipped': True, 'reason': 'no_public_reference_rows'}
        acquisition = {
            'schema': 'wings.contextual-acquisition.v1',
            'retrieved_at': '2025-11-01T00:00:00+00:00',
        }
        acquisition_path = self.root / 'acquisition.json'
        acquisition_path.write_text(json.dumps(acquisition))
        cases = [
            (['--retrieved-on', '2025-11-01'], legacy),
            (['--acquisition-provenance', str(acquisition_path)], dict(legacy, acquisition=acquisition)),
        ]
        for options, expected in cases:
            with self.subTest(options=options), redirect_stderr(StringIO()):
                self.assertEqual(final.main(args + options), 0)
                for name in ('provenance.json', 'finalize_summary.json'):
                    self.assertEqual(json.loads((display / name).read_text()), expected)

    def test_finalized_display_retains_acquisition_date_and_scope(self):
        from contextlib import redirect_stdout
        from io import StringIO
        import finalize_contextual_references as final
        acquisition = fetch.acquire(self.metadata, self.root, self.root/'out', self.cfg,
                                    records=[(self.row(), 'ACGT')])
        context = self.root/'trees'
        context.mkdir()
        fields = ['tip_label', 'tip_kind', 'segment', 'accession', 'reference_id',
                  'isolate', 'collection_date', 'country', 'state', 'host']
        with (context/'contextual_tip_manifest.tsv').open('w', newline='') as f:
            w = csv.DictWriter(f, fieldnames=fields, delimiter='\t')
            w.writeheader()
            for i, segment in enumerate(select.SEGMENTS):
                acc = f'AB{200+i}.1'
                w.writerow(dict(tip_label=acc, tip_kind='public_reference', segment=segment,
                    accession=acc, reference_id='PUB', isolate='example',
                    collection_date='2025-10-20', country='USA', state='Massachusetts', host='Anas'))
                (context/f'{segment}.contextual.treefile').write_text(f'({acc}:0.1,STUDY:0.2);')
        with redirect_stdout(StringIO()):
            self.assertEqual(final.main(['--context-dir', str(context), '--output-dir', str(self.root/'display'),
                '--acquisition-provenance', str(self.root/'out/acquisition.json')]), 0)
        record = json.loads((self.root/'display/provenance.json').read_text())
        self.assertEqual(record['retrieved_on'], acquisition['retrieved_at'][:10])
        self.assertEqual(record['acquisition']['scope']['metadata_sha256'], acquisition['scope']['metadata_sha256'])
        self.assertEqual(len(record['tree_sha256']), 8)

        # Simulate a rerun where a previously published tree was skipped.
        (context/'NA.contextual.treefile').write_bytes(b'')
        display = self.root/'display'
        with redirect_stdout(StringIO()):
            self.assertEqual(final.main(['--context-dir', str(context), '--output-dir', str(display),
                '--acquisition-provenance', str(self.root/'out/acquisition.json')]), 0)
        record = json.loads((display/'provenance.json').read_text())
        self.assertEqual(record['segment_counts']['NA']['status'], 'SKIPPED')
        self.assertNotIn('NA', record['tree_sha256'])
        self.assertEqual((display/'trees/NA_Tree.newick').read_bytes(), b'')
        self.assertEqual(record['segment_counts']['HA']['status'], 'READY')
        self.assertIn('HA', record['tree_sha256'])
        self.assertTrue((display/'trees/HA_Tree.newick').stat().st_size)

        (context/'NA.contextual.treefile').unlink()
        with self.assertRaisesRegex(FileNotFoundError, 'NA.contextual.treefile'):
            final.main(['--context-dir', str(context), '--output-dir', str(display),
                '--acquisition-provenance', str(self.root/'out/acquisition.json')])

    def test_remote_override_preserves_existing_phylodynamics_query(self):
        scope = dict(subtypes=['H5'], segments=['HA'])
        self.assertIn('hemagglutinin', remote.query_for(scope))
        cfg = dict(remote.REFERENCE_DEFAULTS, cache_dir=str(self.root/'cache'))
        with patch.object(remote, 'accession_snapshot', return_value={'accessions': []}) as frozen:
            self.assertEqual(list(remote.remote_records(scope, cfg, client=object(), query='metadata-country-query')), [])
            self.assertEqual(frozen.call_args.args[2], 'metadata-country-query')


if __name__ == '__main__':
    unittest.main()
