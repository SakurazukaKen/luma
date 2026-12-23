import os
import subprocess
import sys
import unittest
from pathlib import Path


def check(**env):
    return subprocess.run([sys.executable, Path(__file__).with_name("server.py"), "--check"],
                          env=env, capture_output=True, text=True)


class Startup(unittest.TestCase):
    def test_reject_other_database_before_connect(self):
        result = check(PGDATABASE="immich")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("PGDATABASE=luma", result.stderr)

    def test_missing_mount(self):
        result = check()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("/originals", result.stderr)

    def test_docker_copy_sources_are_in_build_context(self):
        root = Path(__file__).parent
        allowed = (root / ".dockerignore").read_text().splitlines()
        for dockerfile in root.glob("Dockerfile*"):
            for line in dockerfile.read_text().splitlines():
                if line.startswith("COPY "):
                    sources = line.split()[1:-1]
                    if sources[0] == "--from=semantic":
                        self.assertEqual(dockerfile.name, "Dockerfile.gemma")
                        self.assertIn("semantic: ../Semantic", (root / "gemma.yaml").read_text())
                        for source in sources[1:]:
                            self.assertIn(source, {"embedding_gemma.py", "requirements-gemma560.txt"})
                            self.assertTrue((root.parent / "Semantic" / source).is_file())
                        continue
                    for source in sources:
                        with self.subTest(image=dockerfile.name, source=source):
                            self.assertTrue((root / source).exists())
                            self.assertIn("!" + source, allowed)
