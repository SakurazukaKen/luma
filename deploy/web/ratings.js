// Only committed IndexedDB transactions change the visible rating. A lost
// response leaves the original ID and observed versions intact for replay.
export class RatingQueue {
  constructor(changed, conflict, expired, received) {
    this.received = received;
    this.changed = changed;
    this.conflict = conflict;
    this.expired = expired;
    this.entries = [];
    this.status = "";
  }

  calibrate(win, response, started) {
    const library = response.headers.get("X-Luma-Library");
    if (!library) return;
    const key = "luma2.clock." + library;
    let saved;
    try { saved = JSON.parse(win.localStorage.getItem(key)); } catch {}
    const clock = { library, device: saved?.device ?? this.clock?.device ?? crypto.randomUUID() };
    if (response.headers.has("X-Luma-Budget")) clock.offset = saved?.offset;
    else {
      const server = Number(response.headers.get("X-Luma-Time"));
      if (server) clock.offset = server - Math.round((started + Date.now()) / 2);
      try { win.localStorage.setItem(key, JSON.stringify(clock)); } catch {}
    }
    this.clock = clock;
    this.win = win;
  }

  get visible() {
    return this.entries.filter(row => !row.edit.library || row.edit.library === this.clock?.library);
  }

  async open() {
    this.db = await new Promise((resolve, reject) => {
      const request = indexedDB.open("luma2-ratings", 1);
      request.onupgradeneeded = () => request.result.createObjectStore("edits",
        { keyPath: "seq", autoIncrement: true });
      request.onsuccess = () => resolve(request.result);
      request.onerror = () => reject(request.error);
    });
    this.entries = await this.read();
  }

  read() {
    return this.transaction(store => store.getAll());
  }

  async discard(rows) {
    this.entries = await this.transaction(store => {
      for (const row of rows) store.delete(row.seq);
      return store.getAll();
    });
  }

  transaction(run) {
    return new Promise((resolve, reject) => {
      const tx = this.db.transaction("edits", "readwrite", { durability: "strict" });
      let request;
      try {
        request = run(tx.objectStore("edits"));
      } catch (error) {
        tx.abort();
        reject(error);
        return;
      }
      tx.oncomplete = () => resolve(request.result);
      tx.onabort = () => reject(tx.error);
    });
  }

  current(item) {
    const latest = this.visible.findLast(row => !row.annotation && !row.edit.field && (row.observation
      ? row.observation === (item.observation ?? item.revision)
      : row.edit.photo === item.photo));
    return latest ? { stars: latest.stars, base: [latest.edit.id] } : item.rating;
  }

  marks(item) {
    const marks = { ...item?.marks };
    for (const { edit, present } of this.visible) {
      if (edit.field && edit.photo === item?.photo) {
        marks[edit.field] = { present: edit.undoOf ? present : edit.present, base: [edit.id] };
      }
    }
    return marks;
  }

  annotations(page) {
    const result = { ...page, people: [...page.people], profiles: [...page.profiles] };
    for (const { edit, annotation } of this.entries) {
      if (!annotation || edit.library !== this.clock?.library || edit.person && edit.person.frame !== page.frame) continue;
      const list = edit.person ? result.people : result.profiles;
      const index = list.findIndex(item => item.id === edit.id);
      const local = { ...edit, source: "Web" };
      if (index < 0) list.push(local);
      else list[index] = local;
    }
    return result;
  }

  async add(edit, stars, present) {
    await this.addMany([{ edit, stars, present }]);
  }

  async addMany(rows) {
    // Commit the whole local step before showing any of its edits or sending them.
    if (this.clock) {
      const at = Date.now();
      for (const row of rows) Object.assign(row.edit, this.clock, { at });
    }
    let requests;
    await this.transaction(store => {
      requests = rows.map(row => store.add(row));
      return requests.at(-1);
    });
    rows.forEach((row, i) => this.entries.push({ ...row, seq: requests[i].result }));
    this.status = "";
    this.changed();
    if (!this.clock) return void this.flush();
    this.win.clearTimeout(this.timer);
    this.timer = this.win.setTimeout(() => this.flush(), 2000);
  }

  async resolve(observation, state) {
    if (!this.visible.some(row => row.observation === observation)) return;
    // A second tab may have cancelled or already resolved the same observation.
    // Check the durable queue and bind its edits to a photo in one transaction.
    const ready = new Map();
    let conflict;
    await this.transaction(store => {
      const read = store.getAll();
      read.onsuccess = () => {
        let previous = state.rating;
        const occupied = previous.base.length || previous.stars !== 0 ||
          read.result.some(row => row.edit.photo === state.photo && !row.edit.field);
        for (const { edit, seq, stars, title, observation: pending } of read.result) {
          if (pending !== observation || edit.library && edit.library !== this.clock?.library) continue;
          if (occupied) {
            conflict = title;
            store.delete(seq);
          } else {
            const row = { edit: { ...edit, photo: state.photo, base: previous.base }, seq, stars };
            ready.set(edit.id, { row, previous });
            store.put(row);
            previous = { stars, base: [edit.id] };
          }
        }
      };
      return read;
    });
    this.entries = this.entries.filter(row => row.observation !== observation || row.edit.library && row.edit.library !== this.clock?.library);
    for (const { row } of ready.values()) this.entries.push(row);
    if (conflict) this.conflict(conflict + " · 已有评分记录，请核对后重选");
    if (ready.size) this.flush();
    this.changed();
    return ready;
  }

  flush() {
    this.win?.clearTimeout(this.timer);
    this.timer = undefined;
    if (this.sending || !this.entries.length) return this.sending;
    this.sending = Promise.resolve().then(() => this.deliver());
    return this.sending;
  }

  async deliver() {
    this.changed();
    // A missing photo blocks only changes based on that photo's versions.
    const blocked = new Set();
    const key = edit => edit.version ? edit.id : edit.photo + ":" + (edit.field || "rating");
    let conflict = false;
    try {
      for (;;) {
        if (this.timer) break;
        const available = this.visible.filter(row => (row.edit.photo || row.annotation) && !blocked.has(key(row.edit)));
        const annotation = available[0]?.annotation;
        const rows = annotation ? available.slice(0, 1) : available.filter(row => !row.annotation).slice(0, 100);
        if (!rows.length) break;
        const grouped = rows.length > 1 && rows[0].edit.library;
        if (!grouped) rows.length = 1;
        const body = grouped ? { edits: rows.map(row => row.edit) } : rows[0].edit;
        const response = await fetch(annotation ? "/api/people/" + annotation : "/api/ratings", {
          method: "POST", headers: { "Content-Type": "application/json", "X-Luma-Site": "2",
            "X-Luma-Sent-At": String(Date.now()) },
          body: JSON.stringify(body), signal: AbortSignal.timeout(15000)
        });
        if (response.status === 401) {
          this.status = "登录已过期 · 请刷新";
          this.expired();
          return;
        }
        const data = response.ok && await response.json();
        for (const [i, { edit, seq, title }] of rows.entries()) {
          const result = (grouped ? data?.receipts?.[i] : data) || {};
          const status = result.error ?? response.status;
          const state = edit.field ? result.mark : result.rating;
          if (annotation ? result.status !== "accepted" :
              result.id !== edit.id || result.field !== edit.field || !["accepted", "stale"].includes(result.status) ||
              !Array.isArray(state?.base)) {
            if (status === 409 && title) this.conflict(title);
            conflict ||= status === 409;
            blocked.add(key(edit));
            continue;
          }
          try {
            await this.transaction(store => store.delete(seq));
          } catch {
            this.writeFailed = true;
            this.status = "队列更新失败";
            return;
          }
          this.entries = this.entries.filter(row => row.seq !== seq);
          if (annotation) this.received?.(edit, result.current);
          const disputed = result.status === "stale" || state?.stars === null || state?.present === null;
          if (disputed && title) this.conflict(title);
          conflict ||= disputed;
          this.status = conflict ? "修改冲突" : "已保存";
          this.changed(edit.photo, state, edit.field, result.journal ?? response.headers.get("X-Luma-Journal"));
        }
      }
      if (this.visible.length !== this.entries.length) this.status = "其他图库的修改待核对";
      else if (blocked.size) this.status = conflict ? "修改冲突 · 同步失败" : "同步失败";
    } catch {
      this.status = "离线";
    } finally {
      this.sending = false;
      this.changed();
    }
  }
}
