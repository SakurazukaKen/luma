import hashlib
import platform
import time
import argparse
import json
import plistlib
import re
import subprocess
import tempfile
import uuid
from pathlib import Path


def read(path):
    def unique_keys(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise ValueError(f'Duplicate key: {key}')
            result[key] = value
        return result

    return json.loads(path.read_text(encoding='utf-8'), object_pairs_hook=unique_keys)


def write(path, value):
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + '\n')


def run(count=1000, manifest=None):
    sources = []
    size = 256
    if manifest:
        manifest = manifest.resolve(strict=True)
        inputs = read(manifest)
        validate(inputs)
        count = len(inputs)
        trials = {row["sha256"]: i % 6 for i, row in enumerate(inputs)}
        for row in inputs:
            source = (manifest.parent / row['path']).resolve(strict=True)
            if (not source.is_relative_to(manifest.parent) or not source.is_file()
                    or source.suffix.lower() not in ('.jpg', '.jpeg')
                    or row['authorization'] not in ('owner-local-only', 'synthetic-v1')):
                raise ValueError('Expected an authorized local JPEG copy')
            sources.append(source)
        size += sum(p.stat().st_size for p in sources) * 11 // (10 * 1024 * 1024)
    if not 12 <= count <= 10000:
        raise ValueError("Expected 12 to 10000 photos")
    root = Path(tempfile.mkdtemp(prefix='luma-')).resolve()
    binary = Path(__file__).resolve().parents[1] / '.build/luma-bench'
    image = root / 'card.sparseimage'
    name = 'Luma-' + uuid.uuid4().hex[:12]
    subprocess.check_call(['hdiutil', 'create', '-size', f'{size}m', '-fs', 'HFS+', '-type',
                           'SPARSE', '-volname', name, str(image)])
    attached = subprocess.check_output(['hdiutil', 'attach', '-plist', '-nobrowse', str(image)])
    mount = next(e['mount-point'] for e in plistlib.loads(attached)['system-entities'] if 'mount-point' in e)

    stages = {}
    write(root / 'source.json', dict(volume=mount))

    def stage(action):
        start = time.monotonic()
        result = subprocess.run(['/usr/bin/time', '-l', str(binary), action, str(count), mount],
                                cwd=root, stderr=subprocess.PIPE, text=True)
        stages[action] = dict(seconds=time.monotonic() - start,
                              peakRSSBytes=next((int(line.split()[0]) for line in result.stderr.splitlines()
                                                 if 'maximum resident set size' in line), None))
        if result.returncode:
            write(root / 'failure.json', dict(stage=action, error=result.stderr, stages=stages))
            raise RuntimeError(f'{action} failed, see {root}/failure.json')

    try:
        if mount != '/Volumes/' + name:
            raise RuntimeError('Unexpected volume')
        if manifest:
            folder = Path(mount) / 'DCIM/260101'
            folder.mkdir(parents=True)
            for i, source in enumerate(sources):
                data = source.read_bytes()
                if hashlib.sha256(data).hexdigest() != inputs[i]['sha256']:
                    raise ValueError(f'Input changed at row {i}')
                with (folder / f'P{i}.JPG').open('xb') as target:
                    target.write(data)
        else:
            stage('generate')
        stage('import')
    finally:
        subprocess.check_call(['hdiutil', 'detach', mount])
    image.unlink()
    stage('rate')
    stage('offline')
    stage('cold')
    rows = []
    for i in range(count):
        path = f'mac/2026/2026-01-01/P{i}.JPG'
        if manifest:
            row = inputs[i]
            if hashlib.sha256((root / path).read_bytes()).hexdigest() != row['sha256']:
                raise ValueError(f'Imported copy differs at row {i}')
            rows.append(dict(row, path=path, sourcePath=row['path'], trialRating=trials[row["sha256"]]))
            continue
        rows.append(dict(path=path, rating=i % 6, group=f'P{i}', session=f'S{i // 6}',
                         burst=f'B{i // 3}', nearDuplicate=f'N{i // 3}',
                         split='blind' if i // 6 % 2 else 'tune',
                         authorization='synthetic-v1',
                         sha256=hashlib.sha256((root / path).read_bytes()).hexdigest()))
    validate(rows)
    write(root / 'manifest.json', rows)
    measurements = dict(device=subprocess.check_output(
        ['sysctl', '-n', 'machdep.cpu.brand_string'], text=True).strip(),
        os=platform.platform(), model=dict(name=None, version=None, license=None),
        preprocessing='local JPEG, Luma view' if manifest else 'synthetic-v1 64x64 JPEG, Luma view', peakVRAMBytes=None,
        stages=stages)
    results = {}
    for name in ('offline', 'cold'):
        observed = read(root / f'{name}.json')
        write(root / f'{name}-result.json', dict(measurements, client='mac', metric='rating', observed=observed))
        results[name] = evaluate(rows, observed)
    write(root / 'report.json', dict(measurements, results=results))
    return root


def valid_rating(stars):
    return type(stars) is int and 0 <= stars <= 5


def validate(rows):
    if not isinstance(rows, list):
        raise ValueError('Expected manifest array')
    partitions = {}
    groups = set()
    paths = set()
    for row in rows:
        for key in ('authorization', 'group', 'session', 'burst', 'nearDuplicate', 'sha256'):
            if not isinstance(row[key], str) or not row[key] or row[key] != row[key].strip():
                raise ValueError(f'Invalid {key}')
        if not re.fullmatch('[a-f0-9]{64}', row['sha256']):
            raise ValueError('Expected lowercase SHA-256 digest')
        if row['rating'] is not None and not valid_rating(row['rating']):
            raise ValueError('Invalid rating')
        if 'trialRating' in row and not valid_rating(row['trialRating']):
            raise ValueError('Invalid trialRating')
        path = Path(row['path'])
        if (path.is_absolute() or '..' in path.parts
                or '\\' in row['path'] or ':' in row['path'] or not path.parts
                or row['group'] in groups or path in paths):
            raise ValueError('Unauthorized, unsafe or duplicated group')
        paths.add(path)
        groups.add(row['group'])
        for key in ('session', 'burst', 'nearDuplicate', 'sha256'):
            value = row[key]
            if partitions.setdefault((key, value), row['split']) != row['split']:
                raise ValueError(f'Missing or shared {key}')
    if set(partitions.values()) != {'tune', 'blind'}:
        raise ValueError('Need separate tune and blind sets')


def evaluate(rows, observed, *, reviewed=False):
    expected = {row['path']: True if reviewed else row.get('trialRating', row['rating'])
                for row in rows}
    failures = {}
    covered = unknown = correct = 0
    for path, stars in expected.items():
        if path in observed:
            covered += 1
            if observed[path] is None:
                unknown += 1
            elif observed[path] == stars:
                correct += 1
                continue
        failures[path] = dict(expected=stars, actual=observed.get(path, 'missing'))
    for path in observed.keys() - expected.keys():
        failures[path] = dict(expected='absent', actual=observed[path])
    return dict(correct=[correct, len(rows)], coverage=[covered, len(rows)],
                unknown=[unknown, len(rows)], failures=failures,
                sessions=len({row['session'] for row in rows}))


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--count', type=int, default=1000)
    parser.add_argument('--manifest', type=Path)
    args = parser.parse_args()
    root = run(args.count, args.manifest)
    print(root)
    if any(result['failures'] for result in read(root / 'report.json')['results'].values()):
        raise SystemExit(1)
