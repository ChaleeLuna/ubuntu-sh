// Server dashboard. Read-only: it only fetches data. All text goes through
// textContent, so nothing from the server or the logs can run as code here.
"use strict";

const $ = (s, r = document) => r.querySelector(s);
const el = (tag, props = {}, ...kids) => {
  const n = document.createElement(tag);
  for (const [k, v] of Object.entries(props)) {
    if (k === "class") n.className = v;
    else if (k === "text") n.textContent = v;
    else if (k.startsWith("on")) n.addEventListener(k.slice(2), v);
    else if (v !== undefined && v !== null && v !== false) n.setAttribute(k, v === true ? "" : v);
  }
  for (const k of kids.flat()) if (k !== null && k !== undefined && k !== false) n.append(k.nodeType ? k : document.createTextNode(String(k)));
  return n;
};

const state = { page: "overview", timer: null, tabs: {}, filters: {}, data: {}, user: "" };

// --- data ---------------------------------------------------------------
async function api(path, opts = {}) {
  const r = await fetch(path, { credentials: "same-origin", headers: { "Content-Type": "application/json" }, ...opts });
  if (r.status === 401) { showLogin(); throw new Error("signed out"); }
  if (!r.ok) throw new Error((await r.json().catch(() => ({}))).error || r.statusText);
  return r.json();
}
async function load(name) {
  try { state.data[name] = await api("/api/data/" + name); }
  catch (e) { if (e.message !== "signed out") state.data[name] = state.data[name] || { missing: true }; }
  return state.data[name];
}

// --- formatting -----------------------------------------------------------
const human = (b) => {
  if (b === undefined || b === null || isNaN(b)) return "-";
  const u = ["B", "KB", "MB", "GB", "TB"]; let i = 0; b = Number(b);
  while (b >= 1024 && i < u.length - 1) { b /= 1024; i++; }
  return (b >= 10 || i === 0 ? Math.round(b) : b.toFixed(1)) + " " + u[i];
};
const duration = (s) => {
  s = Math.max(0, Math.floor(s)); const d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60);
  return d ? `${d} d ${h} h` : h ? `${h} h ${m} min` : m ? `${m} min` : `${s} s`;
};
const ago = (t) => t ? duration(Date.now() / 1000 - t) + " ago" : "never";
// Same form as the times the server writes: 2026-12-19 09:26:44, in the server's display time zone
const clock = (t) => { try { return new Date(t * 1000).toLocaleString("sv-SE", { timeZone: (state.data.system && state.data.system.tz) || undefined }); } catch { return new Date(t * 1000).toLocaleString("sv-SE"); } };
const browser = (ua) => {
  const b = /Edg\//.test(ua) ? "Edge" : /Firefox\//.test(ua) ? "Firefox" : /Chrome\//.test(ua) ? "Chrome" : /Safari\//.test(ua) ? "Safari" : /curl\//.test(ua) ? "curl" : "Browser";
  const o = /iPhone|iPad/.test(ua) ? "iPhone or iPad" : /Android/.test(ua) ? "Android" : /Mac OS X/.test(ua) ? "Mac" : /Windows/.test(ua) ? "Windows" : /Linux/.test(ua) ? "Linux" : "";
  return o ? `${b} on ${o}` : b;
};
// Column names arrive in capitals; they are shown in sentence case ("4XX" stays)
const KEEP = new Set(["CPU", "HTTP", "PID", "IP", "SSL"]);
const label = (c) => /^[0-9]/.test(c) ? c : c.split(" ").map((w, i) => KEEP.has(w) ? w : i ? w.toLowerCase() : w.charAt(0) + w.slice(1).toLowerCase()).join(" ");
const level = (p, warn, alarm) => p >= alarm ? "alarm" : p >= warn ? "warn" : "";

// --- generic table with filters -----------------------------------------
// t = {columns: [...], rows: [[...], ...]}; newest rows come first from the collector
function table(id, t, opts = {}) {
  const box = el("div", { class: "tbl" });
  if (!t || !t.columns) { box.append(el("p", { class: "empty", text: "Not collected yet. It appears within a minute after the dashboard starts." })); return box; }
  const f = state.filters[id] || (state.filters[id] = { text: "", col: opts.pick ?? 1, val: "", limit: 300 });
  const pick = f.col < t.columns.length ? f.col : -1;
  const values = pick >= 0 ? [...new Set(t.rows.map((r) => r[pick]))].filter(Boolean).sort() : [];
  const input = el("input", { type: "search", placeholder: "Filter", value: f.text, "aria-label": "Filter rows" });
  const select = el("select", { "aria-label": "Only one " + (t.columns[pick] || "") },
    el("option", { value: "", text: pick >= 0 ? `Every ${t.columns[pick].toLowerCase()}` : "All" }),
    values.map((v) => el("option", { value: v, text: v, selected: v === f.val })));
  const count = el("span", { class: "count" });
  const wrap = el("div", { class: "table-wrap" });
  const more = el("div", { class: "more" });
  const draw = () => {
    const q = f.text.toLowerCase();
    const rows = t.rows.filter((r) => (!q || r.join(" ").toLowerCase().includes(q)) && (!f.val || r[pick] === f.val));
    count.textContent = rows.length === t.rows.length ? `${rows.length} rows` : `${rows.length} of ${t.rows.length} rows`;
    wrap.replaceChildren();
    if (!rows.length) { wrap.append(el("p", { class: "empty", text: t.rows.length ? "No rows match the filter." : (opts.empty || "Nothing here.") })); more.replaceChildren(); return; }
    const head = el("tr", {}, t.columns.map((c) => el("th", { scope: "col", text: label(c) })));
    const body = el("tbody", {}, rows.slice(0, f.limit).map((r) => el("tr", {}, t.columns.map((c, i) => {
      const v = r[i] ?? "";
      const cls = /^(TIME|SINCE|LAST SEEN|STARTED)$/.test(c) ? "time" : (opts.mono && opts.mono.includes(i)) ? "mono" : (opts.state === i ? stateClass(v) : "");
      return el("td", { "data-label": label(c), class: cls, text: v });
    }))));
    wrap.append(el("table", {}, el("thead", {}, head), body));
    more.replaceChildren(rows.length > f.limit ? el("button", { class: "button", type: "button", text: `Show ${Math.min(300, rows.length - f.limit)} more`, onclick: () => { f.limit += 300; draw(); } }) : "");
  };
  input.addEventListener("input", () => { f.text = input.value; f.limit = 300; draw(); });
  select.addEventListener("change", () => { f.val = select.value; f.limit = 300; draw(); });
  // A short table needs no filter
  if (t.rows.length > 8) box.append(el("div", { class: "tools" }, input, pick >= 0 && values.length > 1 ? select : "", count));
  box.append(wrap, more);
  draw();
  return box;
}
function stateClass(v) {
  v = String(v).toLowerCase();
  if (/^(running|healthy|ok|up|active|2\d\d|3\d\d|401|pass)/.test(v)) return "state-ok";
  if (/(restarting|unhealthy|paused|warn|4\d\d|expires)/.test(v)) return "state-warn";
  if (/(exited|dead|down|failed|fail|5\d\d|error|banned|ban)/.test(v)) return "state-bad";
  return "";
}

// Several tables under one heading, switched with tabs
function tabbed(id, items) {
  const cur = state.tabs[id] && items.some((i) => i.key === state.tabs[id]) ? state.tabs[id] : items[0].key;
  const panel = el("div");
  const bar = el("div", { class: "tabs", role: "tablist" });
  const show = (key) => {
    state.tabs[id] = key;
    for (const b of bar.children) b.setAttribute("aria-selected", b.dataset.key === key ? "true" : "false");
    const it = items.find((i) => i.key === key);
    panel.replaceChildren(it.render());
  };
  for (const it of items) bar.append(el("button", { type: "button", role: "tab", "data-key": it.key, text: it.label, onclick: () => show(it.key) }));
  const box = el("div", {}, bar, panel);
  show(cur);
  return box;
}

// --- pages -------------------------------------------------------------
function head(title, sub) { return el("div", { class: "page-head" }, el("h1", { text: title }), sub ? el("span", { class: "page-sub", text: sub }) : ""); }
function staleNote(d) {
  if (!d || d.missing) return el("p", { class: "stale-note", text: "No data yet. The collector writes the first values within a minute; if this stays, check the dashboard in the server-manager menu." });
  if (Date.now() / 1000 - d.generated > 180) return el("p", { class: "stale-note", text: `These values are ${ago(d.generated)}: the collector on the server is not running.` });
  return "";
}
// Width through the style object: the security policy forbids style attributes
function fill(p) { const i = document.createElement("i"); i.style.width = p + "%"; return i; }
function gauge(name, pct, value, unit, detail) {
  const p = Math.max(0, Math.min(100, Number(pct) || 0));
  return el("div", { class: "gauge" },
    el("div", { class: "gauge-name", text: name }),
    el("div", { class: "gauge-value" }, String(value), el("small", { text: unit })),
    el("div", { class: "tank " + level(p, 75, 90), role: "meter", "aria-valuemin": "0", "aria-valuemax": "100", "aria-valuenow": String(Math.round(p)), "aria-label": name }, fill(p)),
    el("div", { class: "gauge-detail", text: detail }));
}

const pages = {
  async overview() {
    const [s, p, d, w] = await Promise.all([load("system"), load("problems"), load("docker"), load("websites")]);
    const out = [head("Overview", s && s.os ? `${s.os}, up ${duration(s.uptime)}` : ""), staleNote(s)];
    if (s && !s.missing) {
      const root = (s.disks || []).find((x) => x.mount === "/") || (s.disks || [])[0] || {};
      const memPct = s.mem.total ? 100 * s.mem.used / s.mem.total : 0;
      const swapPct = s.swap.total ? 100 * s.swap.used / s.swap.total : 0;
      out.push(el("div", { class: "rail" },
        gauge("CPU", s.cpu, Math.round(s.cpu), "%", `load ${s.load.join(" ")} on ${s.cores} cores`),
        gauge("Memory", memPct, Math.round(memPct), "%", `${human(s.mem.used)} of ${human(s.mem.total)}`),
        gauge("Disk " + (root.mount || "/"), root.pct, root.pct ?? "-", "%", `${human(root.used)} of ${human(root.size)}`),
        gauge("Swap", swapPct, s.swap.total ? Math.round(swapPct) : "-", s.swap.total ? "%" : "", s.swap.total ? `${human(s.swap.used)} of ${human(s.swap.total)}` : "No swap")));
      out.push(el("div", { class: "facts" },
        el("span", {}, "Network ", el("b", { text: `${human(s.net.rx)}/s` }), " in, ", el("b", { text: `${human(s.net.tx)}/s` }), " out"),
        el("span", {}, "Server time ", el("b", { text: s.time })),
        el("span", {}, "Clock ", el("b", { text: s.clock })),
        s.reboot ? el("span", { class: "state-warn", text: "A reboot is needed to finish updates" }) : ""));
    }
    const probs = p && p.items ? p.items : [];
    out.push(el("section", {}, el("h2", { text: "Problems right now" }),
      probs.length ? el("ul", { class: "problems" }, probs.map((x) => el("li", { text: x }))) : el("p", { class: "all-clear", text: p && !p.missing ? "All checks pass." : "Not checked yet." })));
    const run = d && d.table ? d.table.rows.filter((r) => r[1] === "running").length : 0;
    out.push(el("div", { class: "split" },
      el("section", {}, el("h2", { text: d && d.table ? `Containers: ${run} of ${d.table.rows.length} running` : "Containers" }),
        table("ov-docker", d && d.table ? { columns: ["NAME", "STATE", "CPU", "MEMORY"], rows: d.table.rows.map((r) => [r[0], r[1], r[2], r[3]]) } : null, { state: 1, empty: d && d.installed === false ? "Docker is not installed." : "No containers." })),
      el("section", {}, el("h2", { text: "Websites" }), table("ov-web", w && w.table, { state: 1, pick: -1, empty: "No websites yet." }))));
    return out;
  },

  async containers() {
    const [d, l] = await Promise.all([load("docker"), load("container_logs")]);
    const names = l && l.logs ? Object.keys(l.logs).sort() : [];
    return [head("Containers", d && d.table ? `${d.table.rows.length} containers` : ""), staleNote(d),
      table("docker", d && d.table, { state: 1, empty: d && d.installed === false ? "Docker is not installed." : "No containers." }),
      el("section", {}, el("h2", { text: "Container logs" }),
        names.length ? tabbed("clogs", names.map((n) => ({ key: n, label: n, render: () => table("clog-" + n, l.logs[n], { mono: [1], pick: -1 }) })))
          : el("p", { class: "empty", text: "No container logs collected yet." }))];
  },

  async security() {
    const s = await load("security");
    const t = (s && s.tables) || {};
    const it = (key, label, opts) => ({ key, label, render: () => table("sec-" + key, t[key], opts) });
    return [head("Security", "Last 24 hours"), staleNote(s), tabbed("security", [
      it("banned", "Banned now", { empty: "Nobody is banned right now." }),
      it("f2b", "fail2ban history", { pick: 2 }),
      it("failed", "Failed logins", { pick: 2 }),
      it("logins", "Successful logins"),
      it("sudo", "sudo commands"),
      it("sudo_failed", "sudo refused"),
      it("firewall", "Firewall blocks"),
      it("accounts", "Account changes"),
      it("audit", "Audit", { state: 0, pick: 0 })])];
  },

  async logs() {
    const s = await load("logs");
    const t = (s && s.tables) || {};
    const it = (key, label, opts) => ({ key, label, render: () => table("log-" + key, t[key], opts) });
    return [head("Logs", "Last 24 hours, newest first"), staleNote(s), tabbed("logs", [
      it("errors", "Errors"), it("kernel", "Kernel"), it("web", "Websites", { pick: 1 }),
      it("docker", "Docker engine"), it("updates", "Updates"), it("tool", "server-manager")])];
  },

  async network() {
    const [p, w, s] = await Promise.all([load("ports"), load("websites"), load("security")]);
    return [head("Network"), staleNote(p),
      el("section", {}, el("h2", { text: "Ports in use" }), table("ports", p && p.table, { pick: 3 })),
      el("section", {}, el("h2", { text: "Websites" }), table("websites", w && w.table, { state: 1, pick: -1 })),
      el("section", {}, el("h2", { text: "Blocked by the firewall" }), table("net-fw", s && s.tables && s.tables.firewall, { pick: 1, empty: "Nothing was blocked, or firewall logging is off." }))];
  },

  async system() {
    const [m, top] = await Promise.all([load("maintenance"), load("top")]);
    const t = Object.assign({}, (m && m.tables) || {}, { top: top && top.table });
    const f = (m && m.facts) || {};
    const it = (key, label, opts) => ({ key, label, render: () => table("sys-" + key, t[key], opts) });
    return [head("System", f.os || ""), staleNote(m),
      el("div", { class: "facts" },
        el("span", {}, "Security updates waiting ", el("b", { text: f.updates_security ?? "-" })),
        el("span", {}, "All updates waiting ", el("b", { text: f.updates_total ?? "-" })),
        el("span", {}, "Automatic updates ", el("b", { text: f.auto_updates ?? "-" })),
        el("span", {}, "Failed services ", el("b", { text: f.failed_units ?? "-" }))),
      el("section", {}, tabbed("system", [
        it("updates", "Waiting updates"), it("failed", "Failed services"), it("backups", "Backups", { state: 2 }),
        it("certificates", "Certificates"), it("boots", "Reboots"), it("packages", "Installed or updated", { pick: 1 }), it("top", "Processes", { pick: -1 })]))];
  },

  async sessions() {
    let s; try { s = await api("/api/sessions"); } catch { s = null; }
    const act = s ? { columns: ["USER", "FROM", "VIA", "SINCE", "LAST SEEN", "BROWSER"], rows: s.active.map((x) => [x.user, x.ip, x.via, clock(x.created), ago(x.seen), browser(x.agent || "")]) } : null;
    const names = { login: "signed in", logout: "signed out", login_failed: "wrong password", blocked: "blocked: too many tries", expired: "session expired" };
    const hist = s ? { columns: ["TIME", "EVENT", "USER", "FROM", "VIA"], rows: s.history.map((x) => [clock(x.time), names[x.event] || x.event, x.user, x.ip, x.via]) } : null;
    return [head("Sign-ins", "Sign-ins to this dashboard. Accounts are managed in the server-manager menu."),
      el("section", {}, el("h2", { text: "Signed in now" }), table("sess", act, { pick: 0 })),
      el("section", {}, el("h2", { text: "Sign-in history" }), table("hist", hist, { pick: 1, state: 1 }))];
  },
};

// --- frame ---------------------------------------------------------------
async function render(first) {
  const main = $("#main");
  const y = window.scrollY;
  try {
    const nodes = await pages[state.page]();
    // Keep what the reader typed into a filter box while the data refreshes
    const active = document.activeElement;
    const typing = active && active.tagName === "INPUT" && main.contains(active);
    if (typing && !first) return;
    main.replaceChildren(...nodes.filter(Boolean));
    if (!first) window.scrollTo(0, y);
  } catch (e) {
    if (e.message !== "signed out") main.replaceChildren(el("p", { class: "stale-note", text: "The dashboard could not load: " + e.message }));
  }
  const s = state.data.system;
  if (s && !s.missing) {
    $("#host").textContent = s.host;
    document.title = s.host + " dashboard";
    const stale = Date.now() / 1000 - s.generated > 180;
    $("#live").classList.toggle("stale", stale);
    $("#live").title = stale ? "Data is not being updated" : "Data is current";
    $("#updated").textContent = "Updated " + ago(s.generated);
  }
}
function go() {
  const p = (location.hash || "#overview").slice(1);
  state.page = pages[p] ? p : "overview";
  for (const a of document.querySelectorAll(".nav a")) {
    if (a.dataset.page === state.page) a.setAttribute("aria-current", "page"); else a.removeAttribute("aria-current");
  }
  render(true);
  $("#main").focus({ preventScroll: true });
  schedule();
}
function schedule() {
  clearInterval(state.timer);
  const every = state.page === "overview" ? 5000 : state.page === "sessions" ? 15000 : 10000;
  state.timer = setInterval(() => { if (!document.hidden && !$("#app").hidden) render(false); }, every);
}

function showLogin(msg) {
  clearInterval(state.timer);
  $("#app").hidden = true;
  $("#login").hidden = false;
  $("#login-error").textContent = msg || "";
  setTimeout(() => $("#u").focus(), 0);
}
async function showApp() {
  $("#login").hidden = true;
  $("#app").hidden = false;
  go();
}

$("#login-form").addEventListener("submit", async (ev) => {
  ev.preventDefault();
  const b = $("#login-button");
  b.disabled = true; b.textContent = "Signing in";
  try {
    const r = await fetch("/api/login", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ username: $("#u").value.trim(), password: $("#p").value }) });
    const j = await r.json().catch(() => ({}));
    if (!r.ok) { $("#login-error").textContent = j.error || "Sign-in failed."; $("#p").select(); return; }
    $("#p").value = ""; state.user = j.user; showApp();
  } catch { $("#login-error").textContent = "The server did not answer. Check the connection."; }
  finally { b.disabled = false; b.textContent = "Sign in"; }
});
$("#logout").addEventListener("click", async () => {
  await fetch("/api/logout", { method: "POST", credentials: "same-origin" }).catch(() => {});
  state.data = {}; showLogin("Signed out.");
});
window.addEventListener("hashchange", go);
document.addEventListener("visibilitychange", () => { if (!document.hidden && !$("#app").hidden) render(false); });

(async () => {
  try { const me = await api("/api/me"); state.user = me.user; showApp(); }
  catch { /* showLogin was called */ }
})();
