export const STORAGE_KEY = "menumijia.windows.settings.v2";
// The #52 language/unit preferences live inside the one settings blob above, so a save writes them
// atomically with the rest; `i18n.ts` and `temperature.ts` expose matching standalone keys for tools.
export const LEGACY_STORAGE_KEY = "menumijia.windows.settings.v1";
// Bump when a cached device shape needs a one-time migration on load (#148).
export const CACHED_DEVICES_VERSION = 1;

/**
 * Panel timings a user is told about (Nit-6, #293), so the guide's copy and the controls that
 * enforce them cannot drift. `ALL_OFF_HOLD_MS` mirrors macOS `allOffHoldSeconds`; the undo banner
 * keeps its control up for 10s, or 15s once three devices change (macOS `undoBannerSeconds`).
 */
export const ALL_OFF_HOLD_MS = 600;
export const UNDO_BANNER_SECONDS = 10;
export const UNDO_BANNER_SECONDS_MULTI = 15;
export const UNDO_BANNER_MULTI_DEVICE_THRESHOLD = 3;

// Injected at build time by vite.config.ts from the repository's VERSION file (#39).
export const APP_VERSION =
  typeof __APP_VERSION__ === "string" && __APP_VERSION__.trim() !== "" ? __APP_VERSION__.trim() : "0.0.0";

// Crisp Fluent 2 / Segoe Fluent vector icons (zero Windows emojis)
export const SF_ICONS = {
  houseFill: `<svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><path d="M10.55 2.42a.8.8 0 00-1.1 0L3.2 8.3a.8.8 0 00-.25.58V16a1.5 1.5 0 001.5 1.5h3.3a.75.75 0 00.75-.75v-3.5a.75.75 0 01.75-.75h1.5a.75.75 0 01.75.75v3.5c0 .41.34.75.75.75h3.3A1.5 1.5 0 0017.05 16V8.88a.8.8 0 00-.25-.58l-6.25-5.88z"/></svg>`,
  lightbulbFill: `<svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><path d="M10 2a5.8 5.8 0 00-3.7 10.27c.98.82 1.7 1.73 1.7 2.73v.5a2 2 0 004 0V15c0-1 .72-1.91 1.7-2.73A5.8 5.8 0 0010 2zm-1.5 15.5h3a.5.5 0 010 1h-3a.5.5 0 010-1z"/></svg>`,
  snowflake: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M10 2.2v15.6M2.2 10h15.6M4.9 4.9l10.2 10.2M15.1 4.9L4.9 15.1M10 4.6L8.2 2.8M10 4.6l1.8-1.8M10 15.4l-1.8 1.8M10 15.4l1.8 1.8"/></svg>`,
  fanbladesFill: `<svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><path d="M10 8.2a1.8 1.8 0 100 3.6 1.8 1.8 0 000-3.6zm.5-6.2c-2.2 0-3.6 1.8-2.9 3.9.3.8.8 1.5 1.5 1.9.3-.2.6-.3.9-.3.7 0 1.3.4 1.6 1 .8-.6 1.4-1.7 1.4-3.1C13 3.4 11.9 2 10.5 2zm7.5 8.5c0-2.2-1.8-3.6-3.9-2.9-.8.3-1.5.8-1.9 1.5.2.3.3.6.3.9 0 .7-.4 1.3-1 1.6.6.8 1.7 1.4 3.1 1.4 2 0 3.4-1.1 3.4-2.5zM9.5 18c2.2 0 3.6-1.8 2.9-3.9-.3-.8-.8-1.5-1.5-1.9-.3.2-.6.3-.9.3-.7 0-1.3-.4-1.6-1-.8.6-1.4 1.7-1.4 3.1 0 2 1.1 3.4 2.5 3.4zM2 9.5c0 2.2 1.8 3.6 3.9 2.9.8-.3 1.5-.8 1.9-1.5-.2-.3-.3-.6-.3-.9 0-.7.4-1.3 1-1.6-.6-.8-1.7-1.4-3.1-1.4-2 0-3.4 1.1-3.4 2.5z"/></svg>`,
  powerplugFill: `<svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><path d="M7 2.5a.75.75 0 01.75.75V6h4.5V3.25a.75.75 0 011.5 0V6h.75A1.5 1.5 0 0116 7.5v2a6 6 0 01-5.25 5.95v2.05a.75.75 0 01-1.5 0v-2.05A6 6 0 014 9.5v-2A1.5 1.5 0 015.5 6h.75V3.25A.75.75 0 017 2.5z"/></svg>`,
  sparkles: `<svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><path d="M10.7 2.5a.55.55 0 00-1 0L8.2 6.2a2.1 2.1 0 01-1.2 1.2L3.3 8.9a.55.55 0 000 1l3.7 1.5c.5.2 1 .7 1.2 1.2l1.5 3.7a.55.55 0 001 0l1.5-3.7c.2-.5.7-1 1.2-1.2l3.7-1.5a.55.55 0 000-1l-3.7-1.5a2.1 2.1 0 01-1.2-1.2L10.7 2.5zM15.8 13.2a.4.4 0 00-.7 0l-.6 1.4-.4.4-1.4.6a.4.4 0 000 .7l1.4.6.4.4.6 1.4a.4.4 0 00.7 0l.6-1.4.4-.4 1.4-.6a.4.4 0 000-.7l-1.4-.6-.4-.4-.6-1.4z"/></svg>`,
  speakerFill: `<svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><path d="M6 2.5A1.5 1.5 0 004.5 4v12A1.5 1.5 0 006 17.5h8a1.5 1.5 0 001.5-1.5V4A1.5 1.5 0 0014 2.5H6zm4 2a1.25 1.25 0 110 2.5 1.25 1.25 0 010-2.5zm0 4a3.5 3.5 0 110 7 3.5 3.5 0 010-7zm0 2a1.5 1.5 0 100 3 1.5 1.5 0 000-3z"/></svg>`,
  sensorFill: `<svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><path d="M10 3a2.5 2.5 0 00-2.5 2.5v6.085a4 4 0 105 0V5.5A2.5 2.5 0 0010 3zm0 1.5a1 1 0 011 1v6.6a.75.75 0 00.32.614 2.5 2.5 0 11-2.64 0 .75.75 0 00.32-.614V5.5a1 1 0 011-1z"/></svg>`,
  micFill: `<svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><path d="M10 2.5a2.75 2.75 0 00-2.75 2.75v4.5a2.75 2.75 0 005.5 0v-4.5A2.75 2.75 0 0010 2.5zM5.25 9.25a.75.75 0 00-1.5 0 6.25 6.25 0 005.5 6.205V17.5h-2a.75.75 0 000 1.5h5.5a.75.75 0 000-1.5h-2v-2.045a6.25 6.25 0 005.5-6.205.75.75 0 00-1.5 0 4.75 4.75 0 11-9.5 0z"/></svg>`,
  arrowClockwise: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.65" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M16.5 4.5v4h-4"/><path d="M15.8 12.8a6.2 6.2 0 11-1.3-6.6L16.5 8.5"/></svg>`,
  sliderHorizontal: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" aria-hidden="true"><path d="M3 5.5h9M15 5.5h2M3 10h3M9 10h8M3 14.5h7M13 14.5h4"/><circle cx="13.5" cy="5.5" r="1.5" fill="currentColor"/><circle cx="7.5" cy="10" r="1.5" fill="currentColor"/><circle cx="11.5" cy="14.5" r="1.5" fill="currentColor"/></svg>`,
  power: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" aria-hidden="true"><path d="M10 2.8v6.4M6.1 4.8a6.2 6.2 0 107.8 0"/></svg>`,
  chevronRight: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M7.5 4.75L12.75 10 7.5 15.25"/></svg>`,
  chevronLeft: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M11.75 4.75L6.5 10l5.25 5.25M7 10h7.5"/></svg>`,
  chevronDown: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 7.5L10 12.5 15 7.5"/></svg>`,
  chevronUp: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12.5L10 7.5 15 12.5"/></svg>`,
  search: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.65" stroke-linecap="round" aria-hidden="true"><circle cx="9" cy="9" r="5.25"/><path d="M13 13l3.8 3.8"/></svg>`,
  clock: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="10" cy="10" r="6.8"/><path d="M10 6.2v4l2.7 1.7"/></svg>`,
  sunMaxFill: `<svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><circle cx="10" cy="10" r="3.5"/><path stroke="currentColor" stroke-width="1.6" stroke-linecap="round" d="M10 2.2v2M10 15.8v2M2.2 10h2M15.8 10h2M4.48 4.48l1.42 1.42M14.1 14.1l1.42 1.42M15.52 4.48L14.1 5.9M5.9 14.1l-1.42 1.42"/></svg>`,
  moonStarsFill: `<svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><path d="M14.9 13.3A6.5 6.5 0 017.7 4.1a.6.6 0 00-.78-.75 7.2 7.2 0 108.73 9.73.6.6 0 00-.75-.78z"/></svg>`,
  boltFill: `<svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><path d="M11.3 1.9L4.6 10.6a.6.6 0 00.48.96H9.5l-.8 6.54a.5.5 0 00.89.36l6.7-8.7a.6.6 0 00-.48-.96H11.4l.79-6.54a.5.5 0 00-.89-.36z"/></svg>`,
  grid2x2: `<svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><rect x="3" y="3" width="6" height="6" rx="1.4"/><rect x="11" y="3" width="6" height="6" rx="1.4"/><rect x="3" y="11" width="6" height="6" rx="1.4"/><rect x="11" y="11" width="6" height="6" rx="1.4"/></svg>`,
  grid1x2: `<svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><rect x="3" y="3.5" width="14" height="5.2" rx="1.4"/><rect x="3" y="11.3" width="14" height="5.2" rx="1.4"/></svg>`,
  filter: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.65" stroke-linejoin="round" aria-hidden="true"><path d="M3 4h14l-5.5 6.4v4.7l-3 1.6v-6.3z"/></svg>`,
  pencil: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.65" stroke-linejoin="round" aria-hidden="true"><path d="m13.7 3.4 2.9 2.9-8.9 8.9-4 1.1 1.1-4zM11.9 5.2l2.9 2.9"/></svg>`,
  wifi: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.65" stroke-linecap="round" aria-hidden="true"><path d="M4.2 8.7a8.2 8.2 0 0111.6 0"/><path d="M6.6 11.3a4.8 4.8 0 016.8 0"/><circle cx="10" cy="14.6" r="1.15" fill="currentColor" stroke="none"/></svg>`,
  wifiSlash: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.65" stroke-linecap="round" aria-hidden="true"><path d="M4.2 8.7a8.2 8.2 0 0111.6 0"/><path d="M6.6 11.3a4.8 4.8 0 016.8 0"/><circle cx="10" cy="14.6" r="1.15" fill="currentColor" stroke="none"/><path d="M4.4 4.4l11.2 11.2"/></svg>`,
  qrcode: `<svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><path d="M3 3h6v6H3V3zm1.5 1.5v3h3v-3h-3zM11 3h6v6h-6V3zm1.5 1.5v3h3v-3h-3zM3 11h6v6H3v-6zm1.5 1.5v3h3v-3h-3zM11 11h2.5v2.5H11V11zm3.5 0H17v2.5h-2.5V11zM11 14.5h2.5V17H11v-2.5zm3.5 0H17V17h-2.5v-2.5z"/></svg>`,
  xmark: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" aria-hidden="true"><path d="M5.5 5.5l9 9M14.5 5.5l-9 9"/></svg>`,
  arrowUpCircle: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.65" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M4.5 10h11M11 5.5L15.5 10 11 14.5"/></svg>`,
  videoFill: `<svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><path d="M3 5a2 2 0 012-2h7a2 2 0 012 2v1.8l3.1-1.85A.75.75 0 0118.25 5.6v8.8a.75.75 0 01-1.15.65L14 13.2V15a2 2 0 01-2 2H5a2 2 0 01-2-2V5z"/></svg>`,
  dropFill: `<svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><path d="M10 2.4c3.2 3.5 5.5 6.3 5.5 8.9a5.5 5.5 0 11-11 0c0-2.6 2.3-5.4 5.5-8.9z"/></svg>`,
  batteryFull: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.4" aria-hidden="true"><rect x="1.7" y="6" width="13" height="8" rx="2"/><path stroke-linecap="round" d="M16.8 8.4v3.2"/><rect x="3.7" y="8" width="9" height="4" rx="1" fill="currentColor" stroke="none"/></svg>`,
  batteryLow: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.4" aria-hidden="true"><rect x="1.7" y="6" width="13" height="8" rx="2"/><path stroke-linecap="round" d="M16.8 8.4v3.2"/><rect x="3.7" y="8" width="2.6" height="4" rx="1" fill="currentColor" stroke="none"/></svg>`,
  flameFill: `<svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><path d="M10 2.1c.55 2.3.5 4.2-.2 5.9-.32.76-.8 1.28-1.45 1.9-.4-.75-.53-1.5-.4-2.4-1.35 1.2-2.2 2.3-2.6 3.4a5.7 5.7 0 00-.35 2 5.1 5.1 0 0010.2 0c0-1.6-.5-3.05-1.5-4.35-1.3-1.7-3.1-3.3-3.7-6.45z"/></svg>`,
  speakerSlash: `<svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><path d="M3.6 7.4h2.5l3.8-3.2a.8.8 0 011.3.62v10.36a.8.8 0 01-1.3.62L6.1 12.6H3.6a1.1 1.1 0 01-1.1-1.1V8.5a1.1 1.1 0 011.1-1.1z"/><path fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" d="M12.6 8.1l4.2 3.8M16.8 8.1l-4.2 3.8"/></svg>`,
  speakerWave: `<svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><path d="M3.6 7.4h2.5l3.8-3.2a.8.8 0 011.3.62v10.36a.8.8 0 01-1.3.62L6.1 12.6H3.6a1.1 1.1 0 01-1.1-1.1V8.5a1.1 1.1 0 011.1-1.1z"/><path fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" d="M12.8 7.6a3.4 3.4 0 010 4.8M15.2 5.4a6.6 6.6 0 010 9.2"/></svg>`,
  link: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.65" stroke-linecap="round" aria-hidden="true"><path d="M8.4 11.6a3.1 3.1 0 010-4.4l2.5-2.5a3.1 3.1 0 014.4 4.4l-1.3 1.3"/><path d="M11.6 8.4a3.1 3.1 0 010 4.4l-2.5 2.5a3.1 3.1 0 01-4.4-4.4l1.3-1.3"/></svg>`,
  checkmarkCircleFill: `<svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><path d="M10 2a8 8 0 100 16 8 8 0 000-16zm3.6 5.42a.75.75 0 00-1.06-1.06L9 9.9 7.46 8.36a.75.75 0 10-1.06 1.06l2.07 2.07a.75.75 0 001.06 0l4.07-4.07z"/></svg>`,
  exclamationTriangleFill: `<svg viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><path d="M9.13 2.98a1 1 0 011.74 0l7.1 12.6A1 1 0 0117.1 17H2.9a1 1 0 01-.87-1.5l7.1-12.52zM10 6.4a.8.8 0 00-.8.8v3.7a.8.8 0 001.6 0V7.2a.8.8 0 00-.8-.8zm0 6.15a.95.95 0 100 1.9.95.95 0 000-1.9z"/></svg>`,
  blindsHorizontal: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.55" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3 4h14M4.5 4v11.5M9.2 4v9.5M10.8 4v9.5M15.5 4v11.5M4.5 8h4.7M10.8 8h4.7M4.5 11.5h4.7M10.8 11.5h4.7"/></svg>`,
  washer: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.55" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3.5" y="2.5" width="13" height="15" rx="2.2"/><path d="M3.5 6.5h13M6.5 4.5h2"/><circle cx="10" cy="12" r="3.2"/></svg>`,
  switchToggle: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.55" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="2.5" y="5.5" width="15" height="9" rx="4.5"/><circle cx="13" cy="10" r="2.3" fill="currentColor" stroke="none"/></svg>`,
  arrowUpArrowDown: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.65" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M6.8 15.5V4.5M6.8 4.5L4.2 7.1M6.8 4.5l2.6 2.6M13.2 4.5v11M13.2 15.5l-2.6-2.6M13.2 15.5l2.6-2.6"/></svg>`,
  globe: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="10" cy="10" r="7.2"/><ellipse cx="10" cy="10" rx="3.4" ry="7.2"/><path d="M3.2 10h13.6M4.3 6.5h11.4M4.3 13.5h11.4"/></svg>`,
  shieldCheck: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M10 2.6l6 2.4v4.4c0 4.1-2.5 7-6 8.3-3.5-1.3-6-4.2-6-8.3V5l6-2.4z"/><path d="M7.3 10.2l1.8 1.8 3.6-3.8"/></svg>`,
  activityPulse: `<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.65" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M2.5 10.5h3l2.1-4.8 3.2 8.8 2.2-4h4.5"/></svg>`,
};

/** Demo home, materialised per language so the preview text follows the UI (#52). */
