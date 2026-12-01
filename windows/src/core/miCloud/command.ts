import type { DeviceCommand } from "../models.js";
import type { MiotActionCall, MiotPropWrite } from "./client.js";
import {
  hvacModeFromDescription,
  isMainsBreaker,
  miotShortName,
  parseMiotActionAddress,
  parseMiotAddress,
  type MiotDeviceSpec,
  type MiotProperty,
  type MiotService,
} from "./spec.js";
import { rawFromPercent } from "./percentScale.js";
import { isSpeakerTextAction, mapSpeakerActionInputs } from "./speakerActions.js";
import { isTvRemoteKey, MIOT_REMOTE_ACTION_NAMES, TV_REMOTE_SERVICE_NAMES } from "../mediaPlayback.js";
import { APPLIANCE_SERVICE_NAMES, coverSubtype } from "./synthesis.js";

export type MiotWrite =
  | { readonly kind: "setProps"; readonly writes: readonly MiotPropWrite[] }
  | { readonly kind: "action"; readonly call: MiotActionCall };

function normalizeZero(n: number): number {
  return Object.is(n, -0) ? 0 : n;
}

function coercePropValue(prop: MiotProperty, val: number): number {
  const rawLo = prop.valueRange && prop.valueRange.length >= 2 ? prop.valueRange[0] : undefined;
  const rawHi = prop.valueRange && prop.valueRange.length >= 2 ? prop.valueRange[1] : undefined;
  const bounds =
    rawLo !== undefined &&
    rawHi !== undefined &&
    Number.isFinite(rawLo) &&
    Number.isFinite(rawHi) &&
    rawLo <= rawHi
      ? { lo: rawLo, hi: rawHi }
      : null;

  if (!Number.isFinite(val)) {
    if (bounds) return normalizeZero(bounds.lo);
    if (rawLo !== undefined && Number.isFinite(rawLo)) return normalizeZero(rawLo);
    return 0;
  }

  let n = bounds ? Math.min(bounds.hi, Math.max(bounds.lo, val)) : val;
  const isIntegerFormat = prop.format.startsWith("int") || prop.format.startsWith("uint");
  const rawStep = prop.valueRange?.[2];
  if (isIntegerFormat) {
    // Same grid snap as `MiotCommandMapper.coerce` on macOS: an integer range with a step above
    // 1 (e.g. [16, 32, 2]) only accepts values on that grid.
    if (rawStep !== undefined && Number.isFinite(rawStep) && rawStep > 1) {
      const base = rawLo !== undefined && Number.isFinite(rawLo) ? rawLo : 0;
      const steps = (n - base) / rawStep;
      if (Number.isFinite(steps)) {
        const snapped = base + Math.round(steps) * rawStep;
        if (Number.isFinite(snapped)) {
          n = snapped;
          if (bounds && n > bounds.hi && Number.isFinite(n - rawStep) && n - rawStep >= bounds.lo) {
            n -= rawStep;
          }
        }
      }
    }
    n = Math.round(n);
    if (bounds) n = Math.min(bounds.hi, Math.max(bounds.lo, n));
  } else if (rawStep !== undefined && Number.isFinite(rawStep) && rawStep > 0) {
    const base = rawLo !== undefined && Number.isFinite(rawLo) ? rawLo : 0;
    const steps = (n - base) / rawStep;
    if (Number.isFinite(steps)) {
      const rawSnapped = base + Math.round(steps) * rawStep;
      if (Number.isFinite(rawSnapped)) {
        const rounded = Number(rawSnapped.toFixed(6));
        if (Number.isFinite(rounded)) {
          n = rounded;
          if (bounds) {
            if (n > bounds.hi && Number.isFinite(n - rawStep) && n - rawStep >= bounds.lo) {
              n = Number((n - rawStep).toFixed(6));
            }
            n = Math.min(bounds.hi, Math.max(bounds.lo, n));
          }
        }
      }
    }
  }
  return Number.isFinite(n) ? normalizeZero(n) : normalizeZero(bounds?.lo ?? 0);
}

function coerceBoolPropValue(prop: MiotProperty, val: boolean): boolean | number {
  const fmt = prop.format.toLowerCase();
  if (fmt.startsWith("int") || fmt.startsWith("uint") || fmt.startsWith("float")) {
    return coercePropValue(prop, val ? 1 : 0);
  }
  return val;
}

export const MiotCommandMapper = {
  map(command: DeviceCommand, spec: MiotDeviceSpec): MiotWrite {
    // A mains breaker is read-only whatever the spec allows: no path may switch it (#265).
    if (isMainsBreaker(spec)) throw new Error("Unsupported device: electronic-valve");
    if (command.kind === "remoteSendKey") {
      // Only a no-argument key action on a TV service whose short name matches the key.
      const action = parseMiotActionAddress(command.entityId);
      const actionService = action ? spec.services.find((s) => s.iid === action.siid) : undefined;
      const declared = action ? actionService?.actions.find((a) => a.iid === action.aiid) : undefined;
      if (!action || !actionService || !declared
        || !isTvRemoteKey(command.key)
        || !TV_REMOTE_SERVICE_NAMES.includes(miotShortName(actionService.type))
        || (declared.in?.length ?? 0) !== 0
        || !MIOT_REMOTE_ACTION_NAMES[command.key].includes(miotShortName(declared.type))) {
        throw new Error(`Unsupported remote key: ${command.entityId}`);
      }
      return { kind: "action", call: { did: action.did, siid: action.siid, aiid: action.aiid, inputs: [] } };
    }
    if (command.kind === "pressButton") {
      // An action carries its own address (`miot-action:did:siid:aiid`), optionally with inputs (#7).
      const action = parseMiotActionAddress(command.entityId);
      if (!action) throw new Error(`Invalid MIoT action address: ${command.entityId}`);
      const actionService = spec.services.find((s) => s.iid === action.siid);
      const declared = actionService?.actions.find((a) => a.iid === action.aiid);
      if (!actionService || !declared) throw new Error(`Unsupported action: ${command.entityId}`);
      const supplied = command.arguments ?? [];
      if (isSpeakerTextAction(declared)) {
        const inputs = mapSpeakerActionInputs(actionService, declared, supplied, command.entityId);
        return {
          kind: "action",
          call: { did: action.did, siid: action.siid, aiid: action.aiid, inputs },
        };
      }
      const declaredInputs = declared.in ?? [];
      if (declaredInputs.length !== supplied.length) {
        throw new Error(
          declaredInputs.length > 0 && supplied.length === 0
            ? `Action needs inputs: ${command.entityId}`
            : `Unsupported action inputs: ${command.entityId}`,
        );
      }
      const inputs: unknown[] = [];
      for (let i = 0; i < declaredInputs.length; i += 1) {
        const piid = declaredInputs[i]!;
        const prop = actionService.properties.find((p) => p.iid === piid);
        if (!prop) throw new Error(`Unsupported action input property: ${piid}`);
        const rawArg = supplied[i];
        if (prop.valueList && prop.valueList.length > 0) {
          if (typeof rawArg !== "number" || !Number.isInteger(rawArg)) {
            throw new Error(`Unsupported action option: ${String(rawArg)}`);
          }
          if (!prop.valueList.some((item) => item.value === rawArg)) {
            throw new Error(`Unsupported action option: ${rawArg}`);
          }
          inputs.push(rawArg);
          continue;
        }
        if (typeof rawArg === "number") {
          if (!Number.isFinite(rawArg)) throw new Error("Unsupported non-finite action input");
          inputs.push(prop.format === "bool" ? rawArg !== 0 : coercePropValue(prop, rawArg));
        } else if (typeof rawArg === "boolean") {
          inputs.push(coerceBoolPropValue(prop, rawArg));
        } else if (typeof rawArg === "string") {
          inputs.push(rawArg);
        } else {
          throw new Error("Unsupported action input type");
        }
      }
      return {
        kind: "action",
        call: { did: action.did, siid: action.siid, aiid: action.aiid, inputs },
      };
    }
    const addr = parseMiotAddress(command.entityId);
    if (!addr) throw new Error(`Invalid MIoT address: ${command.entityId}`);
    const service = spec.services.find((s) => s.iid === addr.siid);
    if (!service) throw new Error(`Service ${addr.siid} not found`);

    const findProp = (short: string, searchAll = false) => {
      const local = service.properties.find((p) => miotShortName(p.type) === short && p.access.includes("write"));
      if (local) return { service, prop: local };
      if (searchAll) {
        const others = [
          ...spec.services.filter((s) => miotShortName(s.type) === "fan-control"),
          ...spec.services.filter((s) => s.iid !== service.iid),
        ];
        for (const s of others) {
          const p = s.properties.find((pr) => miotShortName(pr.type) === short && pr.access.includes("write"));
          if (p) return { service: s, prop: p };
        }
      }
      throw new Error(`Unsupported property: ${short}`);
    };

    const findListProp = (short: string, description: string, searchAll = false) => {
      const services = [
        service,
        ...(searchAll
          ? [
              ...spec.services.filter((s) => miotShortName(s.type) === "fan-control"),
              ...spec.services.filter((s) => miotShortName(s.type) === "air-purifier-favorite"),
              ...spec.services.filter((s) => miotShortName(s.type) === "air-fresh-favorite"),
              ...spec.services.filter((s) => s.iid !== service.iid),
            ]
          : []),
      ];
      for (const s of services) {
        for (const p of s.properties) {
          if (miotShortName(p.type) === short && p.access.includes("write")) {
            const item = p.valueList?.find(
              (i) => i.description.toLowerCase() === description.toLowerCase()
            );
            if (item) return { service: s, prop: p, item };
          }
        }
      }
      return null;
    };

    /**
     * A writable property on the addressed service first, then on a companion service the shared
     * appliance card reads: a gas water heater's switch lives on `boiler` while the card addresses
     * `water-heater` (#300), and a cleanfly dryer does the same (#3).
     */
    const findApplianceProp = (short: string) => {
      const local = service.properties.find(
        (p) => miotShortName(p.type) === short && p.access.includes("write"),
      );
      if (local) return { service, prop: local };
      for (const other of spec.services) {
        if (!APPLIANCE_SERVICE_NAMES.includes(miotShortName(other.type))) continue;
        const prop = other.properties.find(
          (p) => miotShortName(p.type) === short && p.access.includes("write"),
        );
        if (prop) return { service: other, prop };
      }
      return null;
    };

    /** A value-list match on one of the appliance card's services (#4). */
    const findApplianceListProp = (short: string, description: string) => {
      for (const other of spec.services) {
        if (!APPLIANCE_SERVICE_NAMES.includes(miotShortName(other.type))) continue;
        for (const prop of other.properties) {
          if (miotShortName(prop.type) !== short || !prop.access.includes("write")) continue;
          const item = prop.valueList?.find(
            (i) => i.description.toLowerCase() === description.toLowerCase(),
          );
          if (item) return { service: other, prop, item };
        }
      }
      return null;
    };

    const coerce = coercePropValue;

    const powerOnPrefix = (): MiotPropWrite[] => {
      const onP = service.properties.find((p) => miotShortName(p.type) === "on" && p.access.includes("write"));
      return onP ? [{ did: addr.did, siid: service.iid, piid: onP.iid, value: coerceBoolPropValue(onP, true) }] : [];
    };

    switch (command.kind) {
      case "setLightPower":
      case "setClimatePower":
      case "setFanPower": {
        const { prop } = findProp("on");
        return {
          kind: "setProps",
          writes: [{ did: addr.did, siid: service.iid, piid: prop.iid, value: coerceBoolPropValue(prop, command.isOn) }],
        };
      }
      case "setLightBrightness": {
        if (!Number.isFinite(command.percent) || command.percent <= 0) {
          const { prop } = findProp("on");
          return {
            kind: "setProps",
            writes: [{ did: addr.did, siid: service.iid, piid: prop.iid, value: coerceBoolPropValue(prop, false) }],
          };
        }
        const { prop } = findProp("brightness");
        const raw = rawFromPercent(command.percent, prop, "proportional");
        return {
          kind: "setProps",
          writes: [
            ...powerOnPrefix(),
            { did: addr.did, siid: service.iid, piid: prop.iid, value: coerce(prop, raw) },
          ],
        };
      }
      case "setLightColorTemp": {
        const { prop } = findProp("color-temperature");
        return {
          kind: "setProps",
          writes: [
            ...powerOnPrefix(),
            { did: addr.did, siid: service.iid, piid: prop.iid, value: coerce(prop, command.kelvin) },
          ],
        };
      }
      case "setLightEffect": {
        const found = findListProp("mode", command.effect);
        if (!found) throw new Error(`Unsupported effect: ${command.effect}`);
        return {
          kind: "setProps",
          writes: [
            ...powerOnPrefix(),
            { did: addr.did, siid: found.service.iid, piid: found.prop.iid, value: found.item.value },
          ],
        };
      }
      case "setClimateMode": {
        const { prop: onProp } = findProp("on");
        if (command.hvacMode === "off") {
          return {
            kind: "setProps",
            writes: [{ did: addr.did, siid: service.iid, piid: onProp.iid, value: coerceBoolPropValue(onProp, false) }],
          };
        }
        const writes: MiotPropWrite[] = [
          { did: addr.did, siid: service.iid, piid: onProp.iid, value: coerceBoolPropValue(onProp, true) },
        ];
        const modeProp = service.properties.find(
          (p) => miotShortName(p.type) === "mode" && p.access.includes("write") && (p.valueList?.length ?? 0) > 0
        );
        const item = modeProp?.valueList?.find(
          (i) => hvacModeFromDescription(i.description) === command.hvacMode
        );
        if (modeProp && item) {
          writes.push({ did: addr.did, siid: service.iid, piid: modeProp.iid, value: item.value });
        }
        return { kind: "setProps", writes };
      }
      case "setClimateTemperature": {
        const found = findApplianceProp("target-temperature");
        if (!found) throw new Error("Unsupported property: target-temperature");
        return {
          kind: "setProps",
          writes: [
            {
              did: addr.did,
              siid: found.service.iid,
              piid: found.prop.iid,
              value: coerce(found.prop, command.temperature),
            },
          ],
        };
      }
      case "setClimateFanMode": {
        const found = findListProp("fan-level", command.fanMode, true);
        if (!found) throw new Error(`Unsupported fan mode: ${command.fanMode}`);
        return {
          kind: "setProps",
          writes: [{ did: addr.did, siid: found.service.iid, piid: found.prop.iid, value: found.item.value }],
        };
      }
      case "setFanPercentage": {
        if (!Number.isFinite(command.percent) || command.percent <= 0) {
          const { prop } = findProp("on");
          return {
            kind: "setProps",
            writes: [{ did: addr.did, siid: service.iid, piid: prop.iid, value: coerceBoolPropValue(prop, false) }],
          };
        }
        let speedFound: { service: MiotService; prop: MiotProperty } | null = null;
        const directRange = service.properties.find(
          (p) => miotShortName(p.type) === "fan-level" && p.access.includes("write") && p.valueRange !== undefined
        );
        if (directRange) {
          speedFound = { service, prop: directRange };
        }
        if (!speedFound) {
          const favServices = [
            ...spec.services.filter((s) => miotShortName(s.type) === "air-purifier-favorite"),
            ...spec.services.filter((s) => miotShortName(s.type) === "air-fresh-favorite"),
            ...spec.services.filter((s) => miotShortName(s.type) === "motor-speed"),
            ...spec.services.filter((s) => miotShortName(s.type) === "custom-service"),
            ...spec.services.filter((s) => miotShortName(s.type) === "fan-control"),
          ];
          const candidates = ["fan-level", "favorite-fan-level", "favorite-level", "favorite-speed"];
          for (const name of candidates) {
            if (speedFound) break;
            for (const s of favServices) {
              const p = s.properties.find((pr) => miotShortName(pr.type) === name && pr.access.includes("write"));
              if (p) {
                speedFound = { service: s, prop: p };
                break;
              }
            }
          }
        }
        if (!speedFound) {
          const directList = service.properties.find(
            (p) => miotShortName(p.type) === "fan-level" && p.access.includes("write")
          );
          if (directList) speedFound = { service, prop: directList };
        }
        if (!speedFound) throw new Error("Unsupported property: fan-level");

        const raw = rawFromPercent(command.percent, speedFound.prop, "speed");
        const writeVal = coerce(speedFound.prop, raw);

        const prefix = [...powerOnPrefix()];
        if (speedFound.service.iid !== service.iid) {
          const favMode = findListProp("mode", "Favorite");
          if (favMode) {
            prefix.push({ did: addr.did, siid: favMode.service.iid, piid: favMode.prop.iid, value: favMode.item.value });
          }
        }
        return {
          kind: "setProps",
          writes: [
            ...prefix,
            { did: addr.did, siid: speedFound.service.iid, piid: speedFound.prop.iid, value: writeVal },
          ],
        };
      }
      case "setFanPresetMode": {
        const found = findListProp("mode", command.presetMode) ?? findListProp("fan-level", command.presetMode, true);
        if (!found) throw new Error(`Unsupported preset: ${command.presetMode}`);
        return {
          kind: "setProps",
          writes: [{ did: addr.did, siid: found.service.iid, piid: found.prop.iid, value: found.item.value }],
        };
      }
      case "setFanOscillating": {
        const { prop } = findProp("horizontal-swing");
        return {
          kind: "setProps",
          writes: [{ did: addr.did, siid: service.iid, piid: prop.iid, value: coerceBoolPropValue(prop, command.oscillating) }],
        };
      }
      case "setSwitch": {
        if (command.entityId.endsWith("#mute")) {
          const muteProp = service.properties.find(
            (p) => miotShortName(p.type) === "mute" && p.access.includes("write")
          );
          if (!muteProp) throw new Error(`Missing writable mute: ${command.entityId}`);
          return {
            kind: "setProps",
            writes: [{ did: addr.did, siid: service.iid, piid: muteProp.iid, value: coerceBoolPropValue(muteProp, command.isOn) }],
          };
        }
        const sShort = miotShortName(service.type);
        const targetProp =
          service.properties.find(
            (p) => miotShortName(p.type) === "on" && p.access.includes("write")
          ) ??
          (sShort === "speaker"
            ? service.properties.find(
                (p) => miotShortName(p.type) === "mute" && p.access.includes("write")
              )
            : undefined) ??
          (sShort === "intelligent-speaker"
            ? service.properties.find(
                (p) => miotShortName(p.type) === "sleep-mode" && p.access.includes("write")
              )
            : undefined) ??
          service.properties.find(
            (p) => miotShortName(p.type) === "motion-detection" && p.access.includes("write")
          ) ??
          service.properties.find(
            (p) => miotShortName(p.type) === "physical-controls-locked" && p.access.includes("write")
          );
        if (targetProp) {
          return {
            kind: "setProps",
            writes: [{ did: addr.did, siid: service.iid, piid: targetProp.iid, value: coerceBoolPropValue(targetProp, command.isOn) }],
          };
        }
        // A bath heater publishes its heat as `heating` instead of `on` (#4), and an appliance's
        // only writable switch may live on a companion service (#300).
        const localHeating = service.properties.find(
          (p) => miotShortName(p.type) === "heating" && p.access.includes("write"),
        );
        const appliancePower =
          (localHeating ? { service, prop: localHeating } : null) ??
          findApplianceProp("on") ??
          findApplianceProp("heating");
        if (appliancePower) {
          return {
            kind: "setProps",
            writes: [
              {
                did: addr.did,
                siid: appliancePower.service.iid,
                piid: appliancePower.prop.iid,
                value: coerceBoolPropValue(appliancePower.prop, command.isOn),
              },
            ],
          };
        }
        const candidates =
          sShort === "television" || sShort === "stb"
            ? (command.isOn ? ["turn-on"] : ["turn-off"])
            : command.isOn
              ? ["start-cook", "resume-cook"]
              : ["cancel-cooking", "pause"];
        for (const name of candidates) {
          for (const s of [service, ...spec.services.filter((sv) => sv.iid !== service.iid)]) {
            const act = s.actions.find(
              (a) => miotShortName(a.type) === name && (a.in?.length ?? 0) === 0
            );
            if (act) {
              return {
                kind: "action",
                call: { did: addr.did, siid: s.iid, aiid: act.iid, inputs: [] },
              };
            }
          }
        }
        throw new Error("Unsupported property: on");
      }
      case "setSelectOption": {
        const hasWritableMotorControl = service.properties.some(
          (p) => miotShortName(p.type) === "motor-control" && p.access.includes("write"),
        );
        if (hasWritableMotorControl) {
          const motor = findListProp("motor-control", command.option);
          if (!motor) throw new Error(`Unsupported select option: ${command.option}`);
          return {
            kind: "setProps",
            writes: [{ did: addr.did, siid: motor.service.iid, piid: motor.prop.iid, value: motor.item.value }],
          };
        }
        // Windows synthesizes MIoT `humidifier` services into `kind: "humidifier"` (unlike macOS,
        // which maps them via `buildAirPurifier` to `.fan` / `setFanPresetMode`), populating
        // `availableModes` from the addressed `humidifier` service's `fan-level` when `mode` has
        // no value list (e.g. `zhimi.humidifier.ca4`). Scope `fan-level` strictly to the addressed
        // `humidifier` service after macOS's `mode` -> appliance `mode` -> `night-shot` chain.
        const found =
          findListProp("mode", command.option) ??
          findApplianceListProp("mode", command.option) ??
          findListProp("night-shot", command.option) ??
          (miotShortName(service.type) === "humidifier"
            ? findListProp("fan-level", command.option)
            : null);
        if (!found) throw new Error(`Unsupported select option: ${command.option}`);
        return {
          kind: "setProps",
          writes: [{ did: addr.did, siid: found.service.iid, piid: found.prop.iid, value: found.item.value }],
        };
      }
      case "setNumberValue": {
        const targetPosition = service.properties.find(
          (p) => miotShortName(p.type) === "target-position" && p.access.includes("write"),
        );
        if (targetPosition) {
          // The card speaks 0…100; flip for an airer whose raw position is distance lowered (#299).
          const sub = coverSubtype(miotShortName(service.type));
          const percent = sub === "clothes-airer" ? 100 - command.value : command.value;
          const raw = rawFromPercent(percent, targetPosition, "proportional");
          return {
            kind: "setProps",
            writes: [{ did: addr.did, siid: service.iid, piid: targetPosition.iid, value: coerce(targetPosition, raw) }],
          };
        }
        const { prop } = findProp("target-temperature");
        return {
          kind: "setProps",
          writes: [
            {
              did: addr.did,
              siid: service.iid,
              piid: prop.iid,
              value: coerce(prop, command.value),
            },
          ],
        };
      }
      case "setMiotProperty": {
        const prop = service.properties.find((p) => p.iid === command.piid);
        if (!prop || !prop.access.includes("write")) throw new Error(`Unsupported property: ${command.piid}`);
        const value =
          typeof command.value === "boolean"
            ? coerceBoolPropValue(prop, command.value)
            : typeof command.value === "number"
              ? prop.format === "bool"
                ? Number.isFinite(command.value) && command.value !== 0
                : coerce(prop, command.value)
              : command.value;
        return { kind: "setProps", writes: [{ did: addr.did, siid: service.iid, piid: prop.iid, value }] };
      }
      case "vacuumAction": {
        const candidates =
          command.action === "start"
            ? ["start-sweep", "start-clean", "start-sweep-mop", "start-mop"]
            : command.action === "pause"
              ? ["pause-sweeping", "pause", "stop-sweeping", "stop-clean"]
              : ["start-charge", "stop-and-gocharge", "return-to-charge", "go-charging"];
        for (const name of candidates) {
          for (const s of [service, ...spec.services.filter((sv) => sv.iid !== service.iid)]) {
            const act = s.actions.find((a) => miotShortName(a.type) === name);
            if (act) {
              return {
                kind: "action",
                call: { did: addr.did, siid: s.iid, aiid: act.iid, inputs: [] },
              };
            }
          }
        }
        throw new Error(`Unsupported vacuum action: ${command.action}`);
      }
      case "setHumidity": {
        if (!Number.isFinite(command.percent)) {
          throw new Error("Unsupported property: target-humidity");
        }
        const { service: targetSvc, prop } = findProp("target-humidity");
        const min = prop.valueRange?.[0] ?? 0;
        const max = prop.valueRange?.[1] ?? 100;
        const clamped = Math.max(min, Math.min(max, Math.round(command.percent)));
        return {
          kind: "setProps",
          writes: [
            ...powerOnPrefix(),
            { did: addr.did, siid: targetSvc.iid, piid: prop.iid, value: coerce(prop, clamped) },
          ],
        };
      }
      case "mediaSetVolume": {
        const sShort = miotShortName(service.type);
        if (!["speaker", "television", "stb"].includes(sShort) || !Number.isFinite(command.level)) {
          throw new Error("Unsupported property: volume");
        }
        // Match macOS `MiotCommandMapper` & `MiotSynthesizer.buildTV`: for television/stb prefer
        // the companion `speaker` service's writable `volume` over any `volume` on the addressed
        // service; for a `speaker` service use the addressed service only.
        const speakerSvc =
          sShort === "television" || sShort === "stb"
            ? spec.services.find((s) => miotShortName(s.type) === "speaker")
            : undefined;
        const companionVol = speakerSvc?.properties.find(
          (p) => miotShortName(p.type) === "volume" && p.access.includes("write"),
        );
        const localVol = service.properties.find(
          (p) => miotShortName(p.type) === "volume" && p.access.includes("write"),
        );
        const target =
          companionVol && speakerSvc
            ? { service: speakerSvc, prop: companionVol }
            : localVol
              ? { service, prop: localVol }
              : null;
        if (!target) throw new Error("Unsupported property: volume");
        const raw = rawFromPercent(command.level * 100, target.prop, "proportional");
        return {
          kind: "setProps",
          writes: [{ did: addr.did, siid: target.service.iid, piid: target.prop.iid, value: coerce(target.prop, raw) }],
        };
      }
      case "mediaSelectSource": {
        const found = findListProp("input-control", command.source, true);
        if (!found) throw new Error(`Unsupported source: ${command.source}`);
        return {
          kind: "setProps",
          writes: [{ did: addr.did, siid: found.service.iid, piid: found.prop.iid, value: found.item.value }],
        };
      }
      case "activateScene":
        throw new Error("Scenes are not Miot device properties");
      case "mediaPlayPause":
      case "mediaNextTrack":
      case "mediaPreviousTrack":
      case "mediaSeek":
        throw new Error("Unsupported command: media transport needs Home Assistant");
      default: {
        const _exhaustive: never = command;
        return _exhaustive;
      }
    }
  },
};
