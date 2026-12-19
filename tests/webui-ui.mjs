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
let seq = 0; const pending = {}; const errors = []; const requests = []; let fakeStale = false;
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
    } else send("Fetch.continueRequest", { requestId: id });
  }
});
const send = (method, params = {}) => new Promise((r) => { const i = ++seq; pending[i] = r; ws.send(JSON.stringify({ id: i, method, params })); });
const ev = async (expr) => (await send("Runtime.evaluate", { expression: expr, awaitPromise: true, returnByValue: true })).result?.result?.value;
const shot = async (name) => { const r = await send("Page.captureScreenshot", { format: "png" }); writeFileSync(`${OUT}/${name}.png`, Buffer.from(r.result.data, "base64")); };
const go = async (page) => { await ev(`location.hash = '#${page}'; 1`); await sleep(1800); };
let cookieHeader = "";

await send("Page.enable"); await send("Runtime.enable"); await send("Log.enable"); await send("Network.enable");
await send("Fetch.enable", { patterns: [{ urlPattern: "*/api/data/system*" }] });

const pages = ["overview", "containers", "security", "logs", "network", "system", "sessions"];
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

check("no CSP or JS errors", errors.length === 0, errors.slice(0, 3).join(" | "));
chrome.kill();
process.exit(failed ? 1 : 0);
