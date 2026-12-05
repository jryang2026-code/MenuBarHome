import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { afterEach, beforeEach, describe, it } from "node:test";
import type { Window } from "happy-dom";
import { HAHomeSnapshot, HomeAssistantSynthesizer } from "../src/core/homeAssistant.js";
import { pinyin } from "../src/core/pinyin.js";
import { SensorHistoryStore, sharedSensorHistoryStore } from "../src/core/sensorHistory.js";
import { closeTestWindow, element, mountTestWindow } from "./uiHarness.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { handleHostHaStateChangedEvent, patchCloudPresentation } from "../src/ui/cloudRefresh.js";
import { syncSvgElement } from "../src/ui/dom.js";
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

  it("toggles #btn-refresh.is-spinning via fast path when devices exist, and re-renders empty panel copy when empty", () => {
    app = new MenuMijiaWindowsApp(element("#app"));
    const origAbort = app.pipeline.eventScope.abort.bind(app.pipeline.eventScope);
    let abortCalls = 0;
    app.pipeline.eventScope.abort = () => {
      abortCalls += 1;
      origAbort();
    };

    app.isSyncingCloud = true;
    app.render();
    assert.equal(abortCalls, 0);
    assert.equal(element("#btn-refresh").classList.contains("is-spinning"), true);

    app.isSyncingCloud = false;
    app.render();
    assert.equal(abortCalls, 0);
    assert.equal(element("#btn-refresh").classList.contains("is-spinning"), false);

    app.settings = { ...app.settings, connectionMode: "homeAssistant" };
    app.devices = [];
    app.isSyncingCloud = true;
    app.render();
    const syncingText = document.querySelector(".cc-empty-subtitle")?.textContent ?? "";
    app.isSyncingCloud = false;
    app.render();
    const idleText = document.querySelector(".cc-empty-subtitle")?.textContent ?? "";
    assert.notEqual(idleText, syncingText);
  });

  it("syncSvgElement skips innerHTML rewrite for identical SVGs and applies attribute changes", () => {
    const current = document.createElementNS("http://www.w3.org/2000/svg", "svg");
    current.innerHTML = '<path d="M1 1 L9 9" stroke="currentColor"></path>';
    const desiredSame = document.createElementNS("http://www.w3.org/2000/svg", "svg");
    desiredSame.innerHTML = '<path d="M1 1 L9 9" stroke="currentColor"></path>';
    const pathBefore = current.firstElementChild;

    syncSvgElement(current, desiredSame);
    assert.equal(current.firstElementChild, pathBefore);

    const desiredChanged = document.createElementNS("http://www.w3.org/2000/svg", "svg");
    desiredChanged.innerHTML = '<path d="M2 2 L8 8" stroke="currentColor"></path>';
    syncSvgElement(current, desiredChanged);
    assert.equal(current.querySelector("path")?.getAttribute("d"), "M2 2 L8 8");
  });

  it("invalidates sensor tile fast-path key across local hour boundaries without new samples", () => {
    const realNow = Date.now;
    let fakeNow = Date.UTC(2026, 5, 10, 12, 30, 0);
    Date.now = () => fakeNow;
    try {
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
      const store = sharedSensorHistoryStore();
      store.clear();
      store.mergeCloudSamples(sensor.id, "24h", [
        { timestamp: fakeNow - 23 * 3600_000, temperature: 39.4 },
        { timestamp: fakeNow - 2 * 3600_000, temperature: 22.0 },
      ], fakeNow);
      app.render();
      const selector = `[data-tile-id="${sensor.id}"] [data-sparkline-metric="temperature"] .cc-sensor-sparkline-range`;
      assert.ok((element<HTMLElement>(selector).textContent ?? "").includes("39.4"));

      // Advance past the local hour boundary with no new sensor samples: the 23h-old 39.4°C bucket expires.
      fakeNow += 3600_000;
      app.render();
      const rangeAfterRoll = element<HTMLElement>(selector).textContent ?? "";
      assert.equal(
        rangeAfterRoll.includes("39.4"),
        false,
        `expected expired 23h-old reading to drop after hour rollover, got: ${rangeAfterRoll}`,
      );
    } finally {
      Date.now = realNow;
    }
  });

  it("triggers a structural re-render when HA state_changed adds color_temp quick-action availability", async () => {
    const rawSnapshot = {
      areas: [{ area_id: "living", name: "客厅" }],
      devices: [{ id: "dev_light", name: "客厅吸顶灯", area_id: "living", model: "yeelink.light.ceiling1" }],
      entities: [{ entity_id: "light.living", device_id: "dev_light", area_id: "living" }],
      states: [
        {
          entity_id: "light.living",
          state: "on",
          attributes: {
            friendly_name: "客厅吸顶灯",
            brightness: 180,
            supported_color_modes: ["brightness"],
          },
        },
      ],
    };
    localStorage.setItem(
      "menumijia.windows.settings.v2",
      JSON.stringify({
        connectionMode: "homeAssistant",
        haBaseURL: "http://127.0.0.1:8123",
        haToken: "tok",
        hasCompletedOnboarding: true,
        showQuickActionsBar: true,
      }),
    );
    app = new MenuMijiaWindowsApp(element("#app"));
    await app.initialCredentialsReady;
    app.settings.haBaseURL = "http://127.0.0.1:8123";
    app.settings.haToken = "tok";
    app.settings.showQuickActionsBar = true;
    app.haInvokeOverride = async <T>() => rawSnapshot as T;
    await app.refreshHADevices(true);
    app.render();
    assert.equal(Boolean(document.querySelector('[data-scene-cmd="quick:softNightLight"]')), false);

    let queuedFullRender = 0;
    const origQueue = app.queueBackgroundRender.bind(app);
    app.queueBackgroundRender = () => {
      queuedFullRender += 1;
      origQueue();
    };

    assert.equal(
      handleHostHaStateChangedEvent(
        app,
        {
          entity_id: "light.living",
          new_state: {
            entity_id: "light.living",
            state: "on",
            attributes: {
              friendly_name: "客厅吸顶灯",
              brightness: 180,
              color_temp_kelvin: 4000,
              min_color_temp_kelvin: 2700,
              max_color_temp_kelvin: 6500,
              supported_color_modes: ["color_temp"],
            },
          },
        },
        { coalesceMs: 0 },
      ),
      true,
    );
    assert.equal(queuedFullRender, 1);
    app.render();
    assert.equal(Boolean(document.querySelector('[data-scene-cmd="quick:softNightLight"]')), true);
  });

  it("preserves delegated panel and detail-drawer handlers across ordinary panel dismissal and removes them on dispose", async () => {
    const root = element<HTMLElement>("#app");
    app = new MenuMijiaWindowsApp(root);

    // Dismiss without an expanded drawer or transient split state so playDismiss
    // calls pipeline.clearTransientState() without re-rendering, then re-present.
    window.dispatchEvent(new window.CustomEvent("menumijia:panel-dismiss", { detail: { seq: 11, edge: "bottom" } }));
    window.dispatchEvent(new window.CustomEvent("menumijia:panel-present", { detail: { edge: "bottom" } }));

    // Delegated panel control (bindEvents.ts): power toggle on a light card still responds.
    const lightBefore = app.devices.find((d) => d.kind.kind === "light");
    assert.ok(lightBefore && lightBefore.kind.kind === "light");
    const wasOn = lightBefore.kind.isOn;
    const toggleBtn = root.querySelector<HTMLButtonElement>(`[data-toggle-device="${lightBefore.id}"]`);
    assert.ok(toggleBtn);
    toggleBtn.click();
    await new Promise((r) => setTimeout(r, 20));
    const lightAfter = app.devices.find((d) => d.id === lightBefore.id);
    assert.ok(lightAfter && lightAfter.kind.kind === "light");
    assert.equal(lightAfter.kind.isOn, !wasOn);

    // Delegated detail-drawer control (detailDrawers.ts): expand drawer and verify
    // live slider input updates pointerIsDown + live readout even after ordinary dismiss/present.
    const expandBtn = root.querySelector<HTMLElement>(`[data-expand-device="${lightBefore.id}"]`);
    assert.ok(expandBtn);
    expandBtn.click();
    assert.equal(app.expandedDeviceId, lightBefore.id);
    const brightnessSlider = root.querySelector<HTMLInputElement>(`input[data-brightness="${lightBefore.id}"]`);
    assert.ok(brightnessSlider);
    brightnessSlider.value = "42";
    brightnessSlider.dispatchEvent(new window.Event("input", { bubbles: true }));
    assert.equal(app.pointerIsDown, true);
    const sliderVal = brightnessSlider.closest(".cc-slider-group")?.querySelector<HTMLElement>(".cc-slider-label strong");
    assert.equal(sliderVal?.textContent, "42%");
    brightnessSlider.dispatchEvent(new window.Event("change", { bubbles: true }));
    assert.equal(app.pointerIsDown, false);

    // Delegated Settings button still responds after ordinary dismiss/present.
    const settingsBtn = root.querySelector<HTMLButtonElement>("#btn-settings");
    assert.ok(settingsBtn);
    settingsBtn.click();
    assert.equal(app.activeSheet, "settings");

    // App disposal tears down delegated root listeners cleanly.
    const appRef = app;
    appRef.activeSheet = "none";
    appRef.dispose();
    app = null;
    settingsBtn.click();
    assert.equal(appRef.activeSheet, "none");
  });
});

describe("Incremental HA Synthesis & SensorHistory Debounce", () => {
  it("re-synthesizes only touched HA devices while matching full HomeAssistantSynthesizer output", () => {
    const areas = [{ area_id: "living", name: "客厅" }];
    const devices = [
      { id: "dev_light", name: "吸顶灯", area_id: "living", model: "yeelink.light.ceiling1" },
      { id: "dev_plug", name: "插座", area_id: "living", model: "cuco.plug.cp1" },
    ];
    const entities = [
      { entity_id: "light.living", device_id: "dev_light", area_id: "living" },
      { entity_id: "switch.plug", device_id: "dev_plug", area_id: "living" },
    ];
    const initialStates = [
      { entity_id: "light.living", state: "off", attributes: { friendly_name: "吸顶灯" } },
      { entity_id: "switch.plug", state: "on", attributes: { friendly_name: "插座" } },
    ];

    const snap = new HAHomeSnapshot();
    assert.equal(snap.seedFromSnapshot({ areas, devices, entities, states: initialStates }), true);

    const first = snap.applyStateChangedBatchWithContext([
      {
        entity_id: "light.living",
        new_state: { entity_id: "light.living", state: "on", attributes: { friendly_name: "吸顶灯", brightness: 128 } },
      },
    ]);
    assert.ok(first);
    assert.deepEqual(first.resolveDeviceIdsForEntity("light.living"), ["dev_light"]);
    const plugRefAfterFirst = first.home.devices.find((d) => d.id === "dev_plug");

    const second = snap.applyStateChangedBatchWithContext([
      {
        entity_id: "light.living",
        new_state: { entity_id: "light.living", state: "on", attributes: { friendly_name: "吸顶灯", brightness: 204 } },
      },
    ]);
    assert.ok(second);
    assert.equal(second.home.devices.find((d) => d.id === "dev_plug"), plugRefAfterFirst);

    const full = HomeAssistantSynthesizer.synthesize({
      areas,
      devices,
      entities,
      states: [
        { entity_id: "light.living", state: "on", attributes: { friendly_name: "吸顶灯", brightness: 204 } },
        initialStates[1],
      ],
    });
    assert.deepEqual(second.home, full);
  });

  it("coalesces SensorHistoryStore writes when persistDebounceMs > 0 and keeps deviceRevision monotonic across clear", () => {
    const backing = new Map<string, string>();
    let writes = 0;
    const storage = {
      getItem: (k: string) => backing.get(k) ?? null,
      setItem: (k: string, v: string) => {
        writes += 1;
        backing.set(k, v);
      },
      removeItem: (k: string) => {
        backing.delete(k);
      },
    };
    const store = new SensorHistoryStore({ storage, persistDebounceMs: 5000 });
    const baseMs = Date.UTC(2026, 5, 1, 10, 0, 0);
    const sensor = (temp: number) => ({
      id: "sensor.temp_1",
      name: "温度计",
      roomId: "living",
      roomName: "客厅",
      model: "miaomiaoce.sensor_ht.t2",
      isOnline: true,
      kind: { kind: "sensor" as const, temperature: temp, humidity: 50, battery: 90 },
    });

    assert.equal(store.record([sensor(22.1)], { now: baseMs }), true);
    assert.equal(writes, 0);
    const rev1 = store.deviceRevision("sensor.temp_1");
    assert.ok(rev1 > 0);

    assert.equal(store.record([sensor(23.4)], { now: baseMs + 120_000 }), true);
    assert.equal(writes, 0);
    const rev2 = store.deviceRevision("sensor.temp_1");
    assert.ok(rev2 > rev1);

    store.flushPersist();
    assert.equal(writes, 1);

    store.clear();
    assert.equal(store.deviceRevision("sensor.temp_1"), 0);
    assert.equal(store.record([sensor(24.0)], { now: baseMs + 240_000 }), true);
    assert.ok(store.deviceRevision("sensor.temp_1") > rev2);
    store.flushPersist();
  });
});
