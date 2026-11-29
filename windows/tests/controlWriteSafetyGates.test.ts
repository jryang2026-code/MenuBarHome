import assert from "node:assert/strict";
import { setImmediate } from "node:timers/promises";
import { afterEach, beforeEach, describe, it } from "node:test";
import type { Window } from "happy-dom";

import { closeTestWindow, element, installCssEscape, mountTestWindow } from "./uiHarness.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { STORAGE_KEY } from "../src/ui/appConstants.js";
import { setLanguage } from "../src/core/i18n.js";
import { MiCloudChannelWriteBatcher } from "../src/core/miCloud/channelWriteBatcher.js";
import { MiCloudClient, type MiotPropWrite } from "../src/core/miCloud/client.js";
import type { MiotDeviceSpec } from "../src/core/miCloud/spec.js";
import { miSessionFingerprint, storeCachedXiaomiTopology } from "../src/core/pollingPolicy.js";
import { setChannelWriteBatcherForTesting, waitForSliderMailboxIdle } from "../src/ui/commandDispatch.js";
import type { SmartDevice } from "../src/core/models.js";

async function waitUntil(predicate: () => boolean, label: string, maxTicks = 300): Promise<void> {
  for (let i = 0; i < maxTicks; i += 1) {
    if (predicate()) return;
    await setImmediate();
  }
  assert.fail(`Timed out waiting for: ${label}`);
}

const mkCover = (id: string, pos: number, subtype: "window-opener" | "garage-door"): SmartDevice => ({
  id, name: id, roomId: "room", roomName: "Room", model: "ha.cover", isOnline: true, sourceBackend: "homeAssistant",
  kind: {
    kind: "cover", entityId: `cover.${id}`, subtype, positionPercent: pos, motion: "stopped", positionWritable: true,
    openDescription: null, closeDescription: null, pauseDescription: null, batteryPercent: null, faultText: null,
  },
});

let dom: Window;
beforeEach(() => {
  dom = mountTestWindow({ stubInterval: true });
  installCssEscape();
  setLanguage("zh-Hans");
  localStorage.setItem("menumijia.windows.update.v1", JSON.stringify({ lastCheckedAtMs: Date.now(), release: null }));
});
afterEach(async () => {
  setLanguage("zh-Hans");
  await closeTestWindow(dom);
});

describe("Windows control write safety gates (H-03 / H-04)", () => {
  it("H-03: screen locking after the entry check sends zero LAN and zero cloud channel writes", async () => {
    const did = "101";
    const spec: MiotDeviceSpec = {
      type: "urn:miot-spec-v2:device:outlet:0000A002:test:1",
      services: [2, 3].map((siid) => ({
        iid: siid, type: "urn:miot-spec-v2:service:outlet:00007805:test:1", actions: [],
        properties: [{ iid: 1, type: "urn:miot-spec-v2:property:on:00000006:test:1", format: "bool", access: ["read", "write"] }],
      })),
    };
    const plug: SmartDevice = {
      id: `${did}.s2`, name: "Outlet", roomId: "room", roomName: "Room", model: "test.switch.strip", isOnline: true,
      kind: { kind: "plug", switchEntityId: `miot:${did}:2`, isOn: true, powerWatts: null, energyKwh: null, childLockEntityId: null, isChildLocked: false, powerWritable: true },
    };
    let locked = false;
    let lockChecks = 0;
    const lanWrites: string[] = [];
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      configurable: true,
      value: {
        invoke: async (cmd: string) => {
          if (cmd.startsWith("miio_")) { lanWrites.push(cmd); return null; }
          if (cmd !== "is_workstation_locked") return null;
          lockChecks += 1;
          const value = locked;
          locked = true; // the screen locks right after the entry check returned "unlocked"
          return value;
        },
      },
    });
    const session = { userId: "test", cUserId: "test", region: "cn", ssecurity: "test", serviceToken: "test", passToken: "test" };
    localStorage.setItem(STORAGE_KEY, JSON.stringify({
      connectionMode: "xiaomiCloud", hasCompletedOnboarding: true, autoCheckUpdates: false,
      blockControlWhileLocked: true, miSession: session,
    }));
    const app = new MenuMijiaWindowsApp(document.querySelector<HTMLElement>("#app")!);
    app.refreshDevices = async () => {};
    app.devices = [structuredClone(plug)];
    app.specResolver.resolve = async () => spec;
    const raw = MiCloudClient.parseDeviceRecord({
      did, model: "test.switch.strip", localip: "192.168.1.42", pid: 0, token: "0123456789abcdef0123456789abcdef",
    })!;
    storeCachedXiaomiTopology(app, {
      sessionFingerprint: miSessionFingerprint(session), sourceRevision: app.sourceRevision,
      selectedHomeId: null, allDevices: [raw], allRooms: [], rawDevices: [raw], rooms: [],
      specs: {}, membersByGroup: new Map(),
    });

    const writes: MiotPropWrite[][] = [];
    const origRequest = MiCloudClient.prototype.request;
    MiCloudClient.prototype.request = async function (api: string, data: unknown): Promise<unknown> {
      if (api === "miotspec/prop/set") {
        const params = (data as { params: MiotPropWrite[] }).params;
        writes.push(params);
        return params.map((p) => ({ did: p.did, siid: p.siid, piid: p.piid, code: 0 }));
      }
      return origRequest.call(this, api, data);
    };
    setChannelWriteBatcherForTesting(app, new MiCloudChannelWriteBatcher({ sleep: async () => {} }));
    try {
      await app.executeSingleCommand(app.devices[0]!, { kind: "setSwitch", entityId: `miot:${did}:2`, isOn: false }, "关闭插座");
      await setImmediate();
      assert.ok(lockChecks >= 2, "lock is re-checked at send time");
      assert.equal(writes.length, 0, "zero cloud writes after the screen locked");
      assert.equal(lanWrites.length, 0, "zero LAN writes after the screen locked");
    } finally {
      MiCloudClient.prototype.request = origRequest;
      app.dispose();
    }
  });

  it("H-04: a queued closing write that would now open a window opener is refused at drain time", async () => {
    const executed: Array<{ entity_id: string; data: Record<string, unknown> }> = [];
    const held: Array<() => void> = [];
    let holdNext = false;
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      configurable: true,
      value: {
        invoke: async (cmd: string, args: Record<string, unknown> = {}): Promise<unknown> => {
          if (cmd === "is_workstation_locked") return false;
          if (cmd === "ha_execute") {
            executed.push(args.command as typeof executed[number]);
            if (holdNext) { holdNext = false; await new Promise<void>((r) => { held.push(r); }); }
            return null;
          }
          return cmd === "ha_snapshot" ? { areas: [], devices: [], entities: [], states: [] } : null;
        },
      },
    });
    localStorage.setItem(STORAGE_KEY, JSON.stringify({
      connectionMode: "homeAssistant", hasCompletedOnboarding: true, autoCheckUpdates: false,
      haBaseURL: "https://ha.example.test", haToken: "tok",
    }));
    const app = new MenuMijiaWindowsApp(document.querySelector<HTMLElement>("#app")!);
    app.refreshDevices = async () => {};
    app.refreshHADevices = async () => {};
    app.devices = [mkCover("win", 100, "window-opener")];
    app.expandedDeviceId = "win";
    app.render();
    await setImmediate();

    let externalPositionAfterWrite: number | null = null;
    const original = app.executeSingleCommand.bind(app);
    app.executeSingleCommand = async (...args: Parameters<typeof original>) => {
      await original(...args);
      const live = app.devices.find((d) => d.id === "win")!;
      if (externalPositionAfterWrite !== null && live.kind.kind === "cover") live.kind.positionPercent = externalPositionAfterWrite;
    };

    holdNext = true;
    let slider = element<HTMLInputElement>('[data-coverpos="win"]');
    slider.value = "80";
    slider.dispatchEvent(new Event("change", { bubbles: true }));
    await waitUntil(() => executed.length === 1 && held.length === 1, "80% (closing) write in flight");

    app.render();
    slider = element<HTMLInputElement>('[data-coverpos="win"]');
    slider.value = "50";
    slider.dispatchEvent(new Event("change", { bubbles: true }));
    await setImmediate();
    assert.equal(executed.length, 1, "50% is queued behind the in-flight write");

    // An external controller closes the window to 20%; the refresh lands right after the
    // in-flight write settles and before the queued 50% drains.
    externalPositionAfterWrite = 20;
    held.shift()!();
    await waitForSliderMailboxIdle(app, "win.coverpos");

    assert.deepEqual(executed.map((c) => c.data.position), [80], "no unconfirmed opening write is sent");
    assert.match(app.replyBanner?.text ?? "", /会打开/);
    app.dispose();
  });

  it("H-04: a cover refresh landing during the async lock check still refuses an unconfirmed opening write", async () => {
    const executed: Array<{ entity_id: string; data: Record<string, unknown> }> = [];
    let moveDuringLockCheck: (() => void) | null = null;
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      configurable: true,
      value: {
        invoke: async (cmd: string, args: Record<string, unknown> = {}): Promise<unknown> => {
          if (cmd === "is_workstation_locked") {
            const move = moveDuringLockCheck;
            moveDuringLockCheck = null;
            move?.();
            return false;
          }
          if (cmd === "ha_execute") {
            executed.push(args.command as typeof executed[number]);
            return null;
          }
          return cmd === "ha_snapshot" ? { areas: [], devices: [], entities: [], states: [] } : null;
        },
      },
    });
    localStorage.setItem(STORAGE_KEY, JSON.stringify({
      connectionMode: "homeAssistant", hasCompletedOnboarding: true, autoCheckUpdates: false,
      haBaseURL: "https://ha.example.test", haToken: "tok", blockControlWhileLocked: true,
    }));
    const app = new MenuMijiaWindowsApp(document.querySelector<HTMLElement>("#app")!);
    app.refreshDevices = async () => {};
    app.refreshHADevices = async () => {};
    app.devices = [mkCover("win", 100, "window-opener")];
    app.expandedDeviceId = "win";
    app.render();
    await setImmediate();

    let revalidatedBeforeLockCheck = false;
    const original = app.executeSingleCommand.bind(app);
    app.executeSingleCommand = async (...args: Parameters<typeof original>) => {
      // The drain's own pre-check already passed (100% -> 50% closes); the refresh lands now.
      revalidatedBeforeLockCheck = true;
      moveDuringLockCheck = () => {
        const live = app.devices.find((d) => d.id === "win")!;
        if (live.kind.kind === "cover") live.kind.positionPercent = 20;
      };
      await original(...args);
    };

    const slider = element<HTMLInputElement>('[data-coverpos="win"]');
    slider.value = "50";
    slider.dispatchEvent(new Event("change", { bubbles: true }));
    await waitForSliderMailboxIdle(app, "win.coverpos");

    assert.equal(revalidatedBeforeLockCheck, true);
    assert.equal(moveDuringLockCheck, null, "the refresh landed during the lock check");
    assert.deepEqual(executed, [], "no unconfirmed opening write is sent");
    assert.match(app.replyBanner?.text ?? "", /会打开/);
    app.dispose();
  });

  it("H-04: a cover refresh landing during the send-time lock check refuses the opening write at beforeSend", async () => {
    const executed: Array<{ entity_id: string; data: Record<string, unknown> }> = [];
    let lockChecks = 0;
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      configurable: true,
      value: {
        invoke: async (cmd: string, args: Record<string, unknown> = {}): Promise<unknown> => {
          if (cmd === "is_workstation_locked") {
            lockChecks += 1;
            if (lockChecks === 2) {
              // The entry checks passed (100% -> 50% closes); the refresh lands during the
              // provider's send-time lock check, after the entry-side revalidation.
              const live = app.devices.find((d) => d.id === "win")!;
              if (live.kind.kind === "cover") live.kind.positionPercent = 20;
            }
            return false;
          }
          if (cmd === "ha_execute") {
            executed.push(args.command as typeof executed[number]);
            return null;
          }
          return cmd === "ha_snapshot" ? { areas: [], devices: [], entities: [], states: [] } : null;
        },
      },
    });
    localStorage.setItem(STORAGE_KEY, JSON.stringify({
      connectionMode: "homeAssistant", hasCompletedOnboarding: true, autoCheckUpdates: false,
      haBaseURL: "https://ha.example.test", haToken: "tok", blockControlWhileLocked: true,
    }));
    const app = new MenuMijiaWindowsApp(document.querySelector<HTMLElement>("#app")!);
    app.refreshDevices = async () => {};
    app.refreshHADevices = async () => {};
    app.devices = [mkCover("win", 100, "window-opener")];
    app.expandedDeviceId = "win";
    app.render();
    await setImmediate();

    const slider = element<HTMLInputElement>('[data-coverpos="win"]');
    slider.value = "50";
    slider.dispatchEvent(new Event("change", { bubbles: true }));
    await waitForSliderMailboxIdle(app, "win.coverpos");

    assert.ok(lockChecks >= 2, "the provider re-checked the lock right before the send");
    assert.deepEqual(executed, [], "no unconfirmed opening write is sent");
    assert.match(app.replyBanner?.text ?? "", /会打开/);
    app.dispose();
  });
});
