"""Run the generated acceptance plug-in against disposable SDK fault cases."""
from pathlib import Path
import os
import re
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

from roundtrip_catalog import Bridge, Catalog, LiveCatalog, luma2_script


class PrivatePlugin(unittest.TestCase):
    def test_each_run_has_a_distinct_plugin_registration(self):
        def identifier():
            with TemporaryDirectory(prefix="luma38-test.") as root:
                plugin = LiveCatalog(Path(root)).plugin
                manifest = (plugin / "Info.lua").read_text()
                return re.search(r'LrToolkitIdentifier\s*=\s*"([^"]+)"', manifest)[1]

        first = identifier()
        self.assertNotEqual(first, "local.sakura.luma.import")
        self.assertNotEqual(first, identifier())

    def test_linked_root_must_not_create_an_external_plugin(self):
        with TemporaryDirectory() as root, TemporaryDirectory() as external:
            link = Path(root) / "luma38-test.12345678"
            link.symlink_to(external)
            with self.assertRaisesRegex(RuntimeError, "linked"):
                LiveCatalog(link)
            self.assertEqual(list(Path(external).iterdir()), [])

    def test_local_command_requires_an_explicit_mode_and_rejects_external_paths(self):
        command = [sys.executable, "-ISB", Path(__file__).with_name("local_roundtrip.py")]
        for args in ([], ["--light"], ["--lightroom", "/existing.lrcat"], ["--simulate", "--lightroom"]):
            with self.subTest(options=args):
                result = subprocess.run(command + args, capture_output=True, text=True)
                self.assertEqual(result.returncode, 2)
                self.assertIn("usage:", result.stderr)

    def test_rejects_linked_home_library_before_creating_a_mailbox(self):
        with TemporaryDirectory(prefix="luma38-test.") as root, TemporaryDirectory() as external:
            (Path(root) / "Library").symlink_to(external)
            with self.assertRaisesRegex(RuntimeError, "linked"):
                LiveCatalog(Path(root))
            self.assertEqual(list(Path(external).iterdir()), [])

    def test_builds_without_the_simulator_or_site_packages(self):
        with TemporaryDirectory(prefix="luma38-test.") as root:
            subprocess.run([sys.executable, "-ISB", "-c", """
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from roundtrip_catalog import LiveCatalog
LiveCatalog(Path(sys.argv[2])).close()
""", Path(__file__).resolve().parent, root], check=True, cwd=root)
            self.assertTrue((Path(root) / "RoundTrip.lrplugin/Init.lua").is_file())


class ShippingPlugin(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.kit = Path(tmp.name) / "Luma 2"
        self.plugin = self.kit / "Luma2Bridge.lrplugin"
        self.plugin.mkdir(parents=True)
        source = Path(__file__).resolve().parents[1] / "Lightroom/LumaBridge.lrplugin"
        for path in source.glob("*.lua"):
            (self.plugin / path.name).write_bytes(luma2_script(path.read_bytes()))

    def test_both_adapters_use_verified_snapshot_and_private_mailbox(self):
        bridge = Bridge(self.plugin / "..")
        init = self.plugin / "Init.lua"
        verified = init.read_bytes()
        init.write_text('error("external Lua")')
        for adapter in (LiveCatalog, Catalog):
            with self.subTest(adapter=adapter), TemporaryDirectory(prefix="luma38-test.") as root:
                catalog = adapter(Path(root), bridge)
                try:
                    self.assertEqual(catalog.box, Path(root) / "Library/Application Support/Luma2/Bridge")
                    self.assertIn(verified, (catalog.plugin / "Init.lua").read_bytes())
                    self.assertIn("_G.Luma2Stop", (catalog.plugin / "Stop.lua").read_text())
                    self.assertNotIn("luma2.import", (catalog.plugin / "Info.lua").read_text())
                    if adapter is Catalog:
                        self.assertEqual(catalog.command("ready"), "ready")
                        catalog.master.parent.mkdir(parents=True)
                        catalog.master.touch()
                        (catalog.box / "test.job").write_text(f"{catalog.path}\n3\t{catalog.master}\t\n")
                        catalog.confirm_import()
                        self.assertEqual(catalog.command("done"), "11 3 5")
                    self.assertFalse((Path(root) / "Library/Application Support/Luma").exists())
                finally:
                    catalog.close()

    def test_every_script_and_file_list_must_match(self):
        for script in self.plugin.iterdir():
            with self.subTest(name=script.name):
                original = script.read_bytes()
                script.write_bytes(original + b"\n")
                with self.assertRaises(RuntimeError):
                    Bridge(self.kit)
                script.write_bytes(original)
        (self.plugin / "extra.lua").touch()
        with self.assertRaises(RuntimeError):
            Bridge(self.kit)
        (self.plugin / "extra.lua").unlink()
        (self.plugin / "Status.lua").unlink()
        with self.assertRaises(RuntimeError):
            Bridge(self.kit)

    def test_rejects_linked_directory_script_and_hardlink(self):
        alias = self.kit.parent / "alias"
        alias.symlink_to(self.kit)
        with self.assertRaises(RuntimeError):
            Bridge(alias)
        directory = self.plugin.rename(self.kit / "original")
        self.plugin.symlink_to(directory)
        with self.assertRaises(RuntimeError):
            Bridge(self.kit)
        self.plugin.unlink()
        directory.rename(self.plugin)
        init = self.plugin / "Init.lua"
        original = init.rename(self.kit / "copy")
        init.symlink_to(original)
        with self.assertRaises(RuntimeError):
            Bridge(self.kit)
        init.unlink()
        os.link(original, init)
        with self.assertRaises(RuntimeError):
            Bridge(self.kit)

    def test_bad_kit_fails_before_build_or_host_wait(self):
        (self.plugin / "Init.lua").write_text('error("unexpected")')
        for mode in ("--lightroom", "--simulate"):
            command = [sys.executable, "-ISB", Path(__file__).with_name("local_roundtrip.py"),
                       mode, "--luma2-kit", self.kit]
            result = subprocess.run(command, capture_output=True, text=True, timeout=5)
            self.assertEqual(result.returncode, 2)
            self.assertIn("Init.lua", result.stderr)


class Guard(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory(prefix="luma57-test.")
        self.addCleanup(tmp.cleanup)
        self.catalog = Catalog(Path(tmp.name))
        self.addCleanup(self.catalog.close)

    def test_wrong_catalog_stops_before_import(self):
        self.catalog.lua.execute('import("LrApplication").activeCatalog().getPath=function() return "/wrong.lrcat" end')
        with self.assertRaisesRegex(RuntimeError, "wrong catalog"):
            self.catalog.command("ready")
        self.assertEqual(self.catalog.ratings(), [])

    def test_rejects_nonempty_catalog(self):
        self.catalog.add(self.catalog.master)
        with self.assertRaisesRegex(RuntimeError, "empty catalog"):
            self.catalog.command("ready")
        self.assertEqual(self.catalog.ratings(), [None])

    def test_command_staging_cannot_overwrite_a_linked_file(self):
        sentinel = self.catalog.root / "sentinel"
        sentinel.write_text("untouched")
        (self.catalog.root / "command.part").symlink_to(sentinel)
        with self.assertRaisesRegex(RuntimeError, "linked|unexpected"):
            self.catalog.command("ready")
        self.assertEqual(sentinel.read_text(), "untouched")

    def test_linked_receipt_or_evidence_stops_before_clearing(self):
        self.import_with_virtual_copy()
        sentinel = self.catalog.root / "sentinel"
        sentinel.write_text("untouched")
        for path in (self.catalog.box / "active.part", self.catalog.root / "lightroom.jsonl"):
            with self.subTest(file=path.name):
                path.unlink(missing_ok=True)
                path.symlink_to(sentinel)
                with self.assertRaisesRegex(RuntimeError, "linked"):
                    self.catalog.command("clear")
                self.assertEqual(sentinel.read_text(), "untouched")
                self.assertEqual(self.catalog.ratings(), [3, 5])
                path.unlink()

    def test_multirow_request_cannot_partially_import(self):
        self.assertEqual(self.catalog.command("ready"), "ready")
        master = self.catalog.master
        master.parent.mkdir(parents=True)
        master.touch()
        (self.catalog.box / "test.job").write_text(
            f"{self.catalog.path}\n3\t{master}\t\n2\t{master.with_name('B.JPG')}\t\n")
        with self.assertRaisesRegex(RuntimeError, "unexpected import"):
            self.catalog.command("poll")
        self.assertEqual(self.catalog.ratings(), [])

    def import_with_virtual_copy(self):
        self.assertEqual(self.catalog.command("ready"), "ready")
        self.catalog.master.parent.mkdir(parents=True)
        self.catalog.master.touch()
        (self.catalog.box / "test.job").write_text(f"{self.catalog.path}\n3\t{self.catalog.master}\t\n")
        self.catalog.command("poll")
        self.assertEqual(self.catalog.command("virtual"), "11 3 5")

    def test_zero_import_preserves_both_ratings_and_clear_is_idempotent(self):
        self.assertEqual(self.catalog.command("ready"), "ready")
        self.catalog.master.parent.mkdir(parents=True)
        self.catalog.master.touch()
        (self.catalog.box / "test.job").write_text(f"{self.catalog.path}\n3\t{self.catalog.master}\t\n")
        self.assertEqual(self.catalog.confirm_import(), ("11", self.catalog.box / "test.job.result"))
        self.assertEqual(self.catalog.command("read"), "11 3 5")

    def test_mac_temporary_directory_alias_pins_exact_sdk_path(self):
        actual = self.catalog.path.resolve()
        if str(actual) != "/private" + str(self.catalog.path):
            self.skipTest("macOS /var or /tmp alias")
        self.catalog.lua.execute('import("LrApplication").activeCatalog().getPath=function() return "/private"..sdk_catalog end')
        self.assertEqual(self.catalog.command("ready"), "ready")
        self.assertEqual(self.catalog.path, actual)

    def test_linked_original_never_reaches_import(self):
        self.catalog.command("ready")
        self.catalog.master.parent.mkdir(parents=True)
        other = self.catalog.master.with_name("B.JPG")
        other.touch()
        self.catalog.master.symlink_to(other)
        (self.catalog.box / "test.job").write_text(f"{self.catalog.path}\n3\t{self.catalog.master}\t\n")
        with self.assertRaisesRegex(RuntimeError, "linked"):
            self.catalog.command("poll")
        self.assertEqual(self.catalog.ratings(), [])

    def test_original_modified_in_place_stops_before_clearing(self):
        self.import_with_virtual_copy()
        self.catalog.master.write_bytes(b"unexpected")
        with self.assertRaisesRegex(RuntimeError, "changed"):
            self.catalog.command("clear")
        self.assertEqual(self.catalog.ratings(), [3, 5])

    def test_replaced_master_cannot_be_cleared(self):
        self.import_with_virtual_copy()
        self.catalog.lua.execute('import("LrApplication").activeCatalog():findPhotoByPath(sdk_master).localIdentifier=99')
        with self.assertRaisesRegex(RuntimeError, "changed master"):
            self.catalog.command("clear")
        self.assertEqual(self.catalog.ratings(), [3, 5])

    def test_replaced_catalog_file_at_same_path_cannot_be_cleared(self):
        self.import_with_virtual_copy()
        self.catalog.path.rename(self.catalog.path.with_suffix(".old"))
        self.catalog.path.touch()
        with self.assertRaisesRegex(RuntimeError, "changed"):
            self.catalog.command("clear")
        self.assertEqual(self.catalog.ratings(), [3, 5])

    def test_linked_sqlite_sidecar_stops_before_catalog_access(self):
        sentinel = self.catalog.root / "sentinel"
        sentinel.touch()
        self.catalog.path.with_suffix(".lrcat-shm").symlink_to(sentinel)
        with self.assertRaisesRegex(RuntimeError, "linked"):
            self.catalog.command("ready")

    def test_hardlinked_local_journal_is_not_a_disposable_database(self):
        self.import_with_virtual_copy()
        sentinel = self.catalog.root / "sentinel"
        sentinel.touch()
        os.link(sentinel, self.catalog.root / "library.sqlite")
        with self.assertRaisesRegex(RuntimeError, "linked"):
            self.catalog.command("clear")
        self.assertEqual(self.catalog.ratings(), [3, 5])
