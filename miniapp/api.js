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
    send: (chat, text) => post("send", { chat, text }),
    newChat: (o) => post("new", o),
    answer: (ask, decision, answers) => post("answer", { ask, decision, answers }),
    stop: (chat) => post("stop", { chat }),
    setOption: (chat, key, value) => post("option", { chat, key, value }),
    favorite: (chat) => post("favorite", { chat }),
    setMode: (ws, mode) => post("mode", { ws, mode }),
  };
  window.PitwallAPI = API;
  poll();
  document.addEventListener("visibilitychange", () => { if (!document.hidden) poll(); });
})();
