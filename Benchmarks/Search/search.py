"""Offline retrieval trial against the disposable #27 manifest (macOS 14+)."""
import argparse
import hashlib
import json
import math
import platform
import resource
import sqlite3
import subprocess
import sys
import tempfile
from pathlib import Path
from time import perf_counter

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
import baseline
import grading


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def freeze(rows):
    queries = []
    for kind, mapping in baseline.read(HERE / 'chinese.json').items():
        for i, (text, terms) in enumerate(mapping.items()):
            queries.append(dict(id=f'{kind}{i}', kind=kind, text=text, terms=terms.split()))
    # Keep reference content and obvious duplicates out of both galleries.
    held, references = set(), []
    for r in sorted(rows, key=lambda row: row['sha256']):
        if r['path'] in held:
            continue
        duplicates = {p['path'] for p in rows if any(
            p[k] == r[k] for k in ('sha256', 'burst', 'nearDuplicate'))}
        if len(held | duplicates) > len(rows) // 5:
            continue
        held.update(duplicates)
        references.append(r)
        queries.append(dict(id=f'ref{len(references)}', kind='reference',
                            text='内容与参考图相似', reference=r['path']))
        if len(references) == 30:
            break
    if not references:
        raise ValueError('Cannot isolate temporary references')
    session = min(r['session'] for r in rows if r['path'] not in held)
    queries.extend([
        dict(id='session', kind='control', text='指定场次', session=session),
        dict(id='people', kind='control', text='指定场次的人物', terms=['people'], session=session),
        dict(id='rated', kind='control', text='四星及以上', minimum=4),
        dict(id='empty', kind='control', text='不存在的场次', session=''),
    ])
    return queries, held


def authorized_copies(root, rows):
    copies = []
    for row in rows:
        path = (root / row['path']).resolve(strict=True)
        if (not path.is_relative_to(root) or not path.is_file()
                or path.suffix.lower() not in {'.jpg', '.jpeg'}
                or row['authorization'] not in {'owner-local-only', 'synthetic-v1'}):
            raise ValueError('Expected an authorized local JPEG copy')
        copies.append(dict(path=str(path), sha256=row['sha256']))

    return copies


def extract(copies, rows):
    with tempfile.TemporaryDirectory() as folder:
        executable = Path(folder) / 'extract'
        subprocess.run(['swiftc', '-O', HERE / 'Vision.swift', '-o', executable], check=True)
        start = perf_counter()
        result = subprocess.run(['/usr/bin/time', '-l', executable], input=json.dumps(copies).encode(),
                                capture_output=True, check=True)
        rss = next((int(line.split()[0]) for line in result.stderr.splitlines()
                    if b'maximum resident set size' in line), None)
        measurements = json.loads(result.stdout)
        seconds = perf_counter() - start
    errors = {row['path']: m['error'] for row, m in zip(rows, measurements) if 'error' in m}
    features = {row['path']: m['weights'] for row, m in zip(rows, measurements) if 'error' not in m}
    stages = {k: sum(m[k] for m in measurements) for k in ('decode', 'inference')}
    return features, dict(seconds=seconds, stagesSeconds=stages, errors=errors, peakRSSBytes=rss)


def eligible(row, q):
    return (('session' not in q or row['session'] == q['session'])
            and ('minimum' not in q or (row['rating'] or 0) >= q['minimum']))


def scan(gallery):
    def search(q, query):
        scores = {}
        for path, (row, weights) in gallery.items():
            if eligible(row, q):
                score = sum(w * weights.get(k, 0) for k, w in query.items())
                if score or not query:
                    scores[path] = score
        return sorted(scores, key=lambda p: (-scores[p], p))[:10]
    return search


def index(db, gallery):
    with db:
        db.execute('CREATE TABLE photo(path PRIMARY KEY, session, rating) WITHOUT ROWID')
        db.executemany('INSERT INTO photo VALUES (?, ?, ?)',
                       ((p, r['session'], r['rating']) for p, (r, _) in gallery.items()))
        db.execute('CREATE TABLE posting(term, path, weight, PRIMARY KEY(term,path)) WITHOUT ROWID')
        db.executemany('INSERT INTO posting VALUES (?, ?, ?)',
                       ((term, path, w) for path, (_, weights) in gallery.items()
                        for term, w in weights.items()))

    def search(q, query):
        params = [q.get('session'), q.get('session'), q.get('minimum'), q.get('minimum')]
        clause = 'WHERE (? IS NULL OR session = ?) AND (? IS NULL OR rating >= ?)'
        if not query:
            result = db.execute(f'SELECT path FROM photo {clause} ORDER BY path LIMIT 10', params)
        else:
            placeholders = ','.join(['(?,?)'] * len(query))
            values = [x for pair in query.items() for x in pair]
            result = db.execute(f"""WITH q(term,w) AS (VALUES {placeholders})
                SELECT path FROM q JOIN posting USING(term) JOIN photo USING(path) {clause}
                GROUP BY path ORDER BY SUM(weight*w) DESC, path LIMIT 10""", values + params)
        return [path for path, in result]
    return search


def benchmark(build, queries, features, rounds):
    start = perf_counter()
    retrieve = build()
    build_seconds = perf_counter() - start
    timings, hits = [], {}
    for i in range(rounds + 1):
        for q in queries:
            start = perf_counter()
            if 'reference' in q:
                vector = features.get(q['reference'], {})
                hits[q['id']] = retrieve(q, vector) if vector else []
            else:
                hits[q['id']] = retrieve(q, dict.fromkeys(q.get('terms', []), 1))
            if i:
                timings.append(1000 * (perf_counter() - start))
    return dict(hits=hits, buildSeconds=build_seconds, hotQueries=len(timings),
                hotP95Ms=sorted(timings)[math.ceil(.95 * len(timings)) - 1])


def vision(copies, subset, queries, held, output, rounds):
    features, extraction = extract(copies, subset)
    gallery = {r['path']: (dict(session=r['session'], rating=r['rating']), features[r['path']])
               for r in subset
               if r['path'] in features and r['path'] not in held}
    matrix = output / 'exact.json'

    def build_scan():
        baseline.write(matrix, gallery)
        return scan(baseline.read(matrix))

    exact = benchmark(build_scan, queries, features, rounds)
    exact['bytes'] = matrix.stat().st_size
    database = output / 'candidate.sqlite'
    db = sqlite3.connect(database)
    candidate = benchmark(lambda: index(db, gallery), queries, features, rounds)
    db.close()
    candidate['bytes'] = database.stat().st_size
    return dict(snapshot=digest([subset, queries, features]), extraction=extraction,
                coverage=[len(features), len(subset)], exact=exact, candidate=candidate,
                gallery={p: r for p, (r, _) in gallery.items()},
                model=dict(name='Apple Vision VNClassifyImageRequest', version=2,
                           license='System framework only, redistribution not evaluated'),
                preprocessing='ImageIO oriented JPEG 512px, top 32 labels, confidence x 1e6',
                backend='Python ' + platform.python_version() + ', SQLite ' + sqlite3.sqlite_version)


def run(manifest, output, rounds, split, model=None):
    manifest = manifest.resolve(strict=True)
    rows = baseline.read(manifest)
    baseline.validate(rows)
    subset = [r for r in rows if r['split'] == split]
    if len(subset) < 5 or rounds <= 0:
        raise ValueError('Need at least five samples and one timed round')
    output.mkdir(mode=0o700)
    queries, held = freeze(subset)
    baseline.write(output / 'queries.json', queries)
    copies = authorized_copies(manifest.parent, subset)
    if model:
        import semantic
        trial = semantic.run(model, copies, subset, queries, held, output, rounds, eligible, digest)
    else:
        trial = vision(copies, subset, queries, held, output, rounds)
    trial.update(split=split, queries=queries, sessions=len({r['session'] for r in subset}),
                 device=subprocess.check_output(['sysctl', '-n', 'machdep.cpu.brand_string'],
                                                text=True).strip(), os=platform.platform(),
                 peakRSSBytes=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss, peakVRAMBytes=None)
    review = grading.ballot(trial, grading.methods(trial))
    baseline.write(output / 'trial.json', trial)
    baseline.write(output / 'review.json', review)
    baseline.write(output / 'report.json', grading.report(trial, review))


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(required=True, dest='command')
    trial = commands.add_parser('run')
    trial.add_argument('manifest', type=Path)
    trial.add_argument('output', type=Path)
    trial.add_argument('--split', choices=['tune', 'blind'], default='blind')
    trial.add_argument('--rounds', type=int, default=12)
    trial.add_argument('--model', type=Path, help='Verified local SigLIP 2 folder')
    grade = commands.add_parser('report')
    grade.add_argument('output', type=Path)
    grade.add_argument('ballot', type=Path)
    grade.add_argument('--web', type=Path)
    pool = commands.add_parser('pool')
    pool.add_argument('output', type=Path)
    pool.add_argument('--web', type=Path, required=True)
    args = parser.parse_args()
    try:
        if args.command == 'run':
            run(args.manifest, args.output, args.rounds, args.split, args.model)
        else:
            data = baseline.read(args.output / 'trial.json')
            web = baseline.read(args.web) if args.web else None
            if args.command == 'pool':
                result = grading.ballot(data, grading.methods(data, web))
            else:
                result = grading.report(data, baseline.read(args.ballot), web)
            print(json.dumps(result, ensure_ascii=False, indent=2, allow_nan=False))
    except (OSError, KeyError, TypeError, ValueError, subprocess.CalledProcessError) as error:
        parser.error(str(error))
