import assert from "node:assert/strict";
import { describe, it } from "node:test";

import {
  CLAIM_LADDER,
  DEVICE_CLAIMS,
  claimAllows,
  claimFallbackTokens,
  preferredClaimServices,
} from "../src/core/miCloud/deviceClaims.js";
import type { MiotDeviceSpec, MiotService } from "../src/core/miCloud/spec.js";
import {
  APPLIANCE_SERVICE_NAMES,
  MiotSynthesizer,
  preferredMiotServices,
  primaryMiotService,
} from "../src/core/miCloud/synthesis.js";

// #26: the MIoT claim ladder, its device-type aliases and its two claim conditions live in
// `Shared/deviceClaims.json`. macOS decodes the same document in `DeviceClaims.swift`, and
// `scripts/check_device_rules.py` keeps both ends' code tables aligned with it.

const urn = (kind: "device" | "service" | "property", name: string): string =>
  `urn:miot-spec-v2:${kind}:${name}:00000000:test:1`;

const service = (name: string, properties: readonly { name: string; format: string }[] = []): MiotService => ({
  iid: 2,
  type: urn("service", name),
  properties: properties.map((property, index) => ({
    iid: index + 1,
    type: urn("property", property.name),
    format: property.format,
    access: ["read", "write"],
  })),
  actions: [],
});

const spec = (deviceType: string, services: readonly MiotService[]): MiotDeviceSpec => ({
  type: urn("device", deviceType),
  services,
});

describe("shared MIoT claim rules (Shared/deviceClaims.json)", () => {
  it("reads the ladder, aliases and appliance list from the shared document", () => {
    assert.equal(DEVICE_CLAIMS.schemaVersion, 1);
    assert.equal(CLAIM_LADDER.length, 45);
    assert.equal(CLAIM_LADDER[0], "air-conditioner");
    assert.equal(CLAIM_LADDER.at(-1), "temperature-humidity-sensor");
    const tv = DEVICE_CLAIMS.ladder.find((entry) => entry.service === "television");
    const stb = DEVICE_CLAIMS.ladder.find((entry) => entry.service === "stb");
    assert.equal(tv?.renderers, undefined);
    assert.equal(stb?.renderers, undefined);
    assert.deepEqual([...APPLIANCE_SERVICE_NAMES], [...DEVICE_CLAIMS.applianceServices]);
    assert.ok(APPLIANCE_SERVICE_NAMES.includes("cleanfly-dryer"));
  });

  it("keeps the device-type aliases the Windows table used to spell out", () => {
    assert.deepEqual(preferredClaimServices("outlet"), ["outlet", "switch"]);
    assert.deepEqual(preferredClaimServices("camera"), ["camera-control", "video-doorbell"]);
    assert.deepEqual(preferredClaimServices("kettle"), ["kettle", "ble-kettle", "water-dispenser"]);
    assert.deepEqual(preferredClaimServices("stb"), ["stb", "television"]);
    assert.deepEqual(preferredClaimServices("video-doorbell"), ["camera-control", "video-doorbell"]);
    assert.deepEqual(preferredClaimServices("fish-tank"), ["fish-tank"]);
    assert.deepEqual(preferredMiotServices("stb"), ["stb", "television"]);
    assert.deepEqual(preferredMiotServices("bath-heater"), ["ptc-bath-heater", "bath-heater"]);
  });

  it("keeps the MIoT television card the shared ladder renders on this platform", () => {
    const television = spec("television", [service("television", [{ name: "on", format: "bool" }])]);
    assert.equal(primaryMiotService(television)?.type, urn("service", "television"));
    const setTopBox = spec("stb", [service("stb", [{ name: "on", format: "bool" }])]);
    assert.equal(primaryMiotService(setTopBox)?.type, urn("service", "stb"));
  });

  it("claims an electronic-valve only when it meters electric power (#265)", () => {
    const shutOffValve = spec("electronic-valve", [service("electronic-valve", [{ name: "on", format: "bool" }])]);
    assert.equal(claimAllows("electronic-valve", shutOffValve), false);
    assert.equal(primaryMiotService(shutOffValve), undefined);

    const breaker = spec("electronic-valve", [
      service("electronic-valve", [{ name: "on", format: "bool" }]),
      service("power-consumption", [{ name: "electric-power", format: "float" }]),
    ]);
    assert.equal(claimAllows("electronic-valve", breaker), true);
    assert.equal(primaryMiotService(breaker)?.type, urn("service", "electronic-valve"));
  });

  it("claims a water-heater service only for a water heater (#300)", () => {
    const waterHeater = spec("water-heater", [service("water-heater", [{ name: "on", format: "bool" }])]);
    assert.equal(claimAllows("water-heater", waterHeater), true);

    const kettle = spec("kettle", [service("water-heater", [{ name: "on", format: "bool" }])]);
    assert.equal(claimAllows("water-heater", kettle), false);
    assert.equal(primaryMiotService(kettle), undefined);
  });

  it("lets a light service claim light-like types on the last fallback rung (#296)", () => {
    assert.deepEqual([...claimFallbackTokens("light")], ["light", "lamp"]);
    assert.deepEqual([...claimFallbackTokens("switch")], []);
  });

  it("claims a video doorbell's camera-control service and ignores unlisted fallback rungs", () => {
    // The alias list's own order decides, so a spec that publishes the doorbell service first still
    // resolves to `camera-control`, exactly as macOS does.
    const bell = spec("video-doorbell", [
      service("video-doorbell", [{ name: "on", format: "bool" }]),
      service("camera-control", [{ name: "on", format: "bool" }]),
    ]);
    assert.equal(primaryMiotService(bell)?.type, urn("service", "camera-control"));

    // `vacuum` sits earlier in the ladder, but `fallbackClaims` only lets a `door` claim a lock or a
    // video doorbell, so the shared ladder order cannot turn it into a vacuum card.
    const door = spec("door", [
      service("vacuum", [{ name: "on", format: "bool" }]),
      service("video-doorbell", [{ name: "on", format: "bool" }]),
    ]);
    assert.equal(primaryMiotService(door)?.type, urn("service", "video-doorbell"));
  });

  it("claims a sensor's environment service only when it declares temperature or relative-humidity", () => {
    const readOnlyService = (
      iid: number,
      name: string,
      properties: readonly { name: string; format: string; unit?: string }[],
    ): MiotService => ({
      iid,
      type: urn("service", name),
      properties: properties.map((property, index) => ({
        iid: index + 1,
        type: urn("property", property.name),
        format: property.format,
        access: ["read"],
        ...(property.unit ? { unit: property.unit } : {}),
      })),
      actions: [],
    });

    const luxOnlySpec = spec("illumination-sensor", [
      readOnlyService(2, "environment", [{ name: "illumination", format: "float", unit: "lux" }]),
    ]);
    assert.equal(primaryMiotService(luxOnlySpec), undefined);
    const luxRecord = {
      did: "lux1",
      name: "光照传感器",
      model: "test.sensor.lux1",
      isOnline: true,
      specType: luxOnlySpec.type,
    };
    const luxHome = MiotSynthesizer.synthesize(
      [luxRecord],
      [],
      { [luxRecord.model]: luxOnlySpec },
      new Map([["lux1.2.1", 320]]),
    );
    assert.equal(luxHome.devices.length, 1);
    assert.equal(luxHome.devices[0]?.kind.kind, "generic");
    if (luxHome.devices[0]?.kind.kind === "generic") {
      assert.equal(luxHome.devices[0].kind.isReadOnly, true);
      assert.equal(luxHome.devices[0].kind.readouts.length, 1);
      assert.match(luxHome.devices[0].kind.readouts[0]!, /320/);
    }
    assert.deepEqual(MiotSynthesizer.requiredProps(luxRecord, luxOnlySpec), []);
    assert.deepEqual(MiotSynthesizer.facetProps(luxRecord, luxOnlySpec), [{ did: "lux1", siid: 2, piid: 1 }]);

    // Matches macOS `spec.services(named: "environment").first`: only the first environment service is checked.
    const secondEnvSpec = spec("custom-sensor", [
      readOnlyService(2, "environment", [{ name: "illumination", format: "float", unit: "lux" }]),
      readOnlyService(3, "environment", [{ name: "temperature", format: "float", unit: "celsius" }]),
    ]);
    assert.equal(primaryMiotService(secondEnvSpec), undefined);

    const tempOnlySpec = spec("custom-sensor", [
      readOnlyService(2, "environment", [{ name: "temperature", format: "float", unit: "celsius" }]),
    ]);
    assert.equal(primaryMiotService(tempOnlySpec)?.type, urn("service", "environment"));
    const tempRecord = {
      did: "temp1",
      name: "温度计",
      model: "test.sensor.temp1",
      isOnline: true,
      specType: tempOnlySpec.type,
    };
    const tempHome = MiotSynthesizer.synthesize(
      [tempRecord],
      [],
      { [tempRecord.model]: tempOnlySpec },
      new Map([["temp1.2.1", 23.5]]),
    );
    assert.equal(tempHome.devices.length, 1);
    assert.equal(tempHome.devices[0]?.kind.kind, "sensor");
    if (tempHome.devices[0]?.kind.kind === "sensor") {
      assert.equal(tempHome.devices[0].kind.temperature, 23.5);
      assert.equal(tempHome.devices[0].kind.humidity, null);
    }

    const humidityOnlySpec = spec("custom-sensor", [
      readOnlyService(2, "environment", [{ name: "relative-humidity", format: "uint8", unit: "percentage" }]),
    ]);
    assert.equal(primaryMiotService(humidityOnlySpec)?.type, urn("service", "environment"));
    const humidityRecord = {
      did: "hum1",
      name: "湿度计",
      model: "test.sensor.hum1",
      isOnline: true,
      specType: humidityOnlySpec.type,
    };
    const humidityHome = MiotSynthesizer.synthesize(
      [humidityRecord],
      [],
      { [humidityRecord.model]: humidityOnlySpec },
      new Map([["hum1.2.1", 58]]),
    );
    assert.equal(humidityHome.devices.length, 1);
    assert.equal(humidityHome.devices[0]?.kind.kind, "sensor");
    if (humidityHome.devices[0]?.kind.kind === "sensor") {
      assert.equal(humidityHome.devices[0].kind.temperature, null);
      assert.equal(humidityHome.devices[0].kind.humidity, 58);
    }
  });
});
