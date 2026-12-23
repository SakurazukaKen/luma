"""Shared offline encoder. Use a trusted runtime and verified weights."""
import io
import struct
import sys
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


GEMMA_560 = "EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1"


def missing_packages(device, packages=None):
    """Check installed distributions without importing a model runtime."""
    missing = []
    if packages is None:
        from embedding_gemma import PACKAGES
        packages = PACKAGES
    for package, expected in packages.items():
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


def load(folder, device=None, *, profile=GEMMA_560):
    if profile != GEMMA_560:
        raise ValueError("Unsupported semantic profile")
    import embedding_gemma
    embedding_gemma.verify(folder)
    if missing := missing_packages(device, embedding_gemma.PACKAGES):
        raise ValueError("需要 " + " ".join(missing))
    return embedding_gemma.Encoder(folder, device)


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
