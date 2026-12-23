import hashlib
import json
from pathlib import Path
import tempfile
import unittest
import pose


class PoseTrial(unittest.TestCase):
    def test_no_images_outside_approved_set_and_unlabelled_blocks(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            rows = []
            for split in ("blind", "tune"):
                data = split.encode()
                path = root / (split + ".jpg")
                path.write_bytes(data)
                rows.append(dict(path=path.name, split=split, session=split, group=split,
                                 burst=split, nearDuplicate=split, authorization="synthetic-v1",
                                 sha256=hashlib.sha256(data).hexdigest(), rating=None))
            manifest = root / "manifest.json"
            manifest.write_text(json.dumps(rows))
            output = root / "trial"
            (root / "tune.jpg").write_bytes(b"changed")
            pose.prepare(manifest, output)
            trial = json.loads((output / "trial.json").read_text())
            self.assertEqual(trial["errors"], {"blind.jpg":"decode", "tune.jpg":"digestMismatch"})
            self.assertEqual(output.stat().st_mode & 0o777, 0o700)
            result = pose.report(output, output / "review.json")
            self.assertFalse(result["passed"])
            self.assertEqual(result["reviewed"], [0, 2])
            (root / "tune.jpg").unlink()
            (root / "tune.jpg").symlink_to(root / "blind.jpg")
            with self.assertRaises(ValueError):
                pose.prepare(manifest, root / "next")

    def test_unmatched_person_and_missing_joint_stay_in_denominators(self):
        truth = dict(clear=True, box=[0, 0, 90, 200], visible={
            "leftShoulder":[10, 20], "leftElbow":[10, 50], "leftWrist":[10, 80]},
            framing="full", pose="upright", back=True, cropped=False, occluded=False)
        photos = {"a":dict(pitch="up", subjects=[truth, dict(truth, box=[120, 0, 90, 200])])}
        # One point exactly at 5%, one beyond, one missing. One detection can't serve both people.
        detection = dict(box=[1, 1, 89, 198], points={
            "leftShoulder":[20, 20], "leftElbow":[21, 50], "leftAnkle":[10, 180]})
        frames = {"a":dict(people=[detection], size=[220, 200])}
        score = pose.grade([dict(path="a", session="A")], photos, frames, {})
        metrics = score["metrics"]
        self.assertEqual(metrics["subject"]["correct"], [1, 2])
        self.assertEqual(metrics["visibleJoint"]["correct"], [1, 6])
        self.assertEqual(metrics["visibleJoint"]["unknown"], [4, 6])
        self.assertEqual(metrics["pitch"]["unknown"], [1, 1])
        self.assertEqual(metrics["framing"]["correct"], [1, 2])
        self.assertEqual(metrics["direction"]["correct"], [0, 2])
        self.assertEqual(score["slices"]["back"]["subject"]["gapPoints"], -45)
        self.assertEqual(score["slices"]["group"]["direction"]["unknown"], [2, 2])

    def test_independent_depth_and_limb_checks(self):
        truth = dict(clear=True, box=[0, 0, 90, 200], visible={}, framing="full",
                     pose="upright", back=False, cropped=False, occluded=True)
        photos = {"a":dict(pitch="up", subjects=[truth])}
        frames = {"a":dict(people=[dict(box=[0, 0, 90, 200], render="v")], size=[100, 200])}
        checks = {"v":dict(projection=True, leftRight=True, depth=None, completion=False,
                           leftArm=True, rightArm=True, leftLeg=False, rightLeg=True)}
        score = pose.grade([dict(path="a", session="A")], photos, frames, checks)
        metrics = score["metrics"]
        self.assertEqual(metrics["projection"]["correct"], [1, 1])
        self.assertEqual(metrics["depth"]["unknown"], [1, 1])
        self.assertEqual(metrics["direction"]["correct"], [0, 1])
        self.assertEqual(metrics["direction"]["unknown"], [0, 1])
        self.assertEqual(metrics["groupPosition"]["correct"], [0, 0])
        self.assertEqual(score["slices"]["occluded"]["completion"]["failure"], [1, 1])

    def test_review_must_be_frozen_before_audit(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            rows = []
            for split in ("tune", "blind"):
                path = root / (split + ".jpg")
                path.write_bytes(split.encode())
                rows.append(dict(group=split, path=path.name, session=split, burst=split,
                                 nearDuplicate=split, authorization="synthetic-v1", split=split,
                                 sha256=hashlib.sha256(path.read_bytes()).hexdigest(), rating=None))
            manifest = root / "manifest.json"
            manifest.write_text(json.dumps(rows))
            output = root / "output"
            pose.prepare(manifest, output)
            source = output / "review.json"
            with self.assertRaises(ValueError):
                pose.audit(output, source)
            filled = json.loads(source.read_text())
            for f in filled["photos"].values():
                f.update(reviewed=True, pitch="up")
            source.write_text(json.dumps(filled))
            second = output / "audit.json"
            second.write_text(json.dumps(pose.audit(output, source)))
            report = pose.report(output, source, second)
            self.assertFalse(report["passed"])
            self.assertEqual(report["blind"]["metrics"]["pitch"]["unknown"], [1, 1])
            source.write_text(json.dumps(filled, indent=2))
            with self.assertRaises(ValueError):
                pose.report(output, source, second)

    def test_perfect_blind_example_with_two_people_in_reverse_order(self):
        def subject(x):
            return dict(clear=True, box=[x, 0, 90, 200], visible={
                "leftShoulder":[x + 50, 50], "leftWrist":[x + 55, 34], "leftAnkle":[x + 56, 190]},
                framing="full", pose="raised", back=True, cropped=False, occluded=False)
        subjects = [subject(5), subject(110)]
        photos = {"a":dict(pitch="down", subjects=subjects)}
        detections = [dict(box=s["box"], points=s["visible"], render=str(i))
                      for i, s in enumerate(subjects)]
        frames = {"a":dict(people=list(reversed(detections)), size=[210, 200], pitch="down")}
        checks = {str(i):dict(projection=True, leftRight=True, groupPosition=True, depth=False,
                              leftArm=True, rightArm=True, leftLeg=True, rightLeg=True)
                  for i in range(2)}
        score = pose.grade([dict(path="a", session="A")], photos, frames, checks)
        self.assertEqual(score["metrics"]["visibleJoint"]["correct"], [6, 6])
        self.assertEqual(score["metrics"]["pose"]["correct"], [2, 2])
        self.assertEqual(score["metrics"]["direction"]["correct"], [2, 2])
        self.assertEqual(score["metrics"]["groupPosition"]["correct"], [2, 2])
        self.assertEqual(score["metrics"]["depth"]["correct"], [0, 2])
        self.assertEqual(score["slices"]["back"]["pitch"]["correct"], [1, 1])
