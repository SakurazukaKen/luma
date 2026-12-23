"""Local Cos blind trial on authorized #27 copies."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import resource
import sys
import time

from grading import WORKS, required, partition, score

BENCH = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BENCH))
sys.path.append(str(BENCH / 'Search'))
import baseline
import semantic

PROTOCOL = dict(version=1, model=semantic.MODEL, revision=semantic.REVISION,
                license='Apache-2.0', files=semantic.FILES, minCosine=.45, minGap=.02, high=.65)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def inventory(manifest, art):
    rows = baseline.read(manifest)
    baseline.validate(rows)
    illustrations = baseline.read(art) if art else []
    if not isinstance(illustrations, list):
        raise ValueError('Expected artwork array')
    for row in rows:
        if row['authorization'] not in ('owner-local-only', 'synthetic-v1'):
            raise ValueError('Unauthorized photo')
    for item in illustrations:
        required(item, 'work', 'role', 'source', 'license')
        if item['costume'] is not None:
            required(item, 'costume')
        if item.get('localAIAllowed') is not True:
            raise ValueError('Missing artwork permission')
    seen = set()
    for source, items in ((manifest, rows), (art, illustrations)):
        for item in items:
            path = source.parent / item['path']
            if (Path(item['path']).is_absolute() or '..' in Path(item['path']).parts
                    or path.suffix.lower() not in ('.jpg', '.jpeg') or not path.is_file()
                    or path.resolve(strict=True) != path):
                raise ValueError('Expected isolated JPEG without links')
            if item['sha256'] in seen or digest(path) != item['sha256']:
                raise ValueError('Duplicate or changed sample')
            seen.add(item['sha256'])
    return rows, illustrations


def prepare(manifest, run, art=None, probe=None):
    start = time.monotonic()
    manifest = manifest.resolve(strict=True)
    art = art.resolve(strict=True) if art else None
    rows, illustrations = inventory(manifest, art)
    trial = dict(protocol=PROTOCOL, manifest=str(manifest), manifestHash=digest(manifest),
                 art=str(art) if art else None, artHash=digest(art) if art else None,
                 artwork=illustrations)
    trial['inventorySeconds'] = time.monotonic() - start
    for split in ('tune', 'blind'):
        subset = [r for r in rows if r['split'] == split]
        trial[split] = dict(groups=len(subset), sessions=len({r['session'] for r in subset}))
    run.mkdir(mode=0o700)
    if probe:
        samples = {}
        for row in rows:
            samples.setdefault(row['session'], dict(row, kind='photo', index=0, box=[0, 0, 1, 1]))
        _, trial['probe'] = encode(probe, manifest, rows, None, list(samples.values()))
    baseline.write(run / 'trial.json', trial)
    photos = {r['path']: dict(reviewed=False, subjects=[]) for r in rows}
    baseline.write(run / 'review.json', dict(snapshot=digest(run / 'trial.json'),
                                            splitVerified=False, sampleVerified=False,
                                            heldOutRoles=[], photos=photos))


def report(run, form, model):
    before = digest(form)
    trial = baseline.read(run / 'trial.json')
    review = baseline.read(form)
    if trial['protocol'] != PROTOCOL or review['snapshot'] != digest(run / 'trial.json'):
        raise ValueError('Changed trial')
    manifest = Path(trial['manifest'])
    if digest(manifest) != trial['manifestHash']:
        raise ValueError('Changed manifest')
    art = Path(trial['art']) if trial['art'] else None
    if art and digest(art) != trial['artHash']:
        raise ValueError('Changed artwork catalog')
    rows, illustrations = inventory(manifest, art)
    photos = review['photos']
    if set(photos) != {r['path'] for r in rows}:
        raise ValueError('Missing or extra review photos')
    n = sum(p['reviewed'] is True for p in photos.values())
    result = dict(passed=False, trial=trial, metrics=None, reviewed=[n, len(rows)],
                  missingWorks=list(WORKS), reviewSHA256=before,
                  aliasPending={'蓝色星源': '蓝色星原：旅谣'})
    if n != len(rows) or review['splitVerified'] is not True:
        return dict(result, blocked=['incomplete review or split verification'])

    gallery, queries = partition(rows, illustrations, review)
    if not gallery or not queries:
        return dict(result, blocked=['missing gallery or blind subjects'])
    features, extraction = encode(model, manifest, rows, art, gallery + queries)
    start = time.monotonic()
    scores = features[len(gallery):] @ features[:len(gallery)].T
    result.update(score(gallery, queries, scores, PROTOCOL))
    result.update(extraction=extraction, gradingSeconds=time.monotonic()-start)
    if digest(form) != before:
        raise ValueError('Manual labels changed')
    blocked = [k for k, m in result['metrics'].items() if
               not m['counts'][1] or (m['targetPercent'] and not m['passed'])]
    if result['missingWorks']:
        blocked.append('missing works')
    blocked.extend('missing slice: ' + k for k, m in result['slices'].items()
                   if not m['work']['counts'][1])
    if extraction['errors']:
        blocked.append('incomplete extraction')
    if review.get('sampleVerified') is not True:
        blocked.append('sample adequacy unverified')
    if (len(rows) < 10000 or any(r['authorization'] != 'owner-local-only' for r in rows)
            or any(item['license'] == 'synthetic-v1' for item in illustrations)):
        blocked.append('pilot or synthetic')
    return dict(result, blocked=blocked, passed=not blocked)


def encode(model, manifest, rows, art, samples):
    start = time.monotonic()
    semantic.verify(model)
    os.environ.update(HF_HUB_OFFLINE='1', HF_HUB_DISABLE_TELEMETRY='1')
    import vectors
    import numpy as np
    import torch
    torch.set_num_threads(1)
    encoder = vectors.Encoder(model.resolve())
    timings = dict(load=time.monotonic()-start, readHashDecodeCrop=0., inference=0.)
    copies = {r['path']: r for r in rows}
    features = np.zeros((len(samples), 768), dtype=np.float32)
    errors = []
    with torch.inference_mode():
        for offset in range(0, len(samples), 4):
            tick = time.monotonic()
            images = {}
            for i, sample in enumerate(samples[offset:offset+4], offset):
                path = sample['path']
                if sample['kind'] == 'photo':
                    source, record = manifest, copies[path]
                else:
                    source, record = art, sample
                try:
                    image = vectors.decode(dict(path=source.parent / path, sha256=record['sha256']))
                    x, y, w, h = sample['box']
                    crop = image.crop((x*image.width, y*image.height,
                                       (x+w)*image.width, (y+h)*image.height))
                    if min(crop.size) == 0:
                        raise ValueError('Empty crop')
                    images[i] = crop
                except (ValueError, OSError) as error:
                    errors.append(dict(path=path, kind=sample['kind'], index=sample['index'],
                                       reason=str(error)))
            timings['readHashDecodeCrop'] += time.monotonic()-tick
            tick = time.monotonic()
            if images:
                features[list(images)] = encoder.images(list(images.values()))
            timings['inference'] += time.monotonic()-tick
    return features, dict(errors=errors, seconds=timings, coverage=[len(samples)-len(errors), len(samples)],
                          backend=encoder.device, platform=platform.platform(), device=platform.machine(),
                          torch=torch.__version__, transformers=vectors.transformers.__version__,
                          pillow=vectors.PIL.__version__, numpy=np.__version__,
                          preprocessing='JPEG draft 448, EXIF transpose, RGB, crop, SigLIP 224 bilinear, L2 f32',
                          featureBytes=features.nbytes, peakVRAMBytes=None,
                          peakRSSBytes=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss)


if __name__ == '__main__':
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__)
    sub = cli.add_subparsers(dest='action', required=True)
    setup = sub.add_parser('prepare')
    setup.add_argument('manifest', type=Path)
    setup.add_argument('run', type=Path)
    setup.add_argument('--art', type=Path)
    setup.add_argument('--probe', type=Path, metavar='MODEL')
    grade = sub.add_parser('report')
    grade.add_argument('run', type=Path)
    grade.add_argument('review', type=Path)
    grade.add_argument('model', type=Path)
    args = cli.parse_args()
    if args.action == 'prepare':
        prepare(args.manifest, args.run, args.art, args.probe)
    else:
        result = report(args.run, args.review, args.model)
        print(json.dumps(result, ensure_ascii=False, indent=2))
        sys.exit(0 if result['passed'] else 1)
