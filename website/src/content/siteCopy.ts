import { APP_VERSION } from '../utils/appVersion';

export type Locale = 'en' | 'zh';
export type PlatformOS = 'macos' | 'windows';
export type DetectedOS = PlatformOS | 'other';

const REPO_URL = 'https://github.com/jryang2026-code/MenuBarHome';
const RELEASE_DOWNLOAD = `${REPO_URL}/releases/download/v${APP_VERSION}`;
const ASSET_PREFIX = `MenuBarHome-${APP_VERSION}`;

export const RELEASE_URLS = {
  repo: REPO_URL,
  release: `${REPO_URL}/releases/tag/v${APP_VERSION}`,
  macDmg: `${RELEASE_DOWNLOAD}/${ASSET_PREFIX}.dmg`,
  macSha256: `${RELEASE_DOWNLOAD}/${ASSET_PREFIX}.dmg.sha256`,
  macSbom: `${RELEASE_DOWNLOAD}/${ASSET_PREFIX}-macos.spdx.json`,
  winExe: `${RELEASE_DOWNLOAD}/${ASSET_PREFIX}-windows-x64-setup.exe`,
  winExeSha256: `${RELEASE_DOWNLOAD}/${ASSET_PREFIX}-windows-x64-setup.exe.sha256`,
  winMsi: `${RELEASE_DOWNLOAD}/${ASSET_PREFIX}-windows-x64.msi`,
  winMsiSha256: `${RELEASE_DOWNLOAD}/${ASSET_PREFIX}-windows-x64.msi.sha256`,
  winSbom: `${RELEASE_DOWNLOAD}/${ASSET_PREFIX}-windows-x64.spdx.json`,
  devicesDoc: `${REPO_URL}/blob/main/docs/supported-devices.md`,
  devicesDocZh: `${REPO_URL}/blob/main/docs/supported-devices.zh-CN.md`,
  faqDoc: `${REPO_URL}/blob/main/docs/faq.md`,
  faqDocZh: `${REPO_URL}/blob/main/docs/faq.zh-CN.md`,
  securityDoc: `${REPO_URL}/blob/main/SECURITY.md`,
  zhReadme: `${REPO_URL}/blob/main/README.zh-CN.md`,
} as const;

export const MAC_QUARANTINE_COMMAND =
  'xattr -dr com.apple.quarantine /Applications/MenuBarHome.app';

export const INSTALL_COMMANDS = {
  macos: `brew tap jryang2026-code/tap
brew trust --cask jryang2026-code/tap/menubarhome
brew install --cask jryang2026-code/tap/menubarhome`,
  windows: `$url = "${RELEASE_URLS.winExe}"
Invoke-WebRequest $url -OutFile "${ASSET_PREFIX}-windows-x64-setup.exe"
Get-FileHash .\\${ASSET_PREFIX}-windows-x64-setup.exe -Algorithm SHA256`,
} as const;

export interface FeatureCopy {
  id: 'bridge' | 'search' | 'all-off' | 'privacy';
  title: string;
  body: string;
  theme: 'sand' | 'paper';
  /** Windows-specific wording when the macOS copy names macOS-only behaviour. */
  winTitle?: string;
  winBody?: string;
}

export interface CameraSpotlightCopy {
  eyebrow: string;
  title: string;
  body: string;
  winBody: string;
  ctaOpen: string;
  specs: string[];
  winSpecs: string[];
  modalTitle: string;
  modalSubtitle: string;
  winModalSubtitle: string;
  liveBadge: string;
  loopbackBadge: string;
  videoOnlyBadge: string;
  rotateLabel: string;
  controlsTitle: string;
  lensOnLabel: string;
  lensOffLabel: string;
  sleepTitle: string;
  wakeAction: string;
  motionLabel: string;
  nightLabel: string;
  nightAuto: string;
  nightOn: string;
  nightOff: string;
  audioTitle: string;
  audioNote: string;
  winAudioTitle: string;
  winAudioNote: string;
  platformTitle: string;
  platformMac: string;
  platformWin: string;
  platformMiNote: string;
  closeLabel: string;
  camera: {
    name: string;
    room: string;
    streamLabel: string;
    winStreamLabel: string;
  };
}

export interface GitHubStatsCopy {
  starsLabel: string;
  downloadsLabel: string;
  totalDownloadsLabel: string;
  liveLabel: string;
}

export interface StarInviteCopy {
  eyebrow: string;
  title: string;
  titlePrefix: string;
  titleAccent: string;
  body: string;
  cta: string;
  ctaStarred: string;
  postDownloadNudge: string;
}

export interface InstallGuidanceCopy {
  titleMac: string;
  titleWin: string;
  moreOptionsMac: string;
  moreOptionsWin: string;
  copyCommandAria: string;
  copiedAnnouncement: string;
  closeAria: string;
}

export interface ShortcutItem {
  label: string;
  /** Windows label when the same keys do something different there. */
  winLabel?: string;
  macKeys: string[];
  winKeys: string[];
  note?: string;
}

export interface SiteDictionary {
  skipToContent: string;
  nav: {
    features: string;
    shortcuts: string;
    github: string;
    download: string;
    star: string;
    starred: string;
    langToggle: string;
    langAria: string;
    primaryAria: string;
  };
  stats: GitHubStatsCopy;
  starInvite: StarInviteCopy;
  hero: {
    eyebrow?: string;
    h1: string;
    h1Prefix?: string;
    h1Accent?: string;
    lead: string;
    downloadMac: string;
    downloadWin: string;
    switchToWin: string;
    switchToMac: string;
    secondaryCta: string;
    focusImacLabel: string;
    exitFocusLabel: string;
    focusBannerHint: string;
    stageHint: string;
    soundOn: string;
    soundOff: string;
    presets: {
      evening: string;
      focus: string;
      movie: string;
    };
    hud: {
      open: string;
      step: string;
    };
    popover: {
      allOffLabel: string;
      holdHint: string;
      lampName: string;
      ceilingName: string;
      lightBarName: string;
      curtainsName: string;
      curtainsOpen: string;
      curtainsHalf: string;
      curtainsClosed: string;
      acName: string;
      acOff: string;
      acCool: string;
      plugName: string;
      brightness: string;
      kelvin: string;
      undoBannerPrefix: string;
      undoBannerSuffix: string;
      undoAction: string;
      offLabel: string;
    };
  };
  features: {
    eyebrow?: string;
    h2: string;
    h2Prefix?: string;
    h2Accent?: string;
    lead: string;
    pauseDemos: string;
    resumeDemos: string;
    cameraSpotlight: CameraSpotlightCopy;
    items: FeatureCopy[];
  };
  shortcuts: {
    h2: string;
    lead: string;
    items: ShortcutItem[];
    surfacesLabel: string;
    surfaces: Array<{ name: string; detail: string }>;
  };
  download: {
    h2: string;
    lead: string;
    macTab: string;
    winTab: string;
    macCta: string;
    macSize: string;
    winCta: string;
    winSize: string;
    winMsiLink: string;
    msiShaLink: string;
    platformAria: string;
    unsupportedOsNote: string;
    terminalHeaderMac: string;
    terminalHeaderWin: string;
    copy: string;
    copied: string;
    shaLink: string;
    sbomLink: string;
    verifyPrefix: string;
    signingMac: string;
    signingWin: string;
    guidance: InstallGuidanceCopy;
    footprintNote: string;
    footprintNoteWin: string;
    stats: GitHubStatsCopy;
    starInvite: StarInviteCopy;
  };
  footer: {
    meta: string;
    links: {
      github: string;
      devices: string;
      faq: string;
      security: string;
      zhReadme: string;
    };
    copyright: string;
    navAria: string;
    privacyNote: string;
    licenses: string;
  };
}

const EN_STATS: GitHubStatsCopy = {
  starsLabel: 'Stars',
  downloadsLabel: 'Downloads',
  totalDownloadsLabel: 'Total downloads',
  liveLabel: 'GitHub live',
};

const EN_STAR_INVITE: StarInviteCopy = {
  eyebrow: 'MIT Open Source',
  title: 'Built in the open, light up a star.',
  titlePrefix: 'Built in the open, ',
  titleAccent: 'light up a star.',
  body: 'MenuBarHome is free and MIT-licensed with zero telemetry. A GitHub star helps more desktop users find it.',
  cta: 'Star on GitHub',
  ctaStarred: 'Starred on GitHub',
  postDownloadNudge: 'Like MenuBarHome? Leave a star on GitHub.',
};

const ZH_STATS: GitHubStatsCopy = {
  starsLabel: 'Stars',
  downloadsLabel: '次下载',
  totalDownloadsLabel: '累计下载',
  liveLabel: 'GitHub 实时',
};

const ZH_STAR_INVITE: StarInviteCopy = {
  eyebrow: 'MIT 开源免费',
  title: '开源共建，点亮一颗星。',
  titlePrefix: '开源共建，',
  titleAccent: '点亮一颗星。',
  body: 'MenuBarHome 完全开源、零遥测。一颗 GitHub Star，能让更多 macOS 与 Windows 用户发现它。',
  cta: '去 GitHub 点星',
  ctaStarred: '已去 GitHub 点星',
  postDownloadNudge: '下载已开始，顺手去 GitHub 点颗星支持开源？',
};

export const SITE_COPY: Record<Locale, SiteDictionary> = {
  en: {
    skipToContent: 'Skip to main content',
    nav: {
      features: 'Features',
      shortcuts: 'Shortcuts',
      github: 'GitHub',
      download: 'Download',
      star: 'Star',
      starred: 'Starred',
      langToggle: '中文',
      langAria: 'Switch language to Chinese',
      primaryAria: 'Primary',
    },
    stats: EN_STATS,
    starInvite: EN_STAR_INVITE,
    hero: {
      eyebrow: `v${APP_VERSION} · macOS & Windows`,
      h1: 'Smart home, in the menu bar.',
      h1Prefix: 'Smart home, in the ',
      h1Accent: 'menu bar.',
      lead: 'Direct Mi Home QR or Home Assistant for lights, AC, curtains, and live cameras.',
      downloadMac: 'Download for macOS',
      downloadWin: 'Download for Windows',
      switchToWin: 'Also for Windows 11',
      switchToMac: 'Also for macOS',
      secondaryCta: 'Inspect Panel',
      focusImacLabel: 'Inspect Panel',
      exitFocusLabel: 'Back to Study',
      focusBannerHint: 'Blue iMac view · Esc to return',
      stageHint: 'Click the Blue iMac to open the panel',
      soundOn: 'Sound On',
      soundOff: 'Sound Off',
      presets: {
        evening: 'Sunset',
        focus: 'Daylight',
        movie: 'Cinema',
      },
      hud: {
        open: 'Search',
        step: 'Dim',
      },
      popover: {
        allOffLabel: 'Hold All Off',
        holdHint: 'Hold 0.6s',
        lampName: 'Mi Desk Lamp 1S',
        ceilingName: 'Mi Ceiling Light',
        lightBarName: 'Monitor Light Bar',
        curtainsName: 'Motorized Curtains',
        curtainsOpen: 'Open · Sunset in',
        curtainsHalf: 'Half · Soft sun',
        curtainsClosed: 'Closed · Cozy',
        acName: 'Mi Wall AC',
        acOff: 'Standby',
        acCool: 'Cool',
        plugName: 'Mi Smart Plug',
        brightness: 'Brightness',
        kelvin: 'Warmth',
        undoBannerPrefix: 'Turned off',
        undoBannerSuffix: 'devices · Plug protected',
        undoAction: 'Undo',
        offLabel: 'Off',
      },
    },
    features: {
      eyebrow: 'Why MenuBarHome',
      h2: 'Every room, one keystroke.',
      h2Prefix: 'Every room, ',
      h2Accent: 'one keystroke.',
      lead: 'Native desktop control built around your keyboard, LAN, and Home Assistant live cameras.',
      pauseDemos: 'Pause motion',
      resumeDemos: 'Play motion',
      cameraSpotlight: {
        eyebrow: 'Home Assistant live view',
        title: 'Live HA cameras, routed over loopback',
        body: 'Click a Home Assistant camera card for a pinned floating window on macOS (127.0.0.1 HLS loopback relay + MJPEG/snapshot fallback; audio-capable HLS starts muted by default).',
        winBody: 'Click a Home Assistant camera card for an in-panel live modal backed by a pure-Rust 127.0.0.1 loopback proxy (per-session 128-bit path token, DNS pinning, MJPEG & snapshot fallback, video only).',
        ctaOpen: 'Preview live view',
        specs: ['127.0.0.1 Loopback', 'HLS · MJPEG · Snapshot', '90° Rotate · Muted'],
        winSpecs: ['127.0.0.1 Loopback', 'MJPEG · Snapshot', '90° Rotate · Video only'],
        modalTitle: 'Home Assistant Live Camera',
        modalSubtitle: '127.0.0.1 loopback · Listen-only HLS audio muted by default',
        winModalSubtitle: '127.0.0.1 Rust loopback proxy · MJPEG & snapshot (video only)',
        liveBadge: 'LIVE',
        loopbackBadge: 'HA · 127.0.0.1',
        videoOnlyBadge: 'Video only',
        rotateLabel: 'Rotate 90°',
        controlsTitle: 'Camera controls',
        lensOnLabel: 'Lens on',
        lensOffLabel: 'Lens sleep',
        sleepTitle: 'Camera is in sleep mode',
        wakeAction: 'Wake lens & watch live',
        motionLabel: 'Motion detection',
        nightLabel: 'Night vision',
        nightAuto: 'Auto',
        nightOn: 'On',
        nightOff: 'Off',
        audioTitle: 'Listen-only audio',
        audioNote: 'On macOS, HLS streams with an audio track start muted (mic stays off); MJPEG, snapshot, and no-audio streams stay labeled Video only.',
        winAudioTitle: 'Video only on Windows',
        winAudioNote: 'Home Assistant live view on Windows proxies MJPEG and snapshots over 127.0.0.1 (no HLS or audio track) and stays labeled Video only.',
        platformTitle: 'Platform notes',
        platformMac: 'macOS: pinned floating window (127.0.0.1 HLS loopback relay + MJPEG/snapshot fallback; listen-only HLS audio starts muted).',
        platformWin: 'Windows: in-panel live modal (pure-Rust 127.0.0.1 proxy, MJPEG/snapshot fallback, video only).',
        platformMiNote: 'Xiaomi Cloud cameras keep power (confirmed), night vision, and motion controls without live video.',
        closeLabel: 'Close camera preview',
        camera: {
          name: 'Front Entry Camera',
          room: 'Entry',
          streamLabel: 'HLS / MJPEG',
          winStreamLabel: 'MJPEG / Snapshot',
        },
      },
      items: [
        {
          id: 'bridge',
          title: 'Mi Home QR & Home Assistant, merged',
          body: 'Scan one QR across six Xiaomi regions or fuse Home Assistant with automatic dedup, LAN miIO UDP 54321, and a first-connection Demo wizard.',
          theme: 'paper',
        },
        {
          id: 'search',
          title: 'Pinyin search & local one-line commands',
          body: 'Press ⌥M inside a non-activating NSPanel to find devices (sftd), open ⌘K Recently Used, or run local one-line commands with inline diff preview.',
          theme: 'sand',
          winBody: 'Press Alt+M in the Windows 11 tray panel to find devices (sftd), open Ctrl+K Recently Used, or run local one-line commands with inline diff preview.',
        },
        {
          id: 'all-off',
          title: 'Guarded controls, 10–15s Undo & alerts',
          body: 'Hold 0.6s for All Off (plugs, cameras, vacuums & covers protected) with 10–15s Undo, second confirmation on risky loads, plus doorbell and safety alerts.',
          theme: 'sand',
        },
        {
          id: 'privacy',
          title: 'Native Classic panel, locked down by default',
          body: 'Swift 6 with zero third-party deps, Keychain storage, lock-screen block on by default, direct URL control off by default, and Ed25519 updates.',
          theme: 'paper',
          winTitle: 'Tauri v2 Classic tray, locked down by default',
          winBody: 'Tauri v2 Classic panel, Windows Credential Manager, lock-screen block on by default, direct URL control off by default, and Ed25519 updates.',
        },
      ],
    },
    shortcuts: {
      h2: 'Keyboard shortcuts and local commands.',
      lead: 'Open, search by pinyin, dim lights, and run local one-line commands from the keyboard.',
      items: [
        { label: 'Toggle panel (customizable)', macKeys: ['⌥', 'M'], winKeys: ['Alt', 'M'] },
        { label: 'Name, room, or pinyin search', macKeys: ['s', 'f', 't', 'd'], winKeys: ['s', 'f', 't', 'd'] },
        { label: 'Run local one-line command', macKeys: ['↩'], winKeys: ['Enter'] },
        { label: 'Toggle focused device', macKeys: ['↩'], winKeys: ['Enter'], note: 'Space' },
        { label: 'Step brightness, Kelvin, or temp', macKeys: ['←', '→'], winKeys: ['←', '→'] },
        { label: 'Shortcuts & Recently Used drawer', macKeys: ['⌘', 'K'], winKeys: ['Ctrl', 'K'] },
        { label: 'Cycle room tabs', macKeys: ['Tab'], winKeys: ['Tab'] },
        {
          label: 'Jump to top 9 devices',
          winLabel: 'Switch room',
          macKeys: ['1', '…', '9'],
          winKeys: ['1', '…', '9'],
        },
        { label: 'Hold All Off with 10–15s Undo', macKeys: ['Hold 0.6s'], winKeys: ['Hold 0.6s'] },
        { label: 'Clear search, close drawer, or dismiss', macKeys: ['Esc'], winKeys: ['Esc'] },
      ],
      surfacesLabel: 'Built-in control surfaces',
      surfaces: [
        {
          name: 'Local one-line commands',
          detail: 'Power, dimming, Kelvin, AC, fans, covers & state queries · inline diff preview',
        },
        {
          name: 'URL scheme control',
          detail: 'menubarhome:// · confirms by default (direct URL switch off by default)',
        },
      ],
    },
    download: {
      h2: 'Get MenuBarHome.',
      lead: 'MIT open source for macOS 14+ and Windows 11, with a first-connection wizard and offline Demo Home.',
      macTab: 'macOS 14+ Universal',
      winTab: 'Windows 11 x64',
      macCta: 'Download for macOS',
      macSize: `v${APP_VERSION} .dmg · arm64 & x86_64 · Swift 6`,
      winCta: 'Download for Windows',
      winSize: `v${APP_VERSION} .exe · Tauri v2 · Classic panel`,
      winMsiLink: 'Windows .msi installer',
      msiShaLink: '.msi SHA-256',
      platformAria: 'Target operating system',
      unsupportedOsNote:
        'MenuBarHome currently runs on macOS 14+ and Windows 11 only. Grab the installer on one of those computers.',
      terminalHeaderMac: 'Or install via Homebrew Cask',
      terminalHeaderWin: 'Or download and verify SHA-256 in PowerShell',
      copy: 'Copy',
      copied: 'Copied',
      shaLink: 'SHA-256 checksum',
      sbomLink: 'SPDX 2.3 SBOM',
      verifyPrefix: 'Verify build artifacts:',
      signingMac:
        'Locally signed without paid Apple notarization. Allow first launch in System Settings → Privacy & Security → Open Anyway (or xattr -dr com.apple.quarantine /Applications/MenuBarHome.app); updates verify offline Ed25519.',
      signingWin:
        'Unsigned open-source installer. On SmartScreen prompt, choose More info → Run anyway and verify the release SHA-256 checksum.',
      guidance: {
        titleMac: 'First launch on macOS',
        titleWin: 'First launch on Windows',
        moreOptionsMac: 'Homebrew & checksums',
        moreOptionsWin: 'PowerShell & .msi options',
        copyCommandAria: 'Copy macOS quarantine removal command',
        copiedAnnouncement: 'Command copied to clipboard',
        closeAria: 'Dismiss install guidance',
      },
      footprintNote: 'Native Swift 6 · 0 third-party Swift deps · Ed25519 updates',
      footprintNoteWin: 'Tauri v2 Classic panel · Rust loopback proxy · Ed25519 updates',
      stats: EN_STATS,
      starInvite: EN_STAR_INVITE,
    },
    footer: {
      meta: `MenuBarHome ${APP_VERSION} · MIT License · Unaffiliated with Xiaomi`,
      links: {
        github: 'GitHub',
        devices: 'Supported Devices',
        faq: 'FAQ',
        security: 'Security & Privacy',
        zhReadme: '中文 README',
      },
      copyright: '© 2026 MenuBarHome Contributors',
      navAria: 'Footer',
      privacyNote:
        'This site has no analytics or tracking. It only fetches public star and download counts from api.github.com.',
      licenses: 'Third-party licenses',
    },
  },
  zh: {
    skipToContent: '跳至正文内容',
    nav: {
      features: '核心特性',
      shortcuts: '快捷键',
      github: 'GitHub',
      download: '下载',
      star: '点星',
      starred: '已点星',
      langToggle: 'EN',
      langAria: 'Switch language to English',
      primaryAria: '主导航',
    },
    stats: ZH_STATS,
    starInvite: ZH_STAR_INVITE,
    hero: {
      eyebrow: `v${APP_VERSION} · macOS 与 Windows`,
      h1: '把家留在菜单栏。',
      h1Prefix: '把家留在',
      h1Accent: '菜单栏。',
      lead: '米家扫码或融合 Home Assistant，用键盘直控灯光、空调、窗帘与实时摄像机。',
      downloadMac: '下载 macOS 版',
      downloadWin: '下载 Windows 11 版',
      switchToWin: '也有 Windows 11 版',
      switchToMac: '也有 macOS 版',
      secondaryCta: '体验控制面板',
      focusImacLabel: '体验面板',
      exitFocusLabel: '返回书房',
      focusBannerHint: '已展开蓝色 iMac 视角 · 按 Esc 返回',
      stageHint: '点击蓝色 iMac 体验控制面板',
      soundOn: '音效开',
      soundOff: '音效关',
      presets: {
        evening: '日落傍晚',
        focus: '日光办公',
        movie: '拉帘观影',
      },
      hud: {
        open: '搜索',
        step: '调光',
      },
      popover: {
        allOffLabel: '长按全关',
        holdHint: '长按 0.6 秒',
        lampName: '米家台灯 1S',
        ceilingName: '米家吸顶灯',
        lightBarName: '显示器挂灯',
        curtainsName: '米家电动窗帘',
        curtainsOpen: '全开 · 落日洒入',
        curtainsHalf: '半开 · 柔和余晖',
        curtainsClosed: '闭合 · 静谧室内',
        acName: '米家壁挂空调',
        acOff: '已待机',
        acCool: '制冷',
        plugName: '米家智能插座',
        brightness: '亮度',
        kelvin: '色温',
        undoBannerPrefix: '已关闭',
        undoBannerSuffix: '台设备 · 插座受保护',
        undoAction: '撤销',
        offLabel: '已关闭',
      },
    },
    features: {
      eyebrow: '核心能力',
      h2: '全屋设备，一步直达。',
      h2Prefix: '全屋设备，',
      h2Accent: '一步直达。',
      lead: '围绕键盘效率、局域网直连与 Home Assistant 实时画面打造的原生控制中心。',
      pauseDemos: '暂停演示动效',
      resumeDemos: '播放演示动效',
      cameraSpotlight: {
        eyebrow: 'Home Assistant 实时画面',
        title: 'HA 摄像机实时画面，本地回环直看',
        body: '点击 Home Assistant 摄像机卡片即可在 macOS 打开置顶悬浮小窗（127.0.0.1 HLS 回环中继 + MJPEG/抓拍兜底，带音轨的 HLS 默认静音）。',
        winBody: '点击 Home Assistant 摄像机卡片在面板内打开实时弹窗，走纯 Rust 127.0.0.1 回环代理（单次会话 128 位路径令牌、DNS 钉扎），支持 MJPEG 与抓拍兜底（仅画面）。',
        ctaOpen: '体验实时画面',
        specs: ['127.0.0.1 本地回环', 'HLS · MJPEG · 抓拍', '90° 旋转 · 默认静音'],
        winSpecs: ['127.0.0.1 本地回环', 'MJPEG · 抓拍', '90° 旋转 · 仅画面'],
        modalTitle: 'Home Assistant 实时摄像机',
        modalSubtitle: '127.0.0.1 本地回环 · HLS 仅收听声音默认静音',
        winModalSubtitle: '127.0.0.1 纯 Rust 回环代理 · MJPEG 与抓拍（仅画面）',
        liveBadge: '实时',
        loopbackBadge: 'HA · 127.0.0.1',
        videoOnlyBadge: '仅画面',
        rotateLabel: '旋转 90°',
        controlsTitle: '摄像机控制',
        lensOnLabel: '镜头 开',
        lensOffLabel: '镜头休眠',
        sleepTitle: '摄像机处于物理休眠状态',
        wakeAction: '唤醒镜头并观看',
        motionLabel: '移动侦测',
        nightLabel: '夜视模式',
        nightAuto: '自动',
        nightOn: '开',
        nightOff: '关',
        audioTitle: '仅收听声音',
        audioNote: 'macOS 下检测到音轨的 HLS 默认静音，可按需开启仅收听声音；MJPEG、抓拍与无音轨流标注「仅画面」。',
        winAudioTitle: 'Windows 仅画面',
        winAudioNote: 'Windows 端 Home Assistant 实时画面走纯 Rust 127.0.0.1 代理，仅支持 MJPEG 与抓拍（无 HLS 与音轨），标注「仅画面」。',
        platformTitle: '双端说明',
        platformMac: 'macOS：置顶悬浮小窗（127.0.0.1 HLS 回环中继 + MJPEG/抓拍兜底，带音轨 HLS 默认静音）。',
        platformWin: 'Windows：面板内实时弹窗（纯 Rust 127.0.0.1 代理 + MJPEG/抓拍兜底，仅画面）。',
        platformMiNote: '米家云端摄像机保留电源（二次确认）、夜视与移动侦测控制，不提供实时视频画面。',
        closeLabel: '关闭画面预览',
        camera: {
          name: '前门摄像机',
          room: '玄关',
          streamLabel: 'HLS / MJPEG',
          winStreamLabel: 'MJPEG / 抓拍',
        },
      },
      items: [
        {
          id: 'bridge',
          title: '米家扫码与 Home Assistant 双源融合',
          body: '扫码直连小米云 6 大区域或融合 Home Assistant 自动去重，支持局域网 miIO UDP 54321，首次启动内置连接向导与离线演示家。',
          theme: 'paper',
        },
        {
          id: 'search',
          title: '拼音秒搜与本地一句话口令',
          body: '按 ⌥M 在不抢焦点的 NSPanel 中输入 sftd 找设备、⌘K 打开最近常用，或输入本地口令执行（多设备/高风险先看变更预览）。',
          theme: 'sand',
          winBody: '按 Alt+M 在 Windows 11 托盘面板输入 sftd 找设备、Ctrl+K 打开最近常用，或输入本地口令执行（多设备/高风险先看变更预览）。',
        },
        {
          id: 'all-off',
          title: '防误触确认、10–15 秒撤销与安全提醒',
          body: '长按 0.6 秒全关（默认保护插座、摄像机、扫地机与窗帘）并支持 10–15 秒撤销，高风险操作二次确认，内置门铃与安全提醒。',
          theme: 'sand',
        },
        {
          id: 'privacy',
          title: '原生经典面板，安全边界默认收紧',
          body: 'Swift 6 零第三方依赖，凭据独存钥匙串；默认开启锁屏拦截、关闭外部链接直控，应用内更新采用离线 Ed25519 验签。',
          theme: 'paper',
          winTitle: 'Tauri v2 经典托盘，安全边界默认收紧',
          winBody: 'Tauri v2 经典托盘面板，凭据存入 Windows 凭据管理器；默认开启锁屏拦截、关闭外部链接直控，更新采用 Ed25519 验签。',
        },
      ],
    },
    shortcuts: {
      h2: '快捷键与本地口令。',
      lead: '呼出面板、拼音搜索、调光与输入本地一句话口令，全程双手不离键盘。',
      items: [
        { label: '打开或收起面板（可自定义）', macKeys: ['⌥', 'M'], winKeys: ['Alt', 'M'] },
        { label: '名称、房间或拼音首字母搜索', macKeys: ['s', 'f', 't', 'd'], winKeys: ['s', 'f', 't', 'd'] },
        { label: '执行本地一句话口令', macKeys: ['↩'], winKeys: ['Enter'] },
        { label: '切换选中设备开关', macKeys: ['↩'], winKeys: ['Enter'], note: 'Space' },
        { label: '调节亮度、色温或温度', macKeys: ['←', '→'], winKeys: ['←', '→'] },
        { label: '快捷操作与最近常用抽屉', macKeys: ['⌘', 'K'], winKeys: ['Ctrl', 'K'] },
        { label: '轮转切换房间标签', macKeys: ['Tab'], winKeys: ['Tab'] },
        {
          label: '直达置顶前 9 台设备',
          winLabel: '切换房间',
          macKeys: ['1', '…', '9'],
          winKeys: ['1', '…', '9'],
        },
        { label: '长按全关与 10–15 秒撤销', macKeys: ['长按 0.6s'], winKeys: ['长按 0.6s'] },
        { label: '清空搜索、收起抽屉或关闭面板', macKeys: ['Esc'], winKeys: ['Esc'] },
      ],
      surfacesLabel: '内置控制入口',
      surfaces: [
        {
          name: '本地一句话口令',
          detail: '开关、调光、色温、空调、风速、窗帘与状态查询 · 执行前变更预览',
        },
        {
          name: 'URL Scheme 控制',
          detail: 'menubarhome:// · 默认弹窗确认（外部链接直控开关默认关闭）',
        },
      ],
    },
    download: {
      h2: '获取 MenuBarHome。',
      lead: 'MIT 开源免费，支持 macOS 14+ 与 Windows 11，首次启动内置连接向导与离线演示家。',
      macTab: 'macOS 14+ 通用版',
      winTab: 'Windows 11 x64',
      macCta: '下载 macOS 安装包',
      macSize: `v${APP_VERSION} .dmg · arm64 & x86_64 · Swift 6`,
      winCta: '下载 Windows 安装包',
      winSize: `v${APP_VERSION} .exe · Tauri v2 · 经典面板`,
      winMsiLink: 'Windows .msi 企业安装包',
      msiShaLink: '.msi SHA-256',
      platformAria: '目标操作系统',
      unsupportedOsNote: 'MenuBarHome 目前仅支持 macOS 14+ 与 Windows 11，请在对应电脑上下载安装。',
      terminalHeaderMac: '或通过 Homebrew Cask 安装',
      terminalHeaderWin: '或在 PowerShell 中下载并校验 SHA-256',
      copy: '复制',
      copied: '已复制',
      shaLink: 'SHA-256 校验值',
      sbomLink: 'SPDX 2.3 SBOM',
      verifyPrefix: '构建完整性校验：',
      signingMac:
        '个人开源项目采用本地签名，首次打开请在「系统设置 → 隐私与安全性」点击「仍要打开」（或运行 xattr -dr com.apple.quarantine /Applications/MenuBarHome.app）；更新支持离线 Ed25519 验签。',
      signingWin:
        '无商业代码签名证书。若 SmartScreen 提示，点「更多信息 → 仍要运行」并核对官方 SHA-256 校验值。',
      guidance: {
        titleMac: 'macOS 首次打开提示',
        titleWin: 'Windows 首次运行提示',
        moreOptionsMac: 'Homebrew 与校验值',
        moreOptionsWin: 'PowerShell 与 .msi 安装包',
        copyCommandAria: '复制 macOS 解除隔离命令',
        copiedAnnouncement: '命令已复制到剪贴板',
        closeAria: '关闭安装提示',
      },
      footprintNote: '原生 Swift 6 · 零第三方 Swift 依赖 · Ed25519 验签更新',
      footprintNoteWin: 'Tauri v2 经典面板 · 纯 Rust 回环代理 · Ed25519 验签更新',
      stats: ZH_STATS,
      starInvite: ZH_STAR_INVITE,
    },
    footer: {
      meta: `MenuBarHome ${APP_VERSION} · MIT 开源协议 · 与小米官方无隶属关系`,
      links: {
        github: 'GitHub',
        devices: '支持设备清单',
        faq: '常见问题',
        security: '安全与隐私',
        zhReadme: '中文说明',
      },
      copyright: '© 2026 MenuBarHome Contributors',
      navAria: '页脚导航',
      privacyNote: '本站无任何统计或追踪，仅从 api.github.com 读取公开的 Star 与下载数。',
      licenses: '第三方许可',
    },
  },
};
