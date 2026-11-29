import type { TileSize } from "./panelPrefs.js";

export const PANEL_THEMES = ["classic"] as const;
export type PanelTheme = (typeof PANEL_THEMES)[number];
export const DEFAULT_PANEL_THEME: PanelTheme = "classic";

export type PanelShellLayout = "unifiedPopover";
export type DrawerPresentation = "inlineAccordion";
export type TileChromeStyle = "classicBento";
export type SliderChromeStyle = "liquidGlassPill";
export type TabIndicatorStyle = "glassCapsule";
export type MotionFamily = "appleSpring";

export interface PanelThemeProfile {
  readonly id: PanelTheme;
  readonly mainWidthPx: 440;
  readonly panelInsetPx: 16;
  readonly windowWidthPx: 472;
  readonly flyoutRadiusPx: 22;
  readonly shellLayout: PanelShellLayout;
  readonly drawerPresentation: DrawerPresentation;
  readonly tileChrome: TileChromeStyle;
  readonly sliderChrome: SliderChromeStyle;
  readonly tabIndicator: TabIndicatorStyle;
  readonly motionFamily: MotionFamily;
}

export const PANEL_THEME_PROFILES: Readonly<Record<PanelTheme, PanelThemeProfile>> = {
  classic: {
    id: "classic",
    mainWidthPx: 440,
    panelInsetPx: 16,
    windowWidthPx: 472,
    flyoutRadiusPx: 22,
    shellLayout: "unifiedPopover",
    drawerPresentation: "inlineAccordion",
    tileChrome: "classicBento",
    sliderChrome: "liquidGlassPill",
    tabIndicator: "glassCapsule",
    motionFamily: "appleSpring",
  },
};

/** Legacy stored `"fluent"` or unknown values all converge onto `"classic"` without errors. */
export function normalizePanelTheme(_raw?: unknown): PanelTheme {
  return "classic";
}

export function getPanelThemeProfile(_theme?: PanelTheme): PanelThemeProfile {
  return PANEL_THEME_PROFILES.classic;
}

export type TileRenderMode =
  | "smallOrb"
  | "bentoCard"
  | "bentoHero"
  | "bentoFull";

export interface ResolvedTilePresentation {
  readonly mode: TileRenderMode;
  readonly cssColumnSpan: 3 | 6 | 12;
  readonly cssRowSpan: 1 | 2;
  readonly spansFullRow: boolean;
}

export function resolveTilePresentation(input: {
  readonly size: Exclude<TileSize, "auto">;
  readonly isExpanded: boolean;
  readonly isCompactGridMode?: boolean;
}): ResolvedTilePresentation {
  const isCompactGridMode = input.isCompactGridMode ?? true;
  if (!input.isExpanded && input.size === "small") {
    return { mode: "smallOrb", cssColumnSpan: 3, cssRowSpan: 1, spansFullRow: false };
  }
  if (input.isExpanded || !isCompactGridMode || input.size === "full" || input.size === "panel") {
    return { mode: "bentoFull", cssColumnSpan: 12, cssRowSpan: 1, spansFullRow: true };
  }
  if (input.size === "hero") {
    return { mode: "bentoHero", cssColumnSpan: 6, cssRowSpan: 2, spansFullRow: false };
  }
  return { mode: "bentoCard", cssColumnSpan: 6, cssRowSpan: 1, spansFullRow: false };
}

export function nextSizeForTheme(
  current: Exclude<TileSize, "auto">,
): Exclude<TileSize, "auto"> {
  switch (current) {
    case "small": return "half";
    case "half": return "hero";
    case "hero": return "full";
    case "full": return "panel";
    case "panel": return "small";
  }
}
