import { filterEditor, filtersPeople, screenshot } from "./filters.js";
import { folderPicker, viewPicker } from "./views.js";
import { comparePhotos } from "./compare.js";
import { analysisPanel, mannequinPanel, semanticProfiles } from "./analysis.js";
import { faceGroups, FaceFilterError } from "./face-groups.js";
import { peopleEditor } from "./people.js";
import { watchStage, watchHold, watchGestures, watchFrames } from "./gestures.js";
import { previewBatch, batchRows } from "./batch.js";
import { RatingQueue } from "./ratings.js";
import { watchGallery } from "./live.js";
import { sceneEditor, matchesScene } from "./scene.js";
import { accountSettings } from "./settings.js";

const byId = id => document.getElementById(id);
const frames = byId("frames");
const viewer = byId("viewer");
const stage = byId("stage");
const details = byId("details");
const pageSize = 72;
let page = [], items = [], offset = 0, count = 0, index = 0;
const compact = document.defaultView.matchMedia("(max-width: 660px), (max-height: 520px)").matches;
let library = true, immersive = false, magnified = false;
let single = false, full = false, film = !compact;
let pending, inspection, scene, direction = 1;
let snapshot, latest, refreshing, retryLive;
let receipt = 0n;
let unrated = false, advance = false;
let collection = "", collections = new Set();
let activeView, day = "";
const scope = byId("collection");
const history = [];
let offline = false;
let comparison;
const compare = byId("compare");
const panes = byId("comparison");

// Never derive activity from renderPage(), which also handles live updates.
// Send the leading and trailing gestures of each burst without queuing
// pointers, paths, queries or offline events for later replay.
const sendActivity = fetch.bind(globalThis);
let activityTimer, moreActivity = false;
function selecting() {
  if (activityTimer) { moreActivity = true; return; }
  moreActivity = false;
  sendActivity("/api/selection", {
    method: "POST", headers: {"Content-Type":"application/json"},
    body: JSON.stringify({active:true}), keepalive: true,
    signal: AbortSignal.timeout(5000)
  }).catch(() => {});
  activityTimer = win.setTimeout(() => {
    activityTimer = undefined;
    if (moreActivity) selecting();
  }, 350);
}

for (const target of [frames, stage, panes]) {
  target.addEventListener("wheel", e => { if (e.deltaX || e.deltaY) selecting(); }, {passive:true});
  target.addEventListener("gesturechange", selecting, {passive:true});
  target.addEventListener("pointermove", e => {
    if (e.buttons || e.pressure) selecting();
  }, {passive:true});
}
panes.addEventListener("click", selecting);

function trialWorker(serviceWorker) {
  const script = serviceWorker?.controller?.scriptURL;
  return script && new URL(script).searchParams.get("site") !== "2";
}

async function enablePreviews() {
  const { serviceWorker, userAgent, maxTouchPoints } = document.defaultView.navigator;
  if (!serviceWorker) return;
  const tablet = /iPad/.test(userAgent) || (/Macintosh/.test(userAgent) && maxTouchPoints > 1) ||
    (/Android/.test(userAgent) && !/Mobile/.test(userAgent));
  const device = tablet ? "tablet" : /iPhone|iPod|Mobile/.test(userAgent) ? "phone" : "desktop";
  const registered = serviceWorker.register("/offline.js?device=" + device + "&site=2");
  if (serviceWorker.controller && !trialWorker(serviceWorker)) {
    registered.catch(() => {}); // Offline reload of an already controlled page.
    return;
  }
  // Let the first catalog and images pass through the worker too. Never hold
  // the online gallery indefinitely if installation or storage fails.
  const ready = registered.then(() => serviceWorker.ready).then(() => {
    if (!serviceWorker.controller || trialWorker(serviceWorker)) return new Promise(resolve =>
      serviceWorker.addEventListener("controllerchange", resolve, { once: true }));
  });
  await Promise.race([ready, new Promise(resolve => document.defaultView.setTimeout(resolve, 3000))]);
}
// An observation is distinct until its real identity is known. Only the
// selection uses this key. Only edits with a verified photo can be sent.
const keyOf = item => item?.photo ?? item?.revision;
const selected = new Set();

function element(tag, text) {
  const node = document.createElement(tag);
  node.textContent = text;
  return node;
}

function path(item, kind) {
  return "/api/photos/" + item.revision + "/" + kind;
}

// The inspector owns a single visible pane. Temporary tools return to the
// same page, without replacing its inputs or resetting its scroll position.
const inspector = byId("inspector");
const people = peopleEditor(closePane, expireSession, subject => showPane("white-panel",true,subject), () => ratings);
const tabs = byId("photo-tools");
const toolbar = byId("actions");
const sceneDrafts = new Map();
const tagDrafts = new Map();
let marked;
let pane, previousPane;
const onLeave = new Map();
function showPane(id, temporary = false, subject) {
  if (pane === id) return;
  if (pane) {
    byId(pane).hidden = true;
    if (!temporary || pane === "settings-panel") onLeave.get(pane)?.();
  }
  if (previousPane && previousPane !== id) onLeave.get(previousPane)?.();
  previousPane = temporary ? pane : undefined;
  pane = id;
  immersive = false;
  syncPane(subject);
}
function closePane() { showPane(previousPane); }
function dismiss(id) {
  if (pane === id) closePane();
  else if (previousPane === id) {
    onLeave.get(id)?.();
    previousPane = undefined;
  }
}
function syncPane(subject) {
  const item = items[index];
  inspector.hidden = immersive || !pane || (!single && ["details", "white-panel", "people-panel"].includes(pane)) ||
    (!item && ["organizer", "people-panel"].includes(pane));
  if (pane) byId(pane).hidden = inspector.hidden;
  byId("analysis").setAttribute("aria-expanded", String(pane === "analysis-dialog"));
  byId("views").setAttribute("aria-expanded", String(pane === "view-dialog"));
  byId("filter").setAttribute("aria-expanded", String(pane === "semantic"));
  byId("settings").setAttribute("aria-expanded", String(pane === "settings-panel"));
  byId("batch").setAttribute("aria-expanded", String(pane === "batch-dialog"));
  byId("info").setAttribute("aria-pressed", String(pane === "details"));
  byId("people").setAttribute("aria-expanded", String(pane === "people-panel" && !inspector.hidden));
  byId("white").setAttribute("aria-expanded", String(pane === "white-panel"));
  byId("white").hidden = !single;
  byId("organize").setAttribute("aria-expanded", String(pane === "organizer"));
  if (inspector.hidden && tabs.parentElement !== toolbar) toolbar.append(tabs);
  if (!inspector.hidden && tabs.parentElement !== inspector) inspector.prepend(tabs);
  tabs.hidden = immersive || selected.size > 0 || !item;
  people.show(pane === "people-panel" && single ? item : undefined, offline);
  mannequin.show(pane === "white-panel" && single ? item : undefined, offline, subject);
  if (inspected !== item) {
    inspection?.abort();
    inspected = undefined;
  }
  if (scene && item !== scene.item) {
    if (scene.input.value) sceneDrafts.set(scene.item.revision, scene.input.value);
    else sceneDrafts.delete(scene.item.revision);
    scene.panel.remove();
    scene = undefined;
  }
  if (!inspector.hidden && ["details", "people-panel"].includes(pane)) {
    if (!scene) {
      scene = sceneEditor(item, element, editScene);
      scene.input.value = sceneDrafts.get(item.revision) || "";
      scene.update(ratings.marks(item), !writable || item.pending);
    }
    if (pane === "details" && inspected !== item) inspect(item);
    const slot = byId(pane === "details" ? "info-scene" : "whole-photo");
    if (scene.panel.parentElement !== slot) slot.append(scene.panel);
  }
}
byId("settings").onclick = () => pane === "settings-panel" ? closePane() : showPane("settings-panel");
byId("settings-close").onclick = byId("organizer-close").onclick = closePane;
const analysis = analysisPanel(byId, () => ({
  page: items, current: items[index], selected: items.filter(item => selected.has(keyOf(item))), offline, loading: !!pending
}),
  { showPane, closePane, onLeave, expireSession });
const mannequin = mannequinPanel(byId, analysis.openPose, expireSession);
byId("white").onclick = () => {
  if (pane === "white-panel") return closePane();
  if (comparison) compare.click();
  showPane("white-panel");
};
byId("white-close").onclick = closePane;
const filters = filterEditor(byId, conditions => {
  if (selected.size || comparison) return;
  filters.show(conditions);
  const empty = !conditions.include.length && !conditions.exclude.length;
  if (empty && !activeView && !ranked()) describe();
  else describe({ ...(semantic ?? { strictOnly: true }), conditions });
});
byId("filter").onclick = () => pane === "semantic" ? closePane() : showPane("semantic");
byId("filter-close").onclick = closePane;
byId("apply-search").onclick = () => byId("search").click();
byId("search-save").onclick = () => {
  try {
    if (faces.active() || !byId("face-draft").hidden) {
      note.textContent = "人物筛选只用于本次查找。请清除人物后再保存相册。";
      return;
    }
    if (pending || !filters.isApplied(activeRules())) {
      note.textContent = "请先应用筛选，再保存为智能相册。";
      return;
    }
    byId("views").click();
    byId("view-name").focus();
  } catch (error) { note.textContent = error.message; }
};
byId("applied-search").open = !compact;
const note = byId("condition-note");
let semantic, emptyIndex;
function ranked() { return semantic && !semantic.strictOnly; }
const description = byId("description");

const semanticModel = byId("semantic-model");
const modelTitle = profile => profile === semanticProfiles.gemma ? "Gemma 2" : "SigLIP 2 Large";
semanticModel.onchange = () => {
  ++parsing;
  // Changing a model must never resubmit an earlier text, photo or screenshot.
  if (ranked()) {
    const conditions = semantic.conditions;
    describe(conditions && (conditions.include.length || conditions.exclude.length) ?
      { conditions, strictOnly: true } : undefined, true);
  }
  note.textContent = "";
};
function describe(value,keepDraft=false) {
  ++parsing;
  emptyIndex = false;
  refreshAnchor = undefined;
  filters.applied();
  semantic = value && !value.strictOnly ? {...value,profile:semanticProfiles[semanticModel.value]} : value;
  note.textContent = "";
  if (!value && !keepDraft) {
    description.value = "";
    filters.show(activeView?.search);
  }
  byId("coverage").textContent = "";
  const anchor = { open: single, revision: items[index]?.revision };
  page = [];
  count = 0;
  renderPage(0, false);
  loadPage(0, 0, anchor);
}

let parsing = 0;
const whole = byId("whole-description");
whole.onchange = () => { ++parsing; note.textContent = ""; };
byId("search").onclick = async () => {
  selecting();
  const attempt = ++parsing, source = description.value;
  try {
    let characters;
    if (!faces.fileMode() && !whole.checked && globalThis.lumaNeedsCharacters(source)) {
      note.textContent = "正在核对角色名称…";
      const result = await request("/api/people/characters", AbortSignal.timeout(5000));
      if (attempt !== parsing || source !== description.value) return;
      characters = result.characters;
    }
    const text = faces.fileMode();
    const { query, search } = text ? { query: "" } :
      whole.checked ? { query: source.trim() } : globalThis.parseLumaQuery(source, characters);
    const conditions = filters.read();
    const review = !!(search?.include.length || search?.exclude.length);
    const updated = faces.apply(conditions, review);
    if (text) description.value = "";
    if (updated) filters.show(conditions);
    if (review) {
      showPane("semantic");
      conditions.any ||= search.any;
      conditions.include.push(...search.include);
      conditions.exclude.push(...search.exclude);
      filters.show(conditions);
      description.value = query;
      note.textContent = "请核对条件和剩余画面描述，再点搜索。范围含两端，排除始终生效。";
      if (query) {
        const strict = element("button", "仅查条件");
        strict.id = "strict-search";
        strict.onclick = () => {
          try {
            const conditions = filters.read();
            if (!conditions.include.length && !conditions.exclude.length) throw Error("请添加筛选条件");
            faces.accept();
            describe({ conditions, strictOnly: true });
            note.textContent = "只查已应用的条件，本次未使用画面描述。";
          } catch (error) { note.textContent = error.message; }
        };
        note.append(strict);
      }
      return;
    }
    if (!query && !text && faces.active() && (semantic?.reference || semantic?.screenshot || semantic?.pending)) {
      describe({ ...semantic, conditions });
    } else if (query || conditions.include.length || conditions.exclude.length || activeView) {
      describe({ query, conditions, strictOnly: !query });
    } else describe();
  } catch (error) {
    if (attempt === parsing && source === description.value) {
      if (faces.visible()) return faces.note(error.message);
      showPane("semantic");
      note.textContent = error.message;
    }
  }
};
description.oninput = () => { ++parsing; note.textContent = ""; };
description.onkeydown = event => { if (event.key === "Enter" && !event.isComposing) byId("search").click(); };
byId("similar").onclick = () => {
  const reference = items[index]?.revision;
  if (!reference) { note.textContent = "请先选中已分析的照片"; return; }
  try {
    if (description.value.trim()) throw Error("请先拆分条件并清空剩余描述");
    const conditions = filters.read();
    faces.accept();
    selecting();
    describe({ reference, conditions });
    note.textContent = "按当前照片的画面内容排序";
  } catch (error) { note.textContent = error.message; }
};
const paste = byId("paste");
paste.ondrop = paste.onbeforeinput = event => event.preventDefault();
paste.addEventListener("paste", async event => {
  event.preventDefault();
  const before = pending, attempt = ++parsing;
  try {
    if (description.value.trim()) throw Error("请先拆分条件并清空剩余描述");
    const conditions = filters.read();
    const pixels = await screenshot(event.clipboardData);
    if (attempt !== parsing || before !== pending || paste.disabled) return;
    faces.accept();
    selecting();
    describe({ screenshot: pixels, conditions });
    note.textContent = "临时截图 · 清除搜索后释放";
  } catch (error) { if (attempt === parsing) note.textContent = error.message; }
});
byId("gaps").onclick = () => {
  faces.accept();
  describe({ pending: true, conditions: semantic?.conditions });
};
byId("reset-search").onclick = () => { faces.clear(); describe(); };

const faces = faceGroups(byId, request, {
  scoped: () => !!(semantic || day || activeView || collection || unrated || byId("conditions").children.length),
  reapply: () => { selecting(); describe(semantic, true); },
  allPhotos() {
    ++parsing;
    page = [];
    count = offset = 0;
    renderPage(0, false);
    applyView(null);
  },
  discard(message) {
    // Results may no longer be authorized. Never retry as an unfiltered listing.
    refreshing?.abort();
    pending?.abort();
    boundaryRequest?.abort();
    page = [];
    count = offset = 0;
    byId("total").textContent = byId("coverage").textContent = "";
    renderPage(0, false);
    byId("message").textContent = message;
  },
  refine() {
    try {
      const draft = filters.read(), file = faces.fileMode();
      if (faces.apply(draft, true)) filters.show(draft);
      if (file) description.value = "";
      showPane("semantic");
    } catch (error) { faces.note(error.message); }
  }
});
onLeave.set("semantic", faces.cancelDraft);
const folders = folderPicker(byId, request, day => {
  selecting();
  loadPage(0, 0, { day });
});

function selectedDay(anchor) {
  if (anchor?.scope) return anchor.scope.day ?? anchor.scope.activeView?.day ?? "";
  return anchor?.day ?? day;
}

function fetchPage(start, limit, signal, anchor) {
  const folder = selectedDay(anchor);
  const view = anchor?.scope ? anchor.scope.activeView : activeView;
  // Omitted uses the saved day. Empty explicitly clears it for this search.
  const override = folder === (view?.day ?? "") ? undefined : folder;
  const faceGroups = faces.filter();
  const search = anchor?.scope && !anchor.keepSearch ? undefined : semantic;
  if (search || faceGroups) {
    const options = { ...(search || { strictOnly: true }), faceGroups, offset: start, limit,
      collection: anchor?.scope?.collection ?? collection, view: view?.id, unrated: anchor?.scope?.unrated ?? unrated, day: override };
    return faces.search(signal, options);
  }
  return request("/api/photos?offset=" + start + "&limit=" + limit + scopeQuery(anchor?.scope, override) +
    (anchor?.focus ? "&focus=1" : ""), signal);
}

async function request(url, signal, options) {
  const started = Date.now();
  const response = await fetch(url, options ? {
    method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(options),
    cache: "no-store", signal
  } : { signal });
  if (response.status === 401) expireSession();
  if (options?.faceGroups && [400, 403, 409].includes(response.status)) {
    const body = await response.json().catch(() => ({}));
    throw new FaceFilterError(body.state);
  }
  if (!response.ok) throw new Error("NAS 暂时不可用");
  if (options && !signal?.aborted) offline = false;
  if (url.startsWith("/api/photos?") && !signal?.aborted) {
    offline = response.headers.has("X-Luma-Budget");
    ratings.calibrate(win, response, started);
  }
  return response.json();
}

function retry(container, message, action) {
  const button = element("button", "重试");
  button.onclick = action;
  container.replaceChildren(element("span", message), button);
}

function frame(item) {
  const button = document.createElement("button");
  const img = document.createElement("img");
  img.alt = "";
  img.loading = "lazy";
  img.fetchPriority = "low";
  const title = [...(item.evidence || []), item.name].join(" · ");
  const label = element("span", title);
  button.title = title;
  button.append(img, label, element("small", ""));
  const load = () => {
    img.hidden = false;
    label.textContent = title;
    button.onclick = () => {
      selecting();
      if (selected.size && !single) toggleSelection(item);
      else select(items.indexOf(item), true);
    };
    img.src = path(item, "thumb");
  };
  img.onload = () => {
    if (items[index] === item) showThumbnail(item, img);
  };
  img.onerror = () => {
    img.hidden = true;
    label.textContent = "缩略图不可用 · 重试";
    button.onclick = load;
  };
  load();
  return button;
}

function activeRules() {
  return semantic?.conditions ?? activeView?.search;
}

function starFiltered() {
  const rules = activeRules();
  return (activeView?.filter >= 1 && activeView.filter <= 5) ||
    rules && [...rules.include, ...rules.exclude].some(rule => rule.stars);
}

function sceneFiltered() {
  const rules = activeRules();
  return rules && [...rules.include, ...rules.exclude].some(rule => rule.pitch || rule.background);
}

function dynamicSearch() {
  return starFiltered() || sceneFiltered() || semantic && unrated;
}

function inCollection(item, field, onlyUnrated) {
  if (field && !ratings.marks(item)[field]?.present) return false;
  return !onlyUnrated || !item.excluded && ratings.current(item).stars === 0;
}

function eligible(item) {
  if (!inCollection(item, collection, unrated)) return false;
  const stars = ratings.current(item).stars;
  if (starFiltered() && item.excluded) return false;
  const mode = activeView?.filter;
  if (mode >= 1 && mode <= 5 && (stars === null ||
      [false, stars !== 0, stars === 0, stars < 3, stars < 4, stars !== 5][mode])) return false;
  const rules = activeRules();
  if (!rules) return true;
  const dynamic = rule => rule.stars || rule.pitch || rule.background;
  const marks = sceneFiltered() && ratings.marks(item);
  const matches = rule => rule.stars ? (stars === null ? null :
    stars >= (rule.stars._0 ?? 0) && stars <= (rule.stars._1 ?? 5)) : matchesScene(rule, marks);
  if (rules.exclude.some(rule => dynamic(rule) && matches(rule) !== false)) return false;
  const positive = rules.include.filter(dynamic);
  if (!positive.length) return true;
  return rules.any ? item.matchesOtherRule || positive.some(matches) : positive.every(matches);
}

function renderPage(selection, open = single, revision, preserve = false) {
  const previous = items[index], locked = comparison;
  const available = page.filter(eligible);
  for (const photo of selected) if (!available.some(item => keyOf(item) === photo)) selected.delete(photo);
  const pool = open && selected.size ? available.filter(item => selected.has(keyOf(item))) : available;
  let visible = pool;
  if (comparison) {
    if (open) visible = pool.filter(item => keyOf(item) !== keyOf(comparison.reference));
    if (!open || !visible.length || revision === comparison.reference.revision) {
      comparison.close();
      comparison = undefined;
      visible = pool;
    }
  }
  const changed = items.length !== visible.length || visible.some((item, i) => item !== items[i]);
  if (changed) {
    // Reuse decoded thumbnails when a remote edit inserts or removes a match.
    const loaded = new Map(items.map((item, i) => [item, frames.children[i]]));
    frames.replaceChildren(...visible.map(item => loaded.get(item) || frame(item)));
  }
  items = visible;
  const message = byId("message");
  message.hidden = !!items.length;
  message.textContent = items.length ? "" : (faces.active() || semantic || activeView || collection || day) ? "此范围内没有匹配的照片" :
    offline ? "此页没有可离线浏览的照片" : !count ? "还没有入库的照片组" : "本页没有未评分照片";
  if (!items.length && ranked() && emptyIndex) {
    const gaps = element("button", "查看未分析照片");
    gaps.onclick = () => byId("gaps").click();
    message.replaceChildren(element("span", byId("coverage").textContent + "。当前范围尚未建立此模型的索引。"), gaps);
  }
  byId("single").disabled = !items.length;
  const match = items.findIndex(item => item.revision === revision);
  if (preserve && match >= 0 && previous === items[match] && locked === comparison) {
    if (changed) gestures.cancelSwipe(); // A live edit can replace the neighbor mid-stroke.
    index = match;
    update(false);
    if (changed) comparison?.show(items, index);
    return;
  }
  // A live removal may change the selection far above the visible grid.
  select(match >= 0 ? match : Math.max(0, Math.min(selection, items.length - 1)), open, open || !preserve);
}

function reusePage(rows) {
  const previous = new Map(page.map(item => [item.revision, item]));
  return rows.map(item => {
    const observation = previous.get(item.observation);
    if (observation?.pending) return confirmed(observation, item);
    const old = previous.get(item.revision);
    // A candidate can become a confirmed match without changing the photo.
    if (!old || old.photo !== item.photo || old.evidence?.join("\n") !== item.evidence?.join("\n")) return item;
    delete old.matchesOtherRule;
    return Object.assign(old, item);
  });
}

async function loadPage(start = 0, selection = 0, anchor) {
  if (!anchor?.transition) gestures.cancelSwipe();
  boundaryRequest?.abort();
  direction = start < offset && selectedDay(anchor) === day ? -1 : 1;
  refreshing?.abort();
  pending?.abort();
  const controller = pending = new AbortController();
  const message = byId("message");
  if (!anchor?.preserve) {
    message.hidden = false;
    message.textContent = "正在读取 NAS 图库…";
  }
  try {
    const before = receipt;
    const result = await fetchPage(start, pageSize, controller.signal, anchor);
    if (controller.signal.aborted) return;
    if (!result.online) throw new Error("NAS 离线或尚未完成扫描");
    // A legacy server silently ignores the profile and returns unlabelled
    // Large results. Only Large may accept the missing label.
    if ((!anchor?.scope || anchor.keepSearch) && ranked() && (result.profile === undefined ? semantic.profile !== semanticProfiles.semantic :
      result.profile !== semantic.profile)) {
      byId("coverage").textContent = "";
      return retry(message,modelTitle(semantic.profile)+" 搜索模型与服务端不匹配，请更新后重试。",()=>loadPage(start,selection,anchor));
    }
    // A save may finish while a different collection is loading. Re-read that
    // listing, never a description, reference or pasted image.
    if (anchor?.scope && !anchor.keepSearch && !offline && receipt !== before && result.version && BigInt(result.version.journal) < receipt) {
      return loadPage(start, selection, anchor);
    }
    if (!offline && !result.items.length && start) return loadPage(0, 0, anchor?.scope ? anchor : undefined);
    const target = anchor?.scope;
    const locked = anchor?.lock ?? comparison?.reference;
    const matches = target ? item => inCollection(item, target.collection, target.unrated) : eligible;
    if (((target?.unrated ?? unrated) || locked) && !anchor?.revision &&
        !result.items.some(item => matches(item) && (!locked || keyOf(item) !== keyOf(locked)))) {
      const next = start + direction * pageSize;
      if (next >= 0 && next < result.count) return loadPage(next, selection, anchor);
      if (locked) {
        message.textContent = "这个方向没有其他候选照片";
        return;
      }
    }
    // Commit scope and photos together, even after skipping already-rated pages.
    if (target) setView(target, anchor.keepSearch);
    if (day !== selectedDay(anchor)) refreshAnchor = undefined;
    day = selectedDay(anchor);
    folders.select(day);
    folders.refresh(result.version, offline);
    filters.applied(activeRules());
    if (anchor?.lock) lockReference(anchor.lock);
    offset = result.offset ?? start;
    // A cached page excludes photos without local previews, so it needs a
    // fresh listing even when no server edits were made while disconnected.
    snapshot = offline ? undefined : result.version;
    page = anchor?.preserve ? reusePage(result.items) : result.items;
    folders.queued(page, ratings.visible);
    collections = new Set(result.collections || []);
    count = result.count;
    byId("order").textContent = ranked() ? (semantic.pending ? "未分析" : "相似度降序") :
      activeView?.order === "ascending" ? "路径升序" : "路径降序";
    if (ranked()) {
      emptyIndex = !semantic.pending && !count && result.coverage === 0 && result.eligible > 0;
      byId("coverage").textContent = modelTitle(semantic.profile) + " · 覆盖 " + result.coverage + "/" + result.eligible +
        " · 未分析 " + (result.eligible - result.coverage);
    }
    byId("total").textContent = count.toLocaleString() + " 组";
    const restored = anchor?.photo && page.find(item => item.photo === anchor.photo);
    const render = () => renderPage(result.position ?? selection, anchor?.open ?? single,
      restored?.revision ?? anchor?.revision, anchor?.preserve);
    if (anchor?.transition) anchor.transition(render);
    else render();
    if (anchor?.focus || anchor?.restore || !activeView) {
      const status = byId("view-status");
      status.replaceChildren();
      if (activeView) {
        const reason = result.reason === "filtered" ? "上次照片不再符合当前筛选条件" :
          result.reason === "unavailable" || activeView.scope === "mac" ? "上次范围或照片在 NAS 不可见" : "";
        const clear = element("button", "显示全部");
        clear.onclick = () => applyView(null);
        status.append(element("span", [activeView.name || "续选", reason].filter(Boolean).join(" · ")), clear);
      }
    }
  } catch (error) {
    if (!controller.signal.aborted) {
      if (error instanceof FaceFilterError) return faces.invalidate(error);
      retry(message, semantic && !anchor?.scope ? "请检查条件、参考权限和分析覆盖，或确认 NAS 编码器已启用。" : "无法读取图库，请检查 NAS 和入库状态。", () => loadPage(start, selection, anchor));
    }
  } finally {
    if (pending === controller) pending = undefined;
    if (!pending) refresh();
  }
}

function notified(version, connected) {
  latest = version;
  if (!version.online) {
    refreshing?.abort();
    offline = true;
    faces.offline();
    displayRatings();
    syncPane();
    return;
  }
  if ((connected || offline) && !exit.open) resumeRatings();
  refresh();
}

async function refresh() {
  if (!latest?.online || pending || document.body.hidden || faces.invalid()) return;
  const changedPeople = version => !ranked() && filtersPeople(activeRules()) &&
    BigInt(version.people ?? 0) > BigInt(snapshot?.people ?? 0);
  if (snapshot && !offline && BigInt(snapshot.journal) >= BigInt(latest.journal) &&
      BigInt(snapshot.inventory) >= BigInt(latest.inventory) && snapshot.settled === latest.settled &&
      !changedPeople(latest)) return;
  // Let a slow page finish. Fold any further notices into one catch-up.
  if (refreshing && !refreshing.signal.aborted) return;
  const requested = latest;
  win.clearTimeout(retryLive);
  const controller = refreshing = new AbortController();
  const { signal } = controller;
  const timeout = win.setTimeout(() => {
    if (!signal.aborted) {
      controller.abort();
      retryLive = win.setTimeout(refresh, 5000);
    }
  }, 15000);
  try {
    // Rerun ordinary membership filters when a new photo could enter the
    // page. Never resubmit a description, reference or pasted image here.
    let reload = !ranked() && (offline || !snapshot || snapshot.inventory !== latest.inventory ||
      snapshot.settled !== latest.settled || collection || dynamicSearch() || changedPeople(latest));
    let result = reload ? await fetchPage(offset, pageSize, signal) :
      await request("/api/photo-states", signal, page.map(item => item.revision));
    if (!signal.aborted && !reload && !ranked() &&
        (result.version.inventory !== snapshot.inventory || result.version.settled !== snapshot.settled ||
        changedPeople(result.version))) {
      // A scan committed between the socket message and the states read.
      reload = true;
      result = await fetchPage(offset, pageSize, signal);
    }
    if (reload && !signal.aborted && result.count && offset >= result.count) {
      result = await fetchPage(Math.floor((result.count - 1) / pageSize) * pageSize, pageSize, signal);
    }
    await edits; // Finish the current local IndexedDB commit before moving the selection.
    if (signal.aborted || BigInt(result.version.journal) < receipt) return;
    if (!result.version.online || offline) throw Error("offline");
    if (reload) {
      const next = reusePage(result.items);
      // A pending Web edit can still match even when a concurrent change
      // removed the server's row. Never retain one across an inventory change.
      if (ratings.entries.length && snapshot?.inventory === result.version.inventory && !changedPeople(result.version)) {
        const pendingPhotos = new Set(ratings.entries.filter(({ edit }) =>
          edit.field ? edit.field === collection || sceneFiltered() : starFiltered() || unrated).map(({ edit }) => edit.photo));
        page.forEach((item, i) => {
          if (pendingPhotos.has(item.photo) && eligible(item) && !next.some(row => row.photo === item.photo)) next.splice(i, 0, item);
        });
      }
      page = next;
      offset = result.count ? result.offset ?? offset : 0;
      count = result.count + page.length - result.items.length;
      byId("total").textContent = count.toLocaleString() + " 组";
      collections = new Set(result.collections || []);
    } else {
      const states = new Map(result.items.map(item => [item.revision, item]));
      page = page.filter(item => {
        const state = states.get(item.revision);
        if (state?.photo !== item.photo) return false;
        Object.assign(item, state);
        return true;
      });
    }
    snapshot = result.version;
    folders.refresh(snapshot);
    folders.queued(page, ratings.visible);
    const current = page.find(item => keyOf(item) === keyOf(items[index]));
    renderPage(index, single, current?.revision, true);
  } catch (error) {
    if (!signal.aborted && error instanceof FaceFilterError) return faces.invalidate(error);
    if (!signal.aborted && !document.body.hidden) retryLive = win.setTimeout(refresh, 5000);
  } finally {
    win.clearTimeout(timeout);
    if (refreshing === controller) {
      refreshing = undefined;
      if (!signal.aborted && requested !== latest) refresh();
    }
  }
}

function ratio(value) {
  const [a, b = 1] = value.split("/");
  return b && isFinite(a / b) ? Number((a / b).toFixed(2)) : value;
}

let inspected;
function inspect(item) {
  inspected = item;
  inspection = new AbortController();
  const { signal } = inspection;
  const list = document.createElement("dl");
  const heading = element("h3", item.name);
  const close = element("button", "×");
  close.setAttribute("aria-label", "收起照片信息");
  close.onclick = () => byId("info").click();
  const slot = element("div", "");
  slot.id = "info-scene";
  details.replaceChildren(close, heading, element("h4", "拍摄参数 · EXIF"), list, slot, element("h4", "文件副本"));
  if (item.evidence) heading.after(element("p", item.evidence.join("，")));
  details.scrollTop = 0;
  for (const file of item.files) {
    const size = (file.size / 1048576).toFixed(2) + " MB";
    details.append(element("p", file.path), element("small", size));
  }
  readExif(item, list, signal);
}

async function readExif(item, list, signal) {
  list.replaceChildren();
  try {
    const data = await request(path(item, "info"), signal);
    if (signal.aborted) return;
    const rows = [
      ["拍摄时间", data.date], ["相机", data.camera], ["镜头", data.lens],
      ["实际焦距", data.focal && ratio(data.focal) + " mm"],
      ["35 mm 等效焦距", data.equivalent && ratio(data.equivalent) + " mm"],
      ["光圈", data.aperture && "ƒ/" + ratio(data.aperture)],
      ["快门", data.shutter && data.shutter + " s"], ["ISO", data.iso]
    ];
    for (const [label, value] of rows) list.append(element("dt", label), element("dd", value || "—"));
  } catch {
    if (!signal.aborted) retry(list, "无法读取拍摄参数", () => readExif(item, list, signal));
  }
}

let previousPreview, boundaryRequest;
function replacePreview(image, loading) {
  boundaryRequest?.abort();
  const current = stage.querySelector("img:not([hidden])");
  const previous = items[index - direction];
  // Keep at most one decoded neighbor for a reversal, never an original.
  previousPreview = image && !full && previous && current?.complete && current.naturalWidth &&
    current.getAttribute("src") === path(previous, "preview") ? current : undefined;
  for (const old of stage.querySelectorAll("img")) {
    if (old === image) continue;
    old.onload = old.onerror = null;
    // Detaching an image alone does not cancel its download.
    if (!old.complete) old.removeAttribute("src");
  }
  stage.replaceChildren(...[loading, image].filter(Boolean));
}

async function preload(image) {
  const next = index + direction;
  if (next < 0 && !offset || next >= items.length && offset + pageSize >= count) return;
  let item = items[next];
  let boundary;
  if (!item) {
    if (unrated || selected.size || ranked() || faces.active()) return;
    boundary = { step: direction, snapshot };
    const { signal } = boundaryRequest = new AbortController();
    try {
      const start = offset + (next < 0 ? -1 : pageSize);
      const result = await fetchPage(start, 1, signal);
      if (signal.aborted) return;
      item = result.items[0];
      if (snapshot !== boundary.snapshot || result.version?.inventory !== snapshot?.inventory ||
          result.version?.journal !== snapshot?.journal || !item || !eligible(item)) return;
    } catch {
      return; // The next action will request it normally.
    }
  }
  if (!image.isConnected || !item) return;
  const ahead = document.createElement("img");
  ahead.boundary = boundary;
  ahead.hidden = true;
  ahead.alt = "";
  ahead.fetchPriority = "low";
  ahead.onerror = () => ahead.remove();
  stage.append(ahead);
  ahead.src = path(item, "preview");
}

function showThumbnail(item, thumb) {
  const loading = stage.querySelector(".thumbnail");
  if (!loading || loading.firstElementChild || stage.querySelector(".slide")) return;
  if (!thumb?.complete || !thumb.naturalWidth || thumb.getAttribute("src") !== path(item, "thumb")) return;
  // Drawing the decoded frame avoids a second request for a no-store thumbnail.
  const canvas = document.createElement("canvas");
  canvas.width = thumb.naturalWidth;
  canvas.height = thumb.naturalHeight;
  const context = canvas.getContext("2d");
  if (!context) return;
  context.drawImage(thumb, 0, 0);
  loading.replaceChildren(canvas);
}

function show(item) {
  const url = path(item, full ? "full" : "preview");
  const ahead = stage.querySelector("img[hidden]");
  const reuse = [ahead, previousPreview].find(img => img?.getAttribute("src") === url);
  const image = reuse || document.createElement("img");
  image.hidden = false;
  image.alt = item.name;
  image.fetchPriority = "high";
  const ready = reuse && image.complete && image.naturalWidth;
  const loading = ready ? undefined : element("span", "载入中…");
  // A trackpad slide can hand its incoming snapshot back to this placeholder.
  const sliding = stage.querySelector(":scope > canvas");
  if (loading && !full) loading.className = "thumbnail";
  stage.classList.toggle("full", full);
  replacePreview(image, loading);
  if (loading && !sliding) showThumbnail(item, frames.children[index]?.querySelector("img"));
  image.onload = () => {
    image.onload = null;
    loading?.remove();
    if (!full && image.isConnected) preload(image);
    if (full && image.isConnected) {
      stage.scrollLeft = (stage.scrollWidth - stage.clientWidth) / 2;
      stage.scrollTop = (stage.scrollHeight - stage.clientHeight) / 2;
    }
  };
  image.onerror = () => {
    if (image.isConnected) retry(stage, "暂时无法显示照片", () => show(item));
  };
  if (!reuse) image.src = url;
  else if (ready) image.onload();
}

let refreshAnchor;
const ratings = new RatingQueue((photo, rating, field, journal) => {
  if (journal) receipt = BigInt(journal);
  if (journal && snapshot && BigInt(journal) < BigInt(snapshot.journal)) {
    // The queued choice just left IndexedDB. Reveal the newer snapshot.
    folders.queued(page, ratings.visible);
    if (!ranked() && !ratings.entries.length && !pending && (collection || dynamicSearch())) {
      return loadPage(offset, index, { revision: items[index]?.revision, preserve: true });
    }
    return pending ? displayRatings() : renderPage(index, single, items[index]?.revision, true);
  }
  if (field) {
    for (const item of page) if (item.photo === photo) (item.marks ??= {})[field] = rating;
    if (rating.present) collections.add(field);
    if (rating.empty) collections.delete(field);
  } else if (rating) {
    folders.received(photo, rating, journal);
    for (const item of page) if (item.photo === photo) item.rating = rating;
    if (journal && !ratings.entries.length) folders.refresh({ ...snapshot, journal });
  }
  folders.queued(page, ratings.visible);
  const membership = field ? collection === field || sceneFiltered() : starFiltered() || semantic && unrated;
  if (!pending && !ranked() && membership && rating && !ratings.entries.some(row => row.edit.photo)) {
    const anchor = refreshAnchor;
    refreshAnchor = undefined;
    loadPage(anchor?.offset ?? offset, anchor?.index ?? index, anchor ?? { revision: items[index]?.revision, preserve: true });
  }
  if (rating && (unrated || dynamicSearch()) && items.some(item => !eligible(item))) {
    return renderPage(index, single, items[index]?.revision, true);
  }
  displayRatings();
}, reportConflict, expireSession, people.received);

function reportConflict(title) {
  byId("batch-results").hidden = false;
  byId("batch-conflicts").append(element("div", title));
}
byId("batch-dismiss").onclick = () => {
  byId("batch-results").hidden = true;
  byId("batch-conflicts").replaceChildren();
};
let writable = false;
const buttons = [...byId("stars").children];

function confirmed(item, state) {
  if (selected.delete(item.revision)) selected.add(state.photo);
  item.observation = item.revision;
  delete item.pending;
  return Object.assign(item, state);
}

const identifying = new Map();
async function resolveChoices(observation, state) {
  const accepted = await ratings.resolve(observation, state);
  if (accepted === undefined) return;
  for (let i = history.length - 1; i >= 0; i--) {
    const change = history[i];
    if (change.observation !== observation) continue;
    if (!accepted.has(change.id)) history.splice(i, 1);
    else {
      change.photo = state.photo;
      change.revision = state.revision;
      change.previous = accepted.get(change.id).previous;
      delete change.observation;
    }
  }
  displayRatings();
}

function resumeRatings() {
  const observations = new Set(ratings.visible.map(row => row.observation).filter(Boolean));
  for (const observation of observations) {
    const item = page.find(item => (item.observation ?? item.revision) === observation);
    if (item?.photo && !offline) schedule(() => resolveChoices(observation, item));
    else identify(item ?? { pending: true, revision: observation });
  }
  ratings.flush();
}

// Navigation and image decoding never wait for readback. Consecutive edits
// and retried choices share one request for each observation.
function identify(item) {
  if (!item?.pending || offline) return;
  if (identifying.has(item.revision)) return identifying.get(item.revision);
  const observation = item.revision;
  const reading = request(path(item, "identify"), AbortSignal.timeout(60000), {})
    .then(state => {
      if (!state.photo || !Array.isArray(state.rating?.base)) throw Error();
      if (item.pending) confirmed(item, state);
      const listed = page.find(row => row.pending && row.revision === observation);
      if (listed) confirmed(listed, state);
      schedule(() => resolveChoices(observation, item));
    })
    .catch(() => { item.unavailable = true; })
    .finally(() => {
      identifying.delete(observation);
      update(false);
    });
  identifying.set(observation, reading);
  return reading;
}

function displayRatings() {
  analysis.checkRange();
  if (ratings.writeFailed) writable = false;
  items.forEach((item, i) => {
    const stars = ratings.current(item).stars;
    const favorite = ratings.marks(item).favorite?.present;
    const score = frames.children[i].lastChild;
    const label = item.pending && stars === null ? "" :
      (favorite ? "♥ " : "") + (stars === null ? "冲突" : "★".repeat(stars));
    if (score.textContent !== label) score.textContent = label;
  });
  displayMarks(items[index]);
  const item = items[index], current = item && ratings.current(item);
  buttons.forEach((button, stars) => {
    button.disabled = !writable || !current || (item.pending ? offline : current.stars === null);
    button.classList.toggle("lit", stars > 0 && stars <= current?.stars);
    button.setAttribute("aria-pressed", String(stars === current?.stars));
  });
  byId("batch").disabled = !writable;
  byId("undo").title = history.at(-1)?.batch ? "撤销整批修改" : "撤销评分或整理";
  byId("undo").disabled = !writable || !history.length;
  const count = ratings.entries.length;
  const status = !writable ? "队列写入失败 · 暂停修改" :
    item?.pending ? (item.unavailable ? "原片暂不可用" : "正在核对当前照片…") :
    current?.stars === null ? "评分冲突 · 请在 Mac 核对" :
    count && (ratings.sending || ratings.status === "已保存") ? "" : ratings.status;
  byId("sync").textContent = [offline && status !== "离线" && "离线", status, count && "待同步 · " + count]
    .filter(Boolean).join(" · ");
  byId("resend").hidden = !count || ratings.sending;
}

// Serialize rapid keys through the local commit, never through a network wait.
let edits = Promise.resolve();
function schedule(action) {
  if (exit.open || byId("password-save").disabled) return;
  edits = edits.then(() => {
    if (!writable) return;
    return win.navigator.locks ? win.navigator.locks.request("luma2-edits", { mode: "shared" }, action) : action();
  }).catch(() => {
    writable = false;
    displayRatings();
  });
}

function queueChanges(rows) {
  for (const row of rows) if (!row.edit.field && row.edit.photo) {
    row.progress = folders.baseline(page.find(item => item.photo === row.edit.photo));
  }
  return ratings.addMany(rows);
}

async function rate(stars, item, selection) {
  const previous = ratings.current(item);
  if (!selection.observation && previous.stars === null) return;
  const id = crypto.randomUUID().toUpperCase();
  const change = { ...selection, id, expected: id, photo: item.photo, revision: item.revision,
    excluded: item.excluded, previous };
  if (selection.observation) {
    await ratings.addMany([{ edit: { id, stars }, observation: selection.observation, stars, title: item.name }]);
  } else await queueChanges([{ edit: { id, photo: item.photo, base: previous.base, stars }, stars }]);
  history.push(change);
  if (selection.observation) {
    if (item.pending) identify(item);
    else await resolveChoices(selection.observation, item);
  }
  displayRatings();
  if (!eligible(item)) {
    if (items[index] !== item) return renderPage(index, single, items[index]?.revision, true);
    const next = items.slice(index).find(eligible);
    if (!next && offset + pageSize < count && (semantic || activeView && starFiltered())) {
      // Server filtering will shift the first result of the next page into this slot.
      const refill = { offset, index, open: single };
      renderPage(index);
      refreshAnchor = refill;
    } else if (next || offset + pageSize >= count) {
      renderPage(index, single, next?.revision);
    } else {
      const open = single;
      renderPage(index);
      loadPage(offset + pageSize, 0, { open });
    }
  } else if (advance && items[index] === item) {
    move(1);
  }
}

async function undo() {
  const last = history.at(-1);
  if (!last) return;
  selecting();
  const group = [last];
  if (last.batch) {
    for (let i = history.length - 2; i >= 0 && history[i].batch === last.batch; i--) group.push(history[i]);
  }
  // A retried edit may have been accepted and then superseded by another
  // client. Preserve known newer values even during the offline preview.
  if (last.observation) {
    await ratings.discard(ratings.entries.filter(row => row.edit.id === last.id));
  }
  const reversible = group.filter(change => {
    if (change.observation) return false;
    if (!change.batch) return true;
    const item = page.find(item => item.photo === change.photo);
    if (!item) return true; // The server still checks all versions at delivery.
    const state = change.field ? ratings.marks(item)[change.field] : ratings.current(item);
    if (!state || state.base.length === 1 && state.base[0] === change.expected) return true;
    reportConflict(change.title);
    return false;
  });
  const rows = reversible.map(change => {
    const id = crypto.randomUUID().toUpperCase();
    const edit = { id, photo: change.photo, base: [change.expected], undoOf: change.id };
    if (change.field) edit.field = change.field;
    if (change.batch) edit.batch = change.batch;
    return { edit, stars: change.previous.stars, present: change.previous.present, title: change.title };
  });
  if (rows.length) await queueChanges(rows);
  history.splice(-group.length);
  reversible.forEach((change, i) => {
    const prior = history.findLast(row => row.photo === change.photo && row.field === change.field);
    if (prior && change.previous.base.length === 1 && change.previous.base[0] === prior.expected) {
      prior.expected = rows[i].edit.id;
    }
  });
  if (!last.field && (last.previous.stars || last.excluded)) unrated = false;
  const switched = last.day !== day || last.collection !== collection || last.activeView?.id !== activeView?.id;
  if (switched && comparison) {
    comparison.close();
    comparison = undefined;
  }
  if (switched) {
    loadPage(last.offset, last.index, { ...last, restore: true,
      scope: { activeView: last.activeView, collection: last.collection, day: last.day, unrated } });
  } else if (last.offset === offset) {
    renderPage(last.index, last.open, last.revision);
    if (rows.length && !ranked() && dynamicSearch() && items[index]?.revision !== last.revision) refreshAnchor = last;
  }
  else loadPage(last.offset, last.index, last);
}

buttons.forEach((button, stars) => button.onclick = () => {
  // Lock acquisition and earlier IndexedDB writes may outlast this selection.
  const item = items[index];
  const selection = { activeView, collection, day, offset, index, open: single };
  if (item?.pending) selection.observation = item.revision;
  if (item) {
    selecting();
    schedule(() => rate(stars, item, selection));
  }
});
byId("undo").onclick = () => schedule(undo);
byId("advance").onclick = () => {
  advance = !advance;
  update();
};
byId("unrated").onclick = () => {
  unrated = !unrated;
  if (semantic || faces.active()) return loadPage();
  const open = single;
  renderPage(0, single, items[index]?.revision);
  if (!items.length && offset + pageSize < count) loadPage(offset + pageSize, 0, { open });
};
byId("resend").onclick = resumeRatings;
function pauseRefresh() {
  latest = undefined;
  refreshing?.abort();
  win.clearTimeout(retryLive);
}
document.defaultView.addEventListener("pagehide", pauseRefresh);
document.defaultView.addEventListener("offline", () => {
  pauseRefresh();
  offline = true;
  faces.offline();
  displayRatings();
  syncPane();
});
document.defaultView.addEventListener("online", () => {
  offline = false;
  displayRatings();
  syncPane();
  resumeRatings();
});

function toggleSelection(item) {
  if (!selected.delete(keyOf(item))) selected.add(keyOf(item));
  index = items.indexOf(item);
  update();
}

watchHold(frames, event => {
  const frame = event.target.closest("button");
  if (single || !frame || pending || !frame.isConnected) return false;
  setOrganizer(false);
  const position = [...frames.children].indexOf(frame);
  toggleSelection(items[position]);
  return true;
});
byId("select-page").onclick = () => {
  for (const item of items) selected.add(keyOf(item));
  update();
};
byId("pick").onclick = () => {
  if (!single && !pending && !selected.size && items[index]) toggleSelection(items[index]);
};
let batchTargets;
onLeave.set("batch-dialog", () => {
  batchTargets = undefined;
  byId("batch-apply").disabled = true;
});
byId("batch").onclick = async () => {
  if (pane === "batch-dialog") return closePane();
  const picked = items.filter(item => selected.has(keyOf(item)) && eligible(item));
  for (const item of picked) {
    if (!item.pending) continue;
    await identify(item);
    if (item.pending) return reportConflict(item.name + " · 无法核对原片，未做批量修改");
    if (!items.includes(item) || !selected.has(item.photo)) return;
  }
  if (picked.length !== selected.size || !picked.every(item => selected.has(item.photo))) return;
  if (!picked.length) return;
  showPane("batch-dialog");
  batchTargets = new Map(picked.map(item => [item.photo, item.revision]));
  previewBatch(picked, ratings, changes => {
    selecting();
    const entries = batchRows(changes, { activeView, collection, day, offset, index, open: single });
    schedule(async () => {
      await queueChanges(entries.map(entry => entry.row));
      for (const entry of entries) history.push(entry.change);
      selected.clear();
      renderPage(index, false);
    });
  }, closePane);
};
byId("review").onclick = () => renderPage(0, true);
byId("cancel-selection").onclick = () => {
  selected.clear();
  renderPage(index, false, items[index]?.revision);
};

function update(scroll = true) {
  displayRatings();
  const item = items[index];
  const current = offset + (item ? page.indexOf(item) : 0);
  const step = single ? 1 : pageSize;
  byId("position").textContent = count ?
    (Math.floor(current / step) + 1) + " / " + Math.ceil(count / step) : "";
  byId("prev").disabled = !offset && (!single || !index);
  byId("next").disabled = offset + pageSize >= count && (!single || index + 1 >= items.length);
  byId("prev").ariaLabel = single ? "上一张" : "上一页";
  byId("next").ariaLabel = single ? "下一张" : "下一页";
  for (const [id, pressed] of Object.entries({ grid: !single, single: single && !comparison, zoom: full || magnified, film, advance, unrated })) {
    byId(id).setAttribute("aria-pressed", String(pressed));
  }
  const picking = selected.size > 0;
  byId("pick").hidden = single || picking;
  byId("pick").disabled = !items.length;
  if (batchTargets && (selected.size !== batchTargets.size || [...selected].some(photo =>
    !items.some(item => item.photo === photo && item.revision === batchTargets.get(photo))))) dismiss("batch-dialog");
  if (picking || comparison) dismiss("view-dialog");
  byId("selection").hidden = !picking || immersive;
  byId("selected-count").textContent = "已选 " + selected.size + " 张";
  byId("review").hidden = byId("select-page").hidden = single;
  for (const input of document.querySelectorAll("#semantic input, #semantic button:not(#filter-close), #semantic select, #search-box :is(input,button), #applied-rules button, #face-applied button")) {
    input.disabled = picking || !!comparison;
  }
  byId("analysis-current").hidden = !items[index]?.revision;
  byId("faces").disabled = byId("views").disabled = scope.disabled = byId("unrated").disabled = picking || !!comparison;
  folders.disable(picking || !!comparison);
  compare.disabled = !comparison && items.length < 2 && (picking || count <= pageSize);
  compare.setAttribute("aria-pressed", String(!!comparison));
  compare.title = comparison ? "解除锁定" : "锁图对比";
  compare.setAttribute("aria-label", compare.title);
  compare.querySelector("span").textContent = comparison ? "解锁" : "对比";
  stage.hidden = !!comparison;
  panes.hidden = !comparison;
  byId("compare-tools").hidden = !comparison || immersive;
  if (picking) {
    byId("prev").disabled = !single || !index;
    byId("next").disabled = !single || index === items.length - 1;
    byId("position").textContent = single ? (index + 1) + " / " + items.length : "";
  }
  for (const [i, item] of items.entries()) {
    const frame = frames.children[i];
    if (picking && !single) frame.setAttribute("aria-pressed", String(selected.has(keyOf(item))));
    else frame.removeAttribute("aria-pressed");
  }
  byId("zoom").textContent = full || magnified ? "适应" : "原大";
  byId("order").hidden = single;
  byId("tools").hidden = !single;
  viewer.hidden = !single;
  document.querySelector("nav").hidden = immersive;
  byId("library").hidden = immersive || !library;
  byId("sidebar").setAttribute("aria-expanded", String(library));
  byId("info").hidden = !single;
  document.querySelector("footer").hidden = picking || immersive;
  syncPane();
  frames.hidden = single && (!film || immersive);
  frames.classList.toggle("film", single);
  frames.setAttribute("aria-label", single ? "胶片带" : "网格");
  frames.querySelector("[aria-current]")?.removeAttribute("aria-current");
  if (item) {
    const currentFrame = frames.children[index];
    currentFrame.setAttribute("aria-current", "true");
    if (scroll) currentFrame.scrollIntoView({ block: "nearest", inline: "nearest" });
  }
}

function select(i, open, scroll = true) {
  refreshAnchor = undefined;
  if (pending) {
    pending.abort();
    pending = undefined;
    byId("message").hidden = !!items.length;
  } else {
    direction = i < index ? -1 : 1;
  }
  index = i;
  single = open && !!items[index];
  if (!single) immersive = false;
  gestures.reset();
  cancelComparisonGesture();
  if (!comparison) magnified = full = false;
  update(scroll);
  const current = items[index];
  if (current?.pending) win.setTimeout(() => {
    if (current === items[index] && !document.body.hidden) identify(current);
  }, 120);
  if (single) {
    if (comparison) {
      replacePreview();
      comparison.show(items, index);
    } else show(items[index]);
  } else {
    replacePreview();
  }
}

function move(delta, transition) {
  const next = index + delta;
  if (selected.size && (next < 0 || next >= items.length)) return;
  if (next < 0 && !offset || next >= items.length && offset + pageSize >= count) return;
  selecting();
  if (next < 0) return loadPage(offset - pageSize, pageSize - 1, { transition });
  if (next >= items.length) return loadPage(offset + pageSize, 0, { transition });
  if (transition) transition(() => select(next, single));
  else select(next, single);
}

function lockReference(item) {
  dismiss("white-panel");
  magnified = full = false;
  comparison = comparePhotos(panes, item, path, viewerActions);
}

compare.onclick = () => {
  selecting();
  if (comparison) {
    comparison.close();
    comparison = undefined;
    renderPage(index, true, items[index].revision);
  } else if (items.length === 1) {
    const forward = offset + pageSize < count;
    loadPage(offset + (forward ? pageSize : -pageSize), forward ? 0 : pageSize - 1, { lock: items[index] });
  } else {
    lockReference(items[index]);
    renderPage(index, true);
  }
};
function turnPage(step) {
  if (single) return move(step);
  selecting();
  return loadPage(offset + pageSize * step);
}
byId("prev").onclick = () => turnPage(-1);
byId("next").onclick = () => turnPage(1);
byId("grid").onclick = () => {
  selecting();
  if (single && (selected.size || comparison)) renderPage(0, false, items[index].revision);
  else if (single) select(index, false);
};
byId("single").onclick = () => {
  selecting();
  if (comparison) compare.click();
  else if (selected.size) renderPage(0, true, items[index]?.revision);
  else select(index, true);
};
byId("zoom").onclick = () => {
  selecting();
  gestures.reset();
  if (magnified) {
    magnified = false;
    update();
    return;
  }
  full = !full;
  update();
  if (comparison) comparison.zoom(full);
  else show(items[index]);
};
byId("sidebar").onclick = () => {
  library = !library;
  update();
};

function preference(id, className) {
  const control = byId(id);
  const key = "luma2." + id;
  const apply = active => {
    document.documentElement.classList.toggle(className, active);
    control.setAttribute("aria-pressed", String(active));
  };
  try { apply(document.defaultView.localStorage.getItem(key) === "true"); } catch { apply(false); }
  control.onclick = () => {
    const active = control.getAttribute("aria-pressed") !== "true";
    apply(active);
    try { document.defaultView.localStorage.setItem(key, String(active)); } catch { /* Session only. */ }
  };
}
preference("hand", "left");
preference("theme", "light");

byId("film").onclick = () => {
  film = !film;
  update();
};
byId("info").onclick = () => {
  immersive = false;
  showPane(pane === "details" ? undefined : "details");
  update();
};

const viewerActions = {
  organize() {
    if (selected.size || byId("organize").disabled) return;
    immersive = false;
    update();
    setOrganizer(true);
  },
  hide() {
    immersive = !immersive;
    if (immersive && pane === "settings-panel") resetAccount();
    if (immersive) setOrganizer(false);
    update();
  },
  toggleResolution: () => byId("zoom").click(),
  zoom(active) {
    selecting();
    if (active === magnified) return;
    magnified = active;
    byId("zoom").textContent = active ? "适应" : "原大";
    byId("zoom").setAttribute("aria-pressed", String(active));
  },
  move,
  neighbor(step) {
    if (byId(step > 0 ? "next" : "prev").disabled) return null;
    const item = items[index + step];
    const ahead = stage.querySelector("img[hidden]");
    if (!item) {
      if (!pending && !unrated && !selected.size && ahead?.boundary?.step === step &&
          ahead.boundary.snapshot === snapshot) return ahead;
      return;
    }
    if (ahead?.complete && ahead.naturalWidth && ahead.getAttribute("src") === path(item, "preview")) return ahead;
    return frames.children[index + step]?.querySelector("img");
  },
  full: () => full,
  grid: () => byId("grid").click(),
  info() {
    immersive = false;
    if (pane === "details") update();
    else byId("info").click();
  }
};
const gestures = watchStage(stage, viewerActions);
watchFrames(frames);
const cancelComparisonGesture = watchGestures(byId("white-preview"), {
  ...viewerActions,
  zoomed: () => false,
  transform() {},
  hide() {
    if (!byId("white-preview").hidden) viewerActions.hide();
  },
  doubleTap() {
    byId(byId("white-preview").dataset.mode === "pair" ? "white-overlay" : "white-pair").click();
  }
});

document.addEventListener("keydown", event => {
  if (faces.visible() || exit.open || event.altKey || event.isComposing ||
      event.target.matches?.("input, textarea, select, [contenteditable]")) return;
  if (event.key === "Escape" && !inspector.hidden) {
    event.preventDefault();
    closePane();
    return;
  }
  if (!count) return;
  if (selected.size) {
    if (event.key === "Escape" && !single) byId("cancel-selection").click();
    if (event.metaKey || event.ctrlKey || /^[0-5a]$/i.test(event.key)) return;
  }
  if (event.metaKey || event.ctrlKey) {
    if (!event.shiftKey && event.key.toLowerCase() === "z") {
      event.preventDefault();
      schedule(undo);
    }
    return;
  }
  const keys = { a: "advance", g: "grid", e: "single", ...(single && { z: "zoom", i: "info", f: "film", escape: "grid" }) };
  const action = keys[event.key.toLowerCase()];
  if (/^[0-5]$/.test(event.key)) buttons[Number(event.key)].click();
  else if (action) byId(action).click();
  else if (event.key === "ArrowRight") move(1);
  else if (event.key === "ArrowLeft") move(-1);
  else if (event.key === "ArrowUp" || event.key === "ArrowDown") {
    const columns = single ? 1 : document.defaultView.getComputedStyle(frames).gridTemplateColumns.split(" ").length;
    move((event.key === "ArrowUp" ? -1 : 1) * columns);
  } else return;
  event.preventDefault();
});

function setView({ activeView: view, collection: field, unrated: onlyUnrated }, keepSearch) {
  refreshAnchor = undefined;
  if (!keepSearch) {
    semantic = undefined;
    description.value = note.textContent = byId("coverage").textContent = "";
    filters.show(view?.search);
  }
  activeView = view;
  collection = field;
  unrated = onlyUnrated;
  byId("order").textContent = view?.order === "ascending" ? "路径升序" : "路径降序";
}

function applyView(view) {
  loadPage(0, 0, { focus: !!view, scope: { activeView: view, collection: view?.search.collection || "", unrated: false } });
}

viewPicker(() => ({
  temporaryPeople: faces.active() || !byId("face-draft").hidden,
  name: activeView?.name, day: day || undefined, scope: activeView?.scope || "all",
  filter: unrated ? 1 : activeView?.filter ?? 0, order: activeView?.order || "descending",
  search: { ...(semantic?.conditions || activeView?.search || { include: [], exclude: [], any: false }),
    ...(collection && { collection }) },
  photo: items[index]?.photo
}), applyView, { showPane, closePane, onLeave });

function scopeQuery({ activeView: view, collection: field } = { activeView, collection }, folder) {
  const query = view ? "&view=" + encodeURIComponent(view.id) : field ? "&collection=" + encodeURIComponent(field) : "";
  return query + (folder !== undefined ? "&day=" + encodeURIComponent(folder) : "");
}

function collectionName(field) {
  if (field === "favorite") return "收藏";
  return field.startsWith("tag:") ? "标签 · " + field.slice(4) : "普通相册 · " + field.slice(6);
}

scope.onchange = () => {
  const field = scope.value;
  scope.value = collection;
  loadPage(0, 0, { scope: { activeView: null, collection: field, unrated, day }, keepSearch: faces.active() && !!semantic });
};

const kind = byId("mark-kind");
const nameInput = byId("mark-name");
const warning = byId("mark-warning");

function displayMarks(item) {
  if (marked !== item?.photo) {
    if (marked && nameInput.value) tagDrafts.set(marked, { kind: kind.value, name: nameInput.value });
    else tagDrafts.delete(marked);
    marked = item?.photo;
    const draft = tagDrafts.get(marked);
    nameInput.value = draft?.name || "";
    if (draft) kind.value = draft.kind;
    warning.textContent = "";
  }
  byId("people").disabled = !item || offline || !!item.pending;
  const disabled = !writable || !item || item.pending;
  byId("organize").disabled = disabled;
  byId("mark-add").disabled = nameInput.disabled = disabled;
  const fields = ratings.marks(item);
  if (scene && scene.item === item) scene.update(fields, disabled);
  const available = new Set(collections);
  for (const field of Object.keys(fields)) if (fields[field].present) available.add(field);
  if (collection) available.add(collection);
  const all = [...available].sort();
  scope.replaceChildren(...["", ...all].map(field => {
    const option = element("option", field ? collectionName(field) : "全部照片");
    option.value = field;
    return option;
  }));
  scope.value = collection;
  byId("mark-options").replaceChildren(...all.filter(f => f.startsWith(kind.value)).map(field => {
    const option = element("option", "");
    option.value = field.slice(kind.value.length);
    return option;
  }));
  const favorite = byId("favorite");
  favorite.textContent = fields.favorite?.present ? "♥ 已收藏" : "♡ 收藏";
  favorite.setAttribute("aria-pressed", String(!!fields.favorite?.present));
  favorite.disabled = disabled || fields.favorite?.present === null;
  favorite.onclick = () => changeMark(item, "favorite", !fields.favorite?.present);
  const chips = byId("memberships");
  chips.replaceChildren();
  for (const [field, { present }] of Object.entries(fields)) {
    if (present === false || (field === "favorite" && present)) continue;
    const remove = element("button", collectionName(field) + " ×");
    remove.title = "从当前照片移除";
    remove.disabled = disabled;
    remove.onclick = () => changeMark(item, field, false);
    if (present === null) {
      const keep = element("button", "保留");
      keep.disabled = disabled;
      keep.onclick = () => changeMark(item, field, true);
      chips.append(element("span", "冲突"), keep);
    }
    chips.append(remove);
  }
}

function editScene(item, requested, committed) {
  if (item.pending) return;
  const anchor = { activeView, collection, day, offset, index, open: single };
  schedule(async () => {
    // Read through earlier local commits, including rapid taps made offline.
    const marks = ratings.marks(item);
    const changes = [];
    for (const [field, present] of requested(marks)) {
      const previous = marks[field] || { present: false, base: [] };
      if (previous.present === null) return;
      if (previous.present !== present) changes.push({ item, field, previous, present });
    }
    if (!changes.length) return committed?.();
    const entries = batchRows(changes, anchor);
    await ratings.addMany(entries.map(entry => entry.row));
    for (const entry of entries) history.push(entry.change);
    committed?.();
    displayRatings();
    if (sceneFiltered() || changes.some(change => change.field === collection && !change.present)) renderPage(index);
  });
}

function changeMark(item, field, present) {
  if (!item || item.pending) return;
  schedule(async () => {
    const previous = ratings.marks(item)[field] || { present: false, base: [] };
    if (previous.present === present) return;
    const id = crypto.randomUUID().toUpperCase();
    const change = { activeView, collection, day, field, id, expected: id, photo: item.photo, revision: item.revision,
      offset, index, open: single, previous };
    await ratings.add({ id, photo: item.photo, field, present, base: previous.base });
    history.push(change);
    displayRatings();
    if (sceneFiltered() || collection === field && !present) renderPage(index);
  });
}

function setOrganizer(open) {
  if (open) showPane("organizer");
  else if (pane === "organizer") closePane();
}
byId("people").onclick = () => {
  if (pane === "people-panel" && !inspector.hidden) return closePane();
  if (comparison) compare.click();
  if (!single) select(index, true);
  showPane("people-panel");
};
byId("organize").onclick = () => {
  setOrganizer(byId("organizer").hidden);
  if (!byId("organizer").hidden) nameInput.focus();
};
kind.onchange = () => displayMarks(items[index]);
byId("mark-add").onclick = () => {
  const name = nameInput.value.trim().normalize("NFC");
  if (!name || [...name].length > 80 || /[\p{C}\p{Z}]/u.test(name.replaceAll(" ", ""))) {
    warning.textContent = "请使用 1–80 个可见字符";
    return;
  }
  warning.textContent = "";
  changeMark(items[index], kind.value + name, true);
  nameInput.value = "";
};
nameInput.onkeydown = event => {
  if (event.key === "Enter" && !event.isComposing) byId("mark-add").click();
};

const exit = byId("exit");
const leave = byId("leave");
const discard = byId("discard");
const exitError = byId("exit-error");
const win = document.defaultView;
const resetAccount = accountSettings(byId, () => edits, () => {
  notifyLogout();
  expireSession();
}, expireSession);
onLeave.set("settings-panel", resetAccount);
let leaving = false;
win.addEventListener("pagehide", () => {
  win.clearTimeout(activityTimer);
  activityTimer = undefined;
  if (moreActivity) selecting();
});
win.addEventListener("beforeunload", event => {
  if (!leaving && !document.body.hidden && people.dirty()) {
    event.preventDefault();
    event.returnValue = true;
  }
});
let stopWatching;
function expireSession() {
  resetAccount();
  faces.clear();
  replacePreview();
  stopWatching?.();
  pauseRefresh();
  pending?.abort();
  mannequin.show(undefined, true);
  people.show(undefined, true);
  writable = false;
  document.body.hidden = true;
  displayRatings();
  win.navigator.serviceWorker?.controller?.postMessage("luma2-session-expired");
  win.location.replace("/");
}
const skip = byId("skip-check");
skip.onchange = () => { leave.disabled = !skip.checked; };

// Existing tabs must stop showing photos after another tab signs out.
win.addEventListener("storage", event => {
  if (event.key === "luma2.logout" && event.newValue) {
    expireSession();
  }
});
win.addEventListener("pageshow", event => { if (event.persisted) win.location.reload(); });

async function pendingEdits() {
  await edits;
  await ratings.sending;
  if (skip.checked) return [];
  const rows = await ratings.read();
  byId("exit-count").textContent = rows.length + " 项待同步" +
    (people.dirty() ? " · 未保存的人物与档案草稿仅保留在当前标签页，退出会丢弃。" : "");
  byId("discard-row").hidden = !rows.length;
  return rows;
}

let offered = [];
byId("logout").onclick = async () => {
  resetAccount();
  exit.showModal();
  byId("skip-row").hidden = byId("discard-row").hidden = true;
  byId("clear-local").disabled = false;
  byId("exit-count").textContent = "";
  skip.checked = discard.checked = byId("clear-local").checked = false;
  exitError.textContent = "";
  leave.disabled = true;
  try {
    offered = await pendingEdits();
    leave.disabled = false;
  } catch {
    byId("skip-row").hidden = false;
    byId("clear-local").disabled = true;
    exitError.textContent = "无法核对待提交操作，建议恢复站点存储后重试。";
  }
};
byId("cancel-exit").onclick = () => exit.close();
exit.oncancel = event => { if (byId("cancel-exit").disabled) event.preventDefault(); };

async function logout() {
  const clear = byId("clear-local").checked;
  const abandon = discard.checked;
  const rows = await pendingEdits();
  if (rows.length && !abandon) {
    ratings.entries = rows;
    await ratings.flush();
  }
  const remaining = await pendingEdits();
  if (remaining.length && (!abandon || remaining.some(row => !offered.some(old => old.seq === row.seq)))) {
    offered = remaining;
    discard.checked = false;
    exitError.textContent = "仍有待同步操作，请重试或明确放弃。";
    return;
  }
  const response = await fetch(leave.dataset.action, {
    method: "POST", headers: { "X-Luma-Logout": clear ? "clear" : "keep" }, signal: AbortSignal.timeout(15000)
  });
  if (response.status !== 204 && response.status !== 401) throw Error("logout");
  if (abandon) await ratings.discard(remaining);
  if (clear) {
    for (const key of Object.keys(win.localStorage)) if (key.startsWith("luma2.")) win.localStorage.removeItem(key);
  }
  notifyLogout();
  leaving = true;
  win.location.replace("/");
}

function notifyLogout() {
  try {
    win.localStorage.setItem("luma2.logout", crypto.randomUUID());
    win.localStorage.removeItem("luma2.logout");
  } catch { /* Storage may be disabled. The server session has ended. */ }
}

leave.onclick = async () => {
  exitError.textContent = "";
  leave.disabled = byId("cancel-exit").disabled = discard.disabled = skip.disabled = byId("clear-local").disabled = true;
  try {
    if (win.navigator.locks) await win.navigator.locks.request("luma2-edits", logout);
    else await logout();
  } catch {
    exitError.textContent = "退出未完成，请检查网络及本地存储后重试。";
  } finally {
    leave.disabled = byId("cancel-exit").disabled = discard.disabled = skip.disabled = false;
    byId("clear-local").disabled = !byId("skip-row").hidden;
  }
};

async function start() {
  await enablePreviews().catch(() => {});
  if (trialWorker(win.navigator.serviceWorker)) {
    retry(byId("message"), "正在切换到正式图库，请联网后重试。", start);
    return;
  }
  try {
    await ratings.open();
    writable = true;
  } catch {
    displayRatings();
  }
  byId("logout").disabled = false;
  await loadPage();
  if (document.body.hidden) return;
  stopWatching = watchGallery(win, notified, expireSession);
  if (ratings.clock) {
    const check = async () => {
      if (document.hidden || document.body.hidden || exit.open) return;
      resumeRatings();
      try {
        const state = await request("/api/photo-states", AbortSignal.timeout(10000), []);
        if (state.version) notified(state.version, false);
      } catch { /* Keep the cached page and pending edits. */ }
    };
    const interval = win.setInterval(check, 30000);
    document.addEventListener("visibilitychange", check);
    win.addEventListener("online", check);
    win.addEventListener("pagehide", () => win.clearInterval(interval), { once: true });
  }
  resumeRatings();
}

start();
