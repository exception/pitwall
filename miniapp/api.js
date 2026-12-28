// The Mini App's link to Pitwall on the Mac: JSON calls, plus long polls
// (/api/wait) that answer as soon as anything changes. Inside Telegram it
// replaces the demo in mock.js. Every call carries Telegram's signed init
// data; the Mac checks it against the bot token and the paired account.
(function () {
  const tg = window.Telegram && window.Telegram.WebApp;
  const auth = (tg && tg.initData) || "";
  if (!auth) return; // outside Telegram: keep the demo

  const subs = new Set();
  const emit = (e) => subs.forEach((f) => f(e));
  let state = { workspaces: [], agents: [], chats: [], asks: [], tiles: [], engines: {} };
  let watching = null, version = "", loop = 0, abort = null, failures = 0;

  async function call(method, path, body, signal) {
    const r = await fetch(path, {
      method, signal,
      headers: { "X-Init-Data": auth, ...(body ? { "Content-Type": "application/json" } : {}) },
      body: body ? JSON.stringify(body) : undefined,
      cache: "no-store",
    });
    const o = await r.json().catch(() => ({ error: r.status === 401 ? "This isn't your Pitwall" : "Pitwall didn't answer" }));
    if (!r.ok || o.error) throw new Error(o.error || "Pitwall didn't answer");
    return o;
  }
  const post = (op, body) => call("POST", "/api/" + op, body);
  const setConnected = (on) => { if (API.connected !== on) { API.connected = on; emit({ type: "conn" }); } };

  // One loop at a time; a new chat (or coming back to the app) restarts it.
  async function poll() {
    const me = ++loop;
    if (abort) abort.abort();
    abort = new AbortController();
    const signal = abort.signal;
    let v = "";  // always start fresh so the first answer is immediate
    while (me === loop) {
      try {
        const q = new URLSearchParams({ v });
        if (watching) q.set("chat", watching);
        const o = await call("GET", "/api/wait?" + q, null, signal);
        if (me !== loop) return;
        failures = 0; setConnected(true);
        v = o.v; version = v;
        state = o.state; emit({ type: "state" });
        if (o.chat && o.chat.id === watching) emit({ type: "chat", data: o.chat });
      } catch (e) {
        if (me !== loop || signal.aborted) return;
        setConnected(false);
        await new Promise((r) => setTimeout(r, Math.min(1000 * 2 ** failures++, 15000)));
      }
    }
  }

  const API = {
    demo: false,
    connected: false,
    get state() { return state; },
    subscribe: (f) => (subs.add(f), () => subs.delete(f)),
    watchChat: (cid) => { if (cid !== watching) { watching = cid; poll(); } },
    load: async () => { state = await call("GET", "/api/state"); API.connected = true; return state; },
    chat: (cid) => call("GET", "/api/chat?id=" + encodeURIComponent(cid)),
    peek: async (tid) => (await call("GET", "/api/peek?tile=" + encodeURIComponent(tid))).text,
    sent: (id) => call("GET", "/api/sent?id=" + encodeURIComponent(id)),
    // Images and the HTML viewer load straight from the Mac, so the signature rides in the URL.
    fileURL: (id, i) => "/api/sentfile?" + new URLSearchParams({ id, i: String(i), auth }),
    // A file from the phone into the chat's attachments folder (chat may be null for a new one).
    upload: (file, chat, progress) => new Promise((resolve, reject) => {
      const x = new XMLHttpRequest();
      x.open("POST", "/api/upload?" + new URLSearchParams({ name: file.name || "Photo.jpg", chat: chat || "" }));
      x.setRequestHeader("X-Init-Data", auth);
      x.setRequestHeader("Content-Type", "application/octet-stream");
      x.upload.onprogress = (e) => e.lengthComputable && progress && progress(e.loaded / e.total);
      x.onload = () => {
        let o = {}; try { o = JSON.parse(x.responseText); } catch (_) {}
        x.status === 200 && o.path ? resolve(o) : reject(new Error(o.error || (x.status === 413 ? "That file is over 100 MB" : "Upload failed")));
      };
      x.onerror = () => reject(new Error("Upload failed"));
      x.send(file);
    }),
    attachmentURL: (path) => "/api/attachment?" + new URLSearchParams({ path, auth }),
    send: (chat, text, files) => post("send", { chat, text, files }),
    newChat: (o) => post("new", o),
    answer: (ask, decision, answers) => post("answer", { ask, decision, answers }),
    stop: (chat) => post("stop", { chat }),
    setOption: (chat, key, value) => post("option", { chat, key, value }),
    favorite: (chat) => post("favorite", { chat }),
    deleteChat: (chat) => post("delete", { chat }),
    archive: (chat, stop) => post("archive", { chat, stop: !!stop }),
    unarchive: (chat) => post("unarchive", { chat }),
    keep: (chat) => post("keep", { chat }),
    archiveFinished: (ws) => post("archivefinished", { ws }),
    removeWorkspace: (ws) => post("removews", { ws }),
    setMode: (ws, mode) => post("mode", { ws, mode }),
    awsSignIn: (name) => post("awssignin", { name }),
    awsCancel: (id) => post("awscancel", { id }),
    pairMac: (offer) => post("macpair", { offer }),
  };
  window.PitwallAPI = API;
  poll();
  document.addEventListener("visibilitychange", () => { if (!document.hidden) poll(); });
})();
