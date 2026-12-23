export function accountSettings(get, beforeChange, changed, expired) {
  // The previous shell can still be open while the service worker updates.
  const closeDevices = get("device-access") ? deviceSettings(get, expired, close) : () => {};
  const form = get("password-form"), toggle = get("password-open"), error = get("password-error");
  const save = get("password-save"), cancel = get("password-cancel");
  const { current, new: next, confirm } = form.elements;
  function close() {
    form.reset();
    error.textContent = "";
    form.hidden = true;
    toggle.setAttribute("aria-expanded", "false");
  }
  toggle.onclick = () => {
    if (!form.hidden) return close();
    closeDevices();
    form.hidden = false;
    toggle.setAttribute("aria-expanded", "true");
    current.focus();
  };
  cancel.onclick = () => { close(); toggle.focus(); };
  form.onsubmit = async event => {
    event.preventDefault();
    if (save.disabled) return;
    const length = Array.from(next.value).length;
    if (!length) error.textContent = "请输入新密码。";
    else if (length > 256) error.textContent = "新密码最多 256 个字符。";
    else if (next.value === current.value) error.textContent = "新密码不能与当前密码相同。";
    else if (next.value !== confirm.value) error.textContent = "两次输入的新密码不一致。";
    else {
      error.textContent = "";
      const body = JSON.stringify({ current: current.value, new: next.value });
      save.disabled = cancel.disabled = toggle.disabled = get("logout").disabled = true;
      try {
        await beforeChange();
        const response = await fetch("/api/password", {
          method: "POST", headers: { "Content-Type": "application/json" }, body, signal: AbortSignal.timeout(15000)
        });
        if (response.status === 204) {
          close();
          return changed();
        }
        if (response.status === 401) return expired();
        if (response.status === 429) error.textContent = "尝试次数过多，请在一分钟后重试。";
        else if (response.status === 400 && (await response.json()).error === "current") {
          current.value = "";
          error.textContent = "当前密码不正确，请重新输入。";
          if (!form.hidden) current.focus();
        } else error.textContent = "密码未修改，请检查输入后重试。";
      } catch {
        error.textContent = "暂时无法确认修改结果，请检查连接后重新登录。";
      } finally {
        save.disabled = cancel.disabled = toggle.disabled = get("logout").disabled = false;
      }
    }
  };
  return () => { close(); closeDevices(); };
}

function deviceSettings(get, expired, closePassword) {
  const panel = get("device-access"), list = get("device-list"), message = get("device-message");
  const win = document.defaultView;
  const mac = get("device-mac"), worker = get("device-worker"), refresh = get("device-refresh");
  const form = get("device-form"), password = get("device-current"), confirm = get("device-confirm");
  const actions = get("device-actions"), cancel = get("device-cancel");
  const ticket = get("device-ticket"), code = get("device-code");
  let generation = 0, timer, challenge, selection;

  function resetForm() {
    selection = null;
    get("device-intent").textContent = "";
    password.value = "";
    password.disabled = confirm.disabled = cancel.disabled = false;
    form.hidden = true;
    actions.hidden = list.hidden = false;
    message.textContent = "";
  }

  function clear() {
    generation++;
    resetForm();
    clearTimeout(timer);
    ticket.hidden = true;
    code.textContent = "";
    challenge = null;
    list.replaceChildren();
    get("device-setup").hidden = true;
    mac.disabled = worker.disabled = true;
    refresh.disabled = false;
  }

  function close() {
    clear();
    panel.open = false;
  }

  function render(row) {
    const item = document.createElement("li"), info = document.createElement("div");
    const name = document.createElement("bdi"), kind = document.createElement("small");
    const activity = document.createElement("small"), time = document.createElement("time");
    name.textContent = row.name;
    const active = row.state === "active";
    kind.textContent = (row.role === "mac" ? "Mac" : "计算节点") + (active ? " · 已授权" : " · 已撤销") +
      " · " + row.id.slice(-8);
    time.dateTime = row.last_seen;
    time.textContent = new Date(row.last_seen).toLocaleString("zh-CN");
    activity.append("最后活动 ", time);
    info.append(name, kind, activity);
    item.append(info);
    if (active) {
      const button = document.createElement("button");
      button.textContent = "撤销";
      button.setAttribute("aria-label", "撤销 " + row.name + " · " + row.id.slice(-8));
      button.onclick = () => choose({ action: "revoke", id: row.id },
        "撤销「" + row.name + "」 · " + row.id.slice(-8) + " 的访问权限");
      item.append(button);
    }
    return item;
  }

  function choose(operation, title) {
    resetForm();
    selection = operation;
    get("device-intent").textContent = title;
    confirm.textContent = operation.action === "invite" ? "生成配对码" : "确认撤销";
    actions.hidden = list.hidden = true;
    form.hidden = false;
    password.focus();
  }

  function unavailable(reason) {
    clear();
    message.textContent = reason;
  }

  function showCode(data, started) {
    const role = selection.role;
    if (typeof data.code !== "string" || data.expiresIn !== 600 ||
        !/^luma1\.(mac|worker)\.[0-9a-f]{64}\.[A-Za-z0-9_-]{43}$/.test(data.code) ||
        data.code.split(".")[1] !== role) throw Error();
    clear();
    actions.hidden = true;
    get("device-note").textContent = (role === "mac" ? "Mac" : "计算节点") + " · " +
      document.location.hostname + " · 端口默认 7443";
    code.textContent = data.code;
    ticket.hidden = false;
    timer = setTimeout(() => unavailable("配对码已过期，请刷新设备列表。"),
      started + data.expiresIn * 1000 - Date.now());
  }

  async function request(fields) {
    const turn = generation;
    const started = Date.now();
    try {
      const response = await fetch("/api/devices", {
        method: "POST", cache: "no-store", redirect: "error",
        headers: { "Content-Type": "application/json", "X-Luma-Site": "2" },
        body: JSON.stringify(fields), signal: AbortSignal.timeout(15000)
      });
      if (turn !== generation) return;
      if (response.status === 401) return expired();
      if (response.status === 409) return unavailable("授权信息已更新，请刷新后重新确认。");
      if (response.status === 429) return unavailable("尝试次数过多，请在一分钟后刷新。");
      if (response.status === 400 && (await response.json()).error === "current") {
        if (turn === generation) {
          message.textContent = "管理员密码不正确，请重新输入。";
          password.disabled = false;
          password.focus();
        }
        return;
      }
      if (!response.ok) throw Error();
      const data = await response.json();
      if (turn !== generation) return;
      if (fields.action === "invite") return showCode(data, started);
      if (fields.action === "revoke") return load();
      challenge = data.challenge;
      list.replaceChildren(...data.devices.map(render));
      get("device-setup").hidden = data.canInvite;
      mac.disabled = worker.disabled = !data.canInvite;
      message.textContent = data.devices.length ? "" : "还没有配对的设备。";
    } catch {
      if (turn === generation) unavailable(fields.action === "list" ? "无法读取设备，请联网后刷新。" :
        "未能确认操作结果，请联网后刷新设备列表。");
    } finally {
      if (turn === generation) refresh.disabled = password.disabled = confirm.disabled = cancel.disabled = false;
    }
  }

  function load() {
    clear();
    refresh.disabled = true;
    message.textContent = "正在读取设备…";
    return request({ action: "list" });
  }

  mac.onclick = () => choose({ action: "invite", role: "mac" }, "配对 Mac · 允许同步图库与评分");
  worker.onclick = () => choose({ action: "invite", role: "worker" }, "配对计算节点 · 仅限授权任务");
  cancel.onclick = resetForm;
  form.onsubmit = event => {
    event.preventDefault();
    if (!selection || !challenge || confirm.disabled || !password.value) return;
    password.disabled = confirm.disabled = cancel.disabled = true;
    message.textContent = "正在验证…";
    request({ ...selection, challenge, current: password.value });
    password.value = "";
  };
  refresh.onclick = get("device-done").onclick = load;
  get("device-copy").onclick = async () => {
    const turn = generation;
    if (ticket.hidden || !code.textContent) return;
    try {
      await win.navigator.clipboard.writeText(code.textContent);
      if (turn === generation) message.textContent = "已复制。请仅粘贴到要配对的设备。";
    } catch {
      if (turn === generation) message.textContent = "请选中完整配对码并手动复制。";
    }
  };
  panel.ontoggle = () => {
    if (!panel.open) return clear();
    closePassword();
    load();
  };
  win.addEventListener("pagehide", close);
  win.addEventListener("offline", close);
  document.addEventListener("visibilitychange", () => { if (document.hidden) close(); });
  return close;
}
