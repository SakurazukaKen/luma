import { comparisonChoices } from "./people.js";
import { loadMannequin, showMannequin } from "./compare.js";

export const semanticProfiles = Object.freeze({
  gemma: "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1"
});
const samProfile = "pose/YOLOX-tiny-RTMPose-m-SAM3DB-H-RGB2560-v4";
const dispatchProfiles = Object.freeze({...semanticProfiles,pose:samProfile,
  face:"face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2"});

const reasons = { interrupted: "节点中断", read: "读取失败，请检查 NAS 后重试", decode: "解码失败", digest: "摘要不符", encode: "编码失败", timeout: "租约超时", size: "超出大小限制", mesh: "SAM 网格未补齐，姿态已保留" };
const pressure = { game:"全屏游戏", battery:"使用电池", foreground:"前台选片", editing:"选片中", manual:"手动暂停",
  unavailable:"模型不可用", disk:"磁盘繁忙" };
const pause = { manual: "手动暂停", sample: "采样已满", hours: "非运行时段", disk: "磁盘繁忙" };
const bytes = n => n < 1024 ? n + " B" : n < 1048576 ? (n / 1024).toFixed(1) + " KiB" : (n / 1048576).toFixed(1) + " MiB";
const date = seconds => new Date(seconds * 1000).toLocaleString();

const taskLabels = {missing:"未排队",waiting:"等待领取",active:"处理中",completed:"已完成",held:"已暂停",failed:"失败"};
const nodeId = id => typeof id === "string" && /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/.test(id);
function checkDispatch(r, module, revisions) {
  if (!("dispatchProfile" in r || "dispatchNodes" in r || "tasks" in r)) return;
  const profile = dispatchProfiles[module];
  const {tasks,dispatchNodes} = r;
  if (r.dispatchProfile !== profile || !Array.isArray(dispatchNodes) || !Array.isArray(tasks) ||
      !revisions || typeof r.policy !== "string" || !r.policy.trim() ||
      !Number.isInteger(r.eligible) || r.eligible < 0 || tasks.length < r.eligible || !r.eligible && tasks.length ||
      dispatchNodes.some(n=>!nodeId(n?.id) || typeof n.name !== "string") ||
      new Set(dispatchNodes.map(n=>n.id)).size !== dispatchNodes.length ||
      tasks.some(t=>!revisions.includes(t?.revision) || !Object.hasOwn(taskLabels,t.state) ||
        t.target != null && !nodeId(t.target) || t.device != null && !nodeId(t.device)) ||
      new Set(tasks.map(t=>t.revision)).size !== tasks.length) {
    throw Error("无法核对任务版本或照片范围，请刷新进度。");
  }
}
const stopped = node=>["battery","editing","game","manual","unavailable"].includes(node.pressure);
function nodeIssue(node, mesh=false) {
  if (!node?.online) return "离线";
  if (!node.compatible) return "不兼容";
  if (stopped(node)) return pressure[node.pressure];
  return mesh && !node.surface ? "不支持网格" : "";
}
function nodeName(nodes, id) {
  const node = nodes.find(n=>n.id === id);
  if (!node) return "未知节点";
  return node.name + (nodes.some(n=>n.id!==id && n.name===node.name) ? " · "+id.slice(-8) : "");
}

function targetOptions(select, nodes, mesh=false, keep=false) {
  const before = keep && select.selectedIndex >= 0 ? select.value : "";
  const choices = [];
  function add(value,text,disabled=false) {
    const item = document.createElement("option");
    item.value = value;
    item.textContent = text;
    item.disabled = disabled;
    choices.push(item);
  }
  add("","自动 · 空闲节点领取");
  for (const n of nodes) {
    const backend = n.backend === "cuda" ? "Windows" : n.backend === "mac" ? "Mac" : "";
    const state = nodeIssue(n,mesh);
    add(n.id, [nodeName(nodes,n.id),backend,state].filter(Boolean).join(" · "), Boolean(state));
  }
  if (before && !nodes.some(n=>n.id===before)) add(before,"原指定节点不可用",true);
  if (choices.length !== select.options.length || choices.some((o,i)=>!o.isEqualNode(select.options[i]))) {
    select.replaceChildren(...choices);
  }
  select.value = before;
}

function taskDetail(task, nodes) {
  if (!task) return "未获准分析";
  const {state,device,target,transferred,inputBytes} = task;
  if (state === "missing" || state === "completed" && !device && !target) return taskLabels[state];
  const actual = device && nodeName(nodes,device);
  const progress = state === "active" && inputBytes ? bytes(transferred)+" / "+bytes(inputBytes) : "";
  const route = target ? "指定「"+nodeName(nodes,target)+"」" : "自动";
  const reason = state === "waiting" && target && nodeIssue(nodes.find(n=>n.id === target));
  return [taskLabels[state],actual,progress,route,reason].filter(Boolean).join(" · ");
}

async function request(data, signal, expireSession) {
  const response = await fetch("/api/analysis", { method: "POST", cache: "no-store", redirect: "error", headers: { "Content-Type": "application/json" },
    body: JSON.stringify(data), signal });
  if (response.status === 401) expireSession();
  if (!response.ok) throw Error(response.status === 401 ? "请重新登录" : "操作未确认，请联网刷新并核对范围和节点");
  return response.json();
}

const ratedModules = {pose:"SAM 白模", gemma:"Gemma 2 · 560", face:"人脸识别"};

function ratedReport(data) {
  const count = n => Number.isSafeInteger(n) && n >= 0;
  const states = ["completed","waiting","active","failed","held"];
  return data?.state === "ok" && typeof data.paused === "boolean" && count(data.rated) &&
    typeof data.policy === "string" && data.policy.trim() && data.policy.length <= 128 &&
    Array.isArray(data.modules) && data.modules.length === Object.keys(ratedModules).length &&
    new Set(data.modules.map(row=>row?.module)).size === data.modules.length &&
    data.modules.every(row=>Object.hasOwn(ratedModules,row?.module) && typeof row.enabled === "boolean" &&
      count(row.total) && states.every(key=>count(row[key])) && states.reduce((sum,key)=>sum+row[key],0) === row.total &&
      Array.isArray(row.workers) && row.workers.every(n=>nodeId(n?.id) && typeof n.name === "string" &&
        typeof n.online === "boolean" && typeof n.compatible === "boolean" && count(n.active)));
}

function ratedRow(row, paused, expedite) {
  const item = document.createElement("li");
  const title = document.createElement("strong");
  title.textContent = ratedModules[row.module];
  const completion = document.createElement("span");
  completion.textContent = !row.enabled ? "未启用" : row.total ? "处理完成 "+row.completed+" / "+row.total : "暂无任务";
  item.append(title,completion);
  if (!row.enabled) return item;
  if (expedite && row.waiting > (row.originals || 0)) {
    const run = document.createElement("button");
    run.textContent = "提前执行选片等待项";
    run.onclick = () => expedite(row.module);
    item.append(run);
  }
  const bar = document.createElement("progress");
  bar.max = Math.max(1,row.total);
  bar.value = row.completed;
  bar.setAttribute("aria-label",title.textContent+"进度");
  const stats = document.createElement("small");
  for (const [field,label] of [["waiting","等待"],["active","处理中"],["failed","失败"],["held","搁置"]]) {
    const count = document.createElement("span");
    count.textContent = label+" "+row[field];
    if (row[field]) count.dataset.state = field;
    stats.append(count);
  }
  if (row.total) item.append(bar,stats);
  if (row.originals > 0 && Number.isSafeInteger(row.originalsVerified)) {
    const waiting = document.createElement("small");
    waiting.textContent = "等待原片同步 · 已核验 " + row.originalsVerified + " / " +
      (row.originalsVerified + row.originals) + " 组";
    item.append(waiting);
  }
  const {completed,outputs} = row;
  if (completed && Number.isSafeInteger(outputs) && outputs >= 0 && outputs <= completed && row.module !== "gemma") {
    const result = document.createElement("small");
    if (row.module === "pose") {
      result.textContent = "有网格 "+outputs+" 张 · 未生成 "+(completed-outputs)+" 张";
      if (outputs < completed) result.dataset.state = "failed";
    } else {
      result.textContent = "已有人脸结果 "+outputs+" 张";
    }
    item.append(result);
  }
  const workers = document.createElement("ul");
  for (const node of row.workers) {
    const line = document.createElement("li");
    const name = document.createElement("bdi");
    name.textContent = nodeName(row.workers,node.id);
    const state = document.createElement("span");
    const issue = nodeIssue(node);
    const busy = node.online && node.compatible && ["editing","game","foreground"].includes(node.pressure);
    const status = busy ? "忙碌 · "+pressure[node.pressure] : issue;
    state.textContent = [node.active && "处理中 "+node.active,status].filter(Boolean).join(" · ") ||
      (paused ? "暂停领取" : "在线");
    if (node.active) line.dataset.state = "active";
    line.append(name,state);
    workers.append(line);
  }
  if (!row.workers.length && row.waiting) {
    const notice = document.createElement("li");
    notice.textContent = "暂无计算节点";
    workers.append(notice);
  }
  item.append(workers);
  return item;
}

export function analysisPanel(byId, gallery, { showPane, closePane, onLeave, expireSession }) {
  const get = key => byId("analysis-" + key);
  const dialog = get("dialog"), status = get("status"), scope = get("scope"), module = get("module");
  const pose = () => module.value === "pose";
  const face = () => module.value === "face";
  const moduleName = () => face() ? "人脸识别" : pose() ? "人体姿态" : "Gemma 2";
  const resultName = () => face() ? "人脸识别结果" : pose() ? "姿态结果" : "语义向量";
  let profile, range, assigned, policy, enrollment, pending, dispatch;
  const win = document.defaultView;
  let timer, probe, interval;
  let overview, rated, changing, ratedTimer, countdown;
  const visible = () => !document.hidden && !dialog.hidden && !get("rated").hidden;
  const toggle = get("pause"), backfill = get("backfill");
  backfill.onclick = () => {
    if (typeof rated?.backfillPaused === "boolean") refreshRated(!rated.backfillPaused, false, null, "backfillPaused");
  };
  toggle.onclick = () => { if (rated) refreshRated(!rated.paused); };
  // Use the same authorized reports as the dispatch controls. Reading a
  // matrix never enrolls a job or opens a thumbnail.
  const focus = get("focus");
  const tabs = ["auto","issues","workers","matrix","manage"];
  let section = "auto", detailRequest, detailPage;
  function node(tag, text) {
    const el = document.createElement(tag);
    el.textContent = text;
    return el;
  }
  function jump(key, title, range = "all") {
    const button = node("button", title);
    button.onclick = () => open(range, key);
    return button;
  }
  function showTotals(rows) {
    const fields = {active:"运行",waiting:"等待",held:"暂停",failed:"待处理",completed:"完成"};
    const total = field => rows.reduce((n,row) => n + row[field], 0);
    get("totals").replaceChildren(...Object.entries(fields).map(([key,title]) => {
      const stat = node("span",title);
      stat.prepend(node("strong",total(key).toLocaleString()));
      if (total(key)) stat.dataset.state = key;
      return stat;
    }));
  }
  function showWorkers(rows) {
    const devices = new Map();
    for (const row of rows) for (const worker of row.workers) {
      if (!devices.has(worker.id)) devices.set(worker.id, []);
      devices.get(worker.id).push({worker, module:row.module});
    }
    const all = [...devices.values()].map(records => records[0].worker);
    focus.replaceChildren(node("h4","计算节点 · " + devices.size));
    if (!devices.size) focus.append(node("p","暂无已配对的计算节点"));
    for (const records of devices.values()) {
      const card = node("article","");
      card.append(node("strong",nodeName(all, records[0].worker.id)));
      for (const {worker,module} of records) {
        const issue = nodeIssue(worker) || pressure[worker.pressure];
        const state = [worker.active && "处理中 " + worker.active, issue].filter(Boolean).join(" · ");
        const line = node("div","");
        line.append(jump(module,ratedModules[module]),node("span",state || (rated.paused ? "暂停领取" : "在线")));
        card.append(line);
      }
      focus.append(card);
    }
    focus.append(node("small","点模块查看调度设置和节点偏好。"));
  }
  function detailKey() {
    return JSON.stringify(gallery().page.map(item => [item.revision,!!item.pending]));
  }
  async function showDetails(rows) {
    detailRequest?.abort();
    const {signal} = detailRequest = new AbortController();
    const matrix = section === "matrix";
    const photos = gallery().page.filter(item => !item.pending);
    const revisions = photos.map(item => item.revision);
    detailPage = matrix ? detailKey() : undefined;
    if (matrix && !revisions.length) {
      focus.replaceChildren(node("p","当前页暂无已核验照片"));
      return;
    }
    if (!focus.children.length) focus.append(node("p","正在读取任务…"));
    try {
      const reports = await Promise.all(rows.filter(row=>row.enabled).map(async row => {
        const scope = matrix ? {revisions} : {folder:"."};
        const data = await request({action:"status",module:row.module,...scope},
          AbortSignal.any([signal,AbortSignal.timeout(15000)]),expireSession);
        if (data.state !== "ok" || (row.module === "pose" ? !data.profile?.startsWith("pose/") : data.profile !== dispatchProfiles[row.module])) throw Error();
        if (matrix) {
          checkDispatch(data,row.module,revisions);
          if (!data.tasks) throw Error();
        }
        return {module:row.module,data};
      }));
      if (signal.aborted || !visible()) return;
      if (matrix && detailPage !== detailKey()) return showDetails(rows);
      if (!matrix) {
        focus.replaceChildren(node("h4","待处理 · 全部 NAS 队列"));
        const issues = reports.filter(({data}) => data.failed?.length);
        if (!issues.length) focus.append(node("p","当前没有失败的任务"));
        for (const {module,data} of issues) {
          const card = node("article","");
          const count = Object.values(data.failures).reduce((n,v)=>n+v,0);
          card.append(node("strong",ratedModules[module]+" · "+count+" 项失败"));
          for (const row of data.failed.slice(0,5)) {
            card.append(node("p",row.location+" · "+(reasons[row.reason] || row.reason)));
          }
          card.append(jump(module,"查看失败照片与重试"));
          focus.append(card);
        }
        return;
      }
      const table = node("table","");
      table.setAttribute("aria-label","当前页照片的分析状态");
      const header = table.createTHead().insertRow();
      header.append(node("th","照片"));
      const tasks = reports.map(({module,data}) => {
        const title = node("th","");
        title.append(jump(module, {pose:"白模",face:"人脸",gemma:"语义"}[module], "page"));
        header.append(title);
        return new Map(data.tasks.map(task => [task.revision,task]));
      });
      const body = table.createTBody();
      for (const photo of photos) {
        const line = body.insertRow();
        line.append(node("th",photo.name));
        tasks.forEach((items,i) => {
          const task = items.get(photo.revision), cell = line.insertCell();
          cell.textContent = task ? taskLabels[task.state] : "—";
          cell.title = taskDetail(task,reports[i].data.dispatchNodes);
          if (task) cell.dataset.state = task.state;
        });
      }
      focus.replaceChildren(node("h4","照片明细 · 当前页 "+photos.length+" 组"),table,
        node("small","点列标题查看该模块的派单和节点详情。— 表示未获准分析。"));
    } catch {
      if (!signal.aborted) focus.replaceChildren(node("p","无法核对当前任务，请刷新进度。"));
    }
  }
  function showSection(next) {
    section = next;
    detailRequest?.abort();
    detailPage = undefined;
    focus.replaceChildren();
    for (const tab of tabs) get(tab).setAttribute("aria-pressed",String(tab === next));
    get("queues").hidden = next !== "auto";
    focus.hidden = next === "auto" || next === "manage";
    if (!rated || focus.hidden) return;
    if (next === "workers") showWorkers(rated.modules);
    else showDetails(rated.modules);
  }
  for (const tab of ["issues","workers","matrix"]) {
    get(tab).onclick = () => {
      if (changing || pending) return;
      if (get("rated").hidden) open();
      showSection(tab);
    };
  }
  function ratedError(text) {
    detailRequest?.abort();
    focus.replaceChildren();
    win.clearInterval(countdown);
    rated = undefined;
    toggle.disabled = get("summary").hidden = true;
    get("refresh").disabled = false;
    get("modules").replaceChildren();
    byId("task-count").textContent = "";
    get("rated-status").textContent = text;
  }
  function expedite(module) { refreshRated(undefined, false, module); }
  get("early").onclick = () => expedite("all");
  function showRated(data) {
    const waiting = !data.paused && data.selectionWait > 0;
    get("early").hidden = !waiting;
    backfill.hidden = typeof data.backfillPaused !== "boolean";
    backfill.textContent = data.backfillPaused ? "继续全库语义补齐" : "暂停全库语义补齐";
    // Idle reads should leave the selection, scroll position and live message alone.
    if (rated?.paused !== data.paused || (rated?.selectionWait > 0) !== (data.selectionWait > 0) || JSON.stringify(rated?.modules) !== JSON.stringify(data.modules)) {
      const rows = Object.keys(ratedModules).map(key=>data.modules.find(row=>row.module===key));
      get("modules").replaceChildren(...rows.map(row=>ratedRow(row,data.paused,waiting && expedite)));
    }
    if (rated?.rated !== data.rated) get("count").textContent = data.rated.toLocaleString("zh-CN");
    win.clearInterval(countdown);
    toggle.textContent = data.paused ? "继续全部" : "暂停全部";
    if (waiting) {
      const until = Date.now() + data.selectionWait * 1000;
      const show = () => {
        const seconds = Math.max(0, Math.ceil((until-Date.now())/1000));
        get("rated-note").textContent = "等待选片结束 · 还需 "+seconds+" 秒";
      };
      show();
      countdown = win.setInterval(show, 1000);
    } else if (rated?.paused !== data.paused || rated?.selectionWait !== data.selectionWait) {
      get("rated-note").textContent = data.paused ?
        "已暂停领取。当前这张仍可完成，继续后不重跑已完成项。" :
        "空闲节点自动领取。暂停后可完成当前这张，继续时不重跑已完成项。";
    }
    const badge = byId("task-count");
    const total = field => data.modules.reduce((sum,row)=>sum+row[field],0);
    const failed = total("failed"), active = total("active");
    badge.textContent = data.paused ? "暂停" : failed ? "失败 "+failed : active ? "处理中 "+active : "";
    badge.classList.toggle("failed",failed>0);
    badge.title = "自动任务 · 上次刷新 "+new Date().toLocaleTimeString();
    rated = data;
    showTotals(data.modules);
    if (section === "workers") showWorkers(data.modules);
    if (section === "matrix" || section === "issues") showDetails(data.modules);
    get("summary").hidden = false;
    const delay = waiting ? Math.min(5, data.selectionWait) : active ? 5 : 15;
    ratedTimer = win.setTimeout(()=>refreshRated(undefined,true), delay*1000);
  }
  async function refreshRated(paused, polling=false, early, field="paused") {
    if (changing || !visible()) return;
    win.clearTimeout(ratedTimer);
    if (gallery().offline) return ratedError(offline);
    overview?.abort();
    const {signal} = overview = new AbortController();
    const message = get("rated-status");
    get("manage").disabled = changing = paused !== undefined || !!early;
    if (!polling) {
      get("refresh").disabled = toggle.disabled = backfill.disabled = true;
      message.textContent = early ? "正在提前执行…" : changing ? (paused ? "正在暂停…" : "正在继续…") : "正在读取自动任务…";
    }
    try {
      const body = early ? {action:"early",module:early} : changing ? {action:"rated",[field]:paused,policy:rated.policy} : {action:"rated"};
      const load = payload => request(payload,AbortSignal.any([signal,AbortSignal.timeout(15000)]),expireSession);
      let data = await load(body);
      if (signal.aborted || !visible()) return;
      let notice = "";
      if (early) {
        if (data.state !== "ok" || !Number.isSafeInteger(data.changed) || data.changed < 0) throw Error();
        notice = "已提前执行 "+data.changed+" 项，保留暂停与节点限制。";
        data = await load({action:"rated"});
        if (signal.aborted || !visible()) return;
      }
      const conflict = changing && data.state === "stale";
      // The other device's decision wins. Refresh the view, never replay a write.
      if (conflict) data = await load({action:"rated"});
      if (signal.aborted || !visible()) return;
      if (!ratedReport(data)) return ratedError(data?.state === "offline" ? offline :
        data?.state === "disabled" ? "自动任务未启用。请在 NAS 核对 AI 排除并启用分析模块。" :
        "无法核对任务状态，请刷新进度或检查服务端版本。");
      showRated(data);
      message.textContent = conflict ? "任务状态已变化，本次未修改。已显示最新进度。" : notice;
    } catch {
      if (signal.aborted) return;
      ratedError(changing ? "操作未确认，请刷新进度后核对。" : "无法读取自动任务，请联网刷新进度。");
    } finally {
      if (!signal.aborted) {
        get("manage").disabled = changing = get("refresh").disabled = false;
        toggle.disabled = backfill.disabled = !rated;
      }
    }
  }
  function stopRated() {
    detailRequest?.abort();
    detailPage = undefined;
    focus.replaceChildren();
    win.clearInterval(countdown);
    win.clearTimeout(ratedTimer);
    overview?.abort();
    rated = changing = overview = undefined;
    get("manage").disabled = false;
    toggle.disabled = true;
  }
  function stopWatching() {
    win.clearTimeout(timer);
    probe?.abort();
    probe = interval = undefined;
  }
  function watch() {
    win.clearTimeout(timer);
    if (!interval || document.hidden || dialog.hidden || probe) return;
    timer = win.setTimeout(async () => {
      if (probe || pending || document.hidden || !checkRange()) return;
      const controller = probe = new AbortController();
      try {
        const reply = await request({action:"status",...range},
          AbortSignal.any([controller.signal,AbortSignal.timeout(15000)]),expireSession);
        if (controller.signal.aborted || !checkRange()) return;
        if (reply.state !== "ok" || reply.policy !== policy || reply.profile !== profile || !reply.dispatchProfile) {
          return invalidate(reply.state === "offline" ? offline : stale);
        }
        checkDispatch(reply,module.value,range.revisions);
        probe = undefined;
        describe(reply,true);
      } catch {
        if (!controller.signal.aborted) invalidate("未能更新任务，请刷新进度并核对范围。");
      }
    },interval);
  }
  function visibility() {
    if (document.hidden || dialog.hidden) {
      stopRated();
      win.clearTimeout(timer);
      probe?.abort();
      probe = undefined;
    } else if (visible()) {
      if (!overview) refreshRated();
    } else watch();
  }
  document.addEventListener("visibilitychange",visibility);
  // A temporary inspector can cover this one without leaving the task pane.
  new win.MutationObserver(visibility).observe(dialog,{attributes:true,attributeFilter:["hidden"]});
  win.addEventListener("pagehide",()=>{stopRated();stopWatching();});
  function option(value, text) {
    const item = document.createElement("option");
    item.value = value;
    item.textContent = text;
    get("node").append(item);
  }

  function failures(rows) {
    const list = get("failed");
    list.replaceChildren();
    if (!rows?.length) return;
    const note = document.createElement("small");
    note.textContent = "失败画面 · 最多列出 100 项。重试后刷新当前范围。";
    list.append(note);
    for (const row of rows) {
      const line = document.createElement("div");
      const preview = document.createElement("button");
      const retry = document.createElement("button");
      line.textContent = row.location + " · " + (reasons[row.reason] || row.reason);
      preview.textContent = "查看照片";
      preview.onclick = () => {
        const current = line.querySelector("img");
        if (current) {
          current.remove();
          preview.textContent = "查看照片";
          return;
        }
        const image = document.createElement("img");
        image.alt = "预览不可用，请核对原片与权限";
        image.src = "/api/photos/" + encodeURIComponent(row.revision) + "/preview";
        preview.textContent = "收起照片";
        line.append(image);
      };
      retry.textContent = "仅重试此画面";
      retry.onclick = () => refresh("retry", {}, row.revision);
      line.append(preview, retry);
      list.append(line);
    }
  }

  function destinations(r, scopeName, watching) {
    const names = new Map(gallery().page.map(item=>[item.revision,item.name]));
    const rows = new Map(r.tasks.map(t=>[t.revision,t]));
    // Module totals count distinct frames and may include old system poses.
    // This view counts the exact selected copies for the requested model.
    const count = state => r.tasks.filter(t=>t.state===state).length;
    const completed = count("completed");
    get("version").textContent = r.dispatchProfile;
    get("bar").max = Math.max(1, rows.size);
    get("bar").value = completed;
    get("progress").textContent = (pose() ? "SAM 3D Body" : moduleName()) + " · " +
      (rows.size ? completed+" / "+rows.size+" 张已完成" : "没有可分析的获准照片") +
      " · 等待 "+count("waiting")+" · 处理中 "+count("active")+" · 暂停 "+count("held")+" · 失败 "+count("failed");
    get("hint").textContent = "未排队 "+count("missing")+" · 未获准 "+(range.revisions.length-rows.size);
    const list = get("tasks");
    const queueable = [];
    const position = list.scrollTop;
    const lines = [];
    for (const revision of range.revisions) {
      const task = rows.get(revision);
      const line = document.createElement("li");
      const name = document.createElement("bdi");
      const info = document.createElement("small");
      name.textContent = names.get(revision);
      line.dataset.state = task?.state || "excluded";
      info.textContent = taskDetail(task,r.dispatchNodes);
      line.append(name,info);
      lines.push(line);
      if (task && ["missing","waiting"].includes(task.state)) queueable.push(revision);
    }
    if (list.children.length !== lines.length || lines.some((li,i)=>!li.isEqualNode(list.children[i]))) {
      list.replaceChildren(...lines);
      list.scrollTop = position;
    }
    list.hidden = false;
    const select = get("target");
    targetOptions(select,r.dispatchNodes,false,watching);
    dispatch = {profile:r.dispatchProfile, module:module.value, revisions:queueable};
    get("enqueue").hidden = get("routing").hidden = !queueable.length || !policy;
    get("enqueue").textContent = "派发"+scopeName+" · "+queueable.length+" 张";
    if (queueable.length && !r.dispatchNodes.some(n=>!nodeIssue(n))) {
      get("hint").textContent += " 暂无可领取的节点，可自动排队等待。";
    }
    if (select.value && select.options[select.selectedIndex].disabled) {
      get("hint").textContent += " 本次指定节点不可用，请重新选择。";
    }
    if (face() && queueable.length) {
      get("hint").textContent += " 领取节点会接收整张原片，包含同框人物。"+
        (count("waiting") ? "本次派单会替换等待项的指定节点。" : "");
    }
    interval = count("active") ? 3000 : count("waiting") ? (r.schedule.paused ? 12000 : 6000) : undefined;
    watch();
    enrollment = () => {
      const who = select.value ? "指定「"+nodeName(r.dispatchNodes,select.value)+"」" : "自动选择空闲节点";
      return (pose() ? "SAM 3D Body" : moduleName())+" · "+scopeName+"中 "+queueable.length+" 张，"+who+
        "。领取节点会接收整张原片，包含同框人物。"+
        (count("waiting") ? "等待项将按本次选择替换原有指定，已领取或完成的任务保持不变。" : "")+"确认派发？";
    };
  }

  function inventory(scan) {
    get("inventory").textContent = "";
    if (!scan) {
      get("ingest").textContent = "暂时无法获取扫描进度";
      return;
    }
    const states = {
      disabled: "自动扫描未启用", invalid: "扫描间隔无效，请检查 NAS 配置",
      scanning: "扫描中，已检查 " + scan.checked + " 组", waiting: "自动扫描已启用",
      disk: "磁盘繁忙，推迟扫描", busy: "已有扫描在运行",
      offline: "扫描中断，请核对挂载、目录权限和卷身份",
      error: "扫描失败，请检查 Server 日志"
    };
    const next = scan.state === "waiting" ? "下次扫描" : "重试时间";
    get("ingest").textContent = (states[scan.state] || "扫描状态未知") +
      (scan.nextCheck ? " · " + next + " " + date(scan.nextCheck) : "");
    get("inventory").textContent = scan.lastSuccess ? "上次成功 " + date(scan.lastSuccess) +
      " · 就绪 " + scan.ready + " 组 · 等待稳定 " + scan.settling + " 组 · 传输中 " + scan.transferring + " 组" :
      "尚未完成首次扫描";
  }

  function describe(r,watching=false) {
    const rule = r.schedule;
    if (scope.value === "all") {
      const failed = Object.values(r.failures).reduce((sum, n) => sum + n, 0);
      const count = byId("task-count");
      count.textContent = failed ? "失败 " + failed : rule.paused ? "暂停" :
        r.total > r.completed ? r.completed + "/" + r.total : "";
      count.classList.toggle("failed", failed > 0);
      count.title = moduleName() + " · 上次刷新 " + new Date().toLocaleTimeString();
    }
    profile = r.profile;
    policy = r.policy;
    status.textContent = (rule.paused ? "暂停领取" : "允许领取") +
      (pause[rule.reason] ? " · " + pause[rule.reason] : "") +
      (rule.sample == null ? "" : " · 剩余采样 " + rule.sample + " 次") +
      (r.disk == null ? " · 磁盘负载未知" : " · 磁盘等待 " + r.disk + "%");
    get("version").textContent = profile;
    const scoped = range.revisions && Number.isInteger(r.eligible);
    const denominator = scoped ? r.eligible : r.total;
    get("bar").max = Math.max(1, denominator);
    get("bar").value = r.completed;
    get("bar").hidden = !denominator;
    get("progress").textContent = moduleName() + " · " + (scoped ? (denominator ?
      "已覆盖 " + r.completed + " / " + denominator + " 个获准画面" : "没有可分析的获准画面") :
      "队列已完成 " + r.completed + " / " + r.total) + " · 等待 " + r.waiting +
      " · 处理中 " + r.active + " · 已暂停 " + r.held + " · 优先 " + r.focused;
    get("hint").textContent = scoped ? "已入队 " + r.total + " · 未入队 " + r.missing :
      "这里只统计已入队的画面。选择当前页、当前照片或所选照片可查看覆盖并优先分析新照片。";
    if (r.unsupported) get("hint").textContent += " 等待项中有 " + r.unsupported +
      " 个画面在此范围内缺少兼容格式，不计入耗时估算。";
    const target = scope.value === "page" ? "本页" : scope.value === "selected" ? "所选照片" : "当前照片";
    enrollment = scoped && !pose() && !face() && policy && r.missing > 0 ?
      moduleName() + "将优先分析" + target + "的 " + r.eligible + " 个获准画面？将新增 " + r.missing + " 个优先任务。" +
      (r.total ? "已入队的 " + r.total + " 个任务也设为优先，已有结果会复用。" : "") +
      "保留其他优先项。暂停的任务会等待恢复，失败项不会自动重试。" : "";
    get("enqueue").hidden = !enrollment;
    get("enqueue").textContent = "优先分析" + target;
    if (scoped && r.dispatchProfile) destinations(r,target,watching);
    for (const id of ["actions", "cost", "failures"]) get(id).hidden = !r.total;
    get("cost").textContent = resultName() + " " + bytes(r.resultBytes ?? r.vectorBytes) + " · " + (r.samples ?
      r.samples + " 个成功样本平均 " + r.secondsPerFrame.toFixed(2) + " 秒，等待项串行约 " +
      Math.ceil((r.waiting - (r.unsupported || 0)) * r.secondsPerFrame) + " 秒（不含降速、暂停和重试）" : "暂无成功耗时样本");
    get("failures").textContent = Object.entries(r.failures).map(([reason, n]) =>
      (reasons[reason] || reason) + " " + n).join(" · ") || "无失败任务";
    if (!watching) {
      failures(r.failed);
      get("node").replaceChildren();
      option("", "自动选择兼容节点");
    }
    const selectable = n => n.online && n.compatible;
    get("nodes").textContent = r.nodes.map(n => {
      const formats = n.extensions?.join("/") ?? "不限格式";
      const capability = n.compatible === false ? "版本或能力不兼容" :
        n.backend ? n.backend + " · " + formats : "未报告兼容能力";
      const name = n.name + " · " + (n.online ? "在线" : "离线") + " · " + capability;
      if (!watching && selectable(n)) option(n.id, name);
      const paused = rule.paused || stopped(n);
      const input = n.active && n.inputBytes ? " · 输入进度 " + bytes(n.transferred) + " / " + bytes(n.inputBytes) : "";
      const cost = n.samples ? " · 平均 " + n.secondsPerFrame.toFixed(2) + " 秒" : "";
      const size = n.resultBytes ? " · " + resultName() + " " + bytes(n.resultBytes) : "";
      const failed = Object.values(n.failures ?? {}).reduce((sum, count) => sum + count, 0);
      return name + (selectable(n) && paused ? " · 暂停领取" : "") +
        (pressure[n.pressure] ? " · " + pressure[n.pressure] : "") + (n.seen ? " · 最近心跳 " + date(n.seen) : "") +
        " · 完成 " + (n.completed ?? 0) + " · 处理中 " + (n.active ?? 0) + input + " · 失败 " + failed + cost + size;
    }).join("\n") || "暂无计算节点";
    if (watching) return;
    const pinned = r.nodes.find(n => n.id === rule.node);
    if (rule.node && !(pinned && selectable(pinned))) {
      status.textContent += " · 指定节点" + (pinned ? "「" + pinned.name + "」" : "") +
        "不可用，暂时自动调度。保存设置可更换或取消指定。";
      option(rule.node, "保留指定" + (pinned ? "「" + pinned.name + "」" : "") + "（暂不可用）");
    } else if (pinned && stopped(pinned) && !rule.paused) {
      status.textContent += " · 指定节点「" + pinned.name + "」暂停领取，暂时自动调度。";
    }
    assigned = rule.node ?? "";
    get("node").value = assigned;
    for (const field of ["mode", "start", "end"]) get(field).value = String(rule[field]);
  }

  function invalidate(message) {
    stopWatching();
    pending?.abort();
    pending = undefined;
    get("auto").disabled = module.disabled = get("refresh").disabled = false;
    get("controls").disabled = get("controls").hidden;
    profile = policy = range = undefined;
    enrollment = "";
    dispatch = undefined;
    get("tasks").hidden = get("routing").hidden = true;
    get("tasks").replaceChildren();
    get("target").replaceChildren();
    get("report").hidden = get("enqueue").hidden = true;
    get("version").textContent = get("hint").textContent = get("progress").textContent = "";
    get("nodes").textContent = get("failures").textContent = get("cost").textContent = "";
    get("node").replaceChildren();
    failures([]);
    status.textContent = message;
    if (message && scope.value === "all") byId("task-count").textContent = "";
  }

  const offline = "图库离线，联网后请刷新进度。分析操作不会离线排队。";
  const stale = "照片或授权范围已变化，请刷新进度并重新核对。";

  function selection() {
    const selected = { module: module.value };
    if (scope.value === "all") return { ...selected, folder: "." };
    if (scope.value === "folder") {
      const folder = get("folder").value;
      if (folder && folder !== ".") return { ...selected, folder };
      return;
    }
    const { page, current, selected: picked, loading } = gallery();
    if (loading) return;
    const photos = { page, current: [current], selected: picked }[scope.value] || [];
    const revisions = photos.map(item => item?.revision);
    if (revisions.length && revisions.length <= 100 && revisions.every(Boolean)) return { ...selected, revisions };
  }

  function checkRange() {
    if (visible()) {
      if (gallery().offline) {
        stopRated();
        ratedError(offline);
      } else if (!overview) refreshRated();
      else if (section === "matrix" && rated && detailPage !== detailKey()) showDetails(rated.modules);
      return false;
    }
    if (!range || dialog.hidden) return false;
    if (gallery().offline) invalidate(offline);
    else if (JSON.stringify(range) !== JSON.stringify(selection())) invalidate(stale);
    return !!range;
  }

  async function refresh(action = "status", settings = {}, revision = null) {
    if (pending || !checkRange()) return;
    stopWatching();
    const controller = pending = new AbortController();
    const signal = controller.signal;
    const timeout = document.defaultView.setTimeout(() => controller.abort(), 15000);
    failures([]);
    get("controls").disabled = true;
    get("refresh").disabled = true;
    get("auto").disabled = module.disabled = action !== "status";
    status.textContent = "正在核对授权范围…";
    try {
      let data;
      if (revision !== null || action === "dispatch") {
        data = await request(action === "dispatch" ? {action,policy,...settings} :
          { action, profile, policy, module: range.module, revisions: [revision] }, signal, expireSession);
        if (data.state === "ok" && pending === controller && checkRange()) {
          data = await request({ action: "status", ...range }, signal, expireSession);
        }
      } else data = await request({ action, profile, policy, ...range, ...settings }, signal, expireSession);
      if (pending !== controller || !checkRange()) return;
      inventory(data.ingest);
      // A legacy server might ignore module and return a semantic report.
      const compatible = pose() ? data.profile?.startsWith("pose/") :
        data.profile === dispatchProfiles[module.value];
      get("controls").hidden = data.state === "disabled" || (data.state === "ok" && !compatible);
      if (data.state === "ok" && compatible) {
        checkDispatch(data,module.value,range.revisions);
        if (dispatch && !data.dispatchProfile) return invalidate("任务版本已变化，请刷新进度。");
        describe(data);
        get("report").hidden = false;
      } else {
        invalidate(data.state === "stale" ? stale : data.state === "offline" ? offline :
          data.state === "unavailable" ? "指定节点暂不可用或不支持此格式，请刷新后重新选择。" :
          data.state === "unsupported" ?
            "未派发。单独的 RAW 无法分析，请选 JPEG、PNG、单页 TIFF 或配有 JPG 的 RAW。" :
          moduleName() + "未启用或版本不匹配。请先在 NAS 核对 AI 排除并批准此模块。");
      }
    } catch (error) {
      if (pending !== controller) return;
      inventory(null);
      invalidate(error instanceof TypeError || signal.aborted ? "操作未确认，请联网刷新并核对范围和进度。" : error.message);
    } finally {
      document.defaultView.clearTimeout(timeout);
      if (pending === controller) {
        get("controls").disabled = get("controls").hidden;
        get("auto").disabled = module.disabled = get("refresh").disabled = false;
        pending = undefined;
      }
    }
  }

  function choose() {
    if (pending) return;
    const formats = "Mac 和 Windows 节点支持 JPEG、PNG 和 RAW 配对的 JPG。TIFF 需由支持该格式的节点领取。";
    get("dependency").textContent = face() ? formats+"仅生成人脸候选，不自动认定模特。未检出人脸也计入完成。" :
      pose() ? formats+"未检出人体也计入任务完成。已从 Mac 同步的单 RAW 网格可在「照片转白模」查看。" :
      "EmbeddingGemma 2 · 560 生成 768 维向量。"+formats;
    const folder = scope.value === "folder";
    get("folder").hidden = get("apply").hidden = !folder;
    invalidate(folder ? "请填写相对目录后点「查看范围」" : "当前范围没有可核对的照片，请刷新进度。");
    range = selection();
    refresh();
  }
  function open(initialScope, initialModule) {
    if (pending && module.disabled || changing) return;
    const manual = !!initialScope;
    stopRated();
    invalidate("");
    get("rated").hidden = manual;
    get("summary").hidden = true;
    get("manual").hidden = !manual;
    showSection(manual ? "manage" : "auto");
    get("folder").value = "";
    scope.value = initialScope || "all";
    if (initialModule) module.value = initialModule;
    showPane(dialog.id, true);
    dialog.scrollTop = 0;
    if (manual) choose();
    else refreshRated();
  }
  get("auto").onclick = () => get("rated").hidden ? open() : showSection("auto");
  get("manage").onclick = () => {
    if (get("manual").hidden) open("all",rated?.modules.find(row=>row.enabled)?.module);
  };
  byId("analysis").onclick = () => {
    if (!dialog.hidden) closePane();
    else if (gallery().selected.length) open("selected", "gemma");
    else open();
  };
  get("page").onclick = () => open("page", "gemma");
  get("current").onclick = () => open("current", "gemma");
  onLeave.set(dialog.id, () => { stopRated(); invalidate(""); });
  get("close").onclick = closePane;
  get("folder").oninput = () => invalidate("目录已编辑，请点「查看范围」重新核对。");
  get("refresh").onclick = () => get("rated").hidden ? choose() : refreshRated();
  get("apply").onclick = scope.onchange = choose;
  module.onchange = () => {
    invalidate("");
    choose();
  };
  for (const button of dialog.querySelectorAll("[data-task]")) button.onclick = () => {
    const action = button.dataset.task;
    if (pending || document.hidden || !checkRange()) return;
    if (action === "enqueue" && dispatch) {
      const select = get("target"), target = select.value || null;
      if (button.hidden || select.selectedIndex < 0 || select.options[select.selectedIndex].disabled ||
          (!face() && !document.defaultView.confirm(enrollment())) || target !== (select.value || null)) return;
      return refresh("dispatch",{...dispatch,target});
    }
    if (action === "enqueue" && (!enrollment || !document.defaultView.confirm(enrollment))) return;
    if (["clear", "rebuild"].includes(action) &&
        !document.defaultView.confirm("确认" + button.textContent + "？会移除这个范围及其共用画面的" +
          resultName() + "。" + (action === "clear" ? "各模块正在处理的任务都需重新领取。" : ""))) return;
    refresh(action);
  };
  function configure(sample) {
    for (const key of ["start", "end"]) if (!get(key).reportValidity()) return;
    const node = get("node").value;
    refresh("configure", { mode: get("mode").value, start: +get("start").value, end: +get("end").value,
      node: node === assigned ? undefined : node || null, sample });
  }
  get("save").onclick = () => configure(null);
  get("sample").onclick = () => configure(20);
  get("measure").onclick = async () => {
    get("measure").disabled = true;
    try {
      const r = await request({ action: "storage" }, AbortSignal.timeout(15000), expireSession);
      get("space").textContent = "缩略图 " + bytes(r.thumb) + " · 浏览预览 " + bytes(r.preview) + " · " +
        (r.checked ? "备份 " + bytes(r.backupBytes) + "（" + date(r.checked) + "）" : "备份占用未知");
    } catch (error) { get("space").textContent = error.message; }
    finally { get("measure").disabled = false; }
  };
  return { checkRange, openPose: () => open("current", "pose") };
}

// Older servers issue region handles before analysis. Only the status for
// this exact revision tells us whether a projection can be requested.
export function mannequinPanel(byId, openTasks, expireSession) {
  const get = name => byId("white-" + name);
  const status = get("status"), refresh = get("refresh");
  const progress = get("3d-status"), enqueue3d = get("enqueue3d"), confirm3d = get("confirm3d");
  const generate = get("surface");
  const routing = get("routing"), target = get("target");
  const win = document.defaultView;
  let current, disconnected, pending, timer, report, preview, upgrading, quickUntil, permission, requestedPerson;
  function stop(message) {
    reset();
    status.textContent = message;
    refresh.disabled = false;
  }
  function clearTarget() {
    routing.hidden = true;
    target.replaceChildren();
    target.onchange = null;
  }
  function present(item, choices, signal, {consent,index,blocked,dispatchNodes,assigned}) {
    const revision = item.revision;
    let selected, binding, active;
    signal.addEventListener("abort", () => selected?.abort(), {once:true});
    async function choose(index) {
      if (signal.aborted || document.hidden || active === index) return;
      selected?.abort();
      active = index;
      const {signal:session} = selected = new AbortController();
      const choice = choices[index];
      for (const [i, button] of [...get("choices").children].entries()) {
        button.setAttribute("aria-pressed", String(i === index));
      }
      status.textContent = "正在核对原片…";
      function fail(message) {
        if (!session.aborted) stop(message);
      }
      function unavailable(message) {
        if (session.aborted) return;
        selected.abort();
        permission = active = undefined;
        status.textContent = message + (choices.length > 1 ? " 可切换人物。" : "");
      }
      const lost = () => fail("授权或画面已变化，请刷新核对。");
      const timedOut = () => fail("白模对照超时，请刷新重试。");
      const timeout = win.setTimeout(timedOut,15000);
      let poll;
      session.addEventListener("abort", () => {
        win.clearTimeout(timeout);
        win.clearTimeout(poll);
        clearTarget();
        generate.disabled = false;
        generate.hidden = true;
        generate.onclick = null;
      }, {once:true});
      async function request(data,surfaceSignal) {
        if (session.aborted || document.hidden || !win.navigator.onLine || win.location.protocol !== "https:") throw Error();
        const response = await fetch(surfaceSignal ? "/api/pose-surface" : "/api/pose-comparison", {
          method:"POST", cache:"no-store", redirect:"error", signal:surfaceSignal || session,
          headers:{"Content-Type":"application/json"}, body:JSON.stringify({revision,binding,...data})
        });
        if (session.aborted || surfaceSignal?.aborted || document.hidden) throw Error();
        if (response.status === 401) expireSession();
        return response;
      }
      // Recheck the binding after each transfer and during a live comparison.
      async function verify(repeat=true) {
        const deadline = win.setTimeout(timedOut,3000);
        const clear = () => win.clearTimeout(deadline);
        session.addEventListener("abort",clear,{once:true});
        try {
          if ((await request({})).status !== 204 || session.aborted) throw Error();
          if (repeat) poll = win.setTimeout(verify,2000);
          return true;
        } catch {
          lost();
          return false;
        } finally {
          session.removeEventListener("abort",clear);
          clear();
        }
      }
      try {
        const response = await request({choice:choice.choice});
        const token = response.headers.get("X-Luma-Binding");
        if (!/^[a-f0-9]{64}$/.test(token) || (binding && token !== binding) || session.aborted) throw Error();
        binding = token;
        if (response.status === 422) {
          if (await verify()) status.textContent = "无法唯一定位此人，请核对人物框或切换人物。";
          return;
        }
        if (response.status !== 200) throw Error();
        const renderer = loadMannequin().catch(() => fail("白模资源加载失败，请刷新重试。"));
        const [model, form] = await Promise.all([renderer, response.formData()]);
        if (session.aborted) return;
        if (model.editableSAMInvalid ||
            (document.documentElement.dataset.editableSam === "required" && model.editableSAM !== true)) {
          return fail("标准 SAM 造型资源不可用，请更新后重新打开。");
        }
        const projection = JSON.parse(form.get("projection"));
        let bitmap;
        if (projection.photoUnavailable !== true) {
          bitmap = await win.createImageBitmap(form.get("photo"));
          if (session.aborted) return bitmap.close();
          session.addEventListener("abort", () => bitmap.close(), {once:true});
          if (bitmap.width !== projection.width || bitmap.height !== projection.height) throw Error();
        }
        if (!await verify() || session.aborted) return;
        if (projection.surfaceUnavailable === "mac") {
          return unavailable("SAM 网格读取失败，请先从 Mac 同步此人的网格。");
        }
        if (projection.surfaceUnavailable || !model.surfaceFrame(projection)) {
          return unavailable("SAM 网格生成失败，缺少此人的有效三维引导。");
        }
        const cached = projection.surfaceCached;
        if (typeof cached !== "boolean") return fail("SAM 网格读取失败，请更新服务端后刷新。");
        if (!cached && blocked) return unavailable(blocked);
        const loadSurface = async (signal,worker) => {
          const failure = cached ? "SAM 网格读取失败，请刷新重试。" : "SAM 网格生成失败，请刷新重试。";
          // A cached read needs no device or claim window.
          const timeout = win.setTimeout(()=>unavailable("SAM 网格请求超时，请刷新重试。"),cached ? 15000 : 125000);
          try {
            const response = await request({choice:choice.choice,...(cached ? {cachedOnly:true} : {target:worker})},signal);
            if ([401,403,409].includes(response.status)) return lost();
            if (response.status !== 200) {
              if (cached) return unavailable(failure);
              const reason = response.status === 503 && response.headers.get("X-Luma-Surface-Error");
              const issues = {decode:"原片解码失败",digest:"画面校验失败",size:"原片过大",encode:"模型推理失败"};
              const causes = {422:"无法唯一匹配此人",503:dispatchNodes ? "当前没有可用的网格节点" : "没有可用的 Windows 节点",504:"生成超时"};
              const detail = Object.hasOwn(issues,reason) ? issues[reason] : causes[response.status];
              return unavailable(detail ? "SAM 网格生成失败，"+detail+"。" : failure);
            }
            const mesh = await response.json();
            if (signal.aborted || !await verify(false)) return;
            return mesh;
          } catch {
            unavailable(failure);
          } finally { win.clearTimeout(timeout); }
        };
        function start(worker) {
          if (session.aborted || document.hidden || get("panel").hidden || current?.revision !== revision) return;
          clearTarget();
          generate.onclick = null;
          generate.hidden = true;
          showMannequin(get, {model,projection,bitmap,loadSurface:signal=>loadSurface(signal,worker),
            character:choice.character},session,unavailable);
        }
        const approved = consent && permission === consent;
        permission = undefined;
        if (cached || approved) return start(consent?.target);
        if (dispatchNodes) {
          targetOptions(target,dispatchNodes,true);
          routing.hidden = target.disabled = false;
          if (assigned) target.value = assigned;
        }
        function describe() {
          generate.textContent = (dispatchNodes ? "" : "用 Windows ")+"生成 SAM 网格（发送整图）";
          if (dispatchNodes && (target.selectedIndex<0 || target.options[target.selectedIndex].disabled)) {
            generate.disabled = true;
            status.textContent = "原指定节点无法生成网格，请重新选择节点后确认发送整图。";
            return;
          }
          const who = !dispatchNodes ? "Windows 节点" : target.value ?
            "指定节点「"+nodeName(dispatchNodes,target.value)+"」" : "自动选择的 Mac 或 Windows 节点";
          status.textContent = "未保存此人的网格。生成时，"+who+"可能接收整张原片（含同框人物），仅保存所选人物的 SAM 网格。";
          generate.disabled = false;
        }
        target.onchange = describe;
        describe();
        generate.hidden = false;
        generate.onclick = () => start(dispatchNodes ? target.value || null : undefined);
      } catch {
        lost();
      } finally { win.clearTimeout(timeout); }
    }
    choices.forEach((choice, index) => {
      const button = document.createElement("button");
      button.textContent = ["人物 " + choice.number, choice.character].filter(Boolean).join(" · ");
      button.onclick = () => { permission = undefined; choose(index); };
      get("choices").append(button);
    });
    if (index >= 0) choose(index);
    else status.textContent = "请选择人物，编号按从左到右排列。";
  }
  async function results(item, signal, report) {
    const consent = permission;
    const response = await fetch("/api/people/" + item.revision + "?pose=1", {
      signal: AbortSignal.any([signal, AbortSignal.timeout(15000)]), cache: "no-store", redirect:"error"
    });
    if (signal.aborted) return;
    if (response.status === 401) expireSession();
    if (!response.ok) throw Error("无法读取当前照片的姿态结果，请刷新核对授权。");
    const page = await response.json();
    if (signal.aborted) return;
    const choices = comparisonChoices(page), isSamV4 = page.poseProfile === samProfile;
    if (page.poseProfile === undefined) return stop("三维分析失败，无法核对结果版本，请更新服务端后刷新。");
    if (!isSamV4 || !choices.length) return stop("三维分析失败，未检出可用的拍摄主体。");
    progress.textContent = report.dispatchProfile ? "三维分析"+taskDetail(report.tasks[0],report.dispatchNodes) : "三维分析已完成。";
    if (consent && (choices.length !== 1 || page.policy !== consent.policy)) permission = undefined;
    let index = choices.length === 1 ? 0 : -1;
    if (requestedPerson) {
      const {id,version,frame,revision} = requestedPerson;
      const saved = page.people.find(row=>row.id===id);
      if (revision !== item.revision || page.frame !== frame || !version || saved?.version !== version ||
          !["primary","secondary"].includes(saved.person.role)) {
        return stop("人物标注已变化，请回到标注页重新选择。");
      }
      index = choices.findIndex(row=>row.choice===page.comparison?.[id]);
      if (index < 0) return stop("SAM 白模匹配失败，无法唯一定位此人，请核对人物框。");
    }
    const {dispatchNodes} = report;
    const blockingNode = dispatchNodes && !dispatchNodes.some(n=>!nodeIssue(n,true));
    const blocked = report.held || report.schedule?.paused ? "SAM 网格生成失败，三维分析已暂停。" :
      report.pose3d.online !== true || report.unsupported || blockingNode ? dispatchNodes ?
        "SAM 网格生成失败，请等待支持网格的节点上线或恢复后刷新。" : "SAM 网格生成失败，没有可用的 Windows 节点。" : "";
    present(item,choices,signal,{consent,index,blocked,dispatchNodes,assigned:report.tasks?.[0]?.target});
  }
  function releasePreview() {
    preview?.abort();
    preview = undefined;
    get("choices").replaceChildren();
  }
  function clearReport(polling = false) {
    pending?.abort();
    win.clearTimeout(timer);
    report = undefined;
    if (polling) return;
    clearTarget();
    enqueue3d.hidden = confirm3d.hidden = true;
    refresh.disabled = true;
  }
  function reset() {
    clearReport();
    releasePreview();
    permission = undefined;
    upgrading = false;
    quickUntil = undefined;
    progress.textContent = "";
  }
  function offer(r, item, action) {
    if (typeof r.policy !== "string" || !r.policy.trim() ||
        typeof item.revision !== "string" || !/^[1-9]\d*$/.test(item.revision)) return;
    report = { profile:r.profile, policy:r.policy, revision:item.revision, checked:Date.now(), action };
    enqueue3d.hidden = false;
    function describe() {
      const who = !r.dispatchProfile ? "由获准的 Windows 节点" : target.value ?
        "仅指定「"+nodeName(r.dispatchNodes,target.value)+"」" : "自动选择获准的 Mac 或 Windows 节点";
      get("3d-scope").textContent = "仅分析当前照片，"+who+"接收整张原片（含同框人物）。同一画面的获准副本共享姿态结果。";
    }
    if (r.dispatchProfile) {
      targetOptions(target,r.dispatchNodes);
      routing.hidden = target.disabled = false;
      target.onchange = describe;
    }
    describe();
  }
  function watchQueue(signal, active, quick) {
    const delay = quick ? 1200 : active ? 4000 : 12000;
    function poll() {
      if (signal.aborted) return;
      load();
    }
    timer = win.setTimeout(poll, delay);
  }
  function updateText(element, text) {
    if (element.textContent !== text) element.textContent = text;
  }
  async function load(action = "status") {
    const item = current, prior = report;
    const polling = upgrading && action === "status";
    clearReport(polling);
    if (!item) return;
    updateText(get("name"), item.name);
    if (document.hidden) return stop("对照已暂停，请刷新核对。");
    if (disconnected || !win.navigator.onLine) {
      reset();
      status.textContent = "照片转白模需要联网。";
      return;
    }
    const { signal } = pending = new AbortController();
    if (!polling) status.textContent = action === "status" ? "正在核对姿态结果…" : "正在提交当前照片…";
    try {
      const range = { module: "pose", revisions: [item.revision] };
      const r = await request({ action, ...range, ...(prior && action !== "status" &&
        { profile: prior.profile, policy: prior.policy, target:prior.target }) }, AbortSignal.any([signal, AbortSignal.timeout(15000)]), expireSession);
      if (signal.aborted) return;
      if (r.state === "offline") return stop("NAS 离线，请恢复连接后刷新。");
      if (r.state === "stale") return stop("照片或授权范围已变化，请重新核对。");
      if (r.state !== "ok" || !r.profile?.startsWith("pose/")) {
        return stop("人体姿态未启用或版本不匹配。请先在 NAS 核对 AI 排除并启用姿态分析。");
      }
      if (r.eligible !== 1) return stop("当前画面未获准分析，请核对 AI 排除和入库状态。");
      checkDispatch(r,"pose",range.revisions);
      const task = r.tasks?.[0];
      const state = r.pose3d?.state;
      if (state === "failed") {
        const online = r.pose3d.online === true;
        stop(task || online ? "三维分析失败。" : "三维分析失败。Windows 节点离线，请稍后刷新。");
        if ((task || online) && !r.missing && !r.held && !r.schedule?.paused && !r.unsupported) {
          enqueue3d.textContent = "重试三维分析";
          offer(r, item, "enqueue3d");
        }
        return;
      }
      upgrading = state === "waiting" || state === "active";
      const completed = state === "completed";
      // Only this submission can authorize the second transfer. A status
      // check can race the submit reply or report a job from another copy.
      if (permission && (action === "start3d" || action === "enqueue3d")) {
        permission.queued = r.queued3d === true && upgrading;
      }
      if (permission && (!permission.queued || permission.revision !== item.revision || permission.profile !== r.profile ||
          permission.policy !== r.policy || r.held || r.schedule?.paused || r.unsupported ||
          permission.target !== task?.target || task && (state !== task.state ||
            permission.target && (task.device && task.device !== permission.target ||
              completed && nodeIssue(r.dispatchNodes.find(n=>n.id === permission.target),true))) ||
          !upgrading && !completed)) permission = undefined;
      // One short window per visible job, shared across waiting and active.
      if (upgrading) quickUntil ??= win.performance.now() + 24000;
      else quickUntil = undefined;
      // Only a completed v4 can supply the mesh. Legacy counters include
      // system poses, which cannot satisfy a request for a SAM surface.
      if (completed) {
        preview = new AbortController();
        return await results(item,preview.signal,r);
      }
      if (r.held || r.schedule?.paused || state === "held") return stop("三维分析已暂停。");
      if (r.unsupported) return stop("SAM 网格生成失败，缺少可用的 JPEG、PNG 或 TIFF。");
      if (upgrading) {
        const online = r.pose3d.online === true;
        updateText(status,task ? (state==="active" ? "三维分析" : "三维分析已排队 · ")+taskDetail(task,r.dispatchNodes)+
          (!online ? " · 等待兼容节点上线或恢复" : "") : state === "active" ? "Windows 正在分析三维姿态…" :
          online ? "三维分析已排队。" : "三维分析已排队，等待 Windows 节点上线。");
        watchQueue(signal,state === "active",online && win.performance.now() < quickUntil);
        return;
      }
      const canQueue = task?.state === "missing";
      if (r.missing === 1 ? r.canStart3d === true || canQueue : state === "available" && (canQueue || r.pose3d.online === true)) {
        status.textContent = !task ? "当前照片尚无 SAM 网格，可用 Windows 处理。" :
          r.dispatchNodes.some(n=>!nodeIssue(n)) ? "当前照片尚未完成 SAM 三维分析。" : "暂无可领取的节点，可先排队。";
        enqueue3d.textContent = task ? "分析当前照片" : "用 Windows 分析";
        offer(r,item,r.missing === 1 ? "start3d" : "enqueue3d");
      } else stop(task ? "暂无可用的 SAM 网格，请核对照片格式或刷新进度。" : "SAM 网格读取失败，暂无已保存的网格或可用的 Windows 节点。");
    } catch (error) {
      if (!signal.aborted) stop(error.message || "无法核对分析进度，请联网刷新。");
    } finally {
      if (!signal.aborted && !polling) refresh.disabled = false;
    }
  }
  function canSubmit() {
    if (!report?.revision || report.revision !== current?.revision || get("panel").hidden ||
        document.hidden || disconnected || !win.navigator.onLine) return false;
    if (Date.now() - report.checked < 60000) return true;
    load();
    return false;
  }
  enqueue3d.onclick = () => {
    if (enqueue3d.hidden || !canSubmit()) return;
    if (!routing.hidden) {
      if (target.selectedIndex < 0 || target.options[target.selectedIndex].disabled) return;
      target.onchange();
      report.target = target.value || null;
      target.disabled = true;
    }
    enqueue3d.hidden = true;
    confirm3d.hidden = false;
  };
  get("cancel3d").onclick = () => {
    if (confirm3d.hidden) return;
    target.disabled = false;
    confirm3d.hidden = true;
    enqueue3d.hidden = false;
  };
  get("submit3d").onclick = () => {
    if (confirm3d.hidden || !canSubmit()) return;
    const {revision,profile,policy} = report;
    if (!routing.hidden && report.target !== (target.value || null)) return;
    permission = {revision,profile,policy,target:report.target,queued:false};
    load(report.action);
  };
  refresh.onclick = () => { reset(); load(); };
  get("tasks").onclick = openTasks;
  document.addEventListener("visibilitychange", () => {
    if (current && document.hidden) stop("对照已暂停，请刷新核对。");
  });
  win.addEventListener("pagehide", () => reset());
  function show(item, offline, subject) {
    if (get("panel").hidden) item = undefined;
    if (item?.revision === current?.revision && disconnected === offline) return;
    if (!item) get("surface-gaze").setAttribute("aria-pressed","false");
    requestedPerson = subject;
    current = item;
    disconnected = offline;
    reset();
    load();
  }
  return { show };
}
