import 'dart:convert';
import 'tv_brand.dart';

/// نموذج بيانات الشاشة المكتشفة أو المسجلة بشكل دائم (بهوية فيزيائية ثابتة عبر عنوان الـ MAC)
class TvDevice {
  final String id;
  final String name;
  final String ip;
  final int port;
  final TvBrand brand;
  final TvProtocol protocol;
  final String? macAddress;
  final String? altMacAddress;
  final String? modelName;
  final String? pairingToken;
  final bool isPaired;
  final bool userRenamed;
  final bool userEditedBrand;
  final bool isRegistered;
  final String? upnpRenderingControlUrl;
  final String? upnpAvTransportUrl;

  const TvDevice({
    required this.id,
    required this.name,
    required this.ip,
    required this.port,
    required this.brand,
    required this.protocol,
    this.macAddress,
    this.altMacAddress,
    this.modelName,
    this.pairingToken,
    this.isPaired = false,
    this.userRenamed = false,
    this.userEditedBrand = false,
    this.isRegistered = false,
    this.upnpRenderingControlUrl,
    this.upnpAvTransportUrl,
  });

  static String? normalizeMac(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    final hex = raw.replaceAll(RegExp(r'[^0-9a-fA-F]'), '').toUpperCase();
    if (hex.length != 12 ||
        hex == '000000000000' ||
        hex == 'FFFFFFFFFFFF') {
      return null;
    }
    return List.generate(6, (i) => hex.substring(i * 2, i * 2 + 2)).join(':');
  }

  static String buildStableId(
    String ip,
    TvProtocol protocol,
    String? macAddress,
  ) {
    final normMac = normalizeMac(macAddress);
    if (normMac != null) {
      return 'mac_${normMac.replaceAll(':', '')}_${protocol.name}';
    }
    return '${ip}_${protocol.name}';
  }

  static bool isGenericFallbackName(String? name) {
    if (name == null || name.trim().isEmpty) return true;
    final trimmed = name.trim();
    return RegExp(
          r'^شاشة\s+(سامسونج|توشيبا|هاير|ذكية|سمارت|Android TV|Roku)',
          caseSensitive: false,
        ).hasMatch(trimmed) &&
        RegExp(r'\(\d+\.\d+\.\d+\.\d+\)$').hasMatch(trimmed);
  }

  factory TvDevice.create({
    required String name,
    required String ip,
    required TvBrand brand,
    required TvProtocol protocol,
    int? port,
    String? macAddress,
    String? altMacAddress,
    String? modelName,
    String? pairingToken,
    bool isPaired = false,
    bool userRenamed = false,
    bool userEditedBrand = false,
    bool isRegistered = false,
    String? upnpRenderingControlUrl,
    String? upnpAvTransportUrl,
  }) {
    final normMac = normalizeMac(macAddress);
    final normAlt = normalizeMac(altMacAddress);
    return TvDevice(
      id: buildStableId(ip, protocol, normMac),
      name: name,
      ip: ip,
      port: port ?? protocol.defaultPort,
      brand: brand,
      protocol: protocol,
      macAddress: normMac,
      altMacAddress: normAlt,
      modelName: modelName,
      pairingToken: pairingToken,
      isPaired: isPaired,
      userRenamed: userRenamed,
      userEditedBrand: userEditedBrand,
      isRegistered: isRegistered,
      upnpRenderingControlUrl: upnpRenderingControlUrl,
      upnpAvTransportUrl: upnpAvTransportUrl,
    );
  }

  TvDevice copyWith({
    String? id,
    String? name,
    String? ip,
    int? port,
    TvBrand? brand,
    TvProtocol? protocol,
    String? macAddress,
    String? altMacAddress,
    String? modelName,
    String? pairingToken,
    bool clearPairingToken = false,
    bool? isPaired,
    bool? userRenamed,
    bool? userEditedBrand,
    bool? isRegistered,
    String? upnpRenderingControlUrl,
    String? upnpAvTransportUrl,
  }) {
    final nextIp = ip ?? this.ip;
    final nextProto = protocol ?? this.protocol;
    final nextMac = normalizeMac(macAddress) ?? this.macAddress;
    final nextAlt = normalizeMac(altMacAddress) ?? this.altMacAddress;
    return TvDevice(
      id: id ?? buildStableId(nextIp, nextProto, nextMac),
      name: name ?? this.name,
      ip: nextIp,
      port: port ?? this.port,
      brand: brand ?? this.brand,
      protocol: nextProto,
      macAddress: nextMac,
      altMacAddress: nextAlt,
      modelName: modelName ?? this.modelName,
      pairingToken:
          clearPairingToken ? null : (pairingToken ?? this.pairingToken),
      isPaired: isPaired ?? this.isPaired,
      userRenamed: userRenamed ?? this.userRenamed,
      userEditedBrand: userEditedBrand ?? this.userEditedBrand,
      isRegistered: isRegistered ?? this.isRegistered,
      upnpRenderingControlUrl:
          upnpRenderingControlUrl ?? this.upnpRenderingControlUrl,
      upnpAvTransportUrl: upnpAvTransportUrl ?? this.upnpAvTransportUrl,
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'name': name,
      'ip': ip,
      'port': port,
      'brand': brand.name,
      'protocol': protocol.name,
      'macAddress': macAddress,
      'altMacAddress': altMacAddress,
      'modelName': modelName,
      'pairingToken': pairingToken,
      'isPaired': isPaired,
      'userRenamed': userRenamed,
      'userEditedBrand': userEditedBrand,
      'isRegistered': isRegistered,
      'upnpRenderingControlUrl': upnpRenderingControlUrl,
      'upnpAvTransportUrl': upnpAvTransportUrl,
    };
  }

  factory TvDevice.fromMap(Map<String, dynamic> map) {
    final brand = TvBrand.values.firstWhere(
      (b) => b.name == map['brand'],
      orElse: () => TvBrand.generic,
    );
    final protocol = TvProtocol.values.firstWhere(
      (p) => p.name == map['protocol'],
      orElse: () => brand.defaultProtocol,
    );
    final ip = (map['ip'] as String? ?? '').trim();
    final normMac = normalizeMac(map['macAddress'] as String?);
    final normAlt = normalizeMac(map['altMacAddress'] as String?);
    return TvDevice(
      id: buildStableId(ip, protocol, normMac),
      name: map['name'] as String? ?? 'شاشة ذكية',
      ip: ip,
      port: (map['port'] as num?)?.toInt() ?? protocol.defaultPort,
      brand: brand,
      protocol: protocol,
      macAddress: normMac,
      altMacAddress: normAlt,
      modelName: map['modelName'] as String?,
      pairingToken: map['pairingToken'] as String?,
      isPaired: map['isPaired'] as bool? ?? false,
      userRenamed: map['userRenamed'] as bool? ?? false,
      userEditedBrand: map['userEditedBrand'] as bool? ?? false,
      isRegistered: map['isRegistered'] as bool? ?? true,
      upnpRenderingControlUrl: map['upnpRenderingControlUrl'] as String?,
      upnpAvTransportUrl: map['upnpAvTransportUrl'] as String?,
    );
  }

  String toJson() => jsonEncode(toMap());

  factory TvDevice.fromJson(String source) =>
      TvDevice.fromMap(jsonDecode(source) as Map<String, dynamic>);
}
