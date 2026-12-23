const roles = { primary: "主要", secondary: "次要", background: "背景", ignored: "忽略" };
const swatches = { 黑: "#272931", 灰: "#93959b", 银: "#c1c6ce", 银灰: "#b7b2b2", 白: "#f5f5f2", 米白: "#ede2ce",
  红: "#da5957", 粉: "#ef9cb4", 橙: "#d98546", 棕: "#855438", 金: "#d6ac56", 黄: "#eacc65",
  绿: "#5a9e73", 青: "#50afac", 蓝: "#5e94d6", 深蓝: "#30548d", 紫: "#ac84d9" };
const uid = () => crypto.randomUUID().toUpperCase();

export function profileOptions(profiles, query, selected) {
  const key = query.trim().toLocaleLowerCase();
  const counts = new Map();
  for (const { profile: { cn } } of profiles) counts.set(cn, (counts.get(cn) || 0) + 1);
  return profiles.filter(({ id, profile }) => id === selected ||
    [profile.cn, profile.aliases || ""].some(value => value.toLocaleLowerCase().includes(key)))
    .map(({ id, profile: { cn, aliases } }) => ({
      id, label: [cn, counts.get(cn) > 1 && id.slice(0, 6), aliases].filter(Boolean).join(" · ")
    }));
}

export function comparisonChoices(page) {
  // A look can come only from the saved, unambiguous character of a
  // uniquely matched subject. Detections alone carry no identity.
  const characters = page.cos.filter(entry => entry.type === "角色");
  const saved = new Map();
  page.people.forEach(({ id, person }) => {
    const handle = page.comparison?.[id];
    if (!handle || !["primary", "secondary"].includes(person.role)) return;
    const choice = {};
    const entry = characters.find(row => row.id === person.cos?.character);
    if (entry && !characters.some(row => row !== entry && row.name.normalize() === entry.name.normalize())) {
      choice.character = entry.name;
    }
    saved.set(handle, choice);
  });
  // Never turn annotation links or a malformed group menu into an
  // automatic single-person transfer.
  if (!Array.isArray(page.detected)) return [];
  const detected = new Map(), numbers = new Set();
  for (const row of page.detected) {
    const { choice, number } = row || {};
    if (!/^[a-f0-9]{64}$/.test(choice) || detected.has(choice) ||
        !Number.isSafeInteger(number) || number < 1 || numbers.has(number)) return [];
    detected.set(choice, { ...saved.get(choice), choice, number });
    numbers.add(number);
  }
  return [...detected.values()];
}

// Keep unsaved observations in this tab only. No drafts, contact details or
// comparison handles are put in the offline preview cache.
export function peopleEditor(closePane, expireSession, showSubject, edits) {
  const drafts = new Map(), profiles = new Map(), writes = new Map(), selected = new Map();
  let active, disconnected;
  function show(item, offline) {
    if (active?.revision === item?.revision && (offline === disconnected || offline && edits?.().clock)) return;
    active?.close();
    active = undefined;
    disconnected = offline;
    if (!item) return;
    if (offline && !edits?.().clock) {
      document.getElementById("people-editor").hidden = true;
      document.getElementById("person-save").disabled = true;
      document.getElementById("people-status").textContent = "联网后可继续标注";
      return;
    }
    active = openPeople(item, { drafts, profiles, writes, selected, closePane, expireSession, showSubject, queue: edits?.() });
  }
  function dirty() {
    active?.remember();
    return drafts.size + profiles.size + writes.size;
  }
  return { show, dirty, received: (edit, latest) => active?.received(edit, latest) };
}

function openPeople(item, { drafts, profiles, writes, selected, closePane, expireSession, showSubject, queue }) {
  const get = id => document.getElementById(id);
  const panel = get("people-panel"), editor = get("people-editor");
  const canvas = get("people-canvas"), status = get("people-status");
  const overlay = get("region-editor"), adjust = get("edit-region");
  const palette = get("color-palette");
  const select = get("person-model"), cover = get("person-cover"), role = get("person-role");
  const look = get("person-look"), session = get("person-session");
  const pose = get("person-pose"), action = get("person-pose-action"), tags = get("person-pose-tags");
  const colors = get("person-colors");
  const colorFields = { hair: "发色", clothing: "服装颜色", iris: "瞳色" };
  const cosFields = { work: "作品", character: "角色", costume: "服装" };
  const choice = key => get("person-" + key);
  const fields = ["cn", "aliases", "homepage", "notes"];
  const url = "/api/people/" + item.revision;
  let current, page, box, drag, priorRole, loaded = false, saving = false;
  const saveButton = get("person-save");
  function disable(disabled) {
    saveButton.disabled = editor.disabled = disabled;
  }
  const lifetime = new AbortController();
  const node = (tag, text) => {
    const el = document.createElement(tag);
    el.textContent = text;
    return el;
  };
  get("people-close").onclick = closePane;
  function close() {
    remember();
    if (page && original) selected.set(item.revision, { frame: page.frame, id: current?.id });
    setDrawing(false);
    resize.disconnect();
    lifetime.abort();
    profileSearch.remove();
    canvas.replaceChildren();
    get("profile-records").replaceChildren();
  }
  get("people-title").textContent = "逐人标注";
  palette.hidden = true;
  palette.replaceChildren();
  editor.hidden = true;
  disable(true);
  canvas.replaceChildren();
  get("people-list").replaceChildren();
  get("people-profile").open = false;
  status.textContent = "正在核对画面…";
  const reset = get("drop-draft");
  reset.hidden = true;
  function edited() {
    if (loaded && !saving && reset.hidden) status.textContent = "草稿 · 未保存";
  }
  editor.oninput = event => {
    if (event.target.id) edited();
  };

  async function request(path, data) {
    const response = await fetch(path, {
      signal: data ? AbortSignal.timeout(15000) : lifetime.signal, ...(data && {
        method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(data)
      })
    });
    if (response.status === 401) expireSession();
    if (!response.ok) {
      const error = new Error(response.status === 409 || response.status === 404 ?
        "记录或画面已变化，请刷新后核对。" : "无法读写，请核对登录、输入及作品、角色和服装关联。");
      error.status = response.status;
      throw error;
    }
    if (!data && path === url) get("people-profile").hidden = response.headers.has("X-Luma-Budget");
    return response.json();
  }
  function warn(error) {
    if (!lifetime.signal.aborted) status.textContent = error.message || "连接失败，请重开核对。";
  }
  function fit() {
    const image = canvas.querySelector("img");
    if (!image?.naturalWidth || overlay.hidden) return;
    const scale = Math.min(overlay.clientWidth / image.naturalWidth, overlay.clientHeight / image.naturalHeight);
    canvas.style.width = image.naturalWidth * scale + "px";
    canvas.style.height = image.naturalHeight * scale + "px";
  }
  const resize = new document.defaultView.ResizeObserver(fit);
  resize.observe(overlay);
  function setDrawing(on) {
    overlay.hidden = !on;
    get("region-hint").hidden = !on;
    adjust.setAttribute("aria-pressed", String(on));
    adjust.textContent = on ? "完成框选" : current ? "调整人物框" : "在照片上框选";
    fit();
  }
  adjust.onclick = () => setDrawing(overlay.hidden);
  function draw() {
    canvas.querySelectorAll("button").forEach(button => button.remove());
    function region(rect, title, selected, edit) {
      const [l, t, r, b] = rect;
      const button = node("button", title);
      button.setAttribute("aria-pressed", String(selected));
      Object.assign(button.style, { left: l * 100 + "%", top: t * 100 + "%",
        width: (r - l) * 100 + "%", height: (b - t) * 100 + "%" });
      if (!selected) {
        button.onclick = () => { if (!saving) choose(edit); };
        button.onpointerdown = event => event.stopPropagation();
      }
      canvas.append(button);
    }
    page.people.forEach((edit, i) => {
      if (current !== edit) region(edit.person.box, i + 1, false, edit);
    });
    if (box) region(box, current ? page.people.indexOf(current) + 1 : "+", true, current);
    showDecisions();
  }
  const isSubject = role => role === "primary" || role === "secondary";
  function moved() {
    return current && !current.person.box.every((v, i) => v === box[i]);
  }
  const comparison = get("person-comparison");
  get("person-compare").onclick = () => {
    if (!loaded || drag || saving || comparison.hidden) return;
    if (panel.hidden || lifetime.signal.aborted || !current || !page.comparison?.[current.id]) return;
    // Annotation handles and detected SAM choices have different lifetimes.
    // Only the saved version can be matched against the fresh, authorised menu.
    showSubject({revision:item.revision,frame:page.frame,id:current.id,version:current.version});
  };
  function showDecisions() {
    colors.hidden = pose.hidden = !current || moved() || !isSubject(current.person.role) || !isSubject(role.value);
    comparison.hidden = pose.hidden || !page.comparison?.[current.id] || role.value !== current.person.role;
    get("person-colors-note").textContent = moved() && current.person.colors?.hair ?
      "保存新框将撤回原框的颜色，请重新确认。" : colors.hidden ?
      "保存主要或次要人物后，可标注发色、服装颜色和瞳色。" :
      "仅此人 · 多色用顿号分隔，未知留空。";
    if (colors.hidden) closePalette();
    get("person-pose-note").textContent = moved() && current.person.pose?.tags ?
      "保存新框将撤回原框的姿势，请重新确认。" : pose.hidden ?
      "先保存主要或次要人物，再标注姿势。" :
      "多个标签用顿号分隔。选择否决全部可屏蔽推算，撤回确认可恢复推算。";
  }
  function changedColors() {
    return current && Object.keys(colorFields).some(key =>
      choice(key).value !== (current.person.colors?.[key]?.join("、") || ""));
  }
  function discardColors(operation) {
    if (!changedColors()) return true;
    if (!document.defaultView.confirm("颜色尚未保存。放弃颜色修改并" + operation + "？")) return false;
    displayColors(current.person.colors);
    return true;
  }
  role.onchange = () => {
    if (!isSubject(role.value) && !discardColors("更改人物类型")) role.value = priorRole;
    priorRole = role.value;
    showDecisions();
  };
  function closePalette() {
    palette.hidden = true;
    palette.replaceChildren();
    for (const key of Object.keys(colorFields)) get("swatch-" + key)?.setAttribute("aria-expanded", "false");
  }
  function colorNames(input) {
    return input.value.normalize("NFKC").split(/[,、]/).map(s => s.trim()).filter(Boolean);
  }
  function paint(key) {
    const names = colorNames(choice(key)).map(name => name.replace(/色$/, ""));
    const dot = get("swatch-" + key);
    dot.style.setProperty("--tone", swatches[names[0]] || "transparent");
    if (palette.hidden || palette.dataset.field !== key) return;
    for (const button of palette.children) {
      const name = button.getAttribute("aria-label");
      button.setAttribute("aria-pressed", String(name === "未知" ? !names.length : names.includes(name)));
    }
  }
  for (const [key, title] of Object.entries(colorFields)) {
    const input = choice(key);
    const dot = get("swatch-" + key) || node("button", "");
    dot.id = "swatch-" + key;
    dot.className = "swatch";
    dot.setAttribute("aria-label", "选择" + title);
    dot.setAttribute("aria-expanded", "false");
    dot.title = "选择" + title;
    input.setAttribute("aria-label", title);
    input.before(dot);
    input.oninput = () => paint(key);
    dot.onclick = () => {
      const open = palette.hidden || palette.dataset.field !== key;
      closePalette();
      if (!open) return;
      palette.dataset.field = key;
      palette.hidden = false;
      dot.setAttribute("aria-expanded", "true");
      for (const name of [...Object.keys(swatches), "未知"]) {
        const option = node("button", name);
        option.setAttribute("aria-label", name);
        option.style.setProperty("--tone", swatches[name] || "transparent");
        option.onclick = () => {
          const values = colorNames(input);
          const i = values.findIndex(text => text.replace(/色$/, "") === name);
          if (i < 0) values.push(name);
          else values.splice(i, 1);
          input.value = name === "未知" ? "" : values.join("、");
          paint(key);
          edited();
        };
        palette.append(option);
      }
      paint(key);
    };
  }
  function displayColors(value) {
    for (const key of Object.keys(colorFields)) {
      choice(key).value = value?.[key]?.join("、") || "";
      paint(key);
    }
  }
  get("clear-person-colors").onclick = () => { displayColors(); edited(); };
  function readColors() {
    const prior = current?.person.colors;
    if (!current) return;
    if (moved()) return prior && { subject: current.id };
    if (!isSubject(current.person.role) || !isSubject(role.value)) return prior;
    const result = { subject: current.id };
    let observed = false;
    for (const [field, title] of Object.entries(colorFields)) {
      const names = colorNames(choice(field));
      const keys = names.map(name => name.toLowerCase().replace(/色$/, ""));
      if (names.length > 8 || new Set(keys).size !== names.length ||
          names.some(name => [...name].length > 16 || /[^\p{L} ]/u.test(name)) ||
          keys.some(key => ["", "未知", "不明", "不详", "无", "unknown"].includes(key))) {
        throw new Error(title + "最多 8 种，色名用汉字或字母，限 16 字且不重复。未知请留空。");
      }
      result[field] = names;
      if (names.length) observed = true;
    }
    return observed ? result : prior && { subject: current.id };
  }
  tags.oninput = () => { action.value = "confirm"; };
  action.onchange = () => { if (action.value !== "confirm") tags.value = ""; };
  function cosName(id) {
    return page.cos.find(entry => entry.id === id)?.name || id;
  }
  function summary(person) {
    return Object.keys(cosFields).map(key => person.cos?.[key]).filter(Boolean).map(cosName).join(" · ");
  }
  function describe() {
    const notes = [];
    for (const key of Object.keys(cosFields)) {
      const entry = page.cos.find(row => row.id === choice(key).value);
      if (!entry) continue;
      const pending = [...(entry.alternatives || [])];
      if (key === "work" && entry.name === "蓝色星源") pending.push("蓝色星原：旅谣");
      const details = [entry.links?.map(cosName).join("、"), entry.traits?.length ? "资料特征 " + entry.traits.join("、") : "",
        pending.length ? "待核候选 " + pending.join("、") : ""].filter(Boolean);
      if (details.length) notes.push(node("p", [entry.name, ...details].join(" · ")));
    }
    get("person-cos").replaceChildren(...notes);
    get("cos-notes").hidden = !notes.length;
  }
  function chooseCos(person) {
    for (const [key, type] of Object.entries(cosFields)) {
      const menu = choice(key);
      const unknown = node("option", "未知");
      unknown.value = "";
      menu.replaceChildren(unknown);
      const entries = page.cos.filter(entry => entry.type === type);
      for (const entry of entries) {
        const duplicate = entries.some(other => other !== entry && other.name === entry.name);
        const option = node("option", [entry.name, entry.style, duplicate && entry.id, ...(entry.aliases || [])].filter(Boolean).join(" · "));
        option.value = entry.id;
        menu.append(option);
      }
      menu.value = person?.cos?.[key] || "";
      menu.onchange = describe;
    }
    describe();
  }
  const controls = [...editor.querySelectorAll("select, input")].filter(field => field.id && !field.id.startsWith("profile-"));
  const key = () => JSON.stringify([item.revision, page.frame, current?.id]);
  let original, base, profileKey, originalProfile, profileBase;
  function read() {
    return { box: drag?.previous || box, fields: Object.fromEntries(controls.map(field =>
      [field.id, field.type === "checkbox" ? field.checked : field.value])) };
  }
  function profileValues() {
    return Object.fromEntries(fields.map(field => [field, get("profile-" + field).value]));
  }
  function rememberProfile() {
    if (!profileKey) return;
    const values = profileValues();
    if (originalProfile === JSON.stringify(values)) profiles.delete(profileKey);
    else profiles.set(profileKey, { values, base: profileBase, newID: profiles.get(profileKey)?.newID });
  }
  function remember() {
    if (!original || saving) return;
    rememberProfile();
    const draft = read();
    if (original === JSON.stringify(draft)) drafts.delete(key());
    else drafts.set(key(), { ...draft, base, newID: drafts.get(key())?.newID });
  }
  function choose(edit, saved = false) {
    if (!saved) remember();
    profileSearch.value = "";
    models("");
    current = edit;
    closePalette();
    setDrawing(false);
    get("people-title").textContent = edit ? "人物 " + (page.people.indexOf(edit) + 1) : "添加人物";
    const person = current?.person;
    box = person?.box;
    chooseCos(person);
    displayColors(person?.colors);
    get("person-proposal").open = false;
    for (const key of ["model", ...Object.keys(cosFields)]) {
      const menu = get("proposal-" + key);
      menu.replaceChildren(...[...choice(key).children].map(option => option.cloneNode(true)));
      menu.firstChild.textContent = "无";
      menu.value = (key === "model" ? person?.proposal?.model : person?.proposal?.cos[key]) || "";
      if (menu.value) get("person-proposal").open = true;
    }
    role.value = priorRole = person?.role || "primary";
    const manual = person?.pose?.tags;
    action.options[0].textContent = manual ? "撤回确认" : "未确认";
    action.value = manual ? manual.length ? "confirm" : "reject" : "withdraw";
    tags.value = manual?.join("、") || "";
    session.value = person?.session || "";
    look.value = person?.look || "";
    cover.checked = !!person?.representative;
    select.value = person?.model || "";
    original = JSON.stringify(read());
    base = current?.version;
    const draft = drafts.get(key());
    if (draft) {
      base = draft.base;
      box = draft.box;
      for (const field of controls) {
        if (field.type === "checkbox") field.checked = draft.fields[field.id];
        else field.value = draft.fields[field.id];
      }
      priorRole = role.value;
      describe();
      for (const key of Object.keys(colorFields)) paint(key);
    }
    reset.hidden = base === current?.version;
    showProfile();
    status.textContent = !reset.hidden ? "此人已有新标注，请核对草稿。" : draft ? "草稿 · 未保存" : item.name;
    const list = get("people-list");
    list.replaceChildren();
    for (const [i, row] of [...page.people, undefined].entries()) {
      const profile = page.profiles.find(p => p.id === row?.person.model);
      const button = node("button", row ?
        [i + 1, roles[row.person.role], profile?.profile.cn].filter(Boolean).join(" ") : "＋ 添加");
      if (row) {
        const image = node("img", "");
        image.alt = "";
        image.src = "/api/photos/" + item.revision + "/portrait";
        const [left, top, right, bottom] = row.person.box;
        image.style.objectPosition = (left + right) * 50 + "% " + (top + bottom) * 50 + "%";
        button.title = [summary(row.person), "人工 · " + row.source].filter(Boolean).join(" · ");
        button.prepend(image);
      }
      button.setAttribute("aria-pressed", String(row === edit));
      button.onclick = () => { choose(row); if (!row) setDrawing(true); };
      list.append(button);
    }
    draw();
  }
  reset.onclick = () => {
    if (!document.defaultView.confirm("放弃此人的未保存标注草稿？")) return;
    drafts.delete(key());
    choose(current, true);
  };
  const profileSearch = document.createElement("input");
  profileSearch.type = "search";
  profileSearch.placeholder = "查找 CN 或别名";
  profileSearch.setAttribute("aria-label", profileSearch.placeholder);
  select.parentElement.before(profileSearch);
  profileSearch.oninput = () => models(select.value);
  function models(id) {
    const unknown = node("option", "未知 / 新建档案");
    unknown.value = "";
    select.replaceChildren(unknown);
    for (const row of profileOptions(page.profiles, profileSearch.value, id)) {
      const option = node("option", row.label);
      option.value = row.id;
      select.append(option);
    }
    select.value = id;
  }
  function showProfile() {
    const profile = page.profiles.find(p => p.id === select.value);
    if (!profile) cover.checked = false;
    cover.disabled = !profile;
    get("profile-source").textContent = profile ? "人工 · " + profile.source : "新建后再保存此人以绑定";
    for (const field of fields) get("profile-" + field).value = profile?.profile[field] || "";
    profileKey = JSON.stringify([key(), select.value]);
    originalProfile = JSON.stringify(profileValues());
    profileBase = profile?.version;
    const draft = profiles.get(profileKey);
    if (draft) {
      profileBase = draft.base;
      for (const field of fields) get("profile-" + field).value = draft.values[field];
      if (profileBase !== profile?.version) get("profile-source").textContent = "档案已变化，请核对草稿。";
    }
    const records = get("profile-records");
    records.replaceChildren();
    if (!profile) return;
    if (get("people-profile").hidden) return;
    request(url + "?model=" + profile.id).then(result => {
      if (profile.id !== select.value || lifetime.signal.aborted) return;
      const appearances = result.records.slice().sort((a, b) =>
        Number(!!b.edit.person.representative) - Number(!!a.edit.person.representative));
      records.replaceChildren(node("strong", "出镜记录 · " + appearances.length), ...appearances.map(({ revision, edit }) => {
        const person = edit.person;
        const line = node("p", [person.session || "场次未知", person.look, summary(person), edit.source].filter(Boolean).join(" · "));
        if (revision) {
          const image = document.createElement("img");
          image.alt = person.representative ? "代表照" : "出镜照片";
          if (person.representative) line.prepend(node("strong", "代表照"));
          image.loading = "lazy";
          image.src = "/api/photos/" + revision + "/thumb";
          line.prepend(image);
        }
        return line;
      }));
    }).catch(warn);
  }
  select.onchange = () => { rememberProfile(); showProfile(); };

  async function save(prior, value) {
    if (saving) return;
    if ((value.person ? base : profileBase) !== prior?.version) {
      status.textContent = "记录已变化，未覆盖新标注。";
      return;
    }
    remember();
    const records = value.person ? drafts : profiles;
    const savedKey = value.person ? key() : profileKey;
    const id = prior?.id || records.get(savedKey)?.newID || uid();
    disable(true);
    saving = true;
    status.textContent = "正在提交…";
    try {
      // A new selection cancels reads, never the photographer's committed
      // write. A return to the same frame waits for that receipt.
      const edit = { ...value, id, version: uid(), base: prior?.version };
      const write = queue?.clock ? queue.addMany([{ edit, annotation: item.revision, title: item.name }]) :
        request(url, edit);
      writes.set(item.revision, write);
      try {
        await write;
        records.delete(savedKey);
      } catch (error) {
        const draft = records.get(savedKey);
        if (draft && !prior) draft.newID = id;
        throw error;
      } finally {
        writes.delete(item.revision);
      }
      if (lifetime.signal.aborted) return;
      const updated = queue?.clock ? queue.annotations(page) : await request(url);
      if (lifetime.signal.aborted) return;
      if (value.person) {
        page = updated;
        choose(page.people.find(edit => edit.id === id), true);
      } else {
        // Keep the observed version of the unsaved region.
        page.profiles = updated.profiles;
        models(id);
        showProfile();
      }
      status.textContent = queue?.clock ? "已保存到本机 · 待同步" : value.person ? "此人已保存" : "档案已保存，绑定请保存此人";
      disable(false);
    } catch (error) {
      if (lifetime.signal.aborted) return;
      // A lost acknowledgement may mean a new person already exists. Reload
      // before issuing another creation with a different identity.
      disable(error.status !== 400);
      if (error.status) warn(error);
      else status.textContent = "送达状态未知，请重新打开核对。";
    } finally {
      saving = false;
    }
  }
  get("profile-save").onclick = () => {
    const profile = Object.fromEntries(fields.map(key => [key, get("profile-" + key).value.trim()]));
    if (!profile.cn) { status.textContent = "请填写 CN"; return; }
    save(page.profiles.find(p => p.id === select.value), { profile });
  };
  saveButton.onclick = () => {
    if (editor.disabled || drag) return;
    if (!loaded || !box) { status.textContent = "请在照片上拖框"; return; }
    let observations;
    try { observations = readColors(); } catch (error) { warn(error); return; }
    let decision = current?.person.pose;
    if (moved() && decision) decision = { subject: current.id };
    if (current && !moved() && isSubject(current.person.role) && isSubject(role.value)) {
      if (action.value === "confirm") {
        const labels = tags.value.split(/[,，、]/).map(tag => tag.trim().normalize()).filter(Boolean);
        if (!labels.length || labels.length > 16 || new Set(labels).size !== labels.length ||
            labels.some(label => [...label].length > 40)) {
          status.textContent = "请填写 1–16 个不重复的姿势标签，每个最多 40 字。";
          return;
        }
        decision = { subject: current.id, tags: labels };
      } else if (action.value === "reject") decision = { subject: current.id, tags: [] };
      else if (decision) decision = { subject: current.id };
    }
    const cos = Object.fromEntries(Object.keys(cosFields).map(key => [key, choice(key).value]));
    const tentative = Object.fromEntries(Object.keys(cosFields).map(key =>
      [key, cos[key] ? "" : get("proposal-" + key).value]));
    const model = select.value ? "" : get("proposal-model").value;
    const proposal = model || Object.values(tentative).some(Boolean) || current?.person.proposal ?
      { model, cos: tentative } : undefined;
    save(current, { person: { cos, proposal, pose: decision, colors: observations, frame: page.frame,
      box, model: select.value, role: role.value,
      session: session.value, look: look.value, representative: cover.checked } });
  };
  function point(event) {
    const bounds = canvas.getBoundingClientRect();
    return [(event.clientX - bounds.left) / bounds.width, (event.clientY - bounds.top) / bounds.height]
      .map(n => Math.max(0, Math.min(1, n)));
  }
  canvas.onpointerdown = event => {
    if (!loaded || saving || drag || event.button > 0) return;
    canvas.setPointerCapture(event.pointerId);
    drag = { id: event.pointerId, start: point(event), previous: box };
  };
  canvas.onpointermove = canvas.onpointerup = event => {
    if (!drag || drag.id !== event.pointerId) return;
    const [x, y] = point(event), [l, t] = drag.start;
    box = x === l || y === t ? drag.previous : [Math.min(l, x), Math.min(t, y), Math.max(l, x), Math.max(t, y)];
    if (event.type === "pointerup") {
      if (moved() && !discardColors("调整人物框")) box = drag.previous;
      if (box !== drag.previous) edited();
      drag = null;
    }
    draw();
  };
  canvas.onpointercancel = () => {
    if (drag) { box = drag.previous; drag = null; draw(); }
  };
  async function load() {
    await writes.get(item.revision)?.catch(() => {});
    if (lifetime.signal.aborted) return;
    page = await request(url);
    if (queue?.clock) {
      if (page.frame.split(".")[0] !== item.photo) throw new Error("画面已变化，请联网后核对。");
      page = queue.annotations(page);
    }
    if (lifetime.signal.aborted) return;
    const image = node("img", "");
    image.alt = item.name;
    image.draggable = false;
    image.onload = () => { if (!lifetime.signal.aborted) { loaded = true; disable(false); fit(); } };
    image.onerror = () => { if (!lifetime.signal.aborted) status.textContent = "无法核验当前画面，请刷新"; };
    image.src = "/api/photos/" + item.revision + "/portrait";
    canvas.append(image);
    editor.hidden = false;
    const primary = page.people.filter(edit => edit.person.role === "primary");
    const subjects = primary.length ? primary : page.people.filter(edit => edit.person.role === "secondary");
    const last = selected.get(item.revision);
    choose(last?.frame === page.frame ? page.people.find(edit => edit.id === last.id) :
      subjects.length === 1 ? subjects[0] : undefined);
  }
  load().catch(error => warn(error instanceof TypeError ? new Error("标注未缓存，请联网后核对。") : error));
  function received(edit, latest) {
    if (!page || saving) return;
    const list = edit.person ? page.people : page.profiles;
    const index = list.findIndex(row => row.version === edit.version);
    if (index < 0) return; // a subsequent local revision is already visible
    remember();
    if (latest) {
      list[index] = latest;
      if (edit.person && current?.id === edit.id) choose(latest, true);
      if (edit.profile && select.value === edit.id) { models(edit.id); showProfile(); }
    }
    if (!drafts.has(key()) && !profiles.has(profileKey)) status.textContent = "已同步";
  }
  return { close, remember, received, revision: item.revision };
}
