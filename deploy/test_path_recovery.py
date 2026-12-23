"""Synthetic disk responses and an in-memory task queue. No NAS connection."""
import json
import sqlite3
import unittest
from unittest.mock import patch

import path_disk
import path_plan
import path_tasks

DAY = "2025/2025-01-02"
STAMP = [1, 5, 8, 11, 14]


class Recovery(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        self.db.create_function("pg_advisory_xact_lock", 1, lambda key: 1)
        self.db.executescript("""
            ATTACH ':memory:' AS public;
            CREATE TABLE public.nas_exclusions(folder, ai);
            INSERT INTO public.nas_exclusions VALUES ('protected',false);
            CREATE TABLE public.path_batches(id,state,reverse,scope,note,created,version);
            CREATE TABLE public.path_items(batch,n,state,reason,selected,plan);
            INSERT INTO public.path_batches VALUES ('batch','paused',true,'','',0,0);
            INSERT INTO public.path_items VALUES ('batch',1,'waiting','等待处理',true,NULL);
            CREATE TABLE public.ai_policy(epoch,token);
        """)

    def commit(self):
        self.db.commit()

    def execute(self, sql, params=()):
        if sql.startswith("LOCK TABLE"):
            return
        sql = sql.replace(" FOR UPDATE", "").replace(" FOR SHARE", "").replace("::int", "")
        sql = sql.replace("to_char(created AT TIME ZONE 'Asia/Shanghai','MM-DD HH24:MI')", "created")
        # The status list includes decoded JSONB in Postgres.
        if "SELECT n,plan,reason,selected" in sql:
            return [(n, dict(src="", dst=DAY, names=[], disks=[], rule=""), reason, chosen)
                    for n, _, reason, chosen in self.db.execute(sql.replace("%s", "?").replace("::text", ""), params)]
        if "starts_with(location" in sql:
            return []
        if "FROM public.ai_deletions" in sql:
            return []
        if "SELECT stamps,files,photo,capture" in sql:
            cursor = self.db.execute(sql.replace("%s", "?"), params)
            cursor.row_factory = lambda _, row: (json.loads(row[0]), *row[1:])
            return cursor
        sql = sql.replace("SELECT FROM", "SELECT 1 FROM")
        return self.db.execute(sql.replace("%s", "?").replace("::text", "")
                               .replace(" ON CONFLICT DO NOTHING", ""), params)

    def test_first_protected_move_recovers_only_original_members(self):
        item = dict(src="protected", dst=DAY+"/video/保留本机副本", rule="保留本机副本",
                    stem="clip", files={"clip.MP4": ["disk1", STAMP], "clip.LRF": ["disk1", STAMP]})
        moved = ["disk1", STAMP[:4]+[99]]
        for files, children, recover in [
            ({"clip.MP4": moved}, [], False),
            ({"clip.MP4": moved, "other.MP4": moved}, [], True),
            ({"clip.MP4": moved}, ["other"], True),
            ({"clip.MP4": None}, [], True),
            ({"clip.MP4": ["disk2", STAMP]}, [], True),
            *[({"clip.MP4": ["disk1", STAMP[:i]+[88]+STAMP[i+1:]]}, [], True) for i in range(4)]
        ]:
            with self.subTest(files=files, children=children), patch.object(
                    path_tasks, "call", return_value=dict(files=files, children=children, other=False)):
                with self.assertRaisesRegex(path_disk.Review, "保护目录"):
                    path_tasks.relocate(self, item, False, recover, [])
        with patch.object(path_tasks, "call", side_effect=[
                dict(files={"clip.MP4": moved}, children=[], other=False), {"clip.MP4": moved, "clip.LRF": moved}]), \
                patch.object(path_tasks, "directory"), \
                patch.object(path_tasks, "regular", return_value=[0, (1 << 48) | 5, 8, 11, 99]):
            path_tasks.relocate(self, item, False, True, [])
        self.assertEqual(path_plan.policy(path_plan.rule_set(self), item["dst"]), "保留本机副本")

    def action(self, action):
        return path_tasks.request_action(self, dict(action=action, id="batch", confirmed=True))

    def test_stopping_an_undo_keeps_unprocessed_groups_undoable(self):
        self.assertEqual(self.action("stop")["counts"], {"已整理": 1})
        self.assertEqual(self.action("undo")["counts"], {"等待处理": 1})

    def test_unresolved_moving_group_cannot_be_abandoned_after_pause(self):
        self.db.execute("UPDATE public.path_items SET state='moving'")
        with self.assertRaises(path_disk.Review):
            self.action("stop")
        self.assertTrue(self.action("status")["moving"])
        self.assertEqual(self.action("resume")["state"], "run")

    def test_stale_analysis_inputs_are_caught_before_a_physical_move(self):
        self.db.create_function("to_regclass", 1, lambda name: name)
        self.db.create_function("clock_timestamp", 0, lambda: 0)
        self.db.executescript("""
            ATTACH ':memory:' AS luma_ai;
            CREATE TABLE public.nas_groups(location,state,revision,stamps,files,photo,capture);
            INSERT INTO public.nas_groups VALUES ('a/one','ready',1,'{"one.JPG":[0,281474976710661,8,11,14]}',NULL,NULL,NULL);
            CREATE TABLE luma_ai.inputs(location PRIMARY KEY);
            CREATE TABLE luma_ai.rated_inputs(location UNIQUE);
            CREATE TABLE luma_ai.jobs(location,lease,expires);
        """)
        item = dict(src="a", dst=DAY, rule="", stem="one", revision=1, names=["one.JPG"],
                    files={"one.JPG": ["disk1", STAMP]})
        for table in ("inputs", "rated_inputs"):
            with self.subTest(table=table), patch.object(path_tasks, "call") as disk:
                self.db.execute(f"INSERT INTO luma_ai.{table} VALUES (?)", (DAY+"/one",))
                with self.assertRaisesRegex(path_disk.Review, "目标"):
                    path_tasks.relocate(self, item, False, False, [("profile", "luma_ai.inputs")])
                disk.assert_not_called()
                self.db.rollback()

    def test_selection_and_run_require_the_displayed_version(self):
        self.db.execute("UPDATE public.path_batches SET state='preview',reverse=false")
        self.db.execute("UPDATE public.path_items SET state='preview',reason='可整理',selected=false")
        first = self.action("status")["version"]
        current = path_tasks.request_action(self, dict(id="batch", action="all", version=first))
        self.assertNotEqual(current["version"], first)
        for action in ("all", "clear", "select", "run"):
            with self.subTest(action=action), self.assertRaises(path_disk.Review):
                path_tasks.request_action(self, dict(id="batch", action=action, n=1, checked=False,
                                                     version=first, confirmed=True))
        self.assertEqual(path_tasks.request_action(self, dict(id="batch", action="run", confirmed=True,
                                                               version=current["version"]))["state"], "run")

    def test_only_sidecars_of_the_actual_video_can_move(self):
        for files, allowed in [
            (["A.MP4", "A.MOV.SRT"], False), (["A.MP4", "A.XMP"], False),
            (["A.MP4", "A.ACR"], False), (["A.MP4", "A.MP4.SRT"], True),
            (["C0001.MP4", "C0001M01.XML"], True), (["DJI_01.MP4", "DJI_01.LRF"], True),
        ]:
            def listing(list):
                return dict(children=[], other=False, files={} if list else {n: ["disk", STAMP] for n in files})
            with self.subTest(files=files), patch.object(path_plan, "call", listing), \
                    patch.object(path_plan, "directory"), patch.object(path_plan, "recorded_day", return_value=None):
                item, = path_plan.candidates(self, fallback="2025-01-02")
                self.assertEqual(item["reason"] == "可整理", allowed)

    def test_protected_destination_cannot_contain_unlisted_files(self):
        import tempfile
        from pathlib import Path
        with tempfile.TemporaryDirectory() as root:
            disks = path_disk.Disks({"disk1": root})
            (Path(root)/"notes.txt").touch()
            self.assertTrue(disks.listing("")["other"])

    def test_shared_mount_failure_after_rename_requires_recovery(self):
        item = dict(src="a", dst=DAY+"/video", rule="", stem="clip", files={"clip.MP4": ["disk1", STAMP]})
        with patch.object(path_tasks, "call", return_value=item["files"]), \
                patch.object(path_tasks, "directory", side_effect=path_disk.Review("跨越了物理挂载点")):
            with self.assertRaises(RuntimeError):
                path_tasks.relocate(self, item, False, False, [])
