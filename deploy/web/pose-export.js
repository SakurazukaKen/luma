// A new document from a closed set of fields, never the viewer state or its DOM.
(() => {
  if (globalThis.webkit?.messageHandlers?.posePhotoSAM) return;
  const panel = document.getElementById("export-panel");
  const error = document.getElementById("export-error");
  const formats = document.getElementById("export-formats");
  const preview = document.getElementById("export-preview");
  const content = document.getElementById("export-content");
  const save = document.getElementById("export-download");
  const share = document.getElementById("export-share");
  const status = document.getElementById("export-status");
  const title = document.getElementById("export-title");
  const dismiss = document.getElementById("export-cancel");
  let prepared, action = 0;
  const inferred = snapshot => Object.values(snapshot.sources).includes("inferred");
  function notify(text="", failed=false) {
    status.textContent = failed ? "" : text;
    error.textContent = failed ? text : "";
    error.hidden = !failed;
  }
  // A closed panel or newer request invalidates an in-flight check.
  async function authorized() {
    const current = ++action;
    notify("正在核对授权…");
    if (!await PoseViewer.verify() || current !== action || !panel.open) return false;
    notify();
    return true;
  }
  document.addEventListener("posestop", chooseFormat);
  function chooseFormat() {
    action++;
    notify();
    title.textContent = PoseViewer.view?.figure === "sam" ? "导出标准 SAM 体型" : "导出当前白模";
    dismiss.textContent = "取消";
    prepared = null;
    const canvas = content.querySelector("canvas");
    if (canvas) canvas.width = 0;
    content.replaceChildren();
    formats.hidden = false;
    preview.hidden = true;
  }
  document.getElementById("export").onclick = () => {
    if (!PoseViewer.snapshot) return;
    chooseFormat();
    const native = Boolean(globalThis.webkit?.messageHandlers?.poseExport);
    document.getElementById("export-help").hidden = native;
    for (const button of formats.querySelectorAll("[data-preview]")) {
      button.hidden = native;
    }
    document.getElementById("export-warning").hidden = !inferred(PoseViewer.snapshot);
    document.getElementById("export-warning").textContent = PoseViewer.view.trusted
      ? "可信模式隐藏推测部位，JSON 保留推测坐标及标记。" : "含推测补全，关节来源详见 JSON。";
    panel.showModal();
  };
  dismiss.onclick = () => panel.close();
  panel.onclose = () => { if (!panel.open) chooseFormat(); };
  document.getElementById("export-back").onclick = () => {
    const {trigger} = prepared;
    chooseFormat();
    trigger.focus();
  };

  function poseJSON({body,sources,manual,mirrored,evidence={}}, {yaw,pitch,panX,panY,zoom}) {
    const joints = {};
    for (const [name,position] of Object.entries(PoseModel.fit(body))) {
      const input = evidence[name] || {};
      const visibility = ["visible","occluded","missing"].includes(input.visibility)
        ? input.visibility : "unknown";
      const score = input.confidence;
      const confidence = Number.isFinite(score) && score >= 0 && score <= 1 ? score : null;
      const basis = sources[name] === "demo" ? "demo"
        : sources[name] === "inferred" ? "inferred"
        : sources[name] === "original" ? "estimated" : "unknown";
      const depth = input.depth === "uncertain" ? "uncertain"
        : basis === "estimated" && input.depth === "reliable" ? "reliable" : "unknown";
      const source = manual.includes(name) ? "manual" : basis;
      joints[name] = {position, source, basis, visibility, depth, confidence};
    }
    return JSON.stringify({version:1, units:"m", axes:{x:"left",y:"up",z:"front"},
      camera:{yaw,pitch,panX,panY,zoom}, mirrored, joints}, null, 2);
  }

  // Render the model into a clean buffer. The on-screen canvas may contain
  // comparison overlays or a lower-resolution drag preview.
  function png(kind, snapshot, view) {
    const {body} = snapshot;
    const canvas = document.createElement("canvas");
    const sheet = kind === "views";
    const rect = document.querySelector("main > canvas").getBoundingClientRect();
    const factor = 1920 / Math.max(rect.width,rect.height);
    const width = sheet ? 960 : Math.round(rect.width * factor);
    const height = sheet ? 1280 : Math.round(rect.height * factor);
    if (!width || !height) throw Error("无法确定画幅");
    const transparent = kind === "transparent";
    const background = transparent ? "transparent" : view.background === "light" ? "light" : "dark";
    const options = {width,height,ground:!transparent && view.ground,background};
    const render = PoseModel.prepare(body,view.trusted ? snapshot.sources : null,view.figure,view.hair,view.headTurn,view.face);
    let views = [view];
    if (sheet) {
      // Same scale across all tiles. Leave room past wrists and ankles for
      // fingers and toes, even after edits or an extreme camera zoom.
      const points = Object.values(PoseModel.landmarks(body,view.figure));
      const halfWidth = Math.max(...points.map(([x,,z]) => Math.max(Math.abs(x),Math.abs(z)))) + .24;
      const halfHeight = Math.max(...points.map(([,y]) => Math.abs(y))) + .24;
      const scale = PoseModel.camera(options).scale;
      options.zoom = Math.min(1,width/(2*halfWidth*scale),height/(2*halfHeight*scale));
      const {front,left,back} = PoseModel.presets;
      views = [front,left,back];
    }
    canvas.width = width * views.length;
    canvas.height = height;
    const ctx = canvas.getContext("2d");
    views.forEach((camera,i) => {
      const pixels = render({...camera,...options});
      ctx.putImageData(new ImageData(pixels,width,height),i*width,0);
    });
    if (inferred(snapshot)) {
      ctx.font = "24px system-ui";
      ctx.fillStyle = "rgba(0,0,0,.75)";
      ctx.fillRect(16,16,148,44);
      ctx.fillStyle = "white";
      ctx.fillText(view.trusted ? "已隐藏推测" : "含推测补全",30,46);
    }
    return canvas;
  }

  function download(file, name) {
    const url = URL.createObjectURL(file);
    const link = document.createElement("a");
    link.href = url;
    link.download = name;
    panel.append(link);
    try {
      link.click();
    } finally {
      link.remove();
      window.setTimeout(() => URL.revokeObjectURL(url), 60000);
    }
  }

  save.onclick = async () => {
    if (PoseViewer.verify && !await authorized()) return;
    try {
      download(prepared.file,prepared.name);
      panel.close();
    } catch {
      notify("无法下载，请重试。",true);
    }
  };
  share.onclick = async () => {
    if (PoseViewer.verify && !await authorized()) return;
    const current = prepared;
    notify("正在请求系统分享…");
    share.disabled = true;
    try {
      await navigator.share({files:[current.file]});
      if (current === prepared) notify("已交给系统处理。");
    } catch (cause) {
      if (current !== prepared) return;
      if (cause?.name === "AbortError") notify("已取消分享。");
      else notify("分享未完成，请重试或下载文件。",true);
    } finally {
      if (current === prepared) share.disabled = false;
    }
  };

  function showPreview(trigger, name, file, canvas, payload) {
    share.disabled = false;
    share.hidden = true;
    try {
      if (globalThis.navigator?.share && navigator.canShare) {
        const candidate = new File([file],name,{type:file.type});
        if (navigator.canShare({files:[candidate]})) {
          file = candidate;
          share.hidden = false;
        }
      }
    } catch {
      // A platform may deny the capability check. The Blob is still downloadable.
    }
    prepared = {trigger,file,name};
    title.textContent = trigger.getAttribute("aria-label");
    dismiss.textContent = "关闭";
    const element = canvas || document.createElement("pre");
    if (!canvas) {
      element.textContent = payload;
      element.tabIndex = 0;
    }
    element.setAttribute("aria-label",title.textContent);
    content.replaceChildren(element);
    const size = canvas ? canvas.width + " × " + canvas.height : "版本 1";
    document.getElementById("export-file").textContent = name + " · " + size + " · " + Math.ceil(file.size/1024) + " KB";
    formats.hidden = true;
    preview.hidden = false;
    notify(share.hidden ? "此文件暂不支持系统分享，可直接下载。" : "点「系统分享」可选择保存位置或分享方式。");
    save.focus();
  }

  async function output(kind, trigger) {
    notify();
    try {
      const {snapshot,view} = PoseViewer;
      const canvas = kind === "json" ? null : png(kind,snapshot,view);
      const payload = canvas ? canvas.toDataURL("image/png").split(",")[1] : poseJSON(snapshot,view);
      if (!payload) throw Error("无法生成文件");
      if (canvas && !trigger) canvas.width = 0;
      const native = globalThis.webkit?.messageHandlers?.poseExport;
      if (native) {
        if (await native.postMessage({kind,payload}) === false) {
          notify("已取消保存。");
          return;
        }
      } else {
        const name = kind === "json" ? "Luma-pose.json"
          : kind === "png" ? "Luma-pose.png" : `Luma-pose-${kind}.png`;
        const bytes = canvas ? Uint8Array.from(atob(payload), c => c.charCodeAt(0)) : payload;
        const file = new Blob([bytes],{type:canvas ? "image/png" : "application/json"});
        if (PoseViewer.verify && !await authorized()) return;
        if (trigger) return showPreview(trigger,name,file,canvas,payload);
        // Standalone exports still download synchronously in the original tap event.
        download(file,name);
      }
      panel.close();
    } catch {
      notify("无法导出，请重试。",true);
    }
  }
  for (const button of formats.querySelectorAll("[data-export]")) {
    const kind = button.dataset.export;
    button.onclick = () => output(kind);
    const inspect = document.createElement("button");
    inspect.dataset.preview = kind;
    inspect.textContent = "预览";
    inspect.setAttribute("aria-label","预览" + button.textContent);
    inspect.onclick = () => output(kind,inspect);
    button.after(inspect);
  }
})();
