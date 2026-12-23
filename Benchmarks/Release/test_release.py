import unittest

from release import report


class Gates(unittest.TestCase):
    def test_failed_safety_blocks_release_even_for_experimental_modules(self):
        evidence = {"safety": {"originals": True, "manual": True, "privacy": False,
                               "isolation": True, "restore": True}}
        self.assertEqual(report(evidence)["blockedBy"], ["privacy"])
        self.assertIn("privacy", report({})["blockedBy"])

    def test_experiment_requires_approved_license_dependencies_and_hardware(self):
        row = dict(license="local", approved=True, dependencies=True, compatible=True,
                   usable=True, version="1")
        data = {"modules": {"faces": row}}
        self.assertEqual(report(data)["modules"]["faces"]["mode"], "experimental")
        for key in row:
            row[key] = None
            self.assertEqual(report(data)["modules"]["faces"]["mode"], "disabled", key)
            row[key] = True if key not in ("version", "license") else "local"

        row["license"] = "Unknown"
        self.assertEqual(report(data)["modules"]["faces"]["mode"], "disabled")

    def test_blind_face_limits_and_manual_overrides(self):
        def metric(n):
            return dict(counts=[n, 100], coverage=[100, 100], unknown=[0, 100],
                        sessions=4, failures=["review-A"])
        row = dict(license="local", approved=True, dependencies=True, compatible=True, usable=True,
                   version="1", checks={"noOverride": True}, metrics={
                       "precision": metric(99), "crossMakeupRecall": metric(80), "clusterError": metric(1)})
        data = {"modules": {"faces": row}, "blind": True}
        self.assertTrue(report(data)["modules"]["faces"]["qualityPassed"])
        row["metrics"]["clusterError"] = metric(2)
        self.assertFalse(report(data)["modules"]["faces"]["qualityPassed"])
        row["checks"]["noOverride"] = False
        self.assertIn("manual", report(dict(data, safety={"manual": True}))["blockedBy"])
        row["checks"]["noOverride"] = True
        row["metrics"]["clusterError"] = metric(0)
        data["blind"] = False
        self.assertFalse(report(data)["modules"]["faces"]["qualityPassed"])

    def test_full_target_runs_alone_can_enable_default(self):
        sizes = {key: 100 for key in ("database", "people", "thumb", "preview", "models",
                                       "localIndex", "secondVersion", "backups")}
        run = dict(macMs=[300] * 19 + [999], webMs=[800] * 20, wifiSeconds=45,
                   basicSeconds=900, complete=True, bytes=sizes)
        stages = {str(n): dict(run) for n in (1000, 10000, 300000, 500000)}
        stages["500000"]["basicSeconds"] = 259200
        preferences = dict(license="local", approved=True, dependencies=True, compatible=True,
                           usable=True, version="1", checks=dict(burst=True, deduplicate=True,
                           empty=True, group=True, editedPose=True))
        data = dict(safety=dict(originals=True, manual=True, privacy=True, isolation=True, restore=True),
                    blind=True, target=True, measured=stages, modules={"preferences": preferences})
        self.assertEqual(report(data)["modules"]["preferences"]["mode"], "default")
        self.assertEqual(report(data)["measured"]["1000"]["totalBytes"], 800)
        stages["500000"]["basicSeconds"] += 1
        self.assertEqual(report(data)["modules"]["preferences"]["mode"], "experimental")
        data["estimated"] = {"500000": stages.pop("500000")}
        self.assertFalse(report(data)["performancePassed"])
        stages["500000"] = run
        run["webMs"] = [801] * 20
        self.assertFalse(report(data)["performancePassed"])
        run["webMs"] = [700] * 20
        data["target"] = False
        self.assertFalse(report(data)["performancePassed"])

    def test_ungraded_search_and_inconsistent_coverage_do_not_qualify(self):
        row = dict(checks=dict(strict=True, sameRanking=True, shortAndEmptyReviewed=True, referenceReviewed=True),
                   metrics={"regular": dict(counts=[85, 100], coverage=[99, 100], unknown=[0, 99],
                                          sessions=3, failures=["short"]),
                            "complex": dict(counts=[75, 100], coverage=[100, 100], unknown=[1, 100],
                                          sessions=3, failures=["ungraded"])})
        data = {"modules": {"search": row}, "blind": True}
        self.assertFalse(report(data)["modules"]["search"]["qualityPassed"])
        row["metrics"]["complex"]["unknown"] = [0, 100]
        self.assertFalse(report(data)["modules"]["search"]["qualityPassed"])
        for key in row["metrics"]:
            row["metrics"][key] = dict(sessions=1, queries={"q1": [True]})
        search = report(data)["modules"]["search"]
        self.assertFalse(search["qualityPassed"])
        self.assertEqual(search["metrics"]["regular"]["counts"], [1, 10])
        row["metrics"]["regular"]["queries"] = {"a": [True]*9, "b": [True]*8}
        row["metrics"]["complex"]["queries"] = {"c": [True]*8}
        self.assertTrue(report(data)["modules"]["search"]["qualityPassed"])
        row["metrics"]["complex"]["queries"]["c"].append(None)
        self.assertFalse(report(data)["modules"]["search"]["qualityPassed"])
        data["modules"]["cos"] = dict(metrics={"costume": dict(
            counts=[90, 100], coverage=[40, 100], unknown=[60, 100], sessions=2, failures=["missing"])})
        self.assertFalse(report(data)["modules"]["cos"]["metrics"]["costume"]["passed"])

    def test_missing_measurements_and_template_cannot_release(self):
        from release import template
        data = template()
        result = report(data)
        self.assertFalse(result["performancePassed"])
        self.assertIsNone(result["measured"]["500000"]["totalBytes"])
        self.assertEqual(result["modules"]["mannequin"]["mode"], "disabled")
        self.assertIn("manual", result["blockedBy"])
