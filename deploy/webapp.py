"""Single administrator for Luma Web. Only Caddy can reach the private socket."""
import argparse
import asyncio
from datetime import datetime, timezone
import getpass
import hashlib
import ipaddress
import json
import re
import os
from pathlib import Path
import secrets
import stat
import sys
from weakref import WeakSet

from aiohttp import web
from argon2 import PasswordHasher
from argon2.exceptions import VerifyMismatchError
from cryptography import x509
from cryptography.exceptions import InvalidSignature, UnsupportedAlgorithm
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.serialization import Encoding

from server import database, device_list, device_invitation, revoke_device, INVITE_SECONDS
import comparison
import dispatch_jobs
import face_groups
import gallery
from analysis_admin import analysis, selection_activity
import ingest
import ratings
import scheduler
import surface_store
import people
import views
import poses


COOKIE = "__Host-luma"
SOCKETS = web.AppKey("sockets", WeakSet)
ASSETS = Path(__file__).with_name("web")
STATIC = ("luma.css", "paths.js", "analysis.js", "gallery.js", "live.js", "compare.js", "conditions.js", "filters.js", "batch.js", "ratings.js", "gestures.js", "people.js", "views.js",
          "face-groups.js", "face-groups.css", "scene.js", "settings.js", "pose.html", "pose.css", "pose-female.js", "pose-model.js", "pose.js", "pose-export.js")
PASSWORDS = PasswordHasher()
LOGIN_PAGE = (ASSETS / "login.html").read_text(encoding="utf-8")
GALLERY_PAGE = (ASSETS / "index.html").read_text(encoding="utf-8")
CERTIFICATE = (ASSETS / "certificate.html").read_text(encoding="utf-8")


def public_certificate():
    # Only a single public file is mounted. Never enumerate Caddy's CA store.
    path = Path(os.getenv("WEB_ROOT_CERT", "/run/luma-public/root.crt"))
    try:
        if path.parent.resolve() != path.parent:
            return None
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
            info = os.fstat(stream.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or not 0 < info.st_size <= 16384:
                return None
            pem = stream.read(16385)
        cert = x509.load_pem_x509_certificate(pem)
        # A PEM reader may silently skip extra blocks, including a private key.
        if pem.replace(b"\r\n", b"\n") != cert.public_bytes(Encoding.PEM):
            return None
        if not cert.extensions.get_extension_for_class(x509.BasicConstraints).value.ca:
            return None
        if any(isinstance(ext.value, x509.KeyUsage) and not ext.value.key_cert_sign for ext in cert.extensions):
            return None
        if not cert.not_valid_before_utc <= datetime.now(timezone.utc) <= cert.not_valid_after_utc:
            return None
        cert.verify_directly_issued_by(cert)
        return cert
    except (OSError, ValueError, TypeError, InvalidSignature, UnsupportedAlgorithm,
            x509.ExtensionNotFound, x509.DuplicateExtension, x509.UnsupportedGeneralNameType):
        return None


async def download_certificate(request):
    cert = await asyncio.to_thread(public_certificate)
    if cert is None:
        raise web.HTTPNotFound()
    return web.Response(body=cert.public_bytes(Encoding.PEM), content_type="application/x-x509-ca-cert",
                        headers={"Content-Disposition": 'attachment; filename="Luma-CA.crt"',
                                 "Cache-Control": "no-store"})


async def page(template, **options):
    cert = await asyncio.to_thread(public_certificate)
    if cert is None:
        section = '<p class="ca-unavailable">根证书暂不可用，请联系 NAS 管理员获取。</p>'
    else:
        fingerprint = cert.fingerprint(hashes.SHA256()).hex(":").upper()
        section = CERTIFICATE.replace("<!-- fingerprint -->", fingerprint)
    return web.Response(text=template.replace("<!-- certificate -->", section), content_type="text/html", **options)


async def login_page(status=200):
    message = {200: "", 401: "账号或密码错误，请重试。", 429: "尝试次数过多，请在一分钟后重试。"}
    return await page(LOGIN_PAGE.replace("<!-- error -->", message[status]), status=status,
                      headers={"Retry-After": "60"} if status == 429 else None)


def install():
    with database() as db:
        ingest.install(db)
        ratings.install(db)
        people.install(db)
        views.install(db)
        poses.install(db)
        scheduler.upgrade(db)
        # Web can serve rated-queue counts before the device listener starts.
        surface_store.upgrade(db)
        db.execute(f"""
            SELECT pg_advisory_xact_lock(260048);
            CREATE INDEX IF NOT EXISTS web_mark_fields ON public.rating_events(field)
                WHERE active AND field <> 'rating' AND {gallery.PRESENT};
            CREATE TABLE IF NOT EXISTS public.web_admin(
                singleton boolean PRIMARY KEY CHECK(singleton), password text NOT NULL,
                failures integer DEFAULT 0, last_failure timestamptz);
            CREATE TABLE IF NOT EXISTS public.web_sessions(
                digest text PRIMARY KEY, expires timestamptz NOT NULL);
            ALTER TABLE public.web_sessions ADD COLUMN IF NOT EXISTS device_challenge text;
            REVOKE ALL ON public.web_admin, public.web_sessions FROM PUBLIC;
        """)


def valid_password(password):
    return 1 <= len(password) <= 256 and not re.search(r"[\r\n\x00\ud800-\udfff]", password)


def set_password(db, password):
    db.execute("""
        INSERT INTO public.web_admin(singleton,password) VALUES(true, %s)
        ON CONFLICT(singleton) DO UPDATE SET password=excluded.password, failures=0, last_failure=NULL
    """, (PASSWORDS.hash(password),))
    db.execute("DELETE FROM public.web_sessions")


def reset():
    read = getpass.getpass if sys.stdin.isatty() else lambda _: input()
    password = read("新的 admin 密码（最多 256 个字符）: ")
    if not valid_password(password):
        sys.exit("密码不能为空，最多 256 个字符，不能包含换行符或空字符。")
    if password != read("再次输入: "):
        sys.exit("两次输入的密码不一致。")
    with database() as db:
        set_password(db, password)
    print("已设置 admin 密码，原有 Web 会话全部失效。")


def digest(token):
    return hashlib.sha256(token.encode()).hexdigest()


def verify_password(db, username, password):
    # One lock and one failure count for login, local reset and password changes.
    row = db.execute("""
        SELECT password,
            CASE WHEN last_failure > now() - interval '1 minute' THEN failures ELSE 0 END
        FROM public.web_admin FOR UPDATE
    """).fetchone()
    if not row:
        return False
    if row[1] >= 5:
        raise web.HTTPTooManyRequests(headers={"Retry-After": "60"})
    try:
        ok = PASSWORDS.verify(row[0], password)
    except VerifyMismatchError:
        ok = False
    if not ok or username != "admin":
        db.execute("UPDATE public.web_admin SET failures=%s, last_failure=now()", (row[1] + 1,))
        return False
    return True


def sign_in(username, password):
    with database() as db:
        if not verify_password(db, username, password):
            return None
        db.execute("UPDATE public.web_admin SET failures=0")
        token = secrets.token_urlsafe(32)
        db.execute("DELETE FROM public.web_sessions WHERE expires <= now()")
        db.execute("INSERT INTO public.web_sessions(digest,expires) VALUES(%s, now() + interval '12 hours')",
                   (digest(token),))
        return token


def active(key, watch):
    with database() as db:
        row = db.execute("""
            SELECT extract(epoch FROM expires)::bigint FROM public.web_sessions WHERE digest=%s AND expires > now()
        """, (key,)).fetchone()
        return (row[0], gallery.version(db) if watch else None) if row else (None, None)


@web.middleware
async def authorize(request, handler):
    if request.host != f"{os.environ['WEB_IP']}:{os.getenv('WEB_PORT', '8443')}":
        raise web.HTTPForbidden()
    if request.method not in {"GET", "HEAD"} or request.headers.get("Upgrade"):
        if request.headers.getall("Origin", []) != [f"https://{request.host}"]:
            raise web.HTTPForbidden()
    if request.match_info.handler in (login, download_certificate, icon):
        return await handler(request)
    token = request.cookies.get(COOKIE)
    request["session"] = digest(token or "")
    if token:
        watch = request.path == "/ws" and request.query.get("gallery") == "1"
        request["expires"], request["version"] = await asyncio.to_thread(active, request["session"], watch)
    if not token or not request["expires"]:
        if request.path == "/" and request.method == "GET":
            return await login_page()
        raise web.HTTPUnauthorized()
    # An old tab on the same origin may inherit a newly issued cookie. It
    # must not replay its trial queue. Non-browser clients still use the API.
    if (request.path == "/api/ratings" and "Sec-Fetch-Mode" in request.headers
            and request.headers.get("X-Luma-Site") != "2"):
        raise web.HTTPConflict(text="请刷新页面后重新登录。")
    return await handler(request)


async def login(request):
    if request.content_type != "application/x-www-form-urlencoded":
        raise web.HTTPUnsupportedMediaType()
    fields = await request.post()
    try:
        token = await asyncio.to_thread(sign_in, fields.get("username"), fields.get("password", ""))
    except web.HTTPTooManyRequests:
        return await login_page(429)
    if not token:
        return await login_page(401)
    response = web.HTTPSeeOther("/")
    response.set_cookie(COOKIE, token, path="/", secure=True, httponly=True, samesite="Strict")
    return response


def revoke(key):
    with database() as db:
        db.execute("DELETE FROM public.web_sessions WHERE digest=%s", (key,))


async def logout(request):
    await asyncio.to_thread(revoke, request["session"])
    response = web.Response(status=204) if "X-Luma-Logout" in request.headers else web.HTTPSeeOther("/")
    response.set_cookie(COOKIE, "", max_age=0, path="/", secure=True, httponly=True, samesite="Strict")
    return response


def replace_password(key, current, new):
    with database() as db:
        if not verify_password(db, "admin", current):
            return False  # Commit the failure before returning an error to the browser.
        if not db.execute("""
            SELECT 1 FROM public.web_sessions WHERE digest=%s AND expires > clock_timestamp() FOR UPDATE
        """, (key,)).fetchone():
            raise web.HTTPUnauthorized()
        set_password(db, new)
        return True


async def change_password(request):
    if request.content_type != "application/json":
        raise web.HTTPUnsupportedMediaType()
    try:
        fields = await request.json()
    except (ValueError, LookupError, RecursionError):
        raise web.HTTPBadRequest()
    if not isinstance(fields, dict) or set(fields) != {"current", "new"} or not all(
            isinstance(value, str) and not re.search(r"[\ud800-\udfff]", value) for value in fields.values()):
        raise web.HTTPBadRequest()
    current, new = fields["current"], fields["new"]
    if current == new or not valid_password(new):
        return web.json_response({"error": "new"}, status=400)
    if not await asyncio.to_thread(replace_password, request["session"], current, new):
        return web.json_response({"error": "current"}, status=400)
    response = web.Response(status=204)
    response.set_cookie(COOKIE, "", max_age=0, path="/", secure=True, httponly=True, samesite="Strict")
    return response


def device_pin(db):
    if not all(db.execute("""
        SELECT to_regclass('public.device_identity'), to_regclass('public.device_invites'),
               to_regclass('public.devices')
    """).fetchone()):
        return None
    row = db.execute("SELECT pin FROM public.device_identity WHERE singleton FOR SHARE").fetchone()
    if row and isinstance(row[0], str) and re.fullmatch("[0-9a-f]{64}", row[0]):
        return row[0]
    return None


def list_devices(key):
    with database() as db:
        challenge = secrets.token_urlsafe(32)
        if not db.execute("""
            UPDATE public.web_sessions SET device_challenge=%s
            WHERE digest=%s AND expires > clock_timestamp()
        """, (digest(challenge), key)).rowcount:
            raise web.HTTPUnauthorized()
        installed, = db.execute("SELECT to_regclass('public.devices')").fetchone()
        return dict(devices=device_list(db) if installed else [], canInvite=bool(installed and device_pin(db)),
                    challenge=challenge)


def manage_device(key, fields):
    with database() as db:
        # Follow the same lock order as password changes. Stale pages roll back
        # even the failure count, so an old form cannot lock out a new login.
        verified = verify_password(db, "admin", fields["current"])
        row = db.execute("""
            SELECT device_challenge FROM public.web_sessions
            WHERE digest=%s AND expires > clock_timestamp() FOR UPDATE
        """, (key,)).fetchone()
        if not row:
            raise web.HTTPUnauthorized()
        if row[0] != digest(fields["challenge"]):
            raise web.HTTPConflict()
        if not verified:
            return {"error": "current"}  # Commit the failed attempt.
        db.execute("UPDATE public.web_sessions SET device_challenge=NULL WHERE digest=%s", (key,))
        if fields["action"] == "revoke":
            if (not db.execute("SELECT to_regclass('public.devices')").fetchone()[0]
                    or not revoke_device(db, fields["id"])):
                raise web.HTTPConflict()
            return {"revoked": True}
        pin = device_pin(db)
        if not pin:
            raise web.HTTPServiceUnavailable()
        return dict(code=device_invitation(db, pin, fields["role"]), expiresIn=INVITE_SECONDS)


def valid_device_change(fields):
    if not isinstance(fields, dict) or not all(isinstance(value, str) for value in fields.values()):
        return False
    common = {"action", "challenge", "current"}
    if (not common <= fields.keys() or not re.fullmatch("[A-Za-z0-9_-]{43}", fields["challenge"])
            or not valid_password(fields["current"])):
        return False
    if fields["action"] == "invite":
        return set(fields) == common | {"role"} and fields["role"] in ("mac", "worker")
    return (fields["action"] == "revoke" and set(fields) == common | {"id"}
            and re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", fields["id"]))


def unique(pairs):
    values = dict(pairs)
    if len(values) != len(pairs):
        raise ValueError("Duplicate field")
    return values


async def fields_of(request):
    if request.query_string:
        raise web.HTTPBadRequest()
    if request.content_type != "application/json":
        raise web.HTTPUnsupportedMediaType()
    try:
        return json.loads((await request.read()).decode("utf-8"), object_pairs_hook=unique)
    except (ValueError, RecursionError):
        raise web.HTTPBadRequest()


async def devices(request):
    if request.headers.getall("X-Luma-Site", []) != ["2"]:
        raise web.HTTPConflict()
    fields = await fields_of(request)
    if fields == {"action": "list"}:
        result = await asyncio.to_thread(list_devices, request["session"])
    elif valid_device_change(fields):
        result = await asyncio.to_thread(manage_device, request["session"], fields)
    else:
        raise web.HTTPBadRequest()
    return web.json_response(result, status=400 if "error" in result else 200, headers={"Cache-Control": "no-store"})


async def selection(request):
    fields = await fields_of(request)
    if not isinstance(fields, dict):
        raise web.HTTPBadRequest()
    result = await asyncio.to_thread(selection_activity, fields)
    return web.json_response(result, headers={"Cache-Control": "no-store"})


async def groups(request):
    # A split can contain 1,000 UUIDs. Keep the ordinary route limits intact.
    data = await fields_of(request.clone(client_max_size=64 * 1024))

    def run():
        with database() as db:
            if not db.execute("""
                SELECT 1 FROM public.web_sessions WHERE digest=%s AND expires>clock_timestamp() FOR SHARE
            """, (request["session"],)).fetchone():
                raise web.HTTPUnauthorized()
            return face_groups.request(db, data)

    return web.json_response(await asyncio.to_thread(run), headers={"Cache-Control": "no-store"})


async def pose_surface(request):
    import surface
    data = await fields_of(request)
    if not isinstance(data, dict):
        raise web.HTTPBadRequest()
    cached_only = "cachedOnly" in data
    if cached_only and data.pop("cachedOnly") is not True:
        raise web.HTTPBadRequest()
    named = "target" in data
    target = data.pop("target", None)
    if not dispatch_jobs.valid_target(target) or (cached_only and named):
        raise web.HTTPBadRequest()
    if not comparison.valid(data) or data.keys() != {"revision", "binding", "choice"}:
        raise web.HTTPBadRequest()
    if named:
        data["target"] = target
    return await surface.render(request, data, cached_only=cached_only)


async def session(request):
    return web.json_response({"username": "admin"})


async def updates(request):
    ws = web.WebSocketResponse(max_msg_size=1024, heartbeat=30)
    await ws.prepare(request)
    request.app[SOCKETS].add(ws)
    version = request["version"]
    hello = {"username": "admin"}
    if version:
        hello["version"] = version
    await ws.send_json(hello)
    while not ws.closed:
        try:
            async with asyncio.timeout(3):
                while not ws.closed:
                    await ws.receive()
        except TimeoutError:
            expires, latest = await asyncio.to_thread(active, request["session"], version is not None)
            if not expires:
                await ws.close(code=1008)
            elif latest != version:
                await ws.send_json({"version": latest})
                version = latest
    return ws


async def close_sockets(app):
    # Let open galleries reconnect immediately when Web is restarted.
    await asyncio.gather(*(ws.close(code=1001) for ws in list(app[SOCKETS])))


async def preview(request):
    name = request.match_info["key"] + ".jpg"
    file = Path(os.getenv("WEB_PREVIEWS", "/cache/previews")) / name
    if file.is_symlink() or not file.is_file():
        raise web.HTTPNotFound()
    return web.FileResponse(file)


async def asset(request):
    return web.FileResponse(ASSETS / request.match_info["name"])


async def icon(request):
    return web.FileResponse(ASSETS / "luma.png")


async def index(request):
    return await page(GALLERY_PAGE, headers={"X-Luma-Expires": str(request["expires"])})


async def worker(request):
    paths = ["/luma.png", *("/static/" + name for name in STATIC)]
    script = (ASSETS / "offline.js").read_text(encoding="utf8")
    return web.Response(text=f"const SHELL = {json.dumps(paths)};\n" + script,
                        content_type="application/javascript")


def serve():
    ip = ipaddress.IPv4Address(os.environ["WEB_IP"])
    if not any(ip in ipaddress.ip_network(network) for network in
               ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8")):
        sys.exit("Set WEB_IP to the NAS private IPv4 address")
    socket = Path(os.getenv("WEB_SOCKET", "/run/luma/web.sock"))
    if socket.parent.stat().st_mode & 0o077:
        sys.exit("Use a private directory (0700) for the web socket")
    os.umask(0o077)
    app = web.Application(middlewares=[authorize], client_max_size=8192)
    app[SOCKETS] = WeakSet()
    if path := os.getenv("LUMA_SURFACE_SOCKET"):
        from surface import Relay
        app[comparison.SURFACE] = Relay(Path(path))
        app.on_shutdown.append(app[comparison.SURFACE].close)
    if os.getenv("LUMA_PATHS"):
        import path_tasks
        app.cleanup_ctx.append(path_tasks.lifecycle)
        app.router.add_post("/api/paths", path_tasks.api)
    app.on_shutdown.append(close_sockets)
    app.add_routes([web.get("/", index), web.post("/login", login), web.post("/logout", logout),
                    web.get("/Luma-CA.crt", download_certificate),
                    web.get("/luma.png", icon), web.get("/favicon.ico", icon),
                    web.get("/api/session", session), web.get("/ws", updates),
                    web.post("/api/password", change_password),
                    web.post("/api/devices", devices),
                    web.post("/api/pose-surface", pose_surface),
                    web.post("/api/analysis", analysis),
                    web.post("/api/selection", selection),
                    web.post("/api/face-groups", groups),
                    web.get("/offline.js", worker),
                    web.get("/static/{name:" + "|".join(map(re.escape, STATIC)) + "}", asset),
                    web.get(r"/previews/{key:[0-9a-f]{64}}.jpg", preview)])
    app.add_routes(gallery.routes)
    web.run_app(app, path=str(socket), access_log=None)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("reset", "serve"))
    args = parser.parse_args()
    install()
    if args.command == "reset":
        reset()
    else:
        serve()
