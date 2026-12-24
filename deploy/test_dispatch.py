"""Wire-level rejection tests. The accepted path runs in dispatch_scenario.py."""
import unittest
from unittest.mock import Mock

import devices
import jobs


class Dispatch(unittest.TestCase):
    def test_folder_actions_are_mac_only_and_cannot_expand_to_root(self):
        self.assertNotIn("folder.ai", devices.handlers["worker"])
        act = devices.handlers["mac"]["folder.ai"]
        valid = dict(token="policy", inventory="cursor", folder="2025/2025-06-14",
                     action="analyze", modules=["gemma", "face", "pose"])
        invalid = [dict(folder=f) for f in ("", ".", "..", "/a", "a/", "a/..", "a//b", ".hidden",
                                            "x/.private", "C:\\x", "a\nb", "\0", "a"*256, None, [])]
        invalid += [dict(modules=m) for m in (None, "gemma", [], ["all"], ["gemma", "gemma"], [{}])]
        invalid += [dict(token=""), dict(inventory=None), dict(action="clear"), dict(action="include"),
                    dict(action="exclude"), dict(profile="custom"), dict(target="auto")]
        for change in invalid:
            with self.subTest(change=change):
                self.assertEqual(act(None, None, dict(valid, **change)), dict(state="invalid"))
        for key in valid:
            self.assertEqual(act(None, None, {k:v for k,v in valid.items() if k != key}), dict(state="invalid"))

    def test_demand_accepts_neither_vision_nor_an_ambiguous_capability_report(self):
        self.assertNotIn("jobs.demand", devices.handlers["mac"])
        demand = devices.handlers["worker"]["jobs.demand"]
        valid = dict(profile=jobs.PROFILE, backend="cuda", extensions=["jpg"])
        bad = [[], [None], [valid, valid], [dict(valid, profile=jobs.POSE_PROFILE)],
               [dict(valid, profile=jobs.POSE_V2)], [dict(valid, profile=jobs.POSE_V3)],
               [dict(valid, profile=jobs.POSE_V4, extensions=["nef"])],
               [dict(valid, profile=jobs.POSE_V4, surface=1)], [dict(valid, backend="cpu")],
               [dict(valid, extensions=[])], [dict(valid, extensions="jpg")],
               [dict(valid, extensions=[{}])], [dict(valid, surface=True)]]
        requests = [dict(capabilities=items, pressure="") for items in bad]
        requests += [dict(capabilities=[valid], pressure="editing"),
                     dict(capabilities=[valid], pressure="", revision="1")]
        for payload in requests:
            with self.subTest(payload=payload):
                self.assertEqual(demand(None, "worker", payload), {"state": "incompatible"})

    def test_mac_can_only_request_explicit_revisions_of_an_approved_profile(self):
        owner = devices.handlers["mac"]
        self.assertNotIn("jobs.enqueue", devices.handlers["worker"])
        self.assertNotIn("jobs.status", devices.handlers["worker"])
        request = dict(module="pose", revisions=["42"], token="policy", inventory="cursor")
        action = dict(request, profile=jobs.POSE_V4, target=None, policy="8")
        for op, payload in (("jobs.enqueue", action), ("jobs.status", request)):
            for extra in (dict(revisions=[]), dict(revisions=["42", "42"]), dict(revisions=["001"]),
                          dict(revisions=["1"] * 101), dict(revisions="1"), dict(revisions=[2]),
                          dict(revisions=["2", None]), dict(revisions=["１"]), dict(revisions=["0"]),
                          dict(folder="."), dict(action="clear"), dict(approved=True), dict(token=[]),
                          dict(inventory=""), dict(profile=jobs.POSE_PROFILE)):
                with self.subTest(op=op, extra=extra):
                    reply = owner[op](None, None, dict(payload, **extra))
                    self.assertIn(reply["state"], ("invalid", "incompatible"))
        for value in ("auto", "", [], False, "worker"):
            self.assertEqual(owner["jobs.enqueue"](None, None, dict(action, target=value)), {"state":"invalid"})
        for key in action:
            payload = action.copy()
            del payload[key]
            self.assertIn(owner["jobs.enqueue"](None, None, payload)["state"], ("invalid", "incompatible"))


class SurfaceDispatch(unittest.IsolatedAsyncioTestCase):
    async def test_unavailable_surface_requires_failure_before_the_first_input_block(self):
        from surface import Pending
        request = Mock()
        request.transport.is_closing.return_value = False
        request.__getitem__ = Mock(return_value="session")
        job = Pending(request, {})
        job.device, job.lease = "apple", "lease"
        payload = dict(profile=jobs.POSE_V4, lease="lease", reason="interrupted", pressure="unavailable")
        try:
            job.transferred = 1
            self.assertEqual(await job.rpc("surface.fail", "apple", payload), dict(state="invalid"))
            job.transferred = 0
            self.assertEqual(await job.rpc("surface.fail", "apple", dict(payload, reason="encode")),
                             dict(state="invalid"))
        finally:
            job.cancel(409)

    async def test_automatic_surface_gives_the_original_node_a_short_head_start(self):
        from surface import Pending
        request = Mock()
        request.transport.is_closing.return_value = False
        request.__getitem__ = Mock(return_value="session")
        job = Pending(request, {})
        job.preferred = "original"
        job.extension = "png"
        try:
            self.assertEqual(await job.rpc("offer", "original", ["png"]), dict(surface=True))
            self.assertEqual(await job.rpc("offer", "other", ["png"]), dict(surface=False))
            job.start -= 6
            self.assertEqual(await job.rpc("offer", "other", ["png"]), dict(surface=True))
        finally:
            job.cancel(409)

    async def test_pending_surface_will_neither_wake_nor_accept_an_unselected_worker(self):
        from surface import Pending
        request = Mock()
        request.transport.is_closing.return_value = False
        request.__getitem__ = Mock(return_value="session")
        job = Pending(request, dict(target="apple"))
        job.extension = "png"
        try:
            self.assertEqual(await job.rpc("offer", "other", ["png"]), dict(surface=False))
            self.assertEqual(await job.rpc("offer", "apple", ["png"]), dict(surface=True))
            caps = dict(profile=jobs.POSE_V4, backend="cuda", extensions=["png"])
            self.assertEqual(await job.rpc("surface.claim", "other", caps), dict(state="waiting"))
            self.assertFalse(job.done.done())
        finally:
            job.cancel(409)
