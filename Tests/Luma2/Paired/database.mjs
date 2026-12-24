import {PGlite} from "@electric-sql/pglite";
import {PGLiteSocketServer} from "@electric-sql/pglite-socket";
import {lstatSync, mkdirSync} from "node:fs";

const root = process.env.PGHOST;
if (!/^\/private\/tmp\/luma-paired\.[a-zA-Z0-9]{8}$/.test(root) ||
    !lstatSync(root).isDirectory() || lstatSync(root).mode & 0o077) throw Error("Expected private PGHOST");
const dataDir = root + "/data-pg";
mkdirSync(dataDir, {mode:0o700});
const startParams = [...PGlite.defaultStartParams, "-c", "listen_addresses="];
const seed = await PGlite.create({dataDir, startParams});
await seed.exec("CREATE DATABASE luma");
await seed.close();
const db = await PGlite.create({dataDir, startParams, database:"luma"});
await db.exec(`
  CREATE ROLE luma LOGIN;
  GRANT CONNECT,TEMPORARY ON DATABASE luma TO luma;
  GRANT USAGE,CREATE ON SCHEMA public TO luma;
  CREATE SCHEMA luma_ai AUTHORIZATION luma;
  SET SESSION AUTHORIZATION luma;
  SET search_path=pg_catalog;
  SET statement_timeout=5000;
`);
const server = new PGLiteSocketServer({db, path:root + "/.s.PGSQL.5432", maxConnections:10});
await server.start();
process.once("SIGTERM", async () => { await server.stop(); await db.close(); });
