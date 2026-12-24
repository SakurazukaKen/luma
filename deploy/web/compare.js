import { watchGestures, watchTrackpad } from "./gestures.js";

// Set to true only when deployment prepends pose-female.js to pose-model.js.
// Those sites serve no separate mesh and must not declare PoseFemale twice.
const bundledMannequin = false;

// Use the same site-local classic scripts as the editor. The gallery has no
// reason to load the mesh when someone is only culling or annotating.
let loading;
export async function loadMannequin() {
  if (typeof PoseModel !== "undefined") return PoseModel;
  function script(src) {
    return new Promise((resolve, reject) => {
      const el = document.createElement("script");
      el.src = src;
      el.onload = resolve;
      el.onerror = reject;
      document.head.append(el);
    });
  }
  loading ??= (async () => {
    if (!bundledMannequin && typeof PoseFemale === "undefined") await script("/static/pose-female.js");
    await script("/static/pose-model.js");
    return PoseModel;
  })().finally(() => { loading = undefined; });
  return loading;
}

// A verified surface is the only body shown here. Keep the original photo,
// renderer and controls scoped to this subject's live comparison.
export function showMannequin(get, {model, projection, bitmap, loadSurface, character}, signal, failed) {
  const win = document.defaultView;
  const host = get("preview"), source = get("photo"), figure = get("figure");
  const frame = model.surfaceFrame(projection);
  const faceSelect = get("surface-face"), hairSelect = get("surface-hair");
  const gaze = get("surface-gaze");
  const focus = get("focus"), opacity = get("opacity");
  let surface, drag, animation, yaw = 0, pitch = 0, whole = false;
  const lens = get("lens"), slider = get("lens-range");
  const presets = lens.querySelectorAll("[data-focal]");
  const exif = model.validFocal35(projection.focal35) ? projection.focal35 : undefined;
  let manual, adjusting = false;
  function setLens(value) {
    manual = value === exif ? undefined : value;
    const focal = manual ?? exif ?? model.filmDiagonal;
    const label = (manual ? "手调 " : exif ? "EXIF " : "估算 ") + Number(focal.toFixed(2)) + " mm";
    slider.value = String(Math.round(focal));
    slider.setAttribute("aria-valuetext",label);
    get("lens-reading").textContent = label;
    get("lens-reset").textContent = exif ? "恢复 EXIF" : "恢复估算";
    for (const button of presets) button.setAttribute("aria-pressed",String(Number(button.dataset.focal)===focal));
  }
  function adjust(value,continuous=false) {
    adjusting = continuous;
    setLens(value);
    turn(0,0);
  }
  slider.addEventListener("input",()=>adjust(Number(slider.value),true),{signal});
  function finish() {
    if (!adjusting) return;
    adjusting = false;
    turn(0,0);
  }
  for (const event of ["change","blur","pointerup","pointercancel"]) slider.addEventListener(event,finish,{signal});
  win.addEventListener("blur",finish,{signal});
  for (const button of presets) button.addEventListener("click",()=>adjust(Number(button.dataset.focal)),{signal});
  get("lens-reset").addEventListener("click",()=>adjust(),{signal});
  function preferredHair() {
    if (!character) return;
    try {
      const saved = JSON.parse(win.localStorage.getItem("luma2.poseLooks.v1"));
      return model.savedLook(saved?.looks,character)?.hair;
    } catch { /* A character's saved hair is optional. */ }
  }
  function draw(turning=false) {
    if (signal.aborted || !surface?.mesh) return;
    try {
      const focused = focus.getAttribute("aria-pressed") === "true";
      const aperture = frame(null,{width:1,height:1,focus:focused}).clip;
      host.classList.toggle("stacked",host.clientWidth*aperture.height < host.clientHeight*aperture.width);
      const rect = figure.getBoundingClientRect();
      if (!rect.width || !rect.height) return;
      const dragging = !!drag || adjusting;
      const budget = dragging ? 480000 : 2400000;
      const ratio = Math.min(win.devicePixelRatio,2,Math.sqrt(budget/(rect.width*rect.height)));
      const width = Math.round(rect.width*ratio), height = Math.round(rect.height*ratio);
      const {photo,clip} = frame(null,{width,height,focus:focused});
      for (const canvas of bitmap && !turning ? [source,figure] : [figure]) {
        if (canvas.width !== width) canvas.width = width;
        if (canvas.height !== height) canvas.height = height;
        const edges = [clip.top/height,1-(clip.left+clip.width)/width,1-(clip.top+clip.height)/height,clip.left/width];
        canvas.style.clipPath = whole && canvas===figure ? "" : "inset(" + edges.map(v=>Math.max(0,100*v)+"%").join(" ") + ")";
      }
      if (bitmap && !turning) source.getContext("2d").drawImage(bitmap,photo.left,photo.top,photo.width,photo.height);
      const focal35 = manual ?? (whole && !exif ? model.filmDiagonal : undefined);
      const followGaze = gaze.getAttribute("aria-pressed")==="true";
      const pixels = surface.mesh.render({width,height,photo,clip,yaw,pitch,whole,dragging,focal35,followGaze});
      figure.getContext("2d").putImageData(new win.ImageData(pixels,width,height),0,0);
      surface.didDraw();
    } catch { surface.drawFailed(); }
  }
  function originalAngle() {
    yaw = pitch = 0;
    whole = false;
    focus.setAttribute("aria-pressed","false");
    get("surface-whole").setAttribute("aria-pressed","false");
  }
  function layout(mode) {
    if (!bitmap && mode === "overlay") return;
    if (whole && mode === "overlay") originalAngle();
    host.dataset.mode = mode;
    for (const key of ["pair","overlay"]) get(key).setAttribute("aria-pressed",String(key === mode));
    get("opacity-row").hidden = mode !== "overlay";
    draw();
  }
  for (const key of ["pair","overlay"]) get(key).addEventListener("click",()=>layout(key),{signal});
  opacity.addEventListener("input",()=>{
    host.style.setProperty("--opacity",opacity.value/100);
    get("percent").textContent = opacity.value+"%";
  },{signal});
  focus.addEventListener("click",()=>{
    const next = focus.getAttribute("aria-pressed") !== "true";
    originalAngle();
    focus.setAttribute("aria-pressed",String(next));
    draw();
  },{signal});
  function turn(dx,dy) {
    yaw -= dx*.009;
    pitch = Math.max(-Math.PI/2,Math.min(Math.PI/2,pitch+dy*.009));
    animation ??= win.requestAnimationFrame(() => {
      animation = null;
      if (surface.mesh) draw(true);
    });
  }
  figure.addEventListener("pointerdown",event => {
    if (!surface.mesh) return;
    event.stopPropagation();
    if (!drag && event.button === 0) {
      if (event.isTrusted) figure.setPointerCapture(event.pointerId);
      drag = event;
    }
  },{signal});
  figure.addEventListener("pointermove",event => {
    if (event.pointerId !== drag?.pointerId) return;
    turn(event.clientX-drag.clientX,event.clientY-drag.clientY);
    drag = event;
  },{signal});
  function release() {
    if (!drag) return;
    drag = null;
    turn(0,0);
  }
  for (const name of ["pointerup","pointercancel","lostpointercapture"]) {
    figure.addEventListener(name,event => { if (event.pointerId === drag?.pointerId) release(); },{signal});
  }
  win.addEventListener("blur",release,{signal});
  figure.addEventListener("keydown",event => {
    if (!surface.mesh) return;
    const step = {ArrowLeft:[-16,0],ArrowRight:[16,0],ArrowUp:[0,-16],ArrowDown:[0,16]}[event.key];
    if (step) turn(...step);
    else if (event.key === "0") get("surface-reset").click();
    else return;
    event.preventDefault();
    event.stopPropagation();
  },{signal});
  get("surface-reset").addEventListener("click",() => {
    setLens();
    originalAngle();
    draw();
  },{signal});
  gaze.addEventListener("click",() => {
    if (!surface.styled) return;
    gaze.setAttribute("aria-pressed",gaze.getAttribute("aria-pressed")!=="true");
    draw(true);
  },{signal});
  get("surface-whole").addEventListener("click",() => {
    if (whole) return get("surface-reset").click();
    whole = true;
    get("surface-whole").setAttribute("aria-pressed","true");
    layout("pair");
  },{signal});
  function change(message,switching) {
    if (signal.aborted) return;
    if (!surface.active) return failed(message);
    if (!surface.mesh) {
      get("status").textContent = projection.surfaceCached ? "正在读取已保存的 SAM 网格…" : "正在请求生成 SAM 网格…";
      return;
    }
    get("status").textContent = "";
    get("surface-status").textContent = (bitmap ? "" : "无可用的对照原片 · ") + message;
    get("style-tools").hidden = hairSelect.hidden;
    gaze.hidden = !surface.styled;
    source.hidden = get("overlay").hidden = get("pair").hidden = !bitmap;
    host.classList.toggle("mesh-only",!bitmap);
    get("surface-tools").hidden = host.hidden = get("controls").hidden = false;
    document.getElementById("zoom").disabled = true;
    host.toggleAttribute("data-surface",true);
    figure.tabIndex = 0;
    figure.setAttribute("aria-label","SAM 网格，拖动或用方向键旋转，按 0 复位");
    if (switching) return draw();
    lens.hidden = false;
    setLens();
    originalAngle();
    layout("pair");
  }
  surface = model.surfacePreview(get("surface"),projection,{
    samOnly:true,request:loadSurface,change,faceSelect,hairSelect,preferredHair
  });
  const resize = new win.ResizeObserver(()=>draw());
  resize.observe(host);
  signal.addEventListener("abort", () => {
    if (animation) win.cancelAnimationFrame(animation);
    drag = null;
    figure.removeAttribute("tabindex");
    surface.dispose();
    resize.disconnect();
    lens.hidden = true;
    get("lens-reading").textContent = "";
    slider.removeAttribute("aria-valuetext");
    slider.value = "50";
    for (const button of presets) button.setAttribute("aria-pressed","false");
    get("status").textContent = get("surface-status").textContent = "";
    for (const canvas of [source,figure]) canvas.width = canvas.height = 0;
    host.hidden = get("controls").hidden = get("surface-tools").hidden = get("style-tools").hidden = true;
    host.removeAttribute("data-surface");
    document.getElementById("zoom").disabled = false;
  },{once:true});
  surface.start();
}

// The locked revision lives outside the paged list of rating targets.
export function comparePhotos(container, reference, path, actions) {
  let panes = [], full = false, scale = 1, linked = true;
  const wide = document.defaultView.matchMedia("(min-width: 900px) and (min-height: 540px) and (orientation: landscape)");
  let multi = false, candidates;
  const more = document.getElementById("multi");
  more.onclick = () => {
    multi = !multi;
    arrange();
  };
  wide.addEventListener("change", arrange);
  const link = document.getElementById("link-pan");
  link.setAttribute("aria-pressed", "true");
  link.onclick = () => {
    linked = !linked;
    link.setAttribute("aria-pressed", String(linked));
  };

  const face = document.getElementById("place-face");
  const hint = document.getElementById("align-hint");
  const normal = hint.textContent;
  const eyes = document.getElementById("place-eyes");
  const person = document.getElementById("compare-person");
  const targets = new Map();
  let points, target;
  function placing(next) {
    target = next;
    points = next ? new Map() : null;
    for (const button of [face, eyes]) button.setAttribute("aria-pressed", String(button === next));
    hint.textContent = next ? "逐图点同一人的" + (next === eyes ? "眼部" : "脸") + "，再按取消" : normal;
  }
  for (const button of [face, eyes]) button.onclick = () => {
    if (targets.get(person.value) !== button && panes.every(p => p.marks.get(person.value)?.has(button))) {
      placing(null);
      targets.set(person.value, button);
      focusPerson();
    } else placing(target === button ? null : button);
  };

  function addPerson() {
    const item = document.createElement("option");
    item.value = String(person.children.length);
    item.textContent = "人物 " + item.value;
    person.insertBefore(item, person.lastElementChild);
    person.value = item.value;
  }
  const add = document.createElement("option");
  add.value = "new";
  add.textContent = "＋ 其他人";
  person.replaceChildren(add);
  addPerson();
  person.onchange = () => {
    placing(null);
    if (person.value === "new") addPerson();
    focusPerson();
  };

  function focusPerson() {
    const selected = targets.get(person.value);
    for (const p of panes) Object.assign(p, p.marks.get(person.value)?.get(selected) ?? { x: 0, y: 0 });
    if (full !== !!selected) actions.toggleResolution();
    scale = selected === eyes ? 2 : 1;
    draw();
  }

  function place(p, event) {
    if (!points) return false;
    const dimensions = size(p);
    if (!dimensions) return true;
    const rect = p.view.getBoundingClientRect();
    const x = p.x - (event.clientX - rect.left - rect.width / 2) / dimensions[0];
    const y = p.y - (event.clientY - rect.top - rect.height / 2) / dimensions[1];
    if (Math.abs(x) > 0.5 || Math.abs(y) > 0.5) return true;
    points.set(p, { x, y });
    hint.textContent = "已点 " + points.size + " / " + panes.length + " 张";
    if (points.size === panes.length) {
      for (const pane of panes) {
        if (!pane.marks.has(person.value)) pane.marks.set(person.value, new Map());
        pane.marks.get(person.value).set(target, points.get(pane));
      }
      targets.set(person.value, target);
      placing(null);
      focusPerson();
    }
    return true;
  }

  // Displacements are fractions of the photograph, excluding the letterbox.
  // Preserve them across preview/original, layout changes and manual alignment.
  function size(p) {
    const { image, view } = p;
    const w = image.naturalWidth, h = image.naturalHeight;
    if (!w || !h || !view.clientWidth || !view.clientHeight) return;
    const fit = full ? 1 : Math.min(view.clientWidth / w, view.clientHeight / h);
    return [w * fit * scale, h * fit * scale];
  }

  function draw() {
    for (const p of panes) {
      const dimensions = size(p);
      if (!dimensions) continue;
      const [w, h] = dimensions;
      const clamp = (value, room) => Math.sign(value) * Math.min(Math.abs(value), Math.max(0, room / 2));
      const x = clamp(p.x * w, w - p.view.clientWidth);
      const y = clamp(p.y * h, h - p.view.clientHeight);
      p.x = x / w;
      p.y = y / h;
      p.image.style.transform = `translate(${Math.round(x)}px, ${Math.round(y)}px) scale(${scale})`;
    }
  }

  function transform(source, ratio, cx, cy, dx = 0, dy = 0) {
    const dimensions = size(source);
    if (!dimensions) return;
    const rect = source.view.getBoundingClientRect();
    const next = Math.max(full ? 0.25 : 1, Math.min(8, scale * ratio));
    const factor = next / scale;
    const shift = (delta, point, length) => (delta + point * (1 - factor)) / (length * factor);
    const x = shift(dx, cx - rect.left - rect.width / 2, dimensions[0]);
    const y = shift(dy, cy - rect.top - rect.height / 2, dimensions[1]);
    for (const p of panes) {
      if (linked || p === source) {
        p.x += x;
        p.y += y;
      }
    }
    scale = next;
    draw();
  }

  const observer = new document.defaultView.ResizeObserver(draw);
  function pane(item) {
    const view = document.createElement("div");
    const title = document.createElement("span");
    // A new revision never inherits a previous person's position.
    const framing = targets.size ? null : panes[0];
    const p = { view, item, load, title, x: framing?.x ?? 0, y: framing?.y ?? 0, marks: new Map() };

    function load() {
      const image = p.image = document.createElement("img");
      image.alt = item.name;
      const status = document.createElement("small");
      status.textContent = full ? "正在读取原大…" : "正在读取预览…";
      view.replaceChildren(title, status, image);
      image.onload = () => {
        status.remove();
        draw();
      };
      image.onerror = () => {
        const retry = document.createElement("button");
        retry.textContent = (full ? "原大" : "预览") + "不可用 · 重试";
        retry.onclick = load;
        status.replaceWith(retry);
        image.remove();
      };
      image.src = path(item, full ? "full" : "preview");
    }
    load();
    observer.observe(view);
    const adjust = (...args) => transform(p, ...args);
    watchTrackpad(view, event => !event.target.closest("button"), adjust, (event, dx, dy) => {
      // Prefer two-axis pan for pixel scrolling on a magnified photo.
      // Discrete line/page wheels still zoom, as does a wheel at fit.
      if (!event.deltaMode && (full || scale > 1)) {
        event.preventDefault();
        return adjust(1, event.clientX, event.clientY, -dx, -dy);
      }
      if (!dy) return;
      event.preventDefault();
      adjust(Math.exp(-dy / 400), event.clientX, event.clientY);
    });
    p.cancel = watchGestures(view, {
      place: event => place(p, event),
      move: actions.move, grid: actions.grid, info: actions.info, hide: actions.hide,
      zoomed: () => full || scale > 1,
      doubleTap(event) {
        if (full) actions.toggleResolution();
        else transform(p, scale > 1 ? 1 / scale : 2, event.clientX, event.clientY);
      },
      transform: adjust
    });
    return p;
  }

  function release(p) {
    observer.unobserve(p.view);
    p.cancel();
  }

  function arrange() {
    if (!candidates) return;
    more.hidden = !wide.matches || candidates.length < 2;
    const expanded = multi && !more.hidden;
    more.setAttribute("aria-pressed", String(expanded));
    const visible = [reference, ...candidates.slice(0, expanded ? 3 : 1)];
    const next = visible.map((item, i) => {
      const p = panes.find(p => p.item.revision === item.revision) ?? pane(item);
      p.title.textContent = ["参考", "当前", "候选", "候选"][i] + " · " + item.name;
      return p;
    });
    for (const p of panes) if (!next.includes(p)) release(p);
    if (next.length !== panes.length || next.some((p, i) => panes[i] !== p)) placing(null);
    panes = next;
    container.classList.toggle("three", panes.length === 3);
    container.replaceChildren(...panes.map(p => p.view));
  }

  return {
    reference,
    show(items, index) {
      candidates = items.slice(index, index + 3);
      for (let i = index - 1; i >= 0 && candidates.length < 3; i--) candidates.push(items[i]);
      arrange();
    },
    zoom(original) {
      full = original;
      scale = 1;
      container.classList.toggle("original", full);
      for (const p of panes) {
        if (!full) p.x = p.y = 0;
        p.load();
      }
    },
    close() {
      wide.removeEventListener("change", arrange);
      placing(null);
      more.onclick = link.onclick = face.onclick = eyes.onclick = person.onchange = null;
      person.replaceChildren();
      panes.forEach(release);
      panes = [];
      container.classList.remove("original");
      container.replaceChildren();
    }
  };
}
