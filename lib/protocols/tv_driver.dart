import 'dart:async';

import '../models/remote_command.dart';
import '../models/tv_brand.dart';
import '../models/tv_device.dart';
import 'android_tv_driver.dart';
import 'dlna_upnp_driver.dart';
import 'roku_ecp_driver.dart';
import 'samsung_legacy_driver.dart';
import 'samsung_tizen_driver.dart';
import 'vidaa_mqtt_driver.dart';

/// حالات الاتصال والاقتران بالشاشة
enum TvConnectionState {
  disconnected,
  connecting,

  /// انتظار الضغط على "سماح / Allow" على شاشة سامسونج
  awaitingTvApproval,

  /// انتظار إدخال كود الـ PIN الظاهر على شاشات Android TV أو VIDAA (توشيبا / هاير)
  awaitingPin,

  connected,
  error,
}

/// الواجهة الموحدة لجميع مشغلات الشاشات الذكية (Drivers)
abstract class TvDriver {
  TvDevice device;
  TvConnectionState _state = TvConnectionState.disconnected;
  String? _lastError;

  final StreamController<TvConnectionState> _stateController =
      StreamController<TvConnectionState>.broadcast();
  final StreamController<TvDevice> _deviceUpdateController =
      StreamController<TvDevice>.broadcast();

  TvDriver(this.device);

  TvConnectionState get state => _state;
  String? get lastError => _lastError;

  Stream<TvConnectionState> get stateStream => _stateController.stream;
  Stream<TvDevice> get deviceUpdatedStream => _deviceUpdateController.stream;

  void updateState(TvConnectionState newState, {String? error}) {
    _state = newState;
    _lastError = error;
    if (!_stateController.isClosed) {
      _stateController.add(newState);
    }
  }

  void notifyDeviceUpdated(TvDevice updated) {
    device = updated;
    if (!_deviceUpdateController.isClosed) {
      _deviceUpdateController.add(updated);
    }
  }

  int? get currentVolume => null;

  Future<void> connect();
  Future<void> requestNewPin() async {
    await connect();
  }
  Future<void> submitPairingPin(String pin) async {}
  Future<void> sendKey(RemoteKey key);
  Future<void> setVolumeLevel(int volume) async {}
  Future<void> changeInputSource(String sourceKey) async {
    await sendKey(RemoteKey.source);
  }
  Future<void> sendText(String text) async {}
  Future<void> launchApp(TvAppShortcut app) async {}
  Future<void> disconnect();

  void dispose() {
    disconnect();
    _stateController.close();
    _deviceUpdateController.close();
  }

  /// مصنع اختيار الـ Driver المناسب حسب بروتوكول الشاشة
  static TvDriver create(TvDevice device) {
    switch (device.protocol) {
      case TvProtocol.samsungTizen:
        return SamsungTizenDriver(device);
      case TvProtocol.samsungLegacy:
        return SamsungLegacyDriver(device);
      case TvProtocol.androidTvV2:
        return AndroidTvDriver(device);
      case TvProtocol.vidaaMqtt:
        return VidaaMqttDriver(device);
      case TvProtocol.rokuEcp:
        return RokuEcpDriver(device);
      case TvProtocol.dlnaUpnp:
        return DlnaUpnpDriver(device);
    }
  }
}
