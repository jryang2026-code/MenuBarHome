import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { afterEach, beforeEach, describe, it } from "node:test";
import type { Window } from "happy-dom";
import { pinyin } from "../src/core/pinyin.js";
import { sharedSensorHistoryStore } from "../src/core/sensorHistory.js";
import { closeTestWindow, element, mountTestWindow } from "./uiHarness.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { patchCloudPresentation } from "../src/ui/cloudRefresh.js";
import { syncSlidingTabIndicators } from "../src/ui/reconciler.js";

describe("Compact Pinyin Module", () => {
  it("converts Simplified and Traditional smart-home phrases and polyphones accurately", () => {
    assert.equal(pinyin("客厅主灯", { toneType: "none" }), "ke ting zhu deng");
    assert.equal(pinyin("客厅主灯", { pattern: "first", toneType: "none" }), "k t z d");
    assert.deepEqual(pinyin("卧室空调", { toneType: "none", type: "array" }), ["wo", "shi", "kong", "tiao"]);
    assert.deepEqual(pinyin("臥室空調", { toneType: "none", type: "array" }), ["wo", "shi", "kong", "tiao"]);
    assert.equal(pinyin("臥室空調", { pattern: "first", toneType: "none" }), "w s k t");
    assert.equal(pinyin("重慶空調", { toneType: "none" }), "chong qing kong tiao");
    assert.equal(pinyin("重庆空调", { toneType: "none" }), "chong qing kong tiao");
    assert.equal(pinyin("长虹空调", { toneType: "none" }), "chang hong kong tiao");
    assert.equal(pinyin("長虹空調", { toneType: "none" }), "chang hong kong tiao");
    assert.equal(pinyin("音乐灯", { toneType: "none" }), "yin yue deng");
    assert.equal(pinyin("音樂燈", { toneType: "none" }), "yin yue deng");
    assert.equal(pinyin("调光灯", { toneType: "none" }), "tiao guang deng");
    assert.equal(pinyin("調光燈", { toneType: "none" }), "tiao guang deng");
    assert.equal(pinyin("車庫門", { toneType: "none" }), "che ku men");
    assert.equal(pinyin("車庫門", { pattern: "first", toneType: "none" }), "c k m");
    assert.equal(pinyin("張", { toneType: "none" }), "zhang");
    assert.equal(pinyin("閱讀角", { toneType: "none" }), "yue du jiao");
    assert.equal(pinyin("曲线灯", { toneType: "none" }), "qu xian deng");
    assert.equal(pinyin("曲线灯", { pattern: "first", toneType: "none" }), "q x d");
    assert.equal(pinyin("曲", { toneType: "none" }), "qu");
    assert.equal(pinyin("取", { toneType: "none" }), "qu");
    assert.equal(pinyin("去", { toneType: "none" }), "qu");
    assert.equal(pinyin("雷", { toneType: "none" }), "lei");
    assert.equal(pinyin("冷", { toneType: "none" }), "leng");
    assert.equal(pinyin("棱", { toneType: "none" }), "leng");
    assert.equal(pinyin("穷", { toneType: "none" }), "qiong");
    assert.equal(pinyin("丘", { toneType: "none" }), "qiu");
    assert.equal(pinyin("佛", { toneType: "none" }), "fo");
    assert.deepEqual(pinyin("Aqara 灯2", { toneType: "none", type: "array" }), ["A", "q", "a", "r", "a", " ", "deng", "2"]);
  });

  it("keeps PINYIN_ANCHORS_RAW strictly monotonic under Intl.Collator zh-u-co-pinyin", () => {
    const source = readFileSync(new URL("../src/core/pinyin.ts", import.meta.url), "utf8");
    const block = source.match(/const PINYIN_ANCHORS_RAW =([\s\S]*?);/);
    assert.ok(block);
    const joined = Array.from(block[1]!.matchAll(/"([^"]*)"/g), (m) => m[1]!).join("");
    const entries = joined.split("|").map((part) => {
      const sep = part.indexOf(":");
      return { py: part.slice(0, sep), ch: part.slice(sep + 1) };
    });
    assert.ok(entries.length >= 390);
    const collator = new Intl.Collator("zh-u-co-pinyin");
    for (let i = 1; i < entries.length; i += 1) {
      const prev = entries[i - 1]!;
      const cur = entries[i]!;
      assert.ok(
        collator.compare(prev.ch, cur.ch) < 0,
        `anchor order violated: ${prev.py}:${prev.ch} !< ${cur.py}:${cur.ch}`,
      );
      assert.ok(
        prev.py.localeCompare(cur.py, "en") < 0,
        `syllable alpha order violated: ${prev.py} !< ${cur.py}`,
      );
    }
  });
});

describe("DOM Reconciler Fast-Path & Sliding Tab Indicator Cache", () => {
  let dom: Window;
  let app: MenuMijiaWindowsApp | null = null;

  beforeEach(() => {
    dom = mountTestWindow();
    localStorage.setItem(
      "menumijia.windows.settings.v2",
      JSON.stringify({ connectionMode: "demo", hasCompletedOnboarding: true }),
    );
  });

  afterEach(async () => {
    app?.dispose();
    app = null;
    await closeTestWindow(dom);
  });

  it("caches sliding tab layout reads when unchanged and invalidates on label text change or force", () => {
    const track = document.createElement("div");
    track.className = "cc-room-scroll";
    const btnAll = document.createElement("button");
    btnAll.className = "cc-room-pill is-active";
    btnAll.setAttribute("data-room", "全部");
    btnAll.textContent = "全部";
    const btnLiving = document.createElement("button");
    btnLiving.className = "cc-room-pill";
    btnLiving.setAttribute("data-room", "客厅");
    btnLiving.textContent = "客厅";
    track.append(btnAll, btnLiving);
    document.body.append(track);

    let activeWidth = 48;
    let widthReads = 0;
    Object.defineProperty(btnAll, "offsetLeft", { configurable: true, get: () => 4 });
    Object.defineProperty(btnAll, "offsetWidth", {
      configurable: true,
      get: () => {
        widthReads += 1;
        return activeWidth;
      },
    });
    Object.defineProperty(track, "clientWidth", { configurable: true, get: () => 320 });

    syncSlidingTabIndicators(track);
    assert.equal(widthReads, 1);
    assert.equal(track.style.getPropertyValue("--tab-w"), "48px");

    syncSlidingTabIndicators(track);
    assert.equal(widthReads, 1);

    btnAll.textContent = "All";
    activeWidth = 34;
    syncSlidingTabIndicators(track);
    assert.equal(widthReads, 2);
    assert.equal(track.style.getPropertyValue("--tab-w"), "34px");

    activeWidth = 40;
    syncSlidingTabIndicators(track, { force: true });
    assert.equal(widthReads, 3);
    assert.equal(track.style.getPropertyValue("--tab-w"), "40px");
  });

  it("patches pure device state updates in place without aborting RenderEventScope", () => {
    app = new MenuMijiaWindowsApp(element("#app"));
    const tileBefore = element<HTMLElement>('[data-tile-id="light.living_ceiling"]');
    const origAbort = app.pipeline.eventScope.abort.bind(app.pipeline.eventScope);
    let abortCalls = 0;
    app.pipeline.eventScope.abort = () => {
      abortCalls += 1;
      origAbort();
    };

    const light = app.devices.find((d) => d.id === "light.living_ceiling");
    assert.ok(light && light.kind.kind === "light");
    app.devices = app.devices.map((d) =>
      d.id === "light.living_ceiling" && d.kind.kind === "light"
        ? { ...d, kind: { ...d.kind, isOn: true, brightnessPercent: 83 } }
        : d,
    );
    app.render();

    const tileAfter = element<HTMLElement>('[data-tile-id="light.living_ceiling"]');
    assert.equal(abortCalls, 0);
    assert.ok(tileAfter === tileBefore);
    assert.ok((tileAfter.querySelector(".cc-tile-status")?.textContent ?? "").includes("83%"));
  });

  it("stays coherent after patchCloudPresentation mutates a tile in place and commitRender reverts it", () => {
    app = new MenuMijiaWindowsApp(element("#app"));
    app.devices = app.devices.map((d) =>
      d.id === "light.living_ceiling" && d.kind.kind === "light"
        ? { ...d, kind: { ...d.kind, isOn: true, brightnessPercent: 60 } }
        : d,
    );
    app.render();
    assert.ok((element('[data-tile-id="light.living_ceiling"] .cc-tile-status').textContent ?? "").includes("60%"));

    app.devices = app.devices.map((d) =>
      d.id === "light.living_ceiling" && d.kind.kind === "light"
        ? { ...d, kind: { ...d.kind, isOn: true, brightnessPercent: 90 } }
        : d,
    );
    assert.equal(patchCloudPresentation(app), true);
    assert.ok((element('[data-tile-id="light.living_ceiling"] .cc-tile-status').textContent ?? "").includes("90%"));

    app.devices = app.devices.map((d) =>
      d.id === "light.living_ceiling" && d.kind.kind === "light"
        ? { ...d, kind: { ...d.kind, isOn: true, brightnessPercent: 60 } }
        : d,
    );
    app.render();
    assert.ok((element('[data-tile-id="light.living_ceiling"] .cc-tile-status').textContent ?? "").includes("60%"));
  });

  it("invalidates fast-path when availableQuickActions changes in non-demo mode", () => {
    app = new MenuMijiaWindowsApp(element("#app"));
    app.settings = { ...app.settings, connectionMode: "homeAssistant", showQuickActionsBar: true };
    app.devices = app.devices.map((d) =>
      d.kind.kind === "light" ? { ...d, isOnline: true, kind: { ...d.kind, isOn: true } } : d,
    );
    app.render();
    const hadLightsOffBefore = Boolean(document.querySelector('[data-scene-cmd="quick:lightsOff"]'));
    assert.equal(hadLightsOffBefore, true);

    app.devices = app.devices.map((d) =>
      d.kind.kind === "light" ? { ...d, isOnline: false, kind: { ...d.kind, isOn: false } } : d,
    );
    app.render();
    const hasLightsOffAfter = Boolean(document.querySelector('[data-scene-cmd="quick:lightsOff"]'));
    assert.equal(hasLightsOffAfter, false);
  });

  it("refreshes sensor hover sparkline when sharedSensorHistoryStore updates without device state changing", () => {
    app = new MenuMijiaWindowsApp(element("#app"));
    app.isLongTailExpanded = true;
    app.render();
    const sensor = app.devices.find(
      (d) =>
        d.isOnline &&
        d.kind.kind === "sensor" &&
        d.kind.temperature !== null &&
        document.querySelector(`[data-tile-id="${d.id}"]`),
    );
    assert.ok(sensor);
    const selector = `[data-tile-id="${sensor.id}"] [data-sparkline-metric="temperature"] .cc-sensor-sparkline-range`;
    const rangeBefore = element<HTMLElement>(selector).textContent ?? "";
    assert.ok(rangeBefore.length > 0);
    assert.equal(rangeBefore.includes("36.5"), false);

    const origAbort = app.pipeline.eventScope.abort.bind(app.pipeline.eventScope);
    let abortCalls = 0;
    app.pipeline.eventScope.abort = () => {
      abortCalls += 1;
      origAbort();
    };

    sharedSensorHistoryStore().mergeCloudSamples(sensor.id, "24h", [
      { timestamp: Date.now() - 2 * 3600_000, temperature: 36.5 },
    ]);
    app.render();

    assert.equal(abortCalls, 0);
    const rangeAfter = element<HTMLElement>(selector).textContent ?? "";
    assert.notEqual(rangeAfter, rangeBefore);
    assert.ok(rangeAfter.includes("36.5"), `expected updated sparkline range to include 36.5, got: ${rangeAfter}`);
  });
});
