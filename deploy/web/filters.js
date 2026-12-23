import "./conditions.js";
import { pitches, presets } from "./scene.js";

const fields = { text: "文件名或路径", model: "模特", work: "作品", character: "角色", costume: "服装",
  pitch: "机位", background: "背景", pose: "姿势",
  hair: "发色", clothing: "服装颜色", iris: "瞳色", together: "模特同框", filename: "文件名", path: "路径", camera: "相机", lens: "镜头",
  day: "拍摄日期", stars: "星级", focalLength: "实际 mm", equivalent: "等效 mm" };
const numeric = ["stars", "focalLength", "equivalent"];
const subject = ["model", "work", "character", "costume", "hair", "clothing", "iris", "pose"];

export function filtersPeople(search) {
  return search && [...search.include, ...search.exclude].some(rule => rule.together || subject.includes(Object.keys(rule)[0]));
}

function describeRule(rule) {
  const [kind, { _0: lower, _1: upper }] = Object.entries(rule)[0];
  if (!numeric.includes(kind) && kind !== "day") return fields[kind] + lower;
  const unit = kind === "stars" ? " 星" : kind === "day" ? "" : " mm";
  const prefix = kind === "equivalent" ? "等效 " : "";
  if (lower == null) return prefix + upper + unit + "以下";
  if (upper == null) return prefix + lower + unit + "以上";
  return prefix + (lower === upper ? lower : lower + "–" + upper) + unit;
}

export function filterEditor(get, removeApplied) {
  const rows = get("conditions"), any = get("any");
  for (const name of presets) {
    const option = document.createElement("option");
    option.value = name;
    get("background-options").append(option);
  }
  function input(label) {
    const node = document.createElement("input");
    node.setAttribute("aria-label", label);
    node.autocomplete = "off";
    return node;
  }

  function add(rule = { text: {} }, exclude = false) {
    const [kind, bounds] = Object.entries(rule)[0];
    const row = document.createElement("div"), field = document.createElement("select");
    for (const [key, label] of Object.entries(fields)) {
      const option = document.createElement("option");
      option.value = key;
      option.textContent = label;
      field.append(option);
    }
    field.value = kind;
    field.setAttribute("aria-label", "字段");
    let first = input("下限或关键词");
    const last = input("上限"), omit = input("排除");
    first.value = bounds._0 ?? "";
    last.value = bounds._1 ?? "";
    let previous = kind;
    field.onchange = () => {
      if (field.value !== previous && (previous === "pose" || ["pitch", "background", "pose"].includes(field.value))) {
        first.value = last.value = "";
      }
      previous = field.value;
      const date = field.value === "day";
      last.hidden = !date && !numeric.includes(field.value);
      if (field.value === "pitch") {
        const choice = document.createElement("select");
        choice.setAttribute("aria-label", "机位");
        for (const value of ["", ...pitches]) {
          const option = document.createElement("option");
          option.value = value;
          option.textContent = value || "请选择机位";
          choice.append(option);
        }
        choice.value = pitches.includes(first.value) ? first.value : "";
        first.replaceWith(choice);
        first = choice;
        return;
      }
      if (first.tagName === "SELECT") {
        const text = input("下限或关键词");
        first.replaceWith(text);
        first = text;
      }
      first.removeAttribute("list");
      first.placeholder = date ? "YYYY-MM-DD" : last.hidden ? "包含" : "下限";
      if (field.value === "background") {
        first.setAttribute("list", "background-options");
        first.placeholder = "单个背景名称";
      }
      if (["model", "work", "character", "costume"].includes(field.value)) first.placeholder = "名称或别名";
      if (["hair", "clothing", "iris"].includes(field.value)) first.placeholder = "单个色名";
      if (field.value === "pose") first.placeholder = "单个人工标签，如持剑";
      if (field.value === "together") first.placeholder = "模特名 甲+乙";
      last.placeholder = date ? "YYYY-MM-DD" : "上限";
    };
    omit.type = "checkbox";
    omit.checked = exclude;
    const label = document.createElement("label"), remove = document.createElement("button");
    label.append(omit, "排除");
    remove.textContent = "移除";
    remove.onclick = () => row.remove();
    row.append(field, first, last, label, remove);
    field.onchange();
    rows.append(row);
  }

  function show(search) {
    rows.replaceChildren();
    any.checked = !!search?.any;
    get("candidates").checked = search?.candidates === true;
    search?.include.forEach(rule => add(rule));
    search?.exclude.forEach(rule => add(rule, true));
  }

  function applied(search) {
    const panel = get("applied-search");
    const rules = search && [...search.include, ...search.exclude];
    panel.hidden = !rules?.length;
    if (panel.hidden) return;
    const { include, exclude, any, candidates } = search;
    get("applied-title").textContent = "已应用 · " + rules.length + " 项";
    const same = rule => !any && subject.includes(Object.keys(rule)[0]);
    const summary = get("applied-rules");
    summary.replaceChildren();
    function group(title, items) {
      if (!items.length) return;
      const line = document.createElement("div");
      line.append(title + " · ");
      items.forEach(rule => {
        const value = document.createElement("button");
        value.textContent = describeRule(rule);
        value.setAttribute("aria-label", "移除" + value.textContent);
        value.onclick = () => removeApplied({
          any, ...(candidates && { candidates }),
          include: include.filter(row => row !== rule), exclude: exclude.filter(row => row !== rule)
        });
        line.append(value);
      });
      summary.append(line);
    }
    group(any ? "任一" : "全部", include.filter(rule => !same(rule)));
    group("同一人", include.filter(same));
    group("排除", exclude);
    if (candidates) summary.append("含人工候选");
  }

  function read() {
    const result = { any: any.checked, include: [], exclude: [] };
    if (get("candidates").checked) result.candidates = true;
    for (const row of rows.children) {
      const [field, first, last, omit] = row.querySelectorAll("select,input");
      const key = field.value;
      const bounds = {};
      for (const [i, input] of [first, last].entries()) {
        const text = input.value.trim().normalize("NFC");
        if (input.hidden || !text) continue;
        const value = numeric.includes(key) ? Number(text) : text;
        if (numeric.includes(key) && !Number.isFinite(value)) throw Error("请检查数字范围");
        bounds["_" + i] = value;
      }
      globalThis.validateLumaTag(key, bounds._0);
      if (!Object.keys(bounds).length || bounds._0 > bounds._1) throw Error("请检查条件范围");
      if (key === "together" && !/^[^+]+(?:[+][^+]+){1,11}$/.test(bounds._0)) throw Error("同框请用 + 分隔 2 至 12 位模特名");
      result[omit.checked ? "exclude" : "include"].push({ [key]: bounds });
    }
    return result;
  }

  get("add-condition").onclick = () => add();
  function isApplied(search) {
    const draft = read();
    if (draft.any !== !!search?.any || !!draft.candidates !== !!search?.candidates) return false;
    return ["include", "exclude"].every(type => {
      const current = search?.[type] ?? [];
      return current.length === draft[type].length && current.every((rule, i) => {
        const [kind, bounds] = Object.entries(rule)[0];
        const value = draft[type][i][kind];
        return value && value._0 === bounds._0 && value._1 === bounds._1;
      });
    });
  }
  return { show, read, applied, isApplied };
}

// Accept only an explicit paste. Do not resolve filenames, URLs or gallery
// previews. A fixed-size pixel buffer carries no path or EXIF to the NAS.
export async function screenshot(clipboard) {
  const file = clipboard?.files[0];
  if (!file || !["image/png", "image/jpeg"].includes(file.type) ||
      file.size > 24 * 1024 * 1024 || clipboard.types?.includes("text/uri-list")) {
    throw Error("请粘贴 PNG 或 JPG 截图（最大 24 MB）");
  }
  const image = await createImageBitmap(file);
  const canvas = document.createElement("canvas");
  canvas.width = canvas.height = 256;
  try {
    const ctx = canvas.getContext("2d", { alpha: false });
    ctx.imageSmoothingQuality = "high";
    ctx.drawImage(image, 0, 0, canvas.width, canvas.height);
    const { data } = ctx.getImageData(0, 0, canvas.width, canvas.height);
    let rgb = "";
    for (let i = 0; i < data.length; i += 4) {
      rgb += String.fromCharCode(data[i], data[i + 1], data[i + 2]);
    }
    return btoa(rgb);
  } finally {
    image.close();
    canvas.width = 0;
  }
}
