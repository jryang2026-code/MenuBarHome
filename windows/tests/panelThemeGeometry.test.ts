import { afterEach, beforeEach, describe, it } from "node:test";
import assert from "node:assert/strict";
import { Window } from "happy-dom";
import { setLanguage } from "../src/core/i18n.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { STORAGE_KEY } from "../src/ui/appConstants.js";
import {
  DEFAULT_PANEL_THEME,
  PANEL_THEMES,
  PANEL_THEME_PROFILES,
  getPanelThemeProfile,
  nextSizeForTheme,
  normalizePanelTheme,
  resolveTilePresentation,
} from "../src/ui/panelTheme.js";
import { loadSettings, writeSettingsForStorage } from "../src/ui/settings.js";

let dom: Window;
let app: MenuMijiaWindowsApp | null = null;

function installDom(): void {
  dom = new Window({ url: "http://localhost:5173/" });
  Object.assign(globalThis as Record<string, unknown>, {
    window: dom, document: dom.document, localStorage: dom.localStorage,
    HTMLElement: dom.HTMLElement, HTMLInputElement: dom.HTMLInputElement,
    HTMLSelectElement: dom.HTMLSelectElement, HTMLTextAreaElement: dom.HTMLTextAreaElement,
    HTMLButtonElement: dom.HTMLButtonElement, Element: dom.Element, Node: dom.Node,
    Event: dom.Event, CustomEvent: dom.CustomEvent, KeyboardEvent: dom.KeyboardEvent,
    MouseEvent: dom.MouseEvent, PointerEvent: dom.PointerEvent ?? dom.MouseEvent,
    CSS: { escape: (v: string) => v.replace(/["\\]/g, "\\$&") },
  });
  dom.document.body.innerHTML = `<div id="app"></div>`;
}

describe("Classic PanelTheme profile, legacy 'fluent' fallback, and 472px geometry", () => {
  beforeEach(() => { installDom(); localStorage.clear(); setLanguage("zh-Hans"); });
  afterEach(() => { app = null; try { dom.happyDOM?.cancelAsync?.(); } catch {} });

  it("converges legacy 'fluent' and unknown values to 'classic' and exposes the 472px Classic profile", () => {
    assert.deepEqual(PANEL_THEMES, ["classic"]);
    assert.equal(DEFAULT_PANEL_THEME, "classic");
    for (const raw of [undefined, null, "", "fluent", "invalid-theme", 42]) {
      assert.equal(normalizePanelTheme(raw), "classic");
    }
    assert.equal(normalizePanelTheme("classic"), "classic");

    const classic = getPanelThemeProfile("classic");
    assert.equal(classic, PANEL_THEME_PROFILES.classic);
    assert.equal(classic.mainWidthPx, 440);
    assert.equal(classic.windowWidthPx, 472);
    assert.equal(classic.shellLayout, "unifiedPopover");
    assert.equal(classic.drawerPresentation, "inlineAccordion");
    assert.equal(classic.tileChrome, "classicBento");
    assert.equal(classic.sliderChrome, "liquidGlassPill");
    assert.equal(classic.tabIndicator, "glassCapsule");
    assert.equal(classic.motionFamily, "appleSpring");
  });

  it("resolves Bento tile presentations across small, half, hero, full, and panel", () => {
    assert.deepEqual(resolveTilePresentation({ size: "small", isExpanded: false }), { mode: "smallOrb", cssColumnSpan: 3, cssRowSpan: 1, spansFullRow: false });
    assert.deepEqual(resolveTilePresentation({ size: "half", isExpanded: false }), { mode: "bentoCard", cssColumnSpan: 6, cssRowSpan: 1, spansFullRow: false });
    assert.deepEqual(resolveTilePresentation({ size: "hero", isExpanded: false }), { mode: "bentoHero", cssColumnSpan: 6, cssRowSpan: 2, spansFullRow: false });
    assert.deepEqual(resolveTilePresentation({ size: "full", isExpanded: false }), { mode: "bentoFull", cssColumnSpan: 12, cssRowSpan: 1, spansFullRow: true });
    assert.deepEqual(resolveTilePresentation({ size: "panel", isExpanded: false }), { mode: "bentoFull", cssColumnSpan: 12, cssRowSpan: 1, spansFullRow: true });
    assert.deepEqual(resolveTilePresentation({ size: "half", isExpanded: true }), { mode: "bentoFull", cssColumnSpan: 12, cssRowSpan: 1, spansFullRow: true });
    assert.deepEqual(["small", "half", "hero", "full", "panel"].map((s) => nextSizeForTheme(s as "small")), ["half", "hero", "full", "panel", "small"]);
  });

  it("loads legacy stored panelTheme:'fluent' as 'classic' without errors and omits data-panel-theme in DOM", () => {
    const initial = loadSettings();
    assert.equal(initial.settings.panelTheme, "classic");
    assert.equal(initial.settingsReadError, null);

    localStorage.setItem(STORAGE_KEY, JSON.stringify({ ...initial.settings, panelTheme: "fluent" }));
    const fromLegacyFluent = loadSettings();
    assert.equal(fromLegacyFluent.settingsReadError, null);
    assert.equal(fromLegacyFluent.settings.panelTheme, "classic");

    const root = document.querySelector<HTMLElement>("#app")!;
    app = new MenuMijiaWindowsApp(root);
    assert.equal(app.settings.panelTheme, "classic");
    assert.equal(root.hasAttribute("data-panel-theme"), false);
    assert.ok(root.querySelector(".cc-popover.cc-rim.is-unified-popover"));
    assert.equal(root.querySelector(".win-island"), null);

    writeSettingsForStorage({ ...initial.settings, panelTheme: "fluent" as unknown as "classic" });
    assert.equal(loadSettings().settings.panelTheme, "classic");

    localStorage.setItem(STORAGE_KEY, JSON.stringify({ ...initial.settings, panelTheme: "corrupt-value" }));
    assert.equal(loadSettings().settings.panelTheme, "classic");
  });

  it("deduplicates set_panel_height IPC across boot, height changes, DPR, and panel-present", async () => {
    const heightCalls: number[] = [];
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (cmd: string, args?: { height?: number }) => {
          if (cmd === "set_panel_height" && typeof args?.height === "number") {
            heightCalls.push(args.height);
            return true;
          }
          if (cmd === "panel_is_visible") return true;
          if (cmd === "panel_placement") return { anchor: "auto" };
          return null;
        },
      },
      configurable: true,
    });

    const root = document.querySelector<HTMLElement>("#app")!;
    app = new MenuMijiaWindowsApp(root);
    await app.panelGeometryUpdates;
    assert.equal(root.hasAttribute("data-panel-theme"), false);
    assert.deepEqual(heightCalls, [680]);

    app.syncPanelGeometry();
    app.applyPanelHeight();
    await app.panelGeometryUpdates;
    assert.equal(heightCalls.length, 1);

    app.settings.panelHeight = "compact";
    app.applyPanelHeight();
    await app.panelGeometryUpdates;
    assert.equal(heightCalls.at(-1), 580);
    assert.equal(heightCalls.length, 2);

    Object.defineProperty(window, "devicePixelRatio", { value: 1.5, configurable: true });
    app.syncPanelGeometry();
    await app.panelGeometryUpdates;
    assert.equal(heightCalls.length, 3);

    window.dispatchEvent(new window.CustomEvent("menumijia:panel-present", { detail: { edge: "bottom" } }));
    window.dispatchEvent(new window.CustomEvent("menumijia:panel-present", { detail: { edge: "bottom" } }));
    await app.panelGeometryUpdates;
    assert.equal(heightCalls.length, 4);
  });

  it("removes the theme picker from Settings UI", () => {
    const root = document.querySelector<HTMLElement>("#app")!;
    app = new MenuMijiaWindowsApp(root);
    app.openSettingsSheet("general");
    assert.equal(root.querySelector('[data-settings-anchor="panelTheme"]'), null);
    assert.equal(root.querySelector("[data-panel-theme]"), null);
  });
});
