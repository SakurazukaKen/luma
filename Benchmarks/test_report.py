import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class CrossClientReport(unittest.TestCase):
    def setUp(self):
        self.rows = [
            dict(path=f'{i}.jpg', group=str(i), session=split, burst=str(i), nearDuplicate=str(i),
                 sha256=f'{i:064x}', authorization='synthetic-v1', split=split, rating=5)
            for i, split in enumerate(['tune', 'blind', 'blind', 'blind'])
        ]
        self.result = dict(client='web', device='test tablet', metric='rating', observed={})

    def export(self, raw_result=None):
        with tempfile.TemporaryDirectory() as folder:
            manifest = Path(folder) / 'manifest.json'
            result = Path(folder) / 'result.json'
            manifest.write_text(json.dumps(self.rows))
            result.write_text(raw_result or json.dumps(self.result))
            return subprocess.run([sys.executable, '-B', Path(__file__).with_name('report.py'),
                                   manifest, result], text=True, capture_output=True)

    def test_replayed_ratings_include_clear_unknown_missing_and_unexpected_groups(self):
        self.rows[0].update(rating=None, trialRating=0)
        self.result['observed'] = {'0.jpg': 0, '1.jpg': None, '2.jpg': 4, 'extra.jpg': 1}
        run = self.export()
        self.assertEqual(run.returncode, 0, run.stderr)
        report = json.loads(run.stdout)
        self.assertEqual(report['results']['tune']['correct'], [1, 1])
        blind = report['results']['blind']
        self.assertEqual(blind['sessions'], 1)
        self.assertEqual(blind['coverage'], [2, 3])
        self.assertEqual(blind['unknown'], [1, 3])
        self.assertEqual(blind['correct'], [0, 3])
        self.assertEqual(blind['failures'], {
            '1.jpg': dict(expected=5, actual=None),
            '2.jpg': dict(expected=5, actual=4),
            '3.jpg': dict(expected=5, actual='missing'),
        })
        self.assertEqual(report['unexpected'], {'extra.jpg': 1})

    def test_worker_export_keeps_measurements_and_leaves_missing_readings_null(self):
        self.result.update(
            client='worker', device='test GPU', os='test OS', backend='test runtime',
            model=dict(name='test model', version='v2', license='test only'),
            preprocessing='resize 128', peakRSSBytes=4096, peakVRAMBytes=1024,
            stages=dict(network=dict(seconds=0), decode=dict(seconds=0.01),
                        inference=dict(seconds=0.2, peakRSSBytes=2048), write=dict(seconds=None)))
        run = self.export()
        self.assertEqual(run.returncode, 0, run.stderr)
        report = json.loads(run.stdout)
        for key in ('device', 'client', 'os', 'backend', 'metric', 'preprocessing',
                    'model', 'peakRSSBytes', 'peakVRAMBytes'):
            self.assertEqual(report[key], self.result[key])
        self.assertEqual(report['stages']['network']['seconds'], 0)
        self.assertEqual(report['stages']['decode']['seconds'], 0.01)
        self.assertEqual(report['stages']['inference']['peakRSSBytes'], 2048)
        self.assertIsNone(report['stages']['write']['seconds'])
        self.assertIsNone(report['stages']['cold']['seconds'])
        self.assertIsNone(report['concurrentP95Seconds'])

    def test_invalid_measurements_do_not_export_a_report(self):
        for change in (
            dict(device=' '), dict(model={'license': 3}), dict(model={'version': ''}),
            dict(preprocessing=False), dict(peakRSSBytes=1.5), dict(peakVRAMBytes=-1),
            dict(concurrentP95Seconds=float('inf')), dict(stages={'decode': {'seconds': True}}),
            dict(stages={'write': {'seconds': -0.01}}), dict(stages={'cold': {'sec': 1}})
        ):
            with self.subTest(change=change):
                self.result = dict(client='mac', device='test', metric='rating', observed={})
                self.result.update(change)
                run = self.export()
                self.assertEqual(run.returncode, 2)
                self.assertEqual(run.stdout, '')
                self.assertNotIn('Traceback', run.stderr)

    def test_invalid_splits_and_non_star_values_are_rejected(self):
        for split in ('blind', 'unknown'):
            with self.subTest(split=split):
                self.rows[-1]['split'] = split
                self.rows[0]['split'] = 'blind'
                self.assertEqual(self.export().returncode, 2)
        self.rows[0]['split'] = 'tune'
        self.rows[-1]['split'] = 'blind'
        for invalid in (True, 6, '4'):
            with self.subTest(invalid=invalid):
                self.result['observed'] = {'0.jpg': invalid}
                self.assertEqual(self.export().returncode, 2)
        self.result['observed'] = {}
        self.rows[-1]['trialRating'] = -1
        self.assertEqual(self.export().returncode, 2)

    def test_reviewed_model_metric_counts_incorrect_unknown_and_failed_groups(self):
        self.result.update(client='worker', metric='character-top5',
                           observed={'0.jpg': True, '1.jpg': None, '2.jpg': False},
                           errors={'3.jpg': 'decode failed'})
        run = self.export()
        self.assertEqual(run.returncode, 0, run.stderr)
        report = json.loads(run.stdout)
        self.assertIsNone(report['model']['license'])
        self.assertIsNone(report['peakVRAMBytes'])
        self.assertEqual(report['results']['tune']['correct'], [1, 1])
        blind = report['results']['blind']
        self.assertEqual(blind['coverage'], [2, 3])
        self.assertEqual(blind['unknown'], [1, 3])
        self.assertEqual(blind['correct'], [0, 3])
        self.assertEqual(blind['failures']['2.jpg'], dict(expected=True, actual=False))
        self.assertEqual(blind['failures']['3.jpg']['error'], 'decode failed')

    def test_rejects_conflicting_observations_and_unattributed_results(self):
        for change in (dict(client=None), dict(metric=None), dict(errors=[]),
                       dict(errors={'0.jpg': 'failed'}, observed={'0.jpg': 0}),
                       dict(errors={'extra.jpg': 'failed'}), dict(errors={'0.jpg': ''})):
            with self.subTest(change=change):
                self.result = dict(client='lightroom', device='test', metric='rating', observed={})
                self.result.update(change)
                run = self.export()
                self.assertEqual(run.returncode, 2)
                self.assertNotIn('Traceback', run.stderr)

    def test_rejects_ambiguous_or_incomplete_manifest_identifiers(self):
        for change in (dict(session=' '), dict(group=''), dict(authorization=1),
                       dict(sha256='bad hash'), dict(sha256='A' * 64)):
            with self.subTest(change=change):
                self.rows[0]['sha256'] = 'a' * 64
                original = self.rows[1]
                self.rows[1] = dict(original, **change)
                run = self.export()
                self.rows[1] = original
                self.assertEqual(run.returncode, 2)
                self.assertNotIn('Traceback', run.stderr)

    def test_duplicate_observation_cannot_overwrite_an_earlier_failure(self):
        run = self.export('{"client":"web","metric":"rating","observed":{"0.jpg":1,"0.jpg":5}}')
        self.assertEqual(run.returncode, 2)
        self.assertIn('0.jpg', run.stderr)
