"""Exercise the Unraid CLI on local fixtures. No Docker daemon or NAS required."""
import importlib.util
import json
import pwd
import os
import shutil
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


HERE = Path(__file__).resolve().parent
IP = "10.21.8.5"
SSD = "/mnt/pool/db/Luma"
ORIGINALS = "/mnt/user/library/photos"
ARCHIVE = "/mnt/disk2/library/.luma-archive"
CONTAINERS = dict(db="Database", server="Server", web="Web", caddy="HTTPS",
                  archives="Backup", restore="Restore")


def read_yaml(path):
    # macOS ships Ruby/Psych. Neither the renderer nor the NAS needs it.
    return json.loads(subprocess.check_output([
        "ruby", "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.safe_load(STDIN.read))"
    ], input=path.read_bytes()))


class Stack(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.project = Path(scratch.name) / "luma"
        self.icon = self.project.parent / "input.png"
        self.icon.write_bytes(b"\x89PNG\r\n\x1a\n" + b"test icon")

    def render(self, autostart=False, gemma=False, disks=(), **overrides):
        options = dict(ip=IP, ssd=SSD, originals=ORIGINALS, archive=ARCHIVE, icon=self.icon)
        options.update(overrides)
        args = [sys.executable, "-ISB", HERE / "render.py", self.project]
        if autostart:
            args.append("--autostart")
        if gemma:
            args.append("--gemma")
        if disks:
            args.extend(["--path-disks", *disks])
        for key, value in options.items():
            args.extend(("--" + key, value))
        return subprocess.run(args, capture_output=True, text=True)

    def compose(self):
        result = self.render()
        self.assertEqual(result.returncode, 0, result.stderr)
        return read_yaml(self.project / "docker-compose.yml")

    def test_paths_scopes_physical_write_access_to_networkless_rename_process(self):
        disks = ["cache", "disk1", "disk2"]
        for invalid in (["disk1", "disk1"], ["user"], ["disk1/.."]):
            self.assertNotEqual(self.render(disks=invalid).returncode, 0)
        result = self.render(disks=disks)
        self.assertEqual(result.returncode, 0, result.stderr)
        services = read_yaml(self.project / "docker-compose.yml")["services"]
        worker = services["paths"]
        self.assertEqual(worker["user"], "99:100")
        self.assertEqual(worker["network_mode"], "none")
        self.assertNotIn("ports", worker)
        self.assertTrue(worker["read_only"])
        self.assertEqual(worker["cap_drop"], ["ALL"])
        self.assertEqual({v["source"] for v in worker["volumes"] if not v["read_only"]},
                         {SSD + "/paths"} | {f"/mnt/{d}/library/photos" for d in disks})
        for role in ("web", "server"):
            self.assertTrue(next(v["read_only"] for v in services[role]["volumes"]
                                 if v["target"] == "/originals"))
        self.assertEqual(services["web"]["environment"]["LUMA_PATHS"], "1")

    def test_compose_manager_finds_the_project_and_all_seven_self_hosted_icons_and_links(self):
        stack = self.compose()
        self.assertEqual(stack["name"], "luma")
        self.assertEqual(stack["services"]["server"]["environment"]["LUMA_SMB_ROOT"], "library/photos")
        self.assertEqual((self.project / "name").read_text().strip(), "luma")
        self.assertIn("照片", (self.project / "description").read_text())
        self.assertEqual((self.project / "autostart").read_text().strip(), "false")
        self.assertEqual((self.project / "luma.png").read_bytes(), self.icon.read_bytes())
        labels = read_yaml(self.project / "docker-compose.override.yml")["services"]
        self.assertCountEqual(stack["services"], CONTAINERS)
        self.assertCountEqual(labels, CONTAINERS)
        for role, suffix in CONTAINERS.items():
            self.assertEqual(stack["services"][role]["container_name"], "Luma-" + suffix)
            self.assertEqual(labels[role]["labels"], {
                "net.unraid.docker.managed": "composeman",
                "net.unraid.docker.icon": "https://10.21.8.5:8443/luma.png",
                "net.unraid.docker.shell": "sh",
                "net.unraid.docker.webui": "https://10.21.8.5:8443/",
            })

    def test_gemma_adds_one_offline_query_service_without_changing_the_existing_project(self):
        baseline = self.compose()
        labels = read_yaml(self.project / "docker-compose.override.yml")["services"]
        self.project = self.project.with_name("luma-gemma")
        result = self.render(gemma=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        stack = read_yaml(self.project / "docker-compose.yml")
        service = stack["services"].pop("gemma")
        self.assertEqual(stack, baseline)
        override = read_yaml(self.project / "docker-compose.override.yml")["services"]
        self.assertEqual(override.pop("gemma"), labels["web"])
        self.assertEqual(override, labels)
        self.assertEqual(service["container_name"], "Luma-Gemma")
        self.assertEqual(service["image"], stack["services"]["web"]["image"])
        self.assertEqual(service["user"], "22627:22627")
        self.assertEqual(service["pull_policy"], "never")
        self.assertEqual(service["network_mode"], "none")
        self.assertNotIn("ports", service)
        self.assertTrue(service["read_only"])
        self.assertEqual(service["cap_drop"], ["ALL"])
        self.assertEqual(service["ulimits"]["core"], 0)
        self.assertEqual(service["command"], ["python", "-Bs", "/app/deploy/query_cpu.py", "/model", "--gemma"])
        self.assertIn("/encoder/gemma.sock", " ".join(service["healthcheck"]["test"]))
        env = service["environment"]
        self.assertFalse(any(key.startswith("PG") or "PASSWORD" in key for key in env))
        self.assertEqual(env["PYTHONPATH"], "/libs/packages:/libs/torch")
        self.assertEqual(env["USER"], "luma")
        self.assertEqual(env["TORCHINDUCTOR_CACHE_DIR"], "/tmp/torchinductor_luma")
        volumes = {v["target"]: (v["source"], v["read_only"]) for v in service["volumes"]}
        self.assertEqual(volumes, {
            "/app/deploy/query_cpu.py": (SSD + "/current/deploy/query_cpu.py", True),
            "/app/Semantic/embedding_gemma.py": (SSD + "/current/Semantic/embedding_gemma.py", True),
            "/libs/packages": (SSD + "/runtime/gemma/packages", True),
            "/libs/torch": (SSD + "/runtime/encoder/torch", True),
            "/model": (SSD + "/models/gemma-560", True),
            "/encoder": (SSD + "/encoder", False),
            "/run/luma-host/ssd": (SSD + "/.luma-mounted", True),
        })
        for volume in service["volumes"]:
            self.assertFalse(volume["bind"]["create_host_path"])

    def test_opt_in_array_start_uses_compose_manager_and_requires_the_storage_markers(self):
        result = self.render(autostart=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.project / "autostart").read_text().strip(), "true")
        for role, item in read_yaml(self.project / "docker-compose.yml")["services"].items():
            self.assertEqual(item["restart"], "no")
            self.assertEqual(item["pull_policy"], "never")
            markers = {v["source"] for v in item["volumes"] if v["target"].startswith("/run/luma-host/")
                       and v["read_only"] and not v["bind"]["create_host_path"]}
            expected = {SSD + "/.luma-mounted"}
            if role in ("archives", "restore"):
                expected.add(ARCHIVE + "/.luma-backup")
            self.assertEqual(markers, expected)

    def test_icon_must_be_a_local_regular_png(self):
        secret = self.icon.parent / "private"
        secret.write_text("private")
        self.assertNotEqual(self.render(icon=secret).returncode, 0)
        self.assertFalse(self.project.exists())
        linked = self.icon.parent / "linked.png"
        linked.symlink_to(self.icon)
        self.assertNotEqual(self.render(icon=linked).returncode, 0)
        self.assertFalse(self.project.exists())

    def test_rejects_public_addresses_ambiguous_or_overlapping_paths_and_existing_projects(self):
        for options in (dict(ip="0.0.0.0"), dict(ip="8.8.8.8"), dict(ip="127.0.0.1"),
                        dict(ssd="/mnt/user/Luma"), dict(archive="/mnt/user/library/backup"),
                        dict(archive="/mnt/disk2/library/photos/recovery"), dict(archive=SSD + "/backup"),
                        dict(archive="/mnt/pool/other/backup"), dict(originals="relative"),
                        dict(originals="/mnt/user/$PRIVATE"), dict(originals="/mnt/user/../outside")):
            with self.subTest(options=options):
                self.assertNotEqual(self.render(**options).returncode, 0)
                self.assertFalse(self.project.exists())
        self.project.mkdir()
        (self.project / "name").write_text("untouched")
        self.assertNotEqual(self.render().returncode, 0)
        self.assertEqual((self.project / "name").read_text(), "untouched")

    def test_non_root_locked_down_offline_images_and_volume_coverage(self):
        for role, service in self.compose()["services"].items():
            python = role in ("web",)
            expected = ("python@sha256:239247b4474bd06f64928957080b8b3f0e6b889288c1d1c9cbe77ad489628254"
                        if python else "luma/core:15-alpine-v1")
            self.assertEqual(service["image"], expected, role)
            self.assertEqual(service["pull_policy"], "never")
            self.assertEqual(service["restart"], "no")
            uid = 70 if role == "db" else 22627 if role in ("web", "caddy") else 22626
            self.assertEqual(service["user"], f"{uid}:{uid}")
            self.assertTrue(service["read_only"])
            self.assertEqual(service["cap_drop"], ["ALL"])
            self.assertEqual(service["security_opt"], ["no-new-privileges:true"])
            self.assertEqual(service["mem_limit"], service["memswap_limit"])
            self.assertGreater(service["pids_limit"], 0)
            self.assertGreater(float(service["cpus"]), 0)
            self.assertEqual(service["ulimits"]["core"], 0)
            self.assertNotIn("start_interval", str(service))
            if not python and role != "db":
                self.assertIn("/var/lib/postgresql/data:ro,size=1m", service["tmpfs"])

    def test_only_device_tls_and_caddy_bind_the_requested_address(self):
        stack = self.compose()
        network = stack["networks"]["lan"]
        self.assertEqual(network["driver"], "bridge")
        self.assertEqual(network["driver_opts"]["com.docker.network.bridge.enable_icc"], "false")
        self.assertEqual(network["driver_opts"]["com.docker.network.bridge.enable_ip_masquerade"], "false")
        for role, service in stack["services"].items():
            port = {"server": 7443, "caddy": 8443}.get(role)
            if port:
                self.assertEqual(service["ports"], [f"10.21.8.5:{port}:{port}/tcp"])
                self.assertEqual(service["networks"], ["lan"])
                self.assertEqual(service["dns"], ["127.0.0.1"])
            else:
                self.assertEqual(service["network_mode"], "none")
                self.assertNotIn("ports", service)

    def test_only_bind_mounts_existing_paths_with_separate_private_keys_and_restore_scratch(self):
        services = self.compose()["services"]
        for role, service in services.items():
            for v in service["volumes"]:
                self.assertEqual(v["type"], "bind")
                self.assertFalse(v["bind"]["create_host_path"])
            volumes = {v["target"]: v["source"] for v in service["volumes"]}
            self.assertEqual(len(volumes), len(service["volumes"]))
            self.assertEqual(volumes.pop("/run/luma-host/ssd"), SSD + "/.luma-mounted")
            if role in ("archives", "restore"):
                self.assertEqual(volumes.pop("/run/luma-host/archive"), ARCHIVE + "/.luma-backup")
            self.assertEqual(set(v["target"] for v in service["volumes"] if not v["read_only"]), {
                "db": {"/var/lib/postgresql/data", "/pg"}, "web": {"/cache/previews", "/run/luma", "/surface"},
                "server": {"/data", "/cache", "/devices"},
                "caddy": {"/data"}, "archives": {"/backup", "/data"}, "restore": {"/cache"},
            }[role])
            self.assertEqual(volumes.get("/pg"), SSD + "/pg" if role in ("db", "server", "web", "archives") else None)
            self.assertEqual(volumes.get("/originals"), ORIGINALS if role in ("web", "server") else None)
            if role == "db":
                self.assertEqual(volumes["/var/lib/postgresql/data"], SSD + "/db")
            if role in ("server", "web", "archives", "restore"):
                self.assertEqual(volumes["/app"], SSD + "/current")
            if role in ("server", "archives"):
                self.assertEqual(volumes["/data"], SSD + "/data")
                self.assertEqual(volumes["/cache"], SSD + "/cache")
                self.assertEqual(volumes["/models"], SSD + "/models")
            if role == "server":
                self.assertEqual(volumes["/devices"], SSD + "/devices")
                self.assertEqual(volumes["/encoder"], SSD + "/encoder")
                self.assertEqual(volumes["/lightroom"], SSD + "/lightroom")
            if role in ("web", "caddy"):
                self.assertEqual(volumes["/run/luma"], SSD + "/run")
            if role == "web":
                self.assertEqual(volumes["/run/luma-public/root.crt"], SSD + "/public/root.crt")
                self.assertEqual(volumes["/encoder"], SSD + "/encoder")
                self.assertEqual(volumes["/cache/previews"], SSD + "/previews")
                self.assertEqual(volumes["/libs"], SSD + "/runtime/web")
            if role == "caddy":
                self.assertEqual(volumes["/data"], SSD + "/ca")
            if role == "archives":
                self.assertEqual(volumes["/backup"], ARCHIVE)
            if role == "restore":
                self.assertEqual(volumes, {"/cache": SSD + "/restore", "/backup": ARCHIVE, "/app": SSD + "/current"})
            if role != "caddy":
                self.assertNotIn(SSD + "/ca", volumes.values())
            if role != "server":
                self.assertNotIn(SSD + "/devices", volumes.values())

    def test_only_web_and_the_device_service_can_reach_the_private_surface_channel(self):
        for role, service in self.compose()["services"].items():
            mounts = [v for v in service["volumes"] if v["source"] == SSD + "/surface"]
            env = service["environment"]
            if role not in ("server", "web"):
                self.assertFalse(mounts)
                self.assertNotIn("LUMA_SURFACE_SOCKET", env)
                continue
            channel, = mounts
            self.assertEqual(channel["target"], "/surface")
            self.assertFalse(channel["bind"]["create_host_path"])
            self.assertEqual(channel["read_only"], role == "server")
            self.assertEqual(env["LUMA_SURFACE_SOCKET"], "/surface/worker.sock")
            if role == "server":
                self.assertEqual(env["LUMA_SURFACE_WEB_UID"], "22627")
            else:
                self.assertEqual(env["LUMA_SURFACE_SERVER_UID"], "22626")
                self.assertEqual(service["network_mode"], "none")

    def test_generic_gemma_overlay_is_independent_of_large_and_shares_only_the_socket_with_web_and_server(self):
        overlay = read_yaml(HERE.parent / "gemma.yaml")["services"]
        self.assertCountEqual(overlay, ("web", "gemma", "server"))
        service = overlay["gemma"]
        self.assertEqual(service["network_mode"], "none")
        self.assertTrue(service["read_only"])
        self.assertNotIn("ports", service)
        self.assertEqual(service["build"]["additional_contexts"], {"semantic": "../Semantic"})
        dockerfile = (HERE.parent / service["build"]["dockerfile"]).read_text()
        self.assertIn("embedding_gemma.py", dockerfile)
        self.assertIn("requirements-gemma560.txt", dockerfile)
        self.assertIn('"/app/query_cpu.py", "/model", "--gemma"', dockerfile)
        volumes = {v["target"]: v for v in service["volumes"]}
        self.assertCountEqual(volumes, ("/encoder", "/model"))
        self.assertTrue(volumes["/model"]["source"].endswith("/gemma-560"))
        self.assertTrue(volumes["/model"]["read_only"])
        self.assertFalse(volumes["/encoder"].get("read_only", False))
        web_socket, = overlay["web"]["volumes"]
        self.assertEqual(web_socket, dict(volumes["/encoder"], read_only=True))
        self.assertEqual(overlay["server"]["volumes"], [web_socket])
        for volume in volumes.values():
            self.assertFalse(volume["bind"]["create_host_path"])

    @unittest.skipUnless(shutil.which("docker-compose"), "requires local Compose config (no daemon)")
    def test_generic_web_compose_keeps_the_channel_opt_in(self):
        env = dict(PATH=os.environ["PATH"], HOME=str(self.project.parent), PGHOST="db",
                   LUMA_PASSWORD="fixture", WEB_IP="127.0.0.1", WEB_UID="1101", WEB_GID="1101",
                   ORIGINALS="/test/photos", LIGHTROOM="/test/lightroom", MODELS="/test/models",
                   DATA="/test/data", CACHE="/test/cache", BACKUP="/test/backup", WEB_STATE="/test/web")
        for extra in ([], ["-f", "surface.yaml"]):
            rendered = subprocess.check_output([
                "docker-compose", "--env-file", os.devnull, "-f", "compose.yaml", "-f", "web.yaml",
                *extra, "config", "--format", "json"], cwd=HERE.parent, env=env)
            for role, service in json.loads(rendered)["services"].items():
                mounts = [v for v in service["volumes"] if v["source"] == "/test/web/surface"]
                if not extra or role not in ("server", "web"):
                    self.assertFalse(mounts)
                    continue
                channel, = mounts
                self.assertEqual(channel["target"], "/surface")
                self.assertEqual(channel.get("read_only", False), role == "server")
                self.assertFalse(channel["bind"].get("create_host_path", False))
                values = service["environment"]
                self.assertEqual(values["LUMA_SURFACE_SOCKET"], "/surface/worker.sock")
                if role == "web":
                    self.assertEqual(values["LUMA_SURFACE_SERVER_UID"], "99")
                else:
                    self.assertEqual(values["LUMA_SURFACE_WEB_UID"], "1101")

    def test_clients_use_peer_auth_and_offline_python_with_read_only_scan_and_no_ai_jobs(self):
        services = self.compose()["services"]
        for role, item in services.items():
            env = item["environment"]
            self.assertFalse(any("PASSWORD" in key for key in env))
            if role in ("server", "web", "archives"):
                self.assertEqual((env["PGHOST"], env["PGUSER"], env["PGDATABASE"]), ("/pg", "luma", "luma"))
            elif role != "db":
                self.assertNotIn("PGHOST", env)
            if role not in ("caddy", "db"):
                self.assertEqual(item["working_dir"], "/app/deploy")
            if role in ("web",):
                self.assertEqual(env["PYTHONPATH"], "/libs/packages:/libs/torch")
                self.assertEqual(env["HOME"], "/tmp")
                self.assertEqual(env["TORCHINDUCTOR_CACHE_DIR"], "/tmp/torch")
                self.assertEqual(env["WEB_UID"], "22627")
            if role in ("web", "caddy"):
                self.assertEqual(env["WEB_IP"], IP)
        self.assertEqual(services["web"]["command"], ["python", "-Bs", "/app/deploy/webapp.py", "serve"])
        self.assertNotIn("encoder", services)
        server = services["server"]
        self.assertEqual(server["environment"]["LUMA_SCAN_INTERVAL"], "300")
        self.assertEqual(server["environment"]["LUMA_GEMMA_AUTO_ENQUEUE"], "off")
        self.assertNotIn("LUMA_SHARE_ENCODER", server["environment"])
        self.assertEqual(server["environment"]["LUMA_DEVICE_DIR"], "/devices")
        for role, script in (("server", "server.py"), ("archives", "archives.py"), ("restore", "restore.py")):
            self.assertEqual(services[role]["entrypoint"], ["python3", "-B"])
            self.assertEqual(services[role]["command"], [script] + ([] if role == "server" else ["serve"]))

    def test_database_only_starts_after_explicit_bootstrap_and_https_reuses_the_prepared_ca(self):
        services = self.compose()["services"]
        db, caddy = services["db"], services["caddy"]
        self.assertEqual(db["environment"]["PGHOST"], "/pg")
        self.assertIn("pg", db["command"][0])
        self.assertIn(".luma-ready", db["command"][0])
        self.assertIn("-k /pg -h ''", db["command"][0])
        self.assertNotIn("initdb", db["command"][0])
        self.assertIn("/data/caddy/pki/authorities/local/root.crt", caddy["command"][0])
        self.assertIn("/data/caddy/pki/authorities/local/root.key", caddy["command"][0])
        self.assertEqual(caddy["environment"]["XDG_DATA_HOME"], "/data")
        for service in (db, caddy):
            self.assertEqual(service["entrypoint"], ["sh", "-ec"])
            subprocess.run(["sh", "-nc", service["command"][0]], check=True)

    def test_health_checks_gate_only_required_dependencies_and_probe_live_services(self):
        services = self.compose()["services"]
        for role, item in services.items():
            upstream = {"server": "db", "web": "server", "caddy": "web",
                        "archives": "server", "restore": "archives"}.get(role)
            self.assertEqual(item.get("depends_on", {}),
                             {upstream: {"condition": "service_healthy"}} if upstream else {})
            check = item["healthcheck"]["test"]
            self.assertEqual(check[0], "CMD")
            if "-c" in check and check[1].startswith("python"):
                compile(check[-1], role, "exec")
            self.assertIn({"db": "psql", "server": "--check", "caddy": "root.crt", "web": "web.sock",
                           "archives": "archives.py status",
                           "restore": "restore.py status"}[role], " ".join(check))


class Bootstrap(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.data = self.root / "db"
        self.data.mkdir(mode=0o700)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("PG")}
        self.env.update(PGDATA=str(self.data), PGHOST=str(self.root))

    def bootstrap(self):
        with (HERE / "bootstrap.sh").open("rb") as script:
            return subprocess.run(["sh", "-s"], stdin=script, env=self.env, capture_output=True, text=True)

    def test_refuses_nonempty_data_before_invoking_postgres(self):
        marker = self.data / ".keep"
        marker.write_text("private")
        result = self.bootstrap()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("empty", result.stderr)
        self.assertEqual(list(self.data.iterdir()), [marker])
        self.assertEqual(marker.read_text(), "private")

    def start_cluster(self, web=False):
        result = self.bootstrap()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.data / ".luma-ready").is_file())
        if web:
            # This throwaway cluster substitutes the local test account for lumaweb.
            user = pwd.getpwuid(os.getuid()).pw_name
            with (self.data / "pg_ident.conf").open("a") as mapping:
                mapping.write(f"private {user} luma\n")
        subprocess.run(["pg_ctl", "-D", self.data, "-o", f"-k {self.root} -h ''",
                        "-l", self.root / "log", "-w", "start"], env=self.env, capture_output=True, check=True)
        self.addCleanup(subprocess.run, ["pg_ctl", "-D", self.data, "-m", "fast", "-w", "stop"],
                        env=self.env, capture_output=True, check=True)

    @unittest.skipUnless(shutil.which("initdb"), "requires PostgreSQL 15+ tools")
    def test_fresh_peer_cluster_restricts_role_and_cannot_be_reinitialized(self):
        self.start_cluster()
        client = ["psql", "-XwAt", "-d", "luma", "-c"]
        line = subprocess.check_output(client + ["""
            SELECT current_setting('listen_addresses')='',
                   NOT (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls),
                   rolcanlogin AND rolpassword IS NULL,
                   has_schema_privilege('luma', 'public', 'CREATE,USAGE'),
                   has_database_privilege('luma','luma','CONNECT,TEMP'),
                   (SELECT nspowner=r.oid FROM pg_namespace WHERE nspname='luma_ai')
              FROM pg_authid r WHERE rolname='luma'
            """], env=self.env, text=True)
        self.assertEqual(line.strip(), "t|t|t|t|t|t")
        self.assertEqual(subprocess.check_output(client + [
            "SELECT type,auth_method FROM pg_hba_file_rules ORDER BY line_number"
        ], env=self.env, text=True).splitlines(), ["local|peer", "local|peer"])
        self.assertCountEqual(subprocess.check_output(client + [
            "SELECT sys_name,pg_username FROM pg_ident_file_mappings"
        ], env=self.env, text=True).splitlines(), ["lumasvc|luma", "lumaweb|luma"])
        self.assertNotEqual(self.bootstrap().returncode, 0)
        self.assertEqual(subprocess.check_output(client + ["SELECT 1"], env=self.env), b"1\n")

    def import_admin(self, payload):
        return subprocess.run([sys.executable, "-Bs", HERE / "admin.py"], input=payload, env=self.env,
                              cwd=HERE.parent, capture_output=True)

    def test_rejects_cleartext_or_a_malformed_verifier_without_echoing_it(self):
        for value in (b"not an Argon2id verifier", b"$argon2id$v=19$m=65536,t=3,p=4$" + b"z"*22 + b"$" + b"x"*43):
            result = self.import_admin(value)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(b"Invalid", result.stderr)
            self.assertNotIn(value, result.stdout + result.stderr)


    @unittest.skipUnless(shutil.which("initdb") and importlib.util.find_spec("argon2"),
                         "requires PostgreSQL tools and the Luma Web runtime")
    def test_import_once_then_sign_in_with_only_the_original_credential(self):
        from argon2 import PasswordHasher
        import secrets
        self.start_cluster(web=True)
        self.env.update(PGUSER="luma", PGDATABASE="luma")
        subprocess.run([sys.executable, "-Bs", "-c", "import webapp; webapp.install()"],
                       cwd=HERE.parent, env=self.env, check=True)
        password = secrets.token_urlsafe(32)
        first = PasswordHasher().hash(password).encode()
        second = PasswordHasher().hash(secrets.token_urlsafe(32)).encode()
        result = self.import_admin(first + b"\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn(first, result.stdout + result.stderr)
        result = self.import_admin(second)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"already", result.stderr)
        self.assertNotIn(second, result.stdout + result.stderr)
        subprocess.run([sys.executable, "-Bs", "-c",
                        "import webapp,sys; sys.exit(not webapp.sign_in('admin',sys.stdin.read()))"],
                       input=password, text=True, cwd=HERE.parent, env=self.env, check=True)


if __name__ == "__main__":
    unittest.main()
