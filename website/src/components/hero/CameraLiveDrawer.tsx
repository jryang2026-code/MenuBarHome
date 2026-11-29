import {
  Camera,
  Eye,
  Moon,
  Pin,
  RotateCw,
  Video,
  VideoOff,
  VolumeX,
  X,
} from 'lucide-react';
import {
  kelvinToHex,
  useHomeStore,
  type CameraFeedId,
} from '../../store/homeStore';
import { playTactileSound } from '../../utils/tactileSound';
import { useUkClock } from '../../hooks/useUkClock';
import type { NativePopoverStrings } from './nativePopoverCopy';

interface CameraLiveDrawerProps {
  nativeCopy: NativePopoverStrings;
  reducedMotion: boolean;
}

const FEED_LIST: CameraFeedId[] = ['doorbell', 'study'];

/** Architectural golden-hour live camera SVG scene that reacts to real room device state */
function LiveFeedArtwork({
  feed,
  lampOn,
  lampBrightness,
  lampKelvin,
  lightBarOn,
  curtainOpen,
  nightTint = false,
  compact = false,
}: {
  feed: CameraFeedId;
  lampOn: boolean;
  lampBrightness: number;
  lampKelvin: number;
  lightBarOn: boolean;
  curtainOpen: number;
  nightTint?: boolean;
  compact?: boolean;
}) {
  const lampHex = kelvinToHex(lampKelvin);
  const lampOpacity = lampOn ? 0.25 + (lampBrightness / 100) * 0.65 : 0;

  if (feed === 'study') {
    const sunRatio = curtainOpen / 100;
    return (
      <svg
        viewBox="0 0 420 248"
        className="h-full w-full object-cover"
        style={nightTint ? { filter: 'saturate(0.35) hue-rotate(85deg) brightness(0.88)' } : undefined}
        aria-hidden="true"
        preserveAspectRatio="xMidYMid slice"
      >
        <defs>
          <linearGradient id="camStudyWall" x1="0" y1="0" x2="1" y2="1">
            <stop offset="0%" stopColor="#322b25" />
            <stop offset="55%" stopColor="#463b32" />
            <stop offset="100%" stopColor="#26201c" />
          </linearGradient>
          <linearGradient id="camStudySun" x1="0" y1="0" x2="0" y2="1">
            <stop offset="0%" stopColor="#56698e" />
            <stop offset="48%" stopColor="#d98157" />
            <stop offset="100%" stopColor="#f5bc6f" />
          </linearGradient>
          <radialGradient id="camLampGlow" cx="27%" cy="56%" r="44%">
            <stop offset="0%" stopColor={lampHex} stopOpacity={lampOpacity} />
            <stop offset="100%" stopColor={lampHex} stopOpacity="0" />
          </radialGradient>
        </defs>
        <rect width="420" height="248" fill="url(#camStudyWall)" />
        {/* Acoustic oak slats on left wall */}
        {[18, 28, 38, 48, 58, 68, 78].map((x) => (
          <rect key={x} x={x} y="16" width="5" height="170" rx="1" fill="#8b6b49" opacity="0.45" />
        ))}
        {/* Right sunset window reacting to curtainOpen */}
        <rect x="316" y="24" width="84" height="156" rx="2" fill="url(#camStudySun)" opacity={0.42 + sunRatio * 0.58} />
        <rect
          x="316"
          y="24"
          width={Math.max(8, (1 - sunRatio) * 76)}
          height="156"
          fill="#6e6357"
          opacity="0.92"
        />
        {/* Golden sun patch across oak desk */}
        <polygon
          points="316,136 168,205 245,212 375,172"
          fill="#f5a642"
          opacity={sunRatio * 0.24}
        />
        {/* European White Oak desk */}
        <rect x="38" y="176" width="344" height="16" rx="3" fill="#c7a378" />
        <rect x="52" y="192" width="14" height="56" fill="#9a7852" />
        <rect x="354" y="192" width="14" height="56" fill="#9a7852" />
        {/* Blue M4 iMac */}
        <rect x="150" y="96" width="114" height="68" rx="4" fill="#eef1f5" />
        <rect x="154" y="100" width="106" height="52" rx="2" fill="#232c3d" />
        <rect x="150" y="154" width="114" height="10" rx="1.5" fill="#9ab7d4" />
        <rect x="197" y="164" width="20" height="12" fill="#85a6c6" />
        {/* Monitor light bar glow */}
        {lightBarOn && (
          <>
            <rect x="180" y="92" width="54" height="3.5" rx="1.5" fill="#fff3dc" />
            <polygon points="182,96 232,96 270,176 144,176" fill="#ffe7be" opacity="0.22" />
          </>
        )}
        {/* Mi Desk Lamp */}
        <rect x="92" y="171" width="32" height="5" rx="2" fill="#e8e5de" />
        <line x1="108" y1="171" x2="108" y2="112" stroke="#ebe8e2" strokeWidth="3.2" />
        <line x1="108" y1="112" x2="138" y2="122" stroke="#ebe8e2" strokeWidth="3.2" />
        <circle cx="108" cy="112" r="2.6" fill="#e85d26" />
        <rect width="420" height="248" fill="url(#camLampGlow)" />
        {!compact && (
          <rect x="160" y="106" width="22" height="32" rx="3" fill="#ff9500" opacity="0.28" />
        )}
      </svg>
    );
  }

  // Front Entry camera (Warm architectural sunset porch + doorstep parcel + live-synced porch sconce)
  return (
    <svg
      viewBox="0 0 420 248"
      className="h-full w-full object-cover"
      style={nightTint ? { filter: 'saturate(0.35) hue-rotate(85deg) brightness(0.88)' } : undefined}
      aria-hidden="true"
      preserveAspectRatio="xMidYMid slice"
    >
      <defs>
        <linearGradient id="porchSky" x1="0" y1="0" x2="1" y2="1">
          <stop offset="0%" stopColor="#303d59" />
          <stop offset="48%" stopColor="#a75d45" />
          <stop offset="100%" stopColor="#e8a45c" />
        </linearGradient>
        <linearGradient id="porchWall" x1="0" y1="0" x2="1" y2="0">
          <stop offset="0%" stopColor="#4b4036" />
          <stop offset="100%" stopColor="#2e2721" />
        </linearGradient>
        <radialGradient id="porchSconceGlow" cx="68%" cy="32%" r="48%">
          <stop offset="0%" stopColor={lampHex} stopOpacity={lampOn ? 0.62 : 0.08} />
          <stop offset="55%" stopColor="#f59e0b" stopOpacity={lampOn ? 0.18 : 0} />
          <stop offset="100%" stopColor="#f59e0b" stopOpacity="0" />
        </radialGradient>
      </defs>

      <rect width="420" height="248" fill="url(#porchSky)" />
      <path
        d="M0 112 Q28 84 62 96 Q90 66 132 88 L132 184 L0 184 Z"
        fill="#272c24"
        opacity="0.88"
      />
      <polygon points="118,0 420,0 420,188 118,176" fill="url(#porchWall)" />
      <rect x="164" y="24" width="96" height="156" rx="2" fill="#8b6240" stroke="#3c2b1e" strokeWidth="3" />
      <rect x="176" y="36" width="72" height="58" rx="2" fill="#463222" opacity="0.45" />
      <rect x="176" y="106" width="72" height="58" rx="2" fill="#463222" opacity="0.45" />
      <circle cx="246" cy="108" r="3.5" fill="#d9c6a3" />

      <rect x="282" y="64" width="14" height="28" rx="4" fill="#2a241f" stroke="#594c3f" strokeWidth="1.5" />
      <rect
        x="284"
        y="68"
        width="10"
        height="20"
        rx="2"
        fill={lampOn ? lampHex : '#574e46'}
        opacity={lampOn ? 0.95 : 0.45}
      />

      <polygon points="0,176 420,186 420,248 0,248" fill="#3a332d" />
      <polygon points="136,184 294,188 278,220 112,216" fill="#5b4d3e" />
      <g transform="translate(216, 166)">
        <polygon points="0,14 34,10 50,18 16,22" fill="#d4aa78" />
        <polygon points="0,14 16,22 16,42 0,34" fill="#a87e4e" />
        <polygon points="16,22 50,18 50,38 16,42" fill="#bd915f" />
        <line x1="17" y1="12" x2="33" y2="20" stroke="#efe2cf" strokeWidth="2.5" opacity="0.7" />
        <rect x="22" y="25" width="12" height="7" rx="1" fill="#f7f2e8" opacity="0.85" />
      </g>

      <path d="M132 162 L152 162 L148 192 L136 192 Z" fill="#9c593c" />
      <ellipse cx="142" cy="152" rx="14" ry="12" fill="#46583d" />

      <rect width="420" height="248" fill="url(#porchSconceGlow)" />
      <polygon points="0,84 180,152 140,248 0,210" fill="#f7b35b" opacity="0.13" />
    </svg>
  );
}

/**
 * Native Floating Home Assistant Live Camera Window (MenuBarHome v1.5.0)
 * Mirrors CameraLivePanelController.swift: pinned floating window on macOS,
 * HA 127.0.0.1 loopback relay, 90° rotation, Video-only / muted audio badge,
 * camera switcher, and lens / motion / night-vision controls.
 */
export function CameraLiveDrawer({ nativeCopy, reducedMotion }: CameraLiveDrawerProps) {
  const camCopy = nativeCopy.cameraWindow;
  const cameraFeed = useHomeStore((s) => s.cameraFeed);
  const cameraRotation = useHomeStore((s) => s.cameraRotation);
  const cameraPinnedOnTop = useHomeStore((s) => s.cameraPinnedOnTop);
  const cameraLensOn = useHomeStore((s) => s.cameraLensOn);
  const cameraMotionOn = useHomeStore((s) => s.cameraMotionOn);
  const cameraNightMode = useHomeStore((s) => s.cameraNightMode);
  const lampOn = useHomeStore((s) => s.lampOn);
  const lampBrightness = useHomeStore((s) => s.lampBrightness);
  const lampKelvin = useHomeStore((s) => s.lampKelvin);
  const lightBarOn = useHomeStore((s) => s.lightBarOn);
  const curtainOpen = useHomeStore((s) => s.curtainOpen);
  const soundEnabled = useHomeStore((s) => s.soundEnabled);

  const closeCamera = useHomeStore((s) => s.closeCamera);
  const setCameraFeed = useHomeStore((s) => s.setCameraFeed);
  const rotateCamera = useHomeStore((s) => s.rotateCamera);
  const toggleCameraPinnedOnTop = useHomeStore((s) => s.toggleCameraPinnedOnTop);
  const toggleCameraLens = useHomeStore((s) => s.toggleCameraLens);
  const toggleCameraMotion = useHomeStore((s) => s.toggleCameraMotion);
  const cycleCameraNightMode = useHomeStore((s) => s.cycleCameraNightMode);

  const clock = useUkClock();
  const currentFeedInfo = camCopy.feeds[cameraFeed];
  const isQuarterTurn = cameraRotation === 90 || cameraRotation === 270;
  const nightLabel =
    cameraNightMode === 'auto'
      ? camCopy.nightAuto
      : cameraNightMode === 'on'
        ? camCopy.nightOn
        : camCopy.nightOff;

  return (
    <section
      data-ui="true"
      aria-label={camCopy.title}
      className="panel-popover-enter w-full max-w-[404px] overflow-hidden rounded-[22px] bg-[#161412]/94 text-[#f6f2eb] shadow-[0_28px_72px_-18px_rgba(16,12,8,0.68),inset_0_1px_0_rgba(255,255,255,0.16),inset_0_0_0_1px_rgba(255,245,230,0.10)] backdrop-blur-2xl select-none [&_button:focus-visible]:outline-[#fbbf24]"
    >
      {/* Native macOS Floating Panel Titlebar */}
      <div className="flex items-center justify-between gap-2 border-b border-white/[0.08] px-3.5 py-2.5">
        <div className="flex min-w-0 items-center gap-2">
          <button
            type="button"
            onClick={() => {
              closeCamera();
              playTactileSound('tick', soundEnabled);
            }}
            aria-label={camCopy.close}
            className="flex size-3.5 shrink-0 items-center justify-center rounded-full bg-[#ff5f57] text-transparent transition-colors hover:text-[#4d0000]"
          >
            <X className="size-2.5" strokeWidth={3} aria-hidden="true" />
          </button>
          <span
            className="flex size-6 shrink-0 items-center justify-center rounded-full bg-[#009eff] text-white"
            style={{ boxShadow: '0 4px 12px -3px rgba(0, 158, 255, 0.55)' }}
          >
            <Camera className="size-3.5" strokeWidth={2.2} aria-hidden="true" />
          </span>
          <div className="min-w-0 leading-tight">
            <div className="truncate text-[12.5px] font-semibold tracking-[-0.01em] text-[#fbf9f5]">
              {currentFeedInfo.name}
            </div>
            <div className="truncate text-[10px] text-[#b5ada2] tabular-nums">
              {currentFeedInfo.room} · {currentFeedInfo.status}
            </div>
          </div>
        </div>

        <div className="flex shrink-0 items-center gap-1">
          <button
            type="button"
            onClick={() => {
              toggleCameraPinnedOnTop();
              playTactileSound('tick', soundEnabled);
            }}
            aria-pressed={cameraPinnedOnTop}
            aria-label={nativeCopy.a11y.togglePinWindow}
            title={cameraPinnedOnTop ? camCopy.pinnedOnTop : camCopy.pinOnTop}
            className={`btn-tactile inline-flex h-7 items-center gap-1 rounded-full px-2 text-[10.5px] font-semibold ${
              cameraPinnedOnTop
                ? 'bg-[#009eff] text-white shadow-xs'
                : 'bg-white/[0.10] text-[#f6f2eb] hover:bg-white/[0.16]'
            }`}
          >
            <Pin className="size-3" aria-hidden="true" />
            <span>{cameraPinnedOnTop ? camCopy.pinnedOnTop : camCopy.pinOnTop}</span>
          </button>

          <button
            type="button"
            onClick={() => {
              rotateCamera();
              playTactileSound('tick', soundEnabled);
            }}
            aria-pressed={cameraRotation !== 0}
            aria-label={nativeCopy.a11y.rotateVideo}
            title={`${camCopy.rotateLabel} (${cameraRotation}°)`}
            className={`btn-tactile flex size-7 items-center justify-center rounded-full ${
              cameraRotation !== 0
                ? 'bg-[#009eff]/25 text-[#7dd3fc]'
                : 'bg-white/[0.08] text-[#cfc7bc] hover:bg-white/[0.14] hover:text-white'
            }`}
          >
            <RotateCw className="size-3.5" aria-hidden="true" />
          </button>

          <button
            type="button"
            onClick={() => {
              closeCamera();
              playTactileSound('tick', soundEnabled);
            }}
            aria-label={camCopy.close}
            className="btn-tactile flex size-7 items-center justify-center rounded-full bg-white/[0.08] text-[#cfc7bc] hover:bg-white/[0.14] hover:text-white"
          >
            <X className="size-3.5" aria-hidden="true" />
          </button>
        </div>
      </div>

      {/* Camera Switcher Pills */}
      <div
        role="group"
        aria-label={nativeCopy.a11y.cameraSwitcher}
        className="flex items-center justify-between gap-2 px-3 pt-2.5 pb-2"
      >
        <div className="flex items-center gap-1.5">
          {FEED_LIST.map((id) => {
            const active = cameraFeed === id;
            return (
              <button
                key={id}
                type="button"
                aria-pressed={active}
                onClick={() => {
                  setCameraFeed(id);
                  playTactileSound('tick', soundEnabled);
                }}
                className={`btn-tactile inline-flex items-center gap-1.5 rounded-full px-2.5 py-1 text-[10.5px] font-medium ${
                  active
                    ? 'bg-white/[0.18] text-white shadow-xs'
                    : 'bg-white/[0.06] text-[#b8b0a5] hover:bg-white/[0.12] hover:text-white'
                }`}
              >
                <span className="size-1.5 rounded-full bg-[#30d158]" aria-hidden="true" />
                <span>{camCopy.feeds[id].name}</span>
              </button>
            );
          })}
        </div>

        {cameraRotation !== 0 && (
          <span className="font-mono text-[10px] text-[#9ed6ff] tabular-nums">
            {cameraRotation}°
          </span>
        )}
      </div>

      {/* Main Live Viewport Area */}
      <div className="space-y-2.5 px-3 pb-3">
        <div className="relative aspect-[16/10] w-full overflow-hidden rounded-[15px] bg-[#100e0c] ring-1 ring-white/12">
          {cameraLensOn ? (
            <>
              <div
                className="h-full w-full"
                style={{
                  transform: `rotate(${cameraRotation}deg) scale(${isQuarterTurn ? 0.625 : 1})`,
                  transition: reducedMotion
                    ? 'none'
                    : 'transform 240ms cubic-bezier(0.23, 1, 0.32, 1)',
                }}
              >
                <LiveFeedArtwork
                  feed={cameraFeed}
                  lampOn={lampOn}
                  lampBrightness={lampBrightness}
                  lampKelvin={lampKelvin}
                  lightBarOn={lightBarOn}
                  curtainOpen={curtainOpen}
                  nightTint={cameraNightMode === 'on'}
                />
              </div>

              {/* Optical lens vignette */}
              <div
                aria-hidden="true"
                className="pointer-events-none absolute inset-0"
                style={{
                  background:
                    'radial-gradient(85% 85% at 50% 50%, transparent 55%, rgba(8,6,4,0.52) 100%)',
                }}
              />

              {/* Top-left HA loopback pill */}
              <div className="pointer-events-none absolute top-2.5 left-2.5 flex items-center gap-1.5 rounded-full bg-black/62 px-2 py-0.5 text-[10px] font-medium text-[#f6f2eb] backdrop-blur-md">
                <span
                  className={`size-1.5 rounded-full bg-[#30d158] ${reducedMotion ? '' : 'animate-pulse'}`}
                  aria-hidden="true"
                />
                <span className="font-mono">{camCopy.loopbackBadge}</span>
              </div>

              {/* Top-right Video-Only muted-by-default badge + clock */}
              <div className="pointer-events-none absolute top-2.5 right-2.5 flex items-center gap-1.5">
                <span className="inline-flex items-center gap-1 rounded-full bg-black/62 px-2 py-0.5 text-[10px] font-medium text-[#e5ddd2] backdrop-blur-md">
                  <VolumeX className="size-2.5 text-[#f59e0b]" aria-hidden="true" />
                  <span>{camCopy.videoOnlyBadge}</span>
                </span>
                <span className="rounded-full bg-black/62 px-2 py-0.5 font-mono text-[10px] text-[#d9d1c6] tabular-nums backdrop-blur-md">
                  {clock}
                </span>
              </div>
            </>
          ) : (
            <div className="flex h-full w-full flex-col items-center justify-center gap-2.5 bg-[#0f1115] px-4 text-center">
              <VideoOff className="size-7 text-[#9a9389]" aria-hidden="true" />
              <div className="text-[12px] font-semibold text-[#f2ece2]">{camCopy.sleepTitle}</div>
              <button
                type="button"
                onClick={() => {
                  toggleCameraLens();
                  playTactileSound('relayOn', soundEnabled);
                }}
                className="btn-tactile inline-flex items-center gap-1.5 rounded-full bg-[#009eff] px-3 py-1 text-[11px] font-semibold text-white hover:bg-[#19a8ff]"
              >
                <Video className="size-3" aria-hidden="true" />
                <span>{camCopy.wakeAction}</span>
              </button>
            </div>
          )}
        </div>

        {/* Bottom Camera Controls Bar (matches CameraControlBarView & cameraLiveModalView) */}
        <div className="flex flex-wrap items-center gap-1.5">
          <button
            type="button"
            aria-pressed={cameraLensOn}
            onClick={() => {
              toggleCameraLens();
              playTactileSound(cameraLensOn ? 'relayOff' : 'relayOn', soundEnabled);
            }}
            className={`btn-tactile inline-flex h-7 items-center gap-1.5 rounded-full px-2.5 text-[11px] font-semibold ${
              cameraLensOn
                ? 'bg-[#009eff] text-white'
                : 'bg-white/[0.08] text-[#cfc7bc] hover:bg-white/[0.14]'
            }`}
          >
            {cameraLensOn ? (
              <Video className="size-3" aria-hidden="true" />
            ) : (
              <VideoOff className="size-3" aria-hidden="true" />
            )}
            <span>{cameraLensOn ? camCopy.lensOn : camCopy.lensOff}</span>
          </button>

          <button
            type="button"
            aria-pressed={cameraMotionOn}
            onClick={() => {
              toggleCameraMotion();
              playTactileSound('tick', soundEnabled);
            }}
            className={`btn-tactile inline-flex h-7 items-center gap-1.5 rounded-full px-2.5 text-[11px] font-medium ${
              cameraMotionOn
                ? 'bg-white/[0.16] text-white'
                : 'bg-white/[0.06] text-[#b4aba0] hover:bg-white/[0.12]'
            }`}
          >
            <Eye className="size-3" aria-hidden="true" />
            <span>{camCopy.motionLabel}</span>
          </button>

          <button
            type="button"
            onClick={() => {
              cycleCameraNightMode();
              playTactileSound('tick', soundEnabled);
            }}
            className={`btn-tactile inline-flex h-7 items-center gap-1.5 rounded-full px-2.5 text-[11px] font-medium ${
              cameraNightMode === 'on'
                ? 'bg-[#30d158]/22 text-[#86efac]'
                : 'bg-white/[0.06] text-[#c7bfb4] hover:bg-white/[0.12]'
            }`}
          >
            <Moon className="size-3" aria-hidden="true" />
            <span>{nightLabel}</span>
          </button>
        </div>
      </div>
    </section>
  );
}

/** Compact live thumbnail preview used right inside the clickable Camera Card */
export function CameraCardMiniPreview({
  lampOn,
  lampKelvin,
}: {
  lampOn: boolean;
  lampKelvin: number;
}) {
  return (
    <div className="relative h-9 w-14 shrink-0 overflow-hidden rounded-[9px] bg-[#1a1612] ring-1 ring-black/15">
      <LiveFeedArtwork
        feed="doorbell"
        lampOn={lampOn}
        lampBrightness={72}
        lampKelvin={lampKelvin}
        lightBarOn={false}
        curtainOpen={76}
        compact
      />
      <span className="absolute top-1 left-1 flex items-center gap-0.5 rounded-full bg-black/68 px-1 py-[1px] text-[7.5px] font-bold tracking-wider text-white">
        <span className="size-1 rounded-full bg-[#30d158]" />
        LIVE
      </span>
    </div>
  );
}
