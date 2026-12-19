import { spawn } from "node:child_process";
import { writeFileSync, mkdtempSync } from "node:fs";
const chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const dir = mkdtempSync("/tmp/chr-");
const p = spawn(chrome, ["--headless=new", "--remote-debugging-port=9333", `--user-data-dir=${dir}`, "--no-first-run", "--hide-scrollbars", "about:blank"], { stdio: "ignore" });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
let ws;
for (let i = 0; i < 40; i++) { try { const l = await (await fetch("http://127.0.0.1:9333/json/list")).json(); const t = l.find((x) => x.type === "page"); if (t) { ws = new WebSocket(t.webSocketDebuggerUrl); break; } } catch {} await sleep(250); }
await new Promise((r) => ws.addEventListener("open", r));
let id = 0; const pend = {};
ws.addEventListener("message", (e) => { const m = JSON.parse(e.data); if (m.id && pend[m.id]) { pend[m.id](m); delete pend[m.id]; } });
const send = (method, params = {}) => new Promise((r) => { const i = ++id; pend[i] = r; ws.send(JSON.stringify({ id: i, method, params })); });
const ev = async (expr) => (await send("Runtime.evaluate", { expression: expr, awaitPromise: true, returnByValue: true })).result?.result?.value;
const shot = async (name) => { const r = await send("Page.captureScreenshot", { format: "png", captureBeyondViewport: false }); writeFileSync(`${process.argv[2]}/${name}.png`, Buffer.from(r.result.data, "base64")); };
await send("Page.enable"); await send("Runtime.enable");
const views = [["desk", 1366, 900, 1, false], ["phone", 390, 844, 2, true]];
for (const [tag, w, h, s, mobile] of views) {
  await send("Emulation.setDeviceMetricsOverride", { width: w, height: h, deviceScaleFactor: s, mobile });
  await send("Network.clearBrowserCookies");
  await send("Page.navigate", { url: "http://localhost:18765/" }); await sleep(1500);
  await shot(`${tag}-login`);
  await ev(`document.querySelector('#u').value='admin'; document.querySelector('#p').value='Correct-horse-battery-9'; document.querySelector('#login-form').requestSubmit(); 1`);
  await sleep(2500);
  for (const page of ["overview", "containers", "security", "logs", "system", "sessions"]) {
    await ev(`location.hash='#${page}'; 1`); await sleep(1800); await shot(`${tag}-${page}`);
  }
  if (tag === "desk") { await send("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: "dark" }] }); await ev(`location.hash='#overview'; 1`); await sleep(1500); await shot("desk-dark"); await send("Emulation.setEmulatedMedia", { features: [] }); }
  console.log(tag, "errors:", await ev(`window.__errs || 'none'`));
}
p.kill();
