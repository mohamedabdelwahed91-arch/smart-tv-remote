/// جميع أزرار الريموت الموحدة التي تترجم لبروتوكول كل شاشة
enum RemoteKey {
  power,
  source,
  menu,
  info,
  guide,
  subtitle,

  // الأسهم والتنقل
  up,
  down,
  left,
  right,
  ok,
  back,
  home,
  exit,

  // الصوت والقنوات
  volUp,
  volDown,
  mute,
  chUp,
  chDown,
  chList,

  // أزرار الألوان (مهمة للريسيفر الداخلي في سامسونج وتوشيبا وهاير)
  red,
  green,
  yellow,
  blue,

  // الأرقام
  num0,
  num1,
  num2,
  num3,
  num4,
  num5,
  num6,
  num7,
  num8,
  num9,

  // التحكم في الميديا والفيديو
  play,
  pause,
  playPause,
  stop,
  rewind,
  fastForward,
}

/// اختصارات التطبيقات الشهيرة على الشاشات الذكية
enum TvAppShortcut {
  youtube,
  netflix,
  shahid,
  watchit,
  osnplus,
  yangoplay,
  primeVideo,
  browser;

  String get label {
    switch (this) {
      case TvAppShortcut.youtube:
        return 'YouTube';
      case TvAppShortcut.netflix:
        return 'Netflix';
      case TvAppShortcut.shahid:
        return 'شاهد Shahid';
      case TvAppShortcut.watchit:
        return 'واتش إت WATCH IT';
      case TvAppShortcut.osnplus:
        return 'OSN+';
      case TvAppShortcut.yangoplay:
        return 'يانغو بلاي';
      case TvAppShortcut.primeVideo:
        return 'Prime Video';
      case TvAppShortcut.browser:
        return 'المتصفح';
    }
  }

  /// معرفات تطبيقات Samsung Tizen الرسمية
  String get samsungAppId {
    switch (this) {
      case TvAppShortcut.youtube:
        return '111299001912';
      case TvAppShortcut.netflix:
        return '3201907018807';
      case TvAppShortcut.shahid:
        return '111477000821';
      case TvAppShortcut.watchit:
        return '3201905018434';
      case TvAppShortcut.osnplus:
        return '3202402034135';
      case TvAppShortcut.yangoplay:
        return '3202311033290';
      case TvAppShortcut.primeVideo:
        return '3201910019365';
      case TvAppShortcut.browser:
        return '3202010022079';
    }
  }

  /// روابط التشغيل المباشر (App Links) لنظام Android TV / Google TV (توشيبا وهاير)
  String get androidTvDeepLink {
    switch (this) {
      case TvAppShortcut.youtube:
        return 'https://www.youtube.com';
      case TvAppShortcut.netflix:
        return 'https://www.netflix.com/title';
      case TvAppShortcut.shahid:
        return 'https://shahid.mbc.net';
      case TvAppShortcut.watchit:
        return 'https://www.watchit.com';
      case TvAppShortcut.osnplus:
        return 'https://osnplus.com';
      case TvAppShortcut.yangoplay:
        return 'https://play.yango.com';
      case TvAppShortcut.primeVideo:
        return 'https://app.primevideo.com';
      case TvAppShortcut.browser:
        return 'https://www.google.com';
    }
  }

  /// مفاتيح التشغيل السريع لنظام VIDAA (توشيبا / هايسنس)
  String get vidaaKeyOrApp {
    switch (this) {
      case TvAppShortcut.youtube:
        return 'KEY_YOUTUBE';
      case TvAppShortcut.netflix:
        return 'KEY_NETFLIX';
      case TvAppShortcut.shahid:
        return 'Shahid';
      case TvAppShortcut.watchit:
        return 'WATCH IT';
      case TvAppShortcut.osnplus:
        return 'OSN+';
      case TvAppShortcut.yangoplay:
        return 'Yango Play';
      case TvAppShortcut.primeVideo:
        return 'KEY_PRIME';
      case TvAppShortcut.browser:
        return 'Browser';
    }
  }

  /// معرفات القنوات لنظام Roku TV
  String get rokuChannelId {
    switch (this) {
      case TvAppShortcut.youtube:
        return '837';
      case TvAppShortcut.netflix:
        return '12';
      case TvAppShortcut.shahid:
        return '150908';
      case TvAppShortcut.watchit:
        return '614832';
      case TvAppShortcut.osnplus:
        return '593291';
      case TvAppShortcut.yangoplay:
        return '742910';
      case TvAppShortcut.primeVideo:
        return '13';
      case TvAppShortcut.browser:
        return 'home';
    }
  }
}
