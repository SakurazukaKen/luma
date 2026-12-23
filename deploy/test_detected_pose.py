"""Offline comparison contract. No network, queue, real images or database."""
import unittest

from aiohttp import web

import comparison


def body(center, confidence=.93):
    points = dict(nose=(0,.12), leftShoulder=(.08,.28), rightShoulder=(-.08,.28),
                  leftHip=(.06,.51), rightHip=(-.06,.51), root=(0,.51),
                  leftElbow=(.10,.34), rightElbow=(-.10,.34),
                  leftWrist=(.11,.18), rightWrist=(-.11,.48),
                  leftKnee=(.06,.70), rightKnee=(-.06,.70),
                  leftAnkle=(.06,.9), rightAnkle=(-.06,.9))
    return dict(joints={name: dict(x=center+x, y=y, confidence=confidence,
                                    visibility="visible" if confidence >= .7 else "unknown")
                        for name, (x, y) in points.items()})


class DetectedPose(unittest.TestCase):
    def test_a_close_crop_keeps_only_observations_without_inventing_hips(self):
        upper = {"leftShoulder": (.68,.6), "rightShoulder": (.32,.6), "nose": (.52,.3), "leftElbow": (.76,.92)}
        joints = {k: dict(x=x, y=y, confidence=.81, visibility="visible") for k, (x,y) in upper.items()}
        weak = {k: v for k,v in joints.items() if k != "nose"}
        pose = dict(width=1200, height=800, bodies=[dict(joints=joints), dict(joints=weak)])
        item, = comparison.detected_choices(pose, [], "photo")["detected"]
        selected = comparison.projection(pose, [], {}, item["choice"], "photo")
        self.assertEqual(selected["joints"], joints)
        self.assertTrue(selected["allowEstimate"])

    def test_foreshortened_shoulders_need_a_supported_profile(self):
        profile = {"nose": (.65,.23,.90), "rightShoulder": (.52,.51,.72),
                   "leftShoulder": (.59,.45,.44), "rightElbow": (.59,.94,.59)}
        joints = {k: dict(x=x, y=y, confidence=c, visibility="visible" if c >= .7 else "unknown")
                  for k, (x,y,c) in profile.items()}
        self.assertIsNotNone(comparison.position({"joints": joints}, 1024, 1536))
        del joints["rightElbow"]
        self.assertIsNone(comparison.position({"joints": joints}, 1024, 1536))

    def test_temporary_choices_expire_when_the_only_edit_is_ignored(self):
        pose = dict(width=1200, height=800, bodies=[body(.25)])
        edit = dict(id="hidden", version="old", person=dict(role="ignored", box=[.65,.1,.85,.8]))
        def lease(session="a", epoch=3):
            return comparison.binding_for(session, 5, epoch, "photo", [edit], {"pose": pose})
        original = lease()
        item, = comparison.detected_choices(pose, [edit], original)["detected"]
        self.assertNotEqual(original, lease(session="b"))
        self.assertNotEqual(original, lease(epoch=4))
        edit["version"] = "new"
        with self.assertRaises(web.HTTPConflict):
            comparison.projection(pose, [edit], {}, item["choice"], lease())

    def test_clear_and_weak_bodies_stay_selectable_but_an_unusable_torso_does_not(self):
        false_positive = body(.5)
        del false_positive["joints"]["rightHip"]
        false_positive["joints"]["root"].update(x=.27, y=.3, confidence=.058, visibility="unknown")
        weak = body(.25, .35)
        for name in ("leftHip", "rightHip", "root"):
            weak["joints"][name]["confidence"] = .16
        partial = body(.4)
        del partial["joints"]["leftShoulder"]
        pose = dict(width=1200, height=800, bodies=[false_positive, weak, body(.75), partial])
        page = comparison.detected_choices(pose, [], "current")
        self.assertEqual(len(page["detected"]), 2)

    def test_only_unique_body_boxes_inherit_a_saved_character(self):
        pose = dict(width=1200, height=800, bodies=[body(.75), body(.25)])
        left = dict(id="first", version="a", person=dict(role="primary", box=[.08,.05,.42,.98]))
        face = dict(id="other", version="b", person=dict(role="secondary", box=[.7,.1,.8,.21]))
        page = comparison.detected_choices(pose, [left, face], "current")
        self.assertEqual(page["comparison"], {"first": page["detected"][0]["choice"]})
        choice = page["detected"][0]["choice"]
        self.assertEqual(comparison.projection(pose, [left, face], {}, choice, "current")["subjectBox"],
                         left["person"]["box"])
        duplicate = dict(left, id="duplicate")
        background = dict(id="background", person=dict(role="background", box=[.58,.05,.92,.98]))
        page = comparison.detected_choices(pose, [duplicate, left, background], "new")
        self.assertEqual(page["comparison"], {})
        self.assertEqual(len(page["detected"]), 1)

    def test_estimated_rays_are_selected_separately_and_never_become_observations(self):
        left, right = body(.23), body(.75)
        for person in (left, right):
            person["guide"] = {k: [v["x"], v["y"], 1] for k,v in person["joints"].items() if k != "root"}
            del person["joints"]["leftHip"], person["joints"]["rightHip"], person["joints"]["root"]
        pose = dict(width=1200, height=800, bodies=[right, left])
        first, second = comparison.detected_choices(pose, [], "current")["detected"]
        selected = comparison.projection(pose, [], {}, first["choice"], "current")
        self.assertEqual(selected["guide"], left["guide"])
        self.assertNotIn("leftHip", selected["joints"])
        self.assertEqual(set(selected), {"width", "height", "allowEstimate", "joints", "guide"})
        right["turn"] = "left"
        selected = comparison.projection(pose, [], {}, second["choice"], "current")
        self.assertEqual(selected["direction"], {"turn":"left"})
        self.assertNotIn("direction", comparison.projection(pose, [], {}, first["choice"], "current"))

    def test_unnamed_detections_only_send_one_body_at_a_time(self):
        right, left = body(.75), body(.25, .34)
        pose = dict(width=1200, height=800, bodies=[right, left])
        page = comparison.detected_choices(pose, [], "current")
        self.assertEqual(page["comparison"], {})
        first, second = page["detected"]
        self.assertEqual([first["number"], second["number"]], [1, 2])
        self.assertEqual(set(first), {"choice", "number"})
        for item, subject in [(first, left), (second, right)]:
            selected = comparison.projection(pose, [], {}, item["choice"], "current")
            self.assertEqual(selected, dict(width=1200, height=800, joints=subject["joints"], allowEstimate=True))
            with self.assertRaises(web.HTTPConflict):
                comparison.projection(pose, [], {}, item["choice"], "changed")
