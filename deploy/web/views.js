// Keep folder membership independent of the indexed EXIF sort order.
function folderDay(path) {
  const parts = path.split("/");
  if (parts.length < 2) return "根目录";
  if (parts.length > 2 && /^\d{4}$/.test(parts[0]) && /^(?:\d{6}|\d{4}-\d{2}-\d{2})/.test(parts[1])) return parts[1];
  return parts[0];
}

function dateParts(day) {
  const match = /^(?:(\d{4})-?(\d{2})-?(\d{2})|(\d{2})(\d{2})(\d{2}))(.*)$/.exec(day);
  if (!match) return;
  const year = match[1] || "20" + match[4], month = match[2] || match[5], date = match[3] || match[6];
  const parsed = new Date(Date.UTC(+year, +month - 1, +date));
  if (parsed.getUTCFullYear() !== +year || parsed.getUTCMonth() !== +month - 1 || parsed.getUTCDate() !== +date) return;
  return {year, title: month + " 月 " + date + " 日" + match[7], key: year + month + date + match[7]};
}

export function folderPicker(get, request, choose) {
  const panel = get("folders"), list = get("folder-list"), all = get("all-folders");
  const clear = get("clear-folder"), toggle = get("show-folders");
  const legend = get("folder-count-label");
  const selected = document.createElement("span"), selectedCount = document.createElement("small");
  clear.replaceChildren(selected, selectedCount);
  const buttons = new Map([["", all]]);
  let current = "", loaded, requested, totals, version;
  let pending = new Map(), shifts = new Map();

  function show(open) {
    if (!toggle || panel.classList.contains("open") === open) return;
    panel.classList.toggle("open", open);
    toggle.setAttribute("aria-expanded", String(open));
    if (open) (buttons.get(current) ?? all).focus();
  }
  function pick(day) {
    show(false);
    choose(day);
  }
  all.onclick = clear.onclick = () => pick("");
  // An older cached shell may have the desktop panel alone.
  if (toggle) {
    toggle.onclick = () => show(!panel.classList.contains("open"));
    document.addEventListener("click", event => {
      if (!panel.contains(event.target) && !toggle.contains(event.target)) show(false);
    });
    document.addEventListener("keydown", event => {
      if (event.key !== "Escape" || !panel.classList.contains("open")) return;
      event.stopImmediatePropagation();
      show(false);
      toggle.focus();
    });
  }

  function select(day) {
    buttons.get(current)?.removeAttribute("aria-current");
    current = day;
    buttons.get(current)?.setAttribute("aria-current", "true");
    clear.hidden = !day;
    selected.textContent = day;
    selectedCount.textContent = day && totals && Object.hasOwn(totals.folders, day) ? progress(day) : "";
    clear.setAttribute("aria-label", "清除日期筛选 " + day);
  }

  function disable(locked) {
    if (all.disabled === locked) return;
    if (toggle) toggle.disabled = locked;
    clear.disabled = locked;
    if (locked) show(false);
    for (const button of buttons.values()) button.disabled = locked;
  }

  function progress(day) {
    const total = day ? totals.folders[day] : totals.count;
    const rated = day ? totals.ratedFolders?.[day] : totals.rated;
    if (!Number.isInteger(rated)) return total.toLocaleString();
    return (rated + (shifts.get(day) || 0)).toLocaleString() + "/" + total.toLocaleString();
  }

  // A page includes files from every ready copy, even when filtered by one
  // day. Persist only the day keys and the prior scored flag with a queued
  // rating so reopening offline on a different page still shows its effect.
  function baseline(item) {
    if (!item?.photo) return;
    const days = item.files.map(({ path }) => folderDay(path));
    return { inventory: version?.inventory, journal: version?.journal,
      rated: item.rating.stars > 0, days: [...new Set(["", ...days])] };
  }

  function updateCount(day) {
    const button = buttons.get(day);
    if (!button || day && !Object.hasOwn(totals.folders, day)) return;
    const value = progress(day);
    const count = button.querySelector("small");
    if (count.textContent !== value) count.textContent = value;
    if (day && day === current) selectedCount.textContent = value;
  }

  function queued(page, entries) {
    if (!entries.length && !pending.size) return;
    const photos = new Map(page.map(item => [item.photo, item]));
    const next = new Map();
    for (let i = entries.length - 1; i >= 0; --i) {
      const { edit, stars, progress } = entries[i];
      if (edit.field || !edit.photo || next.has(edit.photo)) continue;
      const previous = baseline(photos.get(edit.photo)) ?? pending.get(edit.photo) ?? progress;
      // A newer journal may already include an off-page edit with a lost
      // receipt. Only overlay when we know the score in this snapshot.
      if (previous && previous.inventory === version?.inventory && previous.journal === version?.journal) {
        next.set(edit.photo, { ...previous, stars });
      }
    }
    pending = next;
    recount();
  }

  // The cached folder list may have already counted an edit still queued
  // against an older page. Only adjust a tally with the same known baseline.
  function matchesTotals(change) {
    return totals && change.inventory === totals.inventory && change.journal === totals.journal;
  }

  function recount() {
    const prior = shifts;
    shifts = new Map();
    for (const change of pending.values()) {
      if (!matchesTotals(change)) continue;
      const delta = Number(change.stars > 0) - Number(change.rated);
      for (const day of change.days) shifts.set(day, (shifts.get(day) || 0) + delta);
    }
    if (totals) for (const day of new Set([...prior.keys(), ...shifts.keys()])) {
      updateCount(day);
    }
  }

  function received(photo, state, journal) {
    const change = pending.get(photo);
    if (!change || !matchesTotals(change) || journal && BigInt(totals.journal ?? 0) >= BigInt(journal)) return;
    const delta = Number(state.stars > 0) - Number(change.rated);
    change.rated = state.stars > 0;
    if (!delta || !totals.ratedFolders) return;
    totals.rated += delta;
    for (const day of change.days) {
      if (Object.hasOwn(totals.ratedFolders, day)) totals.ratedFolders[day] += delta;
    }
  }

  async function refresh(snapshot, offline = false) {
    if (!snapshot?.inventory) return;
    version = snapshot;
    // Offline pages and the folder list are cached independently. Revalidate
    // both on reconnect even if the photo page is already up to date.
    const key = [snapshot.inventory, snapshot.settled, snapshot.journal, offline].join("/");
    if (loaded === key || requested === key) return;
    requested = key;
    const result = await request("/api/folders", AbortSignal.timeout(15000)).catch(() => {});
    if (requested !== key) return;
    requested = undefined;
    if (!result?.folders) return;
    loaded = key;
    const previous = totals;
    totals = result;
    recount();
    if (legend) legend.hidden = !Number.isInteger(result.rated);
    updateCount("");
    if (previous?.ratedFolders && totals.ratedFolders && previous.inventory === totals.inventory &&
        previous.settled === totals.settled) {
      // A journal-only update cannot add or remove any date buttons.
      for (const day in totals.ratedFolders) {
        if (previous.ratedFolders[day] !== totals.ratedFolders[day]) updateCount(day);
      }
      return;
    }
    // Keep the actual focused control, scroll anchor and folded years intact
    // while the scanner publishes more ready groups.
    for (const [day, button] of buttons) {
      if (!day || Object.hasOwn(result.folders, day)) continue;
      button.remove();
      buttons.delete(day);
    }
    const groups = new Map();
    for (const group of [...list.children]) {
      if (group.children.length === 1) group.remove();
      else groups.set(group.firstChild.textContent, group);
    }
    for (const day of Object.keys(result.folders).sort().reverse()) {
      const total = progress(day);
      const existing = buttons.get(day);
      if (existing) {
        if (existing.lastChild.textContent !== total) existing.lastChild.textContent = total;
        continue;
      }
      const date = dateParts(day);
      const year = date?.year ?? "其他";
      if (!groups.has(year)) {
        const group = document.createElement("details");
        const label = document.createElement("summary");
        label.textContent = year;
        group.open = true;
        group.append(label);
        groups.set(year, group);
        list.insertBefore(group, [...list.children].find(node =>
          (Number(node.firstChild.textContent) || 0) < Number(year)) || null);
      }
      const button = document.createElement("button"), label = document.createElement("span");
      const count = document.createElement("small");
      count.textContent = total;
      label.textContent = date?.title ?? day;
      button.dataset.sort = date?.key ?? day;
      button.title = day;
      button.disabled = all.disabled;
      button.onclick = () => pick(day);
      button.append(label, count);
      buttons.set(day, button);
      const group = groups.get(year);
      group.insertBefore(button, [...group.children].find(node => node.dataset.sort < button.dataset.sort) || null);
    }
    select(current);
    if (toggle) toggle.hidden = false;
    panel.hidden = false;
  }
  return { select, refresh, disable, queued, received, baseline };
}

// Saved queries contain no page offsets, presentation settings or local filenames.
export function viewPicker(snapshot, apply, { showPane, closePane, onLeave }) {
  const get = id => document.getElementById(id);
  const dialog = get("view-dialog"), warning = get("view-warning");
  const list = get("saved-list"), name = get("view-name");
  const order = get("view-order"), text = get("view-text"), filter = get("view-filter");
  const saveAlbum = get("save-album"), savePosition = get("save-position");
  let request;

  function open(view) {
    closePane();
    apply(view);
  }

  function checkScope(current) {
    saveAlbum.disabled = !!current.temporaryPeople;
    savePosition.disabled = saveAlbum.disabled || !current.photo;
    warning.textContent = current.temporaryPeople ? "人物筛选只用于本次查找。请清除人物后再保存相册或续选位置。" : "";
    return !current.temporaryPeople;
  }

  async function save(album) {
    const current = snapshot();
    if (!checkScope(current)) return;
    if (get("views").disabled || (!album && !current.photo)) return;
    const search = structuredClone(current.search);
    const query = text.value.trim().normalize("NFC");
    if (query) search.include.push({ text: { _0: query } });
    const view = {
      id: crypto.randomUUID().toUpperCase(), order: order.value, filter: Number(filter.value),
      search, scope: current.scope, day: current.day
    };
    if (album) {
      view.name = name.value.trim().normalize("NFC");
      if (!view.name) {
        warning.textContent = "请填写智能相册名称";
        return;
      }
    } else {
      view.photo = current.photo;
    }
    saveAlbum.disabled = savePosition.disabled = true;
    warning.textContent = "正在保存…";
    const attempt = request;
    try {
      const response = await fetch("/api/views", {
        method: "POST", headers: { "Content-Type": "application/json" },
        body: JSON.stringify(view), signal: AbortSignal.timeout(15000)
      });
      if (response.status === 401) location.reload();
      if (!response.ok || (await response.json()).id !== view.id) throw Error();
      if (attempt === request) {
        if (album) name.value = "";
        text.value = "";
        if (!dialog.hidden) open(view);
        else {
          warning.textContent = "已保存";
          saveAlbum.disabled = false;
          savePosition.disabled = !snapshot().photo;
        }
      }
    } catch {
      if (attempt !== request) return;
      warning.textContent = "未确认保存，请检查连接、名称和搜索条件";
      saveAlbum.disabled = false;
      savePosition.disabled = !current.photo;
    }
  }

  saveAlbum.onclick = () => save(true);
  savePosition.onclick = () => save(false);
  get("view-clear").onclick = () => open(null);
  get("view-close").onclick = closePane;
  onLeave.set(dialog.id, () => {
    request?.abort();
    request = undefined;
  });
  get("views").onclick = async () => {
    if (!dialog.hidden) return closePane();
    const current = snapshot();
    checkScope(current);
    filter.value = String(current.filter);
    order.value = current.order;
    const { include, exclude, collection, any } = current.search;
    get("view-summary").textContent = [
      current.name, current.day, collection, include.length + exclude.length ?
        (any ? "任一" : "全部") + " · 已有 " + include.length + " 项条件，排除 " + exclude.length + " 项" : ""
    ].filter(Boolean).join(" · ");
    list.replaceChildren();
    showPane(dialog.id);
    const attempt = request = new AbortController();
    try {
      const response = await fetch("/api/views", { signal: attempt.signal,
        headers: { "X-Luma-Person-Colors": "1", "X-Luma-Scene-Marks": "1", "X-Luma-Person-Poses": "1" } });
      if (response.status === 401) location.reload();
      const { views } = await response.json();
      if (request !== attempt) return;
      for (const view of views) {
        const button = document.createElement("button");
        button.textContent = view.name ? "智能相册 · " + view.name : "继续上次选片";
        button.onclick = () => open(view);
        list.append(button);
      }
    } catch {
      if (attempt === request) warning.textContent = "无法读取共享记录，请检查网络";
    }
  };
}
