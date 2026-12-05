import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { afterEach, beforeEach, describe, it } from "node:test";
import type { Window } from "happy-dom";
import { closeTestWindow, element, mountTestWindow } from "./uiHarness.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import {
  DEFAULT_UI_SKIN,
  UI_SKIN_STORAGE_KEY,
  UI_SKINS,
  normalizeUiSkin,
  readUiSkin,
  tabletPanelWidth,
  uiSkinSummary,
  uiSkinTitle,
  usesTabletLayout,
  writeUiSkin,
} from "../src/ui/uiSkin.js";

let dom: Window;
let app: MenuMijiaWindowsApp | null = null;

const SETTINGS_KEY = "menumijia.windows.settings.v2";

function memoryStorage() {
  const values = new Map<string, string>();
  return {
    getItem: (key: string) => values.get(key) ?? null,
    setItem: (key: string, value: string) => { values.set(key, value); },
    removeItem: (key: string) => { values.delete(key); },
    has: (key: string) => values.has(key),
  };
}

function startDemoApp(): MenuMijiaWindowsApp {
  localStorage.setItem(SETTINGS_KEY, JSON.stringify({
    connectionMode: "demo",
    hasCompletedOnboarding: true,
  }));
  app = new MenuMijiaWindowsApp(element("#app"));
  app.render();
  return app;
}

beforeEach(() => {
  dom = mountTestWindow();
  localStorage.removeItem(UI_SKIN_STORAGE_KEY);
});

afterEach(async () => {
  app?.dispose();
  app = null;
  await closeTestWindow(dom);
});

describe("Mijia visual skin (界面风格)", () => {
  it("defaults to the Mijia skin and never persists the default key", () => {
    const storage = memoryStorage();
    assert.deepEqual(UI_SKINS, ["mijia", "classic"]);
    assert.equal(DEFAULT_UI_SKIN, "mijia");
    assert.equal(readUiSkin(storage), "mijia");

    writeUiSkin("classic", storage);
    assert.equal(storage.getItem(UI_SKIN_STORAGE_KEY), "classic");
    assert.equal(readUiSkin(storage), "classic");

    // Back to the default: the key is dropped, so a downgrade reads "mijia" instead of a stale value.
    writeUiSkin("mijia", storage);
    assert.equal(storage.has(UI_SKIN_STORAGE_KEY), false);
    assert.equal(readUiSkin(storage), "mijia");
  });

  it("treats unknown or unreadable storage as the Mijia skin", () => {
    const storage = memoryStorage();
    storage.setItem(UI_SKIN_STORAGE_KEY, "fluent");
    assert.equal(readUiSkin(storage), "mijia");
    assert.equal(normalizeUiSkin("classic"), "classic");
    assert.equal(normalizeUiSkin(undefined), "mijia");
    assert.equal(normalizeUiSkin(42), "mijia");
    assert.equal(readUiSkin(null), "mijia");

    const throwing = {
      getItem() { throw new Error("blocked"); },
      setItem() { throw new Error("blocked"); },
      removeItem() { throw new Error("blocked"); },
    };
    assert.equal(readUiSkin(throwing), "mijia");
    assert.doesNotThrow(() => writeUiSkin("classic", throwing));
  });

  it("labels both skins in every language without duplicating copy", () => {
    for (const skin of UI_SKINS) {
      assert.ok(uiSkinTitle(skin).length > 0);
      assert.ok(uiSkinSummary(skin).length > 0);
    }
    assert.notEqual(uiSkinTitle("mijia"), uiSkinTitle("classic"));
  });

  it("mounts data-skin on #app so the skin stylesheet can scope every override", () => {
    startDemoApp();
    assert.equal(element("#app").dataset.skin, "mijia");

    writeUiSkin("classic");
    app!.render();
    assert.equal(element("#app").dataset.skin, "classic");

    writeUiSkin("mijia");
    app!.render();
    assert.equal(element("#app").dataset.skin, "mijia");
  });

  it("switches skins from the appearance settings and persists the choice", () => {
    const host = startDemoApp();
    host.openSettingsSheet("general");

    const options = [...document.querySelectorAll<HTMLElement>("[data-ui-skin]")];
    assert.equal(options.length, 2);
    assert.equal(element<HTMLElement>('[data-ui-skin="mijia"]').getAttribute("aria-pressed"), "true");
    assert.equal(element<HTMLElement>('[data-ui-skin="classic"]').getAttribute("aria-pressed"), "false");

    element<HTMLButtonElement>('[data-ui-skin="classic"]').click();

    assert.equal(localStorage.getItem(UI_SKIN_STORAGE_KEY), "classic");
    assert.equal(element("#app").dataset.skin, "classic");
    assert.equal(element<HTMLElement>('[data-ui-skin="classic"]').getAttribute("aria-pressed"), "true");
    assert.equal(element<HTMLElement>('[data-ui-skin="mijia"]').getAttribute("aria-pressed"), "false");
  });

  it("keeps every rule in mijia-skin.css scoped to #app[data-skin=\"mijia\"]", () => {
    const css = readFileSync(new URL("../src/ui/mijia-skin.css", import.meta.url), "utf8");
    const source = css.replace(/\/\*[\s\S]*?\*\//g, "");
    const unscoped: string[] = [];
    let buffer = "";
    let index = 0;
    while (index < source.length) {
      const char = source[index];
      if (char === '"' || char === "'") {
        const end = source.indexOf(char, index + 1);
        buffer += source.slice(index, end === -1 ? source.length : end + 1);
        index = end === -1 ? source.length : end + 1;
        continue;
      }
      if (char === "{") {
        const prelude = buffer.trim().replace(/\s+/g, " ");
        if (!prelude.startsWith("@") && prelude.length > 0 && !prelude.includes('#app[data-skin="mijia"]')) {
          unscoped.push(prelude);
        }
        buffer = "";
      } else if (char === "}") {
        buffer = "";
      } else {
        buffer += char;
      }
      index += 1;
    }
    assert.deepEqual(unscoped, [], "a Mijia skin rule escaped its scope and would leak into the Classic skin");
  });

  it("ships the skin stylesheet from the page entry so the desktop shell loads it", () => {
    const html = readFileSync(new URL("../index.html", import.meta.url), "utf8");
    const styles = [...html.matchAll(/href="([^"]+\.css)"/g)].map((match) => match[1]);
    assert.ok(styles.includes("/src/ui/styles.css"));
    assert.ok(styles.includes("/src/ui/mijia-skin.css"));
    assert.ok(
      styles.indexOf("/src/ui/mijia-skin.css") > styles.indexOf("/src/ui/styles.css"),
      "the skin layer must load after styles.css to win the cascade",
    );
  });
});

describe("Mijia tablet layout (平板横屏)", () => {
  it("asks for a landscape window only for the Mijia skin", () => {
    assert.equal(usesTabletLayout("mijia"), true);
    assert.equal(usesTabletLayout("classic"), false);
  });

  it("sizes the window to the work area without leaving the pad range", () => {
    // 1920 wide: capped at the widest pad window.
    assert.equal(tabletPanelWidth({ width: 1920 }).width, 1180);
    // 1366 laptop: 82 % of the work area.
    assert.equal(tabletPanelWidth({ width: 1366 }).width, 1120);
    // 1024 small pad: the 960 px floor keeps a four-column grid legible.
    assert.equal(tabletPanelWidth({ width: 1024 }).width, 960);
    // Unreadable input must not throw away the layout.
    assert.equal(tabletPanelWidth({ width: Number.NaN }).width, 1050);
  });

  it("falls back to the flyout on a display too small for a pad window", () => {
    // 768 wide is below the backend's 780 px floor, so `set_panel_width` keeps the 440 px column.
    assert.ok(tabletPanelWidth({ width: 800 }).width < 780);
  });

  it("keeps the enlarged tablet rules behind a media query", () => {
    const css = readFileSync(new URL("../src/ui/mijia-skin.css", import.meta.url), "utf8");
    const tabletStart = css.indexOf("@media (min-width: 900px)");
    assert.ok(tabletStart > 0, "the tablet tier must be gated on the viewport width");
    assert.ok(
      css.indexOf("grid-column: span 4 !important") > tabletStart,
      "the three-column reflow must not touch the 440 px flyout",
    );
    assert.ok(
      css.indexOf("font-size: 25px") > tabletStart,
      "the 25 px title belongs to the tablet tier only",
    );
    // The four-column reflow needs a wide window; it lives in a second query.
    const fourUp = css.indexOf("@media (min-width: 1060px)");
    assert.ok(fourUp > tabletStart);
    assert.ok(css.indexOf("grid-column: span 3 !important") > fourUp);
  });
});
