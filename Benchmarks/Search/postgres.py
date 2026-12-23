"""Local-only paired exact and PostgreSQL HNSW trial on an existing SigLIP 2 run."""
import argparse
from contextlib import contextmanager
from hashlib import sha256
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import math
import os
from pathlib import Path
import resource
import secrets
import subprocess
import tempfile
from threading import Thread
from time import perf_counter

import numpy as np
import psycopg

import grading
import search
import semantic
from search import baseline


@contextmanager
def database(output):
    # Ignore all libpq connection defaults. No external DSN or existing data directory.
    defaults = {key: os.environ.pop(key) for key in list(os.environ) if key.startswith('PG')}
    try:
        with temporary_cluster(output) as db:
            yield db
    finally:
        os.environ.update(defaults)


@contextmanager
def temporary_cluster(output):
    with tempfile.TemporaryDirectory(dir=output) as folder, \
            tempfile.TemporaryDirectory(prefix='luma-', dir='/tmp') as socket:
        data = Path(folder) / 'db'
        subprocess.run(['initdb', '-D', data, '-U', 'benchmark', '--auth-local=trust',
                        '--auth-host=reject', '--encoding=UTF8', '--locale=C'],
                       check=True, stdout=subprocess.DEVNULL)
        ctl = ['pg_ctl', '-D', data, '-w']
        options = f"-h '' -k {socket} -p 5432 -c max_parallel_workers=0"
        subprocess.run(ctl + ['-o', options, '-l', Path(folder) / 'log', 'start'],
                       check=True, stdout=subprocess.DEVNULL)
        try:
            with psycopg.connect(host=socket, port=5432, user='benchmark', dbname='postgres',
                                 autocommit=True) as db:
                db.execute('CREATE EXTENSION vector')
                yield db
        finally:
            subprocess.run(ctl + ['stop'], check=True, stdout=subprocess.DEVNULL)


ANN = """WITH nearest AS MATERIALIZED (
    SELECT id, embedding <#> %s AS distance FROM photo ORDER BY distance LIMIT 10)
    SELECT id FROM nearest ORDER BY distance, id"""


def build(db, gallery, paths, matrix):
    start = perf_counter()
    db.execute(f'CREATE TABLE photo(id int, session text, rating int, embedding vector({matrix.shape[1]}))')
    with db.cursor().copy('COPY photo FROM STDIN') as stream:
        for i, path in enumerate(paths):
            row = gallery[path]
            stream.write_row((i, row['session'], row['rating'], json.dumps(matrix[i].tolist())))
    loaded = perf_counter()
    db.execute('CREATE INDEX graph ON photo USING hnsw(embedding vector_ip_ops) '
               'WITH (m=16, ef_construction=128)')
    db.execute('ANALYZE photo')
    built = perf_counter()
    db.execute('SET hnsw.ef_search=64')
    # Force the candidate under test even for the smallest samples.
    db.execute('SET enable_seqscan=off')
    plan = db.execute('EXPLAIN ' + ANN, (json.dumps(matrix[0].tolist()),)).fetchall()
    if not any('Index Scan using graph' in line for line, in plan):
        raise RuntimeError('HNSW index unavailable')
    table, graph = db.execute("SELECT pg_table_size('photo'), pg_relation_size('graph')").fetchone()
    version = db.execute("SELECT extversion FROM pg_extension WHERE extname='vector'").fetchone()[0]
    return dict(loadSeconds=loaded - start, indexSeconds=built - loaded, tableBytes=table,
                indexBytes=graph, postgres=db.info.parameter_status('server_version'),
                pgvector=version, psycopg=psycopg.__version__)


def retrieve(db, vector, scope):
    if vector is not None and not scope:
        result = db.execute(ANN, (json.dumps(vector),))
    else:
        # Materialize the strict scope before ranking. No global ANN post-filter.
        session, minimum = scope.get('session'), scope.get('minimum')
        result = db.execute("""WITH eligible AS MATERIALIZED (
            SELECT id, embedding FROM photo WHERE (%s::text IS NULL OR session=%s)
            AND (%s::int IS NULL OR rating>=%s))
            SELECT id FROM eligible ORDER BY embedding <#> %s::vector, id LIMIT 10""",
            (session, session, minimum, minimum, None if vector is None else json.dumps(vector)))
    return [i for i, in result]


@contextmanager
def loopback(db):
    token = secrets.token_hex(32)

    class Handler(BaseHTTPRequestHandler):
        timeout = 5

        def log_message(self, *args):
            pass

        def do_POST(self):
            if self.path != '/' or self.headers.get('Authorization') != token:
                self.send_error(403)
                return
            payload = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
            data = json.dumps(retrieve(db, **payload)).encode()
            self.send_response(200)
            self.send_header('Content-Length', str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    with HTTPServer(('127.0.0.1', 0), Handler) as server:
        thread = Thread(target=server.serve_forever, args=(.05,), daemon=True)
        thread.start()

        def request(q, vector):
            scope = {k: q[k] for k in ('session', 'minimum') if k in q}
            data = json.dumps(dict(vector=vector, scope=scope), allow_nan=False)
            client = HTTPConnection(*server.server_address, timeout=10)
            try:
                client.request('POST', '/', data, {'Authorization': token})
                response = client.getresponse()
                if response.status != 200:
                    raise RuntimeError('Loopback query failed')
                return json.load(response)
            finally:
                client.close()

        try:
            yield request
        finally:
            server.shutdown()
            thread.join()


def distribution(values):
    ordered = sorted(values)
    return dict(count=len(values), **{f'p{p}': ordered[math.ceil(p / 100 * len(values)) - 1]
                                     for p in (50, 95, 99)})


def compare(output, gallery, matrix, queries, encode, rounds):
    paths = sorted(gallery)

    def scan(q, vector):
        ids = [i for i, p in enumerate(paths) if search.eligible(gallery[p], q)]
        if vector is None:
            return ids[:10]
        scores = matrix[ids] @ np.asarray(vector, dtype=np.float32)
        return [ids[i] for i in np.argsort(-scores, kind='stable')[:10]]

    runs = {key: dict(hits={}, samples=[]) for key in ('exact', 'loopback')}
    encoded = {}
    with database(output) as db:
        build_info = build(db, gallery, paths, matrix)
        with loopback(db) as request:
            for i in range(rounds + 1):
                for q in queries:
                    key = q['id']
                    start = perf_counter()
                    vector = encode(q)
                    encode_ms = 1000 * (perf_counter() - start)
                    if not i:
                        encoded[key] = search.digest(vector)
                    for name, lookup in [('exact', scan), ('loopback', request)]:
                        start = perf_counter()
                        hits = [paths[j] for j in lookup(q, vector)]
                        retrieval = 1000 * (perf_counter() - start)
                        run = runs[name]
                        if hits != run['hits'].setdefault(key, hits):
                            raise ValueError(f'Unstable ranking for {key} in {name}')
                        if i:
                            run['samples'].append(dict(query=key, kind=q['kind'], encode=encode_ms,
                                                       retrieval=retrieval, total=encode_ms + retrieval))
    for run in runs.values():
        samples = run['samples']
        times = {kind: distribution([s['total'] for s in samples if s['kind'] == kind])
                 for kind in {q['kind'] for q in queries}}
        times['all'] = distribution([s['total'] for s in samples])
        for stage in ('encode', 'retrieval'):
            times[stage] = distribution([s[stage] for s in samples])
        run.update(latencyMs=times, hotP95Ms=times['all']['p95'])
    digest = search.digest([gallery, queries, encoded, sha256(matrix.tobytes()).hexdigest()])
    return dict(**runs, pairedSnapshot=digest, build=build_info, webHotWithinTarget=None)


def verify_inputs(trial, rows, queries):
    subset = [r for r in rows if r['split'] == trial['split']]
    expected, held = search.freeze(subset)
    if trial['queries'] != queries or queries != expected:
        raise ValueError('Different frozen queries')
    errors = trial['extraction']['errors']
    gallery = {r['path']: dict(session=r['session'], rating=r['rating']) for r in subset
               if r['path'] not in held and r['path'] not in errors}
    if not gallery or gallery != trial['gallery']:
        raise ValueError('Different gallery')
    refs = {q['reference'] for q in queries if 'reference' in q}
    if refs.intersection(errors):
        raise ValueError('Cannot replay failed references')
    return [r for r in subset if r['path'] in refs]


def replay(manifest, model, source, output, rounds):
    manifest = manifest.resolve(strict=True)
    rows = baseline.read(manifest)
    baseline.validate(rows)
    trial = baseline.read(source / 'trial.json')
    queries = baseline.read(source / 'queries.json')
    refs = verify_inputs(trial, rows, queries)
    copies = search.authorized_copies(manifest.parent, refs)
    inputs = {r['path']: copy for r, copy in zip(refs, copies)}
    matrix = np.load(source / 'exact.npy', allow_pickle=False)
    if (matrix.shape != (len(trial['gallery']), 768) or matrix.dtype != np.float32
            or not np.allclose(np.linalg.norm(matrix, axis=1), 1, atol=1e-5)):
        raise ValueError('Invalid gallery vectors')
    if trial['model'] != dict(name=semantic.MODEL, version=semantic.REVISION,
                              license='Apache-2.0', files=semantic.FILES):
        raise ValueError('Incompatible model')
    if rounds < 1:
        raise ValueError('Need at least one round')
    output.mkdir(mode=0o700)
    start = perf_counter()
    semantic.verify(model)
    os.environ.update(HF_HUB_OFFLINE='1', HF_HUB_DISABLE_TELEMETRY='1')
    import vectors

    with vectors.torch.inference_mode():
        encoder = vectors.Encoder(model.resolve())
        load = perf_counter() - start

        def encode(q):
            if 'reference' in q:
                return encoder.images([vectors.decode(inputs[q['reference']])])[0].tolist()
            if q['kind'] == 'control' and 'terms' not in q:
                return None
            return encoder.text(q['text']).tolist()

        result = compare(output, trial['gallery'], matrix, queries, encode, rounds)
    if result['exact']['hits'] != trial['exact']['hits']:
        raise ValueError('Could not reproduce original exact ranking')
    result.update(sourceSnapshot=trial['snapshot'], split=trial['split'], rounds=rounds,
                  model=trial['model'], encoder=encoder.device, modelLoadSeconds=load,
                  peakRSSBytes=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss,
                  device=subprocess.check_output(['sysctl', '-n', 'machdep.cpu.brand_string'],
                                                 text=True).strip(), web=None)
    result['comparison'] = grading.measure(trial, result['loopback'], {})
    baseline.write(output / 'paired.json', result)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('manifest', 'model', 'source', 'output'):
        parser.add_argument(name, type=Path)
    parser.add_argument('--rounds', type=int, default=12)
    replay(**vars(parser.parse_args()))
