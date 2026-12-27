import 'package:http/http.dart' as http;

import '../models/remote_command.dart';
import '../services/wol_service.dart';
import 'tv_driver.dart';

/// مشغل شاشات Roku TV (المتوفر في بعض موديلات شاشات توشيبا وهاير) عبر بروتوكول ECP HTTP منفذ 8060
class RokuEcpDriver extends TvDriver {
  RokuEcpDriver(super.device);

  String get _baseUrl => 'http://${device.ip}:${device.port}';

  @override
  Future<void> connect() async {
    updateState(TvConnectionState.connecting);
    try {
      final resp = await http
          .get(Uri.parse('$_baseUrl/query/device-info'))
          .timeout(const Duration(seconds: 4));
      if (resp.statusCode == 200) {
        notifyDeviceUpdated(device.copyWith(isPaired: true));
        updateState(TvConnectionState.connected);
        return;
      }
    } catch (_) {}

    updateState(
      TvConnectionState.error,
      error: 'تعذر الوصول لشاشة Roku على (${device.ip}:${device.port}).',
    );
  }

  @override
  Future<void> sendKey(RemoteKey key) async {
    if (key == RemoteKey.power &&
        state != TvConnectionState.connected &&
        device.macAddress != null) {
      await WolService.wakeUp(
        macAddress: device.macAddress!,
        targetIp: device.ip,
      );
    }

    final rokuKey = _mapKey(key);
    try {
      final resp = await http
          .post(Uri.parse('$_baseUrl/keypress/$rokuKey'))
          .timeout(const Duration(seconds: 2));
      if (resp.statusCode == 200 && state != TvConnectionState.connected) {
        updateState(TvConnectionState.connected);
      }
    } catch (_) {
      updateState(
        TvConnectionState.error,
        error: 'تعذر إرسال الأمر للشاشة. تحقق من اتصال الواي فاي.',
      );
    }
  }

  @override
  Future<void> sendText(String text) async {
    for (final rune in text.runes) {
      final ch = Uri.encodeComponent(String.fromCharCode(rune));
      try {
        await http
            .post(Uri.parse('$_baseUrl/keypress/Lit_$ch'))
            .timeout(const Duration(seconds: 1));
      } catch (_) {}
    }
  }

  @override
  Future<void> launchApp(TvAppShortcut app) async {
    if (app == TvAppShortcut.browser) {
      await sendKey(RemoteKey.home);
      return;
    }
    try {
      await http
          .post(Uri.parse('$_baseUrl/launch/${app.rokuChannelId}'))
          .timeout(const Duration(seconds: 3));
    } catch (_) {}
  }

  String _mapKey(RemoteKey key) {
    switch (key) {
      case RemoteKey.power:
        return 'Power';
      case RemoteKey.source:
        return 'InputHDMI1';
      case RemoteKey.menu:
      case RemoteKey.info:
      case RemoteKey.subtitle:
        return 'Info';
      case RemoteKey.guide:
      case RemoteKey.chList:
        return 'Guide';
      case RemoteKey.up:
        return 'Up';
      case RemoteKey.down:
        return 'Down';
      case RemoteKey.left:
        return 'Left';
      case RemoteKey.right:
        return 'Right';
      case RemoteKey.ok:
        return 'Select';
      case RemoteKey.back:
      case RemoteKey.exit:
        return 'Back';
      case RemoteKey.home:
        return 'Home';
      case RemoteKey.volUp:
        return 'VolumeUp';
      case RemoteKey.volDown:
        return 'VolumeDown';
      case RemoteKey.mute:
        return 'VolumeMute';
      case RemoteKey.chUp:
        return 'ChannelUp';
      case RemoteKey.chDown:
        return 'ChannelDown';
      case RemoteKey.red:
        return 'InstantReplay';
      case RemoteKey.green:
        return 'Search';
      case RemoteKey.yellow:
        return 'Info';
      case RemoteKey.blue:
        return 'Play';
      case RemoteKey.num0:
        return 'Lit_0';
      case RemoteKey.num1:
        return 'Lit_1';
      case RemoteKey.num2:
        return 'Lit_2';
      case RemoteKey.num3:
        return 'Lit_3';
      case RemoteKey.num4:
        return 'Lit_4';
      case RemoteKey.num5:
        return 'Lit_5';
      case RemoteKey.num6:
        return 'Lit_6';
      case RemoteKey.num7:
        return 'Lit_7';
      case RemoteKey.num8:
        return 'Lit_8';
      case RemoteKey.num9:
        return 'Lit_9';
      case RemoteKey.play:
      case RemoteKey.pause:
      case RemoteKey.playPause:
        return 'Play';
      case RemoteKey.stop:
        return 'Back';
      case RemoteKey.rewind:
        return 'Rev';
      case RemoteKey.fastForward:
        return 'Fwd';
    }
  }

  @override
  Future<void> disconnect() async {
    if (state != TvConnectionState.disconnected) {
      updateState(TvConnectionState.disconnected);
    }
  }
}
