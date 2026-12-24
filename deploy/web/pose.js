// Keep retry identity and bridge choice independent of editor gestures.
const PoseVersions = (() => {
  if (globalThis.webkit?.messageHandlers?.posePhotoSAM) return null;
  const bridge = globalThis.webkit?.messageHandlers?.customPoses;
  const fileOnly = globalThis.location?.protocol === "file:" && !bridge && !globalThis.webkit?.messageHandlers?.poseLooks;
  const macLooks = new Map();
  const hairKey = id => "luma2.poseHair.v1."+id;
  let signedOut = false;
  if (!bridge) window.addEventListener("storage",event => {
    if (event.key === "luma2.logout" && event.newValue) signedOut = true;
  });
  let pendingSave;
  async function access(item,shared) {
    if (fileOnly) throw Error("本页仅支持临时编辑");
    if (bridge) return bridge.postMessage(item || {});
    const headers = {"Content-Type":"application/json"};
    if (item && shared) headers["X-Luma-Comparison"] = shared.proof();
    const response = await fetch("/api/poses", {
      signal:shared?.signal, ...(item && {method:"POST", headers, body:JSON.stringify(item)})
    });
    if (!response.ok) {
      if ([401,403,404,409].includes(response.status)) shared?.stop();
      throw Error("姿势库不可用");
    }
    return response.json();
  }
  return {
    local: Boolean(bridge),
    fileOnly,
    forgetRetry() { pendingSave = null; },
    async list(shared) {
      const {poses,hair} = await access(null,shared);
      if (bridge && Array.isArray(hair)) for (const row of hair) macLooks.set(row.id,row);
      return poses;
    },
    // Local appearance belongs only to an acknowledged version. Keep it
    // out of the portable pose and out of its retry data.
    async rememberLook(id,hair,face) {
      if (signedOut || !Object.hasOwn(PoseModel.hairStyles,hair)) return false;
      try {
        if (bridge) {
          const look = {id,hair,...(face && {face})};
          if (!await globalThis.webkit.messageHandlers.poseHair.postMessage(look)) return false;
          macLooks.set(id,look);
        } else window.localStorage.setItem(hairKey(id),hair);
        return true;
      } catch { return false; }
    },
    look(id) {
      if (signedOut || !/^[\dA-F]{8}-(?:[\dA-F]{4}-){3}[\dA-F]{12}$/.test(id)) return;
      if (bridge) return macLooks.get(id);
      try { return {hair:window.localStorage.getItem(hairKey(id))}; }
      catch { return; }
    },
    async save(name, snapshot,shared) {
      // Reuse the immutable ID if acknowledgement was lost.
      if (pendingSave?.name !== name || JSON.stringify(snapshot) !== JSON.stringify(pendingSave.snapshot)) {
        pendingSave = {name,snapshot,id:crypto.randomUUID().toUpperCase()};
      }
      const item = pendingSave;
      const result = await access(item,shared);
      if (result.id !== item.id) throw Error("未收到保存确认");
      if (pendingSave === item) pendingSave = null;
      return item;
    }
  };
})();

// Only the explicit online comparison can request a photo. A reload or a
// history entry has no opener handoff and cannot replay the selection.
function webComparison(stopped) {
  if (globalThis.location?.protocol !== "https:" || location.hash !== "#compare") return;
  const lifetime = new AbortController(), {signal} = lifetime;
  let menu, check, timer;
  function stop(reason) {
    if (signal.aborted) return;
    lifetime.abort();
    clearTimeout(timer);
    menu = check = null;
    stopped(reason);
  }
  addEventListener("pagehide", () => stop(), {signal});
  addEventListener("offline", () => stop(), {signal});
  document.addEventListener("visibilitychange", () => { if (document.hidden) stop(); }, {signal});
  addEventListener("storage", e => { if (e.key === "luma2.logout" && e.newValue) stop(); }, {signal});

  function receive() {
    return new Promise((resolve, reject) => {
      const gallery = window.opener;
      window.opener = null;
      if (!gallery || gallery.location.origin !== location.origin || document.hidden) return reject();
      const timeout = setTimeout(reject,8000);
      function accept(event) {
        if (event.source !== gallery || event.origin !== location.origin) return;
        clearTimeout(timeout);
        removeEventListener("message", accept);
        resolve({menu:event.data,ready:()=>gallery.postMessage("luma-editor-ready",location.origin)});
      }
      addEventListener("message", accept, {signal});
      gallery.postMessage("luma-comparison", location.origin);
    });
  }
  function request(data,surfaceSignal) {
    if (document.hidden || signal.aborted) throw Error();
    return fetch(surfaceSignal ? "/api/pose-surface" : "/api/pose-comparison", {
      method:"POST", cache:"no-store", redirect:"error", signal:surfaceSignal || signal,
      headers:{"Content-Type":"application/json"}, body:JSON.stringify(data)
    });
  }
  async function verify() {
    if (signal.aborted) return false;
    const timeout = setTimeout(stop,3000);
    try {
      const reply = await request(check);
      if (reply.status !== 204 || document.hidden || signal.aborted) throw Error();
      return true;
    } catch {
      stop();
      return false;
    } finally { clearTimeout(timeout); }
  }
  async function poll() {
    if (await verify()) timer = setTimeout(poll,2000);
  }
  async function postMessage(index) {
    // The demo retains only the anonymous permission check, never the
    // menu handles required to ask for a photo or another projection.
    if (index === -2) { menu = null; return; }
    const timeout = setTimeout(stop,15000);
    try {
      let editorLook,ready;
      if (index === -1) {
        ({menu,ready} = await receive());
        index = menu.index;
        editorLook = menu.editorLook;
      }
      const {revision,choices,isSamV4} = menu;
      const response = await request({revision,choice:choices[index].choice,binding:check?.binding});
      const selected = {index,count:choices.length,numbers:choices.map(row => row.number),isSamV4:isSamV4 === true};
      if (response.status === 404) {
        stop("请核对文件权限和共享姿势进度。网页仅支持 JPG、PNG 和配有 JPG 的 RAW。");
      }
      const binding = response.headers.get("X-Luma-Binding");
      if (!binding || (check && check.binding !== binding) || signal.aborted) throw Error();
      check = {revision,binding};
      async function recheck() {
        if (!await verify()) throw Error();
        if (!timer) timer = setTimeout(poll,2000);
      }
      if (response.status === 422) {
        await recheck();
        return {...selected,unavailable:true};
      }
      if (response.status !== 200) throw Error();
      const form = await response.formData();
      const projection = JSON.parse(form.get("projection"));
      const bitmap = await createImageBitmap(form.get("photo"));
      try {
        if (signal.aborted || bitmap.width !== projection.width || bitmap.height !== projection.height) throw Error();
        // A slow transfer or decode can outlive the authorization it began with.
        await recheck();
        const image = document.createElement("canvas");
        image.width = bitmap.width;
        image.height = bitmap.height;
        image.setAttribute("aria-label","已核对的原片画面");
        image.getContext("2d").drawImage(bitmap,0,0);
        return {...projection,...selected,image,character:choices[index].character,editorLook,ready};
      } finally { bitmap.close(); }
    } catch {
      stop();
      throw Error();
    } finally { clearTimeout(timeout); }
  }
  function surface(index) {
    return {request:signal => request({...check,choice:menu.choices[index].choice},signal),verify,stop};
  }
  return {postMessage,verify,signal,stop,surface,proof:() => JSON.stringify(check)};
}

// Character names and display choices are local to the viewer. They are
// deliberately separate from pose snapshots, version sync and photo data.
function characterLooks(get, apply, standalone, currentLook) {
  if (PoseVersions.fileOnly) {
    get("look-toggle").hidden = true;
    get("look-controls").remove();
    return {close(){},edited(){}};
  }
  const key = "luma2.poseLooks.v1";
  const bridge = globalThis.webkit?.messageHandlers?.poseLooks;
  const panel = get("looks"), toggle = get("look-toggle");
  const select = get("character"), input = get("character-name"), status = get("look-status");
  const save = get("save-look"), remove = get("delete-look"), hint = status.textContent;
  const records = new Map();
  let confirming = false, stored, signedOut = false, edited = false, savedLooks = [], selectedName = "";
  let writing, revision = 0;
  function characterName(value) {
    if (typeof value !== "string") return "";
    const name = value.trim().normalize();
    if ([...name].length > 60 || /[\p{C}\p{Z}]/u.test(name.replaceAll(" ","")) ||
        /(?:^|\s|[~:：])\/|(?:^|\s)\.{1,2}\/|\\/.test(name)) return "";
    return name;
  }
  function describe(note=hint) {
    revision++;
    confirming = false;
    selectedName = select.value;
    const selected = select.value && select.value === characterName(input.value);
    save.textContent = selected ? "更新搭配" : "保存搭配";
    remove.disabled = !selected;
    remove.textContent = "删除";
    status.textContent = note;
  }
  function choose(name) {
    const look = records.get(name);
    const applied = look && apply(look);
    if (applied === null) {
      select.value = selectedName;
      describe("当前动作无法使用此搭配，已保留原搭配。");
      return false;
    }
    select.value = input.value = look ? name : "";
    describe(look && !applied ? "原搭配不可用，已临时采用默认外形或发型" : hint);
    return true;
  }
  function useCharacter(name) {
    if (!PoseModel.editableSAM) return choose(name);
    const look = records.get(name);
    if (look?.figure === "sam" && savedLooks.filter(row => row.name === name).length === 1) return choose(name);
    // Older versions also saved their default figure. Keep the hairstyle
    // without selecting or overwriting that original character preset.
    choose("");
    const saved = PoseModel.savedLook(savedLooks,name);
    if (saved) {
      apply({figure:"sam",hair:saved.hair});
      describe("已沿用角色发型，选择角色可恢复原搭配");
    } else apply();
  }
  function append(look) {
    if (!records.has(look.name)) {
      const option = document.createElement("option");
      option.value = option.textContent = look.name;
      select.append(option);
    }
    records.set(look.name,look);
  }
  function load(saved) {
    const entries = saved.looks.slice(0,256);
    // Preserve duplicate names for the subject match, separately from the
    // editable map which keeps only the last row for each name.
    savedLooks = entries.map(look => ({name:characterName(look?.name),figure:look?.figure,hair:look?.hair,
      ...(bridge && look?.figure === "sam" && typeof look.face === "string" && {face:look.face})}));
    records.clear();
    select.replaceChildren(select.options[0]);
    for (const look of savedLooks) {
      if (!look.name || typeof look.figure !== "string" || typeof look.hair !== "string") continue;
      append(look);
    }
  }
  // Several comparison tabs can share the same store. Merge unrelated
  // changes before writing, even when the storage event is still queued.
  function refreshBrowser() {
    if (signedOut) return false;
    if (bridge) return true;
    try {
      const raw = window.localStorage.getItem(key);
      if (raw === stored) return true;
      if (!raw) return !stored;
      const active = select.value, before = records.get(active);
      load(JSON.parse(raw));
      stored = raw;
      const after = records.get(active);
      if (before && (after?.figure !== before.figure || after?.hair !== before.hair)) {
        select.value = "";
        describe("另一页已修改该搭配，请重新选择角色");
        return false;
      }
      select.value = active;
      return true;
    } catch {
      // Storage may be disabled. The page still permits temporary looks.
      return stored == null;
    }
  }
  function store(name,edit={}) {
    const requested = ++revision;
    const write = () => persist(name,edit,requested);
    if (!bridge) return write();
    // Each bridge call replaces the entire library. Rebase this one edit
    // on the acknowledged rows after the preceding write has settled.
    const result = writing ? writing.then(write) : write();
    writing = result;
    result.then(() => { if (writing === result) writing = null; });
    return result;
  }
  async function persist(name,{look,drop},requested) {
    const next = new Map(records);
    if (look) next.set(name,look);
    if (drop) next.delete(drop);
    const state = {selected:next.has(name) ? name : "",looks:[...next.values()]};
    try {
      // On Mac the list is also the source for automatic subject matches.
      // Only expose a changed row once the local library accepts it.
      if (bridge && !await bridge.postMessage(state)) throw Error();
      if (look) append(look);
      if (drop) {
        records.delete(drop);
        [...select.options].find(option => option.value === drop)?.remove();
      }
      if (requested === revision && (look || drop)) {
        select.value = input.value = name;
        describe("已保存到本机");
      }
      if (!bridge) {
        const raw = JSON.stringify(state);
        window.localStorage.setItem(key,raw);
        stored = raw;
      }
      savedLooks = state.looks;
    } catch {
      if (!bridge) status.textContent = "无法保存到本机，搭配仅在本页有效";
      else if (requested === revision) describe(drop ? "删除失败，已保留原搭配，请重试" :
        "无法保存到本机，当前选择未保存，请重试");
    }
  }
  const controls = get("look-controls");
  function display(open) {
    if (open) panel.append(controls);
    else controls.remove();
    panel.hidden = !open;
    if (confirming) describe();
    toggle.setAttribute("aria-expanded",open);
  }
  display(false);
  if (!bridge) window.addEventListener("storage",event => {
    if (event.key === key && event.newValue) return refreshBrowser();
    if (event.key !== "luma2.logout" || !event.newValue) return;
    signedOut = true;
    stored = null;
    savedLooks = [];
    display(false);
    records.clear();
    select.replaceChildren();
    input.value = "";
    toggle.disabled = true;
    apply();
  });
  toggle.onclick = () => {
    if (panel.hidden) refreshBrowser();
    display(panel.hidden);
  };
  // Remove even the options and draft from the document, keeping the
  // viewport used by single-view PNG exports at precisely the same size.
  get("export").addEventListener("click",() => {
    if (panel.hidden) return;
    panel.style.height = panel.getBoundingClientRect().height+"px";
    controls.remove();
  });
  get("export-panel").addEventListener("close",() => {
    panel.style.removeProperty("height");
    if (!panel.hidden) display(true);
  });
  input.oninput = () => describe();
  input.onkeydown = e => { if (e.key === "Enter" && !e.isComposing) save.click(); };
  select.onchange = () => {
    if (!refreshBrowser()) return;
    if (!choose(select.value)) return;
    return store(select.value);
  };
  save.onclick = () => {
    if (!refreshBrowser()) return;
    const name = characterName(input.value);
    if (!name) {
      status.textContent = "请填入 1–60 个可见字符，勿填路径";
      return input.focus();
    }
    if (!records.has(name) && records.size >= 256) {
      status.textContent = "最多保存 256 套搭配，请先删除不用的搭配";
      return;
    }
    if (records.has(name) && name !== select.value) {
      status.textContent = "已有同名搭配，请先在列表中选中";
      return select.focus();
    }
    return store(name,{look:{name,...currentLook()}});
  };
  remove.onclick = () => {
    if (!refreshBrowser()) return;
    if (!confirming) {
      revision++;
      confirming = true;
      remove.textContent = "确认删除";
      status.textContent = "再点一次删除搭配，保留当前白模";
      return;
    }
    return store("",{drop:select.value});
  };
  async function restore() {
    try {
      toggle.disabled = true;
      if (!bridge) stored = window.localStorage.getItem(key);
      const saved = bridge ? await bridge.postMessage({}) : JSON.parse(stored);
      if (saved) {
        load(saved);
        if (standalone && !edited && !signedOut) useCharacter(characterName(saved.selected));
      }
    } catch {
      status.textContent = "无法读取本机搭配";
    } finally {
      toggle.disabled = get("figure").disabled;
    }
  }
  return {
    ready:restore(),
    savedHair(character) {
      const name = characterName(character);
      const look = PoseModel.savedLook ? PoseModel.savedLook(savedLooks,name) : records.get(name);
      return look?.hair;
    },
    close() { display(false); },
    forget() {
      display(false);
      choose("");
    },
    subject(character) {
      const name = characterName(character);
      useCharacter(name);
      if (!records.has(name)) {
        apply();
        input.value = name;
      }
    },
    edited() {
      edited = true;
      describe("切换角色前请保存想保留的搭配");
    }
  };
}

function perspectiveControls(get,adjust,redraw) {
  const panel = get("lens-panel"), slider = get("lens-range");
  if (!panel || !slider) return;
  const reading = get("lens-reading"), reset = get("lens-reset"), exportNote = get("lens-export-note");
  const presets = panel.querySelectorAll("[data-focal]");
  let adjusting = false;
  function finish() {
    if (!adjusting) return;
    adjusting = false;
    redraw();
  }
  slider.oninput = () => {
    adjusting = true;
    adjust(Number(slider.value));
  };
  for (const event of ["change","blur","pointerup","pointercancel"]) slider.addEventListener(event,finish);
  window.addEventListener("blur",finish);
  // Activating another control can interrupt a drag before change fires.
  document.addEventListener("click",finish,true);
  for (const button of presets) button.onclick = () => adjust(Number(button.dataset.focal));
  reset.onclick = () => adjust();
  return {
    get adjusting() { return adjusting; },
    show(manual,exif,mesh,hidden) {
      panel.hidden = hidden;
      if (hidden) adjusting = false;
      const source = exif ? "EXIF" : mesh ? "估算" : "正交";
      const value = manual ?? exif ?? (mesh ? PoseModel.filmDiagonal : undefined);
      const mm = value ? Number(value.toFixed(2))+" mm" : "";
      const text = mm ? (manual ? "手调" : source)+" "+mm : source;
      if (exportNote) exportNote.hidden = !value || mesh;
      reading.textContent = text;
      reset.textContent = exif ? "恢复 EXIF" : "恢复"+source;
      reset.title = "只恢复焦距，保留视角和缩放";
      const position = String(Math.round(value ?? 50));
      if (slider.value !== position) slider.value = position;
      slider.setAttribute("aria-valuetext",text);
      for (const button of presets) button.setAttribute("aria-pressed",Number(button.dataset.focal)===value);
    }
  };
}

const PoseViewer = (() => {
  const canvas = document.querySelector("canvas");
  const ctx = canvas.getContext("2d");
  const samPhoto = globalThis.webkit?.messageHandlers?.posePhotoSAM;
  const get = id => document.getElementById(id);
  function unavailable() {
    for (const id of ["edit","export","independent","save-pose"]) get(id).disabled = true;
    document.body.className = "stopped";
    const notice = get("stop-comparison");
    notice.querySelector("h2").textContent = "无法打开三维人体白模";
    get("stop-reason").textContent = samPhoto ? "SAM 网格显示资源不可用。" : "标准 SAM 造型资源不可用。";
    notice.querySelector("p:last-of-type").textContent = "请检查白模资源是否完整，更新后重新打开。";
    get("close-comparison").onclick = () => window.close();
    notice.hidden = false;
    return {snapshot:null};
  }
  delete document.body.dataset.loading;
  // A failed classic script can leave PoseModel declared but uninitialized.
  try {
    const required = document.documentElement.dataset.editableSam === "required";
    if (samPhoto) {
      if (!PoseModel.surfacePreview || !PoseModel.surfaceFrame) return unavailable();
    } else if (PoseModel.editableSAMInvalid || required && PoseModel.editableSAM !== true) return unavailable();
  } catch { return unavailable(); }
  const directions = document.querySelectorAll("[data-view]");
  const {presets} = PoseModel;
  const pointers = new Map();
  const main = document.querySelector("main"), subject = get("subject");
  const picture = get("photo-frame"), focusSubject = get("focus-subject");
  const photoStatus = get("photo-status"), photoEvidence = get("photo-evidence");
  const wholeBody = get("whole-body");
  const surfaceButton = get("surface"), surfaceStatus = get("surface-status");
  const surfaceEdit = get("surface-edit");
  const gaze = get("surface-gaze");
  let followGaze = false;
  gaze.onclick = () => {
    if (!surface?.styled) return;
    gaze.setAttribute("aria-pressed",followGaze = !followGaze);
    update({});
  };
  const relativeAngles = {front:"原角度",left:"左转",back:"半圈",right:"右转"};
  const defaultAngles = new Map([...directions].map(button => [button,button.textContent]));
  let surface, previousView;
  let estimate, framed = false, focused = false, whole = false;
  canvas.addEventListener("contextmenu",event => {
    if (surface?.mesh) event.preventDefault();
  });
  const tools = get("overlay-tools"), opacity = get("figure-opacity"), peek = get("peek-original");
  let holding;
  let pan = false;
  let pending = false;

  const clamp = (n, min, max) => Math.max(min,Math.min(max,n));
  let editing = false, drag;
  const target = get("edit-target"), guide = get("edit-guide");
  const figure = get("figure"), hair = get("hair"), face = get("face");
  let render;
  let view = {...presets.front,zoom:1,panX:0,panY:0,ground:false,background:"dark"};
  const lens = perspectiveControls(get,value=>{
    if (canvas.hidden) return;
    const before = whole && !surface?.mesh && wholeCamera();
    setFocal(value);
    if (before) {
      // Refit the optical view, keeping the user's relative zoom and pan.
      const next = wholeCamera();
      next.zoom *= view.zoom/before.zoom;
      return update(next);
    }
    setAlignment(framed);
    update({});
  },()=>update({}));
  // An absent override lets the native renderer use its own photo camera.
  // The standard rig instead receives the focal length and principal point
  // of the current photo aperture. Only its focal length is adjustable.
  const defaultFocal = () => surface?.mesh ? undefined : estimate?.focal35;
  const manualFocal = () => view.focal35 === defaultFocal() ? undefined : view.focal35;
  function photoFocal({focal35}) {
    return lens && PoseModel.validFocal35(focal35) ? focal35 : undefined;
  }
  function setFocal(value=defaultFocal()) {
    // Selecting the photo's own preset restores its native projection.
    if (surface?.mesh && value === estimate?.focal35) value = undefined;
    if (value === undefined) delete view.focal35;
    else view.focal35 = value;
    lens?.show(manualFocal(),estimate?.focal35,!!surface?.mesh,canvas.hidden);
  }
  function clearOptics() {
    delete view.lensScale;
    delete view.lensX;
    delete view.lensY;
    setFocal();
  }

  if (samPhoto) return openSAMPhoto();

  let body = PoseModel.demo();
  let initial = body, sources = provenance(body, {}, "demo");
  let manual = [], mirrored = false, evidence = {};
  const targetLabels = Object.fromEntries([...target.options].filter(o => o.value).map(o => [o.value,o.textContent]));
  const swap = key => key.replace(/^(left|right)/,side => side === "left" ? "right" : "left");
  const flip = map => Object.fromEntries(Object.entries(map).map(([k,v]) => [swap(k), v]));
  // These values are replaced on each edit. The initial pose, camera,
  // comparison photo and version name stay outside the undo history.
  const past = [], future = [];
  const current = () => ({body,sources,manual,mirrored,evidence});
  function clearEdits() {
    cancelGesture();
    input.value = "";
    target.value = "";
    past.length = future.length = 0;
    get("pose-undo").disabled = get("pose-redo").disabled = true;
  }
  // A pose from an earlier version or another figure can be valid but
  // impossible to draw on this rig. Keep both history stacks intact until
  // the complete candidate (including its visibility and turn) is ready.
  function applyEdit(next,action,{from,to=past,prepared}={}) {
    try { prepared ??= prepareFigure(next.body,next); }
    catch {
      status.textContent = "当前体型无法"+action+"，已保留原动作。";
      return update({});
    }
    to.push(current());
    if (from) from.pop();
    else {
      if (past.length > 50) past.shift();
      future.length = 0;
    }
    ({sources,manual,mirrored,evidence} = next);
    change(next.body,prepared);
  }
  function step(from,to) {
    if (!editing || !from.length || get("export-panel").open) return;
    cancelGesture();
    applyEdit(from.at(-1),from === past ? "撤销" : "重做",{from,to});
  }
  get("pose-undo").onclick = () => step(past,future);
  get("pose-redo").onclick = () => step(future,past);
  function mirror() {
    const reflected = Object.fromEntries(Object.entries(body).map(([k,[x,y,z]]) => [swap(k),[-x,y,z]]));
    applyEdit({body:reflected,sources:flip(sources),evidence:flip(evidence),
      manual:manual.map(swap),mirrored:!mirrored},"镜像");
  }
  function restore() {
    if (!mirrored && !manual.length &&
        Object.keys(body).every(k => body[k].every((n,i) => n === initial[k][i]))) return;
    applyEdit({body:initial,sources:mirrored ? flip(sources) : sources,
      evidence:mirrored ? flip(evidence) : evidence,mirrored:false,manual:[]},"恢复初始姿势");
  }
  function provenance(points, labels, fallback, evidence = {}) {
    return Object.fromEntries(Object.keys(points).map(key => {
      if (["missing", "occluded"].includes(evidence[key]?.visibility)) return [key,"inferred"];
      const label = ["original","inferred","demo"].includes(labels[key]) ? labels[key] : fallback;
      return [key,label];
    }));
  }
  const allInferred = (labels=sources) => Object.keys(labels).length > 0 &&
    Object.values(labels).every(source => source === "inferred");
  let trusted = true;
  // PNGs are rendered afresh by the exporter. Don't let it rebuild a
  // bare torso while the trusted canvas has no supported parts.
  const exportHint = document.createElement("p");
  exportHint.hidden = true;
  get("export-formats").prepend(exportHint);
  get("export").addEventListener("click", () => {
    const empty = trusted && allInferred();
    exportHint.hidden = !empty;
    exportHint.textContent = empty ? "全部关节为推测。导出图片前，请切换到「推测补全」。" : "";
    for (const button of get("export-formats").querySelectorAll("[data-export],[data-preview]")) {
      if ((button.dataset.export || button.dataset.preview) !== "json") button.disabled = empty;
    }
  });
  const mode = get("completion");
  function displayFailure(message) {
    status.textContent = message;
    // Figure and completion controls also work outside the editor,
    // where ordinary save and edit messages are hidden.
    if (!editing) status.style.display = "block";
  }
  function clearDisplayFailure() {
    if (!status.style.display) return;
    status.style.removeProperty("display");
    status.textContent = "";
  }
  mode.onclick = () => {
    let prepared;
    try { prepared = prepareFigure(body,{trusted:!trusted}); }
    catch { return displayFailure("当前体型无法切换推测补全，已保留原显示。"); }
    trusted = !trusted;
    change(body,prepared);
  };
  function change(next, prepared) {
    clearDisplayFailure();
    mode.hidden = !Object.values(sources).includes("inferred");
    mode.textContent = trusted ? "可信 · 隐藏推测" : "推测补全";
    mode.setAttribute("aria-pressed",!trusted);
    render = prepared;
    body = next;
    status.textContent = "";
    get("pose-undo").disabled = !past.length;
    get("pose-redo").disabled = !future.length;
    get("mirror").setAttribute("aria-pressed",mirrored);
    const label = Object.values(sources).includes("demo") ? "示范动作" : "初始估计";
    const summary = allInferred()
      ? ["全部关节为推测",trusted ? "切换至「推测补全」后校正" : "请手动校正"]
      : [label,!mode.hidden && "含推测"];
    get("title").textContent = [...summary,
      mirrored && "镜像", manual.length && "手调"].filter(Boolean).join(" · ");
    describeFigure();
    guideEdit();
    update({});
    document.dispatchEvent(new Event("posechange"));
  }
  const hiddenTarget = key => trusted && (allInferred() || !PoseModel.visibleParts(sources)(key));
  function guideEdit() {
    guide.hidden = !editing;
    if (!editing) return;
    const key = drag?.key || target.value;
    guide.textContent = pan ? "拖动画布平移"
      : hiddenTarget(key) ? targetLabels[key] + "已隐藏，请切换至「推测补全」"
      : drag ? "正在调整" + targetLabels[key]
      : key ? "拖动画布调整" + targetLabels[key] : "拖动手脚、头或胸口 · 空白处旋转";
    if (PoseVersions.fileOnly) guide.textContent = "本页临时编辑，可导出 · " + guide.textContent;
  }
  function startEdit(e) {
    const {x,y,width,height} = canvas.getBoundingClientRect();
    const camera = PoseModel.camera({...view,width,height});
    const visual = PoseModel.landmarks?.(body,figure.value) ?? body;
    const candidates = target.value ? [target.value] : Object.keys(targetLabels);
    let limit = target.value ? Infinity : Math.max(26,.13*camera.scale);
    for (const key of candidates) {
      if (hiddenTarget(key)) continue;
      const point = key === "centerShoulder" ? visual[key].map(n => n*.72) : visual[key];
      const [px,py] = camera.project(point);
      const distance = Math.hypot(x+px-e.clientX,y+py-e.clientY);
      if (distance > limit) continue;
      limit = distance;
      // Pick the rendered joint but apply the drag to the canonical pose.
      const [u,v,d] = camera.project(body[key]);
      drag = {key, camera, body, u, v, d, x:e.clientX, y:e.clientY};
    }
  }
  function moveEdit(e) {
    const {key,camera,body:start,u,v,d,x,y} = drag;
    const dx = e.clientX-x, dy = e.clientY-y;
    const point = camera.unproject([u+dx,v+dy,d]);
    const solve = key.startsWith("center") ? PoseModel.tilt : PoseModel.reach;
    const changes = Math.hypot(dx,dy) < (e.pointerType === "touch" ? 4 : 2) ? {} : solve(start,key,point,figure.value);
    if (!Object.keys(changes).length) {
      if (drag.preview) update({});
      drag.preview = null;
      return;
    }
    // Live previews are disposable. A second finger or the OS can take over
    // before release, so never make these frames available to save or export.
    const next = {...start,...changes};
    drag.preview = {body:next, manual:[...new Set([...manual,...Object.keys(changes)])]};
    update({});
  }
  const original = PoseModel.originals;
  const editableSAM = PoseModel.editableSAM === true;
  const faces = editableSAM && PoseVersions.local && face && PoseModel.samFaces;
  if (faces) {
    for (const [id,label] of Object.entries(faces)) {
      const option = document.createElement("option");
      option.value = id;
      option.textContent = "脸型 · "+label;
      face.append(option);
    }
    face.value = "maid";
    get("look-status").textContent = "只在本机保存体型、脸型和发型";
  }
  let samFace = faces ? "maid" : undefined;
  const selectedFace = id => id === "sam" ? samFace : undefined;
  function describeHair() {
    if (!original) return;
    const standard = figure.value === "sam";
    if (face) face.hidden = !faces || !standard;
    hair.querySelector('[value="none"]').textContent = standard ? "无发" : "原样";
    hair.querySelector('[value="short"]').textContent = standard ? "及肩短发" : "齐颌短发";
    hair.title = standard ? "标准 SAM 体型的发型" : "可选发型仅叠加发束，保留原始模型";
  }
  if (original) {
    figure.replaceChildren();
    if (!editableSAM) hair.prepend(hair.querySelector('[value="none"]'));
    hair.value = editableSAM ? PoseModel.defaultHair : "none";
  }
  const labels = {sam:"SAM 造型",lady:"修长",maid:"轻盈",miss:"高挑",male:"健朗",lad:"纤长",girl:"女童",boy:"男童",kid:"幼童"};
  for (const id of [...(PoseModel.figures || [])].reverse()) {
    if (!Object.hasOwn(labels,id)) continue;
    const option = document.createElement("option");
    option.value = id;
    option.textContent = original && PoseModel.originalName ? PoseModel.originalName(id) : labels[id];
    figure.prepend(option);
  }
  figure.value = PoseModel.defaultFigure || figure.options[0].value;
  describeHair();
  const defaultFigure = figure.value, defaultHair = hair.value;
  // An untouched SAM default is not a request to add hair to every OBJ.
  let styledHair = editableSAM ? undefined : hair.value;
  let headTurn = 0;
  const displayedTurn = (reverse=mirrored,turn=headTurn) => reverse && turn ? -turn : turn;
  // The mesh always has a torso. With no supported binding, even that
  // core must disappear without hiding the verified image underneath.
  const prepareFigure = (points,{sources:labels=sources,mirrored:reverse=mirrored,
    trusted:hide=trusted,headTurn:turn=headTurn,figure:id=figure.value,hair:cut=hair.value,
    face:profile=selectedFace(id)}={}) => hide && allInferred(labels)
    ? ({width,height}) => new Uint8ClampedArray(width*height*4)
    : PoseModel.prepare(points,hide ? labels : null,id,cut,displayedTurn(reverse,turn),profile);
  try { render = prepareFigure(body); }
  catch { return unavailable(); }
  view = {ground:true, background:"dark", figure:figure.value, hair:hair.value, face:selectedFace(figure.value)};

  function paint(renderer,appearance,mesh,keepSize=false) {
    const {width, height} = canvas.getBoundingClientRect();
    if (!width || !height) return false;
    const dragging = pointers.size > 0 || Boolean(lens?.adjusting);
    const budget = dragging ? 480000 : 3000000;
    const ratio = Math.min(devicePixelRatio, 2, Math.sqrt(budget/(width*height)));
    const size = {width:Math.round(width*ratio), height:Math.round(height*ratio)};
    if (!size.width || !size.height) return false;
    // Assigning canvas.width or height erases the last frame. A first
    // frame can use the current buffer and leave resizing to the observer.
    if (keepSize && canvas.width && canvas.height) {
      size.width = canvas.width;
      size.height = canvas.height;
    }
    const overlay = main.dataset.comparison === "overlay";
    const options = {...appearance,...size,dragging,...(overlay && {background:"transparent"})};
    let pixels;
    if (mesh) {
      const {photo,clip} = estimate.frame(figure.value,{...size,focus:focused});
      // The source projection already uses the film diagonal without EXIF.
      // Only the whole-body camera needs the estimate supplied explicitly.
      if (samPhoto && whole && !estimate.focal35) options.focal35 ??= PoseModel.filmDiagonal;
      pixels = mesh.render({...options,whole,ground:false,photo,clip,followGaze});
    } else pixels = renderer(options);
    const frame = new ImageData(pixels,size.width,size.height);
    if (canvas.width !== size.width) canvas.width = size.width;
    if (canvas.height !== size.height) canvas.height = size.height;
    ctx.putImageData(frame, 0, 0);
    if (mesh) surface.didDraw?.();
    get("error").hidden = true;
    return true;
  }
  function firstFrame(renderer,appearance) {
    if (canvas.hidden || !paint(renderer,appearance,null,true)) throw Error("画布暂不可用");
  }
  function draw() {
    pending = false;
    if (canvas.hidden || !render && !surface?.mesh) return;
    try {
      // Coalesce high-frequency pen movements into a single skinning pass.
      if (drag?.preview) drag.preview.render ??= prepareFigure(drag.preview.body);
      paint(drag?.preview?.render || render,view,surface?.mesh);
    } catch {
      if (surface?.mesh) return surface.drawFailed();
      if (drag?.preview) return failedDrag();
      ctx?.clearRect(0,0,canvas.width,canvas.height);
      get("error").hidden = false;
    }
  }

  function update(changes, matched=false) {
    if (["yaw","pitch","panX","panY","zoom"].some(k => k in changes)) setAlignment(matched);
    Object.assign(view,changes);
    for (const button of directions) {
      const preset = presets[button.dataset.view];
      button.setAttribute("aria-pressed", view.pitch === preset.pitch && view.yaw === preset.yaw);
    }
    get("zoom").textContent = Math.round(view.zoom*100)+"%";
    get("ground").setAttribute("aria-pressed", view.ground);
    if (!pending) {
      pending = true;
      requestAnimationFrame(draw);
    }
  }
  function reset() {
    if (samPhoto && !surface?.mesh) return;
    setFocal();
    if (surface?.mesh || (lens && estimate)) framePhoto(true);
    else {
      const angle = editableSAM && !estimate && figure.value === "sam" ? presets.front : presets.threeQuarter;
      update({...angle, zoom:1, panX:0, panY:0});
    }
    pan = false;
    get("pan").setAttribute("aria-pressed",false);
    guideEdit();
  }
  function move(dx,dy,shift) {
    const {width, height} = canvas.getBoundingClientRect();
    if (shift || pan) update({panX:view.panX+dx/width, panY:view.panY+dy/height});
    else update({yaw:view.yaw-dx*.009, pitch:clamp(view.pitch+dy*.009,-Math.PI/2,Math.PI/2)});
  }
  function zoom(factor) {
    const base = surface?.mesh ? 1 : estimate?.zoom ?? 1;
    update({zoom:clamp(view.zoom*factor,Math.min(.35,base*.35),Math.max(4,base*2))});
  }
  get("edit").onclick = e => {
    clearDisplayFailure();
    editing = !editing;
    e.currentTarget.setAttribute("aria-pressed", editing);
    get("editor").hidden = !editing;
    if (editing && pan) get("pan").click();
    target.value = "";
    guideEdit();
    // A draft and late library replies can contain names. Keep those
    // controls detached even after leaving a demonstration.
    if (editing && !PoseVersions.fileOnly) {
      get("save-pose").before(input);
      get("open-pose").before(select);
      refresh();
    } else {
      input.remove();
      select.remove();
    }
  };
  target.onchange = () => {
    status.textContent = "";
    if (pan) get("pan").click();
    guideEdit();
  };
  get("mirror").onclick = mirror;
  get("restore").onclick = restore;
  const lookFailure = "当前动作无法切换到此搭配，已保留原外形。";
  function changeLook(nextHair,prepared,nextFace=samFace) {
    const id = figure.value, cut = id === "neutral" ? "none" : nextHair ?? (id === "sam" ? defaultHair : "none");
    const profile = faces && id === "sam" ? nextFace : undefined;
    const appearance = {figure:id,hair:cut,face:profile};
    const changingLook = faces && !prepared && body && !canvas.hidden &&
      (profile !== view.face || cut !== view.hair || id !== view.figure);
    try {
      if (profile !== undefined && !Object.hasOwn(faces,profile)) throw Error("脸型不可用");
      if (body) {
        const candidate = prepared || prepareFigure(body,appearance);
        // A role can change only the hair, or switch the entire figure.
        if (changingLook) firstFrame(candidate,{...view,...appearance});
        render = candidate;
      }
    } catch {
      figure.value = view.figure;
      hair.value = view.hair;
      if (faces) face.value = samFace;
      displayFailure(lookFailure);
      return false;
    }
    clearDisplayFailure();
    if (status.textContent === lookFailure) status.textContent = "";
    styledHair = nextHair;
    hair.value = cut;
    if (profile) face.value = samFace = profile;
    describeHair();
    hair.disabled = canvas.hidden || id === "neutral";
    if (changingLook && id === view.figure) Object.assign(view,appearance);
    else {
      update(appearance);
      if (estimate) framePhoto(framed);
    }
    return true;
  }
  figure.onchange = () => {
    if (changeLook(styledHair)) looks.edited();
  };
  hair.onchange = () => {
    if (changeLook(hair.value)) looks.edited();
  };
  if (faces) face.onchange = () => {
    if (changeLook(styledHair,undefined,face.value)) looks.edited();
  };
  get("ground").onclick = () => update({ground:!view.ground});
  bindCamera();
  function bindCamera() {
    for (const button of directions) button.onclick = () => update(presets[button.dataset.view]);
    get("background").onchange = e => update({background:e.target.value});
    get("reset").onclick = reset;
    get("pan").onclick = e => {
      e.currentTarget.setAttribute("aria-pressed", pan = !pan);
      guideEdit();
    };
    get("in").onclick = () => zoom(1.25);
    get("out").onclick = () => zoom(.8);
    canvas.addEventListener("wheel", e => {
      e.preventDefault();
      zoom(Math.exp(-e.deltaY*(e.deltaMode ? .045 : .002)));
    }, {passive:false});
    canvas.addEventListener("keydown", e => {
      const delta = {ArrowRight:[16,0], ArrowLeft:[-16,0], ArrowUp:[0,-16], ArrowDown:[0,16]}[e.key];
      if (delta) move(...delta,e.shiftKey);
      else if (e.key === "+" || e.key === "=") zoom(1.25);
      else if (e.key === "-") zoom(.8);
      else if (e.key === "0") reset();
      else return;
      e.preventDefault();
    });
  }
  function cancelGesture() {
    if (!pointers.size) return;
    pointers.clear();
    drag = null;
    guideEdit();
    update({});
  }
  function failedDrag() {
    cancelGesture();
    status.textContent = "无法完成本次调整，已保留原动作。请减小拖动幅度。";
    update({});
  }
  bindPointers();
  function bindPointers() {
    window.addEventListener("blur",cancelGesture);
    document.addEventListener("visibilitychange",cancelGesture);
    document.addEventListener("click",e => { if (e.target !== canvas) cancelGesture(); },true);
    // The name field fires change on blur *after* the next pointerdown.
    document.addEventListener("change",e => { if (e.target.tagName !== "INPUT") cancelGesture(); },true);
    canvas.addEventListener("pointerdown", e => {
      if (pointers.size >= 2 || e.button !== 0) return;
      canvas.setPointerCapture(e.pointerId);
      pointers.set(e.pointerId,e);
      if (drag?.preview) update({});
      drag = null;
      if (editing && pointers.size === 1 && !pan && !e.shiftKey) startEdit(e);
      if (drag) status.textContent = "";
      guideEdit();
    });
    for (const name of ["pointerup","pointercancel","lostpointercapture"]) {
      canvas.addEventListener(name,e => {
        if (!pointers.delete(e.pointerId)) return;
        const preview = drag?.preview;
        drag = null;
        guideEdit();
        if (name === "pointerup" && preview) {
          applyEdit({...current(),body:preview.body,manual:preview.manual},"完成本次调整",{prepared:preview.render});
        } else if (!pointers.size) update({});
      });
    }
    canvas.addEventListener("pointermove", e => {
      const last = pointers.get(e.pointerId);
      if (!last) return;
      pointers.set(e.pointerId,e);
      if (drag) {
        try { return moveEdit(e); }
        catch { return failedDrag(); }
      }
      const dx = e.clientX-last.clientX, dy = e.clientY-last.clientY;
      if (editing && pointers.size === 1 && hiddenTarget(target.value) && !pan && !e.shiftKey) return;
      if (pointers.size === 1) return move(dx,dy,e.shiftKey);
      const other = [...pointers.values()].find(p => p.pointerId !== e.pointerId);
      const distance = p => Math.max(4,Math.hypot(p.clientX-other.clientX,p.clientY-other.clientY));
      zoom(distance(e)/distance(last));
      move(dx/2,dy/2,true);
    });
  }
  const select = get("saved-poses"), status = get("pose-status"), input = get("pose-name");
  input.remove();
  select.remove();
  if (PoseVersions.fileOnly) {
    get("save-pose").disabled = true;
    get("save-pose").closest("nav").hidden = true;
  }
  const library = new Map();
  let generation = 0;
  function remember(item) {
    if (library.has(item.id)) return;
    if (!library.size) select.replaceChildren();
    select.disabled = false;
    const option = document.createElement("option");
    option.value = item.id;
    option.textContent = item.name + " · " + item.id.slice(0,6);
    select.prepend(option);
    library.set(item.id,item);
    get("open-pose").disabled = false;
  }
  async function refresh() {
    const requested = generation;
    try {
      const items = await PoseVersions.list(shared);
      if (requested === generation) for (const item of items.reverse()) remember(item);
    } catch {
      if (requested === generation) status.textContent = "读取失败，重新进入编辑可重试";
    }
  }
  get("save-pose").onclick = async () => {
    if (!body || surface?.active) return;
    const name = input.value.trim();
    if (!name) {
      status.textContent = "请填写名称";
      input.focus();
      return;
    }
    const snapshot = PoseViewer.snapshot, saving = body, requested = generation;
    const savedHair = view.figure === "sam" && view.hair, savedFace = view.face;
    const button = get("save-pose");
    surfaceButton.disabled = button.disabled = true;
    status.textContent = "正在保存…";
    try {
      const item = await PoseVersions.save(name, snapshot,shared);
      if (requested !== generation) return;
      const remembered = !savedHair || await PoseVersions.rememberLook(item.id,savedHair,savedFace);
      if (requested !== generation) return;
      remember(item);
      select.value = item.id;
      if (estimate) estimate.saved = {name,body:saving};
      if (body === saving && input.value.trim() === name) status.textContent =
        (PoseVersions.local ? "已保存到本机" : "已保存到服务器") +
        (remembered ? "" : savedFace ? "，未能在本机记住脸型和发型" : "，未能在本机记住发型");
      else status.textContent = "";
    } catch {
      if (requested === generation) status.textContent = "保存未确认，请重试";
    } finally {
      if (requested === generation) surfaceButton.disabled = button.disabled = false;
    }
  };
  get("open-pose").onclick = () => {
    try {
      const item = library.get(select.value);
      const saved = structuredClone(item.snapshot);
      const look = editableSAM && PoseVersions.look(item.id);
      const selected = look?.hair;
      const restoreHair = selected && [...hair.options].some(option=>option.value===selected);
      const id = restoreHair ? "sam" : view.figure, cut = restoreHair ? selected : view.hair;
      const nextFace = faces && id === "sam" ? look?.face ?? "maid" : undefined;
      if (nextFace !== undefined && !Object.hasOwn(faces,nextFace)) throw Error("脸型不可用");
      PoseModel.fit(saved.initial);
      // Validate the whole pose and its trusted-only rendering before we
      // release a comparison or replace any part of the current draft.
      const full = PoseModel.prepare(saved.body,null,id,cut,0,nextFace);
      const labels = provenance(saved.body,saved.sources,"original",saved.evidence);
      const prepared = Object.values(labels).includes("inferred")
        ? prepareFigure(saved.body,{figure:id,hair:cut,face:nextFace,sources:labels,trusted:true,headTurn:0}) : full;
      if (faces) firstFrame(prepared,{...view,figure:id,hair:cut,face:nextFace});
      if (estimate) discard();
      clearEdits();
      ({initial,manual,mirrored,evidence} = saved);
      sources = labels;
      input.value = item.name;
      trusted = true;
      headTurn = 0;
      figure.value = view.figure = id;
      hair.value = view.hair = cut;
      view.face = nextFace;
      if (nextFace) face.value = samFace = nextFace;
      if (restoreHair) styledHair = cut;
      hair.disabled = id === "neutral";
      describeHair();
      change(saved.body,prepared);
      status.textContent = "已打开";
    } catch {
      status.textContent = "无法打开此姿势";
    }
  };

  // The manual Mac bridge has no editable pose, library or export.
  // Reuse the comparison camera without ever constructing a demo body.
  function openSAMPhoto() {
    document.body.classList.add("sam-only");
    for (const id of ["title","look-toggle","figure","hair","face","ground","edit","surface-edit",
      "export","independent","completion","hide-figure","peek-original"]) {
      get(id).disabled = get(id).hidden = true;
    }
    document.querySelector("h1").textContent = "SAM 网格";
    document.querySelector(".view-settings").before(get("surface-style-tools"));
    get("title").textContent = "";
    get("estimated").textContent = "原片构图";
    get("estimated").title = "恢复原片焦距、视角和完整画幅";
    wholeBody.title = "查看完整网格";
    main.dataset.comparison = "pair";
    get("comparison").hidden = false;
    subject.hidden = canvas.hidden = true;
    for (const [button,label] of defaultAngles) button.textContent = relativeAngles[button.dataset.view] || label;
    bindCamera();
    bindPointers();
    bindOverlay();
    bindFrame();
    const observer = new ResizeObserver(() => framePhoto(framed));
    observer.observe(main);
    let revision = 0, closed = false, requestedIndex, switchingReadyMesh = false;

    async function cancelSession() {
      if (switchingReadyMesh) return;
      try { await samPhoto.postMessage({cancelSurface:true}); }
      catch { /* The viewer may already have detached its bridge. */ }
    }

    function releasePerson(keepPhoto=false) {
      revision++;
      cancelGesture();
      // Always clear the last person's geometry. Only a completed preview
      // can hand off the remaining candidates to another explicit choice.
      switchingReadyMesh = Boolean(keepPhoto && surface?.mesh);
      surface?.dispose();
      switchingReadyMesh = false;
      surface = estimate = null;
      document.body.classList.remove("surface-preview");
      get("surface-style-tools").hidden = true;
      surfaceButton.onclick = null;
      surfaceButton.hidden = true;
      const previous = picture.firstElementChild;
      main.hidden = !keepPhoto || !previous;
      picture.removeAttribute("style");
      if (previous && keepPhoto) previous.removeAttribute("style");
      else if (previous) {
        previous.onerror = null;
        previous.removeAttribute("src");
        previous.remove();
      }
      canvas.hidden = true;
      canvas.width = 0;
      clearOptics();
      fullFrame(false);
      setFocus(false);
      overlayTools();
    }
    window.addEventListener("pagehide",() => {
      closed = true;
      observer.disconnect();
      if (!surface) cancelSession(); // Waiting for a choice or its authorization.
      releasePerson();
      subject.onchange = null;
      subject.replaceChildren();
    },{once:true});

    function failed(message) {
      releasePerson();
      surfaceStatus.textContent = message;
      surfaceButton.hidden = false;
      surfaceButton.textContent = "重试";
      surfaceButton.onclick = () => load(requestedIndex);
    }
    function changed(message,switching) {
      if (message && !surface.active) return failed(message);
      gaze.hidden = !surface.styled;
      surfaceStatus.textContent = message;
      get("surface-style-tools").hidden = get("surface-hair").hidden;
      if (switching) return update({});
      const ready = Boolean(surface.mesh);
      document.body.classList.toggle("surface-preview",ready);
      canvas.hidden = !ready;
      main.hidden = !ready && subject.hidden;
      if (ready) {
        clearOptics();
        layout(main.dataset.comparison || "pair");
      }
    }
    function showPhoto(jpeg) {
      const src = "data:image/jpeg;base64," + jpeg;
      if (picture.firstElementChild?.getAttribute("src") === src) return;
      const img = document.createElement("img");
      img.alt = "已核对的原片画面";
      img.draggable = false;
      img.onerror = () => { if (img === picture.firstElementChild) failed("无法显示原片，请重试。"); };
      img.src = src;
      picture.replaceChildren(img);
    }
    function subjects(count) {
      subject.hidden = count < 2;
      if (subject.hidden) return;
      const placeholder = document.createElement("option");
      placeholder.value = "";
      placeholder.textContent = "选择人物";
      placeholder.disabled = true;
      subject.replaceChildren(placeholder);
      for (let i=0; i<count; i++) {
        const option = document.createElement("option");
        option.textContent = "人物 " + (i+1);
        option.value = i;
        subject.append(option);
      }
    }
    async function load(index) {
      if (closed) return;
      // Every entry belongs to this same, verified photograph. Keep it
      // visible for selecting a person, without the previous crop or mesh.
      releasePerson(index >= 0);
      requestedIndex = index;
      const requested = revision;
      surfaceStatus.textContent = "正在核对画面…";
      let response;
      try { response = await samPhoto.postMessage(index); }
      catch {
        if (requested === revision) failed("授权或画面已变化，请重新核对。");
        return;
      }
      if (requested !== revision) return;
      if (!Number.isInteger(response?.count) || !Number.isInteger(response.index) ||
          response.index < 0 || response.index >= response.count ||
          index >= 0 && (response.index !== index || subject.options.length !== response.count + 1)) {
        return failed("人物选择已变化，请重新核对。");
      }
      if (index === -1) subjects(response.count);
      if (typeof response.jpeg !== "string" || !response.jpeg) return failed("无法显示原片，请重试。");
      showPhoto(response.jpeg);
      if (index === -1 && response.count > 1 && response.surfacePreferred !== true) {
        main.hidden = false;
        subject.value = "";
        surfaceStatus.textContent = "请按从左到右的顺序选择人物";
        return;
      }
      const selected = response.index;
      subject.value = String(selected);
      if (response.unavailable) return failed("无法唯一定位此人，请核对人物。");
      if (response.surfaceUnavailable === "resources") return failed("本机 SAM 网格资源不可用。");
      const frame = PoseModel.surfaceFrame(response);
      if (!frame || response.surfaceUnavailable === "guide") {
        // Reloading the same choice cannot change the original detection.
        const canSwitch = response.count > 1;
        releasePerson(canSwitch);
        surfaceStatus.textContent = "SAM 网格生成失败，缺少此人的有效三维引导。" +
          (canSwitch ? "请选择其他人物。" : "请关闭窗口后重新识别。");
        return;
      }
      if (response.surfaceAvailable !== true) return failed("本次分析没有可用的 SAM 网格。");
      estimate = {frame,focal35:photoFocal(response)};
      // Only a confirmed match on this projection may seed the temporary
      // appearance. Its saved figure must never replace the captured mesh.
      const {hair,face} = response.look ?? {};
      surface = PoseModel.surfacePreview(surfaceButton,response,{
        samOnly:true,change:changed,request:()=>samPhoto.postMessage({surface:selected}),
        preferredHair:()=>hair,
        preferredFace:()=>typeof face === "string" && Object.hasOwn(PoseModel.samFaces,face) ? face : "maid",
        cancel:cancelSession,
        hairSelect:get("surface-hair"),faceSelect:get("surface-face")
      });
      surface.start();
    }
    subject.onchange = () => { if (subject.value !== "") load(Number(subject.value)); };
    load(-1);
    return {snapshot:null,body:null,get view() { return {...view}; }};
  }

  const shared = webComparison(stopComparison);
  let photo = globalThis.webkit?.messageHandlers?.posePhoto || shared;
  function canEditSurface() {
    return editableSAM && surface?.mesh && !estimate.photoOnly && body && !allInferred() && !canvas.hidden;
  }
  surfaceEdit.onclick = () => {
    if (!canEditSurface()) return;
    function keepPreview() {
      surfaceStatus.textContent = "无法打开标准 SAM 体型，已保留临时网格。";
    }
    // An immediate click can beat the scheduled preview frame. Verify the
    // pending style on this person's mesh before handing off its look.
    if (surface.pendingLook) {
      try { if (!paint(null,view,surface.mesh,true)) return keepPreview(); }
      catch { return surface.drawFailed(); }
    }
    // Use only already verified, canonical joints. Build before clearing so
    // an unavailable standard model cannot cost the user their preview.
    const accepted = surface.look;
    const selected = (faces ? accepted?.hair : get("surface-hair").value) || styledHair || defaultHair;
    const nextFace = accepted?.face ?? samFace;
    let prepared;
    try {
      prepared = PoseModel.prepare(body,trusted ? sources : null,"sam",selected,displayedTurn(),nextFace);
      if (faces) firstFrame(prepared,{...previousView.view,figure:"sam",hair:selected,face:nextFace});
    } catch { return keepPreview(); }
    surface.clear();
    figure.value = "sam";
    changeLook(selected,prepared,nextFace);
    if (!editing) get("edit").click();
    surfaceStatus.textContent = "已切换到标准 SAM 体型，临时网格已清除。";
  };
  function surfaceChanged(message,switching) {
    surfaceStatus.textContent = editableSAM && surface.mesh ? "原片网格 · " + message +
      (estimate.photoOnly || allInferred() ? " · 无可靠动作可转入编辑" : "") : message;
    get("surface-style-tools").hidden = get("surface-original").hidden && get("surface-hair").hidden;
    if (switching) return update({});
    const active = surface.active;
    document.body.classList.toggle("surface-preview",active);
    // The subject need not face the camera at zero yaw.
    for (const [button,label] of defaultAngles) {
      button.textContent = surface.mesh ? relativeAngles[button.dataset.view] || label : label;
    }
    if (active && !previousView) {
      cancelGesture();
      if (editing) get("edit").click();
      looks.close();
      previousView = {view:{...view},framed,whole,focused,pan,hidden:canvas.hidden,layout:main.dataset.comparison};
    }
    get("save-pose").disabled = active;
    if (!active && previousView) {
      canvas.width = 0;
      const saved = previousView;
      previousView = null;
      view = {...saved.view,background:view.background};
      fullFrame(saved.whole);
      setFocus(saved.focused);
      get("pan").setAttribute("aria-pressed",pan = saved.pan);
      visibility(saved.hidden);
      return layout(saved.layout,saved.framed);
    }
    if (surface.mesh) clearOptics();
    visibility(estimate.photoOnly ? !surface.mesh : canvas.hidden);
    if (surface.mesh) framePhoto(true);
  }
  function fullFrame(value) {
    whole = value;
    wholeBody.setAttribute("aria-pressed",whole);
    canvas.style.removeProperty("clip-path");
  }
  function setAlignment(value) {
    if (value && whole) fullFrame(false);
    // A manually adjusted lens can follow a crop or resize, but the
    // camera no longer matches the original projection.
    framed = value;
    const aligned = framed && !manualFocal() && !(samPhoto && focused);
    get("estimated").setAttribute("aria-pressed",aligned);
    if (estimate && !samPhoto) {
      const text = estimate.photoOnly ? "当前动作无法转入编辑，可尝试原生网格。" :
        (figure.value === "sam" ? "标准 SAM 体型 · " : "实验 · ") + (aligned ? "近似投影" : whole ? "全身取景" : "自由视角") +
        " · 深度与接触未知，仅逐人显示" + estimate.direction;
      if (photoStatus.textContent !== text) photoStatus.textContent = text;
    }
  }
  function directionHint(direction) {
    if (!direction) return "";
    const turn = direction.turn === "right" ? "面朝画面右" : direction.turn === "left" ? "面朝画面左" :
      direction.turn === "center" ? "面朝正前" : "面部朝向未知";
    const gaze = direction.gaze === "right" ? "偏画面右" : direction.gaze === "left" ? "偏画面左" :
      direction.gaze === "center" ? "近中间" : "未知";
    return " · 原片估计：" + turn + "，视线" + gaze;
  }
  function upperEvidence({joints},basis) {
    if (!basis) return "";
    const labels = {nose:"鼻尖",leftShoulder:"左肩",rightShoulder:"右肩",
      leftElbow:"左肘",rightElbow:"右肘",leftWrist:"左腕",rightWrist:"右腕"};
    const seen = Object.keys(labels).filter(k => joints[k]?.visibility === "visible" &&
      joints[k].confidence >= .7).map(k => labels[k]);
    const observed = seen.length ? "原片可信定位 " + seen.join("、") : "上身定位均为推测";
    return observed + " · 躯干腰线由" + (basis === "nose" ? "鼻尖与肩部" : "肩宽") + "推测";
  }
  // Describe the first unreliable joint in a chain. For example, a missing
  // elbow also hides the forearm, even if a wrist detection exists.
  function describeFigure() {
    if (!estimate) return;
    if (allInferred()) {
      const hint = trusted ? "白模已隐藏，切换至「推测补全」后对照原片校正" : "请对照原片手动校正";
      const observation = estimate.upper || (evidence.centerHead?.visibility === "visible"
        ? "鼻尖有观测，躯干仍为推测" : "躯干定位为推测");
      photoEvidence.textContent = ["全部关节为推测",hint,observation,
        mirrored && "白模已镜像",manual.length && "手调"].filter(Boolean).join(" · ");
      return;
    }
    const parts = [];
    function inferred(key,part) {
      if (sources[key] !== "inferred") return false;
      const point = evidence[key];
      const reason = {occluded:"遮挡",missing:"缺失"}[point?.visibility] ||
        (point?.confidence < .7 ? "低可信" : "依据不足");
      parts.push(part+"（"+reason+"）");
      return true;
    }
    inferred("centerHead","头部");
    for (const [key,side] of [["left","左"],["right","右"]]) {
      if (!inferred(key+"Elbow",side+"臂及手")) inferred(key+"Wrist",side+"前臂及手");
      if (!inferred(key+"Hip",side+"腿及脚") && !inferred(key+"Knee",side+"腿及脚")) {
        inferred(key+"Ankle",side+"小腿及脚");
      }
    }
    const weak = sources.root === "inferred" || sources.centerShoulder === "inferred";
    photoEvidence.textContent = [estimate.upper || (weak && "躯干定位为低可信推测，请对照原片校正"),
      mirrored && "白模已镜像",manual.length && "手调",
      parts.length && (trusted ? "已隐藏 " : "推测补全 ") + parts.join("、")].filter(Boolean).join(" · ");
  }
  if (!photo) tools.remove();
  bindOverlay();
  function bindOverlay() {
    opacity.oninput = () => {
      main.style.setProperty("--opacity",opacity.value/100);
      get("opacity-value").textContent = opacity.value+"%";
    };
  }
  function hold(id) {
    if (tools.hidden || holding != null) return;
    holding = id;
    main.dataset.peek = "";
    peek.setAttribute("aria-pressed",true);
  }
  function release() {
    holding = null;
    delete main.dataset.peek;
    peek.setAttribute("aria-pressed",false);
  }
  peek.onpointerdown = e => {
    if (e.button !== 0) return;
    peek.setPointerCapture(e.pointerId);
    hold(e.pointerId);
  };
  for (const event of ["pointerup","pointercancel","lostpointercapture"]) {
    peek.addEventListener(event,e => { if (holding === e.pointerId) release(); });
  }
  peek.onkeydown = e => {
    if (e.key !== " " && e.key !== "Enter") return;
    e.preventDefault();
    hold(e.key);
  };
  peek.onkeyup = e => { if (holding === e.key) release(); };
  peek.onblur = release;
  window.addEventListener("blur",release);
  document.addEventListener("visibilitychange",release);
  function overlayTools() {
    release();
    tools.hidden = main.dataset.comparison !== "overlay" || canvas.hidden;
  }
  function framePhoto(match) {
    if (!estimate) return update({});
    setAlignment(match);
    let stacked = false;
    if (!canvas.hidden && main.dataset.comparison === "pair" && main.clientWidth <= 679 &&
        main.clientWidth < main.clientHeight) {
      const {clip} = estimate.frame(figure.value,{width:1,height:1,focus:focused});
      stacked = main.clientWidth*clip.height < main.clientHeight*clip.width;
    }
    main.classList.toggle("stacked",stacked);
    const {width,height} = (canvas.hidden ? main : canvas).getBoundingClientRect();
    if (!width || !height) return update({});
    const {view,photo,clip} = estimate.frame(figure.value,{width,height,focus:focused});
    picture.style.width = clip.width+"px";
    picture.style.height = clip.height+"px";
    const image = picture.firstElementChild;
    image.style.width = photo.width+"px";
    image.style.height = photo.height+"px";
    image.style.left = photo.left-clip.left+"px";
    image.style.top = photo.top-clip.top+"px";
    // Do not show the mannequin in the letterbox bars. Keep this
    // aperture while dragging, without re-setting the user's camera.
    if (!whole && !canvas.hidden) canvas.style.clipPath = `inset(${clip.top}px ${clip.left}px)`;
    if (!match || canvas.hidden) return update({});
    if (surface?.mesh) return update({yaw:0,pitch:0,panX:0,panY:0,zoom:1},true);
    estimate.zoom = view.zoom;
    const focal35 = manualFocal();
    update(focal35 ? {...view,focal35} : view,true);
  }
  function layout(mode,match=true) {
    main.dataset.comparison = mode;
    overlayTools();
    for (const key of ["pair","overlay"]) get(key).setAttribute("aria-pressed",key===mode);
    framePhoto(match);
  }
  function clearPicture() {
    clearDisplayFailure();
    surface?.dispose();
    surface = null;
    surfaceStatus.textContent = "";
    generation++;
    looks.forget();
    PoseVersions.forgetRetry();
    get("discard-subject").onclick = null;
    get("save-pose").disabled = false;
    status.textContent = "";
    estimate = null;
    clearOptics();
    fullFrame(false);
    setAlignment(false);
    photoStatus.textContent = photoEvidence.textContent = "";
    if (picture.firstElementChild) picture.firstElementChild.width = 0;
    picture.replaceChildren();
    picture.removeAttribute("style");
  }
  function discard() {
    visibility(false);
    // Releasing the comparison keeps the mannequin but disables future
    // picture requests, including an accidental reload of this page.
    photo.postMessage(-2).catch(() => {});
    photo = null;
    input.value = "";
    subject.replaceChildren();
    subject.disabled = true;
    clearPicture();
    delete main.dataset.comparison;
    main.style.removeProperty("--opacity");
    tools.remove();
    get("comparison").hidden = true;
    reset();
  }
  function visibility(hidden, unavailable=false) {
    if (estimate?.photoOnly && !surface?.mesh) unavailable = hidden = true;
    canvas.hidden = hidden;
    lens?.show(manualFocal(),estimate?.focal35,!!surface?.mesh,hidden);
    photoEvidence.hidden = hidden;
    overlayTools();
    get("hide-figure").textContent = hidden ? "显示白模" : "隐藏白模";
    for (const key of ["hide-figure","estimated","whole-body","independent","focus-subject","pair","overlay"]) get(key).disabled = unavailable;
    if (hidden && editing) get("edit").click();
    if (hidden) looks.close();
    const locked = hidden || Boolean(surface?.active);
    surfaceEdit.hidden = !canEditSurface();
    for (const key of ["edit","export","figure","look-toggle"]) get(key).disabled = locked;
    if (surface?.active) get("independent").disabled = true;
    if (estimate?.photoOnly) get("save-pose").disabled = true;
    surfaceButton.disabled = !surface?.active && !estimate?.photoOnly && (hidden || get("save-pose").disabled);
    hair.disabled = locked || figure.value === "neutral";
    if (face) face.disabled = locked;
    mode.hidden = hidden || !Object.values(sources).includes("inferred");
  }
  function clearSubject() {
    clearEdits();
    subject.disabled = true;
    clearPicture();
    visibility(true,true);
    // Do not keep old pixels or a saveable pose during verification or if
    // this person has no usable estimate. Never substitute the demo pose.
    canvas.width = 0;
    body = initial = render = null;
    get("save-pose").disabled = true;
    sources = evidence = {};
    headTurn = 0;
    get("title").textContent = "实拍对照";
    manual = [];
    mirrored = false;
    trusted = true;
    reset();
  }
  function stopComparison(reason) {
    photo = null;
    clearSubject();
    subject.replaceChildren();
    library.clear();
    select.replaceChildren();
    document.dispatchEvent(new Event("posestop"));
    for (const dialog of document.querySelectorAll("dialog[open]")) dialog.close();
    document.body.className = "stopped";
    get("stop-reason").textContent = reason || "连接、授权或画面可能已变化。";
    get("stop-comparison").hidden = false;
    get("close-comparison").onclick = () => window.close();
  }
  async function choose(index) {
    if (!photo || subject.disabled) return;
    clearSubject();
    get("comparison").hidden = false;
    photoStatus.textContent = "正在核对画面…";
    const requested = generation;
    let response;
    try {
      response = await photo.postMessage(index);
      await looks.ready;
      if (requested !== generation) return;
      if (!Number.isInteger(response.count) || !Number.isInteger(response.index) ||
          response.index < 0 || response.index >= response.count ||
          (index >= 0 && response.index !== index)) throw Error("人物已变化");
    } catch {
      if (requested === generation) photoStatus.textContent = "授权或画面已变化，请关闭后重新核对。";
      return;
    }
    const {count,jpeg} = response;
    subject.replaceChildren();
    for (let i=0; i<count; i++) {
      const option = document.createElement("option");
      option.textContent = "人物 " + (response.numbers?.[i] ?? i+1);
      option.value = i;
      subject.append(option);
    }
    subject.value = String(response.index);
    subject.disabled = false;
    if (response.unavailable) {
      photoStatus.textContent = "无法唯一定位此人，请核对人物框或改选其他人物。";
      return;
    }
    let failure = "无法定位此人，请核对人物框、双肩及髋部。";
    try {
      const fallback = (shared || response.surfaceAvailable === true) && PoseModel.surfaceFrame?.(response);
      let fitted;
      try { fitted = PoseModel.fromPhoto(response); }
      catch (error) { if (!fallback) throw error; }
      looks.subject(response.character);
      const incoming = shared && editableSAM && fitted && response.editorLook;
      const transferred = incoming && PoseModel.figures.includes(incoming.figure) &&
        (incoming.edit === false || incoming.edit === true && incoming.figure === "sam") &&
        typeof incoming.hair === "string" && Object.hasOwn(PoseModel.hairStyles,incoming.hair);
      if (transferred) applyLook(incoming);
      if (response.image) picture.append(response.image);
      else {
        const img = document.createElement("img");
        img.alt = "已核对的原片画面";
        img.draggable = false;
        img.src = "data:image/jpeg;base64," + jpeg;
        picture.append(img);
      }
      if (fitted) {
        // The verified rays can still frame a native mesh when the
        // standard rig cannot reproduce the subject's orientation.
        try { PoseViewer.show(fitted.body,fitted); }
        catch (error) {
          if (!fallback) {
            failure = "当前体型无法显示此动作。";
            throw error;
          }
          fitted = null;
        }
      }
      estimate = {frame:fitted ? PoseModel.preparePhotoFrame(fitted,response) : fallback,photoOnly:!fitted,
        focal35:photoFocal(response),
        upper:upperEvidence(response,fitted?.cropBasis),
        direction:directionHint(response.direction),index:response.index,saved:{name:"",body:initial}};
      if (fallback) {
        const bridge = photo, selected = response.index, character = response.character;
        const source = shared ? shared.surface(selected) : {
          request:() => bridge.postMessage({surface:selected}),
          async cancel() {
            try { await bridge.postMessage({cancelSurface:true}); }
            catch { /* WKWebView may already have removed the handler. */ }
          }
        };
        surface = PoseModel.surfacePreview(surfaceButton,response,{...source,photoOnly:!fitted,change:surfaceChanged,
          originalButton:get("surface-original"),hairSelect:get("surface-hair"),
          faceSelect:faces ? get("surface-face") : undefined,preferredFace:()=>samFace,
          preferredHair:()=>editableSAM ? styledHair ?? defaultHair : looks.savedHair(character)});
      }
      if (fitted) {
        get("save-pose").disabled = false;
        describeFigure();
      }
      visibility(false);
      layout(main.dataset.comparison || "pair");
      if (fitted && transferred && incoming.edit && !allInferred()) {
        get("edit").click();
        const {ready} = response;
        requestAnimationFrame(() => {
          if (requested === generation && !document.hidden && !canvas.hidden && canvas.width && canvas.height &&
              !surface?.active && get("error").hidden) ready();
        });
      }
      // Only the local bridge may opt into automatic presentation. A Web
      // projection cannot grant permission to send the image to a worker.
      if (!shared && response.surfacePreferred === true) surface?.start();
    } catch {
      clearSubject();
      subject.disabled = false;
      photoStatus.textContent = failure;
    }
    if (!surface) {
      if (response.surfaceUnavailable === "guide" || (shared && response.isSamV4)) {
        surfaceStatus.textContent = "原生网格生成失败，缺少此人的三维引导。";
      } else if (!shared && response.surfaceUnavailable === "resources") {
        surfaceStatus.textContent = "原生网格生成失败，本机网格资源不可用。";
      }
    }
  }
  const warning = get("switch-warning");
  get("keep-subject").onclick = () => warning.close();
  subject.onchange = () => {
    if (!photo || subject.disabled || warning.open) return;
    const index = Number(subject.value);
    if (estimate?.index === index) return;
    if (!estimate || (input.value.trim() === estimate.saved.name && body === estimate.saved.body)) {
      return choose(index);
    }
    subject.value = String(estimate.index);
    get("discard-subject").onclick = () => {
      warning.close();
      subject.value = String(index);
      return choose(index);
    };
    warning.showModal();
  };
  bindFrame();
  function bindFrame() {
    for (const mode of ["pair","overlay"]) get(mode).onclick = () => {
      if (samPhoto && whole && mode === "overlay") fullFrame(false);
      layout(mode,framed || (!samPhoto && whole));
    };
    // Cropping the captured mesh changes only the aperture. The editor
    // still needs its fitted camera when returning to a photo.
    function photoCrop() {
      if (samPhoto) fullFrame(false);
      framePhoto(!samPhoto || framed);
    }
    focusSubject.onclick = () => {
      setFocus(!focused);
      photoCrop();
    };
    get("estimated").onclick = () => {
      if (samPhoto && !surface?.mesh) return;
      if (samPhoto) setFocus(false);
      setFocal();
      framePhoto(true);
    };
    wholeBody.onclick = () => {
      if (samPhoto && !surface?.mesh) return;
      if (whole) return photoCrop();
      if (canvas.hidden) visibility(false);
      fullFrame(true);
      layout("pair",false);
      const fit = surface?.mesh ? {zoom:1} : wholeCamera();
      if (fit) update({panX:0,panY:0,ground:false,...fit});
    };
  }
  function wholeCamera() {
    const {width,height} = canvas.getBoundingClientRect();
    if (!width || !height) return;
    const {yaw,pitch,focal35} = view;
    const camera = PoseModel.camera({width,height,yaw,pitch,focal35});
    const points = Object.values(PoseModel.landmarks(body,figure.value)).map(camera.rotate);
    // Centre a new shot on the pelvis. Keep the photo aperture separate:
    // its close-up eye position can be behind a foot after orbiting.
    const margin = .24;
    if (camera.distance) {
      const f = camera.distance*camera.scale;
      // Fit the same hand/foot allowance as a sphere against both pairs
      // of frustum planes. Near joints require more room than far ones.
      const reach = (axis,k) => Math.max(...points.map(p=>p[2]+k*Math.abs(p[axis])))+margin*Math.hypot(1,k);
      const distance = Math.max(reach(0,2*f/width),reach(1,2*f/height));
      return {zoom:camera.distance/distance,lensX:0,lensY:0,lensScale:Math.hypot(width,height)*distance/f};
    }
    const radius = axis => Math.max(...points.map(p => Math.abs(p[axis]))) + margin;
    const scale = Math.min(width/(2*radius(0)),height/(2*radius(1)));
    const {lensScale,lensX,lensY} = estimate?.frame(figure.value,{width,height,focus:focused}).view || view;
    return {zoom:scale/camera.scale,lensScale,lensX,lensY};
  }
  function setFocus(value) {
    focused = value;
    focusSubject.setAttribute("aria-pressed",focused);
    focusSubject.textContent = focused ? "查看全图" : "聚焦人物";
  }
  get("hide-figure").onclick = () => {
    visibility(!canvas.hidden);
    framePhoto(framed);
  };
  const present = get("independent");
  const enterTitle = present.title;
  const heading = document.querySelector("h1"), viewerTitle = heading.textContent;
  let presenting = false;
  present.onclick = () => {
    presenting = !presenting;
    cancelGesture();
    if (editing) get("edit").click();
    if (estimate) discard();
    else clearOptics();
    if (presenting) present.setAttribute("aria-keyshortcuts","Escape");
    else present.removeAttribute("aria-keyshortcuts");
    looks.close();
    for (const id of ["title","edit","export","look-toggle"]) get(id).hidden = presenting;
    if (PoseVersions.fileOnly) get("look-toggle").hidden = true;
    document.body.classList.toggle("presenting",presenting);
    heading.textContent = presenting ? "白模示范中" : viewerTitle;
    present.textContent = presenting ? "退出示范" : "独立示范";
    present.title = presenting ? "退出示范 (Esc)，保留白模" : enterTitle;
    (presenting ? canvas : present).focus();
    update({});
  };
  document.addEventListener("keydown", e => {
    if (e.key === "Escape" && (presenting || drag)) {
      e.preventDefault();
      if (presenting) present.click();
      else cancelGesture();
      return;
    }
    if (!editing || e.defaultPrevented || e.isComposing || e.altKey || e.target.tagName === "INPUT" ||
        get("export-panel").open || warning.open || !(e.metaKey || e.ctrlKey)) return;
    const key = e.key.toLowerCase();
    if (key !== "z" && !(e.ctrlKey && key === "y")) return;
    e.preventDefault();
    get(e.shiftKey || key === "y" ? "pose-redo" : "pose-undo").click();
  });

  new ResizeObserver(() => framePhoto(framed)).observe(main);
  reset();
  const demo = globalThis.webkit?.messageHandlers?.poseDemo;
  function applyLook(look) {
    const automatic = !look;
    look ??= {figure:defaultFigure,hair:defaultHair};
    figure.value = look.figure;
    const available = Boolean(figure.value);
    if (!available) figure.value = defaultFigure;
    hair.value = available ? look.hair : defaultHair;
    const nextHair = automatic && editableSAM ? undefined : hair.value || defaultHair;
    if (!changeLook(nextHair,undefined,look.face ?? "maid")) return null;
    return figure.value === look.figure && hair.value === look.hair;
  }
  const looks = characterLooks(get,applyLook,!photo && !demo && (!original || editableSAM),
    () => ({figure:view.figure,hair:view.hair,...(view.face && {face:view.face})}));
  // Opening the character row changes the viewport. Re-align immediately,
  // even if the next gesture arrives before ResizeObserver has fired.
  get("look-toggle").addEventListener("click",() => framePhoto(framed));
  if (demo) {
    visibility(true,true);
    get("title").textContent = "正在核对白模…";
    demo.postMessage(-1).then(snapshot => {
      if (snapshot.look) applyLook(editableSAM ? {figure:"sam",hair:snapshot.look.hair,face:snapshot.look.face} : snapshot.look);
      PoseViewer.show(snapshot.body,snapshot);
      visibility(false);
      present.click();
    }).catch(() => {
      get("title").textContent = "授权或画面已变化，请关闭后重新检索。";
    });
  } else if (photo) {
    if (!shared) window.addEventListener("pagehide",() => stopComparison(),{once:true});
    choose(-1);
  }

  return {
    verify:shared?.verify,
    get body() { return structuredClone(body); },
    get view() { return {...view, trusted, headTurn:displayedTurn()}; },
    get snapshot() { return surface?.active ? null : body && structuredClone({initial,...current()}); },
    show(points, options={}) {
      const next = PoseModel.fit(points);
      const labels = provenance(next, options.sources || {}, "original", options.evidence);
      const turn = options.headTurn || 0, hide = options.estimatedTorso !== true;
      const prepared = prepareFigure(next,{sources:labels,mirrored:false,headTurn:turn,trusted:hide});
      clearEdits();
      sources = labels;
      evidence = {};
      for (const key of Object.keys(next)) {
        const row = options.evidence?.[key];
        if (!row) continue;
        const entry = {};
        if (["visible","occluded","missing","unknown"].includes(row.visibility)) entry.visibility = row.visibility;
        if (["reliable","uncertain","unknown"].includes(row.depth)) entry.depth = row.depth;
        if (Number.isFinite(row.confidence) && row.confidence >= 0 && row.confidence <= 1) entry.confidence = row.confidence;
        evidence[key] = entry;
      }
      manual = [];
      mirrored = false;
      // Keep weak torso estimates visible for review, with the same
      // evidence and trusted-only toggle as every other comparison.
      headTurn = turn;
      trusted = hide;
      initial = next;
      change(next,prepared);
    }
  };
})();
