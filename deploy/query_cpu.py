"""Offline CPU-only text and temporary image encoding over a private, local Unix socket."""
import argparse
import os
from pathlib import Path
import socket
import struct
import sys

REVISION = "787800c8"
PROFILE = f"semantic/Siglip2-{REVISION}-sRGB2560-v1"
DIMENSIONS = 1024
VECTOR = struct.Struct(f"<{DIMENSIONS}f")
GEMMA_PROFILE = "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1"
VECTORS = {PROFILE: VECTOR, GEMMA_PROFILE: struct.Struct("<768f")}
# google/siglip2-large-patch16-256 @ 787800c8990e6f058423089178e718139608408c.
# The NAS and Web containers never import the inference runtime.
FILES = {
    "model.safetensors": "fa34f822f016dbb167d8d0e3a8af99b5e199aa28573360d4295252b9ec418e2a",
    "tokenizer.json": "cb9140fae3ac5122c972d37adf83e1248471a38147ad76f8215c8872c6fd8322",
    "config.json": "172e39dbf0143b8fe22d2f08921730eb8c397967e58cb37d133161e28aa34104",
    "special_tokens_map.json": "baec30ea10906f16adb8c18af7a34023002c1746542612b8b41c9f09e1351351",
    "tokenizer_config.json": "14afe629fe4959b9e0d51e1852b8d9f7ad074f90a1a7125a4fcdd17f06e78fc8",
    "preprocessor_config.json": "d14ba2ee3fd816f3de8abaddc31953565128eaf37c73ad4bed32101a98465aff",
}
IMAGE_SIZE = 256
PIXELS = IMAGE_SIZE * IMAGE_SIZE * 3
SOCKET = os.getenv("LUMA_ENCODER", "/encoder/query.sock")
GEMMA_SOCKET = os.getenv("LUMA_GEMMA_ENCODER", "/encoder/gemma.sock")


def socket_path(profile):
    return {PROFILE: SOCKET, GEMMA_PROFILE: GEMMA_SOCKET}[profile]


def serve(model, profile=PROFILE):
    os.environ.update(HF_HUB_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1", TOKENIZERS_PARALLELISM="false")
    root = Path(__file__).resolve().parents[1]
    path = socket_path(profile)
    if profile == GEMMA_PROFILE:
        if Path(path).resolve() == Path(SOCKET).resolve():
            raise SystemExit("EmbeddingGemma 2 requires a separate local socket")
        sys.path.insert(0, str(root / "Semantic"))
        try:
            from embedding_gemma import Encoder, verify
            verify(model)
            from PIL import Image
            import torch
            engine = Encoder(model, device="cpu")
        except (ImportError, OSError, ValueError, RuntimeError):
            raise SystemExit("EmbeddingGemma 2 不可用，请检查固定版本的本地权重与依赖。") from None
    else:
        sys.path.insert(0, str(root / "Benchmarks/Search"))
        from semantic import verify
        verify(model, FILES)
        from vectors import Encoder, Image, torch
        torch.set_num_threads(2)
        engine = Encoder(model, device="cpu")
    os.umask(0o177)
    Path(path).unlink(missing_ok=True)
    with socket.socket(socket.AF_UNIX) as server, torch.inference_mode():
        server.bind(path)
        server.listen(4)
        while True:
            with server.accept()[0] as client:
                client.settimeout(4)
                try:
                    with client.makefile("rb") as stream:
                        size, = struct.unpack(">I", stream.read(4))
                        if size != PIXELS and not 0 < size <= 4096:
                            continue
                        query = stream.read(size)
                        if len(query) != size:
                            continue
                        if size == PIXELS:
                            with Image.frombytes("RGB", (IMAGE_SIZE, IMAGE_SIZE), query) as image:
                                vector = engine.images([image])[0]
                        elif query.decode().strip():
                            vector = engine.text(query.decode())
                        else:
                            continue
                        if vector.shape != (VECTORS[profile].size // 4,):
                            continue
                        client.sendall(profile.encode() + b"\n" + vector.astype("<f4").tobytes())
                except (OSError, ValueError, RuntimeError, struct.error):
                    continue
                finally:
                    query = vector = None


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", type=Path)
    parser.add_argument("--gemma", action="store_true")
    args = parser.parse_args()
    serve(args.model, GEMMA_PROFILE if args.gemma else PROFILE)
