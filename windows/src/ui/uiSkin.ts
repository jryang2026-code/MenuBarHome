/**
 * Visual skin (视觉皮肤): the panel's look-and-feel layer, independent of the structural
 * `panelTheme` profile. `mijia` mirrors the Xiaomi Mijia / HyperOS home-screen language
 * (flat cards on a light page, category-tinted squircle icon tiles, #FF6900 brand accent);
 * `classic` keeps the original Windows 11 Fluent glass look.
 *
 * Stored under the Windows-style `menumijia.windows.*.v1` key space so a downgrade to a build
 * without this module simply falls back to the default skin instead of failing to parse settings.
 */

import type { MenuMijiaWindowsApp } from "./app.js";
import { tr3 } from "../core/i18n.js";

export const UI_SKINS = ["mijia", "classic"] as const;
export type UiSkin = (typeof UI_SKINS)[number];
export const DEFAULT_UI_SKIN: UiSkin = "mijia";

export const UI_SKIN_STORAGE_KEY = "menumijia.windows.uiSkin.v1";

interface StorageLike {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
  removeItem(key: string): void;
}

function defaultStorage(): StorageLike | null {
  try {
    return typeof localStorage === "undefined" ? null : localStorage;
  } catch {
    return null;
  }
}

export function normalizeUiSkin(raw?: unknown): UiSkin {
  return raw === "classic" ? "classic" : DEFAULT_UI_SKIN;
}

/** Unreadable or absent storage keeps the Mijia skin: new installs should look like Mijia. */
export function readUiSkin(storage: StorageLike | null = defaultStorage()): UiSkin {
  try {
    return normalizeUiSkin(storage?.getItem(UI_SKIN_STORAGE_KEY) ?? undefined);
  } catch {
    return DEFAULT_UI_SKIN;
  }
}

export function writeUiSkin(skin: UiSkin, storage: StorageLike | null = defaultStorage()): void {
  try {
    if (!storage) return;
    if (skin === DEFAULT_UI_SKIN) storage.removeItem(UI_SKIN_STORAGE_KEY);
    else storage.setItem(UI_SKIN_STORAGE_KEY, skin);
  } catch {
    // Private-mode storage failures must not take the panel down.
  }
}

export function uiSkinTitle(skin: UiSkin): string {
  return skin === "classic" ? tr3("经典", "經典", "Classic") : tr3("米家", "米家", "Mijia");
}

export function uiSkinSummary(skin: UiSkin): string {
  return skin === "classic"
    ? tr3("Windows 11 半透明面板，原始外观", "Windows 11 半透明面板，原始外觀", "Windows 11 translucent panel")
    : tr3("米家 App 风格的白色卡片与橙色主色", "米家 App 風格的白色卡片與橙色主色", "Mijia-style white cards with orange accent");
}

/** Applies the skin to the panel root so `mijia-skin.css` can scope every override. */
export function applyUiSkin(host: MenuMijiaWindowsApp): UiSkin {
  const skin = readUiSkin();
  host.root.dataset.skin = skin;
  return skin;
}
