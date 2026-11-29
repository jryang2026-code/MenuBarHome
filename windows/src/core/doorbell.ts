import type { SmartDevice } from "./models.js";

export interface DoorbellRing {
  readonly deviceId: string;
  readonly entityId: string;
  readonly firedAt: string;
  readonly key: string;
}

function createDoorbellRing(deviceId: string, entityId: string, firedAt: string): DoorbellRing {
  return { deviceId, entityId, firedAt, key: `${entityId}@${firedAt}` };
}

export interface DoorbellResponse {
  readonly cameraDeviceId: string | null;
  readonly playsChime: boolean;
  readonly dismissAfterSeconds: number;
}

export interface HASnapshotLike {
  readonly areas?: readonly Record<string, unknown>[];
  readonly devices?: readonly Record<string, unknown>[];
  readonly entities?: readonly Record<string, unknown>[];
  readonly states: readonly Record<string, unknown>[];
}

export function isDoorbellEventState(entityId: string, attributes: Readonly<Record<string, unknown>>): boolean {
  return entityId.startsWith("event.") && attributes.device_class === "doorbell";
}

function doorbellPressTimestamp(entityId: string, stateValue: string, attributes: Readonly<Record<string, unknown>>): string | null {
  if (!isDoorbellEventState(entityId, attributes)) return null;
  const trimmed = stateValue.trim();
  return trimmed === "" || trimmed === "unknown" || trimmed === "unavailable" ? null : trimmed;
}

export class DoorbellDetector {
  private lastTimestamps = new Map<string, string>();
  private hasPrimedBaseline = false;

  public get isPrimed(): boolean { return this.hasPrimedBaseline; }

  public reset(): void {
    this.lastTimestamps.clear();
    this.hasPrimedBaseline = false;
  }

  public ingestHASnapshot(snapshot: HASnapshotLike, devices: readonly SmartDevice[] = []): DoorbellRing[] {
    const disabledDeviceIds = new Set<string>();
    const haDeviceArea = new Map<string, string>();
    for (const devRow of snapshot.devices ?? []) {
      const id = typeof devRow.id === "string" ? devRow.id : null;
      if (!id) continue;
      if (devRow.disabled_by !== undefined && devRow.disabled_by !== null) disabledDeviceIds.add(id);
      if (typeof devRow.area_id === "string" && devRow.area_id) haDeviceArea.set(id, devRow.area_id);
    }

    const entityDeviceMap = new Map<string, string>();
    const entityAreaMap = new Map<string, string>();
    const suppressedEntities = new Set<string>();
    const cameraCardByHaDevice = new Map<string, string>();

    for (const entRow of snapshot.entities ?? []) {
      const entityId = typeof entRow.entity_id === "string" ? entRow.entity_id : null;
      if (!entityId) continue;
      const disabled = entRow.disabled_by !== undefined && entRow.disabled_by !== null;
      const hidden = entRow.hidden_by !== undefined && entRow.hidden_by !== null;
      const devId = typeof entRow.device_id === "string" ? entRow.device_id : null;
      if (disabled || hidden || (devId !== null && disabledDeviceIds.has(devId))) {
        suppressedEntities.add(entityId);
        continue;
      }
      if (devId) {
        entityDeviceMap.set(entityId, devId);
        if (entityId.startsWith("camera.")) {
          const matchingCard = devices.find(
            (d) =>
              d.kind.kind === "camera" &&
              (d.kind.entityId === entityId || d.kind.streamEntityId === entityId || d.id === `ha:${devId}` || d.id === devId),
          );
          if (matchingCard) cameraCardByHaDevice.set(devId, matchingCard.id);
        }
      }
      const areaId =
        typeof entRow.area_id === "string" && entRow.area_id ? entRow.area_id : devId ? (haDeviceArea.get(devId) ?? null) : null;
      if (areaId) entityAreaMap.set(entityId, areaId);
    }

    const rings: DoorbellRing[] = [];
    for (const rawState of snapshot.states ?? []) {
      const entityId =
        typeof rawState.entity_id === "string" ? rawState.entity_id : typeof rawState.entityId === "string" ? rawState.entityId : null;
      const stateValue = typeof rawState.state === "string" ? rawState.state : null;
      if (!entityId || stateValue === null || suppressedEntities.has(entityId)) continue;

      const attrs =
        rawState.attributes && typeof rawState.attributes === "object" && !Array.isArray(rawState.attributes)
          ? (rawState.attributes as Record<string, unknown>)
          : {};
      const timestamp = doorbellPressTimestamp(entityId, stateValue, attrs);
      if (timestamp === null) continue;

      const previous = this.lastTimestamps.get(entityId);
      this.lastTimestamps.set(entityId, timestamp);
      if (!this.hasPrimedBaseline || previous === timestamp) continue;

      const haDevId = entityDeviceMap.get(entityId) ?? null;
      const areaId = entityAreaMap.get(entityId) ?? null;
      const resolvedDeviceId = this.resolveTargetCameraDeviceId(entityId, haDevId, areaId, cameraCardByHaDevice, devices);
      rings.push(createDoorbellRing(resolvedDeviceId, entityId, timestamp));
    }

    this.hasPrimedBaseline = true;
    return rings;
  }

  private resolveTargetCameraDeviceId(
    entityId: string,
    haDeviceId: string | null,
    areaId: string | null,
    cameraCardByHaDevice: ReadonlyMap<string, string>,
    devices: readonly SmartDevice[],
  ): string {
    if (haDeviceId) {
      const mapped = cameraCardByHaDevice.get(haDeviceId);
      if (mapped) return mapped;
      const direct = devices.find((d) => d.id === `ha:${haDeviceId}` || d.id === haDeviceId);
      if (direct) return direct.id;
    }
    if (areaId) {
      const sameRoomCam = devices.find(
        (d) => d.kind.kind === "camera" && (d.roomId === areaId || d.roomId === `ha_area:${areaId}`),
      );
      if (sameRoomCam) return sameRoomCam.id;
    }
    const slug = entityId.replace(/^event\./, "").replace(/_doorbell.*$/, "").trim();
    const bySlug =
      slug.length > 0
        ? devices.find((d) => d.kind.kind === "camera" && (d.kind.entityId.includes(slug) || d.id.includes(slug)))
        : undefined;
    if (bySlug) return bySlug.id;
    const onlyCam = devices.filter((d) => d.kind.kind === "camera");
    if (onlyCam.length === 1) return onlyCam[0]!.id;
    return haDeviceId ? `ha:${haDeviceId}` : entityId;
  }
}

interface DoorbellCameraViewLike {
  activeLiveCameraId: string | null;
  liveCameraHidden: boolean;
  openCameraLiveView(id: string): void;
  hideCameraLiveView(): void;
}

interface RecordedDoorbellRing {
  readonly ring: DoorbellRing;
  readonly scope: string;
  readonly dateMs: number;
}

export interface DoorbellCoordinatorScheduler {
  setTimeout(handler: () => void, delayMs: number): ReturnType<typeof setTimeout>;
  clearTimeout(handle: ReturnType<typeof setTimeout>): void;
}

export class DoorbellCameraCoordinator {
  public static readonly maxRecentRings = 20;

  private handledRingKeys = new Set<string>();
  private recentRingsList: RecordedDoorbellRing[] = [];

  constructor(_scheduler?: DoorbellCoordinatorScheduler) {}

  public get recentRings(): readonly RecordedDoorbellRing[] {
    return this.recentRingsList;
  }

  public clearAll(): void {
    this.handledRingKeys.clear();
    this.recentRingsList = [];
  }

  public pruneMissingDevices(presentDeviceIds: ReadonlySet<string>): boolean {
    const before = this.recentRingsList.length;
    this.recentRingsList = this.recentRingsList.filter((entry) => presentDeviceIds.has(entry.ring.deviceId));
    return this.recentRingsList.length !== before;
  }

  public dismissRingKey(key: string): void {
    this.recentRingsList = this.recentRingsList.filter((r) => r.ring.key !== key);
  }

  public handleRings(args: {
    readonly rings: readonly DoorbellRing[];
    readonly devices: readonly SmartDevice[];
    readonly cameraLive?: DoorbellCameraViewLike;
    readonly isLocked: boolean;
    readonly scope: string;
    readonly nowMs?: number;
    readonly playChime?: boolean;
  }): DoorbellResponse[] {
    const nowMs = args.nowMs ?? Date.now();
    const playChime = args.playChime ?? false;
    const responses: DoorbellResponse[] = [];

    for (const ring of args.rings) {
      if (this.handledRingKeys.has(ring.key)) continue;
      this.handledRingKeys.add(ring.key);
      this.recentRingsList = [
        { ring, scope: args.scope, dateMs: nowMs },
        ...this.recentRingsList.filter((r) => r.ring.key !== ring.key),
      ].slice(0, DoorbellCameraCoordinator.maxRecentRings);

      responses.push({
        cameraDeviceId: null,
        playsChime: playChime && !args.isLocked,
        dismissAfterSeconds: 0,
      });
    }
    return responses;
  }
}
