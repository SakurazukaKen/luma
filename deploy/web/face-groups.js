// Candidate groups belong to this session. They never change model profiles or annotations.
function make(tag, name, text) {
  const node = document.createElement(tag);
  if (name) node.className = name;
  if (text) node.textContent = text;
  return node;
}

function portrait({ revision, box }) {
  const crop = make("span", "face-crop"), img = make("img");
  img.alt = "";
  img.loading = "lazy";
  img.decoding = "async";
  img.fetchPriority = "low";
  img.onerror = () => { crop.textContent = "暂无预览"; };
  img.onload = () => {
    // The box is normalized in the upright photo, not the square thumbnail tile.
    const [x0, y0, x1, y1] = box;
    const w = img.naturalWidth, h = img.naturalHeight;
    const size = Math.min(w, h, 1.65 * Math.max((x1 - x0) * w, (y1 - y0) * h));
    if (!size) return;
    const edge = (full, center) => Math.max(0, Math.min(full - size, full * center - size / 2));
    const percent = length => 100 * length / size + "%";
    Object.assign(img.style, {
      width: percent(w), height: percent(h), opacity: "1",
      left: percent(-edge(w, (x0 + x1) / 2)), top: percent(-edge(h, (y0 + y1) / 2))
    });
  };
  // Query-bearing previews bypass the service worker's offline photo cache.
  img.src = "/api/photos/" + revision + "/thumb?portrait=1";
  crop.append(img);
  return crop;
}

const messages = {
  offline: "NAS 离线，暂时无法查看人物",
  disabled: "人脸分析已停用",
  invalid: "无法应用，请检查所选人物或同框冲突",
  frame: "所选组中有同框的不同人脸，不能合并",
  denied: "所选组合已被否决，不能合并",
  models: "所选组已确认是不同模特，不能合并",
  unavailable: "暂时无法读取人物，请稍后重试",
  stale: "人物分组已更新，请重新选择"
};

export class FaceFilterError extends Error {
  constructor(state, reason) {
    super(messages[reason] || messages[state] || messages.stale);
    this.state = state;
  }
}

const key = value => typeof value === "string" && value.length > 0;
function isMember(value) {
  const box = value?.box;
  return key(value?.id) && key(value.revision) && /^[1-9]\d*$/.test(value.revision) &&
    Array.isArray(box) && box.length === 4 && box.every(n => Number.isFinite(n) && n >= 0 && n <= 1) &&
    box[0] < box[2] && box[1] < box[3];
}
function isGroup(value) {
  return key(value?.id) && typeof value.name === "string" && Number.isSafeInteger(value.count) &&
    value.count > 0 && isMember(value.cover);
}

export function faceGroups(get, request, { reapply, discard, refine, scoped, allPhotos }) {
  const panel = get("face-panel"), grid = get("face-grid"), status = get("face-status");
  const applied = get("face-applied"), preview = get("face-draft");
  const description = get("description"), note = get("face-note");
  const start = get("quick-start"), end = get("quick-end"), rating = get("quick-rating");
  const text = get("quick-text");
  const win = document.defaultView;
  const query = get("face-query"), more = get("face-more");
  const mergeStart = get("face-merge-start"), keep = get("face-keep");
  let merging, ignored = false;
  let quick = false, timer, writing, cancelEdit, detailId, detail, trigger;
  const marked = new Set(), menu = get("face-menu");
  const confirm = get("face-verify"), cover = get("face-cover"), split = get("face-split");
  let reading, version, current, draft, mode = "all";
  const chosen = new Map(), buttons = new Map();

  function chip(group, remove) {
    const button = make("button", "face-chip"), label = group.name || "未命名";
    button.setAttribute("aria-label", "移除" + label);
    button.append(portrait(group.cover), make("span", "", label));
    button.onclick = remove;
    return button;
  }
  function stage(next) {
    draft = next;
    preview.hidden = !draft;
    preview.replaceChildren();
    if (!draft) return;
    const chips = make("div", "face-chips");
    const caption = draft.groups.length ? draft.mode === "all" ? "全部同框" : "任意一人" : "移除人物筛选";
    const cancel = make("button", "", "撤销");
    cancel.onclick = () => stage();
    preview.append(make("small", "", "待应用 · " + caption), cancel, chips);
    for (const group of draft.groups) {
      chips.append(chip(group, () => {
        const groups = draft.groups.filter(g => g !== group);
        stage(groups.length || current ? { ...draft, groups } : undefined);
      }));
    }
  }
  function accept() {
    if (!draft) return;
    current = draft.groups.length ? draft : undefined;
    stage();
    showApplied();
  }
  function showApplied() {
    applied.hidden = !current;
    applied.replaceChildren();
    if (!current) return;
    const clearButton = make("button", "face-remove", "清除人物");
    clearButton.id = "face-remove";
    clearButton.onclick = () => { clear(); reapply(); };
    if (current.error) {
      const choose = make("button", "primary", "重新选择人物");
      choose.onclick = () => get("faces").click();
      applied.append(choose, clearButton);
      return;
    }
    const edit = make("button", "", current.groups.length === 1 ? "人物" : current.mode === "all" ? "全部同框" : "任意一人");
    edit.onclick = () => get("faces").click();
    applied.append(edit);
    for (const group of current.groups) {
      applied.append(chip(group, () => {
        current.groups = current.groups.filter(g => g !== group);
        if (!current.groups.length) current = undefined;
        showApplied();
        reapply();
      }));
    }
    if (current.groups.length > 1) applied.append(clearButton);
  }
  function clearQuestion() {
    confirm.hidden = true;
    get("face-confirm").onclick = null;
    get("face-question").replaceChildren();
  }
  function selection() {
    clearQuestion();
    get("face-history").hidden = quick || !!merging || !!detailId;
    get("face-ignored").hidden = quick || !!merging || !!detailId;
    get("face-ignored").textContent = ignored ? "全部人物" : "已忽略";
    mergeStart.hidden = quick || !!merging || ignored;
    mergeStart.disabled = !version || !!detailId && !detail;
    get("merge-actions").hidden = !merging;
    get("member-actions").hidden = !detailId;
    get("group-actions").hidden = !!detailId || !!merging || ignored;
    get("face-chosen").hidden = !!detailId;
    if (detailId) {
      const count = marked.size;
      get("member-tip").textContent = count ? "已选 " + count + " 张" : "选择一张作为封面，或勾选多张拆分";
      get("member-clear").hidden = !count;
      cover.disabled = count !== 1 || marked.has(detail?.cover.id);
      get("face-ignore-members").disabled = !count;
      split.disabled = !count || count >= detail?.count;
      for (const [id, button] of buttons) button.setAttribute("aria-pressed", String(marked.has(id)));
      return;
    }
    const picks = merging?.others ?? chosen;
    get("face-chosen").replaceChildren(...Array.from(picks.values(), group => chip(group, () => toggle(group))));
    for (const [id, button] of buttons) button.setAttribute("aria-pressed", String(picks.has(id)));
    if (merging) {
      get("merge-apply").hidden = !merging.target;
      get("merge-apply").disabled = !picks.size;
      get("merge-tip").textContent = !merging.target ? "" : picks.size ?
        "已选 " + picks.size + " 组" : "选择同一人的其他组，可多选";
      return;
    }
    get("face-all").setAttribute("aria-pressed", String(mode === "all"));
    get("face-any").setAttribute("aria-pressed", String(mode === "any"));
    get("face-mode").hidden = chosen.size < 2;
    get("face-merge").hidden = quick || chosen.size < 2;
    get("face-tip").textContent = chosen.size ? "已选 " + chosen.size + " 人" : quick ? "可组合多个条件" : "按相似人脸分组，可多选查找同框照片";
    get("face-clear").hidden = !quick && !chosen.size;
    get("face-apply").disabled = !chosen.size && (!quick || !!current?.error);
    scopeButton();
  }
  function scopeButton() {
    get("face-global").hidden = !chosen.size || !(scoped() || start.value || end.value || rating.value || description.value.trim());
  }
  for (const field of [description, start, end, rating]) field.addEventListener("input", scopeButton);
  function toggle(group) {
    const picks = merging?.others ?? chosen;
    if (!picks.delete(group.id)) {
      if (picks.size >= (merging ? 11 : 12)) {
        note.textContent = merging ? "含保留组，一次最多合并 12 组" : "一次最多选择 12 人";
        return;
      }
      picks.set(group.id, group);
    }
    note.textContent = "";
    selection();
  }
  get("face-all").onclick = () => { mode = "all"; selection(); };
  get("face-any").onclick = () => { mode = "any"; selection(); };
  get("face-clear").onclick = () => {
    chosen.clear();
    if (quick) {
      description.value = start.value = end.value = rating.value = "";
      description.oninput();
    }
    selection();
  };
  get("face-apply").onclick = () => get("search").click();
  get("face-global").onclick = () => {
    if (!chosen.size || writing || detailId || merging) return;
    commit();
    allPhotos();
  };
  function commit() {
    stage();
    current = chosen.size ? { version, groups: [...chosen.values()], mode } : undefined;
    close();
    showApplied();
  }
  const fileMode = () => !panel.hidden && text.value === "text";
  function apply(conditions, defer = false) {
    if (panel.hidden) {
      if (!defer) accept();
      return false;
    }
    if (detailId || merging || writing || ignored) throw Error("请返回全部人物后再搜索");
    if (current?.error && !chosen.size) throw current.error;
    const before = conditions.include.length;
    if (start.value && end.value && start.value > end.value) throw Error("结束日期不能早于起始日期");
    if (start.value || end.value) {
      conditions.include.push({ day: { ...(start.value && { _0: start.value }), ...(end.value && { _1: end.value }) } });
    }
    if (rating.value) conditions.include.push({ stars: rating.value === "0" ? { _0: 0, _1: 0 } : { _0: Number(rating.value) } });
    if (fileMode() && description.value.trim()) conditions.include.push({ text: { _0: description.value.trim() } });
    if (defer) {
      stage(chosen.size || current ? { version, groups: [...chosen.values()], mode } : undefined);
      close();
    } else commit();
    return before !== conditions.include.length;
  }
  function clear() {
    stage();
    current = undefined;
    close();
    showApplied();
  }
  function filter() {
    if (current?.error) throw current.error;
    if (current) return { version: current.version, groups: current.groups.map(group => group.id), mode: current.mode };
  }
  function invalidate(error = new FaceFilterError("stale")) {
    if (!current && !draft) return;
    stage();
    current = { error };
    showApplied();
    discard(error.message);
  }
  // Older servers may ignore unknown JSON fields. Never accept a wider page.
  async function search(signal, options) {
    const result = await request("/api/search", signal, options);
    const expected = options.faceGroups, actual = result.faceGroups;
    if (expected && (actual?.version !== expected.version || actual.mode !== expected.mode ||
        !Array.isArray(actual.groups) || actual.groups.length !== expected.groups.length ||
        !expected.groups.every(id => actual.groups.includes(id)))) throw new FaceFilterError(result.state);
    return result;
  }
  // Every edit is bound to the version the user saw. Even a lost reply may
  // mean the write committed. Re-read the directory, never retry the mutation.
  async function save(change, success) {
    if (writing || !version || panel.hidden) return;
    const controller = writing = new AbortController();
    reading?.abort();
    win.clearTimeout(timer);
    panel.inert = true;
    note.textContent = "正在保存…";
    try {
      const result = await request("/api/face-groups", controller.signal, { ...change, version });
      if (controller.signal.aborted) return;
      if (result.state !== "ok") throw new FaceFilterError(result.state, result.reason);
      if (!key(result.version) || !key(result.group) ||
          change.action === "merge" && result.group !== change.groups[0]) throw Error("Unexpected face edit response");
      invalidate();
      resetSelection();
      version = result.version;
      note.textContent = success;
      showDetails(["rename", "deny", "ignore", "restore", "undo"].includes(change.action) ? undefined : result.group);
    } catch (error) {
      if (controller.signal.aborted) return;
      if (error.state === "invalid") {
        selection();
        note.textContent = error.message;
        return;
      }
      invalidate();
      resetSelection();
      note.textContent = error instanceof FaceFilterError ? error.message : "未确认保存，请核对最新分组";
      showDetails();
    } finally {
      if (writing === controller) {
        panel.inert = false;
        writing = undefined;
      }
    }
  }
  const log = get("face-log"), events = get("face-events"), earlier = get("face-log-more");
  const actions = { rename:"改名", cover:"换封面", merge:"合并", split:"拆分", move:"迁移", link:"关联模特",
    ignore:"忽略", restore:"恢复", deny:"否决", undo:"撤销", review:"核对归属" };
  async function history(offset) {
    if (!version || writing) return;
    if (!offset) {
      events.replaceChildren();
      log.showModal();
    }
    earlier.hidden = true;
    reading?.abort();
    const controller = reading = new AbortController();
    try {
      const page = await request("/api/face-groups", controller.signal, {action:"history", version, offset});
      if (controller.signal.aborted || !log.open) return;
      if (page.state !== "ok" || page.version !== version) throw new FaceFilterError(page.state);
      for (const event of page.entries) {
        const row = make("div", "face-event");
        const time = event.at ? new Date(event.at).toLocaleString() : "";
        const title = (actions[event.action] || "操作") + " · " + (event.name || "未命名");
        const label = make("span", "", title);
        label.append(make("small", "", [event.source, time, event.model?.slice(0,8)].filter(Boolean).join(" · ")));
        row.append(label);
        if (event.review) row.append(make("span", "", "待核对 · " + (messages[event.review] || "请核对归属")));
        else if (event.undone) row.append(make("small", "", "已撤销"));
        else if (event.canUndo) {
          const undo = make("button", "face-undo", "撤销");
          undo.onclick = () => {
            log.close();
            save({action:"undo", event:event.id}, "已撤销" + title);
          };
          row.append(undo);
        }
        events.append(row);
      }
      if (!events.childElementCount) events.textContent = "暂无已同步的操作";
      earlier.hidden = !page.more;
      earlier.onclick = () => history(offset + page.entries.length);
    } catch (error) {
      if (controller.signal.aborted) return;
      log.close();
      note.textContent = error.message;
      resetSelection();
      showDetails();
    }
  }
  get("face-history").onclick = () => history(0);
  get("face-log-close").onclick = () => log.close();

  function rename(group, name) {
    cancelEdit?.();
    const editor = make("div", "face-edit");
    const input = make("input"), submit = make("button", "primary", "✓");
    submit.setAttribute("aria-label", "保存名字");
    input.setAttribute("aria-label", "人物组名");
    input.autocomplete = "off";
    input.value = group.name;
    input.placeholder = "输入名字";
    name.hidden = true;
    name.after(editor);
    editor.append(input, submit);
    cancelEdit = () => {
      editor.remove();
      name.hidden = false;
      cancelEdit = undefined;
    };
    submit.onclick = () => {
      const value = input.value.trim().normalize("NFC");
      if (!value || [...value].length > 48) {
        note.textContent = "名字限 1 至 48 个字";
        input.focus();
        return;
      }
      if (value === group.name) return cancelEdit();
      save({ action: "rename", group: group.id, name: value }, "已更新名字");
    };
    input.onkeydown = event => {
      if (event.isComposing) return;
      if (event.key === "Enter") submit.click();
      if (event.key === "Escape") {
        event.stopPropagation();
        cancelEdit();
        name.focus();
      }
    };
    input.focus();
    input.select();
  }
  function ask(message, action) {
    get("face-question").textContent = message;
    get("group-actions").hidden = get("member-actions").hidden = true;
    get("merge-actions").hidden = mergeStart.hidden = true;
    confirm.hidden = false;
    get("face-confirm").onclick = action;
    get("face-cancel").focus();
  }
  get("face-cancel").onclick = selection;
  function beginMerge(target) {
    if (merging) merging.pickerQuery = query.value;
    else merging = { query: query.value, from: detailId, others: new Map() };
    merging.target = target;
    if (target) query.value = "";
    note.textContent = "";
    showDetails();
    get("face-back").focus();
  }
  mergeStart.onclick = () => {
    if (!detail && chosen.size > 1) return get("face-merge").click();
    beginMerge(detail ?? chosen.values().next().value);
  };
  function leaveMerge() {
    if (!merging) return;
    query.value = merging.query;
    const from = merging.from;
    merging = undefined;
    keep.replaceChildren();
    keep.hidden = true;
    return from;
  }
  function cancelMerge() {
    note.textContent = "";
    showDetails(leaveMerge());
    (detailId ? get("face-back") : mergeStart).focus();
  }
  get("merge-cancel").onclick = cancelMerge;
  function askMerge(target, others) {
    if (!target || !others.length) return;
    const groups = [target.id, ...others.map(group => group.id)];
    const name = target.name ? "「" + target.name + "」" : "未命名组";
    ask("将另外 " + others.length + " 组合并到" + name + "？保留该组的名字和封面，其他组名保留为可搜索别名。人工标注不变。",
      () => save({ action:"merge", groups }, "已合并"));
    get("face-question").prepend(portrait(target.cover));
  }
  get("merge-apply").onclick = () => askMerge(merging.target, [...merging.others.values()]);
  get("face-merge").onclick = () => {
    const [target, ...others] = chosen.values();
    askMerge(target, others);
  };
  function heading() {
    const id = detailId;
    get("face-title").textContent = merging ? "合并人脸" : id ? "人脸" : "人物";
    get("face-find").hidden = !!id || quick;
    get("face-back").hidden = !id && !merging;
    get("face-back").textContent = merging ? "‹ 返回" : "‹ 全部人物";
    keep.hidden = !merging;
    keep.replaceChildren();
    if (merging) {
      const { target } = merging;
      if (target) {
        keep.append(portrait(target.cover), make("span", "", "保留 " + (target.name || "未命名")),
          make("small", "", target.count + " 张"), make("small", "", "可能是同一个人 · 按相似度排序"));
      } else keep.textContent = "请选择要保留名字和封面的人物";
    }
    panel.classList.toggle("members", !!id);
  }
  function showDetails(id) {
    detailId = id;
    detail = undefined;
    marked.clear();
    heading();
    resetGrid();
    selection();
    load();
  }
  get("face-back").onclick = () => {
    if (merging && merging.pickerQuery === undefined) return cancelMerge();
    if (merging) {
      query.value = merging.pickerQuery;
      merging.target = merging.pickerQuery = undefined;
      merging.others.clear();
    }
    note.textContent = "";
    showDetails();
  };
  get("face-ignore-members").onclick = () =>
    save({action:"ignore", group:detailId, members:[...marked]}, "已忽略所选人脸");
  get("face-ignored").onclick = () => {
    ignored = !ignored;
    chosen.clear();
    query.value = "";
    note.textContent = "";
    showDetails();
  };
  get("member-clear").onclick = () => { marked.clear(); selection(); };
  cover.onclick = () => save({ action: "cover", group: detailId, member: [...marked][0] }, "已设为封面");
  split.onclick = () => {
    const change = { action: "split", group: detailId, members: [...marked] };
    ask("将选中的 " + marked.size + " 张人脸移到新组，保留原片和人工标注？", () => save(change, "已拆分，正在查看新组"));
  };
  function memberCard(member) {
    const button = make("button", "face-member");
    button.append(portrait(member));
    const isCover = detail.cover.id === member.id;
    if (isCover) button.append(make("span", "face-cover", "封面"));
    button.setAttribute("aria-label", "人脸 " + (buttons.size + 1) + (isCover ? "，当前封面" : ""));
    buttons.set(member.id, button);
    button.onclick = () => {
      if (!marked.delete(member.id)) {
        if (marked.size === 1000) {
          note.textContent = "一次最多拆分 1000 张人脸";
          return;
        }
        marked.add(member.id);
      }
      selection();
    };
    return button;
  }
  function hideMenu() {
    menu.hidden = true;
    menu.replaceChildren();
    trigger?.setAttribute("aria-expanded", "false");
    trigger = undefined;
  }
  function manage(button, group, name) {
    const closing = trigger === button;
    hideMenu();
    if (closing) return;
    trigger = button;
    button.setAttribute("aria-expanded", "true");
    const inspect = make("button", "face-details", "选封面与拆分");
    const edit = make("button", "", "修改名字");
    inspect.onclick = () => { note.textContent = ""; showDetails(group.id); get("face-back").focus(); };
    edit.onclick = () => { hideMenu(); rename(group, name); };
    const merge = make("button", "", "合并人脸");
    merge.onclick = () => beginMerge(group);
    const ignore = make("button", "face-ignore", "忽略整组");
    ignore.onclick = () => save({action:"ignore", group:group.id}, "已忽略整组");
    menu.append(inspect, edit, merge, ignore);
    menu.hidden = false;
    const rect = button.getBoundingClientRect();
    menu.style.left = Math.max(6, Math.min(rect.left, win.innerWidth - menu.offsetWidth - 8)) + "px";
    menu.style.top = Math.min(rect.bottom + 4, win.innerHeight - menu.offsetHeight - 8) + "px";
    inspect.focus({ preventScroll: true });
  }
  function card(group) {
    const tile = make("div", "face-tile");
    const button = make("button", "face-choice");
    const label = group.name || "未命名人物 " + (buttons.size + 1);
    button.setAttribute("aria-label", (merging && !merging.target ? "保留" : "选择") + label);
    button.append(portrait(group.cover));
    buttons.set(group.id, button);
    button.onclick = () => merging && !merging.target ? beginMerge(group) : toggle(group);
    if (ignored) {
      const restore = make("button", "face-restore", "恢复 " + group.count + " 张");
      button.setAttribute("aria-label", "恢复" + label);
      button.onclick = restore.onclick = () => save({action:"restore", group:group.id}, "已恢复人脸");
      tile.append(button, make("span", "face-name", label), restore);
      return tile;
    }
    const manageGroup = !quick && !merging;
    const name = make(manageGroup ? "button" : "span", "face-name", group.name || (manageGroup ? "添加名字" : "未命名"));
    name.title = group.name;
    tile.append(button, name);
    if (!quick) tile.append(make("small", "", group.count + " 张"));
    if (merging?.target) {
      const merge = make("button", "face-quick-merge", "合并");
      merge.onclick = () => askMerge(merging.target, [group]);
      const deny = make("button", "face-deny", "不是同一个人");
      deny.onclick = () => save({action:"deny", groups:[merging.target.id, group.id]}, "已标记为不同的人");
      tile.append(merge, deny);
    }
    if (manageGroup) {
      name.setAttribute("aria-label", group.name ? "修改" + label + "的名字" : "为" + label + " 添加名字");
      name.onclick = () => rename(group, name);
      if (!group.name) name.classList.add("unnamed");
      const tools = make("button", "face-manage", "•••");
      tools.setAttribute("aria-label", "整理" + label);
      tools.setAttribute("aria-expanded", "false");
      tools.onclick = () => manage(tools, group, name);
      tile.append(tools);
    }
    return tile;
  }
  function resetGrid() {
    hideMenu();
    cancelEdit?.();
    buttons.clear();
    grid.replaceChildren();
    get("face-count").textContent = "";
    more.hidden = true;
    get("face-scroll").scrollTop = 0;
  }
  function resetSelection() {
    leaveMerge();
    chosen.clear();
    version = undefined;
    selection();
  }
  async function load(append = false) {
    reading?.abort();
    win.clearTimeout(timer);
    const controller = reading = new AbortController();
    const q = quick ? "" : query.value.trim();
    if (!append) resetGrid();
    const offset = buttons.size, limit = quick ? 8 : 48;
    const data = detailId ? { action: "members", group: detailId, version, offset, limit } :
      { ...(merging?.target ? { action: "similar", group: merging.target.id } : { action: "list" }),
        offset, limit, ...(ignored && {ignored}), ...(q && { q }), ...(version && { version }) };
    more.hidden = true;
    status.textContent = "正在读取人物…";
    try {
      const result = await request("/api/face-groups", controller.signal, data);
      if (controller.signal.aborted) return;
      if (result.state !== "ok") throw new FaceFilterError(result.state, result.reason);
      const { total } = result;
      const groups = detailId ? result.members : result.groups;
      if (detailId && (version !== result.version || !isGroup(result.group) || detailId !== result.group.id ||
          result.group.count !== total)) throw new FaceFilterError("stale");
      if (!key(result.version) || !Number.isSafeInteger(total) || !Array.isArray(groups) ||
          groups.length > limit || !groups.every(detailId ? isMember : isGroup) || total < offset + groups.length ||
          total > offset && !groups.length ||
          new Set([...buttons.keys(), ...groups.map(row => row.id)]).size !== offset + groups.length) {
        throw new FaceFilterError("unavailable");
      }
      if (version && version !== result.version) {
        if (offset || merging) throw new FaceFilterError("stale");
        resetSelection();
        invalidate();
        note.textContent = messages.stale;
      }
      if (merging?.target && groups.some(row => row.id === merging.target.id)) throw new FaceFilterError("stale");
      version = result.version;
      if (detailId) {
        detail = result.group;
        get("face-title").textContent = detail.name || "未命名";
      }
      grid.append(...groups.map(detailId ? memberCard : card));
      selection();
      get("face-count").textContent = total.toLocaleString() + (detailId ? " 张" : " 组");
      status.textContent = total ? "" : q ? "没有找到同名人物" : merging?.target ?
        "没有其他可合并的人物组" : "还没有可用的人脸组";
      more.hidden = quick || buttons.size >= total;
      more.textContent = "加载更多 · " + buttons.size + " / " + total;
      more.onclick = () => load(true);
    } catch (error) {
      if (controller.signal.aborted) return;
      resetGrid();
      detail = detailId = undefined;
      marked.clear();
      resetSelection();
      heading();
      const failure = error instanceof FaceFilterError ? error : new FaceFilterError("unavailable");
      invalidate(failure);
      status.textContent = failure.message;
      more.hidden = false;
      more.textContent = "重新加载";
      more.onclick = () => showDetails();
    }
  }
  query.oninput = event => {
    reading?.abort();
    win.clearTimeout(timer);
    more.hidden = true;
    more.onclick = null;
    if (!event.isComposing) timer = win.setTimeout(() => load(), 200);
  };
  query.onkeydown = event => {
    if (event.key === "Enter" && !event.isComposing) load();
  };
  function close() {
    if (log.open) log.close();
    events.replaceChildren();
    if (writing) invalidate();
    writing?.abort();
    writing = undefined;
    panel.inert = false;
    hideMenu();
    marked.clear();
    detail = detailId = undefined;
    cancelEdit?.();
    reading?.abort();
    win.clearTimeout(timer);
    panel.hidden = true;
    leaveMerge();
    clearQuestion();
    get("face-title").textContent = "人物";
    query.value = "";
    version = undefined;
    description.setAttribute("aria-expanded", "false");
    document.querySelector("main").inert = false;
    start.value = end.value = rating.value = note.textContent = "";
    get("faces").setAttribute("aria-expanded", "false");
    grid.replaceChildren();
    buttons.clear();
    chosen.clear();
    get("face-chosen").replaceChildren();
    get("face-count").textContent = "";
  }
  function revoke(error) {
    if (!panel.hidden) close();
    invalidate(error);
  }
  function place() {
    if (!panel.hidden) panel.style.setProperty("--faces-top", get("library").getBoundingClientRect().bottom + "px");
  }
  function open(compact) {
    if (writing || get("faces").disabled || !panel.hidden && quick === compact) return;
    leaveMerge();
    if (panel.hidden) {
      const previous = draft ?? current;
      version = previous?.version;
      mode = previous?.mode || "all";
      for (const group of previous?.groups || []) chosen.set(group.id, group);
      text.value = get("whole-description").checked ? "whole" : "auto";
    }
    reading?.abort();
    buttons.clear();
    grid.replaceChildren();
    quick = compact;
    ignored = false;
    panel.hidden = false;
    place();
    document.querySelector("main").inert = !quick;
    panel.classList.toggle("quick", quick);
    get("quick-conditions").hidden = !quick;
    get("face-browse").hidden = !quick;
    get("face-find").hidden = quick;
    get("faces").setAttribute("aria-expanded", String(!quick));
    description.setAttribute("aria-expanded", String(quick));
    showDetails();
  }
  get("faces").onclick = () => !panel.hidden && !quick ? close() : open(false);
  get("face-browse").onclick = () => open(false);
  description.addEventListener("focus", () => open(true));
  description.addEventListener("click", () => open(true));
  text.onchange = () => {
    get("whole-description").checked = text.value === "whole";
    get("whole-description").onchange();
  };
  get("quick-more").onclick = refine;
  win.addEventListener("resize", () => { hideMenu(); place(); });
  get("face-scroll").addEventListener("scroll", hideMenu, {passive:true});
  document.addEventListener("click", event => {
    if (trigger && !menu.contains(event.target) && !trigger.contains(event.target)) hideMenu();
    if (panel.hidden || [panel, get("faces"), description, get("search")].some(node => event.composedPath().includes(node))) return;
    close();
  }, true);
  document.addEventListener("keydown", event => {
    if (panel.hidden || event.key !== "Escape" || event.isComposing) return;
    event.preventDefault();
    event.stopImmediatePropagation();
    if (log.open) return log.close();
    if (!confirm.hidden) return selection();
    if (trigger) { trigger.focus(); hideMenu(); return; }
    if (detailId || merging) return get("face-back").click();
    close();
    get("faces").focus();
  });
  get("face-close").onclick = close;
  win.addEventListener("pagehide", clear);
  return {
    offline: () => revoke(new FaceFilterError("offline")), invalidate: revoke,
    clear, apply, accept, fileMode, filter, search,
    cancelDraft: () => stage(), note: message => { note.textContent = message; },
    invalid: () => !!current?.error, visible: () => !panel.hidden, active: () => !!current
  };
}
