import type { SmartDevice } from "../models.js";
import {
  deviceCategory,
  isAssistantControllable,
  isHumidifierAppliance,
  isValveDevice,
} from "./deviceCategory.js";
import { cleanPromptField, PROMPT_OPTION_LIMIT } from "./promptText.js";

/** Category used for controllable devices; sensors are not directly controllable. */
export function assistantDeviceCategory(device: SmartDevice): string | null {
  const cat = deviceCategory(device);
  return isAssistantControllable(cat) ? cat : null;
}

export function formatTemperatureValue(value: number): string {
  return Number.isInteger(value) ? String(value) : value.toFixed(1);
}

/**
 * One-line state summary, mirroring macOS `IntentCatalog.stateSummary`.
 */
export function catalogStateSummary(device: SmartDevice): string {
  if (!device.isOnline) return "离线";
  const kind = device.kind;
  switch (kind.kind) {
    case "light": {
      const cleanedEffects = kind.availableEffects
        .map((item) => cleanPromptField(item, PROMPT_OPTION_LIMIT))
        .filter(Boolean);
      const effects = cleanedEffects.length > 0 ? ` 可用模式:${cleanedEffects.join("/")}` : "";
      if (!kind.isOn) return `关${effects}`;
      let text = "开";
      if (kind.brightnessPercent !== null) text += ` 亮度${kind.brightnessPercent}%`;
      const currentEffect = kind.currentEffect ? cleanPromptField(kind.currentEffect, PROMPT_OPTION_LIMIT) : "";
      if (currentEffect) text += ` 当前:${currentEffect}`;
      return text + effects;
    }
    case "climate": {
      const modes = kind.availableModes
        .map((item) => cleanPromptField(item, PROMPT_OPTION_LIMIT))
        .filter(Boolean)
        .join("/");
      const range = `${formatTemperatureValue(kind.minTemp)}-${formatTemperatureValue(kind.maxTemp)}°C`;
      const currentMode = cleanPromptField(kind.hvacMode, PROMPT_OPTION_LIMIT);
      const current = kind.isOn && kind.hvacMode !== "off"
        ? `${currentMode} ${formatTemperatureValue(kind.targetTemperature)}°C`
        : "关";
      const fanModes = kind.availableFanModes
        .map((item) => cleanPromptField(item, PROMPT_OPTION_LIMIT))
        .filter(Boolean);
      const fan = fanModes.length > 0 ? ` 可选风速:${fanModes.join("/")}` : "";
      return `${current} 可用模式:${modes} 温度范围:${range}${fan}`;
    }
    case "fan": {
      let text = kind.isOn ? "开" : "关";
      const preset = kind.presetMode ? cleanPromptField(kind.presetMode, PROMPT_OPTION_LIMIT) : "";
      if (kind.isOn && preset) text += ` 风速:${preset}`;
      const presetModes = kind.availablePresetModes
        .map((item) => cleanPromptField(item, PROMPT_OPTION_LIMIT))
        .filter(Boolean);
      if (presetModes.length > 0) text += ` 可选风速:${presetModes.join("/")}`;
      if (kind.isOscillating !== null) text += ` 摇头:${kind.isOscillating ? "开" : "关"}`;
      return text;
    }
    case "plug":
      return kind.isOn ? "开" : "关";
    case "vacuum":
      // macOS VacuumSpec.isCleaning treats both "cleaning" and "on" as 清扫中 (#38).
      return kind.status === "cleaning" || kind.status === "on" ? "清扫中" : "待机";
    case "camera":
      return kind.isOn ? "开" : "关";
    case "tv": {
      if (kind.state === "off" || kind.state === "standby") return "关";
      const src = kind.currentSource ? cleanPromptField(kind.currentSource, PROMPT_OPTION_LIMIT) : "";
      const vol = kind.volumePresent === false ? "" : ` 音量${kind.volumePercent}%`;
      return `开${src ? ` ${src}` : ""}${vol}`;
    }
    case "humidifier": {
      const parts = [kind.isOn ? "开" : "关"];
      if (kind.targetHumidity !== null && Number.isFinite(kind.targetHumidity) && Number.isSafeInteger(Math.round(kind.targetHumidity))) {
        parts.push(`目标湿度${Math.round(kind.targetHumidity)}%`);
      }
      if (kind.currentHumidity !== null && Number.isFinite(kind.currentHumidity) && Number.isSafeInteger(Math.round(kind.currentHumidity))) {
        parts.push(`当前湿度${Math.round(kind.currentHumidity)}%`);
      }
      const currentMode = kind.currentMode ? cleanPromptField(kind.currentMode, PROMPT_OPTION_LIMIT) : "";
      if (currentMode) parts.push(currentMode);
      return parts.join(" ");
    }
    case "fridge":
    case "sensor":
    case "speaker":
      return "";
    case "cover":
      return kind.positionPercent === null ? "未知" : `开${kind.positionPercent}%`;
    case "appliance": {
      if (isValveDevice(device)) {
        return kind.isOn ? "开" : "关";
      }
      if (isHumidifierAppliance(device)) {
        const parts = [kind.isOn ? "开" : "关"];
        const targetMatch = kind.statusText?.match(/(?:目标|Target)\s*(\d+)%/i);
        if (targetMatch?.[1]) parts.push(`目标湿度${targetMatch[1]}%`);
        if (kind.currentHumidity !== null && Number.isFinite(kind.currentHumidity)) {
          parts.push(`当前湿度${Math.round(kind.currentHumidity)}%`);
        }
        const currentMode = kind.currentMode ? cleanPromptField(kind.currentMode, PROMPT_OPTION_LIMIT) : "";
        if (currentMode) parts.push(currentMode);
        return parts.join(" ");
      }
      const parts = [kind.isOn ? "开" : "关"];
      const statusText = kind.statusText ? cleanPromptField(kind.statusText, PROMPT_OPTION_LIMIT) : "";
      if (statusText) parts.push(statusText);
      if (kind.targetTemperature !== null) parts.push(`${formatTemperatureValue(kind.targetTemperature)}°C`);
      return parts.join(" ");
    }
    case "generic": {
      const readouts = kind.readouts
        .map((item) => cleanPromptField(item, PROMPT_OPTION_LIMIT))
        .filter(Boolean);
      return readouts.length > 0 ? readouts.join(" ") : cleanPromptField(kind.typeTitle, PROMPT_OPTION_LIMIT);
    }
  }
}
