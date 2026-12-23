"""One-time bootstrap for a new, isolated preview instance."""
from pathlib import Path
import re
import sys

from server import database


def admin():
    import webapp

    encoded = sys.stdin.buffer.read(128).strip()
    if not re.fullmatch(rb"\$argon2id\$v=19\$m=65536,t=3,p=4\$[A-Za-z0-9+/]{22}\$[A-Za-z0-9+/]{43}", encoded):
        sys.exit("Invalid private admin verifier")
    webapp.install()
    with database() as db:
        row = db.execute("""
            INSERT INTO public.web_admin(singleton,password) VALUES(true, %s)
            ON CONFLICT DO NOTHING RETURNING singleton
        """, (encoded.decode("ascii"),)).fetchone()
        if not row:
            sys.exit("Admin already initialized")


def photos():
    import ingest

    # Only the previously copied and read-back, immutable demo folder is mounted here.
    root = Path("/originals")
    for _ in range(2):
        if not ingest.scan(root, settle=0, require_mount=True):
            sys.exit("Missing read-only demo")
    with database() as db:
        ready = ingest.page(db, limit=0)["count"]
    if not ready or ready != len(list(root.glob("*.jpg"))):
        sys.exit("Unexpected demo inventory")
    print("Demo photos ready", ready)


if __name__ == "__main__":
    if sys.argv[1:] == ["admin"]:
        admin()
    elif sys.argv[1:] == ["photos"]:
        photos()
    else:
        sys.exit("Unknown action")
