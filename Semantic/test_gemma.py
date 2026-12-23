"""Mac model checks using the local checkpoint only. No gallery access or downloads."""
import hashlib
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import encoder
import embedding_gemma


class PromptTests(unittest.TestCase):
    def test_only_regular_files_with_pinned_contents_are_accepted(self):
        names = tuple(embedding_gemma.FILES)
        hashes = {name: hashlib.sha256(name.encode()).hexdigest() for name in names}
        with tempfile.TemporaryDirectory() as temp, patch.object(embedding_gemma, "FILES", hashes):
            root = Path(temp) / "model"
            for name in names:
                path = root / name
                path.parent.mkdir(exist_ok=True, parents=True)
                path.write_bytes(name.encode())
            embedding_gemma.verify(root)
            unexpected = root / "1_Pooling" / "other.py"
            unexpected.touch()
            with self.assertRaisesRegex(ValueError, "Unexpected"):
                embedding_gemma.verify(root)
            unexpected.unlink()
            config = root / "1_Pooling" / "config.json"
            config.rename(Path(temp) / "config")
            config.symlink_to(Path(temp) / "config")
            with self.assertRaisesRegex(ValueError, "local file"):
                embedding_gemma.verify(root)

    def test_mac_short_chinese_attribute_only_gets_the_search_instruction(self):
        for query in ("金发", "黑白裙", "花丛", "红色上衣", "黑白服装", "连衣裙"):
            with self.subTest(query=query):
                self.assertEqual(embedding_gemma.search_text(query), "task: search result | query: " + query)
        for query in ("金发、黑白裙、花丛", "花丛 金发", "金发白裙", "白裙花丛", "穿着红色上衣的人", "a blue car"):
            with self.subTest(query=query):
                self.assertEqual(embedding_gemma.search_text(query), query)


@unittest.skipUnless(os.getenv("LUMA_GEMMA560_TEST"), "provide a trusted Gemma runtime")
class LocalGemmaTests(unittest.TestCase):
    def test_real_text_and_image_share_the_768_dimension_profile(self):
        import numpy as np
        from PIL import Image
        model = encoder.load(Path(os.environ["LUMA_GEMMA560_TEST"]) / "model", "cpu",
                             profile="EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1")
        with patch.object(model, "_embed", wraps=model._embed) as embed:
            images = model.images([Image.new("RGB", (480, 720), color) for color in ("red", "blue")])
        # The stock processor defaults to 280. Verify the *actual* image positions, not just the requested budget.
        inputs = embed.call_args.args[0]
        counts = (inputs["input_ids"] == model.model.config.image_token_id).sum(dim=1).tolist()
        self.assertEqual(len(counts), 2)
        self.assertTrue(all(280 < n <= 560 for n in counts), counts)
        self.assertEqual(images.shape, (2, 768))
        queries = np.stack([model.text("红色"), model.text("一整张纯蓝色的图片")])
        for vectors in (queries, images):
            self.assertEqual(vectors.dtype, np.dtype("<f4"))
            np.testing.assert_allclose(np.linalg.norm(vectors, axis=1), 1, atol=1e-5)
        self.assertEqual(np.argmax(queries @ images.T, axis=1).tolist(), [0, 1])


if __name__ == "__main__":
    unittest.main()
