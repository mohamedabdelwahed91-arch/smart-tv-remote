import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../models/remote_command.dart';
import 'samsung_tizen_driver.dart';
import 'tv_driver.dart';

/// مشغل شاشات سامسونج الذكية الأقدم (موديلات ما قبل 2016 - C/D/E/F/H Series) عبر TCP منفذ 55000
class SamsungLegacyDriver extends TvDriver {
  static const String _appString = 'iphone..iapp.samsung';
  static const String _tvAppString = 'iphone.UN60F6300.iapp.samsung';

  Socket? _socket;

  SamsungLegacyDriver(super.device);

  @override
  Future<void> connect() async {
    await disconnect();
    updateState(TvConnectionState.connecting);
    try {
      _socket = await Socket.connect(
        device.ip,
        device.port,
        timeout: const Duration(seconds: 4),
      );
      _socket!.add(
        buildAuthPacket(
          localIp: _socket!.address.address,
          remoteName: 'Smart TV Remote',
        ),
      );
      await _socket!.flush();

      notifyDeviceUpdated(device.copyWith(isPaired: true));
      updateState(TvConnectionState.connected);
    } catch (_) {
      updateState(
        TvConnectionState.error,
        error:
            'تعذر الاتصال بشاشة سامسونج على منفذ 55000. إذا كانت شاشتك حديثة (2016+) اختر بروتوكول Samsung Tizen.',
      );
    }
  }

  @override
  Future<void> sendKey(RemoteKey key) async {
    if (_socket == null || state != TvConnectionState.connected) {
      await connect();
      if (_socket == null) return;
    }

    final keyCode = key == RemoteKey.power
        ? 'KEY_POWEROFF'
        : SamsungTizenDriver.mapKeyToSamsungCode(key);

    try {
      _socket!.add(buildKeyPacket(keyCode));
      await _socket!.flush();
    } catch (_) {
      await connect();
    }
  }

  static Uint8List buildAuthPacket({
    required String localIp,
    String localMac = '00-11-22-33-44-55',
    String remoteName = 'Smart TV Remote',
  }) {
    final ipB64 = base64Encode(utf8.encode(localIp));
    final macB64 = base64Encode(utf8.encode(localMac));
    final nameB64 = base64Encode(utf8.encode(remoteName));

    final inner = BytesBuilder()
      ..add([0x64, 0x00])
      ..add(_lenPrefixedAscii(ipB64))
      ..add(_lenPrefixedAscii(macB64))
      ..add(_lenPrefixedAscii(nameB64));

    final innerBytes = inner.toBytes();
    final outer = BytesBuilder()
      ..addByte(0x00)
      ..add(_lenPrefixedAscii(_appString))
      ..add(_uint16LE(innerBytes.length))
      ..add(innerBytes);

    return outer.toBytes();
  }

  static Uint8List buildKeyPacket(String samsungKey) {
    final keyB64 = base64Encode(utf8.encode(samsungKey));
    final inner = BytesBuilder()
      ..add([0x00, 0x00, 0x00])
      ..add(_lenPrefixedAscii(keyB64));

    final innerBytes = inner.toBytes();
    final outer = BytesBuilder()
      ..addByte(0x00)
      ..add(_lenPrefixedAscii(_tvAppString))
      ..add(_uint16LE(innerBytes.length))
      ..add(innerBytes);

    return outer.toBytes();
  }

  static Uint8List _lenPrefixedAscii(String value) {
    final bytes = ascii.encode(value);
    final b = BytesBuilder()
      ..add(_uint16LE(bytes.length))
      ..add(bytes);
    return b.toBytes();
  }

  static List<int> _uint16LE(int value) => [value & 0xFF, (value >> 8) & 0xFF];

  @override
  Future<void> disconnect() async {
    try {
      await _socket?.close();
      _socket?.destroy();
    } catch (_) {}
    _socket = null;
    if (state != TvConnectionState.disconnected) {
      updateState(TvConnectionState.disconnected);
    }
  }
}
