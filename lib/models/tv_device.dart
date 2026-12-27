import 'dart:convert';
import 'tv_brand.dart';

/// نموذج بيانات الشاشة المكتشفة أو المحفوظة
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
    this.upnpRenderingControlUrl,
    this.upnpAvTransportUrl,
  });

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
    String? upnpRenderingControlUrl,
    String? upnpAvTransportUrl,
  }) {
    return TvDevice(
      id: '${ip}_${protocol.name}',
      name: name,
      ip: ip,
      port: port ?? protocol.defaultPort,
      brand: brand,
      protocol: protocol,
      macAddress: macAddress,
      altMacAddress: altMacAddress,
      modelName: modelName,
      pairingToken: pairingToken,
      isPaired: isPaired,
      userRenamed: userRenamed,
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
    bool? isPaired,
    bool? userRenamed,
    String? upnpRenderingControlUrl,
    String? upnpAvTransportUrl,
  }) {
    return TvDevice(
      id: id ?? this.id,
      name: name ?? this.name,
      ip: ip ?? this.ip,
      port: port ?? this.port,
      brand: brand ?? this.brand,
      protocol: protocol ?? this.protocol,
      macAddress: macAddress ?? this.macAddress,
      altMacAddress: altMacAddress ?? this.altMacAddress,
      modelName: modelName ?? this.modelName,
      pairingToken: pairingToken ?? this.pairingToken,
      isPaired: isPaired ?? this.isPaired,
      userRenamed: userRenamed ?? this.userRenamed,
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
    return TvDevice(
      id: map['id'] as String? ?? '${map['ip']}_${protocol.name}',
      name: map['name'] as String? ?? 'شاشة ذكية',
      ip: map['ip'] as String,
      port: map['port'] as int? ?? protocol.defaultPort,
      brand: brand,
      protocol: protocol,
      macAddress: map['macAddress'] as String?,
      altMacAddress: map['altMacAddress'] as String?,
      modelName: map['modelName'] as String?,
      pairingToken: map['pairingToken'] as String?,
      isPaired: map['isPaired'] as bool? ?? false,
      userRenamed: map['userRenamed'] as bool? ?? false,
      upnpRenderingControlUrl: map['upnpRenderingControlUrl'] as String?,
      upnpAvTransportUrl: map['upnpAvTransportUrl'] as String?,
    );
  }

  String toJson() => jsonEncode(toMap());

  factory TvDevice.fromJson(String source) =>
      TvDevice.fromMap(jsonDecode(source) as Map<String, dynamic>);
}
