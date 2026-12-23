"""Blind review import and #29 candidate assessment."""
from collections import Counter, defaultdict
import copy
import math


def complete(label):
    if label is None:
        return False
    if not isinstance(label, dict) or label.get('kind') not in (
            'subject', 'bystander', 'poster', 'mirror', 'false'):
        raise ValueError('Expected a face label')
    if any(type(label.get(flag, False)) is not bool for flag in ('occluded', 'cropped', 'back')):
        raise ValueError('Expected boolean tags')
    if label['kind'] != 'subject':
        return True
    if type(label.get('clear')) is not bool:
        return False
    return all(isinstance(label.get(k), str) and label[k].strip() and label[k] == label[k].strip()
               for k in ('person', 'makeup', 'costume'))


def score(rows, features, review, protocol):
    before = copy.deepcopy(review['photos'])
    result = assess(rows, features, review, protocol)
    result['manualOverwrites'] = sum(review['photos'].get(k) != v for k, v in before.items())
    if result['manualOverwrites']:
        result['blocked'].append('manual labels changed')
        result['passed'] = False
    return result


def assess(rows, features, review, protocol):
    photos = review['photos']
    if set(photos) != set(features) or set(features) != {r['path'] for r in rows}:
        raise ValueError('Different photo sets')
    reviewed = 0
    for path, photo in photos.items():
        for face in features[path]:
            vector = face['vector']
            if (not isinstance(vector, list) or len(vector) != 512
                    or not all(type(x) in (int, float) and -1 <= x <= 1 for x in vector)
                    or not .999 < math.fsum(x*x for x in vector) < 1.001):
                raise ValueError('Expected a 512-dimensional LVFace unit vector')
        if [d['box'] for d in photo['detected']] != [d['box'] for d in features[path]]:
            raise ValueError('Detection boxes or order changed')
        if not isinstance(photo['missed'], list):
            raise ValueError('Invalid missed list')
        labels = [d['label'] for d in photo['detected']] + photo['missed']
        if photo['reviewed'] is True and all(complete(a) for a in labels):
            reviewed += 1
    result = dict(passed=False, reviewed=[reviewed, len(rows)], metrics=None)
    if reviewed != len(rows) or review['splitVerified'] is not True:
        result['blocked'] = ['incomplete review or split verification']
        return result

    gallery, looks, costumes = references(rows, photos, features)
    events = []
    for row in rows:
        if row['split'] != 'blind':
            continue
        path = row['path']
        guesses = [identify(face['vector'], gallery, protocol) for face in features[path]]
        counts = Counter(guesses)
        photo = photos[path]
        labels = [d['label'] for d in photo['detected']] + photo['missed']
        group = sum(a['kind'] == 'subject' for a in labels) > 1
        for index, label in enumerate(labels):
            detected = index < len(guesses)
            guess = guesses[index] if detected else None
            if guess and counts[guess] > 1:
                guess = None
            tags = {label['kind']}
            tags.update(k for k in ('cropped', 'back', 'occluded') if label.get(k))
            person = None
            if label['kind'] == 'subject':
                person = label['person']
                if group:
                    tags.add('group')
                if label['clear']:
                    tags.add('clear')
                if person in looks and looks[person] != label['makeup']:
                    tags.add('crossMakeup')
                if costumes[label['costume']] - {person}:
                    tags.add('sameCostumeOtherPerson')
            events.append(dict(path=path, index=index, session=row['session'], tags=sorted(tags),
                               detected=detected, expected=person, candidate=guess,
                               correct=guess is not None and guess == person))

    slices = {tag: summary([e for e in events if tag in e['tags']])
              for tag in ('subject', 'clear', 'crossMakeup', 'sameCostumeOtherPerson',
                          'group', 'bystander', 'poster', 'mirror', 'occluded', 'cropped',
                          'back', 'false')}
    accepted = [e for e in events if e['candidate']]
    clear = [e for e in events if 'clear' in e['tags']]
    cross = [e for e in events if 'crossMakeup' in e['tags']]
    metrics = dict(precision=metric(clear, 99), crossMakeupRecall=metric(cross, 80, recall=True),
                   clusterError=metric(events, 1, errors=True))
    blocked = [name for name, value in metrics.items() if value['passed'] is not True]
    blocked.extend(tag for tag in ('sameCostumeOtherPerson', 'group', 'bystander', 'poster',
                                   'occluded') if not slices[tag]['count'])
    if len(rows) < 10000 or any(r.get('authorization') != 'owner-local-only' for r in rows):
        blocked.append('pilot or synthetic')
    result.update(metrics=metrics, slices=slices, galleryPeople=len(gallery),
                  blocked=blocked, passed=not blocked, candidates=accepted,
                  clusters=len({e['candidate'] for e in accepted}),
                  contaminatedClusters=len({e['candidate'] for e in accepted if not e['correct']}),
                  failures=[e for e in events if not e['correct'] and
                            (e['expected'] or e['candidate'])])
    return result


def references(rows, photos, features):
    gallery = defaultdict(list)
    looks = {}
    costumes = defaultdict(set)
    for row in rows:
        if row['split'] != 'tune':
            continue
        path = row['path']
        for face, record in zip(features[path], photos[path]['detected']):
            label = record['label']
            if label['kind'] != 'subject' or not label['clear']:
                continue
            person = label['person']
            if looks.setdefault(person, label['makeup']) == label['makeup']:
                gallery[person].append(face['vector'])
                costumes[label['costume']].add(person)
    return gallery, looks, costumes


def identify(vector, gallery, protocol):
    scores = []
    for person, vectors in gallery.items():
        score = max(math.fsum(x * y for x, y in zip(vector, ref, strict=True)) for ref in vectors)
        scores.append((score, person))
    scores.sort(reverse=True)
    if (not scores or scores[0][0] < protocol['minCosine']
            or len(scores) > 1 and scores[0][0] - scores[1][0] < protocol['minGap']):
        return None
    return scores[0][1]


def summary(events):
    missed = sum(not e['detected'] for e in events)
    accepted = sum(e['candidate'] is not None for e in events)
    n = len(events)
    return dict(count=n, sessions=len({e['session'] for e in events}),
                coverage=[accepted, n], unknown=[n-accepted, n], missed=missed,
                refused=n-missed-accepted, correct=sum(e['correct'] for e in events))


def metric(population, target, *, errors=False, recall=False):
    events = population if recall else [e for e in population if e['candidate']]
    n = len(events)
    count = sum(e['correct'] for e in events)
    if errors:
        count = n - count
    passed = count * 100 <= n * target if errors else count * 100 >= n * target
    return dict(summary(population), counts=[count, n], rate=count / n if n else None,
                effectiveSessions=len({e['session'] for e in events}),
                targetPercent=target, passed=passed if n else None)
