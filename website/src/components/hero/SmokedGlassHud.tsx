import {
  Camera,
  Monitor,
  Power,
  RotateCcw,
  SlidersHorizontal,
  Volume2,
  VolumeX,
} from 'lucide-react';
import { useHomeStore, type ScenePreset } from '../../store/homeStore';
import { playTactileSound } from '../../utils/tactileSound';
import type { Locale, SiteDictionary } from '../../content/siteCopy';
import { NATIVE_POPOVER_COPY } from './nativePopoverCopy';

interface SmokedGlassHudProps {
  copy: SiteDictionary['hero'];
  locale: Locale;
  onFocusSearch: () => void;
}

export function SmokedGlassHud({ copy, locale, onFocusSearch }: SmokedGlassHudProps) {
  const nativeCopy = NATIVE_POPOVER_COPY[locale];

  const preset = useHomeStore((s) => s.preset);
  const cameraFocus = useHomeStore((s) => s.cameraFocus);
  const activeKeycap = useHomeStore((s) => s.activeKeycap);
  const soundEnabled = useHomeStore((s) => s.soundEnabled);
  const undoSnapshot = useHomeStore((s) => s.undoSnapshot);
  const applyPreset = useHomeStore((s) => s.applyPreset);
  const executeAllOff = useHomeStore((s) => s.executeAllOff);
  const undoAllOff = useHomeStore((s) => s.undoAllOff);
  const toggleCameraFocus = useHomeStore((s) => s.toggleCameraFocus);
  const openCamera = useHomeStore((s) => s.openCamera);
  const stepActiveLightBrightness = useHomeStore((s) => s.stepActiveLightBrightness);
  const setSearchQuery = useHomeStore((s) => s.setSearchQuery);
  const flashKeycap = useHomeStore((s) => s.flashKeycap);
  const toggleSound = useHomeStore((s) => s.toggleSound);

  const presets: Array<{ id: ScenePreset; label: string }> = [
    { id: 'evening', label: copy.presets.evening },
    { id: 'focus', label: copy.presets.focus },
    { id: 'movie', label: copy.presets.movie },
  ];

  const isFocused = cameraFocus === 'imac';

  return (
    <div
      data-ui="true"
      className="warm-hud flex max-w-full flex-nowrap items-center gap-1 rounded-full px-1.5 py-1.5 text-[12px] text-[#1e1a16] sm:gap-2 sm:px-2.5"
    >
      {/* Scene Preset Selector */}
      <div
        className="flex items-center gap-0.5 sm:gap-1"
        role="group"
        aria-label={nativeCopy.a11y.sceneGroup}
      >
        {presets.map((item) => {
          const active = preset === item.id;
          return (
            <button
              key={item.id}
              type="button"
              aria-pressed={active}
              onClick={() => {
                applyPreset(item.id);
                playTactileSound('click', soundEnabled);
              }}
              className={`btn-tactile h-7 rounded-full px-2 text-[11.5px] font-medium whitespace-nowrap sm:px-3 sm:text-[12px] ${
                active
                  ? 'bg-[#1e1a16] text-[#fbf9f5]'
                  : 'text-[#5b5349] hover:bg-[#1e1a16]/[0.07] hover:text-[#1e1a16]'
              }`}
            >
              {item.label}
            </button>
          );
        })}

        {/* Mobile quick Native Panel & Live Camera triggers (zero horizontal overflow at 390px) */}
        <button
          type="button"
          onClick={() => {
            toggleCameraFocus();
            playTactileSound('click', soundEnabled);
          }}
          className="btn-tactile inline-flex h-7 items-center gap-1 rounded-full bg-[#1e1a16]/[0.08] px-2 text-[11px] font-medium whitespace-nowrap text-[#1e1a16] hover:bg-[#1e1a16]/[0.14] md:hidden"
        >
          <SlidersHorizontal className="size-3 text-[#d97706]" aria-hidden="true" />
          <span>{nativeCopy.mobilePanelTrigger}</span>
        </button>

        <button
          type="button"
          aria-label={nativeCopy.mobileCameraTrigger}
          onClick={() => {
            openCamera('doorbell');
            playTactileSound('click', soundEnabled);
          }}
          className="btn-tactile inline-flex size-7 items-center justify-center rounded-full bg-[#009eff]/15 text-[#007aff] hover:bg-[#009eff]/25 md:hidden"
        >
          <Camera className="size-3.5" aria-hidden="true" />
        </button>

        {undoSnapshot && (
          <button
            type="button"
            aria-label={copy.popover.undoAction}
            onClick={() => {
              undoAllOff();
              playTactileSound('undo', soundEnabled);
            }}
            className="btn-tactile inline-flex size-7 items-center justify-center rounded-full bg-[#ff9500]/20 text-[#9a4a12] md:hidden"
          >
            <RotateCcw className="size-3.5" aria-hidden="true" />
          </button>
        )}
      </div>

      <span className="hidden h-4 w-px bg-[#1e1a16]/12 sm:inline-block" aria-hidden="true" />

      {/* Blue iMac Focus Toggle Pill */}
      <button
        type="button"
        aria-pressed={isFocused}
        onClick={() => {
          toggleCameraFocus();
          playTactileSound('click', soundEnabled);
        }}
        className={`btn-tactile hidden h-7 items-center gap-1.5 rounded-full px-2.5 text-[11.5px] font-medium whitespace-nowrap sm:inline-flex ${
          isFocused
            ? 'bg-[#4a78ab] text-white'
            : 'text-[#3c5f87] hover:bg-[#4a78ab]/10 hover:text-[#2a4d75]'
        }`}
      >
        <Monitor className="size-3.5" aria-hidden="true" />
        <span>{isFocused ? copy.exitFocusLabel : copy.focusImacLabel}</span>
      </button>

      <span className="hidden h-4 w-px bg-[#1e1a16]/12 lg:inline-block" aria-hidden="true" />

      {/* Interactive Keycap Strip */}
      <div className="hidden items-center gap-1.5 lg:flex">
        <button
          type="button"
          onClick={() => {
            flashKeycap('optM');
            playTactileSound('click', soundEnabled);
            onFocusSearch();
          }}
          className="btn-tactile inline-flex h-7 items-center gap-1.5 rounded-full px-2 text-[11.5px] text-[#5b5349] hover:bg-[#1e1a16]/[0.06] hover:text-[#1e1a16]"
        >
          <kbd
            className="kbd-cap-warm !h-5 !min-w-5 !px-1.5 !text-[11px]"
            data-pressed={activeKeycap === 'optM'}
          >
            ⌥M
          </kbd>
          <span>{copy.hud.open}</span>
        </button>

        <button
          type="button"
          onClick={() => {
            flashKeycap('arrows');
            stepActiveLightBrightness(12);
            playTactileSound('tick', soundEnabled);
          }}
          className="btn-tactile inline-flex h-7 items-center gap-1 rounded-full px-2 text-[11.5px] text-[#5b5349] hover:bg-[#1e1a16]/[0.06] hover:text-[#1e1a16]"
        >
          <kbd
            className="kbd-cap-warm !h-5 !min-w-5 !px-1 !text-[11px]"
            data-pressed={activeKeycap === 'arrows'}
          >
            ←
          </kbd>
          <kbd
            className="kbd-cap-warm !h-5 !min-w-5 !px-1 !text-[11px]"
            data-pressed={activeKeycap === 'arrows'}
          >
            →
          </kbd>
          <span>{copy.hud.step}</span>
        </button>

        <button
          type="button"
          onClick={() => {
            flashKeycap('sftd');
            setSearchQuery('sftd');
            playTactileSound('click', soundEnabled);
            onFocusSearch();
          }}
          className="btn-tactile inline-flex h-7 items-center gap-1.5 rounded-full px-2 text-[11.5px] text-[#5b5349] hover:bg-[#1e1a16]/[0.06] hover:text-[#1e1a16]"
        >
          <kbd
            className="kbd-cap-warm !h-5 !px-1.5 !font-mono !text-[10.5px]"
            data-pressed={activeKeycap === 'sftd'}
          >
            sftd
          </kbd>
        </button>

        {/* Quick All Off button on wide desktop when outside Focus mode */}
        {!isFocused && (
          <button
            type="button"
            onClick={() => {
              if (undoSnapshot) undoAllOff();
              else executeAllOff();
              playTactileSound(undoSnapshot ? 'undo' : 'relayOff', soundEnabled);
            }}
            className="btn-tactile hidden h-7 items-center gap-1 rounded-full px-2 text-[11.5px] text-[#5b5349] hover:bg-[#1e1a16]/[0.06] hover:text-[#1e1a16] xl:inline-flex"
          >
            {undoSnapshot ? (
              <>
                <RotateCcw className="size-3 text-[#d97706]" aria-hidden="true" />
                <span>{copy.popover.undoAction}</span>
              </>
            ) : (
              <>
                <Power className="size-3 text-[#d97706]" aria-hidden="true" />
                <span>{copy.popover.allOffLabel}</span>
              </>
            )}
          </button>
        )}
      </div>

      <span className="hidden h-4 w-px bg-[#1e1a16]/12 sm:inline-block" aria-hidden="true" />

      {/* Muted-by-Default Tactile Sound Toggle */}
      <button
        type="button"
        onClick={() => {
          const next = !soundEnabled;
          toggleSound();
          if (next) playTactileSound('tick', true);
        }}
        aria-pressed={soundEnabled}
        aria-label={soundEnabled ? copy.soundOn : copy.soundOff}
        className="btn-tactile hidden h-7 items-center gap-1 rounded-full px-2 text-[11.5px] text-[#6b6258] hover:bg-[#1e1a16]/[0.06] hover:text-[#1e1a16] sm:inline-flex"
      >
        {soundEnabled ? (
          <Volume2 className="size-3.5 text-[#d97706]" aria-hidden="true" />
        ) : (
          <VolumeX className="size-3.5" aria-hidden="true" />
        )}
        <span className="hidden md:inline">{soundEnabled ? copy.soundOn : copy.soundOff}</span>
      </button>
    </div>
  );
}
