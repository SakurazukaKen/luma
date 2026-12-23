"""Logical recovery points for the dedicated Luma database and durable assets."""
from datetime import datetime, timezone
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

import psycopg

from server import database


AUTH_TABLES = ('device_identity', 'device_invites', 'devices', 'web_sessions', 'web_admin', 'ai_receipts')
ASSETS = ('config', 'references', 'poses')


def files_under(root):
    if root.is_symlink():
        raise ValueError(f"Unexpected symbolic link: {root}")
    if root.is_dir():
        for item in root.iterdir():
            yield from files_under(item)
    elif root.is_file():
        yield root
    else:
        raise ValueError(f"Expected regular file: {root}")


def sync_directory(path):
    fd = os.open(path, os.O_DIRECTORY | os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def digest(stream, target=None):
    sha = hashlib.sha256()
    while chunk := stream.read(1024 * 1024):
        sha.update(chunk)
        if target:
            target.write(chunk)
    if target:
        target.flush()
        os.fsync(target.fileno())
    return sha.hexdigest()


def metadata(point):
    if point.is_symlink() or (point / 'manifest.json').is_symlink():
        raise ValueError("Linked archive")
    raw = (point / 'manifest.json').read_bytes()
    manifest = json.loads(raw)
    if (manifest['format'] != 1 or manifest['database'] != 'luma'
            or point.name != manifest['scope'] + '-' + hashlib.sha256(raw).hexdigest()):
        raise ValueError(f"Invalid recovery point: {point}")
    return manifest


def verify(point):
    """Return the versioned manifest only after checking every archived byte."""
    files = {str(path.relative_to(point)) for path in files_under(point)}
    manifest = metadata(point)
    if files != set(manifest['files']) | {'manifest.json'} or 'database.dump' not in manifest['files']:
        raise ValueError(f"Invalid recovery point: {point}")
    for name, expected in manifest['files'].items():
        with (point / name).open('rb') as src:
            if digest(src) != expected:
                raise ValueError(f"Checksum mismatch: {name}")
    subprocess.run(['pg_restore', '--file', os.devnull, point / 'database.dump'], check=True)
    return manifest


def export_database(point, scope):
    with database() as db:
        if scope == 'ai' and not db.execute("SELECT to_regnamespace('luma_ai')").fetchone()[0]:
            return None
        extensions = dict(db.execute("SELECT extname, extversion FROM pg_extension"))
        # Read the policy lineage and the exported snapshot in one statement.
        # A later restore must not mix pre-clear AI with a post-clear core.
        if db.execute("SELECT to_regclass('public.ai_policy')").fetchone()[0]:
            snapshot, policy = db.execute("""
                SELECT pg_export_snapshot(), (SELECT token::text FROM public.ai_policy ORDER BY epoch DESC LIMIT 1)
            """).fetchone()
        else:
            snapshot, = db.execute("SELECT pg_export_snapshot()").fetchone()
            policy = None
        command = ['pg_dump', '-Fc', '--no-password', '--no-owner', '--no-privileges',
                   '--host', db.info.host, '--port', str(db.info.port), '--username', 'luma',
                   '--dbname', 'luma', '--snapshot', snapshot]
        if scope == 'ai':
            command += ['--schema=luma_ai']
        else:
            command += ['--exclude-schema=luma_ai', '--exclude-schema=luma_quarantine', '--exclude-schema=luma_cache']
            command += ['--exclude-table-data=public.' + table for table in AUTH_TABLES]
        with subprocess.Popen(command, stdout=subprocess.PIPE) as process:
            with process.stdout, (point / 'database.dump').open('xb') as out:
                checksum = digest(process.stdout, out)
            if process.wait():
                raise RuntimeError("pg_dump failed")
        return dict(database='luma', postgres=db.info.server_version, extensions=extensions, policy=policy,
                    files={'database.dump': checksum})


def retention(history, scope, trigger):
    newest = sorted(history, key=history.get, reverse=True)
    if trigger != 'scheduled':
        return set(newest[:2])
    keep = set()
    for count, bucket in [(7 if scope == 'core' else 0, lambda t: t.date()),
                          (4, lambda t: t.isocalendar()[:2]),
                          (3, lambda t: (t.year, t.month))]:
        covered = set()
        for point in newest:
            key = bucket(history[point])
            if len(covered) < count and key not in covered:
                keep.add(point)
                covered.add(key)
    return keep


class Archives:
    def __init__(self, data, backup, check_mount):
        self.data = data
        self.backup = backup
        self.check_mount = check_mount

    def status(self, now):
        try:
            report = json.loads((self.data / '.archives.json').read_bytes())
        except FileNotFoundError:
            report = dict(checked=None, alert='No backup checks yet', last_success={'core': None, 'ai': None})
        if report['checked'] and not report['alert']:
            age = (now - datetime.fromisoformat(report['checked'])).total_seconds()
            if age > 3600 or age < 0:
                report['alert'] = 'Backup checks stale, inspect archives service'
        report['gap_seconds'] = {
            key: int((now - datetime.fromisoformat(value)).total_seconds()) if value else None
            for key, value in report['last_success'].items()
        }
        return report

    def run(self, trigger, now):
        now = now.astimezone(timezone.utc)
        with (self.data / '.archives.lock').open('a') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            report = self.status(now)
            del report['gap_seconds']
            report.update(checked=now.isoformat(), alert=None)
            try:
                self.archive(trigger, now, report['last_success'])
                self.record_usage(now)
            except (OSError, RuntimeError, ValueError, KeyError, subprocess.SubprocessError, psycopg.Error) as error:
                report['alert'] = str(error)
            with tempfile.NamedTemporaryFile(dir=self.data, delete=False) as tmp:
                tmp.write(json.dumps(report).encode())
            os.replace(tmp.name, self.data / '.archives.json')
            return self.status(now)

    def record_usage(self, now):
        # Publish only aggregate bytes. Web has no mount of /backup or /data.
        sizes = {'core': 0, 'ai': 0}
        for point in self.backup.iterdir():
            if re.fullmatch(r'(core|ai)-[0-9a-f]{64}', point.name):
                sizes[point.name.split('-')[0]] += sum(f.stat().st_size for f in files_under(point))
        with database() as db:
            db.execute("""
                CREATE TABLE IF NOT EXISTS public.backup_usage(
                    singleton boolean PRIMARY KEY CHECK(singleton), checked timestamptz, core bigint, ai bigint)
            """)
            db.execute("""
                INSERT INTO public.backup_usage VALUES(true,%s,%s,%s)
                ON CONFLICT(singleton) DO UPDATE SET checked=excluded.checked,core=excluded.core,ai=excluded.ai
            """, (now, sizes['core'], sizes['ai']))

    def archive(self, trigger, now, success):
        self.check_mount()
        if shutil.disk_usage(self.backup).free < 16 * 1024 * 1024:
            raise OSError("Insufficient HDD space")
        scopes = ('core', 'ai') if trigger == 'scheduled' else ('core',)
        for scope in scopes:
            history = {}
            for point in self.backup.iterdir():
                if re.fullmatch(scope + '-[0-9a-f]{64}', point.name):
                    info = metadata(point)
                    if not success[scope] or success[scope] < info['created']:
                        success[scope] = info['created']
                    if info['trigger'] == trigger:
                        history[point] = datetime.fromisoformat(info['created'])
            if history and max(history.values()) > now:
                raise ValueError('Check system clock before rotating backups')
            if trigger == 'scheduled' and history:
                last = max(history.values())
                if last.date() == now.date() or (scope == 'ai' and last.isocalendar()[:2] == now.isocalendar()[:2]):
                    continue
            published = self.publish(scope, trigger, now)
            if published:
                success[scope] = now.isoformat()
                history[published] = now
                for expired in history.keys() - retention(history, scope, trigger):
                    verify(expired)
                    self.check_mount()
                    shutil.rmtree(expired)

    def publish(self, scope, trigger, now):
        with tempfile.TemporaryDirectory(prefix='.luma-pending-', dir=self.backup) as tmp:
            point = Path(tmp) / 'pending'
            point.mkdir(mode=0o700)
            manifest = export_database(point, scope)
            if not manifest:
                return None
            manifest.update(format=1, scope=scope, trigger=trigger, created=now.isoformat())
            directories = {point}
            for folder in (ASSETS if scope == 'core' else ()):
                root = self.data / folder
                if root.exists() or root.is_symlink():
                    for source in files_under(root):
                        name = 'files/' + str(source.relative_to(self.data))
                        destination = point / name
                        destination.parent.mkdir(parents=True, exist_ok=True)
                        parent = destination.parent
                        while parent not in directories:
                            directories.add(parent)
                            parent = parent.parent
                        with source.open('rb') as src, destination.open('xb') as out:
                            before = os.fstat(src.fileno())
                            manifest['files'][name] = digest(src, out)
                            after = source.stat()
                            if not os.path.samestat(before, after) or before.st_ctime_ns != after.st_ctime_ns:
                                raise OSError(f"Asset changed during backup: {source}")
            raw = json.dumps(manifest, sort_keys=True).encode()
            with (point / 'manifest.json').open('xb') as stream:
                stream.write(raw)
                stream.flush()
                os.fsync(stream.fileno())
            for directory in directories:
                sync_directory(directory)
            staged = Path(tmp) / (scope + '-' + hashlib.sha256(raw).hexdigest())
            point.rename(staged)
            verify(staged)
            self.check_mount()
            published = staged.rename(self.backup / staged.name)
            sync_directory(self.backup)
            return published


def check_pool(backup, ssd):
    if any(backup.stat().st_dev == path.stat().st_dev for path in ssd):
        raise OSError("Use a separate HDD filesystem for /backup")
    mounts = {line.split()[4] for line in Path('/proc/self/mountinfo').read_text().splitlines()}
    for path in [backup, *ssd]:
        if str(path) not in mounts or path.is_symlink():
            raise OSError(f"Missing bind mount: {path}")
    marker = backup / '.luma-backup'
    if marker.is_symlink() or not marker.is_file():
        raise OSError("Check missing HDD or /backup/.luma-backup marker")
    if not os.access(backup, os.R_OK | os.W_OK | os.X_OK):
        raise PermissionError(f"Check writable HDD mount /backup for UID {os.getuid()}")


if __name__ == '__main__':
    import argparse
    import time

    parser = argparse.ArgumentParser()
    parser.add_argument('action', choices=('scheduled', 'manual', 'pre-upgrade', 'status', 'serve'))
    action = parser.parse_args().action
    data, backup = Path('/data'), Path('/backup')
    store = Archives(data, backup, lambda: check_pool(backup, [data, Path('/cache'), Path('/models')]))
    while True:
        now = datetime.now(timezone.utc)
        if action == 'status':
            report = store.status(now)
        else:
            report = store.run('scheduled' if action == 'serve' else action, now)
        print(json.dumps(report), flush=True)
        if action != 'serve':
            raise SystemExit(1 if report['alert'] else 0)
        time.sleep(900)
