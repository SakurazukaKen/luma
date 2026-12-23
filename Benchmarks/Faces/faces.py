"""Offline M0 face benchmark. Only isolated #27 copies may be supplied."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import resource
import sys
import time

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parent), str(HERE.parents[1] / 'Semantic')]
import baseline
from grading import score
from detector import PROTOCOL, detect, digest, load
from mac_worker import decode


def prepare(manifest, models, output):
    root = manifest.resolve(strict=True).parent
    rows = baseline.read(manifest)
    baseline.validate(rows)
    for row in rows:
        if row['authorization'] not in ('owner-local-only', 'synthetic-v1'):
            raise ValueError('Expected authorized copy')
        photo = root / row['path']
        if (photo.suffix.lower() not in ('.jpg', '.jpeg') or not photo.is_file()
                or photo.resolve(strict=True) != photo):
            raise ValueError('Expected local JPEG copy without links')

    output.mkdir(mode=0o700)
    extract(root, rows, models, output)


def extract(root, rows, models, output):
    start = time.monotonic()
    detector, encoder = load(models)
    import cv2
    import numpy as np
    import onnxruntime as ort
    import PIL
    timings = dict(load=time.monotonic() - start, readHash=0., decode=0., inference=0., write=0.)
    baseline.write(output / 'protocol.json', PROTOCOL)
    baseline.write(output / 'rows.json', rows)
    errors, observations, review = {}, {}, {}
    for row in rows:
        path = row['path']
        review[path] = dict(reviewed=False, detected=[], missed=[])
        observations[path] = []
        try:
            tick = time.monotonic()
            data = (root / path).read_bytes()
            valid = hashlib.sha256(data).hexdigest() == row['sha256']
            timings['readHash'] += time.monotonic() - tick
            if not valid:
                errors[path] = 'digestMismatch'
                continue
            tick = time.monotonic()
            if not data.startswith(b'\xff\xd8\xff'):
                raise ValueError('Expected JPEG bytes')
            rgb, _ = decode(data, pose=True, camera=False)
            image = np.ascontiguousarray(np.asarray(rgb)[:, :, ::-1])
            timings['decode'] += time.monotonic() - tick
            tick = time.monotonic()
            detections = [dict(box=face['box'], vector=face['vector'])
                          for face in detect(image, detector, encoder)]
            timings['inference'] += time.monotonic() - tick
            observations[path] = detections
            review[path]['detected'] = [dict(box=d['box'], label=None) for d in detections]
        except Exception as error:
            # Keep the failed row for blind review, without recording photo contents or ORT traces.
            errors[path] = type(error).__name__

    tick = time.monotonic()
    baseline.write(output / 'features.json', observations)
    snapshot = {name: digest(output / name) for name in ('rows.json', 'protocol.json', 'features.json')}
    baseline.write(output / 'review.json', dict(snapshot=snapshot, splitVerified=False, photos=review))
    timings['write'] = time.monotonic() - tick
    trial = dict(snapshot=snapshot, errors=errors, os=platform.platform(), device=platform.machine(),
                 backend=detector.get_providers()[0], opencv=cv2.__version__, numpy=np.__version__,
                 onnxruntime=ort.__version__, pillow=PIL.__version__,
                 licenses={'SCRFD-10GF': 'non-commercial research only',
                           'LVFace-B Glint360K': 'non-commercial research only'},
                 preprocessing='EXIF upright sRGB <=2560, SCRFD 960x960, 5-point 112x112, LVFace L2',
                 seconds=timings, peakRSSBytes=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss,
                 featureBytes=(output / 'features.json').stat().st_size)
    for split in ('tune', 'blind'):
        groups = [r for r in rows if r['split'] == split]
        ok = [r for r in groups if r['path'] not in errors]
        counts = [len(observations[r['path']]) for r in ok]
        trial[split] = dict(groups=len(groups), completed=len(ok), detections=sum(counts),
                            noDetection=counts.count(0), multiple=sum(c > 1 for c in counts),
                            sessions=len({r['session'] for r in ok}))
    baseline.write(output / 'trial.json', trial)


def report(run, source):
    trial = baseline.read(run / 'trial.json')
    before = digest(source)
    review = baseline.read(source)
    snapshot = {name: digest(run / name) for name in ('rows.json', 'protocol.json', 'features.json')}
    if (snapshot != review['snapshot'] or snapshot != trial['snapshot']
            or baseline.read(run / 'protocol.json') != PROTOCOL):
        raise ValueError('Changed protocol, manifest or detections')
    rows = baseline.read(run / 'rows.json')
    baseline.validate(rows)
    result = score(rows, baseline.read(run / 'features.json'), review, PROTOCOL)
    if before != digest(source):
        raise ValueError('Review file changed while grading')
    if trial['errors']:
        result['blocked'].append('extraction errors')
        result['passed'] = False
    return dict(result, trial=trial, protocol=PROTOCOL, reviewSHA256=before)


if __name__ == '__main__':
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__)
    sub = cli.add_subparsers(dest='action', required=True)
    run = sub.add_parser('prepare')
    for key in ('manifest', 'models', 'output'):
        run.add_argument(key, type=Path)
    grade = sub.add_parser('report')
    grade.add_argument('run', type=Path)
    grade.add_argument('review', type=Path)
    args = cli.parse_args()
    if args.action == 'prepare':
        prepare(args.manifest, args.models, args.output)
    else:
        result = report(args.run, args.review)
        print(json.dumps(result, ensure_ascii=False, indent=2))
        sys.exit(0 if result['passed'] else 1)
