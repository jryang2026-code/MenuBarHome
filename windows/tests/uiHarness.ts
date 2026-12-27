import assert from "node:assert/strict";
import { setImmediate } from "node:timers/promises";
import { Window } from "happy-dom";
import { homeAssistantIdentity } from "../src/core/homeAssistant.js";
import { miCloudRateLimiter } from "../src/core/miCloud/rateLimiter.js";
import type { SmartDevice } from "../src/core/models.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { STORAGE_KEY } from "../src/ui/appConstants.js";
import { installWindow } from "./dom.js";

export function element<T extends Element = HTMLElement>(selector: string): T {
  const found = document.querySelector<T>(selector);
  assert.ok(found, `Missing control ${selector}`);
  return found;
}

export function field<T extends HTMLInputElement | HTMLSelectElement | HTMLTextAreaElement = HTMLInputElement>(
  selector: string,
): T {
  return element<T>(selector);
}

export async function clickElement(selector: string): Promise<void> {
  element(selector).click();
  await setImmediate();
}

export function typeIntoField(selector: string, value: string): void {
  const input = field(selector);
  input.value = value;
  input.dispatchEvent(new window.Event("input", { bubbles: true }));
}

export function toggleCheckbox(selector: string, checked: boolean): void {
  const input = field<HTMLInputElement>(selector);
  input.checked = checked;
  input.dispatchEvent(new window.Event("change", { bubbles: true }));
}

export async function flushAsync(rounds = 6): Promise<void> {
  for (let i = 0; i < rounds; i += 1) {
    await setImmediate();
  }
}

export async function waitForCondition(
  ready: () => boolean,
  message = "Timed out waiting for condition",
  timeoutMs = 2_000,
): Promise<void> {
  const deadline = performance.now() + timeoutMs;
  let attempts = 0;
  while (!ready()) {
    if (performance.now() >= deadline) assert.fail(message);
    attempts += 1;
    if (attempts <= 4) {
      await setImmediate();
    } else {
      await new Promise((resolve) => setTimeout(resolve, 5));
    }
  }
}

export interface Deferred<T = void> {
  readonly promise: Promise<T>;
  resolve: (value: T | PromiseLike<T>) => void;
  reject: (reason?: unknown) => void;
}

export function deferred<T = void>(): Deferred<T> {
  let resolve!: (value: T | PromiseLike<T>) => void;
  let reject!: (reason?: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

export function suppressDailyUpdateCheck(): void {
  localStorage.setItem(
    "menumijia.windows.update.v1",
    JSON.stringify({ lastCheckedAtMs: Date.now(), release: null }),
  );
}

export function startDemoApp(extraSettings: Record<string, unknown> = {}): MenuMijiaWindowsApp {
  localStorage.setItem(
    STORAGE_KEY,
    JSON.stringify({
      connectionMode: "demo",
      hasCompletedOnboarding: true,
      ...extraSettings,
    }),
  );
  return new MenuMijiaWindowsApp(element("#app"));
}

export function createCloudTestApp(extraSettings: Record<string, unknown> = {}): MenuMijiaWindowsApp {
  const { connectionMode, ...restSettings } = extraSettings;
  localStorage.setItem(
    STORAGE_KEY,
    JSON.stringify({
      connectionMode: "demo",
      hasCompletedOnboarding: true,
      interfaceLanguage: "zh-Hans",
      selectedHomeId: "home-main",
      ...restSettings,
    }),
  );
  const app = new MenuMijiaWindowsApp(element("#app"));
  app.refreshDevices = async () => {};
  app.refreshHADevices = async () => {};
  app.settings.connectionMode =
    (connectionMode as "xiaomiCloud" | "homeAssistant" | "demo" | undefined) ?? "xiaomiCloud";
  if (app.settings.connectionMode === "xiaomiCloud" && !extraSettings.miSession) {
    app.settings.miSession = {
      userId: "90001234",
      cUserId: "",
      ssecurity: "AQIDBAUGBwgJCgsMDQ4PEA==",
      serviceToken: "tok-session-1",
      passToken: "",
      region: "cn",
    };
  }
  app.cloudValuesStale = false;
  return app;
}

export interface MountedHAApp {
  readonly app: MenuMijiaWindowsApp;
  readonly serviceCalls: Array<{
    domain: string;
    service: string;
    entity_id: string;
    data: Record<string, unknown>;
  }>;
}

export async function mountHADevices(
  devices: SmartDevice[],
  extraSettings: Record<string, unknown> = {},
): Promise<MountedHAApp> {
  const haBaseURL = "https://ha.example.test";
  const haToken = "test-ha-token";
  const serviceCalls: MountedHAApp["serviceCalls"] = [];
  const invoke = async (command: string, args: Record<string, unknown> = {}): Promise<unknown> => {
    if (command === "ha_execute") {
      serviceCalls.push(
        args.command as {
          domain: string;
          service: string;
          entity_id: string;
          data: Record<string, unknown>;
        },
      );
      return null;
    }
    if (command === "ha_snapshot") {
      return { areas: [], devices: [], entities: [], states: [] };
    }
    return undefined;
  };
  Object.defineProperty(window, "__TAURI_INTERNALS__", { value: { invoke }, configurable: true });
  localStorage.setItem(
    STORAGE_KEY,
    JSON.stringify({
      connectionMode: "homeAssistant",
      hasCompletedOnboarding: true,
      haBaseURL,
      cachedHAHome: {
        identity: homeAssistantIdentity(haBaseURL, haToken),
        home: { devices, scenes: [], environmentReadings: [] },
      },
      ...extraSettings,
    }),
  );
  const app = new MenuMijiaWindowsApp(element("#app"));
  app.refreshDevices = async () => {};
  app.refreshHADevices = async () => {};
  await setImmediate();
  await setImmediate();
  app.settings.haToken = haToken;
  app.devices = structuredClone(devices);
  app.render();
  await setImmediate();
  return { app, serviceCalls };
}

let previousGlobalFetch: typeof globalThis.fetch | undefined;

function unstubbedFetchGuard(input: RequestInfo | URL): Promise<Response> {
  const target = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
  return Promise.reject(
    new Error(`Unstubbed network fetch in UI test (${target}); stub __TAURI_INTERNALS__.invoke or fetch`),
  );
}

/** Focus starts on, so a guard does not follow happy-dom's default `hasFocus()`.
 * `stubInterval` replaces `setInterval` so `startTimerLoop` cannot fire.
 * Live `fetch` is rejected by default so a missing `__TAURI_INTERNALS__` stub fails in 1 ms instead of
 * polling a real cloud endpoint for minutes.
 */
export function mountTestWindow(options?: { stubInterval?: boolean; allowNetworkFetch?: boolean }): Window {
  const dom = new Window({ url: "http://localhost/" });
  previousGlobalFetch = globalThis.fetch;
  installWindow(dom);
  if (!options?.allowNetworkFetch) {
    Object.defineProperty(dom, "fetch", { value: unstubbedFetchGuard, configurable: true, writable: true });
    Object.defineProperty(globalThis, "fetch", { value: unstubbedFetchGuard, configurable: true, writable: true });
  }
  Object.defineProperty(dom.navigator, "languages", { value: ["zh-CN", "zh"], configurable: true });
  Object.defineProperty(dom.navigator, "language", { value: "zh-CN", configurable: true });
  document.body.innerHTML = '<div id="app"></div>';
  if (options?.stubInterval !== false) {
    Object.defineProperty(dom, "setInterval", { value: () => 0, configurable: true });
  }
  setWindowFocused(true);
  return dom;
}

export async function closeTestWindow(dom: Window): Promise<void> {
  try {
    dom.dispatchEvent(new dom.Event("pagehide"));
    dom.document.body.innerHTML = "";
    dom.document.head.innerHTML = "";
  } catch {
  }
  // `dom.close()` is a no-op on a window no script opened; only this releases it from happy-dom's frame map.
  await dom.happyDOM.close();
  await miCloudRateLimiter.clear();
  if (previousGlobalFetch !== undefined) {
    Object.defineProperty(globalThis, "fetch", { value: previousGlobalFetch, configurable: true, writable: true });
    previousGlobalFetch = undefined;
  }
}

export function setWindowFocused(focused: boolean): () => void {
  const previous = document.hasFocus.bind(document);
  document.hasFocus = () => focused;
  return () => {
    document.hasFocus = previous;
  };
}

/** happy-dom has no `CSS.escape`, which the layout gestures use to build tile selectors. */
export function installCssEscape(): () => void {
  Object.defineProperty(globalThis, "CSS", {
    value: { escape: (value: string) => value },
    configurable: true,
  });
  return () => Reflect.deleteProperty(globalThis, "CSS");
}
