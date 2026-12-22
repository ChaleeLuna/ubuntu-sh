// UI checks of the web dashboard in headless Chrome, through the DevTools protocol.
//   node tests/webui-ui.mjs OUTDIR [URL]
// Needs the dashboard at URL (default http://localhost:18765/, for example an SSH tunnel)
// with the account admin / Correct-horse-battery-9 and at least two containers.
// Prints one "ok"/"FAIL" line per check, saves screenshots to OUTDIR, exits 1 on any FAIL.
import { spawn } from "node:child_process";
import { mkdtempSync, writeFileSync } from "node:fs";

const OUT = process.argv[2] || ".";
const URL = process.argv[3] || "http://localhost:18765/";
const CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const PORT = 9300 + Math.floor(Math.random() * 500);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
let failed = 0;
const check = (name, ok, info = "") => { if (!ok) failed++; console.log(`${ok ? "ok  " : "FAIL"} ${name}${info ? "  (" + info + ")" : ""}`); };

const chrome = spawn(CHROME, ["--headless=new", `--remote-debugging-port=${PORT}`, `--user-data-dir=${mkdtempSync("/tmp/chr-")}`,
  "--no-first-run", "--hide-scrollbars", "about:blank"], { stdio: "ignore" });
let ws, opened;
for (let i = 0; i < 60 && !ws; i++) {
  try {
    const t = (await (await fetch(`http://127.0.0.1:${PORT}/json/list`)).json()).find((x) => x.type === "page");
    if (t) { ws = new WebSocket(t.webSocketDebuggerUrl); opened = new Promise((r) => ws.addEventListener("open", r, { once: true })); }
  } catch {}
  if (!ws) await sleep(250);
}
await opened;
let seq = 0; const pending = {}; const errors = []; const requests = []; let fakeStale = false; let fakeLink = false;
ws.addEventListener("message", async (e) => {
  const m = JSON.parse(e.data);
  if (m.id && pending[m.id]) { pending[m.id](m); delete pending[m.id]; return; }
  if (m.method === "Runtime.exceptionThrown") errors.push(m.params.exceptionDetails.text + " " + (m.params.exceptionDetails.exception?.description || ""));
  if (m.method === "Log.entryAdded" && /Content Security Policy|Refused/.test(m.params.entry.text)) errors.push(m.params.entry.text);
  if (m.method === "Runtime.consoleAPICalled" && m.params.type === "error") errors.push(m.params.args.map((a) => a.value || a.description).join(" "));
  if (m.method === "Network.requestWillBeSent") requests.push({ url: m.params.request.url, t: Date.now() });
  if (m.method === "Fetch.requestPaused") {
    const id = m.params.requestId;
    if (fakeStale && m.params.request.url.includes("/api/data/system")) {
      const r = await fetch(m.params.request.url.replace(/^http:\/\/localhost/, "http://127.0.0.1"), { headers: { Cookie: cookieHeader } });
      const j = await r.json(); j.generated -= 600;
      send("Fetch.fulfillRequest", { requestId: id, responseCode: 200, responseHeaders: [{ name: "Content-Type", value: "application/json" }], body: Buffer.from(JSON.stringify(j)).toString("base64") });
    } else if (fakeLink && m.params.request.url.includes("/api/data/websites")) {
      // a port shared through Tailscale, named by its full address
      const r = await fetch(m.params.request.url.replace(/^http:\/\/localhost/, "http://127.0.0.1"), { headers: { Cookie: cookieHeader } });
      const j = await r.json(); j.table.rows.push(["http://srv.tail1.ts.net:3000", "200", "5ms", "-", "-", "-", "-", "Tailscale"]);
      send("Fetch.fulfillRequest", { requestId: id, responseCode: 200, responseHeaders: [{ name: "Content-Type", value: "application/json" }], body: Buffer.from(JSON.stringify(j)).toString("base64") });
    } else if (fakeLink && m.params.request.url.includes("/api/data/docker")) {
      // two links on the first container, a value that must never become a link on the second
      const r = await fetch(m.params.request.url.replace(/^http:\/\/localhost/, "http://127.0.0.1"), { headers: { Cookie: cookieHeader } });
      const j = await r.json(); const li = j.table.columns.indexOf("LINK");
      if (li >= 0) { j.table.rows[0][li] = "https://a.example.com https://b.example.com"; j.table.rows[1][li] = "javascript:alert(1)"; }
      send("Fetch.fulfillRequest", { requestId: id, responseCode: 200, responseHeaders: [{ name: "Content-Type", value: "application/json" }], body: Buffer.from(JSON.stringify(j)).toString("base64") });
    } else send("Fetch.continueRequest", { requestId: id });
  }
});
const send = (method, params = {}) => new Promise((r) => { const i = ++seq; pending[i] = r; ws.send(JSON.stringify({ id: i, method, params })); });
const ev = async (expr) => (await send("Runtime.evaluate", { expression: expr, awaitPromise: true, returnByValue: true })).result?.result?.value;
const shot = async (name) => { const r = await send("Page.captureScreenshot", { format: "png" }); writeFileSync(`${OUT}/${name}.png`, Buffer.from(r.result.data, "base64")); };
const go = async (page) => { await ev(`location.hash = '#${page}'; 1`); await sleep(1800); };
let cookieHeader = "";

await send("Page.enable"); await send("Runtime.enable"); await send("Log.enable"); await send("Network.enable");
await send("Fetch.enable", { patterns: [{ urlPattern: "*/api/data/system*" }, { urlPattern: "*/api/data/docker*" }, { urlPattern: "*/api/data/websites*" }] });

const pages = ["overview", "containers", "security", "logs", "network", "websites", "system", "backups", "sessions"];
for (const [tag, w, h, scale, mobile] of [["desk", 1366, 900, 1, false], ["phone", 390, 844, 2, true]]) {
  await send("Emulation.setDeviceMetricsOverride", { width: w, height: h, deviceScaleFactor: scale, mobile });
  await send("Network.clearBrowserCookies");
  await send("Page.navigate", { url: URL }); await sleep(1500);
  await shot(`${tag}-login`);
  await ev(`document.querySelector('#u').value='admin'; document.querySelector('#p').value='Correct-horse-battery-9'; document.querySelector('#login-form').requestSubmit(); 1`);
  await sleep(2500);
  const c = (await send("Network.getCookies", { urls: [URL] })).result.cookies.find((x) => x.name === "sm_session");
  cookieHeader = c ? `sm_session=${c.value}` : "";
  check(`${tag}: signed in`, !!c);

  await go("overview");
  check(`${tag}: rings`, (await ev(`document.querySelectorAll('.ring').length`)) === 4);
  const sideways = [];
  for (const p of pages) {
    await go(p); await shot(`${tag}-${p}`);
    if (tag === "phone" && (await ev(`document.documentElement.scrollWidth`)) > 390) sideways.push(p);
    const bad = await ev(`[...document.querySelectorAll('.fresh')].map(e => e.textContent.trim()).filter(t => !/^(updated \\d+ (s|min) ago|just now)$/.test(t))`);
    if (bad && bad.length) check(`${tag}: freshness labels on ${p}`, false, bad.join(" | "));
  }
  if (tag === "phone") {
    check("no sideways scroll at 390", sideways.length === 0, sideways.join(","));
    const nav = await ev(`(() => { const n = document.querySelector('.nav'); const r = n.getBoundingClientRect(); return { pos: getComputedStyle(n).position, l: r.left, r: innerWidth - r.right, b: innerHeight - r.bottom }; })()`);
    check("tab bar floats", nav.pos === "fixed" && nav.l >= 8 && nav.r >= 8 && nav.b >= 8, JSON.stringify(nav));
  } else {
    check("freshness labels", (await ev(`document.querySelectorAll('.fresh').length`)) > 0);
  }
}

// Behaviour checks, at phone size. The Docker log always has many rows, so it has a search box
const dockerLogs = async () => { await go("logs"); await ev(`(() => { const b = document.querySelector('.segmented button[data-key="docker"]'); b && b.click(); return 1; })()`); await sleep(500); };
await dockerLogs();
await ev(`(() => { const i = document.querySelector('input[type=search]'); i.focus(); i.value = 'kernel'; i.dispatchEvent(new Event('input')); return 1; })()`);
const before = requests.filter((r) => r.url.includes("/api/data/logs")).length;
await sleep(6000);
const kept = await ev(`(() => { const a = document.activeElement; return { search: a && a.type === 'search', value: a && a.value }; })()`);
check("refresh keeps filter", kept.search && kept.value === "kernel" && requests.filter((r) => r.url.includes("/api/data/logs")).length > before, JSON.stringify(kept));

// A refresh must not close a value filter the reader has open
// Which tables have a value menu depends on the data, so look through the tabs for one
let hasSelect = false;
for (const p of ["logs", "security", "system"]) {
  await go(p);
  hasSelect = await ev(`(async () => { for (const b of [null, ...document.querySelectorAll('.segmented button')]) { if (b) { b.click(); await new Promise(r => setTimeout(r, 200)); }
    const s = document.querySelector('.tools select'); if (s) { s.focus(); window.__sel = s; return true; } } return false; })()`);
  if (hasSelect) break;
}
await sleep(6000);
check("refresh keeps an open filter menu", hasSelect && (await ev(`document.activeElement === window.__sel`)) === true, hasSelect ? "" : "no filter menu on the page");
// The system page is long (40 processes), so it can be scrolled for real
await go("system");
await ev(`(() => { const b = document.querySelectorAll('.segmented button')[1]; b && b.click(); document.activeElement && document.activeElement.blur(); window.scrollTo(0, 400); return 1; })()`);
await sleep(6000);
const tab = await ev(`({ sel: document.querySelectorAll('.segmented button')[1]?.getAttribute('aria-selected'), y: scrollY, max: document.documentElement.scrollHeight - innerHeight })`);
check("refresh keeps tab and scroll", tab.sel === "true" && tab.max >= 400 && tab.y >= 380, JSON.stringify(tab));

await go("network");
const t0 = Date.now(); await sleep(11000);
// One poll fetches several files; count one file, so each poll counts once
check("poll every 5 s on every page", requests.filter((r) => r.url.includes("/api/data/ports") && r.t >= t0).length >= 2);

fakeStale = true; await go("overview"); await sleep(6000);
check("stale section", (await ev(`!!document.querySelector('.stale-note')`)) === true);
fakeStale = false;

await send("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: "dark" }] });
await send("Emulation.setDeviceMetricsOverride", { width: 1366, height: 900, deviceScaleFactor: 1, mobile: false });
await go("overview"); await shot("desk-dark");
await send("Emulation.setDeviceMetricsOverride", { width: 390, height: 844, deviceScaleFactor: 2, mobile: true });
await go("overview"); await shot("phone-dark");

// --- dashboard 2 -----------------------------------------------------------------
await send("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: "light" }] });
await send("Emulation.setDeviceMetricsOverride", { width: 390, height: 844, deviceScaleFactor: 2, mobile: true });
await go("overview");
const tabs = await ev(`[...document.querySelectorAll('.nav a')].filter(a => a.getClientRects().length > 0).map(a => a.dataset.page)`);
check("four tabs", JSON.stringify(tabs) === JSON.stringify(["overview", "containers", "security", "more"]), JSON.stringify(tabs));
await go("more"); await shot("phone-more");
const moreLinks = await ev(`[...document.querySelectorAll('.more-list a')].map(a => !!(a.querySelector('.th[lang=th]') && a.querySelector('.th').textContent.trim()))`);
check("more page", moreLinks && moreLinks.length === 8 && moreLinks.every(Boolean), JSON.stringify(moreLinks));
const allPages = [...pages, "more", "account"];
const noThai = [];
for (const p of allPages) {
  await go(p);
  const m = await ev(`[...document.querySelectorAll('#main h1, #main .card-head h2')].filter(h => { const n = h.parentElement.querySelector('.th[lang=th]'); return !n || !n.textContent.trim(); }).map(h => h.textContent)`);
  if (m.length) noThai.push(p + ": " + m.join(", "));
}
check("thai lines", noThai.length === 0, noThai.join(" | "));
await send("Emulation.setDeviceMetricsOverride", { width: 1366, height: 900, deviceScaleFactor: 1, mobile: false });
await go("overview");
const tiles = await ev(`(() => { const t = [...document.querySelectorAll('.tile')]; const rows = {}; for (const x of t) (rows[x.offsetTop] ||= []).push(x.offsetHeight);
  return { n: t.length, even: Object.values(rows).every(h => Math.max(...h) - Math.min(...h) <= 1) }; })()`);
let pills = 0;
for (const p of allPages) { await go(p); pills += await ev(`document.querySelectorAll('.pill, .pills').length`); }
check("tiles", tiles.n >= 10 && tiles.even && pills === 0, JSON.stringify({ ...tiles, pills }));
await send("Emulation.setDeviceMetricsOverride", { width: 360, height: 780, deviceScaleFactor: 2, mobile: true });
const wide = [];
for (const p of allPages) { await go(p); if (await ev(`document.documentElement.scrollWidth > document.documentElement.clientWidth`)) wide.push(p); }
check("no sideways scroll", wide.length === 0, wide.join(","));
await send("Emulation.setDeviceMetricsOverride", { width: 1440, height: 900, deviceScaleFactor: 1, mobile: false });
await go("overview"); await shot("desk-1440");
const fit = await ev(`({ w: document.querySelector('.main').getBoundingClientRect().width, f: getComputedStyle(document.documentElement).fontSize, nav: document.querySelector('.nav').getBoundingClientRect().right })`);
// At 1440 the main column fills what the sidebar leaves; at 1920 it is not held to the old 1240 px
await send("Emulation.setDeviceMetricsOverride", { width: 1920, height: 1080, deviceScaleFactor: 1, mobile: false });
await go("overview"); await shot("desk-1920");
const w1920 = await ev(`document.querySelector('.main').getBoundingClientRect().width`);
check("desktop fit", fit.f === "14px" && fit.w >= 1440 - fit.nav - 2 && w1920 > 1240, JSON.stringify({ ...fit, w1920 }));
// Account page: change the password and back; a short one is refused
const pw = async (cur, nw) => { await ev(`(() => { document.querySelector('#cur').value = ${JSON.stringify(cur)}; document.querySelector('#new').value = ${JSON.stringify(nw)};
  document.querySelector('#new2').value = ${JSON.stringify(nw)}; document.querySelector('#pw-form').requestSubmit(); return 1; })()`); await sleep(2500); return ev(`document.querySelector('#pw-msg').textContent`); };
await go("account"); await shot("desk-account");
const m1 = await pw("Correct-horse-battery-9", "Temporary-pass-word-7");
const m2 = await pw("Temporary-pass-word-7", "Correct-horse-battery-9");
const m3 = await pw("Correct-horse-battery-9", "short");
check("account", /Password changed/.test(m1) && /Password changed/.test(m2) && /at least 12/.test(m3), [m1, m2, m3].join(" | "));
// Remember me: the cookie lives 30 days
await send("Network.clearBrowserCookies");
await send("Page.navigate", { url: URL }); await sleep(1500);
await ev(`document.querySelector('#u').value='admin'; document.querySelector('#p').value='Correct-horse-battery-9'; document.querySelector('#remember').checked = true; document.querySelector('#login-form').requestSubmit(); 1`);
await sleep(2500);
const rc = (await send("Network.getCookies", { urls: [URL] })).result.cookies.find((x) => x.name === "sm_session");
check("remember me", !!rc && rc.expires - Date.now() / 1000 >= 29 * 86400, rc ? String(Math.round((rc.expires - Date.now() / 1000) / 86400)) + " days" : "no cookie");

// --- events and config ----------------------------------------------------------------
await send("Emulation.setDeviceMetricsOverride", { width: 1366, height: 900, deviceScaleFactor: 1, mobile: false });
await go("config"); await sleep(8000); await shot("desk-config");
const cfg = await ev(`(() => { const c = [...document.querySelectorAll('#main .card')]; return { page: location.hash, n: c.length,
  thai: c.every(x => { const t = x.querySelector('.card-head .th[lang=th]'); return t && t.textContent.trim(); }), missing: /Not collected/.test(document.querySelector('#main').textContent) }; })()`);
check("config page", cfg.page === "#config" && cfg.n === 5 && cfg.thai && !cfg.missing, JSON.stringify(cfg));
await go("backups"); await sleep(1500); await shot("desk-backups");
const bk = await ev(`(() => { const c = [...document.querySelectorAll('#main .card-head h2')].map(h => h.textContent);
  const cat = [...document.querySelectorAll('#main .card')].find(x => x.querySelector('h2')?.textContent === 'Categories');
  return { cards: c, cats: cat ? [...cat.querySelectorAll('.tile-label')].map(t => t.textContent) : [], missing: /Not collected|No data yet/.test(document.querySelector('#main').textContent) }; })()`);
check("backups page", JSON.stringify(bk.cards) === '["Categories","Recent backups","Storage"]' && bk.cats.slice(0, 3).join() === "Docker,Websites,Server settings" && !bk.missing, JSON.stringify(bk));
await go("system");
const sysBk = await ev(`!!document.querySelector('.segmented button[data-key="backups"]')`);
check("backups left the system page", !sysBk);
await go("overview");
const bkTile = await ev(`(() => { const t = [...document.querySelectorAll('.tile')].find(x => x.querySelector('.tile-label')?.textContent === 'Backups');
  return t ? { tag: t.tagName, href: t.getAttribute('href'), hint: t.querySelector('.tile-hint')?.textContent } : null; })()`);
check("overview backup tile", bkTile && bkTile.tag === "A" && bkTile.href === "#backups" && bkTile.hint, JSON.stringify(bkTile));
await go("websites"); await sleep(1500); await shot("desk-websites");
const wsPage = await ev(`(() => { const m = document.querySelector('#main');
  return { tiles: [...m.querySelectorAll('.tiles .tile-label')].map(t => t.textContent), cards: [...m.querySelectorAll('.card-head h2')].map(h => h.textContent),
    tabs: [...m.querySelectorAll('.segmented button')].map(b => b.textContent), via: [...m.querySelectorAll('th')].some(t => t.textContent === 'Via'),
    links: [...m.querySelectorAll('td a[href^="https://"]')].length, missing: /Not collected|No data yet/.test(m.textContent) }; })()`);
check("websites page", wsPage.tiles.join() === "Websites,Nginx,Cloudflare Tunnel,Tailscale" && JSON.stringify(wsPage.cards) === '["Running websites","Setup"]'
  && wsPage.tabs.join() === "Nginx,Cloudflare,Tailscale" && wsPage.via && wsPage.links > 0 && !wsPage.missing, JSON.stringify(wsPage));
await go("network");
const netWs = await ev(`[...document.querySelectorAll('#main .card-head h2')].some(h => h.textContent === 'Websites')`);
check("websites left the network page", !netWs);
await go("network"); await shot("desk-network");
const speed = await ev(`(() => { const h = [...document.querySelectorAll('.card-head h2')].find(x => x.textContent === 'Internet speed'); const c = h && h.closest('.card'); return c ? c.querySelectorAll('.tile').length : -1; })()`);
check("speed card", speed === 3, String(speed));
await ev(`[...document.querySelectorAll('.card-head h2')].find(x => x.textContent === 'Internet speed')?.closest('.card').scrollIntoView(); 1`); await sleep(300); await shot("desk-speed");
const noIcon = [];
for (const p of ["overview", "containers", "security", "logs", "network", "websites", "system", "backups", "sessions", "config", "account"]) {
  await go(p);
  const m = await ev(`[...document.querySelectorAll('.nav a, .card-head, .tile')].filter(x => !x.querySelector('svg')).map(x => x.textContent.trim().slice(0, 30))`);
  if (m.length) noIcon.push(p + ": " + m.join(", "));
}
await send("Emulation.setDeviceMetricsOverride", { width: 390, height: 844, deviceScaleFactor: 2, mobile: true });
await go("more"); await shot("phone-more-icons");
const moreNo = await ev(`[...document.querySelectorAll('.more-list a')].filter(x => !x.querySelector('svg')).length`);
if (moreNo) noIcon.push(`more: ${moreNo} links`);
check("icons", noIcon.length === 0, noIcon.join(" | "));
await go("config"); await shot("phone-config");
await go("network"); await shot("phone-network");
const font = await ev(`(async () => { await document.fonts.ready; await document.fonts.load('16px "Noto Sans Thai Local"', 'ทดสอบ');
  const r = await fetch('/font/NotoSansThai.woff2'); return { check: document.fonts.check('16px "Noto Sans Thai Local"', 'ทดสอบ'), status: r.status, type: r.headers.get('content-type'),
  used: getComputedStyle(document.body).fontFamily.startsWith('"Noto Sans Thai Local"') }; })()`);
check("font loaded", font.check && font.status === 200 && font.type === "font/woff2" && font.used, JSON.stringify(font));
const icon = await ev(`(async () => { const out = {}; for (const [rel, type] of [["icon", "image/svg+xml"], ["apple-touch-icon", "image/png"], ["manifest", "application/manifest+json"]]) {
    const l = document.querySelector('link[rel="' + rel + '"]'); if (!l) { out[rel] = "missing"; continue; }
    const r = await fetch(l.href); out[rel] = r.status === 200 && (r.headers.get('content-type') || '').startsWith(type) ? "ok" : r.status + " " + r.headers.get('content-type');
    if (rel === "manifest" && r.status === 200) { const m = await r.json(); out.standalone = m.display === "standalone";
      out.icons = (await Promise.all((m.icons || []).map(async (i) => (await fetch(new URL(i.src, l.href))).status))).join(","); } }
  return out; })()`);
check("app icon", icon.icon === "ok" && icon["apple-touch-icon"] === "ok" && icon.manifest === "ok" && icon.standalone && /^200(,200)+$/.test(icon.icons || ""), JSON.stringify(icon));

fakeLink = true;
const links = {};
for (const [tag, w, h, scale, mobile] of [["desk", 1366, 900, 1, false], ["phone", 390, 844, 2, true]]) {
  await send("Emulation.setDeviceMetricsOverride", { width: w, height: h, deviceScaleFactor: scale, mobile });
  await go("overview"); await go("containers"); await sleep(1500); await shot(`${tag}-links`);
  links[tag] = await ev(`(() => { const a = [...document.querySelectorAll('#main .card a[href]')];
    return { hrefs: a.map(x => x.getAttribute('href')), blank: a.every(x => x.target === '_blank' && /noopener/.test(x.rel)),
      js: /javascript:alert/.test(document.querySelector('#main').textContent) }; })()`);
}
for (const [tag, w, h, scale, mobile] of [["desk", 1366, 900, 1, false], ["phone", 390, 844, 2, true]]) {
  await send("Emulation.setDeviceMetricsOverride", { width: w, height: h, deviceScaleFactor: scale, mobile });
  await go("websites"); await sleep(1500); await shot(`${tag}-ts-link`);
  links["ts-" + tag] = await ev(`!!document.querySelector('#main a[href="http://srv.tail1.ts.net:3000"][target="_blank"]')`);
}
fakeLink = false;
for (const tag of ["desk", "phone"]) check(`tailscale link ${tag}`, links["ts-" + tag] === true);
for (const tag of ["desk", "phone"]) check(`container links ${tag}`, JSON.stringify(links[tag].hrefs) === '["https://a.example.com","https://b.example.com"]' && links[tag].blank && links[tag].js, JSON.stringify(links[tag]));

check("no CSP or JS errors", errors.length === 0, errors.slice(0, 3).join(" | "));
chrome.kill();
process.exit(failed ? 1 : 0);
