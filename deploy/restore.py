"""Rehearse recovery on a new, socket-only PostgreSQL cluster. No target DSN."""
import argparse
import base64
from collections import Counter
from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time

import psycopg

import archives
import ai_paths
import people
import ratings
import poses
from server import database


@contextmanager
def cluster(root):
    # Never pass a source address, service file, credentials or options to libpq.
    for name in list(os.environ):
        if name.startswith('PG'):
            del os.environ[name]
    with tempfile.TemporaryDirectory(prefix='luma-', dir='/tmp') as socket:
        os.environ.update(PGHOST=socket, PGPORT='5432', PGDATABASE='luma', PGUSER='luma')
        data = root / 'db'
        subprocess.run(['initdb', '-D', data, '-U', 'bootstrap', '--auth-local=trust',
                        '--auth-host=reject', '--encoding=UTF8', '--locale=C'],
                       check=True, stdout=subprocess.DEVNULL)
        ctl = ['pg_ctl', '-D', data, '-w']
        subprocess.run(ctl + ['-o', f"-k {socket} -h '' -p 5432", '-l', root/'log', 'start'],
                       check=True, stdout=subprocess.DEVNULL)
        try:
            with psycopg.connect(user='bootstrap', dbname='postgres', autocommit=True) as admin:
                admin.execute('CREATE ROLE luma LOGIN')
                admin.execute('CREATE DATABASE luma')
            with psycopg.connect(user='bootstrap') as admin:
                admin.execute("""
                    REVOKE ALL ON DATABASE luma FROM PUBLIC;
                    GRANT CONNECT, TEMPORARY ON DATABASE luma TO luma;
                    GRANT USAGE, CREATE ON SCHEMA public TO luma
                """)
            yield socket
        finally:
            subprocess.run(ctl + ['-m', 'immediate', 'stop'], check=True, stdout=subprocess.DEVNULL)


def recover(point, root, scope, socket):
    # Verify the exact staged bytes fed to pg_restore, even during rotation.
    staged = root / point.name
    for source in archives.files_under(point):
        name = source.relative_to(point)
        if (str(name) not in ('manifest.json', 'database.dump')
                and not (scope == 'core' and len(name.parts) > 2
                         and name.parts[0] == 'files' and name.parts[1] in archives.ASSETS)):
            raise ValueError("Unexpected recovery file")
        target = staged / name
        target.parent.mkdir(parents=True, exist_ok=True)
        with source.open('rb') as src, target.open('xb') as out:
            shutil.copyfileobj(src, out)
    manifest = archives.verify(staged)
    if manifest['scope'] != scope:
        raise ValueError("Unexpected archive scope")
    if datetime.fromisoformat(manifest['created']) > datetime.now(timezone.utc):
        raise ValueError("Recovery point is in the future")
    with database() as db:
        if not 15 <= manifest['postgres'] // 10000 <= db.info.server_version // 10000:
            raise ValueError("Incompatible PostgreSQL version")
        if db.info.host != socket:
            raise RuntimeError("Unexpected restore target")
        if scope == 'core' and db.execute("""
            SELECT 1 FROM pg_namespace
            WHERE nspname NOT IN ('public', 'information_schema') AND NOT starts_with(nspname, 'pg_')
            UNION ALL SELECT 1 FROM pg_class WHERE relnamespace='public'::regnamespace LIMIT 1
        """).fetchone():
            raise RuntimeError("Expected an empty database")
    with psycopg.connect(host=socket, user='bootstrap') as admin:
        if not Path(admin.execute('SHOW data_directory').fetchone()[0]).samefile(root/'db'):
            raise RuntimeError("Unexpected restore target")
        if scope == 'ai':
            admin.execute('CREATE SCHEMA luma_ai AUTHORIZATION luma')
    selection = ['--schema=luma_ai'] if scope == 'ai' else []
    subprocess.run(['pg_restore', '--no-password', '--host', socket, '--dbname=luma', '--no-owner',
                    '--no-privileges', '--no-tablespaces', '--single-transaction', *selection,
                    staged/'database.dump'], check=True)
    if scope == 'ai':
        # A matching historical policy is not consent to restart the queue.
        # Keep every derived table, including leases and approvals, out of the
        # live namespace before any application connection can use it.
        with psycopg.connect(host=socket, user='bootstrap') as admin:
            admin.execute("ALTER SCHEMA luma_ai RENAME TO luma_quarantine")
    with database() as db:
        if dict(db.execute('SELECT extname, extversion FROM pg_extension')) != manifest['extensions']:
            raise ValueError("Incompatible extensions")
        if scope == 'core':
            for name in materials(manifest):
                check_material(db, staged / name)
    return manifest


def materials(manifest):
    return [name for name in manifest['files']
            if name.startswith('files/references/') and name.lower().endswith('.lumaref')]


def check_material(db, path):
    # Portable CosMaterial contains a shareable CosEntry and bytes, never a
    # local reference grant. Match the entire entry, not just its identifier.
    try:
        saved = json.loads(path.read_bytes())
        if (not isinstance(saved, dict) or set(saved) != {'entry', 'kind', 'source', 'digest', 'image'}
                or saved['kind'] not in ('立绘', '真人') or not isinstance(saved['source'], str)
                or not saved['source'].strip() or not people.valid_entry(saved['entry'])):
            raise ValueError
        image = base64.b64decode(saved['image'], validate=True)
        if not image or hashlib.sha256(image).digest() != base64.b64decode(saved['digest'], validate=True):
            raise ValueError
    except (ValueError, TypeError) as error:
        raise ValueError("Invalid .lumaref package or image digest") from error
    entry = saved['entry']
    if (not db.execute("SELECT to_regclass('public.cos_library')").fetchone()[0]
            or db.execute("SELECT entry FROM public.cos_library WHERE id=%s",
                          (entry['id'],)).fetchone() != (entry,)):
        raise ValueError("Missing or mismatched .lumaref catalog entry")


def check_core(db, manifest):
    db.execute("SET LOCAL statement_timeout = 0")
    for table in archives.AUTH_TABLES:
        exists = db.execute("SELECT to_regclass(%s)", ('public.' + table,)).fetchone()[0]
        if exists and db.execute(f"SELECT 1 FROM public.{table} LIMIT 1").fetchone():
            raise ValueError("Recovery point contains obsolete authorization")
    if any(db.execute("""
        SELECT to_regnamespace('luma_ai'), to_regnamespace('luma_quarantine'), to_regnamespace('luma_cache')
    """).fetchone()):
        raise ValueError("Core contains derived data")
    db.execute("DELETE FROM public.mac_cursors")
    db.execute("UPDATE public.nas_volume SET online=false")
    if db.execute("SELECT to_regclass('public.asset_references')").fetchone()[0]:
        for path, checksum in db.execute('SELECT path, sha256 FROM public.asset_references'):
            if not checksum or manifest['files'].get('files/' + path) != checksum:
                raise ValueError("Broken asset reference")
    if db.execute("""
        SELECT 1 FROM public.rating_events e
        WHERE id IS DISTINCT FROM (edit->>'id')::uuid
           OR photo IS DISTINCT FROM edit->>'photo' OR field IS DISTINCT FROM edit->>'field'
           OR EXISTS (SELECT FROM jsonb_array_elements_text(edit->'base') p
                      WHERE NOT EXISTS (SELECT FROM public.rating_events prior
                                        WHERE prior.id=p::uuid AND prior.photo=e.photo
                                          AND prior.field=e.field AND prior.revision<e.revision))
        LIMIT 1
    """).fetchone():
        raise ValueError("Broken rating history reference")
    groups = 0
    with db.cursor(name='browse') as photos:
        photos.execute("SELECT files FROM public.nas_groups WHERE state='ready'")
        for files, in photos:
            if not ratings.identity(files):
                raise ValueError("Missing browse identity")
            for file in files:
                path = Path(file['path'])
                if (path.is_absolute() or '..' in path.parts or str(path) != file['path']
                        or len(base64.b64decode(file['sha256'], validate=True)) != 32):
                    raise ValueError("Invalid browse reference")
            groups += 1
    events = db.execute("SELECT count(*) FROM public.rating_events").fetchone()[0]
    counts = Counter()
    with db.cursor(name='heads') as heads:
        heads.execute("""
            SELECT photo, array_agg(edit) FROM public.rating_events
            WHERE active AND field='rating' GROUP BY photo
        """)
        for _, edits in heads:
            values = {v for edit in edits for v in (edit['after']['choices'].values() or [0])}
            counts[str(next(iter(values))) if len(values) == 1 else 'conflict'] += 1
    custom = 0
    if db.execute("SELECT to_regclass('public.custom_poses')").fetchone()[0]:
        with db.cursor(name='poses') as versions:
            versions.execute("SELECT id,data FROM public.custom_poses")
            for key, item in versions:
                poses.validate(item)
                if str(key).upper() != item['id']:
                    raise ValueError("Broken pose version")
                custom += 1
    return dict(events=events, groups=groups, stars=counts, poses=custom, files=len(manifest['files']) - 1,
                materials=len(materials(manifest)))


def latest(backup, scope):
    return max(backup.glob(scope + '-*'), default=None, key=lambda p: archives.metadata(p)['created'])


def reviewed_results(db, core, ai, review, policy):
    rules = json.loads(review.read_bytes())
    if rules['core'] != core.name or rules['ai'] != ai.name:
        raise ValueError("Deletion and exclusion review is for a different snapshot")
    # The two dumps can agree and still predate a user-requested clear.
    if not policy or rules.get('currentPolicy') != policy:
        raise ValueError("Missing or changed current analysis policy")
    for field in ('versions', 'deleted', 'aiExcluded'):
        entries = rules[field]
        if not isinstance(entries, list) or any(not isinstance(e, str) or not e for e in entries):
            raise ValueError("Incomplete review")
        if field != 'versions' and any(Path(e).is_absolute() or '..' in Path(e).parts
                                       or str(Path(e)) != e for e in entries):
            raise ValueError("Expected normalized NAS paths")
    # This generic, single-file archive has no approved frame or vector
    # receipt. A review list cannot re-enable a retired recipe or bypass
    # the dedicated Gemma import checks.
    versions = [v for v in rules['versions']
                if not v.casefold().startswith(('semantic/', 'siglip', 'embeddinggemma'))]
    db.execute("SET LOCAL statement_timeout = 0")
    # Only this new table is searchable. Never copy old indexes or promote a schema.
    db.execute("""
        CREATE TEMP TABLE reviewed AS
        SELECT r.path, r.sha256, r.version, r.result
        FROM luma_quarantine.results_v1 r
        JOIN (SELECT f->>'path' AS path, f->>'sha256' AS sha256
              FROM public.nas_groups, jsonb_array_elements(files) f WHERE state='ready') ready
        USING (path, sha256)
        WHERE r.version = ANY(%s::text[])
    """, (versions,))
    folders = [row[0] for row in db.execute("SELECT folder FROM public.nas_exclusions WHERE ai")]
    ai_paths.prune(db, folders + rules['aiExcluded'], review=True, deleted=rules['deleted'])
    db.execute("CREATE INDEX ON pg_temp.reviewed(sha256, version)")
    return db.execute("SELECT count(*) FROM pg_temp.reviewed").fetchone()[0]


def run(backup, scratch, review):
    started = time.monotonic()
    report = dict(alert=None)
    try:
        point = latest(backup, 'core')
        if not point:
            raise ValueError("No core recovery point")
        with tempfile.TemporaryDirectory(dir=scratch) as tmp, cluster(Path(tmp)) as socket:
            manifest = recover(point, Path(tmp), 'core', socket)
            with database() as db:
                core = check_core(db, manifest)
            core.update(seconds=time.monotonic() - started, point=point.name)
            report.update(core=core, snapshot=manifest['created'])
            ai = latest(backup, 'ai')
            if ai:
                report['ai'] = dict(point=ai.name, available=0, state='quarantined')
                recovery = recover(ai, Path(tmp), 'ai', socket)
                report['ai']['snapshot'] = recovery['created']
                if recovery.get("policy") != manifest.get("policy"):
                    report["ai"]["reason"] = "Analysis permissions changed since backup"
                elif review:
                    with database() as db:
                        available = reviewed_results(db, point, ai, review, manifest.get('policy'))
                    report['ai'].update(state='reviewed', available=available)
                report['ai']['seconds'] = time.monotonic() - started
    except (OSError, KeyError, TypeError, ValueError, RuntimeError, psycopg.Error,
            subprocess.SubprocessError) as error:
        report['alert'] = str(error)
    report['seconds'] = time.monotonic() - started
    return report


def status(path):
    try:
        report = json.loads(path.read_bytes())
    except FileNotFoundError:
        return dict(alert='No drill yet', last_success=None)
    now = datetime.now(timezone.utc)
    if not report['alert'] and now - datetime.fromisoformat(report['checked']) > timedelta(days=8):
        report['alert'] = 'Restore drill overdue'
    for stage in [report, report.get('ai', {})]:
        if stage.get('snapshot'):
            age = now - datetime.fromisoformat(stage['snapshot'])
            stage['gap_seconds'] = int(age.total_seconds())
    return report


def check(args):
    path = args.scratch / '.restore.json'
    if args.action == 'status':
        return status(path)
    with (args.scratch / '.restore.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        old = status(path)
        now = datetime.now(timezone.utc)
        if args.action != 'run' and not old['alert']:
            age = now - datetime.fromisoformat(old['checked'])
            if timedelta(0) <= age < timedelta(days=7):
                return old
        report = run(args.backup, args.scratch, args.review)
        report['checked'] = now.isoformat()
        report['last_success'] = old['last_success'] if report['alert'] else now.isoformat()
        report.setdefault('snapshot', old.get('snapshot'))
        # A later failure must not erase the age of the last verified AI
        # snapshot. Never carry over its point, review decision or hit count.
        if report['alert'] and old.get('ai', {}).get('snapshot'):
            stage = report.setdefault('ai', dict(state='skipped', available=0))
            stage.setdefault('snapshot', old['ai']['snapshot'])
        with tempfile.NamedTemporaryFile(dir=args.scratch, delete=False) as tmp:
            tmp.write(json.dumps(report).encode())
        os.replace(tmp.name, path)
        return status(path)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['run', 'serve', 'scheduled', 'status'])
    parser.add_argument('--backup', type=Path, default=Path('/backup'))
    parser.add_argument('--scratch', type=Path, default=Path('/cache'))
    parser.add_argument('--review', type=Path)
    args = parser.parse_args()
    if args.review and args.action != 'run':
        parser.error("Use a fresh review with run only")
    while True:
        report = check(args)
        print(json.dumps(report), flush=True)
        if args.action != 'serve':
            raise SystemExit(int(bool(report['alert'])))
        time.sleep(3600)
