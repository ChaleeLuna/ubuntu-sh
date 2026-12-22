// Server dashboard. It only fetches data; the one exception is the Account page,
// where the signed-in user changes their own password and ends their own sessions. All text goes through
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
  for (const k of kids.flat()) if (k !== null && k !== undefined && k !== false && k !== "") n.append(k.nodeType ? k : document.createTextNode(String(k)));
  return n;
};
const svg = (tag, attrs = {}) => { const n = document.createElementNS("http://www.w3.org/2000/svg", tag); for (const [k, v] of Object.entries(attrs)) n.setAttribute(k, v); return n; };

// --- icons -------------------------------------------------------------------
// Line icons on a 24 px grid, drawn with one path each (stroke only, the colour comes from the text)
const C9 = "M3 12a9 9 0 1018 0 9 9 0 10-18 0";   // circle, radius 9
const ICON = {
  overview: "M4 18h16M6 14l4-5 3 3 5-6",
  containers: "M4 7h16v4H4zM4 13h16v4H4z",
  security: "M12 3l7 3v5c0 5-3 8-7 10-4-2-7-5-7-10V6z",
  more: "M5 12h.01M12 12h.01M19 12h.01",
  logs: "M6 4h12v16H6zM9 8h6M9 12h6M9 16h4",
  network: C9 + "M3 12h18M12 3c3.5 3.5 3.5 14.5 0 18M12 3c-3.5 3.5-3.5 14.5 0 18",
  system: "M12 8a4 4 0 100 8 4 4 0 000-8zM12 2v3M12 19v3M2 12h3M19 12h3M5 5l2 2M17 17l2 2M19 5l-2 2M7 17l-2 2",
  backups: "M3 5h18v4H3zM5 9v10h14V9M10 13h4",
  websites: C9 + "M3 12h18M12 3c3.5 3.5 3.5 14.5 0 18M12 3c-3.5 3.5-3.5 14.5 0 18",
  config: "M4 6h9M17 6h3M4 12h3M11 12h9M4 18h11M19 18h1M15 4v4M9 10v4M17 16v4",
  sessions: "M12 12a4 4 0 100-8 4 4 0 000 8zM4 21c1-4 4-6 8-6s7 2 8 6",
  account: "M8 15a4 4 0 110-8 4 4 0 010 8zM12 11h9M18 11v3M21 11v2",
  alert: "M12 4l9 16H3zM12 10v4M12 17h.01",
  cube: "M12 3l8 4.5v9L12 21l-8-4.5v-9zM4 7.5l8 4.5 8-4.5M12 12v9",
  terminal: "M4 5h16v14H4zM8 10l3 2-3 2M13 15h3",
  plug: "M9 3v5M15 3v5M6 8h12v3a6 6 0 01-12 0zM12 17v4",
  wall: "M3 5h18v14H3zM3 10h18M3 15h18M9 5v5M15 10v5M9 15v4",
  disk: "M3 13l3-8h12l3 8v6H3zM3 13h18M17 16h.01",
  cpu: "M7 7h10v10H7zM10 3v4M14 3v4M10 17v4M14 17v4M3 10h4M3 14h4M17 10h4M17 14h4",
  wrench: "M15 4a5 5 0 015.5 6.5L11 20a2 2 0 01-3-3l9.5-9.5A5 5 0 0115 4z",
  clock: C9 + "M12 7v5l3 2",
  device: "M5 5h14v10H5zM3 19h18",
  gauge: "M4 17a8 8 0 1116 0M12 17l4-6",
  calendar: "M4 6h16v14H4zM4 10h16M8 3v4M16 3v4",
  lock: "M6 11h12v9H6zM8 11V8a4 4 0 018 0v3",
  link: "M10 14a4 4 0 006 0l3-3a4 4 0 00-6-6l-1 1M14 10a4 4 0 00-6 0l-3 3a4 4 0 006 6l1-1",
  database: "M4 6c0-1.7 3.6-3 8-3s8 1.3 8 3v12c0 1.7-3.6 3-8 3s-8-1.3-8-3zM4 6c0 1.7 3.6 3 8 3s8-1.3 8-3M4 12c0 1.7 3.6 3 8 3s8-1.3 8-3",
  power: "M12 3v8M7 6a8 8 0 1010 0",
  activity: "M3 12h4l3-7 4 14 3-7h4",
  down: "M12 4v15M6 13l6 6 6-6",
  up: "M12 20V5M6 11l6-6 6 6",
  restart: "M20 12a8 8 0 11-2.3-5.7M20 4v5h-5",
  failed: C9 + "M9 9l6 6M15 9l-6 6",
  archive: "M3 5h18v4H3zM5 9v10h14V9M10 13h4",
  download: "M12 4v11M7 10l5 5 5-5M5 20h14",
  ping: "M13 3L5 14h6l-1 7 8-11h-6z",
  globe: C9 + "M3 12h18M12 3c3.5 3.5 3.5 14.5 0 18M12 3c-3.5 3.5-3.5 14.5 0 18",
};
const icon = (name) => { const n = svg("svg", { viewBox: "0 0 24 24", class: "ic", "aria-hidden": "true" }); n.append(svg("path", { d: ICON[name] || ICON.overview })); return n; };
const CARD_ICON = {
  "Problems right now": "alert", "Containers": "containers", "Websites": "globe", "All containers": "cube", "Container logs": "logs",
  "On SSH now": "terminal", "Security events": "security", "Logs": "logs", "Ports in use": "plug", "Blocked by the firewall": "wall",
  "Disks": "disk", "Processes": "cpu", "Maintenance": "wrench", "Signed in now": "sessions", "Sign-in history": "clock",
  "Your devices": "device", "Change password": "account", "Internet speed": "gauge", "Scheduled jobs": "calendar", "Firewall": "wall",
  "Access": "lock", "Docker": "cube", "Databases": "database",
  "Categories": "archive", "Recent backups": "clock", "Storage": "disk", "Running websites": "globe", "Setup": "wrench",
};
const TILE_ICON = {
  "Uptime": "power", "Load": "activity", "Down": "down", "Up": "up", "Server time": "clock", "Reboot": "restart", "Failed services": "failed",
  "Security updates": "security", "Newest backup": "archive", "Certificates": "lock", "All updates": "download", "Automatic updates": "restart", "Ping": "ping",
  "Backups": "archive", "Docker": "cube", "Websites": "globe", "Server settings": "system", "Space used": "disk", "Kept for": "calendar", "Google Drive": "up",
  "Nginx": "plug", "Cloudflare Tunnel": "link", "Tailscale": "lock",
};

const state = { page: "overview", timer: null, tabs: {}, filters: {}, data: {}, user: "" };
const phone = window.matchMedia("(max-width: 760px)");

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
const isStale = (d, limit = 180) => !d || d.missing || Date.now() / 1000 - d.generated > limit;
const SLOW = 660;   // config, maintenance and speed are written every 5 minutes
// Same form as the times the server writes: 2026-12-19 09:26:44, in the server's display time zone
const clock = (t) => { try { return new Date(t * 1000).toLocaleString("sv-SE", { timeZone: (state.data.system && state.data.system.tz) || undefined }); } catch { return new Date(t * 1000).toLocaleString("sv-SE"); } };
const browser = (ua) => {
  const b = /Edg\//.test(ua) ? "Edge" : /Firefox\//.test(ua) ? "Firefox" : /Chrome\//.test(ua) ? "Chrome" : /Safari\//.test(ua) ? "Safari" : /curl\//.test(ua) ? "curl" : "Browser";
  const o = /iPhone|iPad/.test(ua) ? "iPhone or iPad" : /Android/.test(ua) ? "Android" : /Mac OS X/.test(ua) ? "Mac" : /Windows/.test(ua) ? "Windows" : /Linux/.test(ua) ? "Linux" : "";
  return o ? `${b} on ${o}` : b;
};
// Column names arrive in capitals; they are shown in sentence case ("4XX" and acronyms stay)
const KEEP = new Set(["CPU", "HTTP", "PID", "IP", "SSL"]);
const label = (c) => /^[0-9]/.test(c) ? c : c.split(" ").map((w, i) => KEEP.has(w) ? w : i ? w.toLowerCase() : w.charAt(0) + w.slice(1).toLowerCase()).join(" ");
function stateClass(v) {
  v = String(v).toLowerCase();
  if (/^(running|healthy|ok|up|active|2\d\d|3\d\d|401|pass|signed in)/.test(v)) return "ok";
  if (/(restarting|unhealthy|paused|warn|4\d\d|expires|old)/.test(v)) return "warn";
  if (/(exited|dead|down|failed|fail|5\d\d|error|banned|^ban|none|wrong|blocked)/.test(v)) return "bad";
  return "";
}

// --- Thai descriptions -----------------------------------------------------------
// One plain line under each page and card title: what it shows and what to look for
const TH_PAGE = {
  overview: "ภาพรวมของเครื่อง: ทรัพยากรที่ใช้อยู่ ปัญหาที่ต้องดู และสถานะของ container กับเว็บไซต์",
  containers: "Container ทั้งหมดใน Docker พร้อมสถานะ การใช้ทรัพยากร และ log ล่าสุดของแต่ละตัว",
  security: "เหตุการณ์ด้านความปลอดภัยใน 24 ชั่วโมงล่าสุด: ใครเข้าเครื่อง ใครถูกบล็อก และใครใช้ sudo",
  logs: "Log ของระบบใน 24 ชั่วโมงล่าสุด เรียงจากใหม่ไปเก่า ใช้หาสาเหตุเมื่อมีอะไรผิดปกติ",
  network: "พอร์ตที่เปิดอยู่ การเชื่อมต่อที่ไฟร์วอลล์บล็อกไว้ และความเร็วอินเทอร์เน็ต",
  websites: "เว็บไซต์ที่รันอยู่บนเครื่องนี้ ตอบปกติไหม และเข้ามาทางไหน: Nginx, Cloudflare Tunnel หรือ Tailscale",
  config: "การตั้งค่าของเครื่องแบบดูอย่างเดียว: งานตั้งเวลา ไฟร์วอลล์ การเข้าถึง Docker และฐานข้อมูล",
  system: "อัปเดต service ที่ล้ม ใบรับรอง SSL ดิสก์ และโปรเซสที่ใช้ทรัพยากรมาก",
  backups: "backup ของแต่ละหมวด ทำล่าสุดเมื่อไร สำเร็จหรือไม่ และเก็บไว้ที่ไหน",
  sessions: "ใครกำลังใช้ dashboard นี้อยู่ และประวัติการล็อกอินทั้งหมด",
  more: "หน้าอื่นๆ ของ dashboard",
  account: "บัญชีของคุณ: เปลี่ยนรหัสผ่าน และออกจากระบบบนอุปกรณ์อื่น",
};
const TH_CARD = {
  "Problems right now": "ปัญหาที่ระบบตรวจเจอตอนนี้ เช่น ดิสก์ใกล้เต็มหรือ service ล้ม ถ้าว่างแปลว่าปกติ",
  "Containers": "สถานะของแต่ละ container: จุดเขียวคือทำงานปกติ จุดแดงคือหยุดหรือล้ม",
  "Websites": "เว็บไซต์บนเครื่องนี้ตอบหรือไม่ ตอบเร็วแค่ไหน และมี error เท่าไร",
  "All containers": "ทุก container พร้อม CPU, RAM, health และจำนวนครั้งที่ restart ถ้า restart บ่อยแปลว่ามีปัญหา",
  "Container logs": "ข้อความล่าสุดที่แต่ละ container พิมพ์ออกมา ใช้ดูว่าทำไมมันล้ม",
  "On SSH now": "คนที่เชื่อมต่อ SSH อยู่ตอนนี้ ถ้าเห็นชื่อหรือ IP ที่ไม่รู้จัก ให้ตรวจสอบทันที",
  "Security events": "ล็อกอินที่สำเร็จและล้มเหลว IP ที่ fail2ban แบน การใช้ sudo และผลตรวจความปลอดภัย",
  "Logs": "เลือกประเภท log ด้านบน แล้วพิมพ์ค้นหาเพื่อกรองข้อความ",
  "Ports in use": "พอร์ตที่โปรแกรมเปิดรอการเชื่อมต่อ และใครเข้าถึงได้บ้าง",
  "Blocked by the firewall": "การเชื่อมต่อที่ไฟร์วอลล์ปฏิเสธ ส่วนใหญ่เป็นบอทสแกนพอร์ต ไม่ต้องกังวล",
  "Disks": "พื้นที่และ inode ของแต่ละดิสก์ ถ้าเกิน 90% ควรลบไฟล์หรือขยายดิสก์",
  "Processes": "โปรเซสที่ใช้ CPU มากที่สุด ใช้หาว่าอะไรทำให้เครื่องช้า",
  "Maintenance": "อัปเดตที่รออยู่ service ที่ล้ม ใบรับรอง SSL และประวัติการรีบูต",
  "Categories": "backup ล่าสุดของแต่ละหมวด ควรไม่เกิน 1 วัน สีแดงคือตั้งเวลาไว้แต่ยังไม่มี backup เลย",
  "Recent backups": "backup 30 ครั้งล่าสุด อยู่ในหมวดไหน ขนาดเท่าไร และสำเร็จหรือไม่",
  "Storage": "backup เก็บไว้ที่ไหน ใช้พื้นที่เท่าไร และเก็บย้อนหลังกี่วัน",
  "Running websites": "ทุกเว็บที่เจอ ตอบด้วย HTTP code อะไร ตอบเร็วแค่ไหน และเข้ามาทาง Nginx, Cloudflare, Docker หรือ Tailscale กดชื่อเพื่อเปิดเว็บ",
  "Setup": "การตั้งค่าของแต่ละช่องทาง: เว็บใน Nginx โดเมนใน Cloudflare Tunnel และเครื่องกับลิงก์ใน Tailscale",
  "Signed in now": "อุปกรณ์ที่ล็อกอิน dashboard อยู่ตอนนี้ \"Remembered\" คือเลือกให้จำไว้ 30 วัน",
  "Sign-in history": "ประวัติการล็อกอิน รหัสผิด และการถูกบล็อกของ dashboard นี้",
  "Your devices": "อุปกรณ์ที่ล็อกอินด้วยบัญชีนี้ ถ้าไม่รู้จักเครื่องไหน ให้กด Sign out แล้วเปลี่ยนรหัสผ่าน",
  "Change password": "รหัสผ่านใหม่ต้องยาวอย่างน้อย 12 ตัวอักษร เมื่อเปลี่ยนแล้ว อุปกรณ์อื่นจะถูกออกจากระบบ",
  "Internet speed": "ความเร็วอินเทอร์เน็ตของเครื่อง วัดทุกวันตอนตี 4 และเก็บผลย้อนหลัง 90 วัน",
  "Scheduled jobs": "งานที่ตั้งเวลาไว้: งานของ server-manager, cron อื่นๆ และ systemd timer พร้อมเวลารันครั้งล่าสุดและครั้งถัดไป",
  "Firewall": "กฎของไฟร์วอลล์ (ufw) ว่าพอร์ตไหนเปิดให้ใครเข้าได้ ถ้าไฟร์วอลล์ปิด ทุกพอร์ตที่เปิดอยู่จะเข้าถึงได้หมด",
  "Access": "ใครเข้าเครื่องได้และด้วยวิธีไหน: การตั้งค่า SSH, jail ของ fail2ban และบัญชีผู้ใช้บนเครื่อง",
  "Docker": "image, volume และ network ของ Docker พร้อมขนาดที่ใช้บนดิสก์",
  "Databases": "ฐานข้อมูล PostgreSQL บนเครื่องนี้ ขนาด และเจ้าของ",
};
const th = (text) => text ? el("p", { class: "th", lang: "th", text }) : "";

// --- components ------------------------------------------------------------
// "updated 4 s ago" for one section; red when the collector stopped
function fresh(generated, limit = 180) {
  const t = generated ? Date.now() / 1000 - generated : null;
  return el("span", { class: "fresh" + (t === null || t > limit ? " old" : ""), text: t === null ? "not collected yet" : t < 2 ? "just now" : "updated " + ago(generated) });
}
// generated is a time, or [time, limit] for data written less often
function section(title, generated, ...children) {
  const key = title.split(",")[0];
  const [t, limit] = Array.isArray(generated) ? generated : [generated, 180];
  return el("section", { class: "card" },
    el("div", { class: "card-head" }, icon(CARD_ICON[key]), el("div", { class: "card-title" }, el("h2", { text: title }), th(TH_CARD[key])),
      generated !== undefined ? fresh(t, limit) : ""),
    el("div", { class: "card-body" }, ...children));
}
function staleNote(d, limit = 180) {
  if (!d || d.missing) return el("p", { class: "stale-note", text: "No data yet. The collector writes the first values within a minute; if this stays, check the dashboard in the server-manager menu." });
  if (isStale(d, limit)) return el("p", { class: "stale-note", text: `These values are from ${ago(d.generated)}: the collector on the server is not running.` });
  return "";
}
// Ring widget: the arc length is set through the style object (the security policy forbids style attributes)
function ring(kind, pct, value, detail) {
  const r = 42, c = 2 * Math.PI * r, p = pct === null || isNaN(pct) ? 0 : Math.max(0, Math.min(100, pct));
  const arc = svg("circle", { class: "ring-arc", cx: 50, cy: 50, r });
  arc.style.strokeDasharray = `${(p / 100) * c} ${c}`;
  if (pct === null || isNaN(pct) || p === 0) arc.style.display = "none";    // a round line cap would leave a dot
  const dial = svg("svg", { viewBox: "0 0 100 100", "aria-hidden": "true" });
  dial.append(svg("circle", { class: "ring-track", cx: 50, cy: 50, r }), arc);
  const names = { cpu: "CPU", mem: "Memory", disk: "Disk", swap: "Swap" };
  const lvl = pct === null ? "" : p >= 90 ? " bad" : p >= 75 ? " warn" : "";
  return el("div", { class: `card ring ring-${kind}${lvl}`, role: "meter", "aria-label": names[kind], "aria-valuemin": "0", "aria-valuemax": "100", "aria-valuenow": String(Math.round(p)) },
    el("div", { class: "ring-name", text: names[kind] }),
    el("div", { class: "ring-dial" }, dial, el("div", { class: "ring-value" }, pct === null ? "-" : String(value), pct === null ? "" : el("small", { text: "%" }))),
    el("div", { class: "ring-detail", text: detail }));
}
// Small cards with one number each; level "warn" or "bad" colours the value. hint is Thai; with href the tile is a link
function tiles(list) {
  return el("div", { class: "tiles" }, list.filter(Boolean).map(([name, value, hint, level, href]) =>
    el(href ? "a" : "div", { class: "card tile" + (level ? " " + level : ""), href },
      el("span", { class: "tile-label" }, icon(TILE_ICON[name] || (/^Database /.test(name) ? "database" : "archive")), name), el("b", { class: "tile-value", text: value ?? "-" }), hint ? el("span", { class: "tile-hint", lang: "th", text: hint }) : "")));
}
// Several tables under one heading, switched with a segmented control
function segmented(id, items) {
  const cur = state.tabs[id] && items.some((i) => i.key === state.tabs[id]) ? state.tabs[id] : items[0].key;
  const panel = el("div");
  const bar = el("div", { class: "segmented", role: "tablist" });
  const show = (key) => {
    state.tabs[id] = key;
    for (const b of bar.children) b.setAttribute("aria-selected", b.dataset.key === key ? "true" : "false");
    panel.replaceChildren(items.find((i) => i.key === key).render());
  };
  for (const it of items) bar.append(el("button", { type: "button", role: "tab", "data-key": it.key, text: it.label, onclick: () => show(it.key) }));
  show(cur);
  return el("div", {}, bar, panel);
}
// Table with filters; on phones the rows are list cells. t = {columns, rows}, newest first
// A LINK cell holds "https://host https://host"; anything else stays plain text
const linkCell = (v) => {
  const urls = String(v || "").split(" ").filter(Boolean);
  if (!urls.length || !urls.every((u) => /^https:\/\/[a-z0-9.-]+$/i.test(u))) return null;
  return urls.flatMap((u, i) => [i ? " " : "", el("a", { href: u, target: "_blank", rel: "noopener noreferrer", text: u.slice(8) })]);
};

// A website cell is a name (opened over HTTPS) or a full http(s) address such as a port shared through Tailscale
const siteLink = (v) => {
  const href = /^https?:\/\/[a-z0-9.-]+(:\d+)?(\/[^\s"<>]*)?$/i.test(v || "") ? v : /^[a-z0-9-]+(\.[a-z0-9-]+)+$/i.test(v || "") ? "https://" + v : null;
  return href ? el("a", { href, target: "_blank", rel: "noopener noreferrer", text: v }) : null;
};

function table(id, t, opts = {}) {
  const box = el("div", { class: "tbl" });
  if (!t || !t.columns) { box.append(el("p", { class: "empty", text: "Not collected yet. It appears within a minute after the dashboard starts." })); return box; }
  const f = state.filters[id] || (state.filters[id] = { text: "", val: "", limit: 300 });
  const pick = opts.pick ?? 1;
  const usePick = pick >= 0 && pick < t.columns.length;
  const values = usePick ? [...new Set(t.rows.map((r) => r[pick]))].filter(Boolean).sort() : [];
  const timeCol = t.columns.findIndex((c) => /^(TIME|SINCE|STARTED)$/.test(c));
  const mainCol = t.columns.findIndex((c, i) => i !== timeCol && !/^(LAST SEEN)$/.test(c));
  const input = el("input", { class: "search", type: "search", placeholder: "Search", value: f.text, "aria-label": "Search rows", "data-table": id });
  const select = el("select", { "aria-label": "Only one " + label(t.columns[pick] || "") },
    el("option", { value: "", text: usePick ? `Every ${label(t.columns[pick]).toLowerCase()}` : "All" }),
    values.map((v) => el("option", { value: v, text: v, selected: v === f.val })));
  const count = el("span", { class: "count" });
  const wrap = el("div");
  const more = el("div", { class: "more" });
  const draw = () => {
    const q = f.text.toLowerCase();
    const rows = t.rows.filter((r) => (!q || r.join(" ").toLowerCase().includes(q)) && (!f.val || r[pick] === f.val));
    count.textContent = rows.length === t.rows.length ? `${rows.length} rows` : `${rows.length} of ${t.rows.length}`;
    wrap.replaceChildren();
    if (!rows.length) { wrap.append(el("p", { class: "empty", text: t.rows.length ? "No rows match the search." : (opts.empty || "Nothing here.") })); more.replaceChildren(); return; }
    const shown = rows.slice(0, f.limit);
    if (phone.matches) {
      wrap.append(el("ul", { class: "list" }, shown.map((r) => {
        const dot = opts.state !== undefined ? stateClass(r[opts.state]) : "";
        return el("li", { class: "cell" + (opts.state === undefined ? " nodot" : "") },
          opts.state !== undefined ? el("span", { class: "cell-dot" + (dot ? " dot-" + dot : "") }) : "",
          mainCol === opts.site && siteLink(r[mainCol]) ? el("div", { class: "cell-main" }, siteLink(r[mainCol])) : el("div", { class: "cell-main", text: r[mainCol] ?? "" }),
          t.columns.map((c, i) => i === mainCol || !r[i] || r[i] === "-" ? "" :
            c === "LINK" && linkCell(r[i]) ? el("div", { class: "cell-sub" }, `${label(c)}: `, linkCell(r[i])) :
            el("div", { class: "cell-sub" + (opts.mono && opts.mono.includes(i) ? " mono" : "") + (i === opts.state && dot ? " state-" + dot : ""), text: i === timeCol ? r[i] : `${label(c)}: ${r[i]}` })));
      })));
    } else {
      const head = el("tr", {}, t.columns.map((c) => el("th", { scope: "col", text: label(c) })));
      const body = el("tbody", {}, shown.map((r) => el("tr", {}, t.columns.map((c, i) => {
        const cls = i === timeCol || c === "LAST SEEN" ? "time" : opts.mono && opts.mono.includes(i) ? "mono" : i === opts.state && stateClass(r[i]) ? "state-" + stateClass(r[i]) : "";
        const links = c === "LINK" ? linkCell(r[i]) : i === opts.site ? siteLink(r[i]) : null;
        return links ? el("td", { "data-label": label(c), class: cls }, links) : el("td", { "data-label": label(c), class: cls, text: r[i] ?? "" });
      }))));
      wrap.append(el("div", { class: "table-wrap" }, el("table", {}, el("thead", {}, head), body)));
    }
    more.replaceChildren(rows.length > f.limit ? el("button", { class: "button", type: "button", text: `Show ${Math.min(300, rows.length - f.limit)} more`, onclick: () => { f.limit += 300; draw(); } }) : "");
  };
  input.addEventListener("input", () => { f.text = input.value; f.limit = 300; draw(); });
  select.addEventListener("change", () => { f.val = select.value; f.limit = 300; draw(); });
  // A short table needs no search
  if (t.rows.length > 8 || f.text || f.val) box.append(el("div", { class: "tools" }, el("div", { class: "search-wrap" }, input), usePick && values.length > 1 ? select : "", count));
  box.append(wrap, more);
  draw();
  return box;
}
// Short status list used on the overview: a dot, a name and one line of detail
function statusList(rows, empty) {
  if (!rows.length) return el("p", { class: "empty", text: empty });
  return el("ul", { class: "list" }, rows.map(([name, st, detail]) => el("li", { class: "cell" },
    el("span", { class: "cell-dot dot-" + (stateClass(st) || "ok") }), el("div", { class: "cell-main", text: name }), detail ? el("div", { class: "cell-sub", text: detail }) : "")));
}

// --- pages -------------------------------------------------------------
const head = (title, sub) => el("div", { class: "page-head" }, el("div", { class: "page-title" }, el("h1", { text: title }), th(TH_PAGE[state.page])),
  sub ? el("span", { class: "page-sub", text: sub }) : "");
const LOAD_TH = { normal: "ภาระงานปกติ", busy: "เครื่องเริ่มยุ่ง", overloaded: "งานล้นเครื่อง ควรตรวจโปรเซส" };
const MORE = [["logs", "Logs"], ["network", "Network"], ["websites", "Websites"], ["system", "System"], ["backups", "Backups"], ["config", "Config"], ["sessions", "Sign-ins"], ["account", "Account"]];
const tablesOf = (d) => (d && d.tables) || {};
// One backup category: red when it is scheduled but has never been made, yellow after 26 hours
const DAY_PLUS = 93600;
const bkLevel = (c) => c.last === null ? (c.schedule === "off" ? "" : "bad") : Date.now() / 1000 - c.last > DAY_PLUS ? "warn" : "";
const bkWhen = (sch) => sch === "off" ? "ไม่ได้ตั้งเวลา backup อัตโนมัติ" : "backup อัตโนมัติ " + sch.replace(/^daily at /, "ทุกวันเวลา ");
// The category that is most behind: never made first, then the oldest
function bkWorst(b) {
  const cats = ((b && b.categories) || []).filter((c) => c.schedule !== "off" || c.last !== null);
  return cats.sort((x, y) => (x.last ?? -1) - (y.last ?? -1))[0] || null;
}
const mbit = (b) => (Math.round(b / 1e5) / 10).toFixed(1) + " Mbit/s";
function speedTiles(l) {
  if (!l) return tiles([["Down", "-", "ยังไม่เคยวัด จะวัดครั้งแรกตอนตี 4"], ["Up", "-", "ความเร็วอัปโหลด"], ["Ping", "-", "เวลาตอบกลับของเซิร์ฟเวอร์ทดสอบ"]]);
  if (!l.ok) return tiles([["Down", "Failed", "การวัดครั้งล่าสุดล้มเหลว ดูสาเหตุในตารางด้านล่าง", "bad"], ["Up", "-", "ความเร็วอัปโหลด"], ["Ping", "-", "เวลาตอบกลับของเซิร์ฟเวอร์ทดสอบ"]]);
  return tiles([["Down", mbit(l.down), `ดาวน์โหลด วัดเมื่อ ${clock(l.time)}`], ["Up", mbit(l.up), "ความเร็วอัปโหลด"],
    ["Ping", Math.round(l.ping) + " ms", "เวลาตอบกลับ ยิ่งน้อยยิ่งดี", l.ping > 150 ? "warn" : ""]]);
}

const pages = {
  async overview() {
    const [s, p, d, w, m, b] = await Promise.all([load("system"), load("problems"), load("docker"), load("websites"), load("maintenance"), load("backups")]);
    const f = (m && m.facts) || {};
    const out = [];
    if (s && !s.missing) {
      const root = (s.disks || []).find((x) => x.mount === "/") || (s.disks || [])[0] || {};
      const memPct = s.mem.total ? 100 * s.mem.used / s.mem.total : 0;
      const swapPct = s.swap.total ? 100 * s.swap.used / s.swap.total : null;
      out.push(el("div", { class: "rings" },
        ring("cpu", s.cpu, Math.round(s.cpu), `load ${s.load[0]} on ${s.cores} cores`),
        ring("mem", memPct, Math.round(memPct), `${human(s.mem.used)} of ${human(s.mem.total)}`),
        ring("disk", root.pct ?? null, root.pct, `${human(root.used)} of ${human(root.size)}`),
        ring("swap", swapPct, Math.round(swapPct), s.swap.total ? `${human(s.swap.used)} of ${human(s.swap.total)}` : "No swap")));
      const worst = bkWorst(b);
      const cert = f.cert_days_min;
      out.push(tiles([
        ["Uptime", duration(s.uptime), "เปิดเครื่องมานานเท่าไร"],
        ["Load", `${s.load[0]} / ${s.cores} cores`, LOAD_TH[s.load_verdict], s.load_verdict === "overloaded" ? "bad" : s.load_verdict === "busy" ? "warn" : ""],
        ["Down", `${human(s.net.rx)}/s`, "ข้อมูลที่เข้าเครื่องต่อวินาที"],
        ["Up", `${human(s.net.tx)}/s`, "ข้อมูลที่ออกจากเครื่องต่อวินาที"],
        ["Server time", String(s.time).split(" ").pop(), `${String(s.time).split(" ").slice(0, -1).join(" ")} นาฬิกา${s.clock === "correct" ? "ตรง" : "ไม่ตรง: " + s.clock}`, s.clock === "correct" ? "" : "warn"],
        ["Reboot", s.reboot ? "Needed" : "Not needed", s.reboot ? "ต้องรีบูตเพื่อให้อัปเดตมีผล" : "ไม่ต้องรีบูต", s.reboot ? "warn" : ""],
        ["Failed services", f.failed_units, "service ที่หยุดทำงานผิดปกติ ควรเป็น 0", Number(f.failed_units) > 0 ? "bad" : ""],
        ["Security updates", f.updates_security, "อัปเดตความปลอดภัยที่ยังไม่ได้ติดตั้ง", Number(f.updates_security) > 0 ? "warn" : ""],
        !b || b.missing ? ["Backups", "-", "ยังไม่ได้อ่านข้อมูล backup", "", "#backups"]
          : worst ? ["Backups", worst.last === null ? "None" : ago(worst.last), `เก่าที่สุดคือ ${worst.name} กดเพื่อดูทุกหมวด`, bkLevel(worst), "#backups"]
          : ["Backups", "None", "ยังไม่มี backup และไม่ได้ตั้งเวลาไว้", "bad", "#backups"],
        ["Certificates", cert === null || cert === undefined ? "No SSL" : `${cert} days`, "ใบรับรอง SSL ที่จะหมดอายุเร็วที่สุด",
          cert === null || cert === undefined ? "" : cert < 3 ? "bad" : cert < 14 ? "warn" : ""]]));
    }
    const probs = (p && p.items) || [];
    const run = d && d.table ? d.table.rows.filter((r) => r[1] === "running").length : 0;
    out.push(el("div", { class: "grid-auto" },
      section("Problems right now", p && p.generated,
        probs.length ? statusList(probs.map((x) => [x, "failed", ""]), "") : el("p", { class: "all-clear", text: p && !p.missing ? "All checks pass" : "Not checked yet" })),
      section(d && d.table ? `Containers, ${run} of ${d.table.rows.length} running` : "Containers", d && d.generated,
        d && d.installed === false ? el("p", { class: "empty", text: "Docker is not installed." }) :
          statusList(d && d.table ? d.table.rows.map((r) => [r[0], r[1], `${r[1]}, CPU ${r[2]}, memory ${r[3]}`]) : [], "No containers.")),
      section("Websites", w && w.generated,
        statusList(w && w.table ? w.table.rows.map((r) => [r[0], r[1], `HTTP ${r[1]}, ${r[2]}, ${r[4]} requests a minute`]) : [], "No websites yet."))));
    return [head("Overview", s && s.os ? `${s.os}, up ${duration(s.uptime)}` : ""), staleNote(s), el("div", { class: "stack" }, out)];
  },

  async containers() {
    const [d, l] = await Promise.all([load("docker"), load("container_logs")]);
    const names = l && l.logs ? Object.keys(l.logs).sort() : [];
    return [head("Docker", d && d.table ? `${d.table.rows.length} containers` : ""), staleNote(d),
      el("div", { class: "stack" },
        section("All containers", d && d.generated, table("docker", d && d.table, { state: 1, empty: d && d.installed === false ? "Docker is not installed." : "No containers." })),
        section("Container logs", l && l.generated, names.length ? segmented("clogs", names.map((n) => ({ key: n, label: n, render: () => table("clog-" + n, l.logs[n], { mono: [1], pick: -1 }) })))
          : el("p", { class: "empty", text: "No container logs collected yet." })))];
  },

  async security() {
    const s = await load("security"); const t = tablesOf(s);
    const it = (key, lbl, opts) => ({ key, label: lbl, render: () => table("sec-" + key, t[key], opts) });
    return [head("Security", "Last 24 hours"), staleNote(s), el("div", { class: "stack" },
      section("On SSH now", s && s.generated, table("sec-ssh-now", t.ssh_now, { pick: 0, empty: "Nobody is connected over SSH right now." })),
      section("Security events", s && s.generated, segmented("security", [
      it("banned", "Banned now", { empty: "Nobody is banned right now." }), it("f2b", "fail2ban", { pick: 2, state: 1 }),
      it("failed", "Failed logins", { pick: 2 }), it("logins", "Logins"), it("sudo", "sudo"), it("sudo_failed", "sudo refused"),
      it("firewall", "Firewall"), it("accounts", "Accounts"), it("audit", "Audit", { state: 0, pick: 0 })])))];
  },

  async logs() {
    const s = await load("logs"); const t = tablesOf(s);
    const it = (key, lbl, opts) => ({ key, label: lbl, render: () => table("log-" + key, t[key], opts) });
    return [head("Logs", "Last 24 hours, newest first"), staleNote(s), section("Logs", s && s.generated, segmented("logs", [
      it("errors", "Errors"), it("kernel", "Kernel"), it("web", "Websites", { pick: 1 }), it("docker", "Docker"), it("updates", "Updates"), it("tool", "server-manager")]))];
  },

  async network() {
    const [p, s, sp] = await Promise.all([load("ports"), load("security"), load("speedtest")]);
    return [head("Network"), staleNote(p), el("div", { class: "stack" },
      section("Ports in use", p && p.generated, table("ports", p && p.table, { pick: 3 })),
      section("Internet speed", [sp && sp.generated, SLOW], speedTiles(sp && sp.latest),
        table("speed", sp && sp.table, { state: 5, pick: -1, empty: "No speed test yet. The first one runs at 04:00, or now from the server-manager menu." })),
      section("Blocked by the firewall", s && s.generated, table("net-fw", tablesOf(s).firewall, { pick: 1, empty: "Nothing was blocked, or firewall logging is off." })))];
  },

  async websites() {
    const [w, c] = await Promise.all([load("websites"), load("config")]);
    const f = (w && w.facts) || {}; const t = tablesOf(c); const rows = (w && w.table && w.table.rows) || [];
    const up = rows.filter((r) => stateClass(r[1]) === "ok").length;
    const word = (v) => v ? v.charAt(0).toUpperCase() + v.slice(1) : "-";
    const NG = { running: "ติดตั้งบนเครื่องและทำงานอยู่", stopped: "ติดตั้งบนเครื่องแต่หยุดทำงาน", "in Docker": "รันใน container ของ Docker", none: "ไม่ได้ใช้ Nginx" };
    const TU = { connected: "เชื่อมต่อกับ Cloudflare อยู่", "not connected": "ตั้งค่าไว้แต่เชื่อมต่อไม่ได้", "in Docker": "cloudflared รันใน container ของ Docker", none: "ยังไม่ได้ตั้งค่า" };
    const it = (key, lbl, opts) => table("ws-" + key, t[key], opts);
    return [head("Websites", rows.length ? `${rows.length} website${rows.length === 1 ? "" : "s"}` : ""), staleNote(w), el("div", { class: "stack" }, w && w.facts ? tiles([
        ["Websites", rows.length ? `${up} of ${rows.length} up` : "None", rows.length ? "เว็บที่ตอบปกติ ถ้าตัวไหนล่มจะเป็นสีแดง" : "ยังไม่เจอเว็บบนเครื่องนี้", up < rows.length ? "bad" : ""],
        ["Nginx", word(f.nginx), NG[f.nginx] || "", f.nginx === "stopped" ? "bad" : ""],
        ["Cloudflare Tunnel", word(f.tunnel), TU[f.tunnel] || "", f.tunnel === "not connected" ? "bad" : ""],
        ["Tailscale", word(f.tailscale), f.tailscale === "online" ? (f.tailscale_name || "ออนไลน์อยู่") : f.tailscale === "offline" ? "ติดตั้งแล้วแต่ไม่ได้เชื่อมต่อ" : "ไม่ได้ติดตั้ง", f.tailscale === "offline" ? "warn" : ""]]) : "",
        section("Running websites", w && w.generated, table("websites", w && w.table, { state: 1, pick: 7, site: 0, empty: "No websites found. Websites added in the menu, nginx on this server, nginx or cloudflared in Docker and ports shared through Tailscale show here." })),
        section("Setup", [c && c.generated, SLOW], segmented("ws-setup", [
          { key: "nginx", label: "Nginx", render: () => it("sites", { pick: 1, site: 0, empty: "No Nginx websites." }) },
          { key: "cloudflare", label: "Cloudflare", render: () => it("tunnel", { pick: 2, site: 0, empty: "No Cloudflare Tunnel routes." }) },
          { key: "tailscale", label: "Tailscale", render: () => el("div", { class: "stack" }, it("ts_serve", { pick: -1, empty: "This server shares nothing through Tailscale." }),
            it("tailscale", { pick: -1, empty: "Tailscale is not set up." })) }])))];
  },

  async config() {
    const c = await load("config"); const t = tablesOf(c); const g = [c && c.generated, SLOW];
    const ufw = c && c.facts ? c.facts.ufw : "";
    const it = (key, lbl, opts) => ({ key, label: lbl, render: () => table("cfg-" + key, t[key], opts) });
    return [head("Config", "Read only. Change these in the server-manager menu."), staleNote(c, SLOW), el("div", { class: "stack" },
      section("Scheduled jobs", g, segmented("cfg-jobs", [
        it("jobs", "server-manager jobs", { state: 5, pick: 3, empty: "No server-manager jobs. Add them under Cron jobs in the menu." }),
        it("cron_other", "Other cron", { pick: 0, mono: [1, 3], empty: "No other cron entries." }),
        it("timers", "Timers", { pick: -1, empty: "No systemd timers." })])),
      section(ufw ? `Firewall, ${ufw}` : "Firewall", g, table("cfg-ufw", t.ufw, { pick: 2, mono: [1, 3],
        empty: ufw === "active" ? "The firewall is on but has no rules." : "The firewall (ufw) is off: every open port can be reached." })),
      section("Access", g, segmented("cfg-access", [
        it("ssh", "SSH", { pick: -1, mono: [1], empty: "SSH settings could not be read." }),
        it("jails", "fail2ban", { pick: -1, empty: "fail2ban is not installed." }),
        it("users", "Users", { pick: -1 })])),
      section("Databases", g, table("cfg-db", t.databases, { pick: -1, empty: "No PostgreSQL databases." })),
      section("Docker", g, segmented("cfg-docker", [
        it("images", "Images", { pick: 0, empty: "No images, or Docker is not installed." }),
        it("volumes", "Volumes", { pick: -1, empty: "No volumes." }),
        it("networks", "Networks", { pick: 2, empty: "No networks, or Docker is not installed." })])))];
  },

  async system() {
    const [m, top, sy] = await Promise.all([load("maintenance"), load("top"), load("system")]);
    const disks = sy && sy.disks ? { columns: ["MOUNT", "SIZE", "USED", "SPACE", "INODES"],
      rows: sy.disks.map((x) => [x.mount, human(x.size), human(x.used), x.pct + "%", x.inodes_pct === null || x.inodes_pct === undefined ? "-" : x.inodes_pct + "%"]) } : null;
    const t = Object.assign({}, tablesOf(m), { top: top && top.table });
    const f = (m && m.facts) || {};
    const it = (key, lbl, opts) => ({ key, label: lbl, render: () => table("sys-" + key, t[key], opts) });
    return [head("System", f.os || ""), staleNote(m, SLOW),
      tiles([
        ["Security updates", f.updates_security, "อัปเดตความปลอดภัยที่ยังไม่ได้ติดตั้ง", Number(f.updates_security) > 0 ? "warn" : ""],
        ["All updates", f.updates_total, "อัปเดตทั้งหมดที่รอติดตั้ง"],
        ["Automatic updates", f.auto_updates, "ติดตั้งอัปเดตความปลอดภัยให้เองทุกวัน", f.auto_updates === "on" ? "" : "warn"],
        ["Failed services", f.failed_units, "service ที่หยุดทำงานผิดปกติ ควรเป็น 0", Number(f.failed_units) > 0 ? "bad" : ""]]),
      el("div", { class: "stack" },
        section("Disks", sy && sy.generated, table("sys-disks", disks, { pick: -1 })),
        section("Processes", top && top.generated, table("sys-top", t.top, { pick: -1 })),
        section("Maintenance", [m && m.generated, SLOW], segmented("system", [
          it("updates", "Updates"), it("failed", "Failed services"),
          it("certificates", "Certificates"), it("boots", "Reboots"), it("packages", "Installed", { pick: 1 })])))];
  },

  async backups() {
    const b = await load("backups"); const g = [b && b.generated, SLOW];
    const cats = (b && b.categories) || []; const st = (b && b.store) || {};
    return [head("Backups", st.dir || ""), staleNote(b, SLOW), el("div", { class: "stack" },
      section("Categories", g, cats.length ? tiles(cats.map((c) => [c.name, c.last === null ? "None" : ago(c.last), bkWhen(c.schedule), bkLevel(c)]))
        : el("p", { class: "empty", text: "Not collected yet. It appears within 5 minutes after the dashboard starts." })),
      section("Recent backups", g, table("bk-history", b && b.history, { state: 3, pick: -1, empty: "No backups yet. Make one under Backups in the server-manager menu." })),
      section("Storage", g, b && b.store ? tiles([
        ["Space used", human(st.used), "พื้นที่ที่ backup ใช้บนดิสก์ของเครื่องนี้"],
        ["Kept for", `${st.keep_days} days`, "backup ที่เก่ากว่านี้จะถูกลบ แต่อันล่าสุดของแต่ละหมวดจะเก็บไว้เสมอ"],
        ["Google Drive", st.gdrive ? "On" : "Off", st.gdrive ? `ส่งสำเนาไปที่ ${st.gdrive} ทุกครั้ง ถ้าส่งไม่สำเร็จจะขึ้นว่า failed` : "เก็บแค่ในเครื่องนี้ ถ้าดิสก์เสีย backup จะหายไปด้วย", st.gdrive ? "" : "warn"]]) : ""))];
  },

  async sessions() {
    let s; try { s = await api("/api/sessions"); } catch { s = null; }
    const act = s ? { columns: ["USER", "FROM", "VIA", "SINCE", "LAST SEEN", "BROWSER", "REMEMBERED"],
      rows: s.active.map((x) => [x.user, x.ip, x.via, clock(x.created), ago(x.seen), browser(x.agent || ""), x.remember ? "30 days" : "no"]) } : null;
    const names = { login: "signed in", logout: "signed out", login_failed: "wrong password", blocked: "blocked: too many tries", expired: "session expired",
      password_changed: "password changed", password_wrong: "wrong current password", ended_session: "ended a session" };
    const hist = s ? { columns: ["TIME", "EVENT", "USER", "FROM", "VIA"], rows: s.history.map((x) => [clock(x.time), names[x.event] || x.event, x.user, x.ip, x.via]) } : null;
    return [head("Sign-ins", "Add or remove accounts in the server-manager menu."), el("div", { class: "stack" },
      section("Signed in now", s && s.now, table("sess", act, { pick: 0 })),
      section("Sign-in history", s && s.now, table("hist", hist, { pick: 1, state: 1 })))];
  },

  async more() {
    return [head("More"), el("nav", { class: "more-list card", "aria-label": "More pages" }, MORE.map(([key, name]) =>
      el("a", { href: "#" + key }, icon(key), el("span", { class: "more-name", text: name }), th(TH_PAGE[key]))))];
  },

  async account() {
    let a; try { a = await api("/api/account"); } catch { a = null; }
    const msg = el("p", { id: "pw-msg", class: "form-msg", role: "status" });
    const end = async (body) => { try { await api("/api/sessions/end", { method: "POST", body: JSON.stringify(body) }); } catch { /* shown by the next render */ } render(false); };
    const devices = a ? el("ul", { class: "list" }, a.sessions.map((x) => el("li", { class: "cell nodot device" },
      el("div", { class: "cell-main", text: browser(x.agent || "") + (x.current ? " (this device)" : "") }),
      el("div", { class: "cell-sub", text: `From ${x.ip} via ${x.via}, since ${clock(x.created)}, last seen ${ago(x.seen)}${x.remember ? ", remembered for 30 days" : ""}` }),
      x.current ? "" : el("button", { class: "button", type: "button", text: "Sign out", onclick: () => end({ id: x.id }) })))) : el("p", { class: "empty", text: "Could not load your sessions." });
    const field = (id, text, auto) => el("div", { class: "field" }, el("label", { for: id, text }), el("input", { id, type: "password", autocomplete: auto, required: true }));
    const form = el("form", { id: "pw-form", class: "form" },
      field("cur", "Current password", "current-password"), field("new", "New password", "new-password"), field("new2", "New password again", "new-password"),
      msg, el("button", { class: "primary", type: "submit", text: "Change password" }));
    form.addEventListener("submit", async (ev) => {
      ev.preventDefault();
      const cur = $("#cur").value, nw = $("#new").value;
      msg.className = "form-msg bad";
      if (nw.length < 12) { msg.textContent = "The new password needs at least 12 characters."; return; }
      if (nw !== $("#new2").value) { msg.textContent = "The two new passwords are not the same."; return; }
      try {
        const r = await api("/api/password", { method: "POST", body: JSON.stringify({ current: cur, new: nw }) });
        form.reset(); msg.className = "form-msg ok";
        msg.textContent = r.ended ? `Password changed. ${r.ended} other device${r.ended > 1 ? "s were" : " was"} signed out.` : "Password changed.";
      } catch (e) { if (e.message !== "signed out") msg.textContent = e.message; }
    });
    const others = a ? a.sessions.filter((x) => !x.current).length : 0;
    return [head("Account", a ? "Signed in as " + a.user : ""), el("div", { class: "grid-auto" },
      section("Your devices", undefined, devices, others > 1 ? el("div", { class: "more" }, el("button", { class: "button", type: "button", text: "Sign out everywhere else", onclick: () => end({ others: true }) })) : ""),
      section("Change password", undefined, form))];
  },
};

// --- frame ---------------------------------------------------------------
async function render(first) {
  const main = $("#main");
  const y = window.scrollY;
  try {
    const nodes = await pages[state.page]();
    // Replacing an open menu would close it under the reader's finger: wait for the next round
    if (!first && document.activeElement && document.activeElement.tagName === "SELECT" && main.contains(document.activeElement)) return;
    // The new page replaces the old one; the reader keeps their place: the search box
    // they type in (with the caret), the scroll position, tabs and filters (in state)
    const active = document.activeElement;
    const typing = active && active.matches && active.matches("input[data-table]") && main.contains(active)
      ? { id: active.dataset.table, start: active.selectionStart, end: active.selectionEnd } : null;
    main.replaceChildren(...nodes.filter(Boolean));
    if (typing) {
      const again = main.querySelector(`input[data-table="${CSS.escape(typing.id)}"]`);
      if (again) { again.focus({ preventScroll: true }); try { again.setSelectionRange(typing.start, typing.end); } catch { /* not a text field */ } }
    }
    if (!first) window.scrollTo(0, y);
  } catch (e) {
    if (e.message !== "signed out") main.replaceChildren(el("p", { class: "stale-note", text: "The dashboard could not load: " + e.message }));
  }
  const s = state.data.system;
  if (s && !s.missing) {
    $("#host").textContent = s.host;
    document.title = s.host + " dashboard";
    $("#fresh").replaceWith(Object.assign(fresh(s.generated), { id: "fresh" }));
  }
}
// Pages with a form or no live data are not redrawn every 5 seconds (it would clear what is typed)
const NO_POLL = new Set(["more", "account"]);
for (const a of document.querySelectorAll(".nav a")) a.prepend(icon(a.dataset.page));
function markNav() {
  // On phones the pages behind "More" light up the More tab
  const cur = phone.matches && MORE.some(([k]) => k === state.page) ? "more" : state.page;
  for (const a of document.querySelectorAll(".nav a")) {
    if (a.dataset.page === cur) a.setAttribute("aria-current", "page"); else a.removeAttribute("aria-current");
  }
}
function go() {
  const p = (location.hash || "#overview").slice(1);
  state.page = pages[p] ? p : "overview";
  markNav();
  render(true);
  $("#main").focus({ preventScroll: true });
  schedule();
}
function schedule() {
  clearInterval(state.timer);
  // Every page refreshes every 5 seconds, but not while the tab is hidden
  state.timer = setInterval(() => { if (!document.hidden && !$("#app").hidden && !NO_POLL.has(state.page)) render(false); }, 5000);
}

function showLogin(msg) {
  clearInterval(state.timer);
  $("#app").hidden = true;
  $("#login").hidden = false;
  $("#login-error").textContent = msg || "";
  setTimeout(() => $("#u").focus(), 0);
}
function showApp() {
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
      body: JSON.stringify({ username: $("#u").value.trim(), password: $("#p").value, remember: $("#remember").checked }) });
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
document.addEventListener("visibilitychange", () => { if (!document.hidden && !$("#app").hidden && !NO_POLL.has(state.page)) render(false); });
phone.addEventListener("change", () => { markNav(); if (!$("#app").hidden && !NO_POLL.has(state.page)) render(false); });

(async () => {
  try { const me = await api("/api/me"); state.user = me.user; showApp(); }
  catch { /* showLogin was called */ }
})();
