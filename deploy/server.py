from contextlib import contextmanager
import hashlib
import secrets
import tempfile
from pathlib import Path
import os
import sys


def check_target():
    if os.getenv("PGDATABASE", "luma") != "luma" or os.getenv("PGUSER", "luma") != "luma":
        sys.exit("Use PGDATABASE=luma and PGUSER=luma only")


@contextmanager
def database():
    import psycopg

    check_target()
    with psycopg.connect(host=os.environ["PGHOST"], dbname="luma", user="luma",
                            connect_timeout=5, options="-c search_path=pg_catalog -c statement_timeout=5000") as db:
        if db.info.server_version < 150000:
            raise RuntimeError("Upgrade Luma to PostgreSQL 15+")
        role, schema, temporary, extension = db.execute("""
            SELECT current_database()='luma' AND current_user='luma'
                AND NOT (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)
                AND NOT EXISTS (SELECT FROM pg_auth_members WHERE member=r.oid),
                has_schema_privilege('public','CREATE') AND has_schema_privilege('public','USAGE')
                AND NOT current_setting('transaction_read_only')::boolean,
                has_database_privilege(current_database(), 'TEMPORARY'),
                EXISTS (SELECT FROM pg_extension WHERE extname='plpgsql')
            FROM pg_roles r WHERE rolname=session_user
        """).fetchone()
        if not role:
            raise RuntimeError("Use dedicated luma LOGIN without memberships, SUPERUSER, CREATEDB, CREATEROLE, REPLICATION or BYPASSRLS")
        if not schema:
            raise RuntimeError("Use writable luma DB and GRANT USAGE, CREATE ON SCHEMA public TO luma")
        if not temporary:
            raise RuntimeError("For scans, GRANT TEMPORARY ON DATABASE luma TO luma")
        if not extension:
            raise RuntimeError("Ask administrator to install plpgsql in luma")
        yield db


INVITE_SECONDS = 600


def device_invitation(db, pin, role):
    code = secrets.token_urlsafe(32)
    db.execute("DELETE FROM public.device_invites WHERE expires <= clock_timestamp()")
    db.execute("""
        INSERT INTO public.device_invites (digest,role,expires)
        VALUES (%s,%s,clock_timestamp() + make_interval(secs => %s))
    """, (hashlib.sha256(code.encode()).hexdigest(), role, INVITE_SECONDS))
    return f"luma1.{role}.{pin}.{code}"


def device_list(db):
    rows = db.execute("""
        SELECT id,name,role,last_seen AT TIME ZONE 'UTC',revoked IS NOT NULL
        FROM public.devices ORDER BY last_seen DESC,id
    """)
    return [dict(id=str(i), name=name, role=role, last_seen=seen.isoformat(timespec="microseconds")+"Z",
                 state="revoked" if revoked else "active") for i, name, role, seen, revoked in rows]


def revoke_device(db, identifier):
    return db.execute("""
        UPDATE public.devices SET revoked=clock_timestamp()
        WHERE id=%s AND revoked IS NULL
    """, (identifier,)).rowcount == 1


def check():
    check_target()
    if "--database-only" not in sys.argv:
        for name in ("originals", "lightroom", "models", "data", "cache"):
            path = Path("/") / name
            readonly = name in ("originals", "lightroom", "models")
            mode = "read-only" if readonly else "writable"
            try:
                if not path.is_dir() or not os.access(path, os.R_OK | os.X_OK):
                    raise OSError("missing directory or insufficient read/search permission")
                mounts = Path("/proc/self/mountinfo").read_text().splitlines()
                if not any(line.split()[4] == str(path) for line in mounts):
                    raise OSError("missing bind mount")
                if bool(os.statvfs(path).f_flag & os.ST_RDONLY) != readonly:
                    raise OSError("wrong mount mode")
                if not readonly:
                    with tempfile.NamedTemporaryFile(dir=path) as probe:
                        probe.write(b"Luma")
                        probe.flush()
            except OSError as error:
                sys.exit(f"Check {mode} mount {path} and UID {os.getuid()}: {error}")

    import psycopg
    try:
        with database():
            pass
    except (KeyError, RuntimeError, psycopg.Error) as error:
        sys.exit(f"Check PGHOST, port, luma password and CONNECT permission: {error}")
    print("Luma ready", flush=True)


if __name__ == "__main__":
    check()
    if len(sys.argv) == 1:
        from devices import serve
        serve()
    elif sys.argv[1:] == ["--check"]:
        import socket
        with socket.create_connection(("127.0.0.1", 7443), timeout=3):
            pass
