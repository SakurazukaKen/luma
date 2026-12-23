"""Pinned offline image and text retrieval. CUDA is Windows worker opt-in only."""
import hashlib
import os
import re

PACKAGES = {
    "torch": "2.11.0", "torchvision": "0.26.0", "transformers": "5.27.1",
    "tokenizers": "0.23.3", "safetensors": "0.8.0", "numpy": "2.3.5", "pillow": "13.0.0",
}


# google/embeddinggemma-2 @ f9972ac22e696a105c482202646979e33e4b5a1e (Apache-2.0).
# Never take checkpoint hashes, tokenizer settings or model code from a user-supplied manifest.
FILES = {
    "model.safetensors": "197a32965d4b1105faf060417baa899e193fb73cd401f42ec9295234d5553d79",
    "1_Pooling/config.json": "8759bdf7c77efc7df7723f64856a593c8943b71ee38baf2a88771fbaf78438f9",
    "2_Normalize/config.json": "cdb09dfca347a56aa2d691744e38d5ad3c7cbc2834e7181272b9a15328b82524",
    "chat_template.jinja": "4b852efc0b9960283e735363331e6f325b33bc74bdbaa076f595bc4e9b94d85e",
    "config_sentence_transformers.json": "031e56a498d33c349ab489a21885bcfe25b4fcba841149dc99e1e90d4a7c28f5",
    "config.json": "b8f1e9931b57fbc054acdb445c41765d55b0074c58d145fa82839941ad1b5bb3",
    "modules.json": "3d02572a0455b832de67fb8e63a54981bc7e8b46e337c95e917bd8122a533bfd",
    "preprocessor_config.json": "ea2ae257e901064abdd98dceb19f2b0da06af600bed15e0f99f5c85c37ee9d78",
    "processor_config.json": "168f6a08522f3ce5dea596d94d003af2fd691742d4f41fe1f9d8cce76bfbf69c",
    "README.md": "2c058c304c68221f1de80979594036eff3972b2bce686bb7b0f43621a6b0b011",
    "sentence_bert_config.json": "b1bcd9f2dce3ae863b359e87d0710b5dbc3314a59ecb4e2f97c7778fc8e4b228",
    "tokenizer_config.json": "17bd5d6e9364ca49a534e1502076593317c298d4a663623091ed45388f004874",
    "tokenizer.json": "4d777ef5bdc1aa36227abdfb77c3e49e7b9c892d16e1b6bda41c393504828be4",
    "tokenizer.model": "e594c8a90eb08d8bda498ff4747977dc827ae0c3c56b5c0d41a605a22d02ef03",
}


def verify(folder):
    if folder.is_symlink() or not folder.is_dir():
        raise ValueError("请选择本机模型目录")
    allowed = set(FILES) | {"1_Pooling", "2_Normalize"}
    for name, expected in FILES.items():
        path = folder / name
        if path.parent.is_symlink() or path.is_symlink() or not path.is_file():
            raise ValueError(f"Expected a local file: {name}")
        digest = hashlib.sha256()
        with path.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(block)
        if digest.hexdigest() != expected:
            raise ValueError(f"SHA-256 mismatch: {name}")
    if {path.relative_to(folder).as_posix() for path in folder.rglob("*")} != allowed:
        raise ValueError("Unexpected model directory contents")


def search_text(query):
    """Prefix one short Chinese attribute. Keep compounds and descriptions intact."""
    term = query.strip()
    # Separate attributes may be typed together without an explicit delimiter.
    if (re.fullmatch(r"[\u3400-\u9fff]{1,4}", term)
            and not re.search(r".(?:发|髮|裙|衫|裤|帽|衣(?!裙)|服(?!装)).|[的在穿和与]", term)):
        return "task: search result | query: " + term
    return query


class Encoder:
    def __init__(self, folder, device=None):
        os.environ.update(HF_HUB_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1", HF_HUB_DISABLE_IMPLICIT_TOKEN="1",
                          TOKENIZERS_PARALLELISM="false", HF_HUB_DISABLE_PROGRESS_BARS="1")
        import torch
        from transformers import AutoConfig, AutoModel, AutoProcessor
        torch.set_num_threads(2)
        self.device = device or ("mps" if torch.backends.mps.is_available() else "cpu")
        if self.device not in ("cpu", "mps", "cuda"):
            raise ValueError("EmbeddingGemma 2 设备不受支持")
        if self.device == "cuda" and not torch.cuda.is_available():
            raise ValueError("EmbeddingGemma 2 CUDA unavailable")
        local = dict(local_files_only=True, trust_remote_code=False)
        config = AutoConfig.from_pretrained(folder, **local)
        if config.model_type != "embedding_gemma2" or config.text_config.embedding_dim != 768:
            raise ValueError("EmbeddingGemma 2 模型版本不符")
        config.audio_config = None
        self.processor = AutoProcessor.from_pretrained(folder, **local)
        model, info = AutoModel.from_pretrained(folder, config=config, use_safetensors=True,
                                                dtype=torch.float32, output_loading_info=True, **local)
        if (any(info.get(key) for key in ("missing_keys", "mismatched_keys", "error_msgs"))
                or any("audio" not in k for k in info.get("unexpected_keys", ()))
                or model.vision_tower is None or model.audio_tower is not None):
            raise ValueError("EmbeddingGemma 2 图文权重不完整")
        self.model = model.eval().to(self.device)

    def _embed(self, inputs, count):
        import torch
        import numpy as np
        with torch.inference_mode():
            inputs = inputs.to(self.device)
            hidden = self.model(**inputs).last_hidden_state.float()
            mask = inputs["attention_mask"].unsqueeze(-1).float()
            pooled = (hidden * mask).sum(dim=1) / mask.sum(dim=1).clamp_min(1)
            vectors = torch.nn.functional.normalize(pooled, dim=1).cpu().numpy()
        if (vectors.shape != (count, 768) or not np.isfinite(vectors).all()
                or not np.allclose(np.linalg.norm(vectors, axis=1), 1, atol=1e-5)):
            raise ValueError("EmbeddingGemma 2 返回无效向量")
        return vectors

    def images(self, images):
        # A flat list would pool the entire batch into one joint embedding.
        inputs = self.processor(images=[[image] for image in images], images_kwargs={"max_soft_tokens": 560},
                                padding=True, return_tensors="pt")
        return self._embed(inputs, len(images))

    def text(self, query):
        inputs = self.processor(text=[search_text(query)], return_tensors="pt", padding=True, truncation=False)
        return self._embed(inputs, 1)[0]
