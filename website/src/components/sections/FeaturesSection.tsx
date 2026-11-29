import { useEffect, useRef, useState } from 'react';
import {
  Check,
  ChevronRight,
  Eye,
  KeyRound,
  Lightbulb,
  Maximize2,
  Moon,
  Pause,
  Play,
  PlugZap,
  RotateCcw,
  RotateCw,
  Search,
  ShieldCheck,
  Video,
  VideoOff,
  VolumeX,
  X,
} from 'lucide-react';
import type {
  CameraSpotlightCopy,
  Locale,
  PlatformOS,
  SiteDictionary,
} from '../../content/siteCopy';
import type { CameraNightMode, CameraRotationDeg } from '../../store/homeStore';
import { useUkClock } from '../../hooks/useUkClock';
import { handleTablistKeyDown } from '../../utils/tablist';

interface FeaturesSectionProps {
  copy: SiteDictionary['features'];
  locale: Locale;
  os: PlatformOS;
  reducedMotion: boolean;
}

type ModalCameraId = 'entry' | 'study';
const MODAL_CAMERAS: readonly ModalCameraId[] = ['entry', 'study'];
const NIGHT_OPTIONS: readonly CameraNightMode[] = ['auto', 'on', 'off'];

/** Architectural entryway or study camera feed rendered with clean geometry */
function CameraSceneFeed({
  cameraId,
  nightTint = false,
}: {
  cameraId: ModalCameraId;
  nightTint?: boolean;
}) {
  if (cameraId === 'study') {
    return (
      <div
        className="relative h-full w-full overflow-hidden bg-[#1a1612]"
        style={
          nightTint
            ? { filter: 'saturate(0.32) hue-rotate(85deg) brightness(0.88)' }
            : undefined
        }
      >
        <div
          className="absolute inset-0"
          style={{
            background:
              'linear-gradient(155deg, rgba(58, 49, 41, 0.96) 0%, rgba(35, 29, 24, 0.98) 100%)',
          }}
        />
        {/* Oak acoustic slat wall on left */}
        <div className="absolute top-[8%] bottom-[24%] left-[6%] flex gap-1.5 opacity-45">
          {Array.from({ length: 7 }).map((_, idx) => (
            <span key={idx} className="h-full w-1.5 rounded-[1px] bg-[#9c7852]" />
          ))}
        </div>
        {/* Warm golden sunset window on right */}
        <div
          className="absolute top-[10%] right-[6%] h-[58%] w-[24%] rounded-[2px] border border-white/12"
          style={{
            background:
              'linear-gradient(180deg, rgba(84, 104, 142, 0.65) 0%, rgba(217, 130, 74, 0.72) 55%, rgba(246, 191, 114, 0.85) 100%)',
          }}
        />
        {/* Desk slab */}
        <div className="absolute right-[10%] bottom-[16%] left-[10%] h-[8%] rounded-[3px] bg-[#c29d72]/88 shadow-md" />
        {/* iMac silhouette */}
        <div className="absolute bottom-[25%] left-1/2 h-[32%] w-[28%] -translate-x-1/2 rounded-[4px] border border-white/25 bg-[#232c3d]">
          <div className="absolute inset-x-0 bottom-0 h-[16%] bg-[#9ab7d4]" />
        </div>
        {/* Desk lamp warm pool */}
        <div
          aria-hidden="true"
          className="pointer-events-none absolute inset-0"
          style={{
            background:
              'radial-gradient(48% 54% at 32% 58%, rgba(255, 198, 116, 0.28) 0%, transparent 72%)',
          }}
        />
        <div
          aria-hidden="true"
          className="pointer-events-none absolute inset-0"
          style={{
            background:
              'radial-gradient(90% 85% at 50% 48%, transparent 55%, rgba(10, 8, 6, 0.56) 100%)',
          }}
        />
      </div>
    );
  }

  return (
    <div
      className="relative h-full w-full overflow-hidden bg-[#141210]"
      style={{
        background:
          'radial-gradient(82% 72% at 72% 28%, rgba(235, 148, 62, 0.24) 0%, rgba(28, 23, 19, 0.96) 66%, #110f0d 100%)',
        ...(nightTint
          ? { filter: 'saturate(0.32) hue-rotate(85deg) brightness(0.88)' }
          : undefined),
      }}
    >
      {/* Warm golden-hour exterior sky horizon strip */}
      <div
        className="absolute inset-x-0 top-0 h-[44%]"
        style={{
          background:
            'linear-gradient(180deg, rgba(64, 78, 102, 0.45) 0%, rgba(217, 134, 62, 0.34) 72%, rgba(245, 177, 94, 0.16) 100%)',
        }}
      />

      {/* Architectural plaster wall & timber entry door */}
      <div
        className="absolute top-[10%] left-[8%] h-[78%] w-[36%] rounded-t-[4px] border border-white/10"
        style={{
          background:
            'linear-gradient(160deg, rgba(62, 54, 46, 0.92) 0%, rgba(36, 31, 26, 0.96) 100%)',
        }}
      >
        <div
          className="absolute top-[14%] right-[16%] bottom-0 left-[16%] rounded-t-[3px] border border-amber-200/12"
          style={{
            background:
              'linear-gradient(180deg, rgba(132, 97, 64, 0.48) 0%, rgba(74, 53, 35, 0.72) 100%)',
          }}
        >
          <div
            className="absolute top-[10%] right-[14%] h-[68%] w-[16%] rounded-[1px]"
            style={{
              background:
                'linear-gradient(180deg, rgba(255, 206, 132, 0.65) 0%, rgba(245, 158, 11, 0.32) 100%)',
              boxShadow: '0 0 18px rgba(245, 158, 11, 0.35)',
            }}
          />
          <div className="absolute top-[52%] left-[16%] h-[3px] w-[18%] rounded-full bg-amber-100/45" />
        </div>

        {/* Porch sconce light */}
        <div
          className="absolute top-[22%] right-[-10px] h-6 w-3 rounded-[2px] border border-white/20"
          style={{
            backgroundColor: '#ffd79a',
            boxShadow: '0 0 28px 10px rgba(255, 184, 77, 0.45)',
          }}
        />
      </div>

      {/* Porch overhang & architectural sunset bay */}
      <div className="absolute inset-x-0 top-0 h-[12%] border-b border-white/10 bg-[#181512]/90" />
      <div
        className="absolute top-[12%] right-[14%] h-[76%] w-[24%] border-x border-white/8"
        style={{
          background:
            'linear-gradient(180deg, rgba(255, 190, 118, 0.18) 0%, rgba(217, 119, 6, 0.08) 54%, rgba(20, 17, 14, 0.55) 100%)',
        }}
      >
        <div className="absolute inset-x-0 bottom-[22%] h-[32%] border-y border-white/15 bg-white/[0.04]" />
      </div>

      {/* Concrete entry floor plane & threshold parcel */}
      <div
        className="absolute inset-x-0 bottom-0 h-[26%] border-t border-white/10"
        style={{
          background:
            'linear-gradient(180deg, rgba(44, 39, 34, 0.94) 0%, rgba(22, 19, 16, 0.98) 100%)',
        }}
      >
        <div
          className="absolute top-0 right-[12%] h-full w-[42%] opacity-85"
          style={{
            background:
              'linear-gradient(110deg, transparent 8%, rgba(245, 168, 86, 0.24) 44%, rgba(255, 206, 132, 0.12) 72%, transparent 94%)',
          }}
        />
        <div
          className="absolute bottom-[28%] left-[47%] h-[34%] w-[11%] rounded-[2px] border border-amber-100/20"
          style={{
            background:
              'linear-gradient(150deg, rgba(168, 128, 86, 0.72) 0%, rgba(108, 79, 52, 0.85) 100%)',
          }}
        />
      </div>

      {/* Subtle lens optical vignette */}
      <div
        aria-hidden="true"
        className="pointer-events-none absolute inset-0"
        style={{
          background:
            'radial-gradient(90% 85% at 50% 48%, transparent 55%, rgba(10, 8, 6, 0.56) 100%)',
        }}
      />
    </div>
  );
}

/** Interactive Home Assistant Live Camera Preview Dialog (v1.5.0 feature parity) */
function LiveCameraModal({
  copy,
  locale,
  reducedMotion,
  onClose,
}: {
  copy: CameraSpotlightCopy;
  locale: Locale;
  reducedMotion: boolean;
  onClose: () => void;
}) {
  const [activeCamera, setActiveCamera] = useState<ModalCameraId>('entry');
  const [rotation, setRotation] = useState<CameraRotationDeg>(0);
  const [lensOn, setLensOn] = useState(true);
  const [motionOn, setMotionOn] = useState(true);
  const [nightMode, setNightMode] = useState<CameraNightMode>('auto');
  const clock = useUkClock();
  const closeBtnRef = useRef<HTMLButtonElement>(null);

  useEffect(() => {
    closeBtnRef.current?.focus();
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        e.preventDefault();
        onClose();
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [onClose]);

  const currentCam = copy.cameras.find((c) => c.id === activeCamera) ?? copy.cameras[0];
  const isQuarterTurn = rotation === 90 || rotation === 270;

  const nightOptionLabel = (mode: CameraNightMode) =>
    mode === 'auto' ? copy.nightAuto : mode === 'on' ? copy.nightOn : copy.nightOff;

  return (
    <div
      role="dialog"
      aria-modal="true"
      aria-labelledby="mbh-camera-dialog-title"
      data-ui="true"
      className="fixed inset-0 z-50 flex items-center justify-center bg-[#181410]/65 p-3 backdrop-blur-md sm:p-6"
      onClick={(e) => {
        if (e.target === e.currentTarget) onClose();
      }}
    >
      <div className="max-h-[92svh] w-full max-w-[900px] overflow-y-auto rounded-[24px] bg-[#fbf9f5] p-4 text-[#1e1a16] shadow-[0_32px_80px_-20px_rgba(20,14,8,0.6),inset_0_0_0_1px_rgba(38,30,22,0.12)] sm:p-6">
        {/* Modal Header */}
        <div className="flex flex-wrap items-center justify-between gap-3 border-b border-[#1e1a16]/10 pb-4 md:flex-nowrap">
          <div className="flex min-w-0 flex-1 items-center gap-3">
            <span className="flex size-10 shrink-0 items-center justify-center rounded-full bg-[#009eff] text-white shadow-[0_6px_16px_-4px_rgba(0,158,255,0.5)]">
              <Video className="size-5" aria-hidden="true" />
            </span>
            <div className="min-w-0">
              <h3
                id="mbh-camera-dialog-title"
                className="truncate text-[18px] leading-[1.3] font-semibold tracking-[-0.015em] text-[#1e1a16]"
              >
                {copy.modalTitle}
              </h3>
              <p className="mt-0.5 truncate font-mono text-[12px] text-[#5b5349]">
                {copy.modalSubtitle}
              </p>
            </div>
          </div>

          {/* Camera Switcher Tabs */}
          <div
            role="tablist"
            aria-label={locale === 'zh' ? '切换摄像机' : 'Switch camera'}
            onKeyDown={(e) =>
              handleTablistKeyDown(e, MODAL_CAMERAS, activeCamera, (next) => {
                setActiveCamera(next);
                setRotation(0);
              })
            }
            className="order-3 inline-flex w-full justify-between overflow-x-auto rounded-full bg-[#eee7dc] p-1 shadow-[inset_0_0_0_1px_rgba(38,30,22,0.08)] md:order-2 md:w-auto md:shrink-0 md:justify-start"
          >
            {copy.cameras.map((cam) => (
              <button
                key={cam.id}
                type="button"
                role="tab"
                id={`camera-switch-tab-${cam.id}`}
                aria-controls="camera-live-stage"
                aria-selected={activeCamera === cam.id}
                tabIndex={activeCamera === cam.id ? 0 : -1}
                onClick={() => {
                  setActiveCamera(cam.id);
                  setRotation(0);
                }}
                className={`btn-tactile flex-1 shrink-0 rounded-full px-3 py-1 text-[12px] font-medium whitespace-nowrap md:flex-none ${
                  activeCamera === cam.id
                    ? 'bg-[#1e1a16] text-[#fbf9f5]'
                    : 'text-[#4a433b] hover:text-[#1e1a16]'
                }`}
              >
                {cam.name}
              </button>
            ))}
          </div>

          <button
            ref={closeBtnRef}
            type="button"
            onClick={onClose}
            aria-label={copy.closeLabel}
            className="btn-tactile order-2 inline-flex size-9 shrink-0 items-center justify-center rounded-full bg-[#eee7dc] text-[#1e1a16] hover:bg-[#e2d8c9] md:order-3"
          >
            <X className="size-4" aria-hidden="true" />
          </button>
        </div>

        {/* Main Preview Grid */}
        <div className="mt-4 grid grid-cols-1 gap-5 lg:grid-cols-12">
          {/* Live Feed Viewport */}
          <div
            id="camera-live-stage"
            role="tabpanel"
            aria-labelledby={`camera-switch-tab-${activeCamera}`}
            className="lg:col-span-8"
          >
            <div className="relative aspect-[16/10] w-full overflow-hidden rounded-[18px] border border-[#1e1a16]/15 bg-[#141210] select-none">
              {lensOn ? (
                <>
                  <div
                    className="h-full w-full"
                    style={{
                      transform: `rotate(${rotation}deg) scale(${isQuarterTurn ? 0.625 : 1})`,
                      transition: reducedMotion
                        ? 'none'
                        : 'transform 240ms cubic-bezier(0.23, 1, 0.32, 1)',
                    }}
                  >
                    <CameraSceneFeed cameraId={activeCamera} nightTint={nightMode === 'on'} />
                  </div>

                  {/* Top Telemetry Badges */}
                  <div className="pointer-events-none absolute top-3 right-3 left-3 flex flex-wrap items-center justify-between gap-2">
                    <div className="inline-flex items-center gap-1.5 rounded-full bg-black/65 px-2.5 py-1 font-mono text-[11px] text-[#f6f2eb] backdrop-blur-xs">
                      <span className="size-2 rounded-full bg-[#22c55e]" />
                      <span className="font-semibold text-white">{copy.liveBadge}</span>
                      <span className="text-[#c7beb1]">· {copy.loopbackBadge}</span>
                    </div>

                    <div className="inline-flex items-center gap-2">
                      <span className="inline-flex items-center gap-1.5 rounded-full bg-black/65 px-2.5 py-1 font-mono text-[11px] text-[#f5cfa0] backdrop-blur-xs">
                        <VolumeX className="size-3" aria-hidden="true" />
                        <span>{copy.videoOnlyBadge}</span>
                      </span>
                      <span className="rounded-full bg-black/65 px-2.5 py-1 font-mono text-[11px] text-[#f6f2eb] tabular-nums backdrop-blur-xs">
                        {clock}
                      </span>
                    </div>
                  </div>
                </>
              ) : (
                <div className="flex h-full w-full flex-col items-center justify-center gap-3 bg-[#101216] px-6 text-center">
                  <VideoOff className="size-8 text-[#9a9389]" aria-hidden="true" />
                  <p className="text-[14px] font-semibold text-[#f6f2eb]">{copy.sleepTitle}</p>
                  <button
                    type="button"
                    onClick={() => setLensOn(true)}
                    className="btn-tactile inline-flex items-center gap-1.5 rounded-full bg-[#009eff] px-4 py-1.5 text-[12.5px] font-semibold text-white hover:bg-[#19a8ff]"
                  >
                    <Video className="size-3.5" aria-hidden="true" />
                    <span>{copy.wakeAction}</span>
                  </button>
                </div>
              )}
            </div>

            <div className="mt-2.5 flex flex-wrap items-center justify-between gap-2 text-[12px] text-[#5b5349]">
              <span className="font-mono tabular-nums">
                {currentCam.room} · {currentCam.streamLabel}
              </span>
              <button
                type="button"
                onClick={() => setRotation((r) => (((r + 90) % 360) as CameraRotationDeg))}
                className="btn-tactile inline-flex items-center gap-1.5 rounded-full bg-[#eee7dc] px-3 py-1 font-mono text-[12px] font-medium text-[#1e1a16] hover:bg-[#e3dacb]"
              >
                <RotateCw className="size-3.5 text-[#9a4a12]" aria-hidden="true" />
                <span>
                  {copy.rotateLabel}
                  {rotation !== 0 ? ` (${rotation}°)` : ''}
                </span>
              </button>
            </div>
          </div>

          {/* Right Controls Column: Lens, Motion, Night Vision & Platform Notes */}
          <div className="flex flex-col gap-3.5 lg:col-span-4">
            <div className="rounded-[16px] bg-[#eee7dc]/80 p-3.5 shadow-[inset_0_0_0_1px_rgba(38,30,22,0.08)]">
              <div className="mb-2.5 text-[12px] font-semibold text-[#1e1a16]">
                {copy.controlsTitle}
              </div>

              <div className="space-y-2">
                <button
                  type="button"
                  aria-pressed={lensOn}
                  onClick={() => setLensOn((v) => !v)}
                  className="btn-tactile flex w-full items-center justify-between rounded-xl bg-[#fbf9f5] px-3 py-2 text-left shadow-[inset_0_0_0_1px_rgba(38,30,22,0.08)] hover:bg-white"
                >
                  <span className="flex items-center gap-2 text-[12.5px] font-medium text-[#1e1a16]">
                    <span
                      className="flex size-6 items-center justify-center rounded-full"
                      style={{
                        backgroundColor: lensOn ? '#009eff' : 'rgba(38,30,22,0.1)',
                        color: lensOn ? '#ffffff' : '#5b5349',
                      }}
                    >
                      {lensOn ? (
                        <Video className="size-3.5" aria-hidden="true" />
                      ) : (
                        <VideoOff className="size-3.5" aria-hidden="true" />
                      )}
                    </span>
                    <span>{lensOn ? copy.lensOnLabel : copy.lensOffLabel}</span>
                  </span>
                  <span className="font-mono text-[11px] font-medium text-[#5b5349]">
                    {lensOn ? (locale === 'zh' ? '开启' : 'On') : locale === 'zh' ? '休眠' : 'Off'}
                  </span>
                </button>

                <button
                  type="button"
                  aria-pressed={motionOn}
                  onClick={() => setMotionOn((v) => !v)}
                  className="btn-tactile flex w-full items-center justify-between rounded-xl bg-[#fbf9f5] px-3 py-2 text-left shadow-[inset_0_0_0_1px_rgba(38,30,22,0.08)] hover:bg-white"
                >
                  <span className="flex items-center gap-2 text-[12.5px] font-medium text-[#1e1a16]">
                    <span
                      className="flex size-6 items-center justify-center rounded-full"
                      style={{
                        backgroundColor: motionOn ? '#1d9a48' : 'rgba(38,30,22,0.1)',
                        color: motionOn ? '#ffffff' : '#5b5349',
                      }}
                    >
                      <Eye className="size-3.5" aria-hidden="true" />
                    </span>
                    <span>{copy.motionLabel}</span>
                  </span>
                  <span className="font-mono text-[11px] font-medium text-[#5b5349]">
                    {motionOn ? (locale === 'zh' ? '开' : 'On') : locale === 'zh' ? '关' : 'Off'}
                  </span>
                </button>

                <div className="rounded-xl bg-[#fbf9f5] px-3 py-2 shadow-[inset_0_0_0_1px_rgba(38,30,22,0.08)]">
                  <div className="mb-1.5 flex items-center gap-1.5 text-[11.5px] font-medium text-[#4a433b]">
                    <Moon className="size-3.5 text-[#9a4a12]" aria-hidden="true" />
                    <span>{copy.nightLabel}</span>
                  </div>
                  <div className="grid grid-cols-3 gap-1">
                    {NIGHT_OPTIONS.map((mode) => (
                      <button
                        key={mode}
                        type="button"
                        aria-pressed={nightMode === mode}
                        onClick={() => setNightMode(mode)}
                        className={`btn-tactile rounded-lg py-1 text-[11px] font-medium ${
                          nightMode === mode
                            ? 'bg-[#1e1a16] text-[#fbf9f5]'
                            : 'bg-[#eee7dc] text-[#4a433b] hover:text-[#1e1a16]'
                        }`}
                      >
                        {nightOptionLabel(mode)}
                      </button>
                    ))}
                  </div>
                </div>
              </div>
            </div>

            <div className="rounded-[16px] bg-[#eee7dc]/80 p-3.5 shadow-[inset_0_0_0_1px_rgba(38,30,22,0.08)]">
              <div className="text-[12px] font-semibold text-[#1e1a16]">{copy.audioTitle}</div>
              <p className="mt-1 text-[11.5px] leading-relaxed text-[#4a433b]">{copy.audioNote}</p>
            </div>

            <div className="rounded-[16px] bg-[#eee7dc]/80 p-3.5 shadow-[inset_0_0_0_1px_rgba(38,30,22,0.08)]">
              <div className="text-[12px] font-semibold text-[#1e1a16]">{copy.platformTitle}</div>
              <ul className="mt-1.5 space-y-1 text-[11.5px] leading-relaxed text-[#4a433b]">
                <li>{copy.platformMac}</li>
                <li>{copy.platformWin}</li>
                <li>{copy.platformMiNote}</li>
              </ul>
            </div>
          </div>
        </div>
      </div>
    </div>
  );
}

/** Card 1 (Paper): Mi Home QR + Home Assistant Dual-Source Dedup + LAN UDP 54321 + Demo Wizard */
function BridgeVignette({ locale }: { locale: Locale }) {
  const rows = [
    {
      source: locale === 'zh' ? '米家扫码' : 'Mi Home QR',
      transport: 'cn · sg · de · us · ru · i2',
      route: locale === 'zh' ? '多账号' : 'Multi-acct',
      dot: '#ff9500',
    },
    {
      source: 'Home Assistant',
      transport: 'WebSocket + mDNS',
      route: locale === 'zh' ? '自动去重' : 'Auto-dedup',
      dot: '#4a78ab',
    },
    {
      source: locale === 'zh' ? '局域网直控' : 'LAN miIO',
      transport: 'AES-128 UDP 54321',
      route: locale === 'zh' ? '本地优先' : 'LAN first',
      dot: '#1d9a48',
    },
    {
      source: locale === 'zh' ? '首次连接向导' : 'Demo Home',
      transport: locale === 'zh' ? '离线演示家' : 'First-run wizard',
      route: locale === 'zh' ? '免登录' : 'No login',
      dot: '#9a4a12',
    },
  ];

  return (
    <div
      data-ui="true"
      className="flex h-full w-full flex-col justify-center bg-[#fbf9f5] p-5 text-[#1e1a16] sm:p-6"
    >
      <div className="space-y-2">
        {rows.map((r) => (
          <div
            key={r.source}
            className="grid grid-cols-[1.05fr_1.35fr_0.65fr] items-center rounded-[11px] bg-[#f4eee4]/80 px-3 py-2.5 text-[11.5px] shadow-[inset_0_0_0_1px_rgba(38,30,22,0.06)]"
          >
            <span className="flex items-center gap-2 font-semibold text-[#1e1a16]">
              <span className="size-2 shrink-0 rounded-full" style={{ backgroundColor: r.dot }} />
              <span className="truncate">{r.source}</span>
            </span>
            <span className="truncate font-mono text-[10.5px] text-[#5b5349]">{r.transport}</span>
            <span className="text-right text-[11px] font-medium text-[#4a433b]">{r.route}</span>
          </div>
        ))}
      </div>
    </div>
  );
}

/** Card 2 (Sand): Keyboard-first pinyin search (⌥M / Alt+M -> sftd -> Study Lamp) + local command */
function SearchVignette({
  active,
  locale,
  os,
}: {
  active: boolean;
  locale: Locale;
  os: PlatformOS;
}) {
  const [step, setStep] = useState(2);
  const [manualToggle, setManualToggle] = useState<boolean | null>(null);

  useEffect(() => {
    if (!active || manualToggle !== null) return;
    const id = window.setInterval(() => setStep((s) => (s + 1) % 3), 3000);
    return () => window.clearInterval(id);
  }, [active, manualToggle]);

  const query = step === 0 ? 'sf' : 'sftd';
  const toggledOn = manualToggle !== null ? manualToggle : step === 2;

  return (
    <div
      data-ui="true"
      className="flex h-full w-full flex-col items-center justify-center bg-gradient-to-br from-[#efe8dc] to-[#e6ddce] p-5 sm:p-6"
    >
      <div className="w-full max-w-[336px] space-y-2.5 rounded-[18px] bg-[#fbf9f5] p-4 shadow-[inset_0_0_0_1px_rgba(38,30,22,0.09),0_18px_36px_-22px_rgba(45,32,18,0.26)]">
        <div className="flex items-center justify-between gap-2 rounded-[11px] bg-[#f3ede3] px-3 py-2.5 shadow-[inset_0_0_0_1px_rgba(38,30,22,0.07)]">
          <span className="flex items-center gap-2 text-[13px] text-[#1e1a16]">
            <Search className="size-3.5 text-[#665e54]" aria-hidden="true" />
            <span className="font-mono font-medium">{query}</span>
          </span>
          <span className="kbd-cap-warm !h-5 !px-1.5 !text-[10.5px]">
            {os === 'windows' ? 'Alt+M' : '⌥M'}
          </span>
        </div>

        <button
          type="button"
          onClick={() => setManualToggle((prev) => !(prev ?? toggledOn))}
          aria-pressed={toggledOn}
          className="btn-tactile flex w-full items-center justify-between rounded-[13px] bg-white p-3 text-left transition-colors duration-200"
          style={{ boxShadow: 'inset 0 0 0 1.5px rgba(217, 119, 6, 0.7)' }}
        >
          <span className="flex items-center gap-2.5">
            <span
              className="flex size-8.5 items-center justify-center rounded-full transition-colors duration-200"
              style={{
                backgroundColor: toggledOn ? '#ff9500' : 'rgba(38,30,22,0.08)',
                color: toggledOn ? '#ffffff' : '#5b5349',
              }}
            >
              <Lightbulb className="size-4" aria-hidden="true" />
            </span>
            <span className="leading-tight">
              <span className="block text-[13px] font-semibold text-[#1e1a16]">
                {locale === 'zh' ? '书房台灯' : 'Mi Desk Lamp 1S'}
              </span>
              <span className="block font-mono text-[11px] text-[#5b5349] tabular-nums">
                {toggledOn ? '68% · 2900K' : locale === 'zh' ? '已关闭' : 'Off'}
              </span>
            </span>
          </span>
          <span className="kbd-cap-warm !h-5 !px-1.5 !text-[10.5px]">↩</span>
        </button>
      </div>
    </div>
  );
}

/** Card 3 (Sand): Guarded 0.6s Hold All Off protecting Smart Plug + 10–15s Undo bar */
function AllOffVignette({ active, locale }: { active: boolean; locale: Locale }) {
  const [off, setOff] = useState(true);
  const [lockedByUser, setLockedByUser] = useState(false);

  useEffect(() => {
    if (!active || lockedByUser) return;
    const id = window.setInterval(() => setOff((v) => !v), 3200);
    return () => window.clearInterval(id);
  }, [active, lockedByUser]);

  return (
    <div
      data-ui="true"
      className="flex h-full w-full items-center justify-center bg-gradient-to-br from-[#efe8dc] to-[#e6ddce] p-5 sm:p-6"
    >
      <div className="w-full max-w-[344px] space-y-3 rounded-[18px] bg-[#fbf9f5] p-4 shadow-[inset_0_0_0_1px_rgba(38,30,22,0.09),0_18px_36px_-22px_rgba(45,32,18,0.24)]">
        <div className="grid grid-cols-2 gap-2.5">
          <div className="flex items-center gap-2 rounded-[12px] bg-[#f4eee4]/75 p-2.5 shadow-[inset_0_0_0_1px_rgba(38,30,22,0.06)]">
            <span
              className="flex size-7.5 items-center justify-center rounded-full transition-colors duration-200"
              style={{
                backgroundColor: off ? 'rgba(38,30,22,0.09)' : '#ff9500',
                color: off ? '#665e54' : '#ffffff',
              }}
            >
              <Lightbulb className="size-3.5" aria-hidden="true" />
            </span>
            <div className="leading-tight">
              <div className="text-[12px] font-semibold text-[#1e1a16]">
                {locale === 'zh' ? '米家吸顶灯' : 'Ceiling Light'}
              </div>
              <div className="font-mono text-[10.5px] text-[#5b5349]">
                {off ? (locale === 'zh' ? '已关闭' : 'Off') : '46% · 3200K'}
              </div>
            </div>
          </div>

          <div
            className="flex items-center gap-2 rounded-[12px] bg-white p-2.5"
            style={{ boxShadow: 'inset 0 0 0 1.2px rgba(29, 154, 72, 0.5)' }}
          >
            <span className="flex size-7.5 items-center justify-center rounded-full bg-[#1d9a48] text-white">
              <PlugZap className="size-3.5" aria-hidden="true" />
            </span>
            <div className="leading-tight">
              <div className="text-[12px] font-semibold text-[#1e1a16]">
                {locale === 'zh' ? '智能插座' : 'Smart Plug'}
              </div>
              <div className="font-mono text-[10.5px] font-medium text-[#15803d] tabular-nums">
                {locale === 'zh' ? '受保护 · 42W' : 'Protected · 42W'}
              </div>
            </div>
          </div>
        </div>

        <div className="flex items-center justify-between rounded-[12px] bg-[#1e1a16] px-3.5 py-2.5 text-[#fbf9f5]">
          <span className="text-[11.5px] tabular-nums">
            {off
              ? locale === 'zh'
                ? '已关闭 3 台 · 15s'
                : 'Turned off 3 · 15s'
              : locale === 'zh'
                ? '长按 0.6s 触发全关'
                : 'Hold 0.6s for All Off'}
          </span>
          <button
            type="button"
            onClick={() => {
              setLockedByUser(true);
              setOff((v) => !v);
            }}
            className="btn-tactile inline-flex items-center gap-1 rounded-full bg-[#f59e0b] px-2.5 py-0.5 text-[11px] font-semibold text-[#1e1a16] hover:bg-[#fbbf24] focus-visible:outline-[#fbbf24]"
          >
            <RotateCcw className="size-2.5" aria-hidden="true" />
            <span>
              {off ? (locale === 'zh' ? '撤销' : 'Undo') : locale === 'zh' ? '模拟全关' : 'Test Off'}
            </span>
          </button>
        </div>
      </div>
    </div>
  );
}

/** Card 4 (Paper): Native Classic Architecture + Keychain + Lock-Screen Block + Opt-in URL Control */
function PrivacyVignette({ locale, os }: { locale: Locale; os: PlatformOS }) {
  const rows = [
    {
      label:
        os === 'windows'
          ? locale === 'zh'
            ? 'Windows 凭据管理器'
            : 'Windows Credential Manager'
          : locale === 'zh'
            ? '钥匙串 · ThisDeviceOnly'
            : 'Keychain · ThisDeviceOnly',
      enabled: true,
    },
    {
      label: locale === 'zh' ? '锁屏时禁止控制设备' : 'Block control while locked',
      enabled: true,
    },
    {
      label: locale === 'zh' ? '外部链接直控（默认关闭）' : 'Direct URL control (opt-in)',
      enabled: false,
    },
  ];

  return (
    <div
      data-ui="true"
      className="flex h-full w-full flex-col justify-center bg-[#fbf9f5] p-5 text-[#1e1a16] sm:p-6"
    >
      <div className="rounded-[18px] bg-[#f4eee4]/65 p-4 shadow-[inset_0_0_0_1px_rgba(38,30,22,0.08)]">
        <div className="mb-3 flex items-center gap-2.5">
          <span className="flex size-7.5 items-center justify-center rounded-[9px] bg-[#4a78ab] text-white">
            <ShieldCheck className="size-4" aria-hidden="true" />
          </span>
          <div className="min-w-0 leading-tight">
            <div className="text-[12.5px] font-semibold text-[#1e1a16]">
              {os === 'windows'
                ? locale === 'zh'
                  ? 'Tauri v2 经典托盘 · Ed25519'
                  : 'Tauri v2 Classic · Ed25519'
                : locale === 'zh'
                  ? 'Swift 6 零依赖 · 经典面板'
                  : 'Swift 6 · 0 third-party deps'}
            </div>
            <div className="font-mono text-[10.5px] text-[#5b5349] tabular-nums">
              {locale === 'zh' ? '零遥测 · 离线 Ed25519 验签' : 'Zero telemetry · Offline Ed25519'}
            </div>
          </div>
        </div>

        <div className="space-y-2">
          {rows.map((item) => (
            <div
              key={item.label}
              className="flex items-center justify-between gap-2 rounded-[10px] bg-[#fbf9f5] px-3 py-2 shadow-[inset_0_0_0_1px_rgba(38,30,22,0.06)]"
            >
              <span className="flex min-w-0 items-center gap-2 text-[11.5px] font-medium text-[#1e1a16]">
                <KeyRound className="size-3.5 shrink-0 text-[#5b5349]" aria-hidden="true" />
                <span className="truncate">{item.label}</span>
              </span>
              <span
                className={`inline-flex h-4.5 w-8 shrink-0 items-center rounded-full p-0.5 ${
                  item.enabled ? 'justify-end bg-[#1d9a48]' : 'justify-start bg-[#d6cec2]'
                }`}
              >
                <span className="flex size-3.5 items-center justify-center rounded-full bg-white shadow-xs">
                  {item.enabled && (
                    <Check className="size-2.5 text-[#15803d]" strokeWidth={3} aria-hidden="true" />
                  )}
                </span>
              </span>
            </div>
          ))}
        </div>
      </div>
    </div>
  );
}

export function FeaturesSection({ copy, locale, os, reducedMotion }: FeaturesSectionProps) {
  const [paused, setPaused] = useState(false);
  const [cameraModalOpen, setCameraModalOpen] = useState(false);

  const motionRunning = !paused && !reducedMotion;
  const cam = copy.cameraSpotlight;

  const renderVisual = (id: SiteDictionary['features']['items'][number]['id']) => {
    switch (id) {
      case 'bridge':
        return <BridgeVignette locale={locale} />;
      case 'search':
        return <SearchVignette active={motionRunning} locale={locale} os={os} />;
      case 'all-off':
        return <AllOffVignette active={motionRunning} locale={locale} />;
      case 'privacy':
        return <PrivacyVignette locale={locale} os={os} />;
    }
  };

  return (
    <section
      id="features"
      className="mx-auto w-full max-w-[1080px] px-5 py-16 sm:px-10 sm:py-20"
    >
      {/* Editorial Section Header */}
      <div className="flex flex-col justify-between gap-5 sm:flex-row sm:items-end">
        <div className="max-w-[42rem]">
          <h2 className="editorial-h2">
            {copy.h2Prefix && copy.h2Accent ? (
              <>
                {copy.h2Prefix}
                <em className="editorial-italic">{copy.h2Accent}</em>
              </>
            ) : (
              copy.h2
            )}
          </h2>
          <p className="editorial-lead mt-3.5">{copy.lead}</p>
        </div>

        {!reducedMotion && (
          <button
            type="button"
            data-pause="true"
            aria-pressed={paused}
            onClick={() => setPaused((p) => !p)}
            className="loop-pause btn-tactile inline-flex min-h-[44px] shrink-0 items-center gap-1.5 self-start rounded-full bg-[#fbf9f5] px-4 text-[13px] font-medium text-[#3b332b] shadow-[inset_0_0_0_1px_rgba(38,30,22,0.12)] hover:bg-white hover:text-[#1e1a16] sm:min-h-[40px] sm:self-end"
          >
            {paused ? (
              <>
                <Play className="size-3.5" aria-hidden="true" />
                <span>{copy.resumeDemos}</span>
              </>
            ) : (
              <>
                <Pause className="size-3.5" aria-hidden="true" />
                <span>{copy.pauseDemos}</span>
              </>
            )}
          </button>
        )}
      </div>

      {/* ===== Spotlight: Home Assistant Live Camera View (macOS + Windows) ===== */}
      <div className="mt-9 grid grid-cols-1 items-start gap-x-10 gap-y-6 border-y border-[#1e1a16]/[0.10] py-8 md:grid-cols-2">
        <div className="flex flex-col items-start">
          <div className="editorial-eyebrow">{cam.eyebrow}</div>
          <h3 className="editorial-h3 mt-2.5">{cam.title}</h3>
          <p className="mt-2.5 text-[16px] leading-[1.58] text-[#4a433b] text-pretty">
            {os === 'windows' ? cam.winBody : cam.body}
          </p>

          <div data-ui="true" className="mt-4 flex flex-wrap gap-1.5">
            {cam.specs.map((spec, idx) => (
              <span
                key={spec}
                className={idx === 0 ? 'metric-mono metric-mono-accent' : 'metric-mono'}
              >
                {spec}
              </span>
            ))}
          </div>

          <button
            type="button"
            onClick={() => setCameraModalOpen(true)}
            className="btn-tactile mt-5 inline-flex min-h-[44px] items-center gap-2 rounded-full bg-[#1e1a16] px-5 text-[14.5px] font-medium tracking-[-0.01em] text-[#fbf9f5] shadow-[0_1px_1px_rgba(30,26,22,0.25),0_10px_24px_-10px_rgba(30,26,22,0.38)] hover:bg-[#312b25]"
          >
            <Video className="size-4 text-[#60cdff]" aria-hidden="true" />
            <span>{cam.ctaOpen}</span>
            <ChevronRight className="size-4 opacity-75" aria-hidden="true" />
          </button>
        </div>

        {/* Clickable Live Camera Preview Stage */}
        <div data-ui="true" className="w-full">
          <button
            type="button"
            onClick={() => setCameraModalOpen(true)}
            aria-label={`${cam.ctaOpen} — ${cam.modalTitle}`}
            className="editorial-card-hover group relative block aspect-[16/10] w-full overflow-hidden rounded-2xl border border-[#1e1a16]/14 bg-[#141210] text-left shadow-[0_18px_40px_-24px_rgba(30,22,14,0.45)]"
          >
            <CameraSceneFeed cameraId="entry" />

            <div className="pointer-events-none absolute top-2.5 right-2.5 left-2.5 flex items-center justify-between gap-2 sm:top-3 sm:right-3 sm:left-3">
              <span className="inline-flex shrink-0 items-center gap-1.5 rounded-full bg-black/68 px-2.5 py-1 font-mono text-[11px] whitespace-nowrap text-[#f6f2eb] backdrop-blur-xs">
                <span className="size-2 rounded-full bg-[#22c55e]" />
                <span className="font-semibold text-white">{cam.liveBadge}</span>
                <span className="text-[#d6cec2]">· {cam.loopbackBadge}</span>
              </span>

              <span className="inline-flex shrink-0 items-center gap-1 rounded-full bg-black/68 px-2.5 py-1 font-mono text-[11px] whitespace-nowrap text-[#f5cfa0] backdrop-blur-xs">
                <VolumeX className="size-3" aria-hidden="true" />
                <span>{cam.videoOnlyBadge}</span>
              </span>
            </div>

            <div className="pointer-events-none absolute right-2.5 bottom-2.5 left-2.5 flex items-center justify-end sm:right-3 sm:bottom-3 sm:left-3">
              <span className="inline-flex shrink-0 items-center gap-1.5 rounded-full bg-[#fbf9f5] px-3 py-1 text-[11.5px] font-semibold whitespace-nowrap text-[#1e1a16] shadow-md transition-transform duration-150 group-hover:scale-[1.02]">
                <Maximize2 className="size-3 text-[#9a4a12]" aria-hidden="true" />
                <span>{cam.ctaOpen}</span>
              </span>
            </div>
          </button>
        </div>
      </div>

      {/* ===== 4 Core Feature Cards (Balanced 2x2 Grid on Desktop, 1-Col on Mobile) ===== */}
      <div className="mt-10 grid grid-cols-1 gap-x-10 gap-y-10 md:grid-cols-2">
        {copy.items.map((item) => (
          <article key={item.id} className="flex flex-col">
            <div
              className={`aspect-[16/10] w-full overflow-hidden rounded-2xl ${
                item.theme === 'paper' ? 'hairline-paper' : 'hairline-sand'
              }`}
            >
              {renderVisual(item.id)}
            </div>
            <h3 className="editorial-h3 mt-4">
              {os === 'windows' && item.winTitle ? item.winTitle : item.title}
            </h3>
            <p className="mt-1.5 pr-2 text-[16px] leading-[1.58] text-[#4a433b] text-pretty">
              {os === 'windows' && item.winBody ? item.winBody : item.body}
            </p>
          </article>
        ))}
      </div>

      {cameraModalOpen && (
        <LiveCameraModal
          copy={cam}
          locale={locale}
          reducedMotion={reducedMotion}
          onClose={() => setCameraModalOpen(false)}
        />
      )}
    </section>
  );
}
