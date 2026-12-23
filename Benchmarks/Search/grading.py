"""Pool candidate paths without exposing source or rank to the reviewer."""
import math
import random

TARGETS = {'regular': .85, 'complex': .75, 'reference': None}


def ballot(trial, methods):
    votes = []
    for q in trial['queries']:
        if q['kind'] == 'control':
            continue
        paths = {path for m in methods for path in m['hits'][q['id']]}
        pool = sorted(paths)
        random.SystemRandom().shuffle(pool)
        for path in pool:
            votes.append(dict(query=q['id'], text=q['text'], reference=q.get('reference'),
                              path=path, relevant=None))
    return dict(snapshot=trial['snapshot'], judgements=votes)


def quality(queries, hits, votes, target):
    correct = returned = unknown = 0
    failures, judgements = [], {}
    for q in queries:
        key = q['id']
        paths = hits[key]
        labels = [votes.get((key, path)) for path in paths]
        judgements[key] = labels
        returned += len(paths)
        correct += labels.count(True)
        unknown += labels.count(None)
        if len(paths) < 10 or False in labels:
            failures.append(dict(query=key, text=q['text'], count=len(paths),
                                 irrelevant=[p for p, v in zip(paths, labels) if v is False]))
    slots = 10 * len(queries)
    precision = None if unknown else correct / slots
    upper = (correct + unknown) / slots
    passed = None
    if target is not None:
        if upper < target:
            passed = False
        elif precision is not None:
            passed = precision >= target
    return dict(queries=judgements, relevant=[correct, slots], coverage=[returned, slots], unknown=[unknown, returned],
                precision=precision, upperBound=upper, target=target, passed=passed, failures=failures)


def measure(trial, method, votes):
    queries, hits = trial['queries'], method['hits']
    if set(hits) != {q['id'] for q in queries}:
        raise ValueError('Missing or unexpected query')
    common = total = 0
    violations, disagreements, empty, short = [], [], [], []
    for q in queries:
        key = q['id']
        paths = hits[key]
        if not isinstance(paths, list) or len(paths) > 10 or len(paths) != len(set(paths)):
            raise ValueError('Expected at most ten unique paths')
        if not paths:
            empty.append(key)
        elif len(paths) < 10:
            short.append(key)
        for p in paths:
            row = trial['gallery'].get(p)
            if (not row or ('session' in q and q['session'] != row['session'])
                    or ('minimum' in q and (row['rating'] or 0) < q['minimum'])):
                violations.append(dict(query=key, path=p))
        expected = trial['exact']['hits'][key]
        if q['kind'] != 'control':
            common += len(set(paths).intersection(expected))
            total += len(expected)
        if expected != paths:
            disagreements.append(dict(query=key, sameSet=set(paths) == set(expected),
                                      expected=expected, observed=paths))
    return dict(empty=empty, short=short, overlapAt10=[common, total],
                violations=violations, disagreements=disagreements, hotP95Ms=method['hotP95Ms'],
                quality={kind: quality([q for q in queries if q['kind'] == kind], hits, votes, gate)
                         for kind, gate in TARGETS.items()})


def methods(trial, web=None):
    runs = [trial['exact'], trial['candidate']]
    if web is not None:
        if web['snapshot'] != trial['snapshot']:
            raise ValueError('Different Web snapshot')
        latency = web['hotP95Ms']
        if type(latency) not in (float, int) or not math.isfinite(latency) or latency < 0:
            raise ValueError('Invalid Web P95')
        measure(trial, web, {})
        runs.append(web)
    return runs


def report(trial, review, web=None):
    if review['snapshot'] != trial['snapshot']:
        raise ValueError('Different snapshot')
    votes = {}
    allowed = {(v['query'], v['path']): (v['text'], v['reference'])
               for v in ballot(trial, methods(trial, web))['judgements']}
    for item in review['judgements']:
        key = item['query'], item['path']
        value = item['relevant']
        if (allowed.get(key) != (item['text'], item['reference']) or key in votes
                or (value is not None and type(value) is not bool)):
            raise ValueError('Invalid judgement')
        votes[key] = value
    return dict(snapshot=trial['snapshot'], exact=measure(trial, trial['exact'], votes),
                candidate=measure(trial, trial['candidate'], votes),
                web=measure(trial, web, votes) if web else None,
                webHotWithinTarget=web['hotP95Ms'] <= 800 if web else None,
                targetsMs=dict(mac=300, web=800),
                localHotWithinTarget=trial['exact']['hotP95Ms'] <= 300)
