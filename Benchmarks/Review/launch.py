"""One offline entry point for the standalone macOS reviewer."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

DIRECTORY = Path(__file__).resolve().parent
sys.path.insert(0, str(DIRECTORY.parent))
import baseline


def finalize(run, reviewer, held, sample):
    suffix = '-' + reviewer if reviewer else ''
    source = run / f'filled{suffix}.json'
    if source.is_symlink():
        raise ValueError('Expected a local review file')
    form = baseline.read(source)
    if (form.get('splitVerified') is not False or not form.get('photos')
            or not all(p['reviewed'] is True for p in form['photos'].values())):
        raise ValueError('Expected a completed, unverified photo review')
    if 'heldOutRoles' in form:
        if held is None or any(not name.strip() for name in held) or len(set(held)) != len(held):
            raise ValueError('Supply --held-out with all distinct blind-only role IDs')
        form.update(heldOutRoles=held, sampleVerified=sample)
    elif held is not None or sample:
        raise ValueError('Role and sample checks only apply to Cos')
    form['splitVerified'] = True
    # Publish a separate immutable-by-convention submission without clobbering a previous one.
    with tempfile.NamedTemporaryFile('w', dir=run, encoding='utf-8') as temporary:
        json.dump(form, temporary, ensure_ascii=False)
        temporary.flush()
        os.link(temporary.name, run / f'final{suffix}.json')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--root', type=Path, default=Path.home() / 'Library/Application Support/LumaAcceptance')
    parser.add_argument('--run', default='', help='relative run directory under root')
    parser.add_argument('--reviewer', default='')
    parser.add_argument('--test', action='store_true')
    parser.add_argument('--split-verified', action='store_true', help='owner only, write a new final submission')
    parser.add_argument('--held-out', nargs='*')
    parser.add_argument('--sample-verified', action='store_true')
    args = parser.parse_args()
    if args.reviewer and (not args.reviewer.isascii() or not args.reviewer.replace('_', 'A').isalnum()
                          or len(args.reviewer) > 24):
        parser.error('Expected a short alphanumeric reviewer ID')
    if not args.test:
        root = args.root.absolute()
        if root.is_symlink() or (root / 'manifest.json').is_symlink():
            parser.error('Expected a stable local root and manifest')
        baseline.validate(baseline.read(root / 'manifest.json'))
        if args.split_verified:
            if not args.run or Path(args.run).is_absolute() or '..' in Path(args.run).parts:
                parser.error('Specify a relative --run for final submission')
            run = root / args.run
            if run.resolve() != root.resolve() / args.run:
                parser.error('Expected an unlinked run directory')
            finalize(run, args.reviewer, args.held_out, args.sample_verified)
            return
        if args.held_out is not None or args.sample_verified:
            parser.error('Final submission requires explicit --split-verified')

    with tempfile.TemporaryDirectory(prefix='luma-review-') as build:
        binary = Path(build) / 'review'
        sources = ['swiftc', '-parse-as-library', 'Review.swift', 'Copies.swift']
        subprocess.run([*sources, 'App.swift', 'Editor.swift', '-o', binary], cwd=DIRECTORY, check=True)
        if args.test:
            tests = Path(build) / 'test'
            subprocess.run([*sources, 'Tests.swift', '-o', tests], cwd=DIRECTORY, check=True)
            subprocess.run([sys.executable, '-B', DIRECTORY / 'check.py', tests], check=True)
        else:
            subprocess.run(['sandbox-exec', '-p', '(version 1)(allow default)(deny network*)',
                            binary, root, args.reviewer, args.run], check=True)


if __name__ == '__main__':
    main()
