"""Durable Web maintenance queue. One NAS coordinator, one physical rename per file."""
import asyncio
import os
import threading
import time
from uuid import uuid4
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from aiohttp import web
from psycopg.types.json import Jsonb
from ai_paths import parents
from server import database
import jobs
from job_results import SEMANTIC_DELTAS
import protection
from path_disk import call, directory, parts, regular, require, Review, shared
from path_plan import candidates, day, join, policy, rule_set

LOCK = 260106
PAGE = 60


def install(db):
    db.execute("""
        CREATE TABLE IF NOT EXISTS public.path_batches(
          id text PRIMARY KEY, created timestamptz DEFAULT now(), scope text, fallback text, zone text,
          state text NOT NULL, note text DEFAULT '', reverse boolean DEFAULT false);
        ALTER TABLE public.path_batches ADD COLUMN IF NOT EXISTS version bigint NOT NULL DEFAULT 0;
        CREATE TABLE IF NOT EXISTS public.path_items(
          batch text REFERENCES public.path_batches ON DELETE CASCADE, n int, plan jsonb,
          state text DEFAULT 'preview', reason text, selected boolean DEFAULT false,
          PRIMARY KEY(batch,n));
        CREATE INDEX IF NOT EXISTS path_queue ON public.path_items(batch,state,n);
        -- A cursor over the full queue can walk every finished row before
        -- it reaches the next eligible group. Keep that prefix out entirely.
        CREATE INDEX IF NOT EXISTS path_pending ON public.path_items(batch,state,n)
            WHERE state IN ('moving','waiting');
        DO $$ BEGIN
            IF to_regclass('luma_ai.jobs') IS NOT NULL THEN
                CREATE INDEX IF NOT EXISTS path_job_location ON luma_ai.jobs(location) WHERE location IS NOT NULL;
            END IF;
        END $$;
    """)


def moving(db, key):
    return bool(db.execute("SELECT 1 FROM public.path_items WHERE batch=%s AND state='moving' LIMIT 1",
                           (key,)).fetchone())


def status(db, requested, page, category):
    history = [dict(id=k, at=t, scope=s, state=a) for k,t,s,a in db.execute("""
        SELECT id,to_char(created AT TIME ZONE 'Asia/Shanghai','MM-DD HH24:MI'),scope,state
        FROM public.path_batches ORDER BY created DESC LIMIT 40""")]
    if not history:
        return dict(history=[], rows=[], state="idle")
    key = requested or history[0]["id"]
    batch = db.execute("SELECT scope,state,note,reverse,version FROM public.path_batches WHERE id=%s FOR SHARE", (key,)).fetchone()
    require(batch, "批次不存在")
    scope, state, note, reverse, version = batch
    counts, selected = {}, 0
    for reason, count, chosen in db.execute("""
        SELECT reason,count(*),count(*) FILTER (WHERE selected) FROM public.path_items
        WHERE batch=%s GROUP BY reason""", (key,)):
        counts[reason] = count
        selected += chosen
    total = sum(counts.values())
    match = counts.get(category, 0) if category else total
    page = min(page, max(0, (match - 1) // PAGE))
    rows = []
    for n, item, reason, chosen in db.execute("""
        SELECT n,plan,reason,selected FROM public.path_items
        WHERE batch=%s AND (%s::text='' OR reason=%s) ORDER BY n LIMIT %s OFFSET %s
    """, (key, category, category, PAGE, page*PAGE)):
        rows.append(dict(n=n, reason=reason, selected=chosen, renames=item.get("renames"),
                         **{k:item[k] for k in ("src","dst","names","disks","rule")}))
    return dict(id=key, state=state, version=version, moving=moving(db, key), scope=scope, note=note,
                counts=counts, total=total, selected=selected,
                rows=rows, page=page, more=match > (page+1)*PAGE, reverse=reverse, history=history)


def request_action(db, data):
    action, key = data.get("action"), data.get("id", "")
    page, category = data.get("page", 0), data.get("category", "")
    require(type(page) is int and 0 <= page <= 100000 and isinstance(key,str)
            and isinstance(category,str), "请求格式有误")
    if action == "status":
        return status(db, key, page, category)
    db.execute("SELECT pg_advisory_xact_lock(260107)")
    busy = db.execute("""SELECT id,state FROM public.path_batches
                         WHERE state IN ('scan','run','pausing','paused','blocked')""").fetchone()
    if action == "scan":
        require(not busy, "请先完成或结束当前批次")
        scope, fallback, zone = [data.get(k, "") for k in ("scope", "fallback", "zone")]
        require(all(isinstance(s,str) and len(s)<1024 for s in (scope,fallback,zone)), "格式错误")
        parts(scope)
        day(fallback)
        if zone:
            ZoneInfo(zone)
        call()
        key = uuid4().hex
        db.execute("UPDATE public.path_batches SET state='expired' WHERE state='preview'")
        db.execute("""INSERT INTO public.path_batches(id,scope,fallback,zone,state)
                      VALUES(%s,%s,%s,%s,'scan')""", (key,scope,fallback,zone))
    else:
        row = db.execute("SELECT state,reverse,version FROM public.path_batches WHERE id=%s FOR UPDATE", (key,)).fetchone()
        require(row and (not busy or busy[0]==key), "批次已更新，请刷新")
        state, reverse, version = row
        if action in ("select", "all", "clear", "run"):
            require(type(data.get("version")) is int and data["version"] == version,
                    "选择已变化，请刷新后重新核对")
        if state == "preview" and action in ("select","all","clear"):
            n = data.get("n")
            require(action != "select" or type(n) is int and type(data.get("checked")) is bool, "请选择照片组")
            db.execute("""UPDATE public.path_items SET selected=%s WHERE batch=%s AND reason='可整理'
                          AND (%s::int IS NULL OR n=%s)""",
                       (data["checked"] if action=="select" else action=="all", key,
                        n if action=="select" else None, n if action=="select" else None))
            db.execute("UPDATE public.path_batches SET version=version+1 WHERE id=%s", (key,))
            return status(db, key, page, category)
        if action in ("run","undo") and state == ("preview" if action=="run" else "done"):
            require(data.get("confirmed") is True, "请先核对 Lightroom 引用及其他传输")
            before = "preview" if action=="run" else "moved"
            result = db.execute("""UPDATE public.path_items SET state='waiting',reason='等待处理'
                               WHERE batch=%s AND selected AND state=%s""", (key, before))
            require(result.rowcount, "没有可处理项目")
            db.execute("UPDATE public.path_batches SET state='run',reverse=%s,note='' WHERE id=%s", (action=="undo",key))
        elif action == "pause" and state in ("scan","run"):
            db.execute("UPDATE public.path_batches SET state=%s WHERE id=%s",("stopped" if state=="scan" else "pausing", key))
        elif action == "resume" and state in ("paused","blocked"):
            db.execute("UPDATE public.path_batches SET state='run',note='' WHERE id=%s",(key,))
        elif action == "stop" and state=="paused":
            require(not moving(db, key), "请先继续，核对中断的整理操作")
            next_state, reason = ("moved", "已整理") if reverse else ("skipped", "已停止")
            db.execute("UPDATE public.path_items SET state=%s,reason=%s WHERE batch=%s AND state='waiting'",
                       (next_state, reason, key))
            db.execute("UPDATE public.path_batches SET state='done' WHERE id=%s",(key,))
        else:
            raise Review("当前批次状态已变化，请刷新")
    return status(db,key,0,"")


async def api(request):
    from webapp import fields_of
    if request.headers.getall("X-Luma-Site", []) != ["2"]:
        raise web.HTTPForbidden()
    if not os.getenv("LUMA_PATHS"):
        return web.json_response(dict(error="此 NAS 尚未配置整理服务"), status=503)
    data = await fields_of(request)
    def run():
        require(isinstance(data, dict), "请求格式有误")
        with database() as db:
            return request_action(db,data)
    try:
        result = await asyncio.to_thread(run)
    except (ValueError, Review, OSError, ZoneInfoNotFoundError) as e:
        return web.json_response(dict(error=str(e) if isinstance(e,Review) else "核对日期、目录或 NAS 整理服务"),status=409)
    return web.json_response(result, headers={"Cache-Control":"no-store"})


def scan(db, key, scope, fallback, zone):
    rows = []
    def flush():
        if rows:
            with db.cursor() as cur:
                cur.executemany("""INSERT INTO public.path_items(batch,n,plan,reason)
                                   VALUES(%s,%s,%s,%s)""",rows)
            rows.clear()
        db.commit()
    if db.execute("SELECT 1 FROM public.path_items WHERE batch=%s LIMIT 1",(key,)).fetchone():
        db.execute("UPDATE public.path_batches SET state='stopped', note='扫描中断，请重新扫描' WHERE id=%s",(key,))
        return
    for n, item in enumerate(candidates(db,scope,fallback,zone), 1):
        rows.append((key,n,Jsonb(item),item["reason"]))
        if len(rows)>=500:
            flush()
            if db.execute("SELECT state FROM public.path_batches WHERE id=%s",(key,)).fetchone()[0]!="scan":
                break
    flush()
    db.execute("""UPDATE public.path_batches SET state=CASE WHEN state='scan' THEN 'preview' ELSE 'stopped' END
                  WHERE id=%s""",(key,))


def preserve_policy(db, item, src, dst, undo, recover):
    rules = rule_set(db)
    label = item["rule"]
    require(policy(rules,src)==label, "来源保护设置已变化")
    target = policy(rules,dst)
    if label != target:
        require(not undo and label and not target and dst.endswith("/"+label), "目标保护设置已变化")
        entries = call(list=dst)
        # A crash may have rolled back the new exclusion after some renames.
        # Only ctime may differ. The disk worker rechecks both ends before continuing.
        expected = {item.get("renames", {}).get(n, n): proof for n, proof in item["files"].items()} if recover else {}
        require(not entries["children"] and not entries.get("other", True), "保护目录已被占用")
        for name, actual in entries["files"].items():
            proof = expected.get(name)
            require(proof and actual and actual[0] == proof[0] and actual[1][:4] == proof[1][:4],
                    "保护目录已被占用")
        if "保留本机副本" in label:
            db.execute("INSERT INTO public.nas_exclusions VALUES(%s,false) ON CONFLICT DO NOTHING",(dst,))
        if "不参与 AI 分析" in label:
            protection.exclude(db,dst,False)


def relocate(db, item, reverse, recover, stores):
    src, dst = (item["dst"],item["src"]) if reverse else (item["src"],item["dst"])
    stem, target_stem = item["stem"], item.get("target_stem", item["stem"])
    renames = item.get("renames", {})
    if reverse:
        stem, target_stem = target_stem, stem
        renames = {v:k for k,v in renames.items()}
    source, target = join(src,stem), join(dst,target_stem)
    # Serialize policy edits and lease acquisition only for this group.
    protection.head(db, True)
    db.execute("LOCK TABLE public.nas_exclusions IN SHARE ROW EXCLUSIVE MODE")
    preserve_policy(db, item, src, dst, reverse, recover)
    if "revision" in item:
        old = db.execute("""SELECT stamps,files,photo,capture FROM public.nas_groups
                          WHERE location=%s AND state='ready' AND revision=%s FOR UPDATE""",
                         (source,item["revision"])).fetchone()
        require(old, "索引已变化，请重新扫描")
        stamps, files, photo, capture = old
        occupied = db.execute("SELECT state FROM public.nas_groups WHERE location=%s FOR UPDATE",(target,)).fetchone()
        require(not occupied or occupied[0]=="missing", "目标已登记")
        # Even a missing inventory entry may still own unique analysis keys.
        # Reserve the input tables through commit so a concurrent writer cannot
        # create a conflict between this check and the post-rename re-key.
        rated = db.execute("SELECT to_regclass('luma_ai.rated_inputs')").fetchone()[0]
        tables = {table for _, table in stores}
        if rated:
            tables.add("luma_ai.rated_inputs")
        for table in sorted(tables):
            db.execute(f"LOCK TABLE {table} IN SHARE ROW EXCLUSIVE MODE")
            require(not db.execute(f"SELECT 1 FROM {table} WHERE location=%s", (target,)).fetchone(),
                    "目标仍有分析输入，请先核对索引")
        require(not protection.removed(db,[source,target]), "涉及删除记录")
        if stores:
            require(not db.execute("""SELECT FROM luma_ai.jobs WHERE location=%s AND lease IS NOT NULL
                                      AND expires>clock_timestamp() LIMIT 1""",(source,)).fetchone(), "分析中，请稍后重试")
        require(set(stamps)==(set(renames) if renames else set(item["names"])) and all(shared(item["files"][n][1],s) for n,s in stamps.items()),
                "文件版本已变化")
    updated = call(move=dict(src=src,dst=dst,files=item["files"],stem=stem, target_stem=target_stem,
                             renames=renames or {n:n for n in item["files"]}, undo=reverse,recover=recover))
    # shfs can cache the old directory entry briefly. Never publish a
    # fabricated stamp. Leave a durable intent until the union confirms it.
    current = {}
    for attempt in range(16):
        try:
            with directory("/originals",dst) as fd:
                current = {name:regular(fd,name) for name in updated}
        except Review as error:
            # The disk operation succeeded. Never mark this intent as skipped.
            raise RuntimeError("Shared mount changed after rename") from error
        if all(s and shared(updated[n][1],s) for n,s in current.items()):
            break
        time.sleep(0.1)
    else:
        raise RuntimeError("Shared mount did not confirm the rename")
    item["files"] = updated
    if "revision" not in item:
        return
    for member in files:
        name = member["path"].rpartition("/")[2]
        member["path"] = join(dst, renames.get(name,name))
    db.execute("""UPDATE public.nas_groups SET state='missing',photo=NULL,files='[]',capture=NULL,
                  revision=DEFAULT,observation=NULL WHERE location=%s""",(source,))
    revision, = db.execute("""INSERT INTO public.nas_groups(location,state,stamps,observed,files,photo,capture)
        VALUES(%s,'ready',%s,%s,%s,%s,%s) ON CONFLICT(location) DO UPDATE SET state='ready',
        stamps=excluded.stamps,observed=excluded.observed,files=excluded.files,photo=excluded.photo,
        capture=excluded.capture,revision=excluded.revision,observation=NULL RETURNING revision""",
        (target,Jsonb({renames.get(n,n):current[renames.get(n,n)] for n in stamps}),time.time(),Jsonb(files),photo,Jsonb(capture))).fetchone()
    # Re-key existing inputs, retaining the actual vectors, landmarks and poses.
    # The mirror trigger publishes the new path. Also invalidate its old key.
    if any(profile == jobs.POSE_PROFILE for profile, _ in stores):
        # The pose_inputs trigger invalidates derived geometry on version
        # changes. Rebind views before changing the version of this input.
        jobs.surface_store.relocate_views(db, item["revision"], revision)
    for profile, table in stores:
        changed = db.execute(f"""UPDATE {table} SET location=%s, parents=%s, revision=%s
                                 WHERE location=%s AND revision=%s""",
                             (target, parents(target), revision, source, item["revision"])).rowcount
        if changed and profile in SEMANTIC_DELTAS:
            db.execute(f"""INSERT INTO {SEMANTIC_DELTAS[profile]}(location) VALUES(%s)
                           ON CONFLICT(location) DO UPDATE SET seq=DEFAULT""",(source,))
    if rated:
        db.execute("""UPDATE luma_ai.rated_inputs SET location=%s,revision=%s WHERE location=%s AND revision=%s""",
                   (target,revision,source,item["revision"]))
    if stores:
        db.execute("""UPDATE luma_ai.jobs SET location=%s,revision=%s WHERE location=%s AND revision=%s""",
                   (target,revision,source,item["revision"]))
    item["revision"] = revision


def execute(db, key, reverse, stop):
    if not db.execute("SELECT pg_try_advisory_lock(260042)").fetchone()[0]:
        db.execute("UPDATE public.path_batches SET note='等待图库扫描释放目录' WHERE id=%s",(key,))
        db.commit()
        stop.wait(2)
        return
    stores = list(jobs.stores(db))
    db.execute("UPDATE public.path_batches SET note='' WHERE id=%s",(key,))
    while not stop.is_set():
        state, = db.execute("SELECT state FROM public.path_batches WHERE id=%s", (key,)).fetchone()
        if state=="pausing":
            db.execute("UPDATE public.path_batches SET state='paused' WHERE id=%s",(key,))
            return
        order = "DESC" if reverse else "ASC"
        row = db.execute(f"""SELECT n,plan,state FROM public.path_items WHERE batch=%s AND state IN ('moving','waiting')
                             ORDER BY state,n {order} LIMIT 1""",(key,)).fetchone()
        if not row:
            db.execute("UPDATE public.path_batches SET state='done' WHERE id=%s",(key,))
            return
        n,item,phase = row
        db.execute("UPDATE public.path_items SET state='moving' WHERE batch=%s AND n=%s",(key,n))
        db.commit()
        try:
            relocate(db,item,reverse,phase=="moving",stores)
        except Review as error:
            db.rollback()
            if phase == "moving":
                raise
            db.execute("""UPDATE public.path_items SET state='review',reason=%s
                          WHERE batch=%s AND n=%s""",(str(error),key,n))
        else:
            db.execute("""UPDATE public.path_items SET state=%s,plan=%s,reason=%s WHERE batch=%s AND n=%s""",
                       ("undone" if reverse else "moved",Jsonb(item),"已撤销" if reverse else "已整理",key,n))
        db.commit()


def work(stop):
    while not stop.wait(0.6):
        key = None
        try:
            with database() as db:
                if not db.execute("SELECT pg_try_advisory_lock(%s)",(LOCK,)).fetchone()[0]:
                    continue
                row = db.execute("""SELECT id,state,scope,fallback,zone,reverse FROM public.path_batches
                                  WHERE state IN ('scan','run','pausing') ORDER BY created LIMIT 1""").fetchone()
                if not row:
                    continue
                key,state,scope,fallback,zone,reverse = row
                if state=="scan":
                    scan(db,key,scope,fallback,zone)
                elif state=="pausing":
                    db.execute("UPDATE public.path_batches SET state='paused' WHERE id=%s",(key,))
                else:
                    execute(db,key,reverse,stop)
        except Exception as error:
            if key:
                try:
                    with database() as db:
                        note = str(error) if isinstance(error,Review) else "请检查磁盘与服务状态 · "+type(error).__name__
                        db.execute("""UPDATE public.path_batches SET state=%s,note=%s WHERE id=%s""",
                                   ("failed" if state=="scan" else "blocked",note,key))
                except Exception:
                    stop.wait(3)


async def lifecycle(app):
    if not os.getenv("LUMA_PATHS"):
        yield
        return
    with database() as db:
        install(db)
    stop = threading.Event()
    thread = threading.Thread(target=work,args=(stop,),daemon=True)
    thread.start()
    try:
        yield
    finally:
        stop.set()
        await asyncio.to_thread(thread.join, 8)
