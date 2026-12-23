const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const { Window } = require("happy-dom");
const { setImmediate: tick } = require("node:timers/promises");

const get = selector => document.querySelector(selector);
const all = selector => Array.from(document.querySelectorAll(selector));
const click = selector => get(selector).click();
const member = n => ({ id: "sample-" + n, revision: String(n), box: [.12, .18, .3, .54] });
const group = n => ({ id: "group-" + n, name: n === 1 ? "<云>" : "", count: 4, cover: member(n) });
const page = (groups, version = "v1", total = groups.length) => ({ state: "ok", groups, total, version });
const list = page([group(1), group(2)]);
const item = n => ({ name: n + ".jpg", revision: String(n), rating: { stars: 4, base: [] }, files: [], marks: {} });
const photos = (rows, count = rows.length) => ({ items: rows, online: true, count });
async function gallery(t, respond = () => list, search = body => ({ ...photos([item(1)]), faceGroups: body.faceGroups })) {
  const win = new Window({ url: "https://127.0.0.1/", settings: {
    disableJavaScriptFileLoading: true, disableCSSFileLoading: true,
    navigation: { disableMainFrameNavigation: true }, handleDisabledFileLoadingAsSuccess: true
  } });
  t.after(() => win.happyDOM.close());
  global.document = win.document;
  win.WebSocket = undefined;
  document.write(fs.readFileSync(__dirname + "/web/index.html", "utf8"));
  const groups = [], searches = [], catalog = [];
  global.fetch = async (url, options) => {
    if (url.startsWith("/api/photos?")) {
      catalog.push(url);
      return Response.json(photos([item(81), item(82)]));
    }
    const body = JSON.parse(options.body);
    if (url === "/api/selection" && body.active === true && Object.keys(body).length === 1)
      return Response.json({state:"ok", remaining:120});
    (url === "/api/face-groups" ? groups : searches).push(body);
    const reply = await (url === "/api/face-groups" ? respond : search)(body);
    return reply instanceof Response ? reply : Response.json(reply);
  };
  await import("./web/gallery.js?" + crypto.randomUUID());
  await tick();
  return { groups, searches, catalog, win };
}

test("opening People loads only the directory, leaving the contact sheet and selection intact", async t => {
  const { groups } = await gallery(t);
  assert.equal(groups.length, 0);
  const frame = get("#frames button");
  click("#faces");
  await tick();
  assert.equal(groups[0].action, "list");
  assert.equal(groups[0].offset, 0);
  assert.ok(groups[0].limit <= 80);
  assert.equal(all("#face-grid .face-choice").length, 2);
  assert.match(get("#face-grid").textContent, /<云>/);
  assert.equal(get("#face-grid img").getAttribute("src"), "/api/photos/1/thumb?portrait=1");
  click("#face-close");
  assert.equal(get("#frames button"), frame);
  assert.equal(get("#face-grid").childElementCount, 0);
});

test("a same-frame people search is posted before pagination and can become an any-person search", async t => {
  const hits = Array.from({ length: 73 }, (_, i) => item(i + 1));
  const { searches } = await gallery(t, undefined, body => ({
    ...photos(hits.slice(body.offset, body.offset + body.limit), hits.length), faceGroups: body.faceGroups
  }));
  click("#faces");
  await tick();
  for (const choice of all("#face-grid .face-choice")) choice.click();
  assert.equal(all("#face-grid .face-choice[aria-pressed=true]").length, 2);
  click("#face-apply");
  await tick();
  const expected = { version: "v1", groups: ["group-1", "group-2"], mode: "all" };
  assert.deepEqual(searches[0].faceGroups, expected);
  assert.equal(searches[0].strictOnly, true);
  assert.equal(all("#frames img").length, 72);
  assert.equal(all("#face-applied .face-chip").length, 2);
  click("#next");
  await tick();
  assert.deepEqual(searches[1].faceGroups, expected);
  assert.equal(searches[1].offset, 72);
  assert.match(get("#frames").textContent, /73.jpg/);
  click("#faces");
  await tick();
  click("#face-any");
  click("#face-apply");
  await tick();
  assert.deepEqual(searches[2].faceGroups, { ...expected, mode: "any" });
  click("#face-applied .face-chip");
  await tick();
  assert.deepEqual(searches[3].faceGroups.groups, ["group-2"]);
  click("#face-applied .face-chip");
  await tick();
  assert.match(get("#frames").textContent, /81.jpg/);
});

for (const reason of ["stale", "legacy", "different selection"]) {
  test("a " + reason + " page cannot silently show a wider selection", async t => {
    const { searches, catalog } = await gallery(t, undefined, body => {
      if (!body.offset) return { ...photos([item(1)], 75), faceGroups: body.faceGroups };
      if (reason === "stale") return Response.json({state:"stale"}, { status:409 });
      return { ...photos([item(999)]), faceGroups: reason === "legacy" ? undefined : {...body.faceGroups, mode:"any"} };
    });
    click("#faces");
    await tick();
    click("#face-grid .face-choice");
    click("#face-apply");
    await tick();
    click("#next");
    await tick();
    assert.equal(get("#frames").childElementCount, 0);
    assert.match(get("#face-applied").textContent, /重新选择/);
    assert.equal(get("#face-applied img"), null);
    click("#search");
    await tick();
    assert.equal(catalog.length, 1);
    assert.equal(searches.length, 2);
    click("#face-remove");
    await tick();
    assert.equal(catalog.length, 2);
  });
}

test("the main search combines people, stars, dates and an AI description with the selected model", async t => {
  const { searches, win } = await gallery(t, undefined, body => ({ ...photos([item(2)]), profile:body.profile,
    faceGroups:body.faceGroups, eligible:1, coverage:1 }));
  get("#description").focus();
  await tick();
  assert.equal(get("#face-panel").hidden, false);
  click("#face-grid .face-choice");
  get("#quick-start").value = "2024-06-01";
  get("#quick-end").value = "2024-07-20";
  get("#quick-rating").value = "4";
  get("#description").value = "海边逆光";
  click("#face-apply");
  await tick();
  assert.equal(searches[0].query, "海边逆光");
  assert.match(searches[0].profile, /Gemma/);
  assert.deepEqual(searches[0].conditions.include, [
    { day: { _0: "2024-06-01", _1: "2024-07-20" } }, { stars: { _0: 4 } }
  ]);
  assert.deepEqual(searches[0].faceGroups, { groups:["group-1"], mode:"all", version:"v1" });
  assert.equal(all("#applied-rules button").length, 2);
  assert.equal(get("#face-panel").hidden, true);
  click("#applied-rules button");
  await tick();
  assert.equal(searches[1].query, "海边逆光");
  assert.deepEqual(searches[1].faceGroups, searches[0].faceGroups);
  click("#reset-search");
  await tick();
  assert.equal(get("#face-applied").hidden, true);
});

test("selections span directory pages and name searches, and old responses cannot overwrite a later search", async t => {
  const deferred = Promise.withResolvers();
  const { win, groups, searches } = await gallery(t, body => body.q === "甲" ? deferred.promise :
    body.q === "乙" ? page([group(7)]) : body.offset ? page([group(3)],"v1",3) : page(list.groups, "v1", 3));
  click("#faces");
  await tick();
  click("#face-grid .face-choice");
  click("#face-more");
  await tick();
  assert.equal(groups[1].version, "v1");
  assert.equal(groups[1].offset, 2);
  assert.equal(all("#face-grid .face-choice").length, 3);
  click("#face-grid .face-tile:last-child .face-choice");
  const query = get("#face-query");
  for (const q of ["甲","乙"]) {
    query.value = q;
    query.dispatchEvent(new win.KeyboardEvent("keydown",{key:"Enter"}));
  }
  await tick();
  deferred.resolve(page([group(8)]));
  await tick();
  assert.match(get("#face-grid img").src, /\/7\/thumb/);
  click("#face-grid .face-choice");
  click("#face-apply");
  await tick();
  assert.deepEqual(searches[0].faceGroups.groups, ["group-1","group-3","group-7"]);
});

test("rename a candidate in place without writing a person or a model profile", async t => {
  let saved;
  const { groups, win } = await gallery(t, body => {
    if (body.action === "rename") {
      saved = body.name;
      return { state:"ok", version:"v2", group:body.group };
    }
    return saved ? page([{...group(1),name:saved}], "v2") : list;
  });
  click("#faces");
  await tick();
  click("#face-grid .face-name");
  const field = get("#face-grid input");
  field.value = "   初夏   ";
  field.dispatchEvent(new win.KeyboardEvent("keydown",{key:"Enter"}));
  await tick();
  assert.deepEqual(groups[1], { action:"rename", group:"group-1", name:"初夏", version:"v1" });
  assert.equal(get("#face-grid .face-name").textContent, "初夏");
});

test("inspect faces across pages, change a cover and split a proper subset into its own group", async t => {
  let version = "v1", cover = member(1);
  const { groups } = await gallery(t, body => {
    const existing = {...group(1), cover};
    if (body.action === "members") {
      if (body.group === "split") return {state:"ok", version, total:2, group:{...existing,id:"split",count:2},members:[member(1),member(4)]};
      return {state:"ok", version, total:4, group:existing, members: body.offset ? [member(3),member(4)] : [member(1),member(2)]};
    }
    if (body.action === "cover") {
      version = "v2";
      cover = member(2);
      return {state:"ok",version,group:body.group};
    }
    if (body.action === "split") return {state:"ok",version:version="v3",group:"split"};
    return page([existing], version);
  });
  click("#faces");
  await tick();
  click(".face-manage");
  click(".face-details");
  await tick();
  assert.equal(all("#face-grid .face-member").length, 2);
  click(".face-member");
  assert.ok(get("#face-cover").disabled);
  click(".face-member");
  all(".face-member")[1].click();
  click("#face-cover");
  await tick();
  assert.deepEqual(groups.find(row => row.action === "cover"), {action:"cover", version:"v1", group:"group-1", member:"sample-2"});
  click(".face-member");
  click("#face-more");
  await tick();
  assert.equal(all(".face-member").length, 4);
  all(".face-member")[3].click();
  click("#face-split");
  click("#face-confirm");
  await tick();
  assert.deepEqual(groups.find(row => row.action === "split"), {action:"split", version:"v2", group:"group-1", members:["sample-1","sample-4"]});
  assert.equal(groups.at(-1).group, "split");
  assert.equal(groups.at(-1).version, "v3");
  assert.equal(all(".face-member").length, 2);
  all(".face-member").forEach(button => button.click());
  assert.ok(get("#face-split").disabled);
});

test("People offers merge before any selection and keeps the chosen portrait above the ranked alternatives", async t => {
  const { groups } = await gallery(t, body => body.action === "similar" ? page([group(8), group(3)]) : list);
  click("#faces");
  await tick();
  const start = get("#face-merge-start");
  assert.equal(start?.textContent, "合并人脸");
  assert.ok(!start.hidden && !start.disabled);
  start.click();
  await tick();
  assert.match(get("#face-keep").textContent, /选择.*保留/);
  click(".face-choice");
  await tick();
  assert.deepEqual(groups.at(-1), { action:"similar", group:"group-1", version:"v1", offset:0, limit:48 });
  assert.match(get("#face-keep").textContent, /保留.*<云>/);
  assert.match(get("#face-keep").textContent, /按相似度排序/);
  assert.match(get("#face-keep img").src, /\/1\/thumb/);
  assert.deepEqual(all("#face-grid img").map(img => img.getAttribute("src")),
    ["/api/photos/8/thumb?portrait=1", "/api/photos/3/thumb?portrait=1"]);
  assert.equal(get("#face-grid .face-manage"), null);
  assert.ok(get("#group-actions").hidden);
  assert.ok(get("#merge-apply").disabled);
});

test("merge keeps the destination first across pages and searches, then offers another merge on the refreshed group", async t => {
  const { groups, win } = await gallery(t, body => {
    if (body.action === "merge") return { state:"ok", group:"group-1", version:"v2" };
    if (body.action === "members") return { state:"ok", version:"v2", total:12,
      group:{ ...group(1), count:12 }, members:[member(1),member(2)] };
    if (body.action !== "similar") return list;
    if (body.version === "v2") return page([], "v2");
    if (body.q) return page([{...group(5),name:"新月"}]);
    return page([group(body.offset ? 4 : 2)], "v1", 2);
  });
  click("#faces");
  await tick();
  click("#face-merge-start");
  await tick();
  click(".face-choice");
  await tick();
  click(".face-choice");
  click("#face-more");
  await tick();
  assert.deepEqual(groups.at(-1), { action:"similar", group:"group-1", version:"v1", offset:1, limit:48 });
  assert.equal(all(".face-choice[aria-pressed=true]").length, 1);
  const query = get("#face-query");
  query.value = "新月";
  query.dispatchEvent(new win.KeyboardEvent("keydown", { key:"Enter" }));
  await tick();
  assert.deepEqual(groups.at(-1), { action:"similar", group:"group-1", version:"v1", offset:0, limit:48, q:"新月" });
  click(".face-choice");
  assert.equal(all("#face-chosen .face-chip").length, 2);
  click("#merge-apply");
  assert.ok(!get("#face-verify").hidden);
  assert.match(get("#face-question").textContent, /<云>.*封面.*其他组名.*别名.*人工标注不变/);
  assert.match(get("#face-question img").src, /\/1\/thumb/);
  click("#face-cancel");
  assert.equal(all("#face-chosen .face-chip").length, 2);
  assert.ok(!groups.some(row => row.action === "merge"));
  click("#merge-apply");
  click("#face-confirm");
  await tick();
  assert.deepEqual(groups.filter(row => row.action === "merge"),
    [{action:"merge", version:"v1", groups:["group-1","group-2","group-5"]}]);
  assert.deepEqual(groups.at(-1), { action:"members", group:"group-1", version:"v2", offset:0, limit:48 });
  assert.equal(get("#face-count").textContent, "12 张");
  assert.ok(!get("#face-merge-start").hidden && !get("#face-merge-start").disabled);
  click("#face-merge-start");
  await tick();
  assert.deepEqual(groups.at(-1), { action:"similar", group:"group-1", version:"v2", offset:0, limit:48 });
  assert.match(get("#face-keep").textContent, /12 张/);
  assert.match(get("#face-status").textContent, /没有.*可合并/);
  assert.equal(all("#face-chosen .face-chip").length, 0);
});

test("back abandons a pending match, and cancel restores the directory search and its independent people selection", async t => {
  const pending = Promise.withResolvers();
  const { win, groups, searches } = await gallery(t, body => body.action === "similar" ? pending.promise :
    body.q ? page([group(1)]) : list);
  click("#faces");
  await tick();
  all(".face-choice")[1].click();
  const query = get("#face-query");
  query.value = "云";
  query.dispatchEvent(new win.KeyboardEvent("keydown", { key:"Enter" }));
  await tick();
  click(".face-manage");
  const action = all("#face-menu button").find(el => el.textContent === "合并人脸");
  assert.ok(action);
  action.click();
  await tick();
  assert.equal(groups.at(-1).group, "group-1");
  assert.equal(query.value, "");
  click("#merge-cancel");
  await tick();
  pending.resolve(page([group(8)]));
  await tick();
  assert.equal(query.value, "云");
  assert.equal(get("#face-keep img"), null);
  assert.match(get("#face-grid img").src, /\/1\/thumb/);
  assert.match(get("#face-chosen img").src, /\/2\/thumb/);
  click("#face-merge-start");
  await tick();
  assert.equal(groups.at(-1).group, "group-2");
  click(".face-choice");
  click("#merge-apply");
  const escape = () => document.dispatchEvent(new win.KeyboardEvent("keydown", { key:"Escape" }));
  escape();
  assert.equal(get("#face-verify").hidden, true);
  escape();
  await tick();
  assert.equal(get("#face-panel").hidden, false);
  assert.equal(get("#face-keep").hidden, true);
  assert.ok(!groups.some(row => row.action === "merge"));
  click("#face-apply");
  await tick();
  assert.deepEqual(searches[0].faceGroups.groups, ["group-2"]);
});

test("typing a new name prevents paging the preceding matches, and back allows a different destination", async t => {
  const { win, groups } = await gallery(t, body => body.action === "similar" ? page([group(8)],"v1",2) : list);
  click("#faces");
  await tick();
  click("#face-merge-start");
  await tick();
  click(".face-choice");
  await tick();
  click(".face-choice");
  assert.equal(get("#face-more").hidden, false);
  get("#face-query").value = "霞";
  get("#face-query").dispatchEvent(new win.Event("input"));
  assert.equal(get("#face-more").hidden, true);
  click("#face-back");
  await tick();
  assert.match(get("#face-keep").textContent, /选择.*保留/);
  all(".face-choice")[1].click();
  await tick();
  assert.equal(groups.at(-1).group, "group-2");
  assert.equal(groups.at(-1).q, undefined);
  assert.ok(get("#merge-apply").disabled);
  assert.equal(all("#face-chosen img").length, 0);
});

for (const error of ["changed version", "target included", "stale", "offline"]) {
  test("merge removes previews and cannot submit after " + error, async t => {
    const pending = Promise.withResolvers();
    const { groups, win } = await gallery(t, body => body.action !== "similar" ? list :
      body.offset ? pending.promise : page([group(2)],"v1",2));
    click("#faces");
    await tick();
    click(".face-choice");
    click("#face-merge-start");
    await tick();
    click(".face-choice");
    click("#face-more");
    if (error === "offline") win.dispatchEvent(new win.Event("offline"));
    pending.resolve(error === "stale" ? {state:"stale"} :
      page([group(error === "target included" ? 1 : 3)], error === "changed version" ? "v2" : "v1", 2));
    await tick();
    assert.equal(all("#face-panel img").length, 0);
    assert.doesNotMatch(get("#face-panel").textContent, /<云>/);
    assert.ok(get("#face-panel").hidden || get("#merge-actions").hidden);
    if (error !== "offline") {
      assert.equal(get("#face-more").textContent, "重新加载");
      click("#face-more");
      await tick();
      assert.equal(groups.at(-1).action, "list");
      assert.equal(groups.at(-1).version, undefined);
    }
    assert.ok(!groups.some(row => row.action === "merge"));
  });
}

test("a revoked search permission also removes a merge already open on that search", async t => {
  const pending = Promise.withResolvers();
  const { groups } = await gallery(t, body => body.action === "similar" ? page([group(2)]) : list,
    () => pending.promise);
  click("#faces");
  await tick();
  click(".face-choice");
  click("#face-apply");
  await tick();
  click("#faces");
  await tick();
  click("#face-merge-start");
  await tick();
  click(".face-choice");
  click("#merge-apply");
  assert.equal(get("#face-verify").hidden, false);
  pending.resolve(Response.json({state:"stale"}, {status:403}));
  await tick();
  assert.equal(all("#face-panel img, #face-applied img").length, 0);
  assert.match(get("#face-applied").textContent, /重新选择/);
  click("#face-confirm");
  assert.ok(!groups.some(row => row.action === "merge"));
});

test("the 12-group limit includes the retained group and conflicting selections can be corrected without replay", async t => {
  const matches = Array.from({ length:12 }, (_,i) => group(i + 2));
  const { groups } = await gallery(t, body => body.action === "similar" ? page(matches) :
    body.action === "merge" ? {state:"invalid"} : list);
  click("#faces");
  await tick();
  click(".face-choice");
  click("#face-merge-start");
  await tick();
  all(".face-choice").forEach(button => button.click());
  assert.match(get("#face-note").textContent, /12 组/);
  assert.equal(all(".face-choice[aria-pressed=true]").length, 11);
  click("#merge-apply");
  click("#face-confirm");
  await tick();
  assert.equal(groups.at(-1).groups.length, 12);
  assert.match(get("#face-note").textContent, /同框/);
  assert.ok(get("#face-verify").hidden);
  click("#face-chosen .face-chip");
  assert.equal(all(".face-choice[aria-pressed=true]").length, 10);
  assert.equal(groups.filter(row => row.action === "merge").length, 1);
});

test("an unexpected merge destination never opens someone else's members", async t => {
  const { groups } = await gallery(t, body => body.action === "similar" ? page([group(3)]) :
    body.action === "merge" ? {state:"ok", version:"v2", group:"group-3"} : list);
  click("#faces");
  await tick();
  click(".face-choice");
  click("#face-merge-start");
  await tick();
  click(".face-choice");
  click("#merge-apply");
  click("#face-confirm");
  await tick();
  assert.ok(!groups.some(row => row.action === "members"));
  assert.equal(groups.at(-1).action, "list");
  assert.equal(get("#face-keep img"), null);
  assert.match(get("#face-note").textContent, /未确认/);
});

test("merge shows its destination first, and a stale response never replays an edit", async t => {
  const { groups } = await gallery(t, body => body.action === "merge" ? { state:"stale" } : list);
  click("#faces");
  await tick();
  all(".face-choice").reverse().forEach(button => button.click());
  click("#face-merge");
  assert.equal(groups.length, 1);
  click("#face-cancel");
  click("#face-merge");
  click("#face-confirm");
  await tick();
  assert.deepEqual(groups.filter(row => row.action === "merge"), [
    { action:"merge", version:"v1", groups:["group-2","group-1"] }
  ]);
  assert.match(get("#face-note").textContent, /重新选择/);
  assert.equal(all(".face-choice[aria-pressed=true]").length, 0);
  assert.equal(groups.at(-1).action, "list");
});

test("people intersect an active reference and favorites until the user explicitly asks for a whole-library search", async t => {
  const { searches, win } = await gallery(t, undefined, body => ({
    ...photos([{ ...item(2), marks:{ favorite:{present:true} } }]), coverage:1, eligible:1, profile:body.profile,
    collections:["favorite"], faceGroups:body.faceGroups
  }));
  click("#similar");
  await tick();
  click("#faces");
  await tick();
  click(".face-choice");
  click("#face-apply");
  await tick();
  assert.equal(searches[1].reference, "81");
  get("#collection").value = "favorite";
  get("#collection").dispatchEvent(new win.Event("change"));
  await tick();
  assert.equal(searches[2].reference, "81");
  assert.equal(searches[2].collection, "favorite");
  assert.deepEqual(searches[2].faceGroups, searches[1].faceGroups);
  click("#faces");
  await tick();
  assert.equal(get("#face-global").hidden, false);
  click("#face-global");
  await tick();
  assert.equal(searches[3].strictOnly, true);
  assert.equal(searches[3].collection, "");
  assert.equal(searches[3].reference, undefined);
  assert.deepEqual(searches[3].faceGroups, searches[1].faceGroups);
  assert.equal(get("#collection").value, "");
});

test("choosing more filters leaves the gallery untouched until both people and conditions are applied", async t => {
  const { searches } = await gallery(t);
  get("#description").focus();
  await tick();
  click(".face-choice");
  get("#quick-rating").value = "4";
  click("#quick-more");
  assert.equal(get("#face-applied").hidden, true);
  assert.equal(all("#face-draft .face-chip").length, 1);
  assert.equal(get("#semantic").hidden, false);
  assert.match(get("#frames").textContent, /81.jpg/);
  assert.equal(searches.length, 0);
  click("#apply-search");
  await tick();
  assert.equal(all("#face-draft .face-chip").length, 0);
  assert.equal(all("#face-applied .face-chip").length, 1);
  assert.deepEqual(searches[0].faceGroups.groups, ["group-1"]);
  assert.deepEqual(searches[0].conditions.include, [{stars:{_0:4}}]);
});

test("a temporary face filter is never silently dropped into a wider saved album or resume point", async t => {
  await gallery(t);
  const send = global.fetch, writes = [];
  global.fetch = (url, options) => {
    if (url !== "/api/views") return send(url, options);
    if (options.body) writes.push(options.body);
    return Response.json({views:[]});
  };
  click("#faces");
  await tick();
  click(".face-choice");
  click("#face-apply");
  await tick();
  click("#views");
  await tick();
  assert.equal(get("#save-album").disabled, true);
  assert.equal(get("#save-position").disabled, true);
  assert.match(get("#view-warning").textContent, /人物筛选/);
  get("#view-name").value = "按人物";
  click("#save-album");
  await tick();
  assert.equal(writes.length, 0);
  click("#view-close");
  click("#face-applied .face-chip");
  await tick();
  click("#views");
  await tick();
  assert.equal(get("#save-album").disabled, false);
});

test("screen readers distinguish selecting a face from renaming or organizing its group", async t => {
  await gallery(t);
  click("#faces");
  await tick();
  assert.equal(get(".face-choice").getAttribute("aria-label"), "选择<云>");
  assert.equal(get(".face-name").getAttribute("aria-label"), "修改<云>的名字");
  assert.equal(get(".face-manage").getAttribute("aria-label"), "整理<云>");
  assert.equal(all(".face-name")[1].getAttribute("aria-label"), "为未命名人物 2 添加名字");
});

test("an offline transition clears temporary face previews and never falls through to the whole catalog", async t => {
  const { catalog, win } = await gallery(t, body => body.action === "members" ?
    { state: "ok", version: "v1", group: group(1), total:4, members:[member(1),member(2)] } : list);
  click("#faces");
  await tick();
  click(".face-choice");
  click("#face-apply");
  await tick();
  click("#faces");
  await tick();
  click(".face-choice");
  click(".face-choice");
  click(".face-manage");
  click(".face-details");
  await tick();
  assert.equal(all(".face-member").length, 2);
  assert.equal(all("#face-applied img").length, 1);
  win.dispatchEvent(new win.Event("offline"));
  assert.equal(all("#face-panel img, #face-applied img, #face-draft img").length, 0);
  assert.doesNotMatch(get("#face-panel").textContent, /<云>/);
  assert.match(get("#face-applied").textContent, /重新选择/);
  assert.equal(get("#frames").childElementCount, 0);
  assert.equal(catalog.length, 1);
});

test("face recommendations allow denial, merged conflicts name the constraint", async t => {
  const { groups } = await gallery(t, data => {
    if (data.action === "similar") return page([group(2)]);
    if (data.action === "merge") return {state:"invalid", reason:"models"};
    if (data.action === "deny") return {state:"ok", version:"v2", group:group(1).id};
    return page([group(1), group(2)], data.version);
  });
  click("#faces");
  await tick();
  click(".face-choice");
  click("#face-merge-start");
  await tick();
  click(".face-choice");
  click("#merge-apply");
  click("#face-confirm");
  await tick();
  assert.match(get("#face-note").textContent, /不同模特/);
  click(".face-deny");
  await tick();
  assert.deepEqual(groups.find(row => row.action === "deny"),
    {action:"deny", groups:["group-1","group-2"], version:"v1"});
});

test("ignore a group in Web and recover it from the ignored page without searching", async t => {
  const { groups, searches } = await gallery(t, data => {
    if (data.action === "ignore") return {state:"ok", version:"v2", group:"group-1"};
    if (data.action === "restore") return {state:"ok", version:"v3", group:"group-1"};
    return page(data.ignored ? [group(1)] : [group(1), group(2)], data.version);
  });
  click("#faces");
  await tick();
  click(".face-manage");
  click(".face-ignore");
  await tick();
  assert.deepEqual(groups.find(row => row.action === "ignore"), {action:"ignore", version:"v1", group:"group-1"});
  click("#face-ignored");
  await tick();
  assert.equal(groups.at(-1).ignored, true);
  click(".face-restore");
  await tick();
  assert.deepEqual(groups.find(row => row.action === "restore"), {action:"restore", version:"v2", group:"group-1"});
  assert.equal(searches.length, 0);
});

test("Web reviews a Mac conflict and reverses a synchronized merge by event ID", async t => {
  const { groups } = await gallery(t, body => {
    if (body.action === "history") return {state:"ok", version:"v1", more:false, entries:[
      {id:"conflict", source:"Mac", name:"小云", action:"link", review:"models", canUndo:false},
      {id:"merge", source:"Mac", name:"南", action:"merge", canUndo:true}
    ]};
    if (body.action === "undo") return {state:"ok", group:"group-1", version:"v2"};
    return page(list.groups, body.version || "v1");
  });
  click("#faces");
  await tick();
  click("#face-history");
  await tick();
  assert.match(get("#face-log").textContent, /待核对/);
  assert.equal(all("#face-log .face-undo").length, 1);
  click("#face-log .face-undo");
  await tick();
  assert.deepEqual(groups.find(q => q.action === "undo"), {action:"undo", version:"v1", event:"merge"});
  assert.equal(all("#face-grid .face-choice").length, 2);
});
