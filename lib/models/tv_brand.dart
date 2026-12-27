import 'package:flutter/material.dart';

/// الماركات المدعومة بشكل رئيسي في التطبيق
enum TvBrand {
  samsung,
  toshiba,
  haier,
  generic;

  String get arabicName {
    switch (this) {
      case TvBrand.samsung:
        return 'سامسونج';
      case TvBrand.toshiba:
        return 'توشيبا';
      case TvBrand.haier:
        return 'هاير';
      case TvBrand.generic:
        return 'شاشة سمارت عامة';
    }
  }

  String get englishName {
    switch (this) {
      case TvBrand.samsung:
        return 'SAMSUNG';
      case TvBrand.toshiba:
        return 'TOSHIBA';
      case TvBrand.haier:
        return 'HAIER';
      case TvBrand.generic:
        return 'SMART TV';
    }
  }

  Color get accentColor {
    switch (this) {
      case TvBrand.samsung:
        return const Color(0xFF2979FF);
      case TvBrand.toshiba:
        return const Color(0xFFFF3D57);
      case TvBrand.haier:
        return const Color(0xFF00E5FF);
      case TvBrand.generic:
        return const Color(0xFFAB47BC);
    }
  }

  TvProtocol get defaultProtocol {
    switch (this) {
      case TvBrand.samsung:
        return TvProtocol.samsungTizen;
      case TvBrand.toshiba:
        return TvProtocol.androidTvV2;
      case TvBrand.haier:
        return TvProtocol.androidTvV2;
      case TvBrand.generic:
        return TvProtocol.androidTvV2;
    }
  }

  List<TvProtocol> get supportedProtocols {
    switch (this) {
      case TvBrand.samsung:
        return [
          TvProtocol.samsungTizen,
          TvProtocol.samsungLegacy,
          TvProtocol.dlnaUpnp,
        ];
      case TvBrand.toshiba:
        return [
          TvProtocol.androidTvV2,
          TvProtocol.vidaaMqtt,
          TvProtocol.rokuEcp,
          TvProtocol.dlnaUpnp,
        ];
      case TvBrand.haier:
        return [
          TvProtocol.androidTvV2,
          TvProtocol.vidaaMqtt,
          TvProtocol.rokuEcp,
          TvProtocol.dlnaUpnp,
        ];
      case TvBrand.generic:
        return TvProtocol.values;
    }
  }

  static TvBrand detectFromText(String text) {
    final lower = text.toLowerCase();
    if (lower.contains('samsung') || lower.contains('tizen')) {
      return TvBrand.samsung;
    }
    if (lower.contains('toshiba') ||
        lower.contains('regza') ||
        lower.contains('hisense') ||
        lower.contains('vidaa')) {
      return TvBrand.toshiba;
    }
    if (lower.contains('haier')) {
      return TvBrand.haier;
    }
    return TvBrand.generic;
  }
}

/// بروتوكولات التحكم عبر شبكة الـ Wi-Fi
enum TvProtocol {
  /// شاشات سامسونج الحديثة (2016 وما بعدها - نظام Tizen عبر WebSocket 8002/8001)
  samsungTizen,

  /// شاشات سامسونج الأقدم (قبل 2016 عبر TCP 55000)
  samsungLegacy,

  /// شاشات Android TV و Google TV (الأغلب في توشيبا وهاير - عبر mTLS 6466/6467)
  androidTvV2,

  /// نظام VIDAA OS (الموجود في شاشات توشيبا وهايسنس عبر MQTT 36669)
  vidaaMqtt,

  /// شاشات Roku TV (بعض موديلات توشيبا وهاير عبر HTTP ECP 8060)
  rokuEcp,

  /// بروتوكول DLNA / UPnP العام (للتحكم في الصوت والوسائط في شاشات Linux السمارت)
  dlnaUpnp;

  String get arabicLabel {
    switch (this) {
      case TvProtocol.samsungTizen:
        return 'Samsung Tizen (شاشات سامسونج 2016+)';
      case TvProtocol.samsungLegacy:
        return 'Samsung Legacy (سامسونج قبل 2016)';
      case TvProtocol.androidTvV2:
        return 'Android TV / Google TV (توشيبا وهاير)';
      case TvProtocol.vidaaMqtt:
        return 'نظام VIDAA (توشيبا / هايسنس)';
      case TvProtocol.rokuEcp:
        return 'نظام Roku TV (توشيبا / هاير)';
      case TvProtocol.dlnaUpnp:
        return 'DLNA / UPnP عام (صوت وميديا للشاشات الأخرى)';
    }
  }

  int get defaultPort {
    switch (this) {
      case TvProtocol.samsungTizen:
        return 8002;
      case TvProtocol.samsungLegacy:
        return 55000;
      case TvProtocol.androidTvV2:
        return 6466;
      case TvProtocol.vidaaMqtt:
        return 36669;
      case TvProtocol.rokuEcp:
        return 8060;
      case TvProtocol.dlnaUpnp:
        return 1900;
    }
  }

  bool get supportsPinPairing {
    return this == TvProtocol.androidTvV2 || this == TvProtocol.vidaaMqtt;
  }
}
