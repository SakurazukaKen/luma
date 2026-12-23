import argparse
import json
import math
from pathlib import Path

import baseline


def fields(data, names, extra=()):
    if not isinstance(data, dict):
        raise ValueError('Expected an object')
    unknown = data.keys() - set(names) - set(extra)
    if unknown:
        raise ValueError(f'Unexpected fields: {sorted(unknown)}')
    for name in names:
        value = data.get(name)
        if value is None:
            continue
        if name.endswith('Bytes'):
            valid = type(value) is int and value >= 0
        elif name in ('seconds', 'concurrentP95Seconds'):
            valid = type(value) in (int, float) and math.isfinite(value) and value >= 0
        else:
            valid = isinstance(value, str) and value.strip()
        if not valid:
            raise ValueError(f'Invalid {name}')
    return {name: data.get(name) for name in names}


def measurements(result):
    metadata = fields(result, ('device', 'client', 'os', 'backend', 'metric', 'preprocessing',
                               'peakRSSBytes', 'peakVRAMBytes', 'concurrentP95Seconds'),
                      extra=('model', 'stages', 'observed', 'errors'))
    model = fields(result.get('model', {}), ('name', 'version', 'license'))
    stages = {}
    timings = result.get('stages', {})
    if not isinstance(timings, dict):
        raise ValueError('Expected stages object')
    for key in sorted({'network', 'decode', 'inference', 'write', 'cold'} | timings.keys()):
        if not key.strip():
            raise ValueError('Empty stage name')
        stages[key] = fields(timings.get(key, {}), ('seconds', 'peakRSSBytes', 'peakVRAMBytes'))
    if not metadata['metric'] or not metadata['client']:
        raise ValueError('Expected metric and client')
    return dict(metadata, model=model, stages=stages)


def report(rows, result):
    baseline.validate(rows)
    metadata = measurements(result)
    observed = result['observed']
    if not isinstance(observed, dict):
        raise ValueError('Expected observed object')
    reviewed = result['metric'] != 'rating'
    for path, value in observed.items():
        valid = isinstance(value, bool) if reviewed else baseline.valid_rating(value)
        if value is not None and not valid:
            raise ValueError(f'Invalid observation: {path}')
    errors = result.get('errors', {})
    if not isinstance(errors, dict):
        raise ValueError('Expected errors object')
    paths = {row['path'] for row in rows}
    for path, reason in errors.items():
        if path not in paths or path in observed or not isinstance(reason, str) or not reason.strip():
            raise ValueError(f'Invalid or conflicting error: {path}')

    unexpected = observed.copy()
    results = {}
    for split in ('tune', 'blind'):
        subset = [row for row in rows if row['split'] == split]
        paths = {row['path'] for row in subset}
        observations = {p: unexpected.pop(p) for p in paths & observed.keys()}
        results[split] = baseline.evaluate(subset, observations, reviewed=reviewed)
        for path in paths & errors.keys():
            results[split]['failures'][path]['error'] = errors[path]
    return dict(metadata, results=results, unexpected=unexpected)


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('manifest', type=Path)
    parser.add_argument('result', type=Path)
    args = parser.parse_args()
    try:
        output = report(baseline.read(args.manifest), baseline.read(args.result))
        print(json.dumps(output, indent=2, sort_keys=True, allow_nan=False))
    except (OSError, KeyError, TypeError, ValueError, OverflowError) as error:
        parser.error(str(error))
