"""Two native Macs and the real device service, all on one temporary host."""
import base64
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

from device_client import DeviceClient
from device_scenario import admin
from rating_scenario import edit
from server import database
from web_scenario import check_isolation
from web import size


def seed(count):
    with database() as db:
        db.execute("INSERT INTO public.nas_volume VALUES(true,0,0,true)")
        for start in range(0, count, 10000):
            db.execute("""
                INSERT INTO public.nas_groups(location,state,stamps,observed,files,photo)
                SELECT path,'ready','{}',0,
                       jsonb_build_array(jsonb_build_object('path',path||'.jpg','size',1,'sha256',photo)),
                       photo
                FROM (
                    SELECT 'a/'||lpad(i::text,6,'0') AS path,
                           encode(sha256(convert_to(i::text,'UTF8')),'base64') AS photo
                    FROM generate_series(%s::int,%s::int) i
                ) AS inventory
            """, (start, min(start + 10000, count) - 1))
            db.commit()
        db.execute("ANALYZE public.nas_groups")


def run():
    check_isolation()
    root = Path(os.environ["PGHOST"])
    count = int(sys.argv[1])
    if count not in (1000, 10000, 100000, 300000, 500000) or os.getenv("CFFIXED_USER_HOME") != str(root):
        raise SystemExit("Run via sh deploy/test_web.sh sync-scale [1000|10000|100000|300000|500000]")
    with subprocess.Popen([sys.executable, "-c", "from devices import serve; serve('127.0.0.1', 0)"],
                          stdout=subprocess.PIPE, text=True) as service:
        try:
            port = str(int(service.stdout.readline().split()[-1]))
            initial = size()
            seed(count)
            seeded = size()
            codes = "\n".join(admin("invite", "mac") for _ in range(2)) + "\n"
            report = subprocess.run([root / "sync", port, str(count), root], text=True,
                                    input=codes, stdout=subprocess.PIPE)
            if report.returncode != 0:
                raise SystemExit(report.stdout or "Native sync benchmark failed")
            data = json.loads(report.stdout)
            data.update(databaseBaseBytes=initial, inventoryBytes=seeded, databaseBytes=size(),
                        sqliteBytes={k: (root / k / "ratings.sqlite").stat().st_size for k in "ab"})
            if count == 1000:
                # An inconsistent primary identity must not accept a new rating
                # just because the digest still appears in the file list.
                mac = DeviceClient.pair("127.0.0.1", int(port), admin("invite", "mac"), "核对")
                photo = base64.b64encode(hashlib.sha256(b"0").digest()).decode()
                with database() as db:
                    db.execute("UPDATE public.nas_groups SET photo=NULL WHERE location='a/000000'")
                reply = mac.call("ratings.sync", {"edits": [edit(photo, 3)]})
                if reply["receipts"][0]["status"] != "unavailable":
                    raise SystemExit("Missing inventory identity accepted a rating")
            print(json.dumps(data, sort_keys=True))
        finally:
            service.terminate()


if __name__ == "__main__":
    run()
