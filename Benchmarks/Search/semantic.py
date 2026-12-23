"""Offline semantic trial. Optional dependencies are loaded only after model verification."""
import hashlib
from pathlib import Path

MODEL = 'google/siglip2-base-patch16-224'
REVISION = '75de2d55ec2d0b4efc50b3e9ad70dba96a7b2fa2'
FILES = {
    'model.safetensors': '612923381c76ec5a9bed335d1c48827e3f2e506ac31b044b63b2031fadee6a0b',
    'tokenizer.json': 'cb9140fae3ac5122c972d37adf83e1248471a38147ad76f8215c8872c6fd8322',
    'config.json': 'fe8b5fe6d5734360678fd71c11c21e1ea3364bd8598d34295d9206335973ffd7',
    'special_tokens_map.json': 'baec30ea10906f16adb8c18af7a34023002c1746542612b8b41c9f09e1351351',
    'tokenizer_config.json': '14afe629fe4959b9e0d51e1852b8d9f7ad074f90a1a7125a4fcdd17f06e78fc8',
    'preprocessor_config.json': '9b36b57ebaf20f09bf4c22100ccc21877ea6bfe5aead0c00c59f8af8ccefacfc',
}


def verify(folder: Path, files=FILES):
    for name, expected in files.items():
        path = folder / name
        if path.is_symlink() or not path.is_file():
            raise ValueError(f'Expected a local file: {name}')
        digest = hashlib.sha256()
        with path.open('rb') as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b''):
                digest.update(block)
        if digest.hexdigest() != expected:
            raise ValueError(f'SHA-256 mismatch: {name}')
    if {p.name for p in folder.iterdir()} - files.keys() - {'README.md'}:
        raise ValueError('Unexpected model directory contents')


def run(model, copies, subset, queries, held, output, rounds, eligible, digest):
    import os
    from time import perf_counter
    start = perf_counter()
    verify(model)
    os.environ.update(HF_HUB_OFFLINE='1', HF_HUB_DISABLE_TELEMETRY='1')
    import vectors
    return vectors.run(model.resolve(), copies, subset, queries, held, output, rounds,
                       eligible, digest, start)
