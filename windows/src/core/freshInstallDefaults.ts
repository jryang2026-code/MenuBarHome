import type { FeatureID } from "./capabilityManifest.js";
import type { CapabilitySelection, CapabilityInstallResolution } from "./capabilityReferenceVerdict.js";

/** Settings fields that carry an optional feature switch whose default comes from the shared manifest. */
// eslint-disable-next-line @typescript-eslint/no-empty-object-type
export interface FeatureSwitchSettings {}

export type FeatureSwitchKey = keyof FeatureSwitchSettings;

export const FEATURE_SWITCH_CAPABILITIES = {} as const satisfies Record<FeatureSwitchKey, FeatureID>;

export interface FreshInstallDefaultsOutcome {
  /** True when at least one switch was still unset and got its manifest default. */
  readonly applied: boolean;
  readonly changedSwitches: readonly FeatureSwitchKey[];
}

/** The P4a-W resolution an install already produced; only `mode` and `enabledFeatures` matter. */
export type FreshInstallEvidence = Pick<CapabilityInstallResolution, "mode"> & {
  readonly selection: Pick<CapabilitySelection, "enabledFeatures">;
};

export function applyFreshInstallFeatureSwitches(
  _settings: FeatureSwitchSettings,
  install: FreshInstallEvidence,
): FreshInstallDefaultsOutcome {
  if (install.mode !== "freshInstall") return { applied: false, changedSwitches: [] };
  return { applied: false, changedSwitches: [] };
}
