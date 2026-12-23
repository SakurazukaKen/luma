import os
import tempfile
import unittest
from pathlib import Path


@unittest.skipUnless(os.getenv('LUMA_TEST_PGVECTOR'), 'requires PostgreSQL with pgvector')
class LoopbackTrial(unittest.TestCase):
    def test_rank_and_filter_across_loopback(self):
        import numpy as np
        import postgres
        # More than ten closer photos belong to a different session.
        gallery = {f'other{i}': dict(session='elsewhere', rating=5) for i in range(12)}
        gallery.update(a=dict(session='here', rating=4), b=dict(session='here', rating=5),
                       c=dict(session='here', rating=None), d=dict(session='here', rating=3))
        features = dict.fromkeys(gallery, [1, 0])
        features.update(a=[0, 1], b=[0, 1], c=[1, 0], d=[-1, 0])
        matrix = np.array([features[p] for p in sorted(gallery)], dtype=np.float32)
        queries = [dict(id='text', kind='regular'), dict(id='photo', kind='reference'),
                   dict(id='session', kind='control', session='here'),
                   dict(id='rated', kind='control', session='here', minimum=4),
                   dict(id='empty', kind='control', session='')]
        vectors = dict(text=[1, 0], photo=[-1, 0], session=[1, 0], rated=None, empty=None)
        with tempfile.TemporaryDirectory() as tmp:
            report = postgres.compare(Path(tmp), gallery, matrix, queries,
                                      lambda q: vectors[q['id']], rounds=2)
        self.assertIsNone(report['webHotWithinTarget'])
        for method in ['exact', 'loopback']:
            run = report[method]
            self.assertEqual(run['hits']['session'], ['c', 'a', 'b', 'd'])
            self.assertEqual(run['hits']['rated'], ['a', 'b'])
            self.assertEqual(run['hits']['empty'], [])
            self.assertEqual(run['hits']['photo'][0], 'd')
            self.assertEqual(len(run['hits']['text']), 10)
            self.assertEqual(run['latencyMs']['all']['count'], 10)
            self.assertEqual(run['latencyMs']['reference']['count'], 2)
            self.assertGreater(run['hotP95Ms'], 0)

    def test_replay_rejects_changed_filter_or_held_reference_in_gallery(self):
        import postgres
        import search
        rows = [dict(path=f'{n}.jpg', session='s', rating=None, sha256=str(n),
                     burst=n, nearDuplicate=n, split='blind') for n in range(5)]
        queries, _ = search.freeze(rows)
        gallery = {r['path']: dict(session='s', rating=None) for r in rows}
        trial = dict(split='blind', queries=queries, gallery=gallery, extraction=dict(errors={}))
        with self.assertRaisesRegex(ValueError, 'gallery'):
            postgres.verify_inputs(trial, rows, queries)
        del gallery['0.jpg']
        with self.assertRaisesRegex(ValueError, 'queries'):
            postgres.verify_inputs(trial, rows, queries[:-1])
