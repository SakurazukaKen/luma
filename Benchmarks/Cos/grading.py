"""Grouping and scoring for #30."""
WORKS = ('原神', '崩坏：星穹铁道', '绝区零', '鸣潮', '明日方舟', '碧蓝航线', 'Fate', '尼尔', '蓝色星源')
TAGS = ('back', 'occluded', 'cropped', 'poster', 'bystander', 'mirror', 'crossMakeup')


def required(label, *fields):
    for key in fields:
        value = label.get(key)
        if (not isinstance(value, str) or not value or value != value.strip()
                or value.casefold() in {'unknown', '未知', '?'}):
            raise ValueError(f'Expected confirmed {key}')


def partition(rows, illustrations, review):
    gallery, queries = [], []
    for row in rows:
        path = row['path']
        subjects = review['photos'][path]['subjects']
        if not isinstance(subjects, list):
            raise ValueError('Expected subjects array')
        people, boxes = set(), set()
        for index, subject in enumerate(subjects):
            required(subject, 'person', 'work', 'role')
            if subject['costume'] is not None:
                required(subject, 'costume')
            box = subject['box']
            if (not isinstance(box, list) or len(box) != 4 or
                    any(type(x) not in (float, int) or not 0 <= x <= 1 for x in box)
                    or min(box[2:]) <= 0 or box[0]+box[2] > 1 or box[1]+box[3] > 1):
                raise ValueError('Invalid subject box')
            if subject['person'] in people or tuple(box) in boxes:
                raise ValueError('Duplicated subject or box')
            people.add(subject['person'])
            boxes.add(tuple(box))
            tags = subject.get('tags', [])
            if not isinstance(tags, list) or set(tags) - set(TAGS):
                raise ValueError('Unexpected tag')
            item = dict(subject, path=path, index=index, kind='photo', session=row['session'],
                        tags=tags + (['group'] if len(subjects) > 1 else []))
            (gallery if row['split'] == 'tune' else queries).append(item)
    if {g['person'] for g in gallery} & {q['person'] for q in queries}:
        raise ValueError('Person shared across splits')
    gallery.extend(dict(item, kind='art', index=0, box=[0, 0, 1, 1]) for item in illustrations)
    unknown = {q['role'] for q in queries} - {g['role'] for g in gallery}
    held = review['heldOutRoles']
    if not isinstance(held, list) or len(held) != len(unknown) or set(held) != unknown:
        raise ValueError('Held-out roles must match all and only blind-exclusive roles')
    return gallery, queries


def candidates(gallery, similarities, protocol):
    # Deduplicate before testing the winning margin. Multiple views of the same
    # character must not cause a tie or take all five slots.
    if len(gallery) != len(similarities):
        raise ValueError('Expected one score per reference')
    best = dict(work={}, role={}, costume={})
    for ref, value in zip(gallery, similarities):
        if value < protocol['minCosine'] - protocol['minGap']:
            continue
        for level in best:
            key = ref[level]
            if key is None:
                continue
            if level == 'costume':
                key = ref['role'], key
            if key not in best[level] or best[level][key]['score'] < value:
                best[level][key] = dict(label=key, score=float(value), kind=ref['kind'],
                                        path=ref['path'], index=ref['index'])
    result = {}
    for level, choices in best.items():
        ordered = sorted(choices.values(), key=lambda c: -c['score'])[:5]
        if len(ordered) > 1 and ordered[0]['score'] - ordered[1]['score'] < protocol['minGap']:
            ordered = []
        result[level] = [c for c in ordered if c['score'] >= protocol['minCosine']]
    return result


def metrics(events):
    def metric(name, target=None):
        subset = [event for event in events if name in event['outcomes']]
        n = len(subset)
        count = sum(e['outcomes'][name] for e in subset)
        accepted = sum(bool(e['predictions'][name if name in ('work', 'costume') else 'role'])
                       for e in subset)
        passed = None
        if n and target:
            passed = count*100 <= n*target if name == 'unknownHigh' else count*100 >= n*target
        return dict(counts=[count, n], sessions=len({e['query']['session'] for e in subset}),
                    coverage=[accepted, n], unknown=[n-accepted, n], rate=count/n if n else None,
                    targetPercent=target, passed=passed)

    return dict(work=metric('work'), photoRole=metric('photoRole', 90),
                artOnlyRole=metric('artOnlyRole', 75), costume=metric('costume', 70),
                binding=metric('binding'), unknownHigh=metric('unknownHigh', 5))


def score(gallery, queries, similarities, protocol):
    photo = {g['role'] for g in gallery if g['kind'] == 'photo'}
    roles = {g['role'] for g in gallery}
    looks = {}
    for g in gallery:
        if g['kind'] == 'photo' and g['costume']:
            looks.setdefault(g['role'], set()).add(g['costume'])
    events = []
    if len(queries) != len(similarities):
        raise ValueError('Missing blind scores')
    for q, values in zip(queries, similarities):
        pred = candidates(gallery, values, protocol)
        work, role, costume = q['work'], q['role'], q['costume']
        outcomes = dict(work=any(c['label'] == work for c in pred['work']))
        top = pred['role'][0] if pred['role'] else None
        if role in roles:
            cohort = 'photoRole' if role in photo else 'artOnlyRole'
            outcomes[cohort] = any(c['label'] == role for c in pred['role'])
            if costume is not None:
                outcomes['costume'] = any(c['label'] == (role, costume) for c in pred['costume'])
            if 'group' in q['tags']:
                outcomes['binding'] = top is not None and top['label'] == role
        else:
            outcomes['unknownHigh'] = top is not None and top['score'] >= protocol['high']
        tags = list(q['tags'])
        if costume and role in looks:
            if costume in looks[role]:
                tags.append('sameCostumeOtherPerson')
            if looks[role] - {costume}:
                tags.append('sameRoleOtherCostume')
        q = dict(q, tags=tags)
        failed = [key for key, hit in outcomes.items() if key != 'unknownHigh' and not hit]
        if outcomes.get('unknownHigh'):
            failed.append('unknownHigh')
        events.append(dict(query=q, predictions=pred, outcomes=outcomes, failed=failed))
    by_work = {w: metrics([e for e in events if e['query']['work'] == w])
               for w in sorted(set(WORKS) | {q['work'] for q in queries})}
    missing = [work for work in WORKS if not by_work[work]['work']['counts'][1]]
    tags = TAGS + ('group', 'sameCostumeOtherPerson', 'sameRoleOtherCostume')
    slices = {tag: metrics([e for e in events if tag in e['query']['tags']]) for tag in tags}
    return dict(metrics=metrics(events), byWork=by_work, missingWorks=missing, slices=slices,
                unlabeledCostumes=sum(q['costume'] is None and q['role'] in roles for q in queries),
                candidates=events, failures=[e for e in events if e['failed']])
