"""Worker contract tests. Only synthetic task bytes and local package fixtures."""
import base64
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import windows_worker as worker


GEMMA = "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1"
VECTOR = struct.pack("<f", 1.) + bytes(3068)


class GemmaWorker(unittest.TestCase):
    def test_model_check_distinguishes_a_missing_gemma_checkpoint_from_large(self):
        with tempfile.TemporaryDirectory() as folder:
            result = subprocess.run([sys.executable, "-IBS", Path(worker.__file__), "--gemma",
                                     "--check-model", "--model", folder],
                                    text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 1)
        report = json.loads(result.stdout)
        self.assertEqual((report["profile"], report["dimensions"], report["vectorBytes"]), (GEMMA, 768, 0))
        self.assertFalse(report["ready"])
        self.assertNotIn(folder, result.stdout + result.stderr)
        self.assertNotIn("Large", result.stdout)

    def test_cu128_vision_wheels_and_explicit_cuda_use_fp32_without_cpu_fallback(self):
        import encoder
        import embedding_gemma
        versions = dict(embedding_gemma.PACKAGES, torch="2.11.0+cu128", torchvision="0.26.0+cu128")
        with patch.object(encoder, "version", versions.__getitem__):
            self.assertEqual(encoder.missing_packages("cuda", embedding_gemma.PACKAGES), [])
        device = SimpleNamespace(is_available=lambda: True)
        torch = SimpleNamespace(cuda=device, float32="fp32", set_num_threads=lambda _: None)
        config = SimpleNamespace(model_type="embedding_gemma2", text_config=SimpleNamespace(embedding_dim=768))

        def model(*_, **kw):
            self.assertTrue(kw["local_files_only"] and kw["use_safetensors"])
            self.assertFalse(kw["trust_remote_code"])
            self.assertEqual(kw["dtype"], "fp32")
            return SimpleNamespace(vision_tower=1, audio_tower=None,
                                   eval=lambda: SimpleNamespace(to=lambda device: device)), {}

        api = SimpleNamespace(AutoModel=SimpleNamespace(from_pretrained=model),
                              AutoConfig=SimpleNamespace(from_pretrained=lambda *a, **kw: config),
                              AutoProcessor=SimpleNamespace(from_pretrained=lambda *a, **kw: 1))
        with patch.dict(sys.modules, torch=torch, transformers=api), patch.dict(os.environ):
            self.assertEqual(embedding_gemma.Encoder(Path(), "cuda").model, "cuda")
            device.is_available = lambda: False
            with self.assertRaises(ValueError):
                embedding_gemma.Encoder(Path(), "cuda")
            self.assertEqual(embedding_gemma.Encoder(Path(), "cpu").model, "cpu")

    def test_cli_gemma_offline_probe_selects_the_768_profile_and_its_own_dependencies(self):
        def run(*args):
            return subprocess.run([sys.executable, "-IBS", Path(worker.__file__), "--gemma", *args],
                                  text=True, capture_output=True, timeout=10)

        check = run("--check-node")
        self.assertEqual(check.returncode, 1, check.stderr)
        result = json.loads(check.stdout)
        self.assertEqual((result["profile"], result["dimensions"]), (GEMMA, 768))
        self.assertIn("transformers==5.27.1", result["missing"])
        self.assertIn("torchvision==0.26.0", result["missing"])
        self.assertNotIn("transformers==4.57.6", result["missing"])
        self.assertIn("tokenizers==0.23.3", run("--check-runtime").stderr)
        self.assertEqual(run("--sam3d", "--check").returncode, 2)
        self.assertEqual(run("--device", "cpu", "--check-model", "--model", ".").returncode, 2)

    def test_default_probe_only_reports_gemma(self):
        result = subprocess.run([sys.executable, "-IBS", Path(worker.__file__), "--check-node"],
                                text=True, capture_output=True, timeout=10)
        report = json.loads(result.stdout)
        self.assertEqual((report["profile"], report["dimensions"]), (GEMMA, 768))

    def test_gemma_submits_only_normalized_little_endian_vectors(self):
        data = b"image"
        digest = base64.b64encode(hashlib.sha256(data).digest()).decode()
        large = struct.pack("<f", 1.) + bytes(4092)
        for profile, good, wrong in ((GEMMA, VECTOR, large),):
            lease = dict(profile=profile, lease="current")

            def call(op, fields):
                self.assertEqual(fields["profile"], profile)
                if op == "jobs.input":
                    return dict(state="ok", size=len(data), encoding="binary-v1", data=data,
                                digest=digest, extension="jpg")
                messages.append((op, fields))
                return dict(state="accepted" if op == "jobs.submit" else "failed")

            def send(vector):
                return worker.process(SimpleNamespace(call=call), lambda _: vector, dict(lease, frame=digest),
                                      lambda: False, profile=profile)

            messages = []
            self.assertEqual(send(good), "accepted")
            self.assertEqual(messages, [("jobs.submit", dict(lease, vector=base64.b64encode(good).decode()))])
            messages.clear()
            self.assertEqual(send(None), "failed")
            self.assertEqual(messages, [("jobs.fail", dict(lease, reason="decode"))])
            for invalid in (wrong, bytes(len(good)), struct.pack("<f", float("nan")) + good[4:]):
                messages.clear()
                with self.assertRaises(worker.EncoderStopped):
                    send(invalid)
                self.assertEqual(messages, [("jobs.fail", dict(lease, reason="encode"))])
