"""One selected projection and an ephemeral upright copy of its verified input."""
import asyncio
import base64
import hashlib
import io
import json
import math
import os
import re

from aiohttp import MultipartWriter, web
from PIL import Image, ImageOps

import job_input
import jobs
import people
import protection
import surface_store
from surface_store import assignments, bounds, overlaps
from server import database


def marker(*fields):
    return hashlib.sha256(json.dumps(fields, sort_keys=True).encode()).hexdigest()


def choices(session, revision, frame, edits):
    # Only transient handles cross into the viewer. Changing any subject's
    # saved version (including a move or role change) invalidates the menu.
    versions = {row["id"]: row["version"] for row in edits}
    page = marker(session, revision, frame, versions)
    return {row["id"]: marker(page, row["id"]) for row in edits
            if row["person"]["role"] in ("primary", "secondary")}


def binding_for(session, revision, epoch, frame, edits, result):
    # Even an all-anonymous menu changes when an ignored region is edited.
    versions = {row["id"]: row["version"] for row in edits}
    return marker(session, revision, epoch, frame, versions, result)


def position(body, width, height):
    # Same geometric prerequisites as PoseComparison and PoseModel.fromPhoto.
    # Never promote a low confidence point to visible or use it as an identity.
    joints = body["joints"]
    if "guide" in body:
        # Only validated v4 estimates. Never used by assignments() or bounds().
        rays = body["guide"]
        return width*(rays["leftShoulder"][0] + rays["rightShoulder"][0])/2
    pixels = {k: (p["x"]*width, p["y"]*height) for k, p in joints.items() if p["confidence"] >= .1}

    def midpoint(a, b):
        if a in pixels and b in pixels:
            return ((pixels[a][0]+pixels[b][0])/2, (pixels[a][1]+pixels[b][1])/2)

    neck = midpoint("leftShoulder", "rightShoulder")
    hips = midpoint("leftHip", "rightHip")
    known = {k for k, p in joints.items() if p["visibility"] == "visible"}
    hips_known = {"leftHip", "rightHip"} <= known
    waist = hips if hips_known or (hips and "root" not in known) else pixels.get("root")
    if not neck:
        return None
    left, right = pixels["leftShoulder"], pixels["rightShoulder"]
    if not waist:
        # Close crop with the projected waist near or beyond the lower
        # edge. Pass only the original joints, never a fabricated hip.
        span, across = math.dist(left, right), abs(left[0]-right[0])
        if any(k in pixels for k in ("leftKnee", "rightKnee", "leftAnkle", "rightAnkle")):
            return None
        if "nose" in known and min(joints[s+"Shoulder"]["confidence"] for s in ("left","right")) >= .3:
            head = math.dist(pixels["nose"], neck)
            if (head >= max(12, span) and across >= .08*head and neck[1]-pixels["nose"][1] > .6*head and
                    neck[1] + head*(.52/.195) >= .9*height and
                    any(.5*head < math.dist(pixels[s+"Elbow"], pixels[s+"Shoulder"]) < 2.6*head
                        for s in ("left","right") if joints.get(s+"Elbow", {}).get("confidence", 0) >= .3)):
                return neck[0]
        if span < 12 or across < .5*span or neck[1] + across*(.52/.36) < .9*height:
            return None
        support = sum(.1*span < math.dist(pixels[k], neck) < 1.8*span
                      for k in ("nose", "leftElbow", "rightElbow")
                      if k in pixels and (k != "nose" or pixels[k][1] < neck[1]))
        return neck[0] if support >= 2 else None
    torso = math.dist(neck, waist)
    area = abs((left[0]-right[0])*(neck[1]-waist[1]) - (left[1]-right[1])*(neck[0]-waist[0]))
    if torso < 12*.52 or area < torso:
        return None
    if not ({"leftShoulder", "rightShoulder"} <= known and (hips_known or "root" in known)):
        support = sum(.04*torso < math.dist(pixels[k], waist if k.endswith("Knee") else neck) < 1.5*torso
                      for k in ("nose", "leftElbow", "rightElbow", "leftKnee", "rightKnee") if k in pixels)
        if support < 2 or area < .08*torso*torso or math.dist(left, right) > 1.6*torso:
            return None
    return neck[0]


def detections(pose, edits, binding):
    # Detection indices are scoped to this exact, rechecked analysis result.
    matched, hidden = assignments(pose, edits)
    available = []
    for index, body in enumerate(pose["bodies"]):
        if index in hidden:
            continue
        x = position(body, pose["width"], pose["height"])
        if x is not None:
            available.append((x, index, body))
    return {marker(binding, "detected", index): (matched.get(index), body) for _, index, body in sorted(available)}


def current_pose(db, revision):
    # The Web SAM menu never falls back to Vision when v4 has no usable body.
    return jobs.pose_for_revision(db, revision, sam_only=True)


def detected_choices(pose, edits, binding):
    bodies = detections(pose, edits, binding)
    return dict(comparison={subject: handle for handle, (subject, _) in bodies.items() if subject is not None},
                detected=[dict(choice=handle, number=n) for n, handle in enumerate(bodies, start=1)])


def projection(pose, edits, menu, selected, binding=None):
    # Match SubjectPose.swift in pixel space. Both sides must be unique.
    w, h = pose["width"], pose["height"]
    def project(body):
        result = dict(width=w, height=h, joints=body["joints"])
        if "guide" in body:
            result["guide"] = body["guide"]
            if "turn" in body:
                result["direction"] = dict(turn=body["turn"])
        return result

    if selected not in menu.values():
        direct = detections(pose, edits, binding).get(selected) if binding else None
        if not direct:
            raise web.HTTPConflict()
        selected = dict(project(direct[1]), allowEstimate=True)
        if direct[0] is not None:
            selected["subjectBox"] = next(row["person"]["box"] for row in edits if row["id"] == direct[0])
        return selected
    matched, _ = assignments(pose, (row for row in edits if row["id"] in menu))
    for index, key in matched.items():
        if menu[key] == selected:
            return project(pose["bodies"][index])
    return None


def camera_primary(image):
    # Match Semantic/rtmpose.py. The Web container does not ship inference code.
    # Stay on frame zero. Never select a stereo view, gain map or preview.
    if image.format != "MPO" or image.n_frames != 2 or image.tell() != 0:
        return False
    primary, preview = image.mpinfo[0xB002]
    main, thumb = primary["Attribute"], preview["Attribute"]
    return (main["MPType"] == "Baseline MP Primary Image" and main["RepresentativeImageFlag"]
            and thumb["MPType"] in ("Large Thumbnail (Full HD Equivalent)", "Large Thumbnail (VGA Equivalent)")
            and not thumb["RepresentativeImageFlag"])


def upright(member, fd, width, height):
    # A separately decoded RAW (different active area or embedded preview)
    # cannot stand in for the worker's image, even at the same aspect ratio.
    extension = member["path"].rpartition(".")[2].lower()
    if extension not in jobs.WORKER_FORMATS:
        raise ValueError
    with os.fdopen(os.dup(fd), "rb") as file:
        if hashlib.file_digest(file, "sha256").digest() != base64.b64decode(member["sha256"], validate=True):
            raise ValueError
        file.seek(0)
        formats = ("TIFF",) if extension in ("tif", "tiff") else ("JPEG", "PNG")
        with Image.open(file, formats=formats) as image:
            if (image.getexif().get(274, 1) not in range(1, 9)
                    or getattr(image, "is_animated", False) and not camera_primary(image)):
                raise ValueError
            ImageOps.exif_transpose(image, in_place=True)
            scale = min(1, 2560/max(image.size))
            if (max(width, height) != min(2560, max(image.size)) or
                    abs(image.width*scale-width) >= 1 or abs(image.height*scale-height) >= 1):
                raise ValueError
            if image.has_transparency_data:
                # Dropping alpha directly exposes hidden RGB values.
                rgba = image.convert("RGBA")
                pixels = Image.new("RGB", image.size)
                pixels.paste(rgba, mask=rgba.getchannel("A"))
            else:
                pixels = image if image.mode == "RGB" else image.convert("RGB")
            out = pixels.resize((width, height), Image.Resampling.LANCZOS)
    out.info.clear()
    data = io.BytesIO()
    out.save(data, "JPEG", quality=92)
    return data.getvalue()


def selection(db, data, session, *, require_detection=False):
    revision = int(data["revision"])
    result = current_pose(db, revision)
    if not result and not require_detection:
        # Older annotation links can still open their original non-SAM
        # projection. They never authorize a mesh or create SAM menu handles.
        result = jobs.pose_for_revision(db, revision)
    if not result:
        raise web.HTTPNotFound()
    location, photo, files = db.execute(
        "SELECT location, photo, files FROM public.nas_groups WHERE revision=%s", (revision,)).fetchone()
    # A paired annotation can survive an EXIF edit. The lease is always
    # tied to the full, exact SHA-256 of the current input instead.
    frame = people.frame(photo, files)
    if result["frame"] != protection.frame(photo, files):
        raise web.HTTPConflict()
    db.execute("SELECT pg_advisory_xact_lock(260069)")
    edits = [edit for edit, in db.execute("""
        SELECT edit FROM public.people_events WHERE active AND frame=%s
    """, (frame,))]
    menu = choices(session, revision, frame, edits)
    # This comparison marker conveys no authority. Always repeat the
    # live checks first, even on a heartbeat without an image request.
    epoch = protection.epoch(db)
    binding = binding_for(session, revision, epoch, frame, edits, result)
    if data.get("binding", binding) != binding:
        raise web.HTTPConflict()
    chosen = None
    if "choice" in data:
        choice = data["choice"]
        if require_detection and choice in menu.values():
            # A legacy annotation handle alone cannot select an ambiguous
            # detection or reveal a body covered by an ignored region.
            subject = next(key for key, handle in menu.items() if handle == choice)
            choice = detected_choices(result["pose"], edits, binding)["comparison"].get(subject)
        if choice:
            chosen = projection(result["pose"], edits, menu, choice, binding)
    return binding, chosen, (location, revision, result["frame"], epoch), result


def verify_session(db, session):
    # A logout or password reset may have completed during decoding.
    if not db.execute("""
        SELECT 1 FROM public.web_sessions WHERE digest=%s AND expires>clock_timestamp() FOR SHARE
    """, (session,)).fetchone():
        raise web.HTTPUnauthorized()


def read(db, data, session):
    binding, chosen, source, result = selection(db, data, session)
    jpeg = None
    if chosen:
        # Annotation menus have no pose version. Only this verified
        # projection can explain a missing guide for the chosen person.
        if result["profile"] == jobs.POSE_V4:
            if "focal35" in result:
                chosen["focal35"] = result["focal35"]
            if not surface_store.unique_guide(result["pose"], chosen.get("guide")):
                chosen["surfaceUnavailable"] = "guide"
            else:
                chosen["surfaceCached"] = surface_store.load(db, source[1], result, chosen["guide"]) is not None
                if not chosen["surfaceCached"] and result.get("origin") == "mac":
                    chosen["surfaceUnavailable"] = "mac"
        with job_input.source(db, *source) as (member, fd):
            if (result.get("origin") == "mac"
                    and member["path"].rpartition(".")[2].lower() not in jobs.WORKER_FORMATS):
                chosen["photoUnavailable"] = True
            else:
                jpeg = upright(member, fd, chosen["width"], chosen["height"])
    verify_session(db, session)
    return binding, chosen, jpeg


def valid(data):
    if (not isinstance(data, dict) or not isinstance(data.get("revision"), str)
            or not re.fullmatch("[1-9][0-9]{0,17}", data["revision"])):
        return False
    handles = set(data)-{"revision"}
    return bool(handles and handles <= {"binding", "choice"} and all(
        isinstance(data[key], str) and re.fullmatch("[a-f0-9]{64}", data[key]) for key in handles))


def check_save(db, request):
    # Optional for standalone, custom poses. Never append the proof to a
    # saved version or sync record. The lock lasts until the save commits.
    header = request.headers.get("X-Luma-Comparison")
    if header is not None:
        check = json.loads(header)
        if not valid(check) or "choice" in check:
            raise web.HTTPBadRequest()
        read(db, check, request["session"])


decoder = asyncio.Semaphore(1)
SURFACE = web.AppKey("pose-surface")


async def compare(request):
    if request.content_type != "application/json":
        raise web.HTTPUnsupportedMediaType()
    try:
        data = await request.json()
        if not valid(data):
            raise web.HTTPBadRequest()
    except ValueError:
        raise web.HTTPBadRequest()

    def fetch():
        with database() as db:
            return read(db, data, request["session"])

    try:
        async with decoder:
            if not request.transport:
                raise web.HTTPServiceUnavailable()
            binding, chosen, jpeg = await asyncio.to_thread(fetch)
    except (OSError, ValueError, Image.DecompressionBombError):
        raise web.HTTPConflict()
    if "choice" not in data:
        return web.Response(status=204)
    if relay := request.app.get(SURFACE):
        relay.selected(request["session"], dict(data, binding=binding))
    headers = {"Cache-Control": "no-store", "X-Luma-Binding": binding}
    if not chosen:
        # A menu is still visible even when this person could not be
        # identified. Keep its authorization checks active until closed.
        return web.Response(status=422, headers=headers)
    body = MultipartWriter("form-data")
    body.append(json.dumps(chosen)).set_content_disposition("form-data", name="projection")
    if jpeg is not None:
        body.append(jpeg, {"Content-Type": "image/jpeg"}).set_content_disposition(
            "form-data", name="photo", filename="frame.jpg")
    return web.Response(body=body, headers=headers)
