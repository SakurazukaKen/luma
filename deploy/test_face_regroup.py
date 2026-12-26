"""Synthetic embeddings only. No capture metadata is available to the planner."""
import unittest
import uuid

import numpy as np

from face_groups import assign
from face_regroup import Group, cluster, reconcile, refine


def face(x, y=0):
    return np.array([x, y, max(0., 1-x*x-y*y)**.5])


def group(key, *vectors, fixed=False, frames=None):
    ids = [key + str(i) for i in range(len(vectors))]
    return Group(key, fixed, ids[0], ids[0], ids, frames or ids.copy(), list(vectors))


def plan(groups):
    result = cluster(groups)
    owners = {m: g.key for g in result if g.fixed for m in g.ids}
    return ({m: owners[m] for g in groups if not g.fixed for m in g.ids if m in owners},
            {g.key: owners[g.seed] for g in groups if not g.fixed and g.seed in owners})


class RegroupTests(unittest.TestCase):
    def test_distinct_views_support_each_other_but_a_competing_group_or_face_can_veto(self):
        refs = [('kept', face(1), True, [face(0, 1)])]
        self.assertEqual(assign([face(.52, .49)], refs), ['kept'])
        self.assertEqual(assign([face(.52, .49)], refs + [('other', face(0, 1))]), [None])
        self.assertEqual(assign([face(1), face(0, 1)], refs), [None, None])

    def test_stream_can_follow_a_new_view_but_not_a_single_bridge(self):
        refs = [('automatic', face(1), False, [], [face(.62), face(.65)])]
        self.assertEqual(assign([face(.38)], refs), ['automatic'])
        self.assertEqual(assign([face(.38)], [('automatic', face(1), False, [], [face(.62)])]), [None])
        self.assertEqual(assign([face(0)], refs), [None])
        self.assertEqual(assign([face(.38)], refs + [('direct', face(.9))]), ['direct'])

    def test_automatic_group_can_move_but_manual_peers_never_merge(self):
        anchor = group('a', face(1), face(.7, .7), fixed=True)
        auto = group('b', face(.75, .65))
        self.assertEqual(plan([auto, anchor]), ({'b0': 'a'}, {'b': 'a'}))
        auto.fixed = True
        self.assertEqual(plan([anchor, auto]), ({}, {}))

    def test_no_chain_or_same_frame_even_between_new_arrivals(self):
        a = group('a', face(1), fixed=True)
        b = group('b', face(.8, .6))
        c = group('c', face(0, 1))
        d = group('d', face(1), frames=b.frames)
        self.assertEqual(plan([a, b, c, d]), ({'b0': 'a'}, {'b': 'a'}))
        b.rivals['b0'] = np.array([face(.77)])
        self.assertEqual(plan([a, b]), ({}, {}))

    def test_minor_subject_cannot_move_with_the_majority(self):
        a = group('a', face(1), fixed=True)
        b = group('b', face(0, 1), fixed=True)
        mixed = group('m', face(1), face(1), face(.57, .80))
        self.assertEqual(plan([a, b, mixed]), (dict(m0='a', m1='a', m2='b'), {'m': 'a'}))

    def test_old_labels_and_input_order_do_not_define_automatic_clusters(self):
        a = group('a', face(1), face(0, 1))
        b = group('b', face(0, 1), face(1))
        for groups in ([a, b], [b, a]):
            self.assertEqual(sorted(sorted(c.ids) for c in cluster(groups)), [['a0', 'b1'], ['a1', 'b0']])
        a.fixed = True
        self.assertEqual(len(cluster([a])), 1)
        self.assertEqual(len(cluster([a], cold=True)), 2)

    def test_ambiguous_managed_groups_do_not_recruit_by_order(self):
        a = group('a', face(1), fixed=True)
        b = group('b', face(1), fixed=True)
        self.assertEqual(plan([a, b, group('c', face(1))]), ({}, {}))

    def test_refinement_checks_all_members_and_original_frames(self):
        kept = group('a', face(1), face(1), fixed=True)
        weak = group('w', face(.9), face(.30))
        conflict = group('s', face(.85), frames=['a0'])
        self.assertEqual(len(refine([kept, weak])), 2)
        self.assertEqual(len(refine([kept, conflict])), 2)
        supported = group('ok', face(.80), face(.75))
        self.assertEqual(len(refine([kept, supported])), 1)
        self.assertEqual(kept.ids, ['a0', 'a1', 'ok0', 'ok1'])

    def test_split_retains_seed_identity_and_never_reuses_a_redirect(self):
        old, first, second = (uuid.UUID(int=i) for i in (1, 2, 3))
        a, b = np.eye(2, 512, dtype=np.float32)
        mixed = Group(old, False, first, second, [first, second], ['f1', 'f2'], [a, b])
        reserved = uuid.uuid5(second, "Luma/face-group/0")
        moves, redirects, seeds = reconcile([mixed], cluster([mixed]), [reserved])
        self.assertEqual(set(moves), {second})
        self.assertNotIn(moves[second], {old, reserved})
        self.assertEqual(redirects, {})
        self.assertEqual(seeds[old][:2], (first, first))
        self.assertEqual(seeds[moves[second]][:2], (second, second))
        self.assertEqual(reconcile([mixed], cluster([mixed]), [reserved]), (moves, redirects, seeds))
