import type { Locale } from '../../content/siteCopy';
import type { CameraFeedId, RoomFilter } from '../../store/homeStore';

export interface NativePopoverStrings {
  menuBarHome: string;
  menuBarTip: string;
  homeTitle: string;
  demoBadge: string;
  activeUnit: string;
  studyClimateShort: string;
  allOffButton: (count: number) => string;
  allOffHolding: string;
  allOffExcludes: string;
  searchPlaceholder: string;
  searchMatches: (count: number) => string;
  searchEmptyTitle: string;
  searchEmptyHint: string;
  localCommandBadge: string;
  rooms: Record<RoomFilter, string>;
  sectionAll: string;
  sectionSearch: string;
  quickDrawerTitle: string;
  recentlyUsedLabel: string;
  recentlyUsedChips: Array<{
    id: 'ceiling40' | 'curtainsHalf' | 'acCool25' | 'nightLamp';
    label: string;
  }>;
  deviceRooms: {
    lamp: string;
    ceiling: string;
    lightBar: string;
    curtains: string;
    ac: string;
    plug: string;
    sensor: string;
    camera: string;
  };
  tileLabels: {
    lamp: string;
    ceiling: string;
    curtains: string;
    lightBar: string;
    lightBarOn: string;
    ac: string;
    plug: string;
  };
  lampPresets: {
    candle: string;
    warm: string;
    daylight: string;
  };
  curtainStops: {
    closed: string;
    half: string;
    open: string;
  };
  sensorTitle: string;
  sensorComfy: string;
  plugProtectedNote: string;
  cameraCardTitle: string;
  cameraCardSubtitle: string;
  cameraLiveBadge: string;
  cameraWindow: {
    title: string;
    loopbackBadge: string;
    videoOnlyBadge: string;
    pinOnTop: string;
    pinnedOnTop: string;
    rotateLabel: string;
    close: string;
    lensOn: string;
    lensOff: string;
    sleepTitle: string;
    wakeAction: string;
    motionLabel: string;
    nightAuto: string;
    nightOn: string;
    nightOff: string;
    feeds: Record<
      CameraFeedId,
      {
        name: string;
        room: string;
        status: string;
      }
    >;
  };
  appearanceLight: string;
  appearanceDark: string;
  statusFooter: string;
  exitFocusShort: string;
  mobilePanelTrigger: string;
  mobileCameraTrigger: string;
  focusCompactBanner: string;
  a11y: {
    panel: string;
    clearSearch: string;
    roomFilter: string;
    toggleDevice: (name: string) => string;
    cycleDevice: (name: string) => string;
    decreaseAcTemp: string;
    increaseAcTemp: string;
    refreshDevices: string;
    sceneGroup: string;
    rotateVideo: string;
    togglePinWindow: string;
    cameraSwitcher: string;
  };
}

export const NATIVE_POPOVER_COPY: Record<Locale, NativePopoverStrings> = {
  en: {
    menuBarHome: 'MenuBarHome',
    menuBarTip: 'Simulated macOS menu bar · ⌥M',
    homeTitle: 'My Home',
    demoBadge: 'Demo',
    activeUnit: 'on',
    studyClimateShort: 'Study 25.8° 58%',
    allOffButton: (count) => (count > 0 ? `All Off ${count}` : 'All Off'),
    allOffHolding: 'Holding 0.6s…',
    allOffExcludes: 'Excl. plug & cam (2)',
    searchPlaceholder: 'Search, pinyin (sftd), or command…',
    searchMatches: (count) => `${count} match${count === 1 ? '' : 'es'}`,
    searchEmptyTitle: 'No matching device',
    searchEmptyHint: 'Press Return to run as a local command',
    localCommandBadge: 'Local command',
    rooms: {
      all: 'All',
      study: 'Study',
      living: 'Living',
      entry: 'Entry',
    },
    sectionAll: 'All Devices',
    sectionSearch: 'Search Results',
    quickDrawerTitle: 'Shortcuts & Recently Used',
    recentlyUsedLabel: 'Recently Used',
    recentlyUsedChips: [
      { id: 'ceiling40', label: 'Ceiling 40%' },
      { id: 'curtainsHalf', label: 'Half Sunset' },
      { id: 'acCool25', label: 'Cool 25°C' },
      { id: 'nightLamp', label: 'Soft Night' },
    ],
    deviceRooms: {
      lamp: 'Study',
      ceiling: 'Living',
      lightBar: 'Study',
      curtains: 'Study',
      ac: 'Study',
      plug: 'Study',
      sensor: 'Study',
      camera: 'Entry',
    },
    tileLabels: {
      lamp: 'Desk Lamp',
      ceiling: 'Ceiling',
      curtains: 'Curtains',
      lightBar: 'Light Bar',
      lightBarOn: 'Desk wash',
      ac: 'Mi Wall AC',
      plug: 'Smart Plug',
    },
    lampPresets: {
      candle: '2200K',
      warm: '3200K',
      daylight: '5000K',
    },
    curtainStops: {
      closed: 'Closed',
      half: 'Half',
      open: 'Sunset Open',
    },
    sensorTitle: 'Study Climate',
    sensorComfy: 'Comfy',
    plugProtectedNote: 'Protected · 42W',
    cameraCardTitle: 'Front Entry Camera',
    cameraCardSubtitle: 'Entry · HA live · Click to view',
    cameraLiveBadge: 'LIVE',
    cameraWindow: {
      title: 'Live Camera · Home Assistant',
      loopbackBadge: 'HA · 127.0.0.1',
      videoOnlyBadge: 'Video only',
      pinOnTop: 'Pin on top',
      pinnedOnTop: 'Pinned',
      rotateLabel: 'Rotate 90°',
      close: 'Close camera view',
      lensOn: 'Lens on',
      lensOff: 'Lens off',
      sleepTitle: 'Camera is in sleep mode',
      wakeAction: 'Wake lens & watch live',
      motionLabel: 'Motion',
      nightAuto: 'Night: Auto',
      nightOn: 'Night: On',
      nightOff: 'Night: Off',
      feeds: {
        doorbell: {
          name: 'Front Entry Camera',
          room: 'Entry · HA Live',
          status: 'HLS / MJPEG',
        },
        study: {
          name: 'Study Camera',
          room: 'Study · HA Live',
          status: 'HLS / MJPEG',
        },
      },
    },
    appearanceLight: 'Switch to Dark appearance',
    appearanceDark: 'Switch to Light appearance',
    statusFooter: 'LAN UDP 54321 · Demo',
    exitFocusShort: 'Esc',
    mobilePanelTrigger: 'Panel',
    mobileCameraTrigger: 'Camera',
    focusCompactBanner: 'Blue iMac Panel Preview · Esc to exit',
    a11y: {
      panel: 'Interactive MenuBarHome macOS Classic panel',
      clearSearch: 'Clear search',
      roomFilter: 'Room filter',
      toggleDevice: (name) => `Toggle ${name}`,
      cycleDevice: (name) => `Cycle ${name}`,
      decreaseAcTemp: 'Decrease AC temperature',
      increaseAcTemp: 'Increase AC temperature',
      refreshDevices: 'Refresh devices',
      sceneGroup: 'Room lighting presets',
      rotateVideo: 'Rotate camera picture 90 degrees',
      togglePinWindow: 'Toggle pin window on top',
      cameraSwitcher: 'Switch Home Assistant camera',
    },
  },
  zh: {
    menuBarHome: 'MenuBarHome',
    menuBarTip: '模拟 macOS 菜单栏 · ⌥M',
    homeTitle: '我的家',
    demoBadge: '演示家',
    activeUnit: '台开启',
    studyClimateShort: '书房 25.8° 58%',
    allOffButton: (count) => (count > 0 ? `全关 ${count} 台` : '全关'),
    allOffHolding: '长按 0.6s…',
    allOffExcludes: '全关不含插座等 2 台',
    searchPlaceholder: '搜索设备、拼音 (sftd) 或输入口令…',
    searchMatches: (count) => `${count} 台`,
    searchEmptyTitle: '没有匹配的设备',
    searchEmptyHint: '按回车作为本地口令执行',
    localCommandBadge: '本地口令',
    rooms: {
      all: '全部',
      study: '书房',
      living: '客厅',
      entry: '玄关',
    },
    sectionAll: '全屋设备',
    sectionSearch: '搜索结果',
    quickDrawerTitle: '快捷操作与最近常用',
    recentlyUsedLabel: '最近常用',
    recentlyUsedChips: [
      { id: 'ceiling40', label: '吸顶灯 40%' },
      { id: 'curtainsHalf', label: '窗帘半开' },
      { id: 'acCool25', label: '制冷 25°C' },
      { id: 'nightLamp', label: '柔和夜灯' },
    ],
    deviceRooms: {
      lamp: '书房',
      ceiling: '客厅',
      lightBar: '书房',
      curtains: '书房',
      ac: '书房',
      plug: '书房',
      sensor: '书房',
      camera: '玄关',
    },
    tileLabels: {
      lamp: '米家台灯',
      ceiling: '吸顶灯',
      curtains: '电动窗帘',
      lightBar: '屏幕挂灯',
      lightBarOn: '桌面补光',
      ac: '米家壁挂空调',
      plug: '智能插座',
    },
    lampPresets: {
      candle: '2200K',
      warm: '3200K',
      daylight: '5000K',
    },
    curtainStops: {
      closed: '全关',
      half: '半开',
      open: '落日全开',
    },
    sensorTitle: '书房温湿度计',
    sensorComfy: '舒适',
    plugProtectedNote: '受保护 · 42W',
    cameraCardTitle: '前门摄像机',
    cameraCardSubtitle: '玄关 · HA 实时画面 · 点击查看',
    cameraLiveBadge: '实时',
    cameraWindow: {
      title: '实时画面 · Home Assistant',
      loopbackBadge: 'HA · 127.0.0.1',
      videoOnlyBadge: '仅画面',
      pinOnTop: '置顶小窗',
      pinnedOnTop: '已置顶',
      rotateLabel: '旋转 90°',
      close: '关闭摄像机画面',
      lensOn: '镜头 开',
      lensOff: '镜头 关',
      sleepTitle: '摄像机处于物理休眠状态',
      wakeAction: '唤醒镜头并观看',
      motionLabel: '移动侦测',
      nightAuto: '夜视：自动',
      nightOn: '夜视：开',
      nightOff: '夜视：关',
      feeds: {
        doorbell: {
          name: '前门摄像机',
          room: '玄关 · HA 实时流',
          status: 'HLS / MJPEG',
        },
        study: {
          name: '书房摄像机',
          room: '书房 · HA 实时流',
          status: 'HLS / MJPEG',
        },
      },
    },
    appearanceLight: '切换到深色外观',
    appearanceDark: '切换到浅色外观',
    statusFooter: '局域网 UDP 54321 · 演示',
    exitFocusShort: 'Esc',
    mobilePanelTrigger: '控制面板',
    mobileCameraTrigger: '实时画面',
    focusCompactBanner: '正在体验控制面板 · Esc 退出',
    a11y: {
      panel: '可交互的 MenuBarHome macOS 经典控制面板',
      clearSearch: '清空搜索',
      roomFilter: '按房间筛选',
      toggleDevice: (name) => `开关${name}`,
      cycleDevice: (name) => `切换${name}开合`,
      decreaseAcTemp: '调低空调温度',
      increaseAcTemp: '调高空调温度',
      refreshDevices: '刷新设备',
      sceneGroup: '书房场景切换',
      rotateVideo: '顺时针旋转摄像机画面 90 度',
      togglePinWindow: '切换置顶小窗',
      cameraSwitcher: '切换 Home Assistant 摄像机',
    },
  },
};

/** Authentic 24-hour Study Temperature & Humidity series for inline SensorSparklineView */
export const STUDY_CLIMATE_24H: Array<{ hour: string; temp: number; humidity: number }> = [
  { hour: '18:00', temp: 25.4, humidity: 57 },
  { hour: '20:00', temp: 25.1, humidity: 58 },
  { hour: '22:00', temp: 24.7, humidity: 60 },
  { hour: '00:00', temp: 24.2, humidity: 61 },
  { hour: '02:00', temp: 23.8, humidity: 62 },
  { hour: '04:00', temp: 23.5, humidity: 63 },
  { hour: '06:00', temp: 23.7, humidity: 62 },
  { hour: '08:00', temp: 24.3, humidity: 60 },
  { hour: '10:00', temp: 25.0, humidity: 58 },
  { hour: '12:00', temp: 25.9, humidity: 55 },
  { hour: '14:00', temp: 26.4, humidity: 54 },
  { hour: '16:00', temp: 26.1, humidity: 56 },
  { hour: '17:42', temp: 25.8, humidity: 58 },
];
