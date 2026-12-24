import { useEffect, useRef, useState } from 'react';
import { ArrowDown, Check, Copy, ExternalLink, ShieldCheck, X } from 'lucide-react';
import {
  MAC_QUARANTINE_COMMAND,
  RELEASE_URLS,
  type Locale,
  type PlatformOS,
  type SiteDictionary,
} from '../../content/siteCopy';

export interface InstallGuidanceCardProps {
  os: PlatformOS;
  locale: Locale;
  copy: SiteDictionary['download'];
  variant?: 'hero' | 'inline';
  onDismiss?: () => void;
  className?: string;
}

export function InstallGuidanceCard({
  os,
  locale,
  copy,
  variant = 'hero',
  onDismiss,
  className = '',
}: InstallGuidanceCardProps) {
  const [copied, setCopied] = useState(false);
  const copyTimerRef = useRef<number | undefined>(undefined);

  const signingText = os === 'macos' ? copy.signingMac : copy.signingWin;
  const shaUrl = os === 'macos' ? RELEASE_URLS.macSha256 : RELEASE_URLS.winExeSha256;
  const title = os === 'macos' ? copy.guidance.titleMac : copy.guidance.titleWin;
  const moreOptionsLabel =
    os === 'macos' ? copy.guidance.moreOptionsMac : copy.guidance.moreOptionsWin;

  // Reset copy feedback when platform or locale changes, and clean up timer on unmount
  useEffect(() => {
    setCopied(false);
    if (copyTimerRef.current !== undefined) {
      window.clearTimeout(copyTimerRef.current);
      copyTimerRef.current = undefined;
    }
  }, [os, locale]);

  useEffect(() => {
    return () => {
      if (copyTimerRef.current !== undefined) {
        window.clearTimeout(copyTimerRef.current);
      }
    };
  }, []);

  // Support Escape key dismissal in the Hero variant
  useEffect(() => {
    if (variant !== 'hero' || !onDismiss) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        e.preventDefault();
        onDismiss();
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [variant, onDismiss]);

  const handleCopyCommand = async () => {
    try {
      if (navigator.clipboard?.writeText) {
        await navigator.clipboard.writeText(MAC_QUARANTINE_COMMAND);
      } else {
        const textarea = document.createElement('textarea');
        textarea.value = MAC_QUARANTINE_COMMAND;
        textarea.setAttribute('readonly', '');
        textarea.style.position = 'fixed';
        textarea.style.opacity = '0';
        document.body.appendChild(textarea);
        textarea.select();
        document.execCommand('copy');
        document.body.removeChild(textarea);
      }
      setCopied(true);
      if (copyTimerRef.current !== undefined) {
        window.clearTimeout(copyTimerRef.current);
      }
      copyTimerRef.current = window.setTimeout(() => {
        setCopied(false);
        copyTimerRef.current = undefined;
      }, 2000);
    } catch {
      setCopied(false);
    }
  };

  if (variant === 'inline') {
    return (
      <div data-testid="install-guidance-inline" className={className}>
        <p className="max-w-[68ch] text-pretty">{signingText}</p>
      </div>
    );
  }

  return (
    <aside
      role="region"
      aria-label={title}
      data-testid="install-guidance-card"
      data-os={os}
      data-locale={locale}
      className={`warm-hud star-nudge-enter w-full rounded-2xl [background:linear-gradient(180deg,rgba(251,247,240,0.94)_0%,rgba(245,237,224,0.9)_100%)] px-3.5 py-3 text-[#1e1a16] shadow-[inset_0_1.5px_1px_rgba(255,255,255,0.88),inset_0_0_0_1px_rgba(154,74,18,0.22),0_14px_34px_-16px_rgba(44,30,14,0.26)] sm:px-4 sm:py-3.5 ${className}`}
    >
      <div className="flex items-start justify-between gap-2">
        <div className="flex min-w-0 flex-1 items-center gap-2 pt-2">
          <ShieldCheck className="size-4 shrink-0 text-[#9a4a12]" aria-hidden="true" />
          <p className="text-[13.5px] leading-snug font-semibold tracking-[-0.01em] text-[#1e1a16]">
            {title}
          </p>
        </div>

        {onDismiss && (
          <button
            type="button"
            onClick={onDismiss}
            aria-label={copy.guidance.closeAria}
            data-testid="install-guidance-close"
            className="btn-tactile -mt-1 -mr-1.5 inline-flex min-h-[44px] min-w-[44px] shrink-0 items-center justify-center rounded-full text-[#5b5349] hover:bg-[#1e1a16]/[0.08] hover:text-[#1e1a16]"
          >
            <X className="size-4" aria-hidden="true" />
          </button>
        )}
      </div>

      <p className="mt-1.5 text-[13px] leading-[1.55] text-[#3b332b] text-pretty">
        {signingText}
      </p>

      {os === 'macos' && (
        <div className="mt-2.5 flex flex-wrap items-center justify-between gap-2 rounded-xl bg-[#1c1917] px-3 py-2 text-[#f2ece2] shadow-[inset_0_0_0_1px_rgba(255,245,230,0.08)]">
          <code className="min-w-0 flex-1 font-mono text-[12px] leading-relaxed break-all text-[#f2ece2]">
            {MAC_QUARANTINE_COMMAND}
          </code>
          <button
            type="button"
            onClick={handleCopyCommand}
            aria-label={copy.guidance.copyCommandAria}
            aria-live="polite"
            data-testid="install-guidance-copy"
            className="btn-tactile inline-flex min-h-[44px] shrink-0 items-center justify-center gap-1.5 rounded-full bg-white/[0.12] px-3.5 font-mono text-[12px] font-medium text-[#f6f2eb] hover:bg-white/[0.22]"
          >
            {copied ? (
              <>
                <Check className="size-3.5 text-[#4ade80]" aria-hidden="true" />
                <span>{copy.copied}</span>
              </>
            ) : (
              <>
                <Copy className="size-3.5" aria-hidden="true" />
                <span>{copy.copy}</span>
              </>
            )}
          </button>
          <span className="visually-hidden" aria-live="polite">
            {copied ? copy.guidance.copiedAnnouncement : ''}
          </span>
        </div>
      )}

      <div className="mt-2 flex flex-wrap items-center gap-x-4 gap-y-1 text-[12.5px]">
        <a
          href={shaUrl}
          target="_blank"
          rel="noreferrer"
          data-testid="install-guidance-sha"
          className="editorial-link inline-flex min-h-[44px] items-center gap-1.5 font-mono font-medium text-[#1e1a16]"
        >
          <span>{copy.shaLink}</span>
          <ExternalLink className="size-3.5 shrink-0" aria-hidden="true" />
        </a>

        <a
          href="#download"
          data-testid="install-guidance-download-link"
          className="editorial-link inline-flex min-h-[44px] items-center gap-1 font-medium text-[#2c251e]"
        >
          <span>{moreOptionsLabel}</span>
          <ArrowDown className="size-3.5 shrink-0" aria-hidden="true" />
        </a>
      </div>
    </aside>
  );
}
