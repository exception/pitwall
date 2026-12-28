// Demo data with the same calls and events as api.js, for opening the app
// outside Telegram (a browser, screenshots). api.js replaces it inside Telegram.
(function () {
  const now = Date.now(), min = 60e3;
  const eff = [{ id: "low", label: "Low" }, { id: "medium", label: "Medium" }, { id: "high", label: "High" }, { id: "xhigh", label: "Extra high" }];
  const engines = {
    claude: { models: [{ id: "opus", label: "Opus 5.5", efforts: eff }, { id: "sonnet", label: "Sonnet 5.5", efforts: eff }, { id: "haiku", label: "Haiku 5.5", efforts: eff.slice(0, 3) }, { id: "fable", label: "Fable 5.2", efforts: eff }],
      efforts: eff,
      perms: [{ id: "default", label: "Ask", detail: "Ask before edits and commands" }, { id: "acceptEdits", label: "Accept edits", detail: "Edits go through, commands ask" }, { id: "auto", label: "Auto", detail: "A classifier approves safe actions" }, { id: "plan", label: "Plan", detail: "Read only, proposes a plan" }] },
    codex: { models: [{ id: "gpt-5.5-codex", label: "GPT-5.5 Codex", efforts: eff.slice(0, 3) }, { id: "gpt-5.5", label: "GPT-5.5", efforts: eff.slice(0, 3) }],
      efforts: eff.slice(0, 3),
      perms: [{ id: "read-only", label: "Read only", detail: "Asks for everything" }, { id: "auto", label: "Workspace", detail: "Edits in the folder, asks to go outside" }, { id: "full", label: "Full access", detail: "No sandbox" }] },
  };
  const db = {
    engines,
    macs: [
      { id: "m1", name: "MacBook Pro", self: true, online: true, hub: true, canAdd: true },
      { id: "m2", name: "Mac mini", online: true, via: "lan", spaces: [{ name: "billing-api", color: 3, agents: 2, working: 1, needs: 1 }, { name: "infra", color: 5, agents: 0, working: 0, needs: 0 }] },
      { id: "m3", name: "MacBook Air", online: false, via: "", spaces: [] },
    ],
    aws: [
      { name: "acme", profiles: ["acme-production", "acme-staging", "acme-tooling"], status: "idle" },
      { name: "sandbox", profiles: ["sandbox-staging", "sandbox-production"], status: "waiting", id: "aws-demo", who: "Builder · Pitwall · Deploy staging", portal: "https://example.com/start", code: "WDKP-QRTN", url: "https://example.com/#/device?user_code=WDKP-QRTN" },
    ],
    workspaces: [
      { id: "b1", name: "Pitwall", color: 0, mode: "harness", folder: "~/personal/pitwall" },
      { id: "b2", name: "Motordil", color: 1, mode: "code", folder: "~/work/motordil" },
      { id: "b3", name: "Canopy", color: 2, mode: "harness", folder: "~/personal/canopy" },
    ],
    agents: [
      { id: "a1", ws: "b1", name: "Builder", engine: "claude", color: 0, model: "opus" },
      { id: "a2", ws: "b1", name: "Reviewer", engine: "codex", color: 3, model: "gpt-5.5-codex" },
      { id: "a3", ws: "b1", name: "Release", engine: "claude", color: 2, model: "sonnet" },
      { id: "a4", ws: "b2", name: "Backend", engine: "claude", color: 1, model: "opus" },
      { id: "a5", ws: "b3", name: "Canopy", engine: "claude", color: 5, model: "sonnet" },
    ],
    chats: [
      { id: "h1", ws: "b1", agent: "a1", folder: "~/personal/pitwall", title: "Telegram mini app", state: "working", at: now - 1 * min, preview: "Writing the initData check…", model: "opus", effort: "high", perm: "acceptEdits", cost: 1.84, fav: true },
      { id: "h2", ws: "b1", agent: "a2", title: "Review multi-window tabs", state: "waiting", at: now - 4 * min, preview: "Wants to run swift test", model: "gpt-5.5-codex", effort: "medium", perm: "auto", cost: 0 },
      { id: "h3", ws: "b1", agent: "a3", title: "Ship 0.2.4", state: "done", at: now - 38 * min, preview: "Notarized and stapled. DMG is at build/release/Pitwall-0.2.4.dmg", model: "sonnet", effort: "medium", perm: "default", cost: 0.42 },
      { id: "h4", ws: "b1", agent: "a1", title: "Zoom perf on busy boards", state: "idle", at: now - 26 * 60 * min, preview: "Chrome now scales via bounds during live zoom.", model: "opus", effort: "high", perm: "acceptEdits", cost: 3.1, hint: "PR #212 was merged", hintShort: "Merged" },
      { id: "h7", ws: "b1", agent: "a3", title: "Bump Sparkle to 2.7", state: "idle", at: now - 4 * 24 * 60 * min, preview: "Bumped and tested the update path.", model: "sonnet", effort: "medium", perm: "default", cost: 0.3, hint: "Nothing happened for 4 days", hintShort: "4d quiet" },
      { id: "h8", ws: "b1", agent: "a1", title: "Ghostty license review", state: "idle", at: now - 9 * 24 * 60 * min, archived: now - 2 * 24 * 60 * min, preview: "Shell-integration scripts are GPLv3; kept them out of the bundle.", model: "opus", effort: "high", perm: "default", cost: 0.8 },
      { id: "h5", ws: "b2", agent: "a4", title: "Auction close race", state: "error", at: now - 12 * min, preview: "cargo test failed: 2 tests", model: "opus", effort: "high", perm: "default", cost: 0.97 },
      { id: "h6", ws: "b3", agent: "a5", title: "Sparkle appcast", state: "idle", at: now - 3 * 24 * 60 * min, preview: "Done.", model: "sonnet", effort: "low", perm: "default", cost: 0.12 },
    ],
    asks: [
      { id: "c:h2:q1", ws: "b1", chat: "h2", kind: "tool", tool: "Bash", summary: "swift test --filter WindowsTests", detail: "", canAlways: true },
      { id: "c:h1:q2", ws: "b1", chat: "h1", kind: "question", tool: "AskUserQuestion", summary: "", detail: "", canAlways: false, questions: [
        { id: "Where should answers go?", header: "Answers", text: "Where should answers go?", multi: false, other: true, options: [{ label: "Inline", detail: "In the transcript" }, { label: "Sheet", detail: "A bottom sheet" }] },
        { id: "Which platforms?", header: "Platforms", text: "Which platforms?", multi: true, other: true, options: [{ label: "iOS", detail: "" }, { label: "Android", detail: "" }, { label: "Desktop", detail: "" }] }] },
      { id: "w:p1", ws: "b2", tile: "t4", who: "codex · bids-index", kind: "tool", tool: "Bash", summary: "cargo test -p auctions", detail: "", canAlways: false },
    ],
    tiles: [
      { id: "t1", ws: "b1", kind: "agent", title: "claude · pw-fix-restore", state: "working", sub: "Editing Daemon.swift", readable: true },
      { id: "t2", ws: "b1", kind: "server", title: "npm run dev · video", state: "idle", sub: "localhost:3000", readable: true },
      { id: "t3", ws: "b1", kind: "pr", title: "PR #212 · Multi-window", state: "done", sub: "Checks passed" },
      { id: "t4", ws: "b2", kind: "agent", title: "codex · bids-index", state: "waiting", sub: "Needs approval", readable: true },
      { id: "t5", ws: "b2", kind: "terminal", title: "zsh · backend-rust", state: "idle", sub: "~/work/motordil/backend-rust", readable: true },
    ],
  };
  const tx = {
    h1: [
      { k: "user", text: "Make a Telegram mini app so I can control chats, agents and workspaces from my phone." },
      { k: "agent", text: "I'll start with the UI, then the transport. Reading the Away relay first." },
      { k: "tool", name: "Read", arg: "Pitwall/Away/AwayRemote.swift", res: "158 lines" },
      { k: "tool", name: "Read", arg: "Pitwall/Away/AwayChannels.swift", res: "451 lines" },
      { k: "agent", text: "The bot already long-polls Telegram, so pairing is done. The mini app needs an HTTPS URL that reaches the Mac." },
      { k: "tool", name: "Write", arg: "miniapp/index.html", res: "+34 −0" },
      { k: "tool", name: "Bash", arg: "curl -s localhost:8080/api/state", res: "exit 7", status: "failed" },
      { k: "turn", text: "Done in 2m 14s · 18.2k tokens" },
      { k: "user", text: "Looks good. Now wire it to the Mac." },
      { k: "phone", sent: "p-demo0001", from: "Claude", title: "Mini App prototype", text: "The first screens are ready. Open the prototype below and tell me what to change.", status: "sent", files: [{ i: 0, name: "prototype.html", kind: "html", size: 18432 }] },
      { k: "ask", ask: "c:h1:q2" },
    ],
    h2: [
      { k: "user", text: "Review the multi-window tabs branch. Focus on toasts and restore." },
      { k: "agent", text: "Reading Windows.swift and the restore path." },
      { k: "tool", name: "Read", arg: "Pitwall/App/Windows.swift", res: "612 lines" },
      { k: "ask", ask: "c:h2:q1" },
    ],
    h3: [
      { k: "user", text: "Cut 0.2.4." },
      { k: "tool", name: "Bash", arg: "scripts/release.sh", res: "exit 0" },
      { k: "agent", text: "Notarized and stapled. DMG is at `build/release/Pitwall-0.2.4.dmg`. Want me to publish it?" },
      { k: "turn", text: "Done in 4m 02s · 9.1k tokens" },
      { k: "divider", text: "Model set to Sonnet 5.5 · from next turn" },
    ],
  };
  const peeks = { t1: "$ claude\n⏺ Update(CLI/Daemon.swift)\n  ⎿  Updated with 4 additions\n⏺ Running tests…\n  ⎿  Test Suite 'All tests' passed\n✻ Thinking… (12s · esc to interrupt)", t5: "erik@mac backend-rust % cargo build\n   Compiling auctions v0.4.1\n    Finished dev [unoptimized] in 41.2s\nerik@mac backend-rust % " };
  let n = 0; const iid = () => "i" + ++n;
  Object.values(tx).forEach((l) => l.forEach((i) => (i.id = iid())));

  const subs = new Set();
  // ?tick=1: the Mac's updates while an agent works, once a second (for testing the composer).
  if (new URLSearchParams(location.search).get("tick")) setInterval(() => { db.chats.forEach((c) => { if (c.state === "working") c.at = Date.now(); }); emit(); }, 1000);
  const blobs = {};
  let watching = null;
  const chat = (id) => db.chats.find((c) => c.id === id);
  const items = (id) => (tx[id] ||= []);
  const chatData = (id) => { const c = chat(id); return { id, items: JSON.parse(JSON.stringify(items(id))), state: c.state, queued: [], activity: c.state === "working" ? c.preview : undefined,
    bar: c.state === "working" ? { phase: "tool", verb: "Editing", detail: "miniapp/app.js", since: now - 74000, tokens: "12.4k" } : c.state === "waiting" ? { phase: "waiting", verb: "Waiting for you", detail: "Bash", since: now - 4 * min } : undefined }; };
  const emit = () => { subs.forEach((f) => f({ type: "state" })); if (watching && chat(watching)) { const d = chatData(watching); subs.forEach((f) => f({ type: "chat", data: d })); } };
  const push = (cid, it) => { it.id = iid(); items(cid).push(it); };

  function fakeTurn(c, text) {
    c.state = "working"; c.at = Date.now(); c.preview = "Thinking"; emit();
    const steps = [[700, { k: "tool", name: "Grep", arg: text.split(" ").slice(0, 3).join(" "), res: "7 matches" }, "Searching"],
      [1500, { k: "tool", name: "Read", arg: "Pitwall/Harness/HarnessSession.swift", res: "840 lines" }, "Reading"],
      [2600, { k: "agent", text: "On it. I found where that lives and I'm making the change now." }, "Writing"]];
    steps.forEach(([ms, it, p]) => setTimeout(() => { push(c.id, it); c.preview = p; emit(); }, ms));
    setTimeout(() => { c.state = "done"; c.preview = "On it. I found where that lives…"; c.cost = (c.cost || 0) + 0.21; emit(); }, 2900);
  }

  window.PitwallAPI = {
    demo: true,
    connected: true,
    get state() { return db; },
    subscribe: (f) => (subs.add(f), () => subs.delete(f)),
    watchChat: (cid) => { watching = cid; },
    chat: async (cid) => chatData(cid),
    peek: async (tid) => peeks[tid] || "(no output yet)",
    sent: async (id) => ({ k: "phone", sent: id, title: "Mini App prototype", files: [{ i: 0, name: "prototype.html", kind: "html", size: 18432 }] }),
    fileURL: (id, i) => "data:text/html;charset=utf-8," + encodeURIComponent("<body style='font:16px system-ui;padding:24px'><h2>Prototype</h2><p>An HTML file an agent sent, rendered here.</p></body>"),
    upload: (file, chat, progress) => new Promise((resolve) => {
      let p = 0; const t = setInterval(() => { p = Math.min(1, p + 0.25); progress && progress(p); if (p >= 1) { clearInterval(t); const path = "/mock/" + file.name; blobs[path] = URL.createObjectURL(file); resolve({ path, name: file.name, image: /^image\//.test(file.type) }); } }, 150);
    }),
    attachmentURL: (path) => blobs[path] || "",
    send: async (cid, text, files) => {
      const c = chat(cid);
      const fs = (files || []).map((p) => ({ path: p, name: p.split("/").pop(), image: /\.(png|jpe?g|gif|webp|heic)$/i.test(p) }));
      push(cid, { k: "user", text, files: fs });
      const busy = c.state === "working" || c.state === "waiting";
      if (!busy) fakeTurn(c, text); else emit();
      return { queued: busy };
    },
    newChat: async ({ ws, agent, model, text, files }) => {
      const a = db.agents.find((x) => x.id === agent);
      const c = { id: "h" + Math.random().toString(36).slice(2, 7), ws, agent, title: (text || "Attachment").split(/\s+/).slice(0, 5).join(" "), state: "idle", at: Date.now(), preview: "", model: model || a.model, effort: "medium", perm: engines[a.engine].perms[0].id, cost: 0 };
      db.chats.unshift(c);
      await window.PitwallAPI.send(c.id, text, files);
      return { id: c.id };
    },
    answer: async (askID, decision, answers) => {
      if (decision === "answer") {
        const q = db.asks.find((x) => x.id === askID); if (!q) throw new Error("Already answered");
        db.asks = db.asks.filter((x) => x.id !== askID);
        const t = items(q.chat), i = t.findIndex((x) => x.ask === askID); if (i >= 0) t.splice(i, 1);
        push(q.chat, { k: "divider", text: "Answered from Telegram: " + Object.values(answers).map((v) => v.join(", ")).join(" · ") });
        emit(); return;
      }
      const q = db.asks.find((x) => x.id === askID); if (!q) return;
      db.asks = db.asks.filter((x) => x.id !== askID);
      if (q.chat) {
        const t = items(q.chat), i = t.findIndex((x) => x.ask === askID);
        if (i >= 0) t[i] = { id: t[i].id, k: "tool", name: q.tool, arg: q.summary, res: decision === "deny" ? "Denied" : "Allowed" };
        push(q.chat, { k: "divider", text: (decision === "deny" ? "Denied" : "Allowed") + " from Telegram" });
        const c = chat(q.chat);
        if (decision !== "deny") fakeTurn(c, q.summary); else { c.state = "idle"; emit(); }
      } else emit();
    },
    stop: async (cid) => { const c = chat(cid); c.state = "idle"; c.preview = "Stopped"; push(cid, { k: "divider", text: "Stopped" }); emit(); },
    setOption: async (cid, key, value) => { chat(cid)[key] = value; emit(); },
    removeWorkspace: async (ws) => {
      if (db.workspaces.length < 2) throw new Error("Pitwall needs one workspace; this is the last");
      db.workspaces = db.workspaces.filter((w) => w.id !== ws); db.chats = db.chats.filter((c) => c.ws !== ws);
      db.asks = db.asks.filter((q) => q.ws !== ws); db.tiles = db.tiles.filter((t) => t.ws !== ws); db.agents = db.agents.filter((a) => a.ws !== ws);
      if (db.current === ws) db.current = db.workspaces[0].id; emit(); return { ok: true };
    },
    deleteChat: async (cid) => { db.chats = db.chats.filter((c) => c.id !== cid); db.asks = db.asks.filter((q) => q.chat !== cid); delete tx[cid]; emit(); return { ok: true }; },
    favorite: async (cid) => { const c = chat(cid); c.fav = !c.fav; emit(); },
    archive: async (cid, stop) => {
      const c = chat(cid); if (!c) throw new Error("That chat is gone");
      if ((c.state === "working" || c.state === "waiting") && !stop) throw new Error("It's still working; archiving stops it");
      c.archived = Date.now(); c.state = "idle"; delete c.hint; delete c.hintShort; db.asks = db.asks.filter((q) => q.chat !== cid); emit(); return { ok: true };
    },
    unarchive: async (cid) => { const c = chat(cid); delete c.archived; emit(); return { ok: true }; },
    keep: async (cid) => { const c = chat(cid); delete c.hint; delete c.hintShort; emit(); return { ok: true }; },
    archiveFinished: async (ws) => {
      const done = db.chats.filter((c) => c.ws === ws && c.hint && !c.archived);
      done.forEach((c) => { c.archived = Date.now(); delete c.hint; delete c.hintShort; }); emit(); return { archived: done.length };
    },
    setMode: async (ws, mode) => { db.workspaces.find((x) => x.id === ws).mode = mode; emit(); },
    awsSignIn: async (name) => {
      const a = db.aws.find((x) => x.name === name); a.status = "starting"; a.who = "you, from the Mini App"; delete a.error; emit();
      setTimeout(() => { Object.assign(a, { id: "aws-" + name, status: "waiting", code: "BCDF-GHJK", url: "https://example.com/#/device?user_code=BCDF-GHJK" }); emit(); }, 900);
    },
    awsCancel: async (id) => { const a = db.aws.find((x) => x.id === id); a.status = "failed"; a.error = "Canceled"; delete a.code; delete a.url; emit(); },
    pairMac: async (offer) => {
      if (!/^pitwall:\/\/pair\?/.test(offer)) throw new Error("That isn't a Pitwall pairing code.");
      const n = (new URLSearchParams(offer.split("?")[1]).get("n")) || "Mac";
      db.macs.push({ id: "m" + Math.random().toString(36).slice(2, 7), name: n, online: true, via: "lan", spaces: [] }); emit();
      return { ok: true };
    },
  };
})();
