"""No images, model files or database. Full worker and permission flow in clusters_scenario.py."""
import math
import unittest

import face_groups


def unit(*values):
    return (*values, *(0.0 for _ in range(512 - len(values))))


class CandidateMatching(unittest.TestCase):
    def test_one_to_one_without_weak_matches_or_second_choices(self):
        a, b = unit(1), unit(0, 1)
        tie = unit(math.sqrt(.5), math.sqrt(.5))
        # A weaker lookalike also resembles b. Never give it b by elimination.
        rows = [unit(.8, .6), a, b, tie, unit(0, 0, 1)]
        self.assertEqual(face_groups.assign(rows, iter([("a", a), ("b", b)])),
                         [None, "a", "b", None, None])
        self.assertEqual(face_groups.assign([unit(.49, 0, math.sqrt(1 - .49**2))], [("a", a)]), [None])
        self.assertEqual(face_groups.assign([a, a], [("a", a)]), [None, None])

    def test_candidates_allow_clear_neighbours_but_never_relax_the_same_frame_margin(self):
        a, b = unit(1), unit(0, 1)
        for top, second, expected in ((.50, .47, "a"), (.54, .52, None), (.64, .62, None),
                                      (.65, .64, "a"), (.69, .685, None), (.70, .70, None)):
            with self.subTest(top=top, second=second):
                query = unit(top, second, math.sqrt(1 - top**2 - second**2))
                self.assertEqual(face_groups.assign([query], [("a", a), ("b", b)]), [expected])
        near = unit(.95, math.sqrt(1 - .95**2))
        self.assertEqual(face_groups.assign([a, near], [("a", a)]), [None, None])

    def test_reviewed_group_keeps_stricter_margin_and_cannot_be_passed_over(self):
        reviewed = ("managed", unit(1), True)
        other = ("auto", unit(0, 1), False)
        for score, second, expected in ((.54, 0, None), (.69, .66, None), (.75, .60, "managed")):
            query = unit(score, second, math.sqrt(1 - score**2 - second**2))
            self.assertEqual(face_groups.assign([query], [reviewed, other]), [expected])

    def test_manual_review_ranks_all_candidates_even_below_the_automatic_gate(self):
        near = unit(.8, .6)
        rows = [("far", unit(-1)), ("first", near), ("target", unit(1)),
                ("second", near), ("weak", unit(0, 1))]
        self.assertEqual(face_groups.rank_similar("target", rows), ["first", "second", "weak", "far"])
        with self.assertRaises(face_groups.Refused):
            face_groups.rank_similar("missing", rows)


class Consolidation(unittest.TestCase):
    def test_writes_require_an_explicit_false_and_the_exact_preflight_pair(self):
        for opts in (dict(dry_run=False), dict(dry_run=False, version="v"),
                     dict(dry_run=0, version="v", plan="p"), dict(dry_run=None)):
            self.assertEqual(face_groups.consolidate(None, **opts), dict(state="invalid"))

    @staticmethod
    def group(key, seed, *others, frames=None, rivals=()):
        faces = (seed, *others)
        names = frames or [key + str(i) for i in range(len(faces))]
        return face_groups.CandidateGroup(key, len(faces), seed, set(names),
                                          [(v, rivals if i == 0 else ()) for i, v in enumerate(faces)])

    def test_single_pass_preserves_anchor_and_checks_every_member_against_its_original_seed(self):
        a, c = unit(1), unit(0, 1)
        b = unit(.8, .6)
        moves, counts = face_groups.plan_consolidation([
            self.group("anchor", a, a, a), self.group("middle", b, b),
            self.group("end", c)])
        self.assertEqual(moves, {"middle": "anchor"})
        self.assertEqual((counts["members"], counts["moved"], counts["largest"]), (6, 2, 5))
        moves, _ = face_groups.plan_consolidation([
            self.group("anchor", a, a, a), self.group("mixed", b, c)])
        self.assertEqual(moves, {})

    def test_same_frame_competition_ambiguity_and_unavailable_groups_never_force_a_second_choice(self):
        a, b = unit(1), unit(0, 1)
        hidden = face_groups.CandidateGroup("unavailable", 3, None, set(), [])
        moves, counts = face_groups.plan_consolidation([
            hidden, self.group("anchor", a, a), self.group("rival", b, b),
            self.group("pair-left", a, frames=["pair"]), self.group("pair-right", a, frames=["pair"]),
            self.group("near-tie", a, rivals=[unit(.95, math.sqrt(1 - .95**2))]),
            self.group("tie", unit(math.sqrt(.5), math.sqrt(.5)))])
        self.assertEqual(moves, {"pair-left": "anchor"})
        self.assertEqual((counts["eligible"], counts["remaining"], counts["remaining_singletons"]), (6, 6, 3))
        moves, _ = face_groups.plan_consolidation([
            self.group("target", a, a),
            self.group("uncertain", a, rivals=[unit(.95, math.sqrt(1 - .95**2))])])
        self.assertEqual(moves, {})

    def test_large_groups_need_both_a_strong_seed_and_a_strong_mean(self):
        a = unit(1)
        weak = unit(.60, .80)
        strong = unit(.80, .60)
        for seed, rest, accepted in ((strong, weak, 0), (weak, strong, 0), (strong, strong, 1)):
            moves, counts = face_groups.plan_consolidation([
                self.group("anchor", *([a] * 6)), self.group("source", seed, *([rest] * 4))])
            self.assertEqual(len(moves), accepted)
            self.assertEqual((counts["large_groups"], counts["large_merges"]), (2, accepted))


class RequestLimits(unittest.TestCase):
    a, b = "12345678-0000-4000-8000-000000000001", "12345678-0000-4000-8000-000000000002"

    def test_similar_requires_a_versioned_single_target_and_never_exposes_scores(self):
        payload = dict(action="similar", group=self.a, version="snapshot", q="初选", offset=1, limit=80)
        self.assertTrue(face_groups.valid(payload))
        self.assertTrue(face_groups.valid(dict(payload, token="t", inventory="i"), native=True))
        for missing in ("version", "group"):
            self.assertFalse(face_groups.valid({k: v for k, v in payload.items() if k != missing}))
        for params in (dict(mode="any"), dict(limit=81), dict(offset=-1), dict(q="人" * 49),
                       dict(groups=[self.a]), dict(scores=True), dict(action="consolidate")):
            self.assertFalse(face_groups.valid(payload | params))

    def test_mac_only_and_invalid_writes_rejected_before_access(self):
        import devices
        self.assertNotIn("faces.groups", devices.handlers["worker"])
        invoke = devices.handlers["mac"]["faces.groups"]
        auth = dict(token="policy", inventory="cursor")
        for payload in [dict(action="list"), dict(action="list", token=[], inventory="cursor"),
                        dict(auth, action="list", limit=81), dict(auth, action="list", limit=True),
                        dict(auth, action="members", group=self.a),
                        dict(auth, action="search", version="v", groups=[self.a, self.a]),
                        dict(auth, action="split", version="v", group=self.a, members=[self.b] * 1001),
                        dict(auth, action="merge", version="v", groups=[self.a]),
                        dict(auth, action="rename", version="v", group=self.a, name="  "),
                        dict(auth, action="rename", version="v", group=self.a, name="人" * 49),
                        dict(auth, action="cover", version="v", group=self.a, member=self.b, frame="unsafe"),
                        dict(auth, action=[], version="v")]:
            with self.subTest(action=payload["action"]):
                self.assertEqual(invoke(None, None, payload), dict(state="invalid"))


class Rebuild(unittest.TestCase):
    def test_reordered_detections_keep_exact_decisions_and_never_bind_by_slot(self):
        left, right = [0., .1, .4, .5], [.5, .5, .9, .9]
        original = face_groups.keys("pixels", [dict(box=left), dict(box=right)])
        self.assertEqual(face_groups.keys("pixels", [dict(box=right), dict(box=left)]), original[::-1])
        self.assertNotIn(face_groups.keys("other", [dict(box=left)])[0], original)
        self.assertEqual(face_groups.keys("pixels", [dict(box=left)]*2), [None, None])


class GalleryGuards(unittest.IsolatedAsyncioTestCase):
    async def test_null_invalid_or_duplicate_face_filters_do_not_fall_back_to_the_full_gallery(self):
        import json
        from aiohttp.test_utils import make_mocked_request
        from aiohttp import web
        from unittest.mock import AsyncMock, Mock
        import retrieval

        for value in [None, {}, [], {"version": "v", "groups": []},
                      {"version": "v", "groups": [RequestLimits.a], "mode": "all", "limit": 2}]:
            payload = Mock(readany=AsyncMock(side_effect=[json.dumps(dict(strictOnly=True, faceGroups=value)).encode(), b""]))
            req = make_mocked_request("POST", "/api/search", headers={"Content-Type": "application/json"},
                                      payload=payload)
            req["session"] = "test"
            with self.assertRaises(web.HTTPBadRequest) as error:
                await retrieval.search(req)
            self.assertEqual(json.loads(error.exception.text), {"state": "invalid"})
