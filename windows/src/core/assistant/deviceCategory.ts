import { deviceCardShape, type DeviceCardShape, type SmartDevice } from "../models.js";
import { DEVICE_PROFILES } from "../miCloud/facets.js";
import { toSimplifiedChinese } from "./chineseIntentTables.js";

export type IntentCategory = "light" | "climate" | "heater" | "fan" | "airPurifier" | "dehumidifier" | "diffuser" | "plug" | "vacuum" | "tv" | "camera" | "valve" | "cover" | "other";

/**
 * A `humidifier` service drawn as an appliance, or the humidifier card itself, is shown as a fan.
 * The shape version is what the device-type mapping calls; `isHumidifierAppliance` keeps the
 * `SmartDevice` signature for the assistant, prompt context and companion export.
 */
export function isHumidifierCardShape(card: DeviceCardShape): boolean {
  if (card.kind === "humidifier") return true;
  if (card.kind !== "appliance") return false;
  const eid = card.entityId.toLowerCase();
  const m = card.model.toLowerCase();
  return (
    eid.startsWith("humidifier.") ||
    m.includes("humidifier") ||
    card.symbolName === "humidity.fill"
  );
}

export function isHumidifierAppliance(dev: SmartDevice): boolean {
  return isHumidifierCardShape(deviceCardShape(dev));
}

/**
 * A valve drawn as an appliance card: the card controls a HA `valve.*` entity. Only the entity
 * domain counts — never the name, the model or a live value — so a `water_heater.*` card named
 * 「燃气阀旁热水器」 stays an appliance whether it is online or not (a MIoT shut-off valve draws no
 * card at all, #265). Kept on the shape so the mapping can classify a planned card without building
 * a `SmartDevice` for it first.
 */
export function isValveCardShape(card: DeviceCardShape): boolean {
  return card.kind === "appliance" && card.entityId.toLowerCase().startsWith("valve.");
}

export function isValveDevice(dev: SmartDevice): boolean {
  return isValveCardShape(deviceCardShape(dev));
}


export function isAirPurifierDevice(dev: SmartDevice): boolean {
  if (dev.kind.kind !== "fan") return false;
  const m = dev.model.toLowerCase();
  return (
    m.includes("airp") ||
    m.includes("purifier") ||
    m.includes("airfresh") ||
    m.includes("humidifier") ||
    dev.name.includes("净化") ||
    dev.name.includes("空净") ||
    dev.name.includes("新风") ||
    dev.name.includes("加湿") ||
    dev.kind.pm25Density != null ||
    dev.kind.airQuality != null ||
    dev.kind.filterLifePercent != null
  );
}

/** The four name words `MijiaCore.IntentDeviceCategory` reads on a climate card. */
const HEATER_NAME_HINTS = ["电暖", "暖气", "取暖", "暖风"];

/**
 * True for the climate cards macOS calls a heater: a heating model, or one of those four words in
 * the name. 冷暖 alone is an air conditioner, not a heater.
 */
export function isHeaterDevice(dev: SmartDevice): boolean {
  if (dev.kind.kind !== "climate") return false;
  return (
    dev.model.includes("heater") ||
    dev.model.includes("blanket") ||
    HEATER_NAME_HINTS.some((hint) => dev.name.includes(hint))
  );
}

const SWITCHED_LIGHT_EXCLUDED_ASCII_WORDS: ReadonlySet<string> = new Set(
  DEVICE_PROFILES.switchedLight.excludedAsciiWords,
);
const SWITCHED_LIGHT_POSITIVE_ASCII_WORDS: ReadonlySet<string> = new Set(
  DEVICE_PROFILES.switchedLight.positiveAsciiWords,
);

/**
 * True when a writable `plug` (smart wall switch / relay) semantically represents a room light,
 * matching macOS `SmartDevice.isSwitchedLight` via `Shared/deviceProfiles.json` (`switchedLight`).
 */
export function isSwitchedLightDevice(dev: SmartDevice): boolean {
  if (
    dev.kind.kind !== "plug" ||
    dev.kind.powerWritable === false ||
    dev.kind.switchEntityId.startsWith("button.")
  ) {
    return false;
  }

  const rules = DEVICE_PROFILES.switchedLight;
  const lowerModel = dev.model.toLowerCase();
  if (rules.excludedModels.some((hint) => lowerModel.includes(hint))) {
    return false;
  }

  const lowerName = toSimplifiedChinese(dev.name.trim()).toLowerCase();
  const asciiWords = new Set(lowerName.split(/[^a-z]+/).filter(Boolean));
  if (rules.excludedNameSubstrings.some((sub) => lowerName.includes(sub))) {
    return false;
  }
  for (const word of asciiWords) {
    if (SWITCHED_LIGHT_EXCLUDED_ASCII_WORDS.has(word)) return false;
  }

  if (rules.positiveNameSubstrings.some((sub) => lowerName.includes(sub))) {
    return true;
  }
  for (const word of asciiWords) {
    if (SWITCHED_LIGHT_POSITIVE_ASCII_WORDS.has(word)) return true;
  }
  return false;
}

export function deviceCategory(dev: SmartDevice): IntentCategory {
  if (dev.kind.kind === "light") return "light";
  if (dev.kind.kind === "climate") return isHeaterDevice(dev) ? "heater" : "climate";
  if (dev.kind.kind === "tv") return "tv";
  if (dev.kind.kind === "humidifier") return "airPurifier";
  if (dev.kind.kind === "fan" && dev.model.includes(".derh.")) return "dehumidifier";
  if (dev.kind.kind === "plug" && dev.model.includes(".diffuser.")) return "diffuser";
  if (dev.kind.kind === "plug" && isSwitchedLightDevice(dev)) return "light";
  if (dev.kind.kind === "fan") return isAirPurifierDevice(dev) ? "airPurifier" : "fan";
  if (dev.kind.kind === "plug") return "plug";
  if (dev.kind.kind === "vacuum") return "vacuum";
  if (dev.kind.kind === "camera") return "camera";
  if (dev.kind.kind === "cover") return "cover";
  if (dev.kind.kind === "appliance") {
    if (isHumidifierAppliance(dev)) return "airPurifier";
    if (isValveDevice(dev)) return "valve";
  }
  return "other";
}

export function isAssistantControllable(cat: IntentCategory): boolean {
  return cat !== "other";
}
