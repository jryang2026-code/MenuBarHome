// Drives the installed MenuBarHome.exe through WebView2's debugging port and checks what a real
// Home Assistant received. usage: node smoke.mjs <exe> <token-file> <out-dir>
import { spawn, execFileSync } from "node:child_process";
import fs from "node:fs";
const [exe, tokenFile, out] = process.argv.slice(2);
const HA = "http://127.0.0.1:8123", token = fs.readFileSync(tokenFile, "utf8").trim();
fs.mkdirSync(out, { recursive: true });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
let failed = 0;
const check = (name, ok, detail = "") => { if (!ok) failed += 1; console.log(`${ok ? "PASS" : "FAIL"}  ${name}${detail !== "" ? `  [${detail}]` : ""}`); };

// ---- Home Assistant side: registry, live states, and every service call it receives
const socket = (url) => new Promise((ok, no) => { const w = new WebSocket(url); w.onopen = () => ok(w); w.onerror = () => no(new Error("ws " + url)); });
const ws = await socket(HA.replace("http", "ws") + "/api/websocket");
let hid = 0; const hp = new Map(); const calls = [];
await new Promise((ok) => { ws.onmessage = (m) => { const d = JSON.parse(m.data);
  if (d.type === "auth_required") ws.send(JSON.stringify({ type: "auth", access_token: token }));
  else if (d.type === "auth_ok") ok();
  else if (d.type === "event") calls.push(d.event.data);
  else hp.get(d.id)?.(d.result); }; });
const ha = (o) => new Promise((r) => { hp.set(++hid, r); ws.send(JSON.stringify({ id: hid, ...o })); });
await ha({ type: "subscribe_events", event_type: "call_service" });
const devs = await ha({ type: "config/device_registry/list" });
const dev = (n) => { const d = devs.find((x) => x.name === n); if (!d) throw new Error("no HA device " + n); return d.id; };
const state = async (e) => (await ha({ type: "get_states" })).find((s) => s.entity_id === e);
const fmt = (c) => `${c.domain}.${c.service} ${JSON.stringify(c.service_data)}`;
const during = async (fn, ms = 2500) => { const n = calls.length; await fn(); await sleep(ms); return calls.slice(n); };

// ---- App side
let proc, cdp, errors = [];
async function launch() {
  proc = spawn(exe, [], { detached: true, stdio: "ignore", env: { ...process.env, WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS: "--remote-debugging-port=9222" } });
  for (let i = 0; i < 60; i += 1) {
    const page = await fetch("http://127.0.0.1:9222/json").then((r) => r.json()).then((l) => l.find((x) => x.type === "page" && !/settings/.test(x.url))).catch(() => null);
    if (page) {
      const w = await socket(page.webSocketDebuggerUrl); let id = 0; const p = new Map();
      w.onmessage = (m) => { const d = JSON.parse(m.data); if (d.id) { p.get(d.id)?.(d); p.delete(d.id); } else if (d.method === "Runtime.exceptionThrown") errors.push(d.params.exceptionDetails.exception?.description ?? d.params.exceptionDetails.text); };
      cdp = (method, params = {}) => new Promise((r) => { p.set(++id, r); w.send(JSON.stringify({ id, method, params })); });
      await cdp("Runtime.enable"); await cdp("Page.enable"); await sleep(2500);
      return page.url;
    }
    await sleep(1000);
  }
  try { console.log(execFileSync("powershell", ["-NoProfile", "-Command", "Get-CimInstance Win32_Process -Filter \"Name='msedgewebview2.exe' or Name like 'menubar%'\" | Select-Object -First 4 | ForEach-Object { $_.CommandLine }"], { encoding: "utf8" })); console.log(await fetch("http://127.0.0.1:9222/json").then((r) => r.text()).catch((e) => String(e.cause ?? e))); } catch {}
  console.log("  app exit code:", proc.exitCode); process.exitCode = 1; throw new Error("no WebView2 page after 60 s");
}
const reveal = async () => { spawn(exe, [], { detached: true, stdio: "ignore" }); await sleep(1500); };
const quit = async () => { const n = exe.split("\\").pop(); try { execFileSync("taskkill", ["/IM", n, "/F", "/T"]); } catch {} await sleep(2500); };
const ev = async (e) => { const r = await cdp("Runtime.evaluate", { expression: e, awaitPromise: true, returnByValue: true }); if (r.result.exceptionDetails) throw new Error(r.result.exceptionDetails.exception?.description); return r.result.result.value; };
const has = (s) => ev(`!!document.querySelector(${JSON.stringify(s)})`);
const shot = async (n) => { const r = await Promise.race([cdp("Page.captureScreenshot", { format: "png" }), sleep(8000)]); if (r?.result?.data) fs.writeFileSync(`${out}/${n}.png`, Buffer.from(r.result.data, "base64")); else console.log("  (no screenshot " + n + ")"); };
const until = async (e, ms = 15000) => { for (const t = Date.now(); Date.now() - t < ms; await sleep(250)) if (await ev(e)) return true; return false; };
const click = async (s, button = "left") => {
  if (!(await until(`!!document.querySelector(${JSON.stringify(s)})`, 5000))) throw new Error("missing " + s);
  const [x, y] = await ev(`(()=>{const e=document.querySelector(${JSON.stringify(s)});e.scrollIntoView({block:"center"});const r=e.getBoundingClientRect();return [r.x+r.width/2,r.y+r.height/2]})()`);
  for (const type of ["mousePressed", "mouseReleased"]) await cdp("Input.dispatchMouseEvent", { type, x, y, button, clickCount: 1 });
  await sleep(500);
};
const fill = async (s, v) => { await click(s); await ev(`document.querySelector(${JSON.stringify(s)}).select?.()`); await cdp("Input.insertText", { text: v }); await sleep(200); };
const drag = async (s, f) => {
  const [x, y, w, v] = await ev(`(()=>{const e=document.querySelector(${JSON.stringify(s)});e.scrollIntoView({block:"center"});const r=e.getBoundingClientRect();return [r.x,r.y+r.height/2,r.width,(e.value-e.min)/(e.max-e.min)]})()`);
  const at = (k) => x + 12 + (w - 24) * k; const m = (type, k) => cdp("Input.dispatchMouseEvent", { type, x: at(k), y, button: "left", buttons: 1, clickCount: 1 });
  await m("mousePressed", v); for (let i = 1; i <= 5; i += 1) await m("mouseMoved", v + ((f - v) * i) / 5); await m("mouseReleased", f); await sleep(500);
};
const tile = (id) => `[data-tile-id="${id}"]`;
// Home folds everything past the first rows behind one button.
const unfold = async () => { await ev(`[...document.querySelectorAll("button")].find((b)=>/Show \\d+ More Devices/.test(b.textContent))?.click()`); await sleep(700); console.log("  tiles:", await ev(`document.querySelectorAll('[data-tile-id]').length`)); };
const step = async (name, fn) => { try { await fn(); } catch (e) { check(name, false, e.message); await shot("fail-" + name.replace(/\W+/g, "-")).catch(() => {}); } };

await step("launch", async () => { const url = await launch(); check("installed app starts and renders", await until(`document.querySelector("#app")?.childElementCount>0||document.body.innerText.length>20`), url); await reveal(); await shot("01-first-run"); });
if (!cdp) { await quit(); process.exit(1); }
await step("connect", async () => {
  await click('[data-onboarding-mode="homeAssistant"]');
  await fill("#onboarding-ha-url", HA); await fill("#onboarding-ha-token", token);
  await click("#btn-onboarding-connect-ha");
  const ok = await until(`!!document.querySelector("[data-onboarding-ha-verified],[data-onboarding-ha-error]")`, 40000) && (await has("[data-onboarding-ha-verified]"));
  check("connects to a real Home Assistant through the native address prompt", ok, await ev(`(document.querySelector("[data-onboarding-ha-verified],[data-onboarding-ha-error]")?.textContent??"").trim()`));
  await shot("02-connected");
  await ev(`(document.querySelector("#btn-finish-onboarding")??document.querySelector("#btn-close-onboarding"))?.click()`); await sleep(1500);
});
const A = dev("Ceiling Lights"), B = dev("Kitchen Lights"), C = dev("Office RGBW Lights");
const ea = "light.ceiling_lights", eb = "light.kitchen_lights", ec = "light.office_rgbw_lights";
let G;
await step("group create", async () => {
  await until(`document.querySelectorAll("[data-tile-id]").length>0`, 20000); await shot("03-home"); await unfold();
  check("home shows real devices", (await ev(`document.querySelectorAll("[data-tile-id]").length`)) > 5, await ev(`document.querySelectorAll("[data-tile-id]").length`));
  await click(`${tile(A)} [data-body-device]`, "right"); await click("[data-create-local-group]");
  await fill("#group-editor-name", "Smoke");
  for (const id of [A, B]) if ((await ev(`document.querySelector('[data-group-editor-member="${id}"]').getAttribute("aria-pressed")??document.querySelector('[data-group-editor-member="${id}"]').getAttribute("aria-checked")`)) !== "true") await click(`[data-group-editor-member="${id}"]`);
  await shot("04-editor"); await click("[data-group-editor-save]"); await sleep(600);
  G = await ev(`document.querySelector('[data-tile-id^="localgroup:"]')?.dataset.tileId`); check("creates a local light group", !!G, G);
});
await step("group power", async () => {
  let c = await during(() => click(`${tile(G)} [data-toggle-device]`));
  check("group off sends exactly one turn_off per member", c.length === 2 && c.every((x) => x.domain === "light" && x.service === "turn_off"), c.map(fmt).join(" ; "));
  check("Home Assistant reports both off, non-member untouched", (await state(ea)).state === "off" && (await state(eb)).state === "off" && (await state(ec)).state === "on");
  c = await during(() => click(`${tile(G)} [data-toggle-device]`));
  check("group on turns both on", c.length === 2 && c.every((x) => x.service === "turn_on") && (await state(ea)).state === "on" && (await state(eb)).state === "on", c.map(fmt).join(" ; "));
});
await step("group member and dim", async () => {
  await click(`${tile(G)} [data-body-device]`); await sleep(500); await shot("05-drawer");
  let c = await during(() => click(`[data-group-member-toggle="${B}"]`));
  check("member switch only touches that light", c.length === 1 && JSON.stringify(c[0].service_data).includes(eb) && (await state(eb)).state === "off" && (await state(ea)).state === "on", c.map(fmt).join(" ; "));
  c = await during(() => drag("[data-group-brightness]", 0.3));
  const br = (await state(ea)).attributes.brightness;
  check("dimming only reaches the light that is on", c.length >= 1 && c.every((x) => JSON.stringify(x.service_data).includes(ea)) && (await state(eb)).state === "off" && br > 40 && br < 120, `${c.map(fmt).join(" ; ")} -> brightness ${br}`);
  await shot("06-dimmed");
});
await step("outside change", async () => {
  await ha({ type: "call_service", domain: "light", service: "turn_off", target: { entity_id: ea } });
  check("group card follows a change made elsewhere", await until(`!document.querySelector('${tile(G)} [data-toggle-device].is-on')&&document.querySelector('${tile(G)} [data-toggle-device]')?.getAttribute("aria-pressed")!=="true"`, 8000), await ev(`document.querySelector('${tile(G)}')?.textContent.replace(/\\s+/g," ").trim()`));
});
const open = async (n) => { const id = dev(n); await until(`document.querySelectorAll("[data-tile-id]").length>0`); if (!(await has(tile(id)))) await unfold(); if (!(await has(tile(id)))) throw new Error("no card for " + n); await click(`${tile(id)} [data-body-device]`); await sleep(500); return id; };
await step("humidifier modes", async () => {
  const id = await open("Hygrostat"); await shot("07-humidifier");
  const sel = `[data-humidifiermode="${id}|eco"]`; check("#712 humidifier shows its modes", await has(sel));
  const c = await during(() => click(sel)); check("mode reaches Home Assistant", (await state("humidifier.hygrostat")).attributes.mode === "eco", c.map(fmt).join(" ; "));
});
await step("humidifier without modes", async () => { const id = await open("Humidifier"); check("humidifier without modes has a slider and no mode buttons", (await ev(`!document.querySelector('[data-humidifiermode^="${id}|"]')&&!!document.querySelector('${tile(id)} input[type=range], .cc-tile-drawer input[type=range]')`))); });
await step("unsupported controls", async () => {
  const step1 = (n) => `[data-acstep="${dev(n)}:1"]`;
  await until(`!!document.querySelector('${tile(dev("Ecobee"))}')`); await ev(`document.querySelector('${tile(dev("Ecobee"))}').scrollIntoView()`); await shot("08-range-thermostat");
  check("range-only thermostat offers no temperature steps", (await has(tile(dev("Ecobee")))) && !(await has(step1("Ecobee"))));
  const t = (await state("climate.hvac")).attributes.temperature; const c = await during(() => click(step1("Hvac"))); const t2 = (await state("climate.hvac")).attributes.temperature;
  check("normal thermostat still steps", t2 > t, `${t} -> ${t2} ; ${c.map(fmt).join(" ; ")}`);
  const w = dev("Demo Water Heater Celsius"); check("water heater without ON_OFF has no switch", (await has(tile(w))) && !(await has(`${tile(w)} [data-toggle-device]`)));
  const w2 = dev("Demo Water Heater"); check("water heater with ON_OFF keeps its switch", await has(`${tile(w2)} [data-toggle-device]`));
  const f = await open("Percentage Limited Fan"); check("fan card opens", await has(tile(f))); await shot("09-fan");
});
const storage = () => ev(`Object.keys(localStorage).length+" keys, onboarded="+JSON.parse(localStorage.getItem("menumijia.windows.settings.v2")??"{}").hasCompletedOnboarding`);
for (const [how, stop] of [
  ["a normal quit", async () => { await ev(`void window.__TAURI_INTERNALS__.invoke("quit_app")`).catch(() => {}); await sleep(3000); check("quit really ends the process", !execFileSync("tasklist", ["/FI", `IMAGENAME eq ${exe.split("\\").pop()}`], { encoding: "utf8" }).includes(exe.split("\\").pop().slice(0, 20))); }],
  ["being killed 30 s after the last change", async () => { await sleep(30000); await quit(); }],
]) await step(`restart after ${how}`, async () => {
  const before = await storage(); await stop(); await launch(); await reveal(); await until(`document.querySelectorAll("[data-tile-id]").length>0`, 20000); await unfold();
  check(`after ${how} the token, home and group come back`, await until(`!!document.querySelector('${tile(G)}')&&document.querySelectorAll("[data-tile-id]").length>5`, 8000), `${before} -> ${await storage()}`);
  await sleep(1500); const was = (await state(ea)).state; const c = await during(() => click(`${tile(G)} [data-toggle-device]`)); check("group still controls lights after the restart", c.length >= 1 && (await state(ea)).state !== was, c.map(fmt).join(" ; ")); await shot("10-restart");
});
check("no page errors", errors.length === 0, errors.join(" | ").slice(0, 600));
await quit(); console.log(failed ? `${failed} check(s) failed` : "all checks passed"); process.exit(failed ? 1 : 0);
