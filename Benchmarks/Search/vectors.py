"""Local SigLIP 2 inference and exact vs. approximate retrieval, for search.py only."""
import hashlib
import io
import math
import platform
from pathlib import Path
from time import perf_counter

import numpy as np
import PIL
from PIL import Image, ImageOps
import torch
import transformers
from transformers import GemmaTokenizerFast, SiglipImageProcessor, SiglipModel

from semantic import FILES, MODEL, REVISION


def decode(copy):
    data = Path(copy['path']).read_bytes()
    if hashlib.sha256(data).hexdigest() != copy['sha256']:
        raise ValueError('SHA-256 mismatch')
    with Image.open(io.BytesIO(data), formats=['JPEG']) as image:
        image.draft('RGB', (448, 448))
        return ImageOps.exif_transpose(image).convert('RGB')


def unit(vector):
    vector = vector.float().cpu().numpy()
    lengths = np.linalg.norm(vector, axis=1, keepdims=True)
    if not np.isfinite(lengths).all() or np.any(lengths == 0):
        raise ValueError('Invalid model output')
    return vector / lengths


class Encoder:
    def __init__(self, folder, device=None):
        self.device = device or ('mps' if torch.backends.mps.is_available() else 'cpu')
        self.model = SiglipModel.from_pretrained(
            folder, local_files_only=True, use_safetensors=True).eval().to(self.device)
        self.tokenizer = GemmaTokenizerFast.from_pretrained(folder, local_files_only=True)
        self.processor = SiglipImageProcessor.from_pretrained(folder, local_files_only=True)

    def images(self, images):
        batch = self.processor(images, return_tensors='pt').to(self.device)
        return unit(self.model.get_image_features(**batch))

    def text(self, query):
        batch = self.tokenizer(query, padding='max_length', max_length=64,
                               truncation=True, return_tensors='pt').to(self.device)
        return unit(self.model.get_text_features(**batch))[0]


def extract(encoder, inputs):
    start = perf_counter()
    paths = list(inputs)
    features, errors = {}, {}
    decode_seconds = inference_seconds = 0
    for offset in range(0, len(paths), 16):
        images = {}
        before = perf_counter()
        for path in paths[offset:offset + 16]:
            try:
                images[path] = decode(inputs[path])
            except (OSError, ValueError) as exc:
                errors[path] = str(exc)
        decode_seconds += perf_counter() - before
        if images:
            before = perf_counter()
            features.update(zip(images, encoder.images(list(images.values()))))
            inference_seconds += perf_counter() - before
    stages = dict(decode=decode_seconds, inference=inference_seconds)
    return features, dict(seconds=perf_counter() - start, stagesSeconds=stages, errors=errors)


def p95(values):
    return sorted(values)[math.ceil(.95 * len(values)) - 1] if values else None


def benchmark(queries, rounds, encode, retrieve):
    hits, timings, retrieval = {}, [], []
    text, reference = [], []
    for i in range(rounds + 1):
        for q in queries:
            start = perf_counter()
            vector = encode(q)
            encoded = perf_counter()
            result = retrieve(q, vector)
            end = perf_counter()
            hits[q['id']] = result
            if i:
                milliseconds = 1000 * (end - start)
                timings.append(milliseconds)
                retrieval.append(1000 * (end - encoded))
                if q['kind'] != 'control':
                    (reference if 'reference' in q else text).append(milliseconds)
    return dict(hits=hits, hotQueries=len(timings), hotP95Ms=p95(timings),
                textHotP95Ms=p95(text), referenceHotP95Ms=p95(reference),
                retrievalHotP95Ms=p95(retrieval))


def compare(output, features, gallery, queries, rounds, encode, eligible):
    paths = sorted(gallery)
    if not paths:
        raise ValueError('No usable gallery images')
    start = perf_counter()
    matrix = np.stack([features[p] for p in paths])
    exact_file = output / 'exact.npy'
    np.save(exact_file, matrix, allow_pickle=False)
    exact_seconds = perf_counter() - start

    def scan(q, vector):
        ids = [i for i, p in enumerate(paths) if eligible(gallery[p], q)]
        if vector is None:
            return [paths[i] for i in ids[:10]] if 'reference' not in q else []
        scores = matrix[ids] @ vector
        return [paths[ids[i]] for i in np.argsort(-scores, kind='stable')[:10]]

    exact = benchmark(queries, rounds, encode, scan)
    exact.update(bytes=exact_file.stat().st_size, buildSeconds=exact_seconds)

    start = perf_counter()
    from usearch.index import Index
    graph = Index(ndim=matrix.shape[1], metric='ip', dtype='f32', connectivity=16,
                  expansion_add=128, expansion_search=64)
    graph.add(np.arange(len(paths)), matrix, threads=1)
    candidate_file = output / 'candidate.usearch'
    graph.save(str(candidate_file))
    build_seconds = perf_counter() - start

    def approximate(q, vector):
        # Strict scopes are small. Filter before scoring, never post-filter a global top-k.
        if vector is None or 'session' in q or 'minimum' in q:
            return scan(q, vector)
        matches = graph.search(vector, count=min(len(paths), 10), threads=1)
        ordered = sorted(zip(matches.distances, matches.keys))
        return [paths[i] for _, i in ordered]

    candidate = benchmark(queries, rounds, encode, approximate)
    candidate.update(bytes=candidate_file.stat().st_size, buildSeconds=build_seconds)
    return exact, candidate


@torch.inference_mode()
def run(model, copies, subset, queries, held, output, rounds, eligible, digest, start):
    import usearch
    encoder = Encoder(model)
    load_seconds = perf_counter() - start
    inputs = {row['path']: copy for row, copy in zip(subset, copies)}
    features, extraction = extract(encoder, inputs)
    gallery = {r['path']: dict(session=r['session'], rating=r['rating']) for r in subset
               if r['path'] in features and r['path'] not in held}

    def encode(q):
        if 'reference' in q:
            path = q['reference']
            return encoder.images([decode(inputs[path])])[0] if path in features else None
        if q['kind'] == 'control' and 'terms' not in q:
            return None
        return encoder.text(q['text'])

    exact, candidate = compare(output, features, gallery, queries, rounds, encode, eligible)
    metadata = dict(name=MODEL, version=REVISION, license='Apache-2.0', files=FILES)
    backend = dict(python=platform.python_version(), torch=torch.__version__, device=encoder.device,
                   transformers=transformers.__version__, pillow=PIL.__version__, numpy=np.__version__,
                   usearch=usearch.__version__, index='USearch HNSW f32 IP 16/128/64, Apache-2.0')
    preprocessing = 'JPEG draft 448, EXIF transpose, RGB, SigLIP 224 bilinear, 64 tokens, L2 f32'
    hashes = {p: hashlib.sha256(v.tobytes()).hexdigest() for p, v in features.items()}
    return dict(snapshot=digest([subset, queries, hashes, metadata, backend, preprocessing]),
                extraction=extraction, coverage=[len(features), len(subset)], gallery=gallery,
                exact=exact, candidate=candidate, model=metadata, loadSeconds=load_seconds,
                preprocessing=preprocessing, backend=backend)
