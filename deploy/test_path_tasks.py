"""End-to-end test for an isolated, empty Postgres and synthetic Unraid binds only."""
import asyncio
import base64
import os
from pathlib import Path
import secrets

from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

from ai_paths import parents
import ingest
import jobs
import path_disk
import path_tasks
import protection
import surface_store
from server import database
import webapp

ROOT = Path("/originals")
DATE = "2025-01-02"
DAY = "2025/" + DATE
FIXTURE = {
    "a/one.JPG": "disk2", "a/one.ARW": "disk1", "a/one.xmp": "cache",
    "a/clip.MPG": "cache", "a/clip.xml": "cache",
    "protected/two.JPG": "disk2", "a/conflict.JPG": "disk1", DAY + "/conflict.JPG": "disk2",
}


def snapshot(expected):
    result = {}
    for folder in {p.rpartition("/")[0] for p in expected}:
        entries = path_disk.call(list=folder)["files"]
        for name, entry in entries.items():
            path = folder + "/" + name
            assert path in expected and entry and entry[0] == expected[path], path
            stamp = ingest.stamp((ROOT / path).stat())
            assert path_disk.shared(entry[1], stamp), (path, entry, stamp)
            # ctime may change on rename. Device, inode, size and mtime must survive.
            result[path] = entry[0], entry[1][:4]
    assert result.keys() == expected.keys(), result
    return result


def projection(frame):
    return dict(origin="mac", profile=jobs.POSE_V4, frame=frame, pose={"bodies":[]})


def setup():
    if not __debug__ or os.getenv("LUMA_FIXTURE") != "isolated" or os.getenv("PGHOST") != "/pg":
        raise RuntimeError("Needs an isolated fixture")
    with database() as db:
        if db.execute("SELECT 1 FROM pg_tables WHERE schemaname IN ('public','luma_ai')").fetchone():
            raise RuntimeError("Needs an empty test database")
    if not os.statvfs(ROOT).f_flag & os.ST_RDONLY or set(path_disk.call(list="")["children"]) != {
            "2025", "a", "protected"}:
        raise RuntimeError("Wrong mount")
    before = snapshot(FIXTURE)
    assert {str(p.relative_to(ROOT)) for p in ROOT.rglob("*") if p.is_file()} == FIXTURE.keys()
    webapp.install()
    for _ in range(2):
        assert ingest.scan(ROOT, settle=0, require_mount=True)
    password = secrets.token_urlsafe(24)
    with database() as db:
        webapp.set_password(db, password)
        protection.exclude(db, "protected", False)
        jobs.install(db)
        jobs.install(db, jobs.POSE_PROFILE)
        revision, photo, files = db.execute("""
            SELECT revision,photo,files FROM public.nas_groups WHERE location='a/one' AND state='ready'
        """).fetchone()
        frame = protection.frame(photo, files)
        jobs.register_inputs(db, [("a/one", parents("a/one"), revision, frame)])
        jobs.register_inputs(db, [("a/one", parents("a/one"), revision, frame)], jobs.POSE_PROFILE)
        db.execute("""INSERT INTO luma_ai.jobs(profile,frame,location,revision)
                       VALUES (%s,%s,'a/one',%s)""", (jobs.POSE_V4, frame, revision))
        mesh = dict(faces=base64.b64encode(bytes(221244)), vertices=base64.b64encode(bytes(221268)))
        assert surface_store.save(db, revision, projection(frame), {"ray":[1,2]}, mesh)
        db.execute("""INSERT INTO luma_ai.jobs(profile,frame,location,revision,vector)
                       VALUES (%s,%s,'a/one',%s,%s)""", (jobs.PROFILE, frame, revision, b"fixture-result"))
    return before, password, frame


def check_index(one, two, frame):
    with database() as db:
        assert db.execute("SELECT count(*) FROM public.nas_groups WHERE state='ready'").fetchone() == (4,)
        row = db.execute(f"""
            SELECT i.location,i.parents,i.frame,g.files,g.photo,j.vector
              FROM {jobs.SEMANTIC_INPUTS} i
              JOIN public.nas_groups g USING(location,revision)
              JOIN luma_ai.jobs j USING(location,revision,frame)
              WHERE g.state='ready' AND j.vector IS NOT NULL
        """).fetchall()
        assert len(row) == 1, row
        location, folders, linked, files, photo, vector = row[0]
        assert (location, folders, linked, vector) == (one, parents(one), frame, b"fixture-result")
        assert protection.frame(photo, files) == frame
        rev, key, person, vertices, seal = db.execute("""
            SELECT i.revision,v.version,m.person,m.vertices,m.seal FROM luma_ai.pose_inputs i
            JOIN luma_ai.surface_views v USING(revision,frame)
            JOIN luma_ai.surface_meshes m USING(version) WHERE i.location=%s
        """, (one,)).fetchone()
        assert key == surface_store.version(rev, projection(frame))
        assert vertices == bytes(221268) and seal == surface_store.digest(key + person + vertices)
        assert {f["path"] for f in files} == {one + suffix for suffix in (".JPG", ".ARW", ".xmp")}
        revision, = db.execute("SELECT revision FROM public.nas_groups WHERE location=%s AND state='ready'",
                               (two,)).fetchone()
        assert protection.authorize(db, two, revision, protection.epoch(db)) is None
        assert db.execute("SELECT count(*) FROM luma_ai.jobs").fetchone() == (2,)


async def test_queue():
    before, password, frame = setup()
    app = web.Application(middlewares=[webapp.authorize])
    app.cleanup_ctx.append(path_tasks.lifecycle)
    app.add_routes([web.post("/login", webapp.login), web.post("/api/paths", path_tasks.api)])
    headers = {"Host": "127.0.0.1:8443", "Origin": "https://127.0.0.1:8443"}
    async with TestClient(TestServer(app)) as client:
        assert (await client.post("/api/paths", headers=headers, json={})).status == 401
        login = await client.post("/login", headers=headers, allow_redirects=False,
                                  data={"username": "admin", "password": password})
        assert login.status == 303
        cookies = {webapp.COOKIE: login.cookies[webapp.COOKIE].value}
        assert (await client.post("/api/paths", headers=headers, cookies=cookies, json={})).status == 403
        headers["X-Luma-Site"] = "2"
        batch = ""
        version = None

        async def send(action, status=200, **params):
            nonlocal version
            params.setdefault("version", version)
            response = await client.post("/api/paths", headers=headers, cookies=cookies,
                                         json=dict(action=action, id=batch, **params))
            assert response.status == status, (action, response.status, await response.text())
            result = await response.json()
            if status == 200:
                version = result["version"]
            return result

        async def wait(state):
            for _ in range(160):
                result = await send("status")
                if result["state"] == state:
                    return result
                assert result["state"] not in ("blocked", "failed"), result
                await asyncio.sleep(0.12)
            raise AssertionError(result)

        await send("scan", status=409, scope="..")
        batch = (await send("scan", fallback=DATE))["id"]
        preview = await wait("preview")
        assert preview["counts"].get("可整理") == 3 and preview["total"] == 5, preview
        assert snapshot(FIXTURE) == before
        one = next(r for r in preview["rows"] if "one.JPG" in r["names"])
        two = next(r for r in preview["rows"] if "two.JPG" in r["names"])
        assert one["dst"] == DAY and set(one["disks"]) == set(FIXTURE.values())
        assert two["dst"].startswith(DAY + "/") and two["rule"]
        assert (await send("select", n=one["n"], checked=True))["selected"] == 1
        await send("run", status=409, confirmed=True, version=preview["version"])
        assert (await send("clear"))["selected"] == 0
        assert (await send("all"))["selected"] == 3
        await send("run", status=409)
        # Block acquisition during the pause request so a fast worker cannot finish first.
        with database() as gate:
            gate.execute("SELECT pg_advisory_lock(260042)")
            await send("run", confirmed=True)
            await send("pause")
        await wait("paused")
        assert snapshot(FIXTURE) == before
        await send("resume")
        done = await wait("done")
        assert done["counts"].get("已整理") == 3, done

        def target(path):
            if "conflict" in path:
                return path
            folder = two["dst"] if path.startswith("protected/") else DAY + ("/video" if "clip." in path else "")
            return folder + "/" + Path(path).name

        assert snapshot({target(k): v for k, v in FIXTURE.items()}) == {target(k): v for k, v in before.items()}
        assert all(not (ROOT / p).exists() for p in FIXTURE if p != target(p))
        check_index(DAY + "/one", two["dst"] + "/two", frame)
        await send("undo", confirmed=True)
        undone = await wait("done")
        assert undone["counts"].get("已撤销") == 3, undone
        assert snapshot(FIXTURE) == before
        assert all(not (ROOT / target(p)).exists() for p in FIXTURE if p != target(p))
        check_index("a/one", "protected/two", frame)
    print("PASS: login, preview, collision, pause, resume, 3 groups on 3 disks, AI, mesh, exclusion, undo")


if __name__ == "__main__":
    asyncio.run(test_queue())
