import hashlib
import json
import math
import os
from pathlib import Path
import tempfile
import unittest

import faces


def unit(x, y):
    return [x, y, math.sqrt(max(0, 1 - x * x - y * y))] + [0.] * 509


class Extraction(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.manifest = self.root / 'manifest.json'
        self.run = self.root / 'run'
        self.rows = []
        for split in ['tune', 'blind']:
            path = split + '.jpg'
            data = split.encode()
            (self.root / path).write_bytes(data)
            self.rows.append(dict(path=path, group=split, rating=None, split=split,
                                  session=split, nearDuplicate=split, burst=split,
                                  sha256=hashlib.sha256(data).hexdigest(),
                                  authorization='synthetic-v1'))

    def test_experimental_match_boundaries_do_not_claim_calibration(self):
        from detector import PROTOCOL
        from grading import identify
        self.assertFalse(PROTOCOL['calibrated'])
        gallery = {"A": [unit(1, 0)], "B": [unit(0, 1)]}
        for scores, expected in [([.55, .47], "A"), ([.549, .45], None), ([.55, .471], None)]:
            self.assertEqual(identify(unit(*scores), gallery, PROTOCOL), expected)

    def test_disallowed_or_shared_samples_rejected_before_extraction(self):
        for field, bad in [('authorization', 'unknown'), ('session', 'tune'),
                           ('nearDuplicate', 'tune'), ('burst', 'tune'),
                           ('sha256', self.rows[0]['sha256'])]:
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.manifest.write_text(json.dumps([self.rows[0], dict(self.rows[1], **{field: bad})]))
                faces.prepare(self.manifest, self.root / 'missing', self.run)
        self.assertFalse(self.run.exists())

    def test_missing_environment_does_not_copy_the_private_manifest(self):
        self.manifest.write_text(json.dumps(self.rows))
        with self.assertRaises(ValueError):
            faces.prepare(self.manifest, self.root / 'missing', self.run)
        self.assertFalse((self.run / 'rows.json').exists())

    @unittest.skipUnless(os.getenv('LUMA_FACE_MODELS'), 'requires local model files')
    def test_extraction_keeps_failures_in_blind_review_and_protects_existing_work(self):
        import cv2
        import numpy as np
        models = Path(os.environ['LUMA_FACE_MODELS'])
        jpg = cv2.imencode('.jpg', np.zeros((320, 5600, 3), np.uint8))[1].tobytes()
        (self.root / 'tune.jpg').write_bytes(jpg)
        self.rows[0]['sha256'] = hashlib.sha256(jpg).hexdigest()
        (self.root / 'blind.jpg').write_bytes(jpg)
        self.manifest.write_text(json.dumps(self.rows))
        faces.prepare(self.manifest, models, self.run)
        review = json.loads((self.run / 'review.json').read_text())
        self.assertEqual(set(review['photos']), {'blind.jpg', 'tune.jpg'})
        self.assertEqual(review['photos']['tune.jpg'],
                         dict(reviewed=False, detected=[], missed=[]))
        report = json.loads((self.run / 'trial.json').read_text())
        self.assertEqual(report['backend'], 'CPUExecutionProvider')
        self.assertEqual(set(report['licenses']), {'SCRFD-10GF', 'LVFace-B Glint360K'})
        self.assertIn('sRGB', report['preprocessing'])
        self.assertEqual(report['errors'], {'blind.jpg': 'digestMismatch'})
        self.assertEqual(report['tune']['noDetection'], 1)
        self.assertEqual(report['blind']['noDetection'], 0)
        self.assertEqual(self.run.stat().st_mode & 0o777, 0o700)
        source = self.run / 'review.json'
        self.assertFalse(faces.report(self.run, source)['passed'])
        self.assertEqual(faces.report(self.run, source)['manualOverwrites'], 0)
        (self.run / 'protocol.json').write_text('{}')
        with self.assertRaises(ValueError):
            faces.report(self.run, source)
        with self.assertRaises(FileExistsError):
            faces.prepare(self.manifest, models, self.run)


def subject(person, makeup='day', costume='white', **flags):
    return dict(kind='subject', person=person, makeup=makeup, costume=costume, clear=True, **flags)


class Benchmark(unittest.TestCase):
    def setUp(self):
        self.rows, self.features = [], {}
        self.review = dict(splitVerified=True, photos={})
        self.photo('1', 'tune', [([1., 0.], subject('A'))])
        self.photo('2', 'tune', [([0., 1.], subject('B'))])
        self.photo('3', 'blind', [([1., 0.], subject('A', 'night'))])

    def photo(self, name, split, pairs, missed=None):
        self.rows.append(dict(path=name, session='S'+name, split=split))
        self.features[name] = [dict(box=[i, 0, 1, 1], vector=unit(*v)) for i, (v, _) in enumerate(pairs)]
        self.review['photos'][name] = dict(
            reviewed=True, missed=missed or [],
            detected=[dict(box=[i, 0, 1, 1], label=a) for i, (_, a) in enumerate(pairs)])

    def score(self):
        from grading import score
        return score(self.rows, self.features, self.review, faces.PROTOCOL)

    def test_old_or_non_unit_descriptors_never_enter_a_new_benchmark(self):
        for value in ([1.] + [0.] * 127, [0.] * 512, [math.nan] * 512, [True] + [0.] * 511):
            self.features['1'][0]['vector'] = value
            with self.assertRaises(ValueError):
                self.score()

    def test_incomplete_review_cannot_pass_or_create_denominators(self):
        self.review['photos']['3']['detected'][0]['label'] = None
        result = self.score()
        self.assertFalse(result['passed'])
        self.assertEqual(result['reviewed'], [2, 3])
        self.assertIsNone(result['metrics'])

    def test_misses_refusals_and_wrong_clusters_are_not_dropped(self):
        self.photo('4', 'blind', [([1., 0.], subject('B', 'night'))])
        self.photo('5', 'blind', [([0.7, 0.7], subject('A', 'night', occluded=True))],
                   [subject('B', 'night', back=True)])
        self.photo('6', 'blind', [([0., 1.], dict(kind='poster')),
                                  ([-1., 0.], dict(kind='bystander'))])
        original = json.dumps(self.review)
        result = self.score()
        self.assertEqual(json.dumps(self.review), original)
        self.assertEqual(result['manualOverwrites'], 0)
        self.assertEqual(result['metrics']['precision']['counts'], [1, 2])
        self.assertEqual(result['metrics']['crossMakeupRecall']['counts'], [1, 4])
        self.assertEqual(result['metrics']['clusterError']['counts'], [2, 3])
        self.assertEqual(result['slices']['crossMakeup']['missed'], 1)
        self.assertEqual(result['slices']['crossMakeup']['refused'], 1)
        self.assertEqual(result['slices']['crossMakeup']['sessions'], 3)
        self.assertEqual(result['slices']['sameCostumeOtherPerson']['count'], 4)
        self.assertFalse(result['passed'])

    def test_no_easy_candidates_or_leak_from_same_look_and_group(self):
        self.photo('4', 'tune', [([-1., 0.], subject('A', 'night'))])
        self.photo('5', 'blind', [([1., 0.], subject('A', 'night')),
                                  ([1., 0.], subject('B', 'night'))])
        self.photo('6', 'blind', [([-1., 0.], subject('A', 'night'))])
        result = self.score()
        self.assertEqual(result['metrics']['crossMakeupRecall']['counts'], [1, 4])
        self.assertEqual(result['slices']['group']['refused'], 2)
        self.assertEqual(result['slices']['subject']['coverage'], [1, 4])

    def test_perfect_pilot_is_not_a_pass_and_undefined_ratios_cannot_pass(self):
        result = self.score()
        self.assertTrue(all(value['passed'] for value in result['metrics'].values()))
        self.assertFalse(result['passed'])
        self.features['3'][0]['vector'] = unit(-1., 0.)
        metrics = self.score()['metrics']
        self.assertIsNone(metrics['precision']['passed'])
        self.assertIsNone(metrics['clusterError']['passed'])
        self.assertFalse(metrics['crossMakeupRecall']['passed'])

    def test_reordered_detections_cannot_rebind_labels(self):
        self.review['photos']['3']['detected'][0]['box'] = [0., 0., 0.5, 0.5]
        with self.assertRaises(ValueError):
            self.score()

    def test_inclusive_limits_and_coverage_at_fixed_thresholds(self):
        # One wrong clear assignment in 100 accepted. Of five cross-makeup
        # subjects four are correct. The bystander and poster are refused.
        for i in range(4, 7):
            self.photo(str(i), 'blind', [([1., 0.], subject('A', 'night'))])
        self.photo('7', 'blind', [([1., 0.], subject('B', 'night'))])
        self.photo('8', 'blind', [([1., 0.], subject('A')), ([0., 1.], subject('B'))])
        for i in range(9, 102):
            self.photo(str(i), 'blind', [([1., 0.], subject('A'))])
        self.photo('102', 'blind', [([-1., 0.], dict(kind='poster')),
                                    ([-1., 0.], dict(kind='bystander'))],
                   [dict(subject('A', occluded=True), clear=False)])
        for i in range(103, 10001):
            self.photo(str(i), 'blind', [])
        for row in self.rows:
            row['authorization'] = 'owner-local-only'
        result = self.score()
        self.assertTrue(result['passed'])
        self.assertEqual(result['metrics']['clusterError']['counts'], [1, 100])
        self.assertEqual(result['metrics']['clusterError']['coverage'], [100, 103])
        self.assertEqual(result['metrics']['crossMakeupRecall']['counts'], [4, 5])
        self.assertEqual(result['metrics']['precision']['counts'], [99, 100])
        self.review['photos']['102']['missed'][0]['makeup'] = 'night'
        self.assertFalse(self.score()['passed'])
