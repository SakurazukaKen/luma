"""Render an offline Luma project for Unraid Compose Manager. No NAS access."""
import argparse
import ipaddress
import json
import os
from pathlib import Path
import tempfile


PYTHON = "python@sha256:239247b4474bd06f64928957080b8b3f0e6b889288c1d1c9cbe77ad489628254"
CORE = "luma/core:15-alpine-v1"
CONTAINERS = dict(web="Web", server="Server", db="Database", caddy="HTTPS",
                  archives="Backup", restore="Restore", gemma="Gemma", paths="Paths")


def yaml(mapping, indent=""):
    """Block mappings for Compose Manager, JSON flow style for values."""
    lines = []
    for key, value in mapping.items():
        if isinstance(value, dict):
            lines.append(f"{indent}{key}:\n" + yaml(value, indent + "  "))
        elif isinstance(value, list) and value and isinstance(value[0], dict):
            lines.append(f"{indent}{key}:\n")
            for item in value:
                lines.append(f"{indent}  - {json.dumps(item, ensure_ascii=False)}\n")
        else:
            lines.append(f"{indent}{key}: {json.dumps(value, ensure_ascii=False)}\n")
    return "".join(lines)


def service(role, uid, memory, cpus=1):
    image = PYTHON if role in ("web", "gemma", "paths") else CORE
    tmpfs = ["/tmp:rw,size=128m,mode=1777,nosuid,nodev,noexec"]
    # The core image inherits VOLUME from postgres:15-alpine.
    if image == CORE and role != "db":
        tmpfs.append("/var/lib/postgresql/data:ro,size=1m")
    return dict(container_name="Luma-" + CONTAINERS[role], image=image, pull_policy="never",
                restart="no", init=True, user=f"{uid}:{uid}", read_only=True, cap_drop=["ALL"],
                security_opt=["no-new-privileges:true"], ulimits={"core": 0}, logging={"driver": "none"},
                cpus=cpus, pids_limit=128, mem_limit=memory, memswap_limit=memory, tmpfs=tmpfs,
                environment=dict(HOME="/tmp", OPENBLAS_NUM_THREADS="1", OMP_NUM_THREADS="1",
                                 GOMAXPROCS="1", PYTHONDONTWRITEBYTECODE="1"))


def bind(source, target, *, write=False):
    return dict(type="bind", source=source, target=target, read_only=not write,
                bind={"create_host_path": False})


def mounts(args):
    root = args.ssd
    app = bind(root + "/current", "/app")
    pg = bind(root + "/pg", "/pg")
    photos = bind(args.originals, "/originals")
    data = bind(root + "/data", "/data", write=True)
    models = bind(root + "/models", "/models")
    return {
        "db": [bind(root + "/db", "/var/lib/postgresql/data", write=True), bind(root + "/pg", "/pg", write=True)],
        "server": [app, pg, photos, data, models, bind(root + "/lightroom", "/lightroom"),
                   bind(root + "/surface", "/surface"), bind(root + "/encoder", "/encoder"),
                   bind(root + "/devices", "/devices", write=True), bind(root + "/cache", "/cache", write=True)],
        "web": [app, pg, photos, bind(root + "/runtime/web", "/libs"), bind(root + "/encoder", "/encoder"),
                bind(root + "/surface", "/surface", write=True),
                bind(root + "/public/root.crt", "/run/luma-public/root.crt"),
                bind(root + "/run", "/run/luma", write=True), bind(root + "/previews", "/cache/previews", write=True)],
        "gemma": [bind(root + "/current/deploy/query_cpu.py", "/app/deploy/query_cpu.py"),
                  bind(root + "/current/Semantic/embedding_gemma.py", "/app/Semantic/embedding_gemma.py"),
                  bind(root + "/runtime/gemma/packages", "/libs/packages"),
                  bind(root + "/runtime/encoder/torch", "/libs/torch"),
                  bind(root + "/models/gemma-560", "/model"), bind(root + "/encoder", "/encoder", write=True)],
        "caddy": [bind(root + "/current/deploy/Caddyfile", "/etc/caddy/Caddyfile"),
                  bind(root + "/run", "/run/luma"), bind(root + "/ca", "/data", write=True)],
        "archives": [app, pg, data, models, bind(root + "/cache", "/cache"), bind(args.archive, "/backup", write=True)],
        "restore": [app, bind(root + "/restore", "/cache", write=True), bind(args.archive, "/backup")],
    }


def configure_clients(services, ip):
    for role in ("server", "web", "archives", "restore"):
        services[role]["working_dir"] = "/app/deploy"
    for role in ("server", "web", "archives"):
        services[role]["environment"].update(PGHOST="/pg", PGDATABASE="luma", PGUSER="luma")
    for role in ("server", "archives", "restore"):
        services[role].update(entrypoint=["python3", "-B"],
                              command=[role + ".py"] + ([] if role == "server" else ["serve"]))
    services["server"]["environment"].update(LUMA_GEMMA_AUTO_ENQUEUE="off", LUMA_SCAN_INTERVAL="300",
                                             LUMA_SURFACE_SOCKET="/surface/worker.sock", LUMA_SURFACE_WEB_UID="22627",
                                             LUMA_DEVICE_DIR="/devices")
    services["web"]["environment"].update(PYTHONPATH="/libs/packages:/libs/torch", WEB_UID="22627",
                                             TORCHINDUCTOR_CACHE_DIR="/tmp/torch")
    services["web"]["environment"].update(WEB_IP=ip, LUMA_SURFACE_SOCKET="/surface/worker.sock",
                                          LUMA_SURFACE_SERVER_UID="22626")
    services["web"]["command"] = ["python", "-Bs", "/app/deploy/webapp.py", "serve"]
    if "gemma" in services:
        gemma = services["gemma"]
        gemma["working_dir"] = "/app/deploy"
        gemma["command"] = ["python", "-Bs", "/app/deploy/query_cpu.py", "/model", "--gemma"]
        gemma["environment"].update(PYTHONPATH="/libs/packages:/libs/torch", USER="luma",
                                    TORCHINDUCTOR_CACHE_DIR="/tmp/torchinductor_luma")
    services["caddy"]["environment"].update(WEB_IP=ip, WEB_BIND="0.0.0.0", XDG_DATA_HOME="/data",
                                           XDG_CONFIG_HOME="/tmp")


def checks(services):
    for role, upstream in {"server": "db", "web": "server", "caddy": "web",
                           "archives": "server", "restore": "archives"}.items():
        services[role]["depends_on"] = {upstream: {"condition": "service_healthy"}}

    def health(*command, interval="10s", grace="20s"):
        return dict(test=["CMD", *command], interval=interval, start_period=grace, timeout="8s", retries=4)

    services["db"]["healthcheck"] = health("psql", "-Xw", "-h", "/pg", "-U", "postgres", "-d", "luma",
                                           "-c", "SELECT 1")
    services["server"]["healthcheck"] = health("python3", "-B", "server.py", "--check")
    for role, path in (("web", "/run/luma/web.sock"),
                       ("gemma", "/encoder/gemma.sock")):
        if role not in services:
            continue
        services[role]["healthcheck"] = health("python", "-Bs", "-c",
            f"import socket; socket.socket(socket.AF_UNIX).connect('{path}')", grace="120s")
    services["caddy"]["healthcheck"] = health("python3", "-B", "-c",
        "import http.client, os, socket, ssl, sys; ip=os.environ['WEB_IP']; "
        "ctx=ssl.create_default_context(cafile='/data/caddy/pki/authorities/local/root.crt'); "
        "s=ctx.wrap_socket(socket.create_connection(('127.0.0.1',8443),3),server_hostname=ip); "
        "s.sendall(f'GET / HTTP/1.1\\r\\nHost: {ip}:8443\\r\\nConnection: close\\r\\n\\r\\n'.encode()); "
        "r=http.client.HTTPResponse(s); r.begin(); sys.exit(r.status != 200)")
    for role in ("archives", "restore"):
        services[role]["healthcheck"] = health("python3", "-B", role + ".py", "status", interval="30s", grace="30m")


def compose(args):
    services = dict(db=service("db", 70, "768m"), server=service("server", 22626, "1g"),
                    web=service("web", 22627, "2g", 2), caddy=service("caddy", 22627, "256m"),
                    archives=service("archives", 22626, "512m"),
                    restore=service("restore", 22626, "1g"))
    if args.gemma:
        services["gemma"] = service("gemma", 22627, "5g", 2)
    services["db"]["environment"].update(PGHOST="/pg", PGDATA="/var/lib/postgresql/data")
    services["db"].update(entrypoint=["sh", "-ec"], command=[
        "test -f /var/lib/postgresql/data/.luma-ready; "
        "grep -qx 15 /var/lib/postgresql/data/PG_VERSION; "
        "exec postgres -D /var/lib/postgresql/data -k /pg -h '' -c max_connections=48 -c shared_buffers=96MB"
    ])
    services["caddy"].update(entrypoint=["sh", "-ec"], command=[
        "stat -c %a /data | grep -qx 700; "
        "test -s /data/caddy/pki/authorities/local/root.crt; "
        "test -s /data/caddy/pki/authorities/local/root.key; "
        "umask 077; exec caddy run --config /etc/caddy/Caddyfile"
    ])
    configure_clients(services, args.ip)
    if args.originals.startswith("/mnt/user/"):
        services["server"]["environment"]["LUMA_SMB_ROOT"] = args.originals[len("/mnt/user/"):]
    checks(services)
    volumes = mounts(args)
    for role, item in services.items():
        # Also require files on the physical pools, even if an empty mount point survives.
        item["volumes"] = volumes[role] + [bind(args.ssd + "/.luma-mounted", "/run/luma-host/ssd")]
        if role in ("archives", "restore"):
            item["volumes"].append(bind(args.archive + "/.luma-backup", "/run/luma-host/archive"))
        port = {"server": 7443, "caddy": 8443}.get(role)
        if port:
            item.update(networks=["lan"], ports=[f"{args.ip}:{port}:{port}/tcp"], dns=["127.0.0.1"])
        else:
            item.update(network_mode="none")
    disks = getattr(args, "path_disks", None)
    if disks:
        import re
        if (not args.originals.startswith("/mnt/user/") or len(set(disks)) != len(disks)
                or any(not re.fullmatch(r"disk[1-9][0-9]*|cache", name) for name in disks)):
            raise ValueError("Use a user share and distinct Unraid physical disks")
        channel = args.ssd + "/paths"
        services["web"]["volumes"].append(bind(channel, "/paths"))
        services["web"]["environment"]["LUMA_PATHS"] = "1"
        rename = service("paths", 99, "384m")
        rename.update(user="99:100", network_mode="none", command=["python", "-IB", "/path_disk.py"],
                      healthcheck=dict(test=["CMD", "python", "-IB", "-c",
                          "import socket; socket.socket(socket.AF_UNIX).connect('/paths/rename.sock')"],
                          interval="10s", timeout="5s", retries=3))
        rename["environment"]["LUMA_DISKS"] = ",".join(disks)
        rename["volumes"] = [bind(args.ssd + "/current/deploy/path_disk.py", "/path_disk.py"),
                             bind(channel, "/paths", write=True)] + [
            bind("/mnt/" + name + "/" + args.originals[len("/mnt/user/"):], "/disks/" + name, write=True)
            for name in disks]
        services["paths"] = rename
    if getattr(args, "full_runtime", False):
        server = services["server"]
        server["image"] = PYTHON
        server["tmpfs"] = server["tmpfs"][:1]
        server["environment"]["PYTHONPATH"] = "/libs/packages:/libs/torch"
        server["volumes"].append(bind(args.ssd + "/runtime/web", "/libs"))
    lan = {"driver": "bridge", "driver_opts": {
        "com.docker.network.bridge.enable_icc": "false",
        "com.docker.network.bridge.enable_ip_masquerade": "false",
    }}
    return {"name": "luma", "services": services, "networks": {"lan": lan}}


def validate(args):
    ip = ipaddress.IPv4Address(args.ip)
    if not any(ip in ipaddress.ip_network(net) for net in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")):
        raise ValueError("Set a private LAN IPv4 address")
    roots = set()
    shares = []
    for value in (args.ssd, args.archive, args.originals):
        path = Path(value)
        if (not value.startswith("/mnt/") or path.as_posix() != value or len(path.parts) < 4
                or ".." in path.parts or "$" in value or not value.isprintable()):
            raise ValueError("Expected an absolute, normalized Unraid path under /mnt")
        # /mnt/user combines the shares on physical disks. Compare those paths too.
        share = path.parts[3:]
        if any(other[:len(share)] == share or share[:len(other)] == other for other in shares):
            raise ValueError("Luma, backup and originals paths must not overlap")
        shares.append(share)
        if value != args.originals:
            roots.add(path.parts[2])
    if len(roots) != 2 or roots.intersection({"user", "user0"}):
        raise ValueError("Select distinct physical mount paths for SSD and backup")
    if args.output.is_symlink() or args.output.exists():
        raise ValueError("Choose a new project directory")


def render(args):
    validate(args)
    if args.icon.is_symlink() or not args.icon.is_file():
        raise ValueError("Select a regular PNG icon")
    icon = args.icon.read_bytes()
    if not icon.startswith(b"\x89PNG\r\n\x1a\n"):
        raise ValueError("Select a PNG icon")
    labels = {
        "net.unraid.docker.managed": "composeman",
        "net.unraid.docker.icon": f"https://{args.ip}:8443/luma.png",
        "net.unraid.docker.shell": "sh",
        "net.unraid.docker.webui": f"https://{args.ip}:8443/",
    }
    project = compose(args)
    override = {"services": {key: {"labels": labels} for key in CONTAINERS if key in project["services"]}}
    files = {
        "name": "luma\n",
        "description": "Luma 照片浏览、筛选和备份\n",
        "autostart": "true\n" if args.autostart else "false\n",
        "docker-compose.yml": yaml(project),
        "docker-compose.override.yml": yaml(override),
    }
    with tempfile.TemporaryDirectory(dir=args.output.parent) as scratch:
        project = Path(scratch) / "luma"
        project.mkdir()
        (project / "luma.png").write_bytes(icon)
        for name, content in files.items():
            (project / name).write_text(content, encoding="utf-8")
        project.rename(args.output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--autostart", action="store_true", help="Let Compose Manager start Luma with the array")
    parser.add_argument("--gemma", action="store_true", help="Add the offline Gemma 2 · 560 CPU query service")
    parser.add_argument("--path-disks", nargs="+", help="Enable local rename on the listed physical photo roots")
    parser.add_argument("--full-runtime", action="store_true", help="Reuse the pinned Web image and RAW/HEIF libraries")
    parser.add_argument("--ip", required=True)
    parser.add_argument("--ssd", required=True)
    parser.add_argument("--originals", required=True)
    parser.add_argument("--archive", required=True)
    parser.add_argument("--icon", type=Path, default=Path(__file__).resolve().parents[1] / "web/luma.png")
    args = parser.parse_args()
    os.umask(0o077)
    try:
        render(args)
    except (OSError, ValueError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
