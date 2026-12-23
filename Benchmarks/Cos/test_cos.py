import hashlib
import json
import os
from pathlib import Path
import tempfile
import unittest

import cos


class Trial(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.manifest = self.root / 'manifest.json'
        self.run = self.root / 'run'
        self.rows = []
        for index, split in enumerate(('tune', 'blind')):
            key = f'{index}.jpg'
            data = key.encode()
            (self.root / key).write_bytes(data)
            self.rows.append(dict(path=key, group=key, session=key, burst=key, nearDuplicate=key,
                                  sha256=hashlib.sha256(data).hexdigest(), split=split,
                                  authorization='synthetic-v1', rating=None))
        self.manifest.write_text(json.dumps(self.rows))

    def test_blank_review_keeps_all_photos_private_and_no_implied_negatives(self):
        cos.prepare(self.manifest, self.run)
        form = self.run / 'review.json'
        review = json.loads(form.read_text())
        self.assertEqual(self.run.stat().st_mode & 0o777, 0o700)
        self.assertEqual(set(review['photos']), {'0.jpg', '1.jpg'})
        self.assertNotIn('tune', form.read_text())
        self.assertNotIn('blind', form.read_text())
        result = cos.report(self.run, form, None)
        self.assertFalse(result['passed'])
        self.assertIsNone(result['metrics'])
        self.assertEqual(result['reviewed'], [0, 2])
        self.assertEqual(len(result['missingWorks']), 9)
        self.assertEqual(result['trial']['blind']['sessions'], 1)
        with self.assertRaises(FileExistsError):
            cos.prepare(self.manifest, self.run)

    def test_stale_snapshot_or_removed_photos_block_grading(self):
        cos.prepare(self.manifest, self.run)
        form = self.run / 'review.json'
        review = json.loads(form.read_text())
        for change in (dict(snapshot='stale'), dict(photos={})):
            form.write_text(json.dumps(dict(review, **change)))
            with self.assertRaises(ValueError):
                cos.report(self.run, form, None)
        form.write_text(json.dumps(review))
        self.manifest.write_text(json.dumps(self.rows[::-1]))
        with self.assertRaises(ValueError):
            cos.report(self.run, form, None)

    def test_preflight_rejects_unsafe_or_leaky_inputs_and_requires_art_grant(self):
        art = self.root / 'art.json'
        jpg = self.root / 'sample.jpg'
        jpg.write_bytes(b'original sample')
        record = dict(path=jpg.name, sha256=hashlib.sha256(jpg.read_bytes()).hexdigest(),
                      work='W', role='R', costume=None, source='lab', license='synthetic-v1',
                      localAIAllowed=True)
        for change in (dict(source=''), dict(license='unknown'), dict(localAIAllowed=False),
                       dict(path='../sample.jpg'), dict(sha256=self.rows[0]['sha256'])):
            with self.subTest(change=change), self.assertRaises(ValueError):
                art.write_text(json.dumps([dict(record, **change)]))
                cos.prepare(self.manifest, self.run, art)
        for change in (dict(session='0.jpg'), dict(authorization='unknown'),
                       dict(sha256='a'*64)):
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.manifest.write_text(json.dumps([dict(self.rows[1], **change), self.rows[0]]))
                cos.prepare(self.manifest, self.run)
        self.assertFalse(self.run.exists())
        self.manifest.write_text(json.dumps(self.rows))
        art.write_text(json.dumps([record]))
        cos.prepare(self.manifest, self.run, art)
        self.assertNotIn('sample.jpg', (self.run / 'review.json').read_text())
        jpg.write_bytes(b'changed')
        with self.assertRaises(ValueError):
            cos.report(self.run, self.run / 'review.json', None)

    @unittest.skipUnless(os.getenv('LUMA_TEST_MODEL'), 'requires verified local weights')
    def test_offline_probe_and_grading_on_original_solid_color_images(self):
        from PIL import Image
        model = Path(os.environ['LUMA_TEST_MODEL'])
        image = Image.new('RGB', (256, 128), 'red')
        image.save(self.root / '0.jpg')
        image.paste('blue', (128, 0, 256, 128))
        image.save(self.root / '1.jpg')
        for row in self.rows:
            row['sha256'] = hashlib.sha256((self.root / row['path']).read_bytes()).hexdigest()
        self.manifest.write_text(json.dumps(self.rows))
        blue = self.root / 'blue.jpg'
        Image.new('RGB', (128, 128), 'blue').save(blue)
        art = self.root / 'art.json'
        art.write_text(json.dumps([dict(path=blue.name, sha256=hashlib.sha256(blue.read_bytes()).hexdigest(),
                                        work='尼尔', role='B', costume='default', source='unit test',
                                        localAIAllowed=True, license='synthetic-v1')]))
        cos.prepare(self.manifest, self.run, art, probe=model)
        trial = json.loads((self.run / 'trial.json').read_text())
        self.assertEqual(trial['probe']['coverage'], [2, 2])
        form = self.run / 'review.json'
        review = json.loads(form.read_text())
        review['photos'] = {'0.jpg': dict(subjects=[subject('A', 'one')], reviewed=True),
                            '1.jpg': dict(subjects=[subject('A', 'two', box=[0, 0, .5, 1]),
                                                     subject('B', 'three', work='尼尔', box=[.5, 0, .5, 1])],
                                          reviewed=True)}
        review['splitVerified'] = True
        review['sampleVerified'] = True
        data = json.dumps(review)
        form.write_text(data)
        result = cos.report(self.run, form, model)
        self.assertEqual(result['metrics']['binding']['counts'], [2, 2])
        self.assertEqual(result['metrics']['artOnlyRole']['counts'], [1, 1])
        self.assertIsNone(result['metrics']['unknownHigh']['rate'])
        self.assertFalse(result['passed'])
        self.assertEqual(form.read_text(), data)


def subject(role, person, costume='default', work='原神', box=None):
    return dict(work=work, role=role, person=person, costume=costume,
                box=box or [0, 0, 1, 1], tags=[])


class Assessment(unittest.TestCase):
    def setUp(self):
        self.rows = [dict(path='a', split='tune', session='1'),
                     dict(path='b', split='blind', session='2')]
        self.art = [dict(path='c', work='尼尔', role='B', costume='default')]
        self.photos = dict(a=dict(subjects=[subject('A', 'one')], reviewed=True),
                           b=dict(subjects=[subject('B', 'two', work='尼尔')], reviewed=True))
        self.review = dict(photos=self.photos, splitVerified=True, heldOutRoles=[])

    def test_reject_person_overlap_across_roles_and_whole_role_leak_across_works(self):
        from grading import partition
        for role, person, held in [('B', 'one', []), ('B', 'two', ['B']),
                                   ('A', 'two', ['A']), ('C', 'two', [])]:
            self.photos['b']['subjects'] = [subject(role, person, work='W')]
            self.review['heldOutRoles'] = held
            with self.subTest(role=role, person=person), self.assertRaises(ValueError):
                partition(self.rows, self.art, self.review)
        self.review['heldOutRoles'] = ['C']
        gallery, queries = partition(self.rows, self.art, self.review)
        self.assertEqual([g['role'] for g in gallery], ['A', 'B'])
        self.assertEqual([q['role'] for q in queries], ['C'])

    def test_wrong_binding_is_distinct_from_top_five_and_unknown_errors(self):
        from grading import partition, score
        self.photos['b']['subjects'] = [
            subject('A', 'P', 'other', box=[0, 0, .25, 1]),
            subject('B', 'Q', work='尼尔', box=[.25, 0, .25, 1]),
            subject('C', 'R', None, box=[.5, 0, .25, 1]),
            subject('A', 'S', box=[.75, 0, .25, 1])]
        self.review['heldOutRoles'] = ['C']
        gallery, queries = partition(self.rows, self.art, self.review)
        result = score(gallery, queries, [[.6, .8], [.81, .6], [.7, .4], [.6, .59]], cos.PROTOCOL)
        m = result['metrics']
        self.assertEqual(m['photoRole']['counts'], [1, 2])
        self.assertEqual(m['photoRole']['unknown'], [1, 2])
        self.assertEqual(m['artOnlyRole']['counts'], [1, 1])
        self.assertEqual(m['costume']['counts'], [1, 3])
        self.assertEqual(m['work']['counts'], [3, 4])
        self.assertEqual(m['binding']['counts'], [0, 3])
        self.assertEqual(m['unknownHigh']['counts'], [1, 1])
        self.assertFalse(m['unknownHigh']['passed'])
        self.assertIn('蓝色星源', result['missingWorks'])
        self.assertEqual(len(result['failures']), 4)

    def test_only_five_distinct_labels_and_no_near_tie_at_the_floor(self):
        from grading import partition, score
        self.art.extend(dict(self.art[0], role=role, work='原神' if role == 'A' else '尼尔') for role in 'ACDEF')
        gallery, queries = partition(self.rows, self.art, self.review)
        result = score(gallery, queries, [[.85, .50, .85, .80, .77, .70, .60]], cos.PROTOCOL)
        self.assertEqual(result['metrics']['artOnlyRole']['counts'], [0, 1])
        self.assertEqual(result['metrics']['work']['counts'], [1, 1])
        self.assertEqual(result['metrics']['work']['sessions'], 1)
        self.assertEqual(len(result['candidates'][0]['predictions']['role']), 5)
        result = score(gallery, queries, [[.85, .65, .85, .80, .77, .70, .60]], cos.PROTOCOL)
        self.assertEqual(result['metrics']['artOnlyRole']['counts'], [1, 1])
        result = score(gallery, queries, [[.448, .451, .30, 0, 0, 0, 0]], cos.PROTOCOL)
        self.assertEqual(result['metrics']['artOnlyRole']['unknown'], [1, 1])

    def test_unknown_high_boundary_and_unlabeled_costumes_do_not_become_negatives(self):
        from grading import partition, score
        self.review['heldOutRoles'] = ['C']
        self.photos['b']['subjects'] = [subject('C', 'P', box=[0, 0, .5, 1]),
                                       subject('B', 'Q', None, '蓝色星原：旅谣', [.5, 0, .5, 1])]
        gallery, queries = partition(self.rows, self.art, self.review)
        result = score(gallery, queries, [[.65, .3], [.7, .4]], cos.PROTOCOL)
        self.assertIn('蓝色星源', result['missingWorks'])
        self.assertEqual(result['metrics']['unknownHigh']['counts'], [1, 1])
        self.assertIsNone(result['metrics']['costume']['rate'])
        self.assertEqual(result['unlabeledCostumes'], 1)
        self.assertEqual(result['slices']['group']['binding']['counts'], [0, 1])

    def test_missing_subjects_and_duplicate_boxes_cannot_remove_hard_examples(self):
        from grading import partition
        for invalid in ({}, [subject('A', 'P'), subject('B', 'Q')],
                        [subject(None, 'P')], [subject('A', 'P', box=[.8, .1, .3, .5])]):
            self.photos['b']['subjects'] = invalid
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                partition(self.rows, self.art, self.review)
