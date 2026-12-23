from pathlib import Path
import unittest
import baseline


class Replay(unittest.TestCase):
    def test_card_removed_and_ratings_survive_restart(self):
        run = baseline.run(12)
        self.assertFalse(Path(baseline.read(run / 'source.json')['volume']).exists())
        self.assertEqual(baseline.read(run / 'cold.json'), baseline.read(run / 'offline.json'))
        rows = baseline.read(run / 'manifest.json')
        self.assertEqual(len(rows), 12)
        self.assertEqual({r['rating'] for r in rows}, set(range(6)))
        self.assertEqual(baseline.read(run / 'cold.json'), {r['path']: r['rating'] for r in rows})

    def test_manifest_rejects_unlicensed_or_leaking_samples(self):
        rows = baseline.read(baseline.run(12) / "manifest.json")
        self.assertEqual({r['split'] for r in rows}, {'tune', 'blind'})
        for key in ('session', 'burst', 'nearDuplicate', 'sha256'):
            with self.subTest(key=key), self.assertRaises(ValueError):
                baseline.validate([rows[0], dict(rows[-1], **{key: rows[0][key]})])
        with self.assertRaises(ValueError):
            baseline.validate([dict(rows[0], authorization=''), rows[-1]])

    def test_missing_unknown_and_wrong_ratings_stay_in_denominator(self):
        rows = [dict(path=p, rating=4, session='s') for p in 'abcd']
        result = baseline.evaluate(rows, {'a': 4, 'b': 0, 'c': None})
        self.assertEqual(result['correct'], [1, 4])
        self.assertEqual(result['unknown'], [1, 4])
        self.assertEqual(result['coverage'], [3, 4])
        self.assertEqual(set(result['failures']), set('bcd'))

    def test_replay_copies_authorized_photos_without_relabeling_them(self):
        source = baseline.run(12)
        rows = baseline.read(source / 'manifest.json')
        rows[0]['rating'] = None
        (source / rows[1]['path']).write_bytes((source / rows[0]['path']).read_bytes())
        rows[1]['sha256'] = rows[0]['sha256']
        baseline.write(source / 'authorized.json', rows)
        run = baseline.run(manifest=source / 'authorized.json')
        self.assertEqual(baseline.read(run / 'manifest.json')[0]['rating'], None)
        self.assertEqual(baseline.read(run / 'report.json')['results']['cold']['correct'], [12, 12])
        for stage in ('offline', 'cold'):
            actual = baseline.read(run / (stage + '.json'))
            self.assertEqual([actual[r['path']] for r in rows[:2]], [1, 1])
        cold = baseline.read(run / 'cold-result.json')
        self.assertEqual(cold['client'], 'mac')
        self.assertEqual(cold['metric'], 'rating')
        self.assertEqual(cold['observed'], baseline.read(run / 'cold.json'))
        self.assertEqual(cold['stages'], baseline.read(run / 'report.json')['stages'])
