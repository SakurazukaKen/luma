// NAS queue state lives on the server. Navigation only stops polling.
const el = id => document.getElementById("paths-" + id);
const panel = document.getElementById("paths");
const labels = {expired:"预览已过期",idle:"尚无整理记录",scan:"扫描中",preview:"待选择",run:"整理中",pausing:"正在停止",
  stopped:"已停止扫描",paused:"已暂停",blocked:"等待核对",done:"已结束",failed:"扫描失败"};
let id = "", version, page = 0, timer, busy = false;
const count = n => n.toLocaleString("zh-CN");
const label = item => item.reverse && item.state === "run" ? "撤销中" : labels[item.state];
function options(select, rows, selected) {
  if (JSON.stringify(rows) !== select.dataset.rows) {
    select.replaceChildren(...rows.map(([value, text]) => new Option(text, value)));
    select.dataset.rows = JSON.stringify(rows);
  }
  select.value = selected;
}

function render(data) {
  id = data.id || "";
  version = data.version;
  page = data.page || 0;
  const totals = data.counts || {}, scan = data.state === "scan", choosing = data.state === "preview";
  const active = ["scan","run","pausing"].includes(data.state);
  const done = data.selected - (totals["等待处理"] || 0);
  const moved = totals["已整理"] || 0, undone = totals["已撤销"] || 0;
  const skipped = totals["已停止"] || 0;
  const review = done - moved - undone - skipped;
  const undo = data.state === "done" && Boolean(totals["已整理"]);
  options(el("history"), data.history.map(h=>[h.id,h.at+" · "+(h.scope||"全部图库")+" · "+label(h)]),id);
  el("history").hidden = !id;
  el("status").textContent = !id ? labels.idle : [label(data),"共 "+count(data.total)+" 组",
    choosing || scan ? "可整理 "+count(totals["可整理"]||0)+" 组" :
      ["已整理 "+count(moved), undone && "已撤销 "+count(undone), review > 0 && "待核对 "+count(review),
        skipped && "已停止 "+count(skipped), totals["等待处理"] && "剩余 "+count(totals["等待处理"])].filter(Boolean).join(" · "),
    data.note].filter(Boolean).join("　");
  el("progress").hidden = !active;
  if (scan) el("progress").removeAttribute("value");
  else {
    el("progress").max = data.selected || 1;
    el("progress").value = done || 0;
  }
  el("tools").hidden = !id || scan;
  const category = el("filter").value;
  options(el("filter"), [["","全部分类"], ...Object.entries(totals).map(([k,v])=>[k,k+" · "+count(v)])],
          totals[category] ? category : "");
  el("prev").disabled = page === 0;
  el("next").disabled = !data.more;
  el("page").textContent = "第 "+(page+1)+" 页";
  el("all").hidden = el("clear").hidden = !choosing;
  el("scan").disabled = data.history.some(h=>["scan","run","pausing","paused","blocked"].includes(h.state));
  el("pause").hidden = !scan && data.state!=="run";
  el("pause").textContent = scan ? "停止扫描" : "暂停";
  el("resume").hidden = !["paused","blocked"].includes(data.state);
  el("stop").hidden = data.state!=="paused" || data.moving;
  el("undo").hidden = !undo;
  el("run").hidden = !choosing;
  el("run").textContent = "整理所选 "+count(data.selected||0)+" 组";
  el("confirm-label").hidden = !(choosing || undo);
  const update = () => {
    el("run").disabled = !data.selected || !el("confirm").checked;
    el("undo").disabled = !el("confirm").checked;
  };
  el("confirm").onchange = update;
  update();
  el("list").replaceChildren(...(scan ? [] : data.rows).map(row => {
    const line = document.createElement("label");
    const check = document.createElement("input");
    check.type="checkbox";
    check.checked = row.selected;
    check.disabled = !choosing || row.reason!=="可整理";
    check.onchange = () => load("select",{n:row.n,checked:check.checked});
    const paths = document.createElement("span");
    paths.textContent = (row.src ? row.src + "/" : "") + row.names.join(" + ");
    if (row.dst && row.dst!==row.src) {
      const to = document.createElement("small");
      to.textContent = "→ " + row.dst + "/" + (row.renames ? row.names.map(n=>row.renames[n]).join(" + ") : "");
      paths.append(to);
    }
    const status = document.createElement("span");
    status.textContent = row.reason;
    const hint = document.createElement("small");
    hint.textContent = [...row.disks, row.rule].filter(Boolean).join(" · ");
    status.append(hint);
    line.append(check, paths, status);
    return line;
  }));
  if (active && panel.open) timer=setTimeout(()=>load(),1500);
}

async function load(action="status", extra={}) {
  if (busy) return;
  clearTimeout(timer);
  busy = true;
  el("warn").textContent = "";
  const confirmed = el("confirm").checked;
  if (action!=="status") el("confirm").checked = false;
  panel.setAttribute("aria-busy","true");
  try {
    const response=await fetch("/api/paths",{method:"POST",cache:"no-store",
      headers:{"Content-Type":"application/json","X-Luma-Site":"2"},
      body:JSON.stringify({action,id,version,page,category:el("filter").value,confirmed,...extra})});
    if (response.status===401) throw Error("登录已过期，请重新登录。");
    if (!response.headers.get("Content-Type")?.includes("application/json")) throw Error("NAS 整理服务不可用，请重新连接。");
    const data = await response.json();
    if (!response.ok) throw Error(data.error);
    render(data);
  } catch(error) {
    el("warn").textContent=error.message+" 关闭后可重新打开查询进度。";
  } finally {
    panel.removeAttribute("aria-busy");
    busy = false;
  }
}
el("open").onclick=()=>{
  id=""; page=0; el("filter").value=""; el("confirm").checked=false;
  el("list").replaceChildren();
  el("tools").hidden = true;
  el("status").textContent="正在读取整理记录…";
  panel.showModal(); load();
};
el("close").onclick=()=>panel.close();
panel.onclose=()=>clearTimeout(timer);
panel.addEventListener("keydown",e=>e.stopPropagation());
el("scan").onclick=()=>load("scan",{scope:el("scope").value.trim(),fallback:el("day").value,zone:el("zone").value.trim()});
el("history").onchange=()=>{
  el("confirm").checked=false; el("filter").value="";
  load("status",{id:el("history").value,page:0});
};
el("filter").onchange=()=>load("status",{page:0});
for (const [button,delta] of [["prev",-1],["next",1]]) {
  el(button).onclick=()=>{el("list").scrollTop=0;load("status",{page:page+delta});};
}
for (const action of ["all","clear","pause","resume","stop","run","undo"]) {
  el(action).onclick=()=>{
    if (action==="undo" && !confirm("撤销本批已整理的文件？后来修改过的文件将留在原位。")) return;
    if (action==="run" && !confirm("按预览在 NAS 各自的物理盘内改名？已有同名文件将跳过。")) return;
    load(action);
  };
}
