import hashlib
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


class SearchTrial(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        # Distinct files with the same image. No downloaded images or model assets.
        ppm = self.root / 'sample.ppm'
        ppm.write_bytes(b'P6\n128 128\n255\n' + b'\x80\x30\x10' * 128 ** 2)
        jpg = self.root / 'sample.jpg'
        subprocess.run(['sips', '-s', 'format', 'jpeg', ppm, '--out', jpg],
                       check=True, stdout=subprocess.DEVNULL)
        self.rows = []
        for n in range(15):
            path = self.root / f'{n}.jpg'
            data = jpg.read_bytes() + bytes([n])
            path.write_bytes(data)
            self.rows.append(dict(group=str(n), path=path.name, authorization='synthetic-v1',
                                  session=str(n % 3), nearDuplicate=str(n), burst=str(n),
                                  rating=n % 6, sha256=hashlib.sha256(data).hexdigest(),
                                  split='blind' if n % 3 else 'tune'))
        self.manifest = self.root / 'manifest.json'
        self.manifest.write_text(json.dumps(self.rows))
        self.output = self.root / 'run'

    def invoke(self, *args):
        return subprocess.run([sys.executable, Path(__file__).with_name('search.py'), *args],
                              capture_output=True, text=True)

    def trial(self):
        result = self.invoke('run', self.manifest, self.output, '--rounds', '1')
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads((self.output / 'trial.json').read_text())

    def test_unverified_weights_rejected_before_indexing(self):
        model = self.root / 'untrusted'
        model.mkdir()
        (model / 'model.safetensors').write_bytes(b'corrupted')
        result = self.invoke('run', self.manifest, self.output, '--model', model)
        self.assertEqual(result.returncode, 2)
        self.assertIn('SHA-256', result.stderr)
        self.assertFalse((self.output / 'review.json').exists())

    @unittest.skipUnless(os.getenv('LUMA_TEST_MODEL'), 'requires verified local weights')
    def test_offline_semantic_ranking_and_controls(self):
        # Alternate two different pictures. Copies in each group decode identically,
        # but each still has a distinct digest and belongs to a different test burst.
        from PIL import Image
        for row in self.rows:
            path = self.root / row['path']
            n = int(path.stem)
            if n % 2:
                Image.new('RGB', (128, 128), 'blue').save(path)
                data = path.read_bytes() + bytes([n])
                path.write_bytes(data)
                row['sha256'] = hashlib.sha256(data).hexdigest()
        self.manifest.write_text(json.dumps(self.rows))
        (self.root / '1.jpg').write_bytes(b'changed')
        result = self.invoke('run', self.manifest, self.output, '--rounds', '1',
                             '--model', os.environ['LUMA_TEST_MODEL'])
        self.assertEqual(result.returncode, 0, result.stderr)
        trial = json.loads((self.output / 'trial.json').read_text())
        self.assertEqual(trial['coverage'], [9, 10])
        refs = {q['reference'] for q in trial['queries'] if 'reference' in q}
        expected = sorted({r['path'] for r in self.rows if r['split'] == 'blind'}
                          - refs - {'1.jpg'})
        report = json.loads((self.output / 'report.json').read_text())
        for method in ['exact', 'candidate']:
            hits = trial[method]['hits']
            self.assertEqual(sorted(hits['regular0']), expected)
            self.assertEqual(sorted(hits['complex0']), expected)
            for q in trial['queries']:
                if 'reference' in q:
                    parity = int(Path(q['reference']).stem) % 2
                    same = [p for p in expected if int(Path(p).stem) % 2 == parity]
                    # The encoder may give visually identical copies slightly different scores.
                    self.assertCountEqual(hits[q['id']][:len(same)], same)
            self.assertEqual(hits['empty'], [])
            self.assertEqual(hits['rated'], [p for p in expected if int(Path(p).stem) % 6 >= 4])
            self.assertEqual(report[method]['violations'], [])
            self.assertIsNone(report[method]['quality']['regular']['precision'])
            self.assertGreater(trial[method]['textHotP95Ms'], 0)
            self.assertGreater(trial[method]['referenceHotP95Ms'], 0)

    def test_same_snapshot_and_temporary_reference(self):
        trial = self.trial()
        self.assertEqual(trial['coverage'], [10, 10])
        refs = {q['reference'] for q in trial['queries'] if 'reference' in q}
        self.assertTrue(refs)
        self.assertEqual(trial['exact']['hits'], trial['candidate']['hits'])
        for q in trial['queries']:
            paths = trial['exact']['hits'][q['id']]
            self.assertFalse(refs.intersection(paths))
            self.assertTrue(all(int(Path(p).stem) % 3 for p in paths))
            if 'reference' in q:
                self.assertTrue(paths)
        self.assertGreater(trial['candidate']['hotP95Ms'], 0)
        self.assertEqual(self.invoke('run', self.manifest, self.output).returncode, 2)

    def test_frozen_chinese_and_strict_controls(self):
        trial = self.trial()
        self.assertEqual(trial['queries'], json.loads((self.output / 'queries.json').read_text()))
        queries = trial['queries']
        for kind in ('regular', 'complex'):
            self.assertEqual(sum(q['kind'] == kind for q in queries), 30)
        for method in ('exact', 'candidate'):
            hits = trial[method]['hits']
            self.assertEqual(hits['empty'], [])
            self.assertTrue(hits['session'])
            self.assertTrue(all(int(Path(p).stem) % 3 == 1 for p in hits['session']))
            self.assertTrue(all(int(Path(p).stem) % 6 >= 4 for p in hits['rated']))
            self.assertTrue(trial[method]['bytes'])
        self.assertEqual(trial['exact']['hits'], trial['candidate']['hits'])

    def test_blind_judgements_and_missing_results(self):
        trial = self.trial()
        ballot = self.output / 'review.json'
        review = json.loads(ballot.read_text())
        self.assertEqual(review['snapshot'], trial['snapshot'])
        self.assertNotIn('exact', ballot.read_text())
        report = json.loads((self.output / 'report.json').read_text())
        replay = self.invoke('report', self.output, ballot)
        self.assertEqual(json.loads(replay.stdout), report)
        self.assertIsNone(report['web'])
        self.assertIn('empty', report['candidate']['empty'])
        self.assertIn('session', report['candidate']['short'])
        self.assertEqual(report['exact']['violations'], [])
        self.assertIsNone(report['exact']['quality']['reference']['precision'])
        for vote in review['judgements']:
            vote['relevant'] = False
        ballot.write_text(json.dumps(review))
        result = self.invoke('report', self.output, ballot)
        self.assertEqual(result.returncode, 0, result.stderr)
        quality = json.loads(result.stdout)['exact']['quality']
        self.assertEqual(quality['reference']['precision'], 0)
        self.assertEqual(quality['regular']['relevant'], [0, 300])
        self.assertFalse(quality['complex']['passed'])
        self.assertTrue(quality['reference']['failures'])
        review['snapshot'] = 'another run'
        ballot.write_text(json.dumps(review))
        self.assertEqual(self.invoke('report', self.output, ballot).returncode, 2)

    def test_lan_import_reports_out_of_scope_and_rank_disagreement(self):
        trial = self.trial()
        web = self.root / 'web.json'
        review = self.output / 'review.json'
        observed = dict(snapshot=trial['snapshot'], hotP95Ms=801, hits=trial['exact']['hits'].copy())
        observed['hits']['empty'] = ['999.jpg']
        observed['hits']['session'].reverse()
        web.write_text(json.dumps(observed))
        result = self.invoke('report', self.output, review, '--web', web)
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads(result.stdout)
        self.assertFalse(data['webHotWithinTarget'])
        # Changing only the order of a control must not reduce semantic recall.
        self.assertEqual(data['web']['overlapAt10'], data['exact']['overlapAt10'])
        self.assertGreater(data['web']['overlapAt10'][0], 0)
        observed['hits']['ref1'] = []
        web.write_text(json.dumps(observed))
        replay = self.invoke('report', self.output, review, '--web', web)
        matched, total = json.loads(replay.stdout)['web']['overlapAt10']
        self.assertEqual(total - matched, len(trial['exact']['hits']['ref1']))
        self.assertEqual(data['web']['violations'], [dict(query='empty', path='999.jpg')])
        self.assertEqual({d['query'] for d in data['web']['disagreements']}, {'empty', 'session'})
        observed['snapshot'] = 'another'
        web.write_text(json.dumps(observed))
        self.assertEqual(self.invoke('report', self.output, review, '--web', web).returncode, 2)

    def test_tune_is_isolated_and_changed_copy_is_not_indexed(self):
        (self.root / '0.jpg').write_bytes(b'invalid')
        result = self.invoke('run', self.manifest, self.output, '--split', 'tune')
        self.assertEqual(result.returncode, 0, result.stderr)
        trial = json.loads((self.output / 'trial.json').read_text())
        self.assertEqual(trial['coverage'], [4, 5])
        self.assertIn('0.jpg', trial['extraction']['errors'])
        self.assertNotIn('0.jpg', trial['gallery'])
        self.assertEqual(trial['split'], 'tune')
        self.assertEqual(trial['sessions'], 1)

    def test_votes_cannot_be_reassigned_to_a_different_prompt(self):
        self.trial()
        ballot = self.output / 'review.json'
        review = json.loads(ballot.read_text())
        review['judgements'][0].update(text='a different query', relevant=True)
        ballot.write_text(json.dumps(review))
        self.assertEqual(self.invoke('report', self.output, ballot).returncode, 2)


class ReleaseEvidence(unittest.TestCase):
    def test_short_and_empty_queries_are_portable_blind_votes(self):
        import grading
        method = dict(hits={"one": ["a.jpg"], "none": [], "hard": [], "ref": []}, hotP95Ms=2)
        trial = dict(snapshot="test", queries=[dict(id=q, text=q, kind=kind) for q, kind in [
            ("one", "regular"), ("none", "regular"), ("hard", "complex"), ("ref", "reference")]],
                     gallery={"a.jpg": dict(session="session")}, exact=method, candidate=method)
        ballot = grading.ballot(trial, [method])
        ballot["judgements"][0]["relevant"] = True
        quality = grading.report(trial, ballot)["exact"]["quality"]["regular"]
        self.assertEqual(quality["queries"], {"one": [True], "none": []})
