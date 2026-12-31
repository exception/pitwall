(function () {
  const API = window.PitwallAPI;
  const tg = window.Telegram && window.Telegram.WebApp;
  const COLORS = ["#E08A00", "#2563EB", "#16874A", "#7C4DDB", "#D9467A", "#0E7C86"];
  const STATE = { working: "Working", waiting: "Needs you", done: "Finished", error: "Error", idle: "Idle" };
  const $ = (s, el = document) => el.querySelector(s);
  const esc = (s) => String(s ?? "").replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c]);
  const md = (s) => esc(s).replace(/```[a-z]*\n?([\s\S]*?)```/g, "<pre>$1</pre>").replace(/`([^`\n]+)`/g, "<code>$1</code>").replace(/\*\*([^*\n]+)\*\*/g, "<b>$1</b>");
  const ago = (t) => { const s = (Date.now() - t) / 1e3; return s < 60 ? "now" : s < 3600 ? Math.floor(s / 60) + "m" : s < 86400 ? Math.floor(s / 3600) + "h" : Math.floor(s / 86400) + "d"; };
  const haptic = (k) => { try { k === "ok" || k === "warn" || k === "err" ? tg.HapticFeedback.notificationOccurred({ ok: "success", warn: "warning", err: "error" }[k]) : tg.HapticFeedback.impactOccurred(k || "light"); } catch (_) {} };
  const Q = new URLSearchParams(location.search);
  const inTelegram = !!(tg && tg.initData);

  let S = API.state;
  const ui = { tab: Q.get("tab") || "chats", ws: localStorage.getItem("pw.ws"), chat: null, data: null, archivedOpen: Q.get("archived") === "1" };

  // ---------- Telegram chrome ----------
  if (inTelegram) {
    tg.ready(); tg.expand();
    try { tg.disableVerticalSwipes(); } catch (_) {}
    const applyTheme = () => {
      document.documentElement.classList.toggle("light", tg.colorScheme === "light");
      const bg = getComputedStyle(document.documentElement).getPropertyValue("--canvas").trim();
      try { tg.setHeaderColor(bg); tg.setBackgroundColor(bg); tg.setBottomBarColor && tg.setBottomBarColor(bg); } catch (_) {}
    };
    applyTheme(); tg.onEvent("themeChanged", applyTheme);
    tg.BackButton.onClick(() => back());
  } else if (matchMedia("(prefers-color-scheme: light)").matches) {
    document.documentElement.classList.add("light");
  }
  if (Q.get("theme")) document.documentElement.classList.toggle("light", Q.get("theme") === "light");
  const backButton = (show) => { if (inTelegram) show ? tg.BackButton.show() : tg.BackButton.hide(); };

  const ws = () => S.workspaces.find((w) => w.id === ui.ws) || S.workspaces.find((w) => w.id === S.current) || S.workspaces[0];
  const agent = (id) => S.agents.find((a) => a.id === id) || { id, name: "Agent", color: 0, engine: "claude" };
  const chatsIn = (wsID) => S.chats.filter((c) => c.ws === wsID);
  const openIn = (wsID) => chatsIn(wsID).filter((c) => !c.archived);
  const busy = (c) => c.state === "working" || c.state === "waiting";
  const asksFor = (cid) => S.asks.filter((q) => q.chat === cid);
  const engine = (kind) => (S.engines && S.engines[kind]) || { models: [], efforts: [], perms: [] };
  const engineOf = (c) => engine(agent(c.agent).engine);
  const effortsFor = (e, model) => (e.models.find((m) => m.id === model) || {}).efforts || e.efforts;
  const bytes = (n) => n < 1024 ? n + " B" : n < 1048576 ? Math.round(n / 1024) + " KB" : (n / 1048576).toFixed(1) + " MB";
  const label = (list, id) => (list.find((x) => x.id === id) || {}).label || id || "Default";

  // ---------- Attachments ----------
  // Files picked on the phone upload right away; the message carries their paths.
  const CLIP = '<svg viewBox="0 0 24 24"><path d="M20.5 11.5l-8.2 8.2a5 5 0 0 1-7-7l8.6-8.6a3.4 3.4 0 0 1 4.8 4.8l-8.5 8.5a1.8 1.8 0 0 1-2.6-2.6L15.4 7"/></svg>';
  const pending = {}; // "new" or a chat id → [{ id, name, image, preview, progress, path, error }]
  const filesOf = (key) => (pending[key] ||= []);
  const uploading = (key) => filesOf(key).some((f) => !f.path && !f.error);
  const readyPaths = (key) => filesOf(key).filter((f) => f.path).map((f) => f.path);
  const bytes2 = (n) => (n < 1e6 ? Math.max(1, Math.round(n / 1e3)) + " KB" : (n / 1e6).toFixed(1) + " MB");
  function trayHTML(key) {
    return filesOf(key).map((f) => `<div class="att${f.error ? " bad" : ""}${f.path ? "" : " up"}">
      ${f.image && f.preview ? `<img src="${esc(f.preview)}" alt="">` : `<span class="fi">${CLIP}</span>`}
      <span class="an">${esc(f.error || f.name)}<span class="as">${f.error ? "" : f.path ? bytes2(f.size) : Math.round(f.progress * 100) + "%"}</span></span>
      ${f.path || f.error ? "" : `<span class="ap" style="width:${Math.round(f.progress * 100)}%"></span>`}
      <button class="ax" data-unattach="${esc(key)}" data-fid="${f.id}" aria-label="Remove">×</button></div>`).join("");
  }
  // Redraws a tray in place (and whatever depends on it: the send button).
  const trayHooks = {};
  function drawTray(key) {
    const el = document.querySelector(`[data-tray="${CSS.escape(key)}"]`);
    if (el) { el.innerHTML = trayHTML(key); el.classList.toggle("on", filesOf(key).length > 0); bind(el); }
    trayHooks[key] && trayHooks[key]();
  }
  function pickFiles(key, chat) {
    // iOS drops the change event of an input that isn't in the document.
    const input = document.createElement("input");
    input.type = "file"; input.multiple = true; input.hidden = true;
    document.body.appendChild(input);
    input.addEventListener("cancel", () => input.remove());
    input.addEventListener("change", () => {
      input.remove();
      for (const file of input.files) {
        const f = { id: Math.random().toString(36).slice(2, 8), name: file.name || "Photo", size: file.size, image: /^image\//.test(file.type),
          preview: /^image\//.test(file.type) ? URL.createObjectURL(file) : null, progress: 0, path: null, error: null };
        if (file.size > 100e6) f.error = file.name + " is over 100 MB";
        filesOf(key).push(f);
        if (!f.error) API.upload(file, chat, (p) => { f.progress = p; drawTray(key); })
          .then((r) => { f.path = r.path; drawTray(key); }, (e) => { f.error = e.message; haptic("err"); drawTray(key); });
      }
      haptic("light"); drawTray(key);
    });
    input.click();
  }
  function clearFiles(key) {
    const fs = filesOf(key); pending[key] = [];
    setTimeout(() => fs.forEach((f) => f.preview && URL.revokeObjectURL(f.preview)), 60000);
  }
  function filesHTML(files) {
    if (!files || !files.length) return "";
    const src = (f) => f.url || API.attachmentURL(f.path);
    const imgs = files.filter((f) => f.image).map((f) => `<img src="${esc(src(f))}" alt="${esc(f.name)}" data-img="${esc(src(f))}" data-name="${esc(f.name)}">`).join("");
    const others = files.filter((f) => !f.image).map((f) => `<span class="ufile"><span class="fi">${CLIP}</span>${esc(f.name)}</span>`).join("");
    return `<div class="ufiles">${imgs ? `<div class="uimgs">${imgs}</div>` : ""}${others}</div>`;
  }

  function initials(name) {
    const w = name.trim().split(/\s+/);
    return (w.length > 1 ? w[0][0] + w[1][0] : name.slice(0, 2)).toUpperCase();
  }
  function avatar(a, state, size) {
    const n = size || 36;
    const st = state ? `<span class="st s-${state}${state === "working" ? " pulse" : ""}"></span>` : "";
    const style = `background:${COLORS[a.color % COLORS.length]};width:${n}px;height:${n}px;font-size:${Math.round(n * 0.36)}px;border-radius:${Math.round(n * 0.3)}px`;
    return `<span class="avatar" style="${style}">${esc(initials(a.name))}${st}</span>`;
  }
  // The Mac's status glyphs: a ring while running, a dot while waiting, a mark when done.
  function glyph(kind) {
    switch (kind) {
      case "running": return `<span class="g g-run"></span>`;
      case "waiting": return `<span class="g g-wait"></span>`;
      case "failed": return `<span class="g g-x">✕</span>`;
      case "denied": return `<span class="g g-deny">✋</span>`;
      default: return `<span class="g g-ok">✓</span>`;
    }
  }
  const SHIELD = '<svg viewBox="0 0 24 24"><path d="M12 3l7 3v5c0 4.5-3 8.3-7 10-4-1.7-7-5.5-7-10V6z"/></svg>';
  const CHEV = '<svg viewBox="0 0 24 24" class="chev-ic"><path d="M7 10l5 5 5-5"/></svg>';

  // ---------- Header / tabs ----------
  function renderTop() {
    const w = ws();
    $(".ws-swatch").style.background = w ? COLORS[w.color % COLORS.length] : "var(--idle)";
    $(".ws-name").textContent = w ? w.name : "Pitwall";
    $("#conn").classList.toggle("off", !API.connected);
    document.querySelectorAll("#tabs button").forEach((b) => b.classList.toggle("on", b.dataset.tab === ui.tab));
    const inChat = !!ui.chat;
    $("#tabs").classList.toggle("hidden", inChat);
    $("#fab").classList.toggle("hidden", inChat || ui.tab === "wall" || !w);
    $("#top").style.display = inChat ? "none" : "";
    backButton(inChat || $("#sheet").classList.contains("on"));
  }
  document.querySelectorAll("#tabs button").forEach((b) => b.addEventListener("click", () => { haptic("light"); ui.tab = b.dataset.tab; render(true); }));
  $("#ws-btn").addEventListener("click", () => openWorkspaces());
  $("#fab").addEventListener("click", () => openNewChat());

  function render(animate) {
    renderTop();
    const v = $("#view");
    v.className = ui.chat ? "chat-mode" : "";
    if (!S.workspaces.length) {
      v.innerHTML = `<div class="empty">${API.connected ? "No workspaces yet." : "Connecting to your Mac…"}</div>`;
      return;
    }
    const html = ui.chat ? chatView() : ui.tab === "chats" ? chatsView() : ui.tab === "agents" ? agentsView() : wallView();
    if (animate) v.innerHTML = html; else morph(v, html);
    if (animate) { v.classList.remove("view-enter"); void v.offsetWidth; v.classList.add("view-enter"); }
    bind(v);
    if (ui.chat) scrollStream(false);
  }

  // ---------- Chats tab ----------
  // A chat row sits on its swipe action: slide it left to archive (or, archived, to unarchive).
  const BOX = '<svg viewBox="0 0 24 24"><rect x="3.5" y="4.5" width="17" height="4" rx="1"/><path d="M5 8.5v10a1 1 0 0 0 1 1h12a1 1 0 0 0 1-1v-10M10 12.5h4"/></svg>';
  const UNBOX = '<svg viewBox="0 0 24 24"><rect x="3.5" y="4.5" width="17" height="4" rx="1"/><path d="M5 8.5v10a1 1 0 0 0 1 1h12a1 1 0 0 0 1-1v-10M12 17.5v-6M9.5 14l2.5-2.5 2.5 2.5"/></svg>';
  function chatRow(c) {
    const a = agent(c.agent), asks = asksFor(c.id).length;
    const meta = asks ? '<span class="pill amber">Needs you</span>' : c.state === "error" ? '<span class="pill red">Error</span>'
      : c.archived ? ago(c.archived) : c.hintShort ? `<span class="done-hint">${esc(c.hintShort)}</span>` : ago(c.at);
    return `<div class="swipe" data-swipe="${c.id}"><div class="swipe-under">${c.archived ? UNBOX + "<span>Unarchive</span>" : BOX + "<span>Archive</span>"}</div>
      <button class="row${c.archived ? " archived" : ""}" data-open="${c.id}">
      ${avatar(a, c.archived ? null : c.state, 34)}
      <div class="body"><div class="title"><span class="t">${esc(c.title)}</span>${c.fav ? '<span class="star">★</span>' : ""}</div>
      <div class="sub">${esc(a.name)}${c.preview ? " · " + esc(c.preview) : ""}</div></div>
      <div class="meta">${meta}</div>
    </button></div>`;
  }
  const verb = (tool) => ({ Bash: "Run a command", Edit: "Edit a file", Write: "Write a file", MultiEdit: "Edit a file", WebFetch: "Fetch a page", Read: "Read a file" })[tool] || "Use " + tool;
  function askButtons(q, withOpen) {
    if (q.kind === "question") return questionHTML(q, withOpen);
    const middle = withOpen && q.chat ? `<button class="btn ghost" data-open="${q.chat}">Open</button>` : q.canAlways ? `<button class="btn outline" data-answer="${esc(q.id)}" data-d="always">Always allow</button>` : "";
    return `<div class="btns end"><button class="btn plain" data-answer="${esc(q.id)}" data-d="deny">Deny</button>${middle}<button class="btn primary" data-answer="${esc(q.id)}" data-d="allow">Allow</button></div>`;
  }
  // The Mac's question card: a header, the question, choices with their detail, "Something else…".
  // One single-choice question answers on the tap; anything more collects picks
  // (kept across redraws) and sends them together.
  const qdraft = {}; // ask id → { picked: { qid: [labels] }, other: { qid: text } }
  const qd = (id) => (qdraft[id] ||= { picked: {}, other: {} });
  const quick = (q) => (q.questions || []).length === 1 && !q.questions[0].multi;
  function answersOf(q) {
    const d = qd(q.id), out = {};
    for (const x of q.questions || []) {
      let v = (d.picked[x.id] || []).slice();
      const o = (d.other[x.id] || "").trim();
      if (o) v = x.multi ? v.concat(o) : [o];
      if (v.length) out[x.id] = v;
    }
    return out;
  }
  const qReady = (q) => Object.keys(answersOf(q)).length === (q.questions || []).length;
  function questionHTML(q) {
    const d = qd(q.id), one = quick(q), qs = q.questions || [];
    const body = qs.map((x) => {
      const picked = d.picked[x.id] || [];
      const opts = x.options.map((o) => `<button class="choice${picked.includes(o.label) ? " on" : ""}" data-pickq="${esc(q.id)}" data-qid="${esc(x.id)}" data-label="${esc(o.label)}"><span class="${x.multi ? "cbox" : "radio"}"></span><span><b>${esc(o.label)}</b>${o.detail ? `<span class="od">${esc(o.detail)}</span>` : ""}</span></button>`).join("");
      const other = x.other ? `<div class="other"><span class="pen">✎</span><input data-otherq="${esc(q.id)}" data-qid="${esc(x.id)}" value="${esc(d.other[x.id] || "")}" placeholder="Something else…" enterkeyhint="${one ? "send" : "done"}">${one ? `<button class="btn primary small" data-othersend="${esc(q.id)}">Send</button>` : ""}</div>` : "";
      return `<div class="q">${x.header ? `<div class="qh">${esc(x.header)}</div>` : ""}<div class="qtext">${esc(x.text)}</div>${x.multi ? `<div class="qm">Pick any</div>` : ""}<div class="choices">${opts}${other}</div></div>`;
    }).join("");
    const submit = one ? "" : `<div class="btns end"><button class="btn primary" data-qsubmit="${esc(q.id)}"${qReady(q) ? "" : " disabled"}>Send answer${qs.length > 1 ? "s" : ""}</button></div>`;
    return `<div class="qform" data-askform="${esc(q.id)}">${body}${submit}</div>`;
  }
  // Shows the picks without redrawing (a redraw would close the keyboard).
  function syncQ(q) {
    const d = qd(q.id);
    document.querySelectorAll(`[data-askform="${CSS.escape(q.id)}"]`).forEach((f) => {
      f.querySelectorAll("[data-pickq]").forEach((b) => b.classList.toggle("on", (d.picked[b.dataset.qid] || []).includes(b.dataset.label)));
      f.querySelectorAll("[data-otherq]").forEach((i) => { const v = d.other[i.dataset.qid] || ""; if (i.value !== v) i.value = v; });
      const s = f.querySelector("[data-qsubmit]"); if (s) s.disabled = !qReady(q);
    });
  }
  function askBody(q) {
    if (q.kind === "question") return "";
    const extra = q.detail && q.detail !== q.summary ? `<div class="cmd-sub">${esc(q.detail)}</div>` : "";
    return `<pre class="cmd">${esc(q.summary)}</pre>${extra}`;
  }
  function askTitle(q, who) {
    return q.kind === "question"
      ? `<span class="qicon">?</span><b>${esc(who)} has a question</b>`
      : `${glyph("waiting")}<b>${esc(q.tool)}</b><span class="need">Needs your OK</span>`;
  }
  function askCard(q) {
    const w = S.workspaces.find((x) => x.id === q.ws);
    let who, name;
    if (q.chat) {
      const c = S.chats.find((x) => x.id === q.chat), a = agent(c ? c.agent : "");
      name = a.name;
      who = `${avatar(a, null, 20)}<b>${esc(a.name)}</b><span class="t">${esc(c ? c.title : "")}</span>`;
    } else {
      name = q.who || "Wall agent";
      who = `<span class="kind sm">${KIND.agent}</span><b>${esc(name)}</b><span class="t">on the wall</span>`;
    }
    const where = w && w.id !== ws().id ? `<span class="pill">${esc(w.name)}</span>` : "";
    return `<div class="ask"><div class="who">${who}${where}</div><div class="ask-h">${askTitle(q, name)}</div>${askBody(q)}${askButtons(q, true)}</div>`;
  }
  function chatsView() {
    const all = chatsIn(ws().id), list = all.filter((c) => !c.archived).sort((a, b) => b.at - a.at);
    const archived = all.filter((c) => c.archived).sort((a, b) => b.archived - a.archived);
    const asks = S.asks; // from every workspace: that's what you open the app for
    const favs = list.filter((c) => c.fav), rest = list.filter((c) => !c.fav);
    const done = list.filter((c) => c.hint);
    let h = "";
    if (asks.length) h += `<div class="section">Needs you <span class="count">${asks.length}</span></div>` + asks.map(askCard).join("");
    if (done.length >= 2) h += `<div class="finished"><div class="body"><b>${done.length} chats look finished</b><div class="sub">${esc([...new Set(done.map((c) => c.hintShort))].join(" · "))}</div></div>
      <button class="btn small" data-keepall>Not yet</button><button class="btn small primary" data-archiveall>Archive all</button></div>`;
    if (favs.length) h += `<div class="section">Favorites <span class="n">${favs.length}</span></div><div class="list">${favs.map(chatRow).join("")}</div>`;
    h += `<div class="section">Recent</div>` + (rest.length ? `<div class="list">${rest.map(chatRow).join("")}</div>` : `<div class="empty">No ${favs.length ? "other " : ""}chats in ${esc(ws().name)}.<br>Tap + to start one.</div>`);
    if (archived.length) {
      h += `<button class="section fold${ui.archivedOpen ? " on" : ""}" data-archived>${CHEV}Archived <span class="n">${archived.length}</span></button>`;
      if (ui.archivedOpen) h += `<div class="list">${archived.map(chatRow).join("")}</div>`;
    }
    return h;
  }

  // ---------- Agents tab ----------
  function agentsView() {
    const as = S.agents.filter((a) => a.ws === ws().id);
    if (!as.length) return `<div class="empty">No agents in ${esc(ws().name)}.<br>Add one on the Mac in Harness mode.</div>`;
    return `<div class="section">Agents</div><div class="list">` + as.map((a) => {
      const cs = openIn(ws().id).filter((c) => c.agent === a.id);
      const live = cs.find((c) => c.state === "waiting") || cs.find((c) => c.state === "working");
      return `<button class="row" data-newwith="${a.id}">${avatar(a, live && live.state, 34)}
        <div class="body"><div class="title"><span class="t">${esc(a.name)}</span><span class="eng">${a.engine === "codex" ? "Codex" : "Claude Code"}</span></div>
        <div class="sub">${esc(label(engine(a.engine).models, a.model))} · ${cs.length} chat${cs.length === 1 ? "" : "s"}</div></div>
        <div class="meta"><span class="plus">+</span></div></button>`;
    }).join("") + `</div>`;
  }

  // ---------- Wall tab ----------
  const KIND = {
    agent: '<svg viewBox="0 0 24 24"><path d="M12 3l2.5 5.5L20 11l-5.5 2.5L12 19l-2.5-5.5L4 11l5.5-2.5z"/></svg>',
    terminal: '<svg viewBox="0 0 24 24"><path d="M5 7l5 5-5 5M12 17h7"/></svg>',
    server: '<svg viewBox="0 0 24 24"><rect x="4" y="4" width="16" height="7" rx="2"/><rect x="4" y="13" width="16" height="7" rx="2"/></svg>',
    pr: '<svg viewBox="0 0 24 24"><circle cx="6" cy="6" r="2"/><circle cx="6" cy="18" r="2"/><circle cx="18" cy="18" r="2"/><path d="M6 8v8M18 16V9a3 3 0 0 0-3-3h-4"/></svg>',
  };
  function wallView() {
    const w = ws(), ts = S.tiles.filter((t) => t.ws === w.id);
    const modeSeg = `<div class="field" style="margin-top:12px"><label>Mode on the Mac</label><div class="seg">
      <button data-mode="harness" class="${w.mode === "harness" ? "on" : ""}">Harness</button><button data-mode="code" class="${w.mode === "code" ? "on" : ""}">Code (wall)</button></div></div>`;
    const remove = S.workspaces.length > 1 ? `<div class="field" style="margin-top:22px"><button class="btn danger-outline" data-removews="${esc(w.id)}">Remove ${esc(w.name)}…</button></div>` : "";
    return modeSeg + `<div class="section">Tiles</div>` + (ts.length ? `<div class="list">` + ts.map((t) => `<button class="row tile-card" ${t.readable ? `data-peek="${t.id}"` : ""}>
      <span class="kind">${KIND[t.kind] || KIND.terminal}</span>
      <div class="body"><div class="title"><span class="t">${esc(t.title)}</span></div><div class="sub">${esc(t.sub)}</div></div>
      <div class="meta"><span class="dot s-${t.state}${t.state === "working" ? " pulse" : ""}"></span></div></button>`).join("") + `</div>` : `<div class="empty">No terminals on this wall.</div>`) + remove;
  }

  // ---------- Chat view ----------
  function itemHTML(it) {
    switch (it.k) {
      case "user": return filesHTML(it.files) + (it.text ? `<div class="msg user">${esc(it.text)}</div>` : "");
      case "agent": return `<div class="msg agent">${md(it.text)}</div>`;
      case "tool": {
        const st = it.res === "Denied" ? "denied" : it.status === "running" || it.res === "…" ? "running" : it.status === "failed" ? "failed" : "done";
        const res = it.res && it.res !== "…" && it.res !== "Denied" ? `<span class="x">${esc(it.res)}</span>` : "";
        return `<div class="tool t-${st}">${glyph(st)}<b>${esc(it.name)}</b><span class="a">${esc(it.arg)}</span>${res}</div>`;
      }
      case "phone": {
        const imgs = it.files.filter((f) => f.kind === "image")
          .map((f) => `<img src="${esc(API.fileURL(it.sent, f.i))}" alt="${esc(f.name)}" data-sentfile="${esc(it.sent)}" data-i="${f.i}" data-kind="image" data-name="${esc(f.name)}">`).join("");
        const others = it.files.filter((f) => f.kind !== "image")
          .map((f) => `<button class="pfile" data-sentfile="${esc(it.sent)}" data-i="${f.i}" data-kind="${f.kind}" data-name="${esc(f.name)}">${f.kind === "html" ? "Open" : "File"}<b>${esc(f.name)}</b><span class="x">${bytes(f.size)}</span></button>`).join("");
        const st = it.status === "failed" ? `<span class="x bad">Couldn't send</span>` : it.status === "sending" ? `<span class="x">Sending…</span>` : "";
        return `<div class="phone"><div class="ph"><b>Sent to your phone</b>${st}</div>${it.title ? `<div class="pt">${esc(it.title)}</div>` : ""}${it.text ? `<div class="pb">${md(it.text)}</div>` : ""}${imgs ? `<div class="pimgs">${imgs}</div>` : ""}${others}</div>`;
      }
      case "notice": return it.err ? `<div class="notice err">${esc(it.text)}</div>` : `<div class="rule"><span>${esc(it.text)}</span></div>`;
      case "divider": return `<div class="rule"><span>${esc(it.text)}</span></div>`;
      case "turn": return `<div class="rule"><span>${esc(it.text)}</span></div>`;
      case "ask": {
        const q = S.asks.find((x) => x.id === it.ask); if (!q) return "";
        const c = S.chats.find((x) => x.id === ui.chat);
        return `<div class="ask inline"><div class="ask-h">${askTitle(q, agent(c ? c.agent : "").name)}</div>${askBody(q)}${askButtons(q, false)}</div>`;
      }
    }
    return "";
  }
  function streamHTML() {
    const d = ui.data || { items: [] };
    let h = d.items.map(itemHTML).join("");
    if (d.live) h += `<div class="msg agent live">${md(d.live)}</div>`;
    if (!d.items.length && !d.live) h += `<div class="empty">${d.gone ? "This chat is gone." : ui.data ? "No messages yet." : "Loading…"}</div>`;
    return h;
  }
  // The Mac's activity bar, above the composer: glyph, verb, detail, time and tokens.
  function barHTML(d) {
    const b = d && d.bar; if (!b) return "";
    const g = b.phase === "waiting" ? glyph("waiting") : `<span class="g g-run${b.phase === "thinking" || b.phase === "starting" ? " slow" : ""}"></span>`;
    const t = b.since ? `<span class="el" data-since="${b.since}">${elapsed(b.since)}</span>` : "";
    return `<div class="bar-row${b.phase === "waiting" ? " wait" : ""}">${g}<b>${esc(b.verb)}</b>${b.detail ? `<span class="bd">${esc(b.detail)}</span>` : ""}<span class="br">${t}${b.tokens ? `<span>↓ ${esc(b.tokens)}</span>` : ""}</span></div>`;
  }
  function elapsed(since) { const s = Math.max(0, Math.round((Date.now() - since) / 1000)); return s < 60 ? s + "s" : Math.floor(s / 60) + "m " + (s % 60) + "s"; }
  setInterval(() => document.querySelectorAll("[data-since]").forEach((e) => (e.textContent = elapsed(Number(e.dataset.since)))), 1000);

  function composerHTML(c) {
    const a = agent(c.agent), e = engineOf(c);
    const busy = c.state === "working" || c.state === "waiting";
    const queued = (ui.data && ui.data.queued) || [];
    const eff = label(effortsFor(e, c.model), c.effort);
    return `<div class="bar-slot">${barHTML(ui.data)}</div>
      ${queued.length ? `<div class="queue"><div class="qh2">◷ Queued · sends when this turn ends</div>${queued.map((t) => `<div class="qi">${esc(t)}</div>`).join("")}</div>` : ""}
      <div class="composer"><div class="box">
        <div class="tray${filesOf(c.id).length ? " on" : ""}" data-tray="${esc(c.id)}">${trayHTML(c.id)}</div>
        <textarea id="msg" rows="1" placeholder="Message ${esc(a.name)}…"></textarea>
        <div class="tools${busy ? " busy" : ""}">
          <button class="ib" data-attach="${esc(c.id)}" title="Attach files">${CLIP}</button>
          <button class="pillb" data-pick="model"><span class="pt">${esc(label(e.models, c.model))}${eff && eff !== "Default" ? `<span class="dim"> · ${esc(eff)}</span>` : ""}</span>${CHEV}</button>
          <button class="pillb" data-pick="perm">${SHIELD}<span class="pt">${esc(label(e.perms, c.perm))}</span>${CHEV}</button>
          <span class="sp"></span>
          ${busy ? `<button class="round stop" data-stop title="Stop"><svg viewBox="0 0 24 24"><rect x="7.5" y="7.5" width="9" height="9" rx="1.5" fill="currentColor" stroke="none"/></svg></button>` : ""}
          <button class="round send" id="send" disabled title="${busy ? "Queue" : "Send"}"><svg viewBox="0 0 24 24"><path d="M12 19V5M6 11l6-6 6 6"/></svg></button>
        </div>
      </div></div>`;
  }
  function chatView() {
    const c = S.chats.find((x) => x.id === ui.chat);
    if (!c) return `<div class="empty">This chat is gone.</div>`;
    const a = agent(c.agent);
    const stateDot = { working: "s-working", waiting: "s-waiting", done: "s-done", error: "s-error", idle: "s-idle" }[c.state];
    return `<div class="chat-head" style="padding-top:calc(10px + var(--tg-top))">
        ${avatar(a, null, 38)}
        <div class="body"><div class="title">${esc(c.title)}</div><div class="sub">${esc(a.name)}${c.folder ? " · " + esc(c.folder) : ""}</div></div>
        <span class="pill state"><span class="dot ${stateDot}${c.state === "working" ? " pulse" : ""}"></span>${STATE[c.state]}</span>
        ${c.cost >= 0.01 ? `<span class="pill">$${c.cost.toFixed(2)}</span>` : ""}
        <button class="icon-btn" data-archive title="${c.archived ? "Unarchive" : "Archive"} chat" style="color:var(--text3)">${c.archived ? UNBOX : BOX}</button>
        <button class="icon-btn" data-chatmenu title="More" style="color:${c.fav ? "var(--amber)" : "var(--text3)"}"><svg viewBox="0 0 24 24" fill="currentColor"><circle cx="6" cy="12" r="1.6"/><circle cx="12" cy="12" r="1.6"/><circle cx="18" cy="12" r="1.6"/></svg></button>
      </div>
      ${c.archived ? `<div class="archived-note">Archived ${ago(c.archived) === "now" ? "just now" : ago(c.archived) + " ago"}. Sending a message brings it back.</div>` : ""}
      <div class="stream" id="stream">${streamHTML()}</div>
      <div id="composer-wrap">${composerHTML(c)}</div>`;
  }
  function scrollStream(smooth) { const s = $("#stream"); if (s) s.scrollTo({ top: s.scrollHeight, behavior: smooth ? "smooth" : "auto" }); }
  // Redraws only the transcript, following the bottom if you were there.
  function refreshStream() {
    const s = $("#stream"); if (!s) return;
    const atBottom = s.scrollHeight - s.scrollTop - s.clientHeight < 80;
    morph(s, streamHTML()); bind(s);
    const slot = $(".bar-slot"); if (slot) morph(slot, barHTML(ui.data));
    if (atBottom) scrollStream(false);
  }
  async function openChat(cid) {
    haptic("light");
    ui.chat = cid; ui.data = null;
    API.watchChat(cid);
    render(true);
    try { const d = await API.chat(cid); if (ui.chat === cid) { ui.data = d; keepDraft(() => render(false)); } } catch (e) { toast(e.message); }
  }
  function back() {
    if ($("#sheet").classList.contains("on")) return closeSheet();
    if (ui.chat) { ui.chat = null; ui.data = null; API.watchChat(null); render(true); }
  }

  // ---------- Sheets ----------
  function openSheet(html, after) {
    $("#sheet").innerHTML = `<div class="grab"></div>` + html;
    $("#sheet-scrim").classList.add("on"); $("#sheet").classList.add("on");
    bind($("#sheet")); after && after($("#sheet"));
    backButton(true);
  }
  function closeSheet() {
    $("#sheet-scrim").classList.remove("on"); $("#sheet").classList.remove("on", "tall");
    backButton(!!ui.chat);
  }
  $("#sheet-scrim").addEventListener("click", closeSheet);

  function openWorkspaces() {
    haptic("light");
    openSheet(`<h3>Workspaces</h3><div class="group">` + S.workspaces.map((w) => {
      const cs = openIn(w.id), live = cs.filter((c) => c.state === "working").length, need = S.asks.filter((q) => q.ws === w.id).length;
      return `<button class="opt" data-ws="${w.id}"><span class="ws-swatch" style="background:${COLORS[w.color % COLORS.length]};width:12px;height:12px"></span>
        <div class="body"><div>${esc(w.name)}</div><div class="sub">${w.folder ? esc(w.folder) + " · " : ""}${live ? live + " working" : cs.length + (cs.length === 1 ? " chat" : " chats")}</div></div>
        ${need ? `<span class="badge amber">${need} need you</span>` : ""}${w.id === ws().id ? '<span class="check">✓</span>' : ""}</button>`;
    }).join("") + `</div>` + macsGroup() + awsGroup());
  }

  // ---------- AWS sign-in ----------
  // The Mac runs `aws sso login` with a device code; this phone's browser approves it.
  function awsGroup() {
    if (!(S.aws || []).length) return "";
    const waiting = S.aws.some((a) => a.status === "waiting");
    return `<h3 style="margin-top:18px">AWS</h3><div class="group"><button class="opt" data-aws><div class="body"><div>Sign in to AWS</div><div class="sub">${esc(S.aws.map((a) => a.name).join(", "))}</div></div>${waiting ? '<span class="badge amber">Waiting for you</span>' : ""}</button></div>`;
  }
  const awsLogged = new Set(); // sign-ins whose login page was opened: approving is next
  function awsHTML() {
    const row = (a) => {
      const open = a.status === "starting" || a.status === "waiting";
      const sub = a.status === "done" ? "Signed in on your Mac" : a.status === "failed" ? a.error : a.status === "starting" ? "Getting a code…"
        : a.status === "waiting" ? "Asked by " + a.who : (a.profiles || []).join(", ");
      return `<div class="aws-item"><div class="opt"><div class="body"><div>${esc(a.name)}</div><div class="sub${a.status === "failed" ? " aws-err" : ""}">${esc(sub)}</div></div>
        ${open ? "" : a.status === "done" ? '<span class="check">✓</span>' : `<button class="btn small" data-awsgo="${esc(a.name)}">${a.status === "failed" ? "Try again" : "Sign in"}</button>`}</div>
        ${a.status === "waiting" ? `<div class="aws-wait"><div class="aws-code">${esc(a.code)}</div><div class="aws-note">Enter this code if the page asks for it, and approve only if it matches.</div>
          ${a.portal ? `<div class="aws-steps"><button class="btn${awsLogged.has(a.id) ? "" : " primary"}" data-awsopen="${esc(a.portal)}" data-awslogin="${esc(a.id)}">1. Log in to AWS</button><button class="btn${awsLogged.has(a.id) ? " primary" : ""}" data-awsopen="${esc(a.url)}">2. Approve code</button></div>
          <div class="aws-note">Log in first, or Google's login loses the code. Then come back here for step 2.</div>
          <div class="btns end"><button class="btn plain" data-awsstop="${esc(a.id)}">Cancel</button></div>`
          : `<div class="btns end"><button class="btn plain" data-awsstop="${esc(a.id)}">Cancel</button><button class="btn primary" data-awsopen="${esc(a.url)}">Open in browser</button></div>`}</div>` : ""}</div>`;
    };
    return `<h3>Sign in to AWS</h3><div class="group" id="aws-list">${(S.aws || []).map(row).join("") || '<div class="empty">No SSO sessions in ~/.aws/config on your Mac.</div>'}</div>`;
  }
  function openAWS() { openSheet(awsHTML()); }
  // The code arrives, and the approval lands, while the sheet is open.
  function refreshAWS() {
    const l = $("#aws-list"); if (!l || !$("#sheet").classList.contains("on")) return;
    const html = `<div class="grab"></div>` + awsHTML();
    if (l.dataset.was === html) return;
    $("#sheet").innerHTML = html; $("#aws-list").dataset.was = html; bind($("#sheet"));
  }

  // ---------- Connected Macs ----------
  function macsGroup() {
    const macs = S.macs || [], me = macs.find((m) => m.self);
    if (!me) return "";
    const others = macs.filter((m) => !m.self);
    const row = (m) => {
      const sp = m.spaces || [], working = sp.reduce((a, s) => a + s.working, 0), need = sp.reduce((a, s) => a + s.needs, 0);
      const sub = m.self ? (m.hub ? "This Mac · hub" : "This Mac") : !m.online ? "Offline" :
        [m.via === "lan" ? "Same network" : m.via === "tunnel" ? "Through the tunnel" : m.via, sp.length + (sp.length === 1 ? " workspace" : " workspaces"), working ? working + " working" : ""].filter(Boolean).join(" · ");
      return `<div class="opt mac-row"><span class="mac-dot ${m.online ? "on" : ""}"></span><div class="body"><div>${esc(m.name)}</div><div class="sub">${esc(sub)}</div></div>${need ? `<span class="badge amber">${need} need you</span>` : ""}</div>`;
    };
    return `<h3 style="margin-top:18px">Macs</h3><div class="group">${[me, ...others].map(row).join("")}` +
      (me.canAdd ? `<button class="opt" data-addmac><div class="body"><div style="color:var(--blue);font-weight:600">＋ Add a Mac</div><div class="sub">Scan the code on your other Mac (Settings → Macs → Join)</div></div></button>` : "") + `</div>`;
  }

  function addMac() {
    haptic("light");
    const go = async (text) => {
      try { await guard(API.pairMac(text)); haptic("ok"); toast("Connecting to your Mac…"); } catch (_) {}
    };
    if (inTelegram && tg.isVersionAtLeast && tg.isVersionAtLeast("6.4")) {
      tg.showScanQrPopup({ text: "Scan the code on your other Mac" }, (text) => {
        if (!/^pitwall:\/\/pair\?/.test(text || "")) return false; // keep scanning until it's ours
        closeSheet(); go(text); return true;
      });
    } else {
      const text = prompt("Paste the pairing link from your other Mac");
      if (text) { closeSheet(); go(text); }
    }
  }

  function openPicker(which) {
    const c = S.chats.find((x) => x.id === ui.chat), e = engineOf(c);
    if (which === "perm") {
      openSheet(`<h3>Permissions</h3><div class="group">` + e.perms.map((o) => `<button class="opt" data-set="perm" data-v="${esc(o.id)}"><div class="body"><div>${esc(o.label)}</div>${o.detail ? `<div class="sub">${esc(o.detail)}</div>` : ""}</div>${c.perm === o.id ? '<span class="check">✓</span>' : ""}</button>`).join("") + `</div>`);
      return;
    }
    const efforts = effortsFor(e, c.model);
    openSheet(`<h3>Model</h3><div class="field hint">Applies from the next turn.</div><div class="group">` +
      e.models.map((o) => `<button class="opt" data-set="model" data-v="${esc(o.id)}"><div class="body"><div>${esc(o.label)}</div>${o.detail ? `<div class="sub">${esc(o.detail)}</div>` : ""}</div>${c.model === o.id ? '<span class="check">✓</span>' : ""}</button>`).join("") + `</div>` +
      (efforts.length ? `<div class="field" style="margin-top:14px"><label>Effort</label><div class="seg">${efforts.map((o) => `<button data-set="effort" data-v="${esc(o.id)}" class="${c.effort === o.id ? "on" : ""}">${esc(o.label)}</button>`).join("")}</div></div>` : ""));
  }

  function openNewChat(agentID) {
    haptic("medium");
    const w = ws(), as = S.agents.filter((a) => a.ws === w.id);
    if (!as.length) return toast("Add an agent on the Mac first");
    const draft = { ws: w.id, agent: agentID || as[0].id, model: null };
    const draw = () => {
      const a = agent(draft.agent), m = engine(a.engine);
      if (!draft.model || !m.models.some((x) => x.id === draft.model)) draft.model = a.model || (m.models.find((x) => x.default) || m.models[0] || {}).id;
      return `<h3>New chat in ${esc(w.name)}</h3>
        <div class="field"><label>Agent</label><div class="seg" data-seg="agent">${as.map((x) => `<button data-v="${x.id}" class="${x.id === draft.agent ? "on" : ""}">${avatar(x, null, 22)}${esc(x.name)}</button>`).join("")}</div></div>
        <div class="field"><label>Model</label><div class="seg" data-seg="model">${m.models.map((x) => `<button data-v="${esc(x.id)}" class="${x.id === draft.model ? "on" : ""}">${esc(x.label)}</button>`).join("")}</div></div>
        <div class="field"><label>Message</label><textarea id="nc-text" placeholder="What should ${esc(a.name)} do?"></textarea>
          <div class="tray${filesOf("new").length ? " on" : ""}" data-tray="new">${trayHTML("new")}</div>
          <button class="btn small attach-btn" data-attach="new">${CLIP}Attach files</button></div>
        <div class="sheet-actions"><button class="btn" data-close>Cancel</button><button class="btn primary" id="nc-go" disabled>Start chat</button></div>`;
    };
    const wire = (sh) => {
      sh.querySelectorAll("[data-seg] button").forEach((b) => b.addEventListener("click", () => {
        const k = b.closest("[data-seg]").dataset.seg; draft[k] = b.dataset.v; if (k === "agent") draft.model = null;
        const t = $("#nc-text").value; haptic("light");
        sh.innerHTML = `<div class="grab"></div>` + draw(); bind(sh); wire(sh);
        $("#nc-text").value = t; trayHooks.new();
      }));
      const ta = $("#nc-text"), go = $("#nc-go");
      trayHooks.new = () => { const g = $("#nc-go"), t = $("#nc-text"); if (g && t) g.disabled = uploading("new") || (!t.value.trim() && !readyPaths("new").length); };
      ta.addEventListener("input", trayHooks.new);
      go.addEventListener("click", async () => {
        go.disabled = true;
        try {
          const a = agent(draft.agent);
          const r = await API.newChat({ ws: draft.ws, agent: draft.agent, model: draft.model !== a.model ? draft.model : "", text: ta.value.trim(), files: readyPaths("new") });
          clearFiles("new");
          haptic("ok"); closeSheet();
          await waitFor(() => API.state.chats.some((c) => c.id === r.id), 3000);
          S = API.state;
          openChat(r.id);
        } catch (e) { go.disabled = false; haptic("err"); toast(e.message); }
      });
      sh.querySelector("[data-close]").addEventListener("click", closeSheet);
    };
    openSheet(draw(), wire);
  }
  function confirmDelete(cid) {
    const c = S.chats.find((x) => x.id === cid); if (!c) return;
    haptic("warn");
    const busy = c.state === "working" || c.state === "waiting";
    openSheet(`<h3>Delete “${esc(c.title)}”?</h3>
      <div class="field hint">${busy ? "It's still working; deleting stops it. " : ""}The conversation is removed from Pitwall. This can't be undone.</div>
      <div class="sheet-actions"><button class="btn" data-close>Cancel</button><button class="btn danger" id="del-go">Delete</button></div>`, (sh) => {
      sh.querySelector("[data-close]").addEventListener("click", closeSheet);
      sh.querySelector("#del-go").addEventListener("click", async (ev) => {
        ev.target.disabled = true;
        try {
          await guard(API.deleteChat(cid));
          haptic("ok"); closeSheet(); sessionStorage.removeItem("pw.draft." + cid); clearFiles(cid);
          if (ui.chat === cid) back();
          toast("Deleted");
        } catch (_) { ev.target.disabled = false; }
      });
    });
  }
  // Archive puts a chat away (its engine stops; everything stays). Delete is the destructive one.
  async function archive(cid, stop) {
    const c = S.chats.find((x) => x.id === cid); if (!c) return false;
    if (busy(c) && !stop) { confirmArchiveBusy(cid); return false; }
    try {
      await guard(API.archive(cid, !!stop));
      haptic("ok");
      if (ui.chat === cid) back();
      undoToast(`Archived “${c.title}”`, () => API.unarchive(cid));
      return true;
    } catch (_) { return false; }
  }
  async function unarchive(cid) {
    try { await guard(API.unarchive(cid)); haptic("ok"); toast("Back in Recent"); } catch (_) {}
  }
  function confirmArchiveBusy(cid) {
    const c = S.chats.find((x) => x.id === cid); if (!c) return;
    haptic("warn");
    openSheet(`<h3>Archive “${esc(c.title)}”?</h3>
      <div class="field hint">It's still working; archiving stops it. The conversation stays, and you can pick it up again from Archived.</div>
      <div class="sheet-actions"><button class="btn" data-close>Cancel</button><button class="btn primary" id="arc-go">Archive and stop</button></div>`, (sh) => {
      sh.querySelector("[data-close]").addEventListener("click", closeSheet);
      sh.querySelector("#arc-go").addEventListener("click", async (ev) => { ev.target.disabled = true; closeSheet(); await archive(cid, true); });
    });
  }

  // A toast with Undo: stays a little longer than the plain one, and takes taps.
  let undoT;
  function undoToast(text, undo) {
    const u = $("#undo");
    u.innerHTML = `<span class="t">${esc(text)}</span><button>Undo</button>`;
    u.classList.add("on");
    clearTimeout(undoT); undoT = setTimeout(() => u.classList.remove("on"), 5000);
    u.querySelector("button").addEventListener("click", async () => {
      clearTimeout(undoT); u.classList.remove("on"); haptic("light");
      try { await guard(undo()); } catch (_) {}
    }, { once: true });
  }

  // Slide a row left: past a third of the way it archives (or unarchives) on release.
  // Vertical drags still scroll the list; a slide never opens the chat.
  let swiping = false;
  const calm = () => matchMedia("(prefers-reduced-motion: reduce)").matches;
  function wireSwipe(el) {
    const row = el.querySelector(".row"), under = el.querySelector(".swipe-under"), cid = el.dataset.swipe;
    let x0 = 0, y0 = 0, dx = 0, axis = null, armed = false, swallow = false;
    const set = (x, anim) => {
      row.style.transition = anim && !calm() ? "transform .28s cubic-bezier(.2,.8,.2,1)" : "none";
      row.style.transform = x ? `translateX(${x}px)` : "";
      under.style.opacity = x ? Math.min(1, -x / 60) : 0;
    };
    el.addEventListener("touchstart", (e) => {
      if (e.touches.length !== 1) return;
      x0 = e.touches[0].clientX; y0 = e.touches[0].clientY; dx = 0; axis = null; armed = false;
    }, { passive: true });
    el.addEventListener("touchmove", (e) => {
      const t = e.touches[0], mx = t.clientX - x0, my = t.clientY - y0;
      if (!axis) { if (Math.abs(mx) < 8 && Math.abs(my) < 8) return; axis = Math.abs(mx) > Math.abs(my) * 1.3 && mx < 0 ? "x" : "y"; if (axis === "x") swiping = true; }
      if (axis !== "x") return;
      e.preventDefault();
      dx = Math.min(0, mx);
      set(dx, false);
      const past = -dx > el.offsetWidth * 0.33;
      if (past !== armed) { armed = past; el.classList.toggle("armed", past); haptic("light"); }
    }, { passive: false });
    const end = async () => {
      if (axis !== "x") return;
      swallow = true; setTimeout(() => (swallow = false), 350);
      const c = S.chats.find((x) => x.id === cid);
      el.classList.remove("armed");
      if (!armed || !c) { set(0, true); swiping = false; return; }
      if (!c.archived && busy(c)) { set(0, true); swiping = false; return confirmArchiveBusy(cid); }
      // Off to the left, the row folds away, then the list redraws without it.
      set(-el.offsetWidth, true);
      el.style.transition = calm() ? "none" : "height .22s cubic-bezier(.2,.8,.2,1) .12s, opacity .2s .12s";
      el.style.height = el.offsetHeight + "px"; void el.offsetHeight;
      el.style.height = "0px"; el.style.opacity = "0";
      setTimeout(async () => {
        swiping = false;
        const ok = c.archived ? (await unarchive(cid), true) : await archive(cid);
        if (!ok) { el.style.height = ""; el.style.opacity = ""; set(0, true); }
        render(false);
      }, calm() ? 0 : 300);
    };
    el.addEventListener("touchend", end);
    el.addEventListener("touchcancel", () => { if (axis === "x") { set(0, true); swiping = false; el.classList.remove("armed"); } });
    // The click that follows a slide isn't a tap on the row.
    el.addEventListener("click", (e) => { if (swallow) { e.stopPropagation(); e.preventDefault(); } }, true);
  }

  function confirmRemoveWS(id) {
    const w = S.workspaces.find((x) => x.id === id); if (!w) return;
    haptic("warn");
    const chats = chatsIn(id).length, terms = S.tiles.filter((t) => t.ws === id && t.kind !== "pr").length;
    const gone = [chats && chats + (chats === 1 ? " chat" : " chats"), terms && terms + (terms === 1 ? " terminal" : " terminals")].filter(Boolean);
    openSheet(`<h3>Remove “${esc(w.name)}”?</h3>
      <div class="field hint">${gone.length ? "Its " + gone.join(" and ") + " stop and are deleted. " : ""}Files in its folder stay. This can't be undone.</div>
      <div class="sheet-actions"><button class="btn" data-close>Cancel</button><button class="btn danger" id="rm-go">Remove</button></div>`, (sh) => {
      sh.querySelector("[data-close]").addEventListener("click", closeSheet);
      sh.querySelector("#rm-go").addEventListener("click", async (ev) => {
        ev.target.disabled = true;
        try {
          await guard(API.removeWorkspace(id));
          haptic("ok"); closeSheet();
          if (ui.ws === id) { ui.ws = null; localStorage.removeItem("pw.ws"); }
          S = API.state; pickWorkspace(); ui.tab = "chats"; render(true); toast("Removed");
        } catch (_) { ev.target.disabled = false; }
      });
    });
  }
  function waitFor(f, ms) { return new Promise((res) => { const t0 = Date.now(); (function loop() { if (f() || Date.now() - t0 > ms) return res(); setTimeout(loop, 80); })(); }); }

  function openPeek(tid) {
    const t = S.tiles.find((x) => x.id === tid);
    openSheet(`<h3>${esc(t.title)}</h3><div class="peek" id="peek">Loading…</div>
      <div class="sheet-actions" style="margin-top:12px"><button class="btn" data-close>Close</button><button class="btn" data-refresh>Refresh</button></div>`,
      (sh) => {
        const load = async () => { try { const p = $("#peek"); p.textContent = await API.peek(tid); p.scrollTop = p.scrollHeight; } catch (e) { toast(e.message); } };
        sh.querySelector("[data-close]").addEventListener("click", closeSheet);
        sh.querySelector("[data-refresh]").addEventListener("click", () => { haptic("light"); load(); });
        load();
      });
  }

  // A file an agent sent: HTML renders in a sandboxed frame (it can't reach
  // this app or the Mac), images show full size, anything else opens outside.
  function openSent(id, i, kind, name) {
    const src = API.fileURL(id, i);
    if (kind !== "html" && kind !== "image") { try { tg.openLink(new URL(src, location.href).href); } catch (_) { location.href = src; } return; }
    const body = kind === "html"
      ? `<iframe class="artifact" sandbox="allow-scripts allow-popups allow-forms" src="${esc(src)}"></iframe>`
      : `<img class="artifact-img" src="${esc(src)}" alt="${esc(name)}">`;
    openSheet(`<h3>${esc(name)}</h3>${body}<div class="sheet-actions" style="margin-top:12px"><button class="btn" data-close>Close</button></div>`,
      (sh) => { sh.classList.add("tall"); sh.querySelector("[data-close]").addEventListener("click", closeSheet); });
  }

  let toastT;
  function toast(text) { const t = $("#toast"); t.textContent = text; t.classList.add("on"); clearTimeout(toastT); toastT = setTimeout(() => t.classList.remove("on"), 2000); }
  const guard = (p) => Promise.resolve(p).catch((e) => { haptic("err"); toast(e.message); throw e; });

  // ---------- Events ----------
  // Redraws keep the nodes that didn't change, so bind() skips what it already wired.
  const wired = new WeakMap();
  function each(root, sel, f) {
    const list = [...root.querySelectorAll(sel)];
    if (root.matches && root.matches(sel)) list.unshift(root);
    for (const el of list) {
      let s = wired.get(el); if (!s) wired.set(el, (s = new Set()));
      if (!s.has(sel)) { s.add(sel); f(el); }
    }
  }
  // Updates `el` to `html` in place: unchanged nodes stay, and so does the field
  // you're typing in (replacing it would drop or reset the phone's keyboard).
  function morph(el, html) {
    const next = document.createElement(el.tagName); next.innerHTML = html;
    patch(el, next);
  }
  const KEEP = new Set(["value", "disabled", "style", "class"]);
  const sameKey = (a, b) => [...a.attributes, ...b.attributes].every((x) => KEEP.has(x.name) || a.getAttribute(x.name) === b.getAttribute(x.name));
  function patch(a, b) {
    const an = [...a.childNodes], bn = [...b.childNodes], focus = document.activeElement;
    bn.forEach((n, i) => {
      const o = an[i];
      if (!o) return a.appendChild(n);
      if (o.isEqualNode(n)) return;
      if (o.nodeType === 1 && n.nodeType === 1 && o.tagName === n.tagName && focus && o !== document.body && o.contains(focus)) {
        if (o === focus) { if (sameKey(o, n)) return; }
        else {
          for (const x of [...o.attributes]) if (!n.hasAttribute(x.name)) o.removeAttribute(x.name);
          for (const x of [...n.attributes]) if (o.getAttribute(x.name) !== x.value) o.setAttribute(x.name, x.value);
          return patch(o, n);
        }
      }
      a.replaceChild(n, o);
    });
    for (let i = an.length - 1; i >= bn.length; i--) if (an[i].parentNode === a) a.removeChild(an[i]);
  }
  function bind(root) {
    each(root, "[data-open]", (b) => b.addEventListener("click", () => { closeSheet(); openChat(b.dataset.open); }));
    each(root, "[data-answer]", (b) => b.addEventListener("click", async (ev) => {
      ev.stopPropagation(); const d = b.dataset.d;
      b.parentElement.querySelectorAll("button").forEach((x) => (x.disabled = true));
      try { await guard(API.answer(b.dataset.answer, d)); haptic(d === "deny" ? "warn" : "ok"); toast(d === "deny" ? "Denied" : d === "always" ? "Always allowed" : "Allowed"); }
      catch (_) { b.parentElement.querySelectorAll("button").forEach((x) => (x.disabled = false)); }
    }));
    const askOf = (id) => S.asks.find((x) => x.id === id);
    each(root, "[data-pickq]", (b) => b.addEventListener("click", async (ev) => {
      ev.stopPropagation();
      const q = askOf(b.dataset.pickq); if (!q) return;
      if (quick(q)) {
        try { await guard(API.answer(q.id, "answer", { [b.dataset.qid]: [b.dataset.label] })); delete qdraft[q.id]; haptic("ok"); toast("Answered"); } catch (_) {}
        return;
      }
      const x = q.questions.find((y) => y.id === b.dataset.qid), d = qd(q.id), cur = d.picked[x.id] || [], l = b.dataset.label;
      d.picked[x.id] = x.multi ? (cur.includes(l) ? cur.filter((y) => y !== l) : cur.concat(l)) : [l];
      if (!x.multi) d.other[x.id] = "";
      haptic("light"); syncQ(q);
    }));
    each(root, "[data-qsubmit]", (b) => b.addEventListener("click", async (ev) => {
      ev.stopPropagation();
      const q = askOf(b.dataset.qsubmit); if (!q || !qReady(q)) return;
      b.disabled = true;
      try { await guard(API.answer(q.id, "answer", answersOf(q))); delete qdraft[q.id]; haptic("ok"); toast("Answered"); } catch (_) { b.disabled = false; }
    }));
    each(root, "[data-otherq]", (i) => i.addEventListener("input", () => {
      const q = askOf(i.dataset.otherq); if (!q) return;
      const x = q.questions.find((y) => y.id === i.dataset.qid), d = qd(q.id);
      d.other[x.id] = i.value;
      if (!x.multi && i.value.trim()) d.picked[x.id] = [];
      syncQ(q);
    }));
    const sendOther = async (id, input) => {
      const t = input.value.trim(); if (!t) return;
      input.disabled = true;
      try { await guard(API.answer(id, "answer", { [input.dataset.qid]: [t] })); delete qdraft[id]; haptic("ok"); toast("Answered"); } catch (_) { input.disabled = false; }
    };
    each(root, "[data-othersend]", (b) => b.addEventListener("click", (ev) => {
      ev.stopPropagation(); const i = b.parentElement.querySelector("[data-otherq]"); if (i) sendOther(b.dataset.othersend, i);
    }));
    each(root, "[data-otherq]", (i) => i.addEventListener("keydown", (ev) => {
      if (ev.key !== "Enter") return;
      ev.preventDefault(); const q = askOf(i.dataset.otherq);
      if (q && quick(q)) sendOther(q.id, i); else i.blur();
    }));
    each(root, "[data-newwith]", (b) => b.addEventListener("click", () => openNewChat(b.dataset.newwith)));
    each(root, "[data-sentfile]", (b) => b.addEventListener("click", (ev) => {
      ev.stopPropagation(); haptic("light"); openSent(b.dataset.sentfile, Number(b.dataset.i), b.dataset.kind, b.dataset.name);
    }));
    each(root, "[data-peek]", (b) => b.addEventListener("click", () => openPeek(b.dataset.peek)));
    each(root, "[data-ws]", (b) => b.addEventListener("click", () => { haptic("light"); ui.ws = b.dataset.ws; localStorage.setItem("pw.ws", ui.ws); closeSheet(); render(true); }));
    each(root, "[data-aws]", (b) => b.addEventListener("click", () => { haptic("light"); openAWS(); }));
    each(root, "[data-awsgo]", (b) => b.addEventListener("click", async () => {
      haptic("light"); b.disabled = true;
      try { await guard(API.awsSignIn(b.dataset.awsgo)); } catch (_) { b.disabled = false; }
    }));
    each(root, "[data-awsstop]", (b) => b.addEventListener("click", () => { haptic("warn"); b.disabled = true; guard(API.awsCancel(b.dataset.awsstop)).catch(() => { b.disabled = false; }); }));
    // The phone's own browser: Google refuses to sign in inside Telegram's.
    each(root, "[data-awsopen]", (b) => b.addEventListener("click", () => {
      haptic("light"); if (inTelegram) tg.openLink(b.dataset.awsopen); else window.open(b.dataset.awsopen, "_blank", "noopener");
      if (b.dataset.awslogin) { awsLogged.add(b.dataset.awslogin); refreshAWS(); }
    }));
    each(root, "[data-addmac]", (b) => b.addEventListener("click", addMac));
    each(root, "[data-mode]", (b) => b.addEventListener("click", async () => { haptic("light"); try { await guard(API.setMode(ws().id, b.dataset.mode)); toast(b.dataset.mode === "harness" ? "The Mac shows Harness" : "The Mac shows the wall"); } catch (_) {} }));
    each(root, "[data-pick]", (b) => b.addEventListener("click", () => openPicker(b.dataset.pick)));
    each(root, "[data-set]", (b) => b.addEventListener("click", async () => {
      haptic("light"); closeSheet();
      try { await guard(API.setOption(ui.chat, b.dataset.set, b.dataset.v)); toast(b.dataset.set === "perm" ? "Permissions set" : "Set · from the next turn"); } catch (_) {}
    }));
    each(root, "[data-attach]", (b) => b.addEventListener("click", (ev) => {
      ev.preventDefault(); const key = b.dataset.attach; pickFiles(key, key === "new" ? null : key);
    }));
    each(root, "[data-unattach]", (b) => b.addEventListener("click", (ev) => {
      ev.stopPropagation(); const key = b.dataset.unattach;
      pending[key] = filesOf(key).filter((f) => f.id !== b.dataset.fid); haptic("light"); drawTray(key);
    }));
    each(root, "[data-img]", (b) => b.addEventListener("click", (ev) => {
      ev.stopPropagation(); haptic("light");
      openSheet(`<h3>${esc(b.dataset.name)}</h3><img class="artifact-img" src="${esc(b.dataset.img)}" alt=""><div class="sheet-actions" style="margin-top:12px"><button class="btn" data-close>Close</button></div>`,
        (sh) => { sh.classList.add("tall"); sh.querySelector("[data-close]").addEventListener("click", closeSheet); });
    }));
    each(root, "[data-fav]", (fav) => fav.addEventListener("click", () => { haptic("light"); guard(API.favorite(ui.chat)).catch(() => {}); }));
    each(root, "[data-removews]", (b) => b.addEventListener("click", () => confirmRemoveWS(b.dataset.removews)));
    each(root, "[data-delete]", (b) => b.addEventListener("click", () => confirmDelete(ui.chat)));
    // The chat's less frequent actions, so the header keeps room for its title.
    each(root, "[data-chatmenu]", (b) => b.addEventListener("click", () => {
      const c = S.chats.find((x) => x.id === ui.chat); if (!c) return;
      haptic("light");
      openSheet(`<h3>${esc(c.title)}</h3>
        <div class="sheet-actions" style="flex-direction:column">
          <button class="btn" id="cm-fav">${c.fav ? "Remove from favorites" : "Add to favorites"}</button>
          <button class="btn danger" id="cm-del">Delete chat…</button>
          <button class="btn" data-close>Cancel</button>
        </div>`, (sh) => {
        sh.querySelector("[data-close]").addEventListener("click", closeSheet);
        sh.querySelector("#cm-fav").addEventListener("click", () => { closeSheet(); guard(API.favorite(c.id)).catch(() => {}); });
        sh.querySelector("#cm-del").addEventListener("click", () => { closeSheet(); setTimeout(() => confirmDelete(c.id), 250); });
      });
    }));
    each(root, "[data-archive]", (b) => b.addEventListener("click", () => {
      const c = S.chats.find((x) => x.id === ui.chat); if (!c) return;
      c.archived ? unarchive(c.id) : archive(c.id);
    }));
    each(root, "[data-swipe]", wireSwipe);
    each(root, "[data-archived]", (b) => b.addEventListener("click", () => { haptic("light"); ui.archivedOpen = !ui.archivedOpen; render(false); }));
    each(root, "[data-archiveall]", (b) => b.addEventListener("click", async () => {
      b.disabled = true;
      try { const r = await guard(API.archiveFinished(ws().id)); haptic("ok"); toast(`Archived ${r.archived} chat${r.archived === 1 ? "" : "s"}`); } catch (_) { b.disabled = false; }
    }));
    each(root, "[data-keepall]", (b) => b.addEventListener("click", async () => {
      haptic("light");
      for (const c of openIn(ws().id).filter((x) => x.hint)) { try { await API.keep(c.id); } catch (_) {} }
    }));
    each(root, "[data-stop]", (stop) => stop.addEventListener("click", () => { haptic("warn"); guard(API.stop(ui.chat)).then(() => toast("Stopping"), () => {}); }));
    const draftKey = () => "pw.draft." + ui.chat;
    const update = () => { const t = $("#msg"), sb = $("#send"); if (t && sb && ui.chat) sb.disabled = uploading(ui.chat) || (!t.value.trim() && !readyPaths(ui.chat).length); };
    if (ui.chat) trayHooks[ui.chat] = update;
    each(root, "#msg", (ta) => {
      const saved = sessionStorage.getItem(draftKey());
      if (saved && !ta.value) ta.value = saved;
      ta.addEventListener("input", () => { ta.style.height = "auto"; ta.style.height = Math.min(ta.scrollHeight, 140) + "px"; update(); sessionStorage.setItem(draftKey(), ta.value); });
      ta.addEventListener("keydown", (e) => { if (e.key === "Enter" && (e.metaKey || e.ctrlKey)) { const sb = $("#send"); if (sb) sb.click(); } });
    });
    if (root.querySelector("#send")) update();
    each(root, "#send", (send) => {
      send.addEventListener("click", async () => {
        const ta = $("#msg"); if (!ta) return;
        const key = draftKey(), text = ta.value.trim(), cid = ui.chat, picked = filesOf(cid).filter((f) => f.path);
        if ((!text && !picked.length) || uploading(cid)) return;
        ta.value = ""; ta.style.height = "auto"; send.disabled = true; sessionStorage.removeItem(key); haptic("light");
        clearFiles(cid); drawTray(cid);
        // Show it right away; the Mac's copy replaces it.
        const shown = picked.map((f) => ({ name: f.name, image: f.image, url: f.preview, path: f.path }));
        if (ui.data) { ui.data.items.push({ k: "user", text, files: shown, id: "pending" }); refreshStream(); scrollStream(true); }
        try { const r = await API.send(cid, text, picked.map((f) => f.path)); if (r.queued) toast("Queued for when this turn ends"); }
        catch (e) { haptic("err"); toast(e.message); ta.value = text; pending[cid] = picked.concat(filesOf(cid)); drawTray(cid); }
      });
    });
  }

  // Re-rendering the chat must not eat what you're typing.
  function keepDraft(f) {
    const ta = $("#msg"), v = ta ? ta.value : "", focus = document.activeElement === ta;
    const s = $("#stream"), keep = s && s.scrollHeight - s.scrollTop - s.clientHeight > 80 ? s.scrollTop : null;
    f();
    const n = $("#msg");
    if (n && v && n.value !== v) n.value = v;
    if (n && ui.chat && trayHooks[ui.chat]) trayHooks[ui.chat]();
    if (n && focus && document.activeElement !== n) n.focus();
    if (keep !== null && $("#stream")) $("#stream").scrollTop = keep;
  }

  const pickWorkspace = () => { if (!ui.ws || !S.workspaces.some((w) => w.id === ui.ws)) ui.ws = S.current || (S.workspaces[0] && S.workspaces[0].id); };
  const lastStates = {};
  let started = false;
  const start = (inTelegram && tg.initDataUnsafe && tg.initDataUnsafe.start_param) || Q.get("chat");

  // Deep link: t.me/<bot>/<app>?startapp=chat_h-1234 opens that chat.
  function boot() {
    if (started || !S.workspaces.length) return;
    started = true;
    if (start) { const cid = start.replace(/^chat_/, ""); if (S.chats.some((c) => c.id === cid)) openChat(cid); }
    if (Q.get("sheet") === "new") openNewChat(Q.get("agent")); else if (Q.get("sheet") === "ws") openWorkspaces(); else if (Q.get("sheet") === "aws") openAWS();
    // An "Open <file>" button on a Telegram message: ?sent=p-…&file=N.
    if (Q.get("sent")) API.sent(Q.get("sent")).then((p) => {
      const f = p.files[Number(Q.get("file") || 0)]; if (f) openSent(p.sent, f.i, f.kind, f.name);
    }).catch((e) => toast(e.message));
    if (Q.get("send")) setTimeout(() => API.send(ui.chat, Q.get("send")), 300);
    // Screenshots of a row mid-slide (demo only): ?swipe=<chat id>
    if (API.demo && Q.get("swipe")) setTimeout(() => {
      const el = document.querySelector(`[data-swipe="${Q.get("swipe")}"]`); if (!el) return;
      el.classList.add("armed"); el.querySelector(".row").style.transform = `translateX(${-Math.round(el.offsetWidth * 0.42)}px)`;
      el.querySelector(".swipe-under").style.opacity = 1;
    }, 50);
    // Screenshots of the tray (demo only): ?attach=<chat id or new>
    if (API.demo && Q.get("attach")) {
      const k = Q.get("attach"), dot = "data:image/svg+xml," + encodeURIComponent("<svg xmlns='http://www.w3.org/2000/svg' width='80' height='80'><rect width='80' height='80' fill='%235B9CFF'/><circle cx='28' cy='30' r='10' fill='white'/><path d='M0 70 L30 45 L50 60 L80 35 L80 80 L0 80Z' fill='%23ECEDEF'/></svg>").replace(/%25/g, "%");
      pending[k] = [{ id: "a", name: "IMG_2041.jpg", size: 2.4e6, image: true, preview: dot, progress: 1, path: "/mock/IMG_2041.jpg" },
        { id: "b", name: "crash-log.txt", size: 18e3, image: false, progress: 0.45, path: null },
        { id: "c", name: "screen-recording.mov", size: 2e8, image: false, error: "screen-recording.mov is over 100 MB" }];
      setTimeout(() => drawTray(k), 50);
    }
  }

  API.subscribe((e) => {
    S = API.state; pickWorkspace();
    if (e.type === "chat") {
      if (ui.chat && e.data.id === ui.chat) { ui.data = e.data; refreshStream(); }
      return;
    }
    if (e.type === "conn") { renderTop(); if (!S.workspaces.length) render(false); return; }
    // A chat you're in finished or needs you: a tap on the wrist.
    for (const c of S.chats) {
      const was = lastStates[c.id];
      if (was && was !== c.state && c.id === ui.chat) haptic(c.state === "done" ? "ok" : c.state === "waiting" ? "warn" : "light");
      lastStates[c.id] = c.state;
    }
    if (!started) { render(false); boot(); return; }
    refreshAWS();
    if ($("#sheet").classList.contains("on")) return; // don't yank a sheet you're using
    if (swiping) return; // or a row under your finger
    keepDraft(() => render(false));
  });

  pickWorkspace();
  render(false);
  boot();
})();
