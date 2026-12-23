"""Read a single initial Argon2id verifier on stdin. Never replace an account."""
import base64
from pathlib import Path
import re
import sys


def read_verifier():
    raw = sys.stdin.buffer.read(128)
    match = re.fullmatch(rb"\$argon2id\$v=19\$m=65536,t=3,p=4\$([A-Za-z0-9+/]{22})\$([A-Za-z0-9+/]{43})\n?", raw)
    if not match or any(base64.b64encode(base64.b64decode(field + b"==")).rstrip(b"=") != field
                        for field in match.groups()):
        sys.exit("Invalid private admin verifier")
    return raw.rstrip(b"\n").decode("ascii")


if __name__ == "__main__":
    verifier = read_verifier()
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]) if "__file__" in globals() else "/app/deploy")
    from server import database

    with database() as db:
        row = db.execute("""
            INSERT INTO public.web_admin(singleton,password) VALUES(true,%s)
            ON CONFLICT DO NOTHING RETURNING singleton
        """, (verifier,)).fetchone()
        if not row:
            sys.exit("Admin already initialized")
