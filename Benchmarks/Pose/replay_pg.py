"""Replay actual worker output. Invoke via deploy/test_pose_pg.sh --real-hmr only."""
import argparse
import asyncio
import base64
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import uuid

from aiohttp import ClientSession, MultipartReader, UnixConnector, web
from PIL import Image

from real_hmr import DEV, rtmpose, worker
import analysis_admin
import comparison
import gallery
import ingest
import jobs
import protection
import webapp
from server import database


async def web_projection(scratch, revision, token):
    # Use the actual middleware, Gallery and multipart endpoints, with a
    # test-only session in the disposable database. No TCP listener.
    os.environ.update(WEB_IP="127.0.0.1", WEB_PORT="8443")
    socket = str(scratch/"viewer.sock")
    app = web.Application(middlewares=[webapp.authorize], client_max_size=8192)
    app.add_routes(gallery.routes)
    runner = web.AppRunner(app, access_log=None)
    await runner.setup()
    try:
        await web.UnixSite(runner,socket).start()
        async with ClientSession(connector=UnixConnector(path=socket)) as client:
            base = "http://127.0.0.1:8443/api"
            headers = {"Cookie":webapp.COOKIE+"="+token, "Origin":"https://127.0.0.1:8443"}
            menu = base+"/people/"+str(revision)+"?pose=1"
            async with client.get(menu) as denied:
                assert denied.status == 401
            async with client.get(menu, headers=headers) as page:
                assert page.status == 200 and page.headers["Cache-Control"]=="no-store"
                items = (await page.json())["detected"]
            replies = {}
            for item in items:
                data = dict(revision=str(revision),choice=item["choice"])
                async with client.post(base+"/pose-comparison",json=data,headers=headers) as response:
                    assert response.status==200 and response.headers["Cache-Control"]=="no-store"
                    binding = response.headers["X-Luma-Binding"]
                    parts = MultipartReader.from_response(response)
                    first = await parts.next()
                    assert first.name=="projection"
                    projection = json.loads(await first.read())
                    second = await parts.next()
                    assert second.name=="photo" and second.filename=="frame.jpg"
                    photo = bytes(await second.read())
                    assert await parts.next() is None
                async with client.post(base+"/pose-comparison",json=dict(revision=str(revision),binding=binding),
                                       headers=headers) as response:
                    assert response.status==204
                replies[item["choice"]] = binding,projection,photo
            return replies
    finally:
        await runner.cleanup()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("samples", type=Path)
    parser.add_argument("vision", type=Path)
    parser.add_argument("cuda", type=Path)
    parser.add_argument("--pair", action="store_true")
    args = parser.parse_args()
    scratch = Path(os.environ["PGHOST"])
    if not (scratch.parent == Path("/private/tmp") and scratch.name.startswith("luma-pose.")
            and not scratch.is_symlink() and scratch.stat().st_uid == os.getuid()
            and scratch.stat().st_mode & 0o077 == 0 and os.environ.get("HOME") == str(scratch)
            and Path(os.environ["LUMA_JOB_ORIGINALS"]) == scratch/"originals"):
        raise RuntimeError("private temporary socket and photo root required")
    with database() as db:
        server = db.execute("SELECT inet_server_addr(), current_database(), current_user").fetchone()
        if server != (None, "luma", "luma") or db.info.host != str(scratch):
            raise RuntimeError("not the isolated test cluster")
        print("Private socket, PostgreSQL", db.info.server_version)
    name = "crowdpose-106848.jpg" if args.pair else "coco-000000000785.jpg"
    jpeg = rtmpose.verified(args.samples, name, DEV[name])
    v1,v2,v4 = jobs.POSE_PROFILE,jobs.POSE_V2,jobs.POSE_V4
    inputs = {v1: args.vision/"v1", v2: args.vision/"v2", v4: args.cuda}
    records = {v: jobs.validate_pose(json.loads((folder/(name+".json")).read_bytes()),v)
               for v,folder in inputs.items()}
    pixels = worker.decode(jpeg, pose=True)
    assert records[v4]["digest"] == base64.b64encode(hashlib.sha256(pixels.tobytes()).digest()).decode()
    assert jobs.same_pixels(records[v1],records[v2])
    root = scratch/"originals"
    root.mkdir()
    (root/name).write_bytes(jpeg)
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    webapp.install()
    device, token = str(uuid.uuid4()), str(uuid.uuid4())
    session = webapp.digest(token)

    def claim(db, profile, backend="mac"):
        return jobs.claim(db, device, dict(profile=profile, backend=backend, extensions=["jpg"]))

    with database() as db:
        db.execute("INSERT INTO public.web_sessions(digest,expires) VALUES(%s,now()+interval '2 minutes')",
                   (session,))
        revision, = db.execute("SELECT revision FROM public.nas_groups WHERE state='ready'").fetchone()
        assert not jobs.enqueue_sam3d(db, revision)
        jobs.install(db, v1)
        jobs.enqueue(db, v1)
        assert jobs.pose_for_revision(db, revision) is None
        assert claim(db, v4, "cuda")["state"] == "waiting"
        assert jobs.enqueue_sam3d(db, revision) and not jobs.enqueue_sam3d(db, revision)
        assert not jobs.enqueue_pose_v2(db, revision)
        assert claim(db, v4)["state"] == "incompatible"
        frames = "SELECT j.frame " + jobs.current(v1) + " WHERE j.profile=%s AND g.revision=%s"
        analysis_admin.update(db,"hold",frames,(v1,revision))
        assert claim(db,v4,"cuda")["state"] == "waiting"
        analysis_admin.update(db,"resume",frames,(v1,revision))
        db.execute("UPDATE luma_ai.schedules SET mode='paused' WHERE profile=%s", (v1,))
        assert claim(db,v4,"cuda")["state"] == "paused"
        db.execute("UPDATE luma_ai.schedules SET mode='balanced',sample=1 WHERE profile=%s", (v1,))
        old = claim(db,v4,"cuda")
        assert old["state"] == "leased" and claim(db,v4,"cuda")["state"] == "paused"
        db.execute("UPDATE luma_ai.jobs SET expires=now()-interval '1 second' WHERE profile=%s",(v4,))
        assert jobs.submit(db, device, dict(profile=v4,lease=old["lease"],pose=records[v4]))["state"] == "stale"
        db.execute("UPDATE luma_ai.schedules SET sample=NULL WHERE profile=%s", (v1,))
    print("PASS explicit approval, single revision, hold, quota, expiry and CUDA only")

    with database() as db:
        for profile in (v1,v2):
            if profile==v2:
                assert jobs.enqueue_pose_v2(db,revision)
            job = claim(db,profile)
            assert job["state"]=="leased"
            payload = dict(profile=profile, lease=job["lease"], pose=records[profile])
            assert jobs.submit(db,device,payload)["state"]=="accepted"
            assert jobs.pose_for_revision(db,revision)["profile"] == profile
        old_binding,_,_ = comparison.read(db,dict(revision=str(revision)),session)
        job = claim(db,v4,"cuda")
        assert job["state"]=="leased" and job["lease"]!=old["lease"]
        assert jobs.read(db,device,dict(profile=v2,lease=job["lease"],offset=0))["state"]=="stale"

        class Client:
            def call(self,operation,fields):
                assert fields["lease"] == job["lease"] and fields["profile"] == v4
                return {"jobs.input":jobs.read, "jobs.submit":jobs.submit}[operation](db,device,fields)

        def replay(data):
            # No inference here. Only the exact JPEG processed on the GPU
            # can receive its preserved result from the isolated worker run.
            assert data == jpeg
            return records[v4]

        assert worker.process(Client(),replay,job,lambda:False,profile=v4)=="accepted"
        assert jobs.submit(db,device,dict(profile=v4,lease=job["lease"],pose=records[v4]))["state"]=="accepted"
    print("PASS frozen v1/v2, verified binary input, CUDA result and idempotent submit")

    replies = asyncio.run(web_projection(scratch,revision,token))
    print("PASS authenticated Unix HTTP menu, multipart response and heartbeat")
    with database() as db:
        result = jobs.pose_for_revision(db,revision)
        assert result["profile"]==v4 and result["pose"]==records[v4]
        request = dict(revision=str(revision))
        binding,_,_ = comparison.read(db,request,session)
        assert binding != old_binding
        try:
            comparison.read(db,dict(request, binding=old_binding),session)
        except comparison.web.HTTPConflict:
            pass
        else:
            raise AssertionError("old comparison handle must expire")
        items = comparison.detected_choices(result["pose"],[],binding)["detected"]
        assert len(items) == len(replies) == (2 if args.pair else 1)
        projections = []
        for item in items:
            choice = item["choice"]
            _, projection, upright = comparison.read(db,dict(request, binding=binding, choice=choice),session)
            assert (binding,projection,upright)==replies[choice]
            source, = [b for b in records[v4]["bodies"] if b["joints"] == projection["joints"]]
            assert projection["guide"] == source["guide"]
            assert projection.get("direction",{}).get("turn") == source.get("turn")
            with Image.open(io.BytesIO(upright)) as image:
                assert image.size==pixels.size and not image.getexif()
            projections.append(projection)
        bound = json.loads(subprocess.check_output(["node",str(Path(__file__).with_name("bind_hmr.cjs"))],
                                                   input=json.dumps(projections).encode()))
        assert len(bound)==len(items)
        if args.pair:
            assert sum("direction" in p for p in projections)==1
            assert bound[0]["hybrid"]["projected"]!=bound[1]["hybrid"]["projected"]
            assert all(b["hybrid"]["original"]==0 for b in bound)
            print("PASS separate people, one turn, no false original chains")
        else:
            assert bound[0]["hybrid"]["original"] > 0
        db.execute("UPDATE luma_ai.jobs SET pose='{}' WHERE profile=%s",(v4,))
        assert jobs.pose_for_revision(db,revision)["profile"]==v2
        db.execute("UPDATE luma_ai.jobs SET pose='{}' WHERE profile=%s",(v2,))
        assert jobs.pose_for_revision(db,revision)["profile"]==v1
        db.rollback()
    print("PASS Web selection, upright JPEG, stale handle, original mesh binding, render and v2/v1 fallback")

    with database() as db:
        protection.head(db,writing=True)
        analysis_admin.update(db,"clear",frames,(v1,revision))
        assert not jobs.enqueue_sam3d(db,revision)
        assert jobs.pose_for_revision(db,revision) is None
        assert db.execute("SELECT profile,held,pose FROM luma_ai.jobs").fetchall()==[(v1,True,None)]
        db.rollback()
    with database() as db:
        protection.exclude(db,".",False)
        assert jobs.pose_for_revision(db,revision) is None
        assert db.execute("SELECT count(*) FROM luma_ai.jobs").fetchone()==(0,)
    print("PASS clear and exclusion across profiles")


if __name__=="__main__":
    main()
