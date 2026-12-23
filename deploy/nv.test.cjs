// Browser-level behavior against the same synthetic DOM as the gallery. No worker or network.
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const { setImmediate: tick } = require("node:timers/promises");
const { Window } = require("happy-dom");

const token = "a".repeat(43);
const idle = { state: "idle", paired: false, ready: true, running: false, cuda: "12.8", capability: "8.9",
  vramMiB: 16375, dpapi: "ok", model: "", completed: 0, failed: 0, task: "auto",
  profile: "", dimensions: null, largeAvailable: true,
  message: "本机检查通过，可以配对。", host: "", name: "", port: 7443 };

async function open(t, status = idle, fragment = token) {
  const window = new Window({ url: "http://127.0.0.1:38413/#" + fragment,
    settings: { disableJavaScriptFileLoading: true, disableCSSFileLoading: true, handleDisabledFileLoadingAsSuccess: true } });
  t.after(() => window.happyDOM.close());
  const { document, history, location } = window;
  document.write(fs.readFileSync(__dirname + "/nv/index.html", "utf8"));
  const calls = [];
  let timer;
  const page = { window, calls, get: id => document.getElementById(id),
    respond: () => Response.json(status),
    get delay() { return timer?.delay; },
    async poll() { timer.fn(); await tick(); }
  };
  vm.runInNewContext(fs.readFileSync(__dirname + "/nv/app.js", "utf8"), {
    window, document, history, location, AbortSignal,
    setTimeout(fn, delay) { timer = { fn, delay }; return 1; }, clearTimeout() { timer = undefined; },
    async fetch(url, options) {
      const request = { url, ...options, data: JSON.parse(options.body) };
      calls.push(request);
      return page.respond(request.data);
    }
  });
  await tick();
  return page;
}

test("the tray fragment is removed, used only for same-origin API authorization and kept out of storage", async t => {
  const { window, calls } = await open(t);
  assert.equal(window.location.href, "http://127.0.0.1:38413/");
  assert.equal(calls.length, 1);
  const [call] = calls;
  assert.equal(call.url, "/api");
  assert.equal(call.method, "POST");
  assert.deepEqual(call.data, { action: "status" });
  assert.equal(call.headers.Authorization, "Bearer " + token);
  assert.equal(call.headers["Content-Type"], "application/json");
  assert.equal(call.mode, "same-origin");
  assert.equal(call.credentials, "omit");
  assert.equal(call.redirect, "error");
  assert.equal(call.cache, "no-store");
  assert.equal(window.localStorage.length + window.sessionStorage.length, 0);
  assert.ok(!window.document.body.outerHTML.includes(token));
});

test("a bookmark cannot control the node and asks the user to reopen from the tray", async t => {
  const { calls, get } = await open(t, idle, "");
  assert.equal(calls.length, 0);
  assert.match(get("message").textContent, /托盘/);
  assert.equal(get("workspace").hidden, true);
  assert.equal(get("controls").hidden, true);
});

test("show only reported GPU, model and credential health; checking does not contact the NAS", async t => {
  const { calls, get } = await open(t);
  assert.equal(get("workspace").hidden, false);
  assert.equal(get("state").textContent, "待配对");
  assert.equal(get("message").textContent, idle.message);
  assert.equal(get("health").textContent, "检查通过");
  assert.equal(get("cuda").textContent, "CUDA 12.8");
  assert.equal(get("capability").textContent, "8.9");
  assert.equal(get("vram").textContent, "16,375 MiB");
  assert.equal(get("dpapi").textContent, "DPAPI 正常");
  assert.equal(get("model").textContent, "未加载");
  assert.equal(get("configuration").hidden, true);
  assert.equal(get("vector").hidden, true);
  assert.match(get("capabilities").textContent, /Large 256/);
  get("check").click();
  await tick();
  assert.deepEqual(calls.at(-1).data, { action: "check" });
});

const code = "luma1.worker." + "a".repeat(64) + "." + "z".repeat(43);
const paired = { ...idle, paired: true, state: "paused", host: "192.168.1.10", name: "工作站 <i>01", message: "配对成功。" };
const semantic = { ...paired, task: "semantic", poseAvailable: true, model: "SigLIP 2 Large 256",
  profile: "semantic/Siglip2-787800c8-sRGB2560-v1", dimensions: 1024 };
const pose = { ...paired, task: "pose-v4", poseAvailable: true, dimensions: null,
  model: "RTMPose-m + SAM 3D Body", profile: "pose/YOLOX-tiny-RTMPose-m-SAM3DB-H-RGB2560-v4" };

test("automatic standby lists installed profiles without requiring a model choice or start button", async t => {
  const node = { ...paired, running: true, state: "waiting", task: "auto", largeAvailable: true,
    gemmaAvailable: true, poseAvailable: true, surfaceInstalled: true, model: "", profile: "", dimensions: null };
  const { get, calls, poll, window } = await open(t, node);
  assert.equal(get("state").textContent, "自动待命");
  assert.equal(get("start").hidden, true);
  assert.equal(get("pause").hidden, false);
  assert.equal(window.document.querySelectorAll("[aria-pressed]").length, 0);
  assert.equal(get("model").textContent, "未加载");
  assert.match(get("capabilities").textContent, /Large 256.*Gemma 2.*三维姿态/);
  assert.match(get("surface-state").textContent, /按需核验/);
  node.gemmaAvailable = "true";
  await poll();
  assert.doesNotMatch(get("capabilities").textContent, /Gemma/);
  assert.ok(calls.every(call => call.data.action === "status"));
});

test("the face task displays candidate-only CUDA processing with no identity or extra controls", async t => {
  const node = { ...paired, task: "face", faceAvailable: true, state: "working", running: true,
    model: "SCRFD-10GF + LVFace-B · CUDA", profile: "face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2", dimensions: 512 };
  const { get, window, calls, poll } = await open(t, node);
  assert.match(window.document.title, /人脸候选/);
  assert.match(get("capabilities").textContent, /人脸候选.*CUDA/);
  assert.equal(get("model").textContent, node.model);
  assert.equal(get("dimensions").textContent, "512 维");
  assert.equal(get("start").hidden, true);
  node.faceAvailable = "true";
  await poll();
  assert.doesNotMatch(get("capabilities").textContent, /人脸/);
  assert.ok(calls.every(call => call.data.action === "status"));
});

test("only the model being loaded or used is shown while the node switches profiles itself", async t => {
  const node = { ...paired };
  const { get, calls, poll, window } = await open(t, node);
  for (const task of [semantic, pose, { task: "gemma", model: "EmbeddingGemma 2 · 560", dimensions: 768,
    profile: "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1" }]) {
    Object.assign(node, task, { state: "starting", running: true });
    await poll();
    assert.equal(get("model-label").textContent, "正在加载");
    assert.equal(get("model").textContent, task.model);
    node.state = "working";
    await poll();
    assert.equal(get("profile").textContent, task.profile);
    assert.equal(get("configuration").hidden, false);
    assert.equal(get("vector").hidden, !task.dimensions);
    assert.equal(get("dimensions").textContent, task.dimensions ? task.dimensions + " 维" : "");
    assert.equal(get("start").hidden, true);
  }
  assert.match(window.document.title, /Gemma/);
  Object.assign(node, idle, { state: "waiting", running: true, paired: true });
  await poll();
  assert.equal(get("configuration").hidden, true);
  assert.equal(get("model").textContent, "未加载");
  assert.ok(calls.every(call => call.data.action === "status"));
});

test("SAM availability distinguishes installed files, verified runtime, and degraded pose-only fallback", async t => {
  const node = { ...paired };
  const { get, calls, poll } = await open(t, node);
  assert.equal(get("surface").hidden, true);
  Object.assign(node, pose, { running: true, state: "working" });
  await poll();
  assert.equal(get("surface").hidden, false);
  assert.match(get("surface").textContent, /SAM 原生网格/);
  assert.match(get("surface-state").textContent, /未安装/);
  Object.assign(node, { surfaceInstalled: true, surfaceAvailable: true });
  await poll();
  assert.match(get("surface-state").textContent, /可用.*复用.*逐人.*临时.*整张原片/);
  Object.assign(node, { surfaceAvailable: "true", surfaceFailed: true, warning: "仅姿态 <b>可用" });
  await poll();
  assert.match(get("surface-state").textContent, /暂不可用/);
  assert.equal(get("warning").textContent, node.warning);
  assert.equal(get("warning").querySelector("b"), null);
  assert.ok(calls.every(call => call.data.action === "status"));
});

test("automatic task changes preserve the node's activity and do not recount earlier results", async t => {
  const node = { ...semantic, running: true, state: "working" };
  const { get, poll } = await open(t, node);
  Object.assign(node, { completed: 9, failed: 3 });
  await poll();
  Object.assign(node, pose, { running: true, state: "working", completed: 10, failed: 3 });
  await poll();
  assert.equal(get("activity").hidden, false);
  assert.equal(get("events").children.length, 2);
  assert.match(get("events").firstElementChild.textContent, /接收 1 个结果/);
  assert.equal(get("completed").textContent, "10");
  assert.equal(get("failed").textContent, "3");
});

test("pair in place, clear the invitation, then show the actual node name and server without HTML", async t => {
  const page = await open(t);
  const { get, calls } = page;
  assert.equal(get("pairing").hidden, false);
  assert.equal(get("port").value, "7443");
  assert.equal(get("code").type, "password");
  get("host").value = " 192.168.1.10 ";
  get("name").value = " 影像工作站 ";
  get("code").value = code;
  page.respond = () => Response.json({ ...idle, state: "pairing" });
  get("pair").click();
  assert.equal(get("code").value, "");
  await tick();
  assert.deepEqual(calls.at(-1).data,
    { action: "pair", host: "192.168.1.10", port: 7443, name: "影像工作站", code });
  assert.equal(page.delay, 150);
  page.respond = () => Response.json({ ...paired, state: "waiting", running: true });
  await page.poll();
  assert.deepEqual(calls.at(-1).data, { action: "status" });
  assert.equal(get("state").textContent, "自动待命");
  assert.equal(get("start").hidden, true);
  assert.equal(get("pairing").hidden, true);
  assert.equal(get("identity").hidden, false);
  assert.equal(get("endpoint").textContent, "192.168.1.10:7443");
  assert.equal(get("node-name").textContent, paired.name);
  assert.equal(get("node-name").querySelector("i"), null);
});

test("reject non-private IPs, ports, invalid names and non-worker codes without sending secrets", async t => {
  const { get, calls } = await open(t);
  for (const [field, value, hint] of [
    ["host", "172.32.0.1", /内网/], ["host", "10.1.2.999", /内网/], ["host", "127.0.0.1", /内网/],
    ["port", "65536", /端口/], ["name", "C:\\Luma", /名称/], ["name", " ", /名称/],
    ["code", code.replace("worker", "mac"), /计算节点/]
  ]) {
    get("host").value = "172.31.0.1";
    get("port").value = "7443";
    get("name").value = "Windows";
    get("code").value = code;
    get(field).value = value;
    get("pair").click();
    assert.match(get("form-error").textContent, hint);
    assert.equal(get("code").value, "");
    assert.equal(calls.length, 1);
    assert.equal(get("form-error").textContent.includes(code), false);
  }
});

test("recheck, polling and failures preserve typing, disable pairing until ready and never guess GPU values", async t => {
  const current = { ...idle, state: "checking", ready: false, cuda: "", vramMiB: 0, capability: "", dpapi: "unknown" };
  const { get, poll } = await open(t, current);
  assert.equal(get("check").disabled, true);
  assert.equal(get("fields").disabled, true);
  assert.equal(get("cuda").textContent, "—");
  assert.equal(get("vram").textContent, "—");
  Object.assign(current, { state: "error", message: "请检查凭据保护。", dpapi: "failed" });
  await poll();
  assert.equal(get("check").disabled, false);
  assert.equal(get("fields").disabled, true);
  assert.equal(get("state").textContent, "需要处理");
  assert.equal(get("message").textContent, current.message);
  assert.match(get("dpapi").textContent, /失败/);
  Object.assign(current, idle);
  await poll();
  assert.equal(get("fields").disabled, false);
  get("port").value = "";
  get("name").value = "节点 A";
  await poll();
  assert.equal(get("port").value, "");
  assert.equal(get("name").value, "节点 A");
});

test("resume, observe accepted results and failed attempts, distinguish NAS and local pause, then resume", async t => {
  const node = { ...paired };
  const page = await open(t, node);
  const { get, poll, calls } = page;
  assert.equal(get("start").disabled, false);
  assert.equal(get("pause").hidden, true);
  Object.assign(node, { state: "working", running: true, completed: 13, failed: 2 });
  get("start").click();
  await tick();
  assert.deepEqual(calls.at(-1).data, { action: "start" });
  assert.equal(page.delay, 2000);
  assert.equal(get("state").textContent, "正在分析");
  assert.equal(get("completed").textContent, "13");
  assert.equal(get("failed").textContent, "2");
  assert.equal(get("start").hidden, true);
  assert.equal(get("pause").hidden, false);
  assert.equal(get("check").disabled, true);

  for (const [state, title] of [["game", "游戏中暂停"], ["offline", "NAS 连接中断"],
    ["disabled", "分析未启用"], ["waiting", "自动待命"], ["paused", "NAS 已暂停"]]) {
    node.state = state;
    await poll();
    assert.equal(get("state").textContent, title);
    assert.equal(get("pause").disabled, false);
    assert.equal(get("start").hidden, true);
  }
  node.state = "stopping";
  get("pause").click();
  await tick();
  assert.deepEqual(calls.at(-1).data, { action: "pause" });
  assert.equal(page.delay, 150);
  assert.equal(get("pause").disabled, true);
  Object.assign(node, { state: "paused", running: false });
  await poll();
  assert.equal(get("state").textContent, "本机已暂停");
  assert.match(get("start").textContent, /继续自动接收/);
  get("start").click();
  await tick();
  assert.deepEqual(calls.at(-1).data, { action: "start" });
});

test("local recheck does not resume a paused node or replay an earlier command", async t => {
  const node = { ...paired };
  const page = await open(t, node);
  Object.assign(node, { state: "checking", ready: false });
  page.get("check").click();
  await tick();
  assert.ok(page.delay >= 100 && page.delay <= 200);
  Object.assign(node, paired);
  await page.poll();
  assert.equal(page.get("state").textContent, "本机已暂停");
  assert.equal(page.delay, 2000);
  assert.deepEqual(page.calls.map(call => call.data), [
    { action: "status" }, { action: "check" }, { action: "status" }
  ]);
});

test("ignore old polls and prevent repeated clicks while an action is pending", async t => {
  const page = await open(t, paired);
  const { get, poll, calls } = page;
  let old, action;
  page.respond = data => new Promise(resolve => {
    if (data.action === "status") old = resolve;
    else action = resolve;
  });
  const previous = poll();
  get("start").click();
  get("start").click();
  assert.equal(calls.filter(call => call.data.action === "start").length, 1);
  action(Response.json({ ...paired, state: "starting", running: true }));
  await tick();
  old(Response.json(paired));
  await previous;
  assert.equal(get("state").textContent, "正在启动");
  assert.equal(get("start").hidden, true);
  assert.equal(page.delay, 150);
  page.respond = () => Response.json({ ...paired, state: "starting", running: true });
  await poll();
  assert.deepEqual(calls.at(-1).data, { action: "status" });
  assert.equal(page.delay, 2000);
});

test("handle local disconnect and expiry without showing server errors or retrying a command", async t => {
  const page = await open(t, paired);
  const { get, poll, calls, window } = page;
  page.respond = () => { throw new Error("sensitive"); };
  get("start").click();
  await tick();
  assert.match(get("state").textContent, /本机/);
  assert.match(get("message").textContent, /托盘/);
  assert.equal(get("controls").hidden, true);
  assert.equal(page.delay, 2000);
  assert.equal(window.document.body.textContent.includes("sensitive"), false);
  page.respond = () => Response.json(paired);
  await poll();
  assert.equal(calls.at(-1).data.action, "status");
  assert.equal(get("controls").hidden, false);
  page.respond = () => new Response("sensitive", { status: 409 });
  get("start").click();
  await tick();
  assert.match(get("notice").textContent, /重试/);
  assert.equal(window.document.body.textContent.includes("sensitive"), false);
  page.respond = () => new Response("sensitive", { status: 403 });
  await poll();
  assert.equal(get("workspace").hidden, true);
  assert.match(get("state").textContent, /重新打开/);
  assert.equal(page.delay, undefined);
});

test("activity reports only observed transitions and counter changes, never synthetic totals or repeated polls", async t => {
  const node = { ...paired };
  const { get, poll } = await open(t, node);
  assert.equal(get("activity").hidden, true);
  Object.assign(node, { state: "working", running: true, completed: 3, failed: 1 });
  await poll();
  await poll();
  assert.equal(get("activity").hidden, false);
  assert.equal(get("events").children.length, 1);
  assert.match(get("events").textContent, /正在分析.*接收 3.*失败 1/);
  for (let completed = 4; completed < 12; completed++) {
    node.completed = completed;
    await poll();
  }
  assert.equal(get("events").children.length, 4);
  assert.match(get("events").firstElementChild.textContent, /接收 1/);
});

test("leaving a page clears any unsubmitted code, cancels polling and locks the history entry", async t => {
  const page = await open(t);
  const { get, window } = page;
  get("code").value = code;
  window.dispatchEvent(new window.Event("pagehide"));
  assert.equal(page.delay, undefined);
  assert.equal(get("code").value, "");
  assert.equal(get("workspace").hidden, true);
  assert.match(get("message").textContent, /托盘/);
});

test("defer the pairing verdict until checks succeed and display in-flight pairing as a separate step", async t => {
  const node = { ...idle, state: "checking", ready: false };
  const { get, poll } = await open(t, node);
  assert.equal(get("pair-state").textContent, "待确认");
  assert.equal(get("pairing").hidden, true);
  Object.assign(node, { state: "pairing", ready: true });
  await poll();
  assert.equal(get("pair-state").textContent, "配对中");
  assert.equal(get("fields").disabled, true);
  assert.equal(get("check").disabled, true);
  Object.assign(node, { state: "error", message: "请核对配对码。" });
  await poll();
  assert.equal(get("pairing").hidden, false);
  assert.equal(get("fields").disabled, false);
  assert.equal(get("pair-state").textContent, "未配对");
});
