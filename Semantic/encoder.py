"""Shared offline encoder. Use a trusted runtime and verified weights."""
import io
import struct
import sys
from functools import cache
from importlib.metadata import PackageNotFoundError, version
from pathlib import Path

# -I excludes the user's site and cwd. Import only bundled code here.
sys.path.insert(0, str(Path(__file__).resolve().parent))


def reply(payload):
    sys.stdout.buffer.write(struct.pack(">I", len(payload)) + payload)
    sys.stdout.buffer.flush()


def greeting(argv):
    return b"ready:BGR24" if argv[-1] == "--bgr24" else b"ready"


def read_request(stream, *, text=False):
    """One bounded request from the private, buffered pipe. EOF is only valid between frames."""
    def take(count):
        data = stream.read(count)
        if len(data) != count:
            raise ValueError("Truncated request")
        return data

    header = stream.read(5)
    if not header:
        return None
    if len(header) != 5:
        raise ValueError("Truncated header")
    kind, size = struct.unpack(">cI", header)
    if text and kind == b"T" and 0 < size <= 4096:
        return kind, None, take(size)
    if not 4 < size <= 32 << 20 or kind not in (b"B", b"I"):
        raise ValueError("Invalid request")
    if kind == b"B":  # Big-endian width, height, then top-down packed BGR24.
        width, height = struct.unpack(">HH", take(4))
        if size != 4 + width * height * 3:
            raise ValueError("Invalid pixel count")
    else:
        data = take(size)
        if (len(data) < 45 or not data.startswith(b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR")
                or not data.endswith(b"\0\0\0\0IEND\xaeB\x60\x82")):
            raise ValueError("Invalid PNG")
        width, height = struct.unpack_from(">II", data, 16)
    if not (1 <= width <= 2560 and 1 <= height <= 2560):
        raise ValueError("Invalid dimensions")
    return kind, (width, height), take(size - 4) if kind == b"B" else data


def read_input(stream):
    message = read_request(stream, text=True)
    if message is None:
        return None
    kind, dimensions, payload = message
    if kind == b"T":
        return payload.decode()
    from PIL import Image
    if kind == b"B":
        return Image.frombytes("RGB", dimensions, payload, "raw", "BGR")
    with Image.open(io.BytesIO(payload), formats=["PNG"]) as image:
        return image.convert("RGB")


# Only bundled recipes can select a checkpoint. Default NAS and CUDA use LARGE_256.
# Older local experiments may still request their pinned Base models.
BASE = "Siglip2-75de2d55-sRGB2560-v1"
LARGE_256 = "Siglip2-787800c8-sRGB2560-v1"
GEMMA_560 = "EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1"


@cache
def _siglip():
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Benchmarks/Search"))
    import semantic
    return semantic, {
        BASE: semantic.FILES,
        # google/siglip2-base-patch16-256 @ 3f9f96cb90da5dbc758b01813f2f6f1aee24c1ab
        # Apache-2.0. Same tokenizer, distinct vision tower and image processor.
        "Siglip2-3f9f96cb-sRGB2560-v1": {
            **semantic.FILES,
            "model.safetensors": "6125cacc01fa93bdc98a0c5101cefcd69b2ed1f8ab4f38d86f4ad5984f5dc863",
            "config.json": "7b5aedcb8893e31376e129c1ffd7a5392f1a806dbc793ce53eda220c2ec59edf",
            "preprocessor_config.json": "d14ba2ee3fd816f3de8abaddc31953565128eaf37c73ad4bed32101a98465aff",
        },
        # google/siglip2-large-patch16-256 @ 787800c8990e6f058423089178e718139608408c
        # Apache-2.0. Shares the Base 256 processor and the Base tokenizer.
        LARGE_256: {
            **semantic.FILES,
            "model.safetensors": "fa34f822f016dbb167d8d0e3a8af99b5e199aa28573360d4295252b9ec418e2a",
            "config.json": "172e39dbf0143b8fe22d2f08921730eb8c397967e58cb37d133161e28aa34104",
            "preprocessor_config.json": "d14ba2ee3fd816f3de8abaddc31953565128eaf37c73ad4bed32101a98465aff",
        },
    }


def __getattr__(name):
    # Keep the existing worker preflight API without importing SigLIP for
    # Gemma or the face pipe. Preflight and load share the same hash table.
    if name == "MODELS":
        return _siglip()[1]
    if name == "semantic":
        return _siglip()[0]
    raise AttributeError(name)


def missing_packages(device, packages=None):
    """Check installed distributions without importing a model runtime."""
    missing = []
    required = packages or {
        "torch": "2.11.0", "transformers": "4.57.6", "tokenizers": "0.22.2",
        "safetensors": "0.8.0", "numpy": "2.3.5", "pillow": "13.0.0",
        "usearch": "2.26.6", "sentencepiece": "0.2.3",
    }
    for package, expected in required.items():
        if package == "usearch" and device in ("cuda", "cpu"):
            continue  # A remote worker only encodes. It never builds a search index.
        try:
            installed = version(package)
        except PackageNotFoundError:
            installed = ""
        if package == "torch" and device in ("cuda", "cpu"):
            installed = installed.split("+", 1)[0]  # CUDA/CPU wheel build identifier
        if package == "torchvision" and device in ("cuda", "cpu"):
            installed = installed.removesuffix("+cu128" if device == "cuda" else "+cpu")
        if installed != expected:
            missing.append(f"{package}=={expected}")
    return missing


def load(folder, device=None, *, profile=BASE):
    if profile == GEMMA_560:
        import embedding_gemma
        embedding_gemma.verify(folder)
        if missing := missing_packages(device, embedding_gemma.PACKAGES):
            raise ValueError("需要 " + " ".join(missing))
        return embedding_gemma.Encoder(folder, device)
    semantic, models = _siglip()
    semantic.verify(folder, models[profile])
    if missing := missing_packages(device):
        raise ValueError("需要 " + " ".join(missing))
    from vectors import Encoder, torch
    if device == "cuda" and not torch.cuda.is_available():
        raise ValueError("CUDA unavailable")
    torch.set_num_threads(2)
    return Encoder(folder, device)


def serve():
    try:
        if sys.version_info[:2] != (3, 11):
            raise ValueError("需要 Python 3.11")
        encoder = load(Path(sys.argv[1]), profile=sys.argv[2])
        import torch
        from PIL import Image
        with torch.inference_mode():
            encoder.images([Image.new("RGB", (256, 256))])
    except Exception as error:
        reply(str(error)[:500].encode())
        return
    reply(greeting(sys.argv))
    with torch.inference_mode():
        while (item := read_input(sys.stdin.buffer)) is not None:
            vector = encoder.text(item) if isinstance(item, str) else encoder.images([item])[0]
            del item
            reply(vector.astype("<f4").tobytes())


if __name__ == "__main__":
    serve()
