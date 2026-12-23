// Manual tags follow the photo identity, independently of any frame analysis.
export const pitches = ["俯拍", "平拍", "仰拍"];
const pitchTag = name => "tag:机位：" + name;
const backgroundPrefix = "tag:背景：";
export const presets = ["枫叶", "月亮", "花朵"];
function backgrounds(marks) {
  return Object.keys(marks).filter(field => field.startsWith(backgroundPrefix) &&
    field.length > backgroundPrefix.length && marks[field].present);
}

// A queued edit can change membership before a new listing is available.
// null is unknown and cannot satisfy an exclusion.
export function matchesScene(rule, marks) {
  if (rule.pitch) {
    if (pitches.some(p => marks[pitchTag(p)]?.present === null)) return null;
    const selected = pitches.filter(p => marks[pitchTag(p)]?.present);
    return selected.length === 1 ? selected[0] === rule.pitch._0 : null;
  }
  const field = backgroundPrefix + rule.background._0;
  if (marks[field]?.present === null) return null;
  const known = backgrounds(marks);
  return known.length ? known.includes(field) : null;
}

export function sceneEditor(item, element, commit) {
  function group(name) {
    const node = element("div", "");
    node.setAttribute("role", "group");
    node.setAttribute("aria-label", name);
    return node;
  }
  function chip(name, action, label = name) {
    const button = element("button", name);
    button.setAttribute("aria-label", label);
    button.onclick = action;
    return button;
  }
  const panel = element("section", "");
  panel.className = "scene";
  const pitch = group("相机俯仰");
  const pitchNote = element("small", "");
  pitchNote.setAttribute("role", "status");
  const controls = [...pitches, "未知"].map(name => chip(name,
    () => commit(item, () => pitches.map(p => [pitchTag(p), p === name]))));
  pitch.append(...controls);

  const background = group("背景元素");
  const buttons = presets.map(name => {
    const tag = backgroundPrefix + name;
    return chip(name, () => commit(item, marks => [[tag, !marks[tag]?.present]]));
  });
  background.append(...buttons);
  const custom = element("div", "");
  const title = element("p", "");
  const backgroundNote = element("small", "");
  backgroundNote.setAttribute("role", "status");
  const clear = chip("清空", () => commit(item, marks => backgrounds(marks).map(field => [field, false])), "清空背景");
  const input = element("input", "");
  input.setAttribute("aria-label", "自定义背景");
  input.placeholder = "自定义背景";
  input.autocomplete = "off";
  const warning = element("small", "");
  warning.setAttribute("role", "status");
  const add = chip("添加", () => {
    const draft = input.value;
    const name = draft.trim().normalize("NFC");
    if (!name || [...name].length > 77 || /[\p{C}\p{Z}]/u.test(name.replaceAll(" ", ""))) {
      warning.textContent = "背景名称限 1–77 个可见字符";
      return;
    }
    warning.textContent = "";
    commit(item, () => [[backgroundPrefix + name, true]], () => {
      if (input.value === draft) input.value = "";
    });
  }, "添加背景");
  input.onkeydown = event => {
    if (event.key === "Enter" && !event.isComposing) add.click();
  };
  const heading = element("div", "");
  heading.append(title, clear);
  const editor = element("div", "");
  editor.append(input, add);
  panel.append(element("h4", "人工标注 · 机位与背景"), element("small", "标签由同一照片身份的副本共享"),
    element("p", "相机俯仰"), pitch, pitchNote,
    element("small", "画面倾斜和相对人物方位可在 Mac 查看低可信估计。相机高度与距离未知。"),
    heading, background, backgroundNote, custom, editor, warning);

  function toggle(button, selected, disabled) {
    button.disabled = disabled;
    button.setAttribute("aria-pressed", String(selected));
  }

  function update(marks, disabled) {
    const selected = pitches.filter(p => marks[pitchTag(p)]?.present);
    const conflict = pitches.some(p => marks[pitchTag(p)]?.present === null);
    pitchNote.textContent = conflict ? "机位冲突，请在「整理」中核对。" :
      selected.length > 1 ? selected.join("、") + " 同时存在，请重新选择。" : "";
    for (const button of controls) {
      toggle(button, !pitchNote.textContent && button.textContent === (selected[0] || "未知"), disabled || conflict);
    }
    const active = backgrounds(marks);
    const disputed = Object.keys(marks).filter(field => field.startsWith(backgroundPrefix) && marks[field].present === null);
    backgroundNote.textContent = disputed.length ? "背景冲突，请在「整理」中核对 " +
      disputed.map(field => field.slice(backgroundPrefix.length)).join("、") : "";
    title.textContent = "背景元素 · " + (disputed.length ? "待核对" : active.length ? "多选" : "未知");
    clear.disabled = disabled || !active.length || !!disputed.length;
    input.disabled = add.disabled = disabled;
    for (const button of buttons) {
      const field = backgroundPrefix + button.textContent;
      toggle(button, active.includes(field), disabled || disputed.includes(field));
    }
    custom.replaceChildren();
    for (const field of active) {
      const name = field.slice(backgroundPrefix.length);
      if (presets.includes(name)) continue;
      const remove = chip(name + " ×", () => commit(item, () => [[field, false]]), "移除背景 " + name);
      remove.disabled = disabled;
      custom.append(remove);
    }
  }
  return { item, panel, input, update };
}
