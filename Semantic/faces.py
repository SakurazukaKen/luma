"""Extract face candidates from upright, approved images on the private Mac pipe."""
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Benchmarks/Faces"))
import detector
sys.path.insert(0, str(Path(__file__).resolve().parent))
from encoder import greeting, missing_packages, read_request, reply


def read_image(stream):
    message = read_request(stream)
    if message is None:
        return None
    import numpy as np
    kind, dimensions, payload = message
    data = np.frombuffer(payload, np.uint8)
    if kind == b"B":
        width, height = dimensions
        return data.reshape(height, width, 3)
    import cv2
    image = cv2.imdecode(data, cv2.IMREAD_COLOR | cv2.IMREAD_IGNORE_ORIENTATION)
    if image is None:
        raise ValueError("Invalid PNG")
    return image


def serve():
    try:
        if sys.version_info[:2] != (3, 11):
            raise ValueError("需要 Python 3.11")
        packages = {"numpy": "1.26.4", "opencv-python-headless": "4.11.0.86",
                    "onnxruntime": "1.22.1", "pillow": "13.0.0"}
        if missing := missing_packages("mac", packages):
            raise ValueError("需要 " + " ".join(missing))
        engine = detector.load(Path(sys.argv[1]), backend="mac")
    except Exception as error:
        reply(str(error)[:500].encode())
        return
    reply(greeting(sys.argv))
    while (image := read_image(sys.stdin.buffer)) is not None:
        faces = detector.detect_normalized(image, *engine)
        del image
        reply(json.dumps(faces, allow_nan=False).encode())
        del faces


if __name__ == "__main__":
    serve()
