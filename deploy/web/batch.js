// Freeze the observed versions while the preview is open. The queue must
// submit what the photographer saw, even if a receipt arrives meanwhile.
export function previewBatch(items, ratings, apply, close) {
  const get = id => document.getElementById(id);
  const dialog = get("batch-dialog");
  const stars = get("batch-stars");
  const mode = get("batch-mode");
  const tags = get("batch-tags");
  const save = get("batch-apply");
  const rows = items.map(item => ({ item, rating: ratings.current(item), marks: ratings.marks(item) }));
  const skipped = new Set();
  stars.value = mode.value = tags.value = "";
  save.disabled = true;

  function render() {
    const list = get("batch-rows");
    const summary = get("batch-count");
    list.replaceChildren();
    tags.disabled = !mode.value;
    get("batch-replace").hidden = mode.value !== "replace";
    const names = tags.value.split(/[,，]/).map(s => s.trim().normalize("NFC")).filter(Boolean);
    if (mode.value && (mode.value !== "replace" && !names.length ||
        names.some(name => [...name].length > 80 || /[\p{C}\p{Z}]/u.test(name.replaceAll(" ", ""))))) {
      summary.textContent = "请输入标签，每个标签限 1–80 个可见字符";
      save.disabled = true;
      return;
    }
    const requested = new Set(names.map(name => "tag:" + name));
    const changes = [];
    const selected = () => changes.filter(change => !skipped.has(change.item.photo));
    function count() {
      const included = selected();
      const total = new Set(included.map(change => change.item.photo)).size;
      summary.textContent = "所选 " + rows.length + " 张 · 修改 " + total + " 张 · 跳过 " + (rows.length - total) + " 张";
      save.disabled = !total;
    }
    for (const { item, rating, marks } of rows) {
      const detail = [];
      const start = changes.length;
      if (stars.value !== "") {
        const value = Number(stars.value);
        if (rating.stars === null) detail.push("评分冲突，跳过");
        else if (rating.stars !== value || (!value && !rating.base.length)) {
          detail.push("评分 " + rating.stars + " → " + (value || "清分"));
          changes.push({ item, previous: rating, stars: value });
        }
      }
      if (mode.value) {
        const fields = new Set(requested);
        if (mode.value === "replace") {
          for (const field of Object.keys(marks)) if (field.startsWith("tag:")) fields.add(field);
        }
        for (const field of fields) {
          const previous = marks[field] || { present: false, base: [] };
          const present = mode.value !== "remove" && requested.has(field);
          if (previous.present === null) detail.push(field.slice(4) + " 冲突，跳过");
          else if (previous.present !== present) {
            detail.push((present ? "＋" : "−") + field.slice(4));
            changes.push({ item, previous, field, present });
          }
        }
      }
      const label = document.createElement("label");
      const checkbox = document.createElement("input");
      checkbox.type = "checkbox";
      checkbox.disabled = start === changes.length;
      checkbox.checked = !checkbox.disabled && !skipped.has(item.photo);
      checkbox.onchange = () => {
        if (checkbox.checked) skipped.delete(item.photo);
        else skipped.add(item.photo);
        count();
      };
      label.append(checkbox, " " + item.name + " · " + (detail.join("  ") || "不变"));
      list.append(label);
    }
    count();
    save.onclick = () => {
      save.disabled = true;
      if (dialog.hidden) return;
      close();
      apply(selected());
    };
  }
  for (const field of [stars, mode, tags]) field.oninput = render;
  get("batch-cancel").onclick = close;
  render();
}

export function batchRows(changes, anchor) {
  const batch = crypto.randomUUID().toUpperCase();
  return changes.map(({ item, previous, field, present, stars }) => {
    const id = crypto.randomUUID().toUpperCase();
    const edit = { id, photo: item.photo, base: previous.base, batch, ...(field ? { field, present } : { stars }) };
    const title = item.name + " · " + (field ? "标签 " + field.slice(4) : "评分");
    const change = { ...anchor, id, expected: id, photo: item.photo, field, previous,
      revision: item.revision, excluded: item.excluded, batch, title };
    return { row: { edit, stars, title }, change };
  });
}
