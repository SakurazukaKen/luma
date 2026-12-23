"""Offline CPU-only text and temporary image encoding over a private, local Unix socket."""
import argparse
import os
from pathlib import Path
import socket
import struct
import sys

REVISION = "eg2_f9972ac2_560"
GEMMA_PROFILE = PROFILE = "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1"
DIMENSIONS = 768
VECTOR = struct.Struct(f"<{DIMENSIONS}f")
VECTORS = {PROFILE: VECTOR}
IMAGE_SIZE = 256
PIXELS = IMAGE_SIZE * IMAGE_SIZE * 3
GEMMA_SOCKET = os.getenv("LUMA_GEMMA_ENCODER", "/encoder/gemma.sock")


def consistent_metadata(data):
    # The protocol pins both checkpoint and recipe version in the profile.
    # Do not let a second field reinterpret a known profile.
    width = data.get("dimensions", DIMENSIONS)
    return "version" not in data and type(width) is int and width == DIMENSIONS


def socket_path(profile):
    return {GEMMA_PROFILE: GEMMA_SOCKET}[profile]


def serve(model, profile=PROFILE):
    os.environ.update(HF_HUB_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1", TOKENIZERS_PARALLELISM="false")
    root = Path(__file__).resolve().parents[1]
    path = socket_path(profile)
    sys.path.insert(0, str(root / "Semantic"))
    try:
        from embedding_gemma import Encoder, verify
        verify(model)
        from PIL import Image
        import torch
        engine = Encoder(model, device="cpu")
    except (ImportError, OSError, ValueError, RuntimeError):
        raise SystemExit("EmbeddingGemma 2 不可用，请检查固定版本的本地权重与依赖。") from None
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
    serve(args.model)
