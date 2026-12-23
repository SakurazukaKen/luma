"use strict";
(() => {
  let token = location.hash.slice(1);
  history.replaceState(null, "", "/");

  async function request(action, fields) {
    return fetch("/api", {
      method: "POST", mode: "same-origin", redirect: "error", credentials: "omit", cache: "no-store",
      // Preserve the local Origin on POST. The fragment has already been removed.
      referrerPolicy: "same-origin", signal: AbortSignal.timeout(5000),
      headers: { "Content-Type": "application/json", Authorization: "Bearer " + token },
      body: JSON.stringify({ action, ...fields })
    });
  }

  const get = id => document.getElementById(id);

  function disconnected(expired) {
    if (expired) token = "";
    get("panel").dataset.state = "error";
    get("code").value = get("notice").textContent = "";
    get("controls").hidden = get("workspace").hidden = true;
    get("state").textContent = expired ? "请重新打开管理页" : "本机连接中断";
    get("message").textContent = expired ? "请从 Windows 系统托盘的 Luma 图标重新打开此页。" :
      "正在重连。请确认系统托盘的 Luma 仍在运行，重启后需从托盘重新打开此页。";
  }

  if (!/^[A-Za-z0-9_-]{43}$/.test(token)) return disconnected(true);

  let timer, serial = 0;
  window.addEventListener("pagehide", () => {
    clearTimeout(timer);
    serial++;
    disconnected(true);
  });
  const dpapi = { ok: "DPAPI 正常", missing: "缺少 pywin32", failed: "DPAPI 检查失败", unknown: "待检查" };

  const titles = {
    checking: "正在检查本机", pairing: "正在配对", starting: "正在启动", working: "正在分析",
    waiting: "等待任务", game: "游戏中暂停", offline: "NAS 连接中断", disabled: "分析未启用",
    error: "需要处理", stopping: "正在暂停"
  };

  function title(node) {
    if (node.state === "waiting" && node.task === "auto") return "自动待命";
    if (node.state === "paused") return node.running ? "NAS 已暂停" : "本机已暂停";
    if (node.state !== "idle") return titles[node.state] || "状态未知";
    if (!node.ready) return "待检查";
    return node.paired ? "已就绪" : "待配对";
  }

  let previous;
  function record(node) {
    const last = previous;
    previous = { title: title(node), completed: node.completed, failed: node.failed };
    if (!last || !node.paired) return;
    const accepted = node.completed - last.completed;
    const failed = node.failed - last.failed;
    if (previous.title === last.title && !accepted && !failed) return;
    const entry = document.createElement("li");
    const time = document.createElement("time");
    time.textContent = new Date().toLocaleTimeString("zh-CN", { hour12: false });
    const changes = [previous.title];
    if (accepted > 0) changes.push("NAS 接收 " + accepted + " 个结果");
    if (failed > 0) changes.push("失败 " + failed + " 次");
    entry.append(time, changes.join(" · "));
    const events = get("events");
    events.prepend(entry);
    if (events.children.length > 4) events.lastElementChild.remove();
    get("activity").hidden = false;
  }

  function surfaceState(node) {
    if (node.surfaceAvailable === true) return "可用，自动任务复用本次识别逐人生成网格。临时预览按需读取整张原片。";
    if (node.surfaceInstalled !== true) return "未安装";
    if (node.surfaceFailed === true || node.poseAvailable !== true) return "暂不可用";
    if (node.task === "pose-v4" && node.state === "starting") return "正在核验";
    return "已检测到文件，按需核验";
  }

  function render(node) {
    record(node);
    get("workspace").hidden = get("controls").hidden = false;
    const taskName = { semantic: "Large 256", gemma: "EmbeddingGemma 2 · 560",
      "pose-v4": "三维姿态", face: "人脸候选 · CUDA" }[node.task];
    document.title = "Luma · " + (taskName || "RTX") + " 计算节点";
    const detected = [];
    if (node.largeAvailable === true) detected.push("Large 256");
    if (node.gemmaAvailable === true) detected.push("Gemma 2 · 560");
    if (node.poseAvailable === true) detected.push("三维姿态");
    if (node.faceAvailable === true) detected.push("人脸候选 · CUDA");
    get("capabilities").textContent = detected.join("、") || "—";
    get("warning").textContent = node.warning || "";
    const checking = node.state === "checking";
    get("panel").dataset.state = node.state;
    get("health").dataset.ok = node.ready;
    get("pair-state").dataset.ok = node.paired;
    get("failed").dataset.warning = node.failed > 0;
    if (get("state").textContent !== title(node)) get("state").textContent = title(node);
    const locked = checking || node.state === "pairing" || node.running;
    get("check").disabled = locked;
    get("fields").disabled = !node.ready || locked;
    get("start").hidden = !node.paired || node.running || node.state !== "paused";
    get("start").disabled = !node.ready || locked;
    get("pause").hidden = !node.running;
    get("pause").disabled = node.state === "stopping";
    get("pair-state").textContent = node.paired ? "已配对" : !node.ready ? "待确认" :
      node.state === "pairing" ? "配对中" : "未配对";
    get("pending").hidden = node.ready || node.paired;
    get("pairing").hidden = !node.ready || node.paired;
    get("identity").hidden = !node.paired;
    if (node.paired) {
      get("node-name").textContent = node.name || "未记录";
      get("endpoint").textContent = node.host ? node.host + ":" + node.port : "—";
      get("completed").textContent = node.completed.toLocaleString("zh-CN");
      get("failed").textContent = node.failed.toLocaleString("zh-CN");
      get("code").value = "";
    } else if (!get("port").defaultValue) {
      get("port").defaultValue = node.port;
    }
    if (get("message").textContent !== node.message) get("message").textContent = node.message;
    get("health").textContent = node.ready ? "检查通过" : checking ? "检查中" : "未就绪";
    get("cuda").textContent = node.cuda ? "CUDA " + node.cuda : "—";
    get("capability").textContent = node.capability || "—";
    get("vram").textContent = node.vramMiB ? node.vramMiB.toLocaleString("zh-CN") + " MiB" : "—";
    get("model-label").textContent = taskName && node.state === "starting" ? "正在加载" : "当前模型";
    get("model").textContent = node.model || (node.ready ? "未加载" : "—");
    get("vector").hidden = !node.dimensions;
    get("surface").hidden = node.poseAvailable !== true && node.surfaceInstalled !== true;
    get("surface-state").textContent = surfaceState(node);
    get("dimensions").textContent = node.dimensions ? node.dimensions + " 维" : "";
    get("configuration").hidden = !node.profile;
    get("profile").textContent = node.profile || "—";
    get("dpapi").textContent = dpapi[node.dpapi] || "—";
  }

  async function update(action = "status", fields) {
    if (!token) return;
    clearTimeout(timer);
    const sequence = ++serial;
    let delay = 2000;
    if (action !== "status") {
      for (const id of ["check", "start", "pause", "fields"]) get(id).disabled = true;
    }
    try {
      const response = await request(action, fields);
      if (sequence !== serial) return;
      if (response.status === 403) return disconnected(true);
      if (action !== "status" && [400, 409].includes(response.status)) {
        get("notice").textContent = action === "pair"
          ? "配对未提交，请核对节点名称、设备地址和配对码后重试。"
          : "操作未提交，请等待节点状态更新后重试。";
        return;
      }
      if (!response.ok) throw new Error();
      const node = await response.json();
      if (sequence === serial) {
        get("notice").textContent = "";
        render(node);
        if (action !== "status" && ["checking", "starting", "stopping", "pairing"].includes(node.state)) delay = 150;
      }
    } catch {
      if (sequence === serial) disconnected(false);
    } finally {
      if (token && sequence === serial) timer = setTimeout(update, delay);
    }
  }

  function privateAddress(host) {
    const octets = host.split(".");
    if (octets.length !== 4 || octets.some(part => !/^(0|[1-9]\d{0,2})$/.test(part) || Number(part) > 255))
      return false;
    const [a, b] = octets.map(Number);
    return a === 10 || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168);
  }

  function invalid(id, message) {
    get("form-error").textContent = message;
    get(id).focus();
  }

  get("pairing").onsubmit = event => {
    event.preventDefault();
    if (get("fields").disabled) return;
    const code = get("code").value.trim();
    get("code").value = "";
    const host = get("host").value.trim();
    const port = Number(get("port").value);
    const name = get("name").value.trim();
    if (!privateAddress(host)) return invalid("host", "请输入 NAS 的内网 IPv4 地址。");
    if (!Number.isInteger(port) || port < 1 || port > 65535) return invalid("port", "端口应为 1 至 65535 的整数。");
    if (!name || name.length > 64 || /[\/\\\p{C}]|luma1\./u.test(name))
      return invalid("name", "节点名称限 1 至 64 个可见字符，不能包含路径或配对码。");
    if (!/^luma1\.worker\.[0-9a-f]{64}\.[A-Za-z0-9_-]{43}$/.test(code))
      return invalid("code", "请粘贴完整的计算节点专用配对码。");
    get("form-error").textContent = "";
    update("pair", { host, port, name, code });
  };
  for (const name of ["check", "start", "pause"]) get(name).onclick = () => update(name);
  update();
})();
