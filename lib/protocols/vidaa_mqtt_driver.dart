import 'dart:async';
import 'dart:convert';

import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';

import '../models/remote_command.dart';
import '../services/wol_service.dart';
import 'tv_driver.dart';

/// مشغل شاشات توشيبا وهايسنس بنظام VIDAA OS عبر بروتوكول MQTT المحلي (منفذ 36669)
/// يدعم كل من الاتصال المشفر TLS (للموديلات الحديثة) والاتصال العادي (للموديلات الأقدم)
/// مع دعم الاقتران بكود الـ PIN المكون من 4 أرقام الظاهر على الشاشة.
class VidaaMqttDriver extends TvDriver {
  static const String _mqttUser = 'hisenseservice';
  static const String _mqttPass = 'multimqttservice';
  static const String _clientMac = '02:1A:2B:3C:4D:5E';
  static const String _clientId = '$_clientMac\$normal';

  MqttServerClient? _client;
  StreamSubscription<List<MqttReceivedMessage<MqttMessage>>>? _updatesSub;

  VidaaMqttDriver(super.device);

  @override
  Future<void> connect() async {
    await disconnect();
    updateState(TvConnectionState.connecting);

    // المحاولة الأولى: MQTT فوق TLS (شاشات توشيبا VIDAA الحديثة)
    final tlsConnected = await _tryConnectMqtt(useTls: true);
    if (!tlsConnected) {
      // المحاولة الثانية: MQTT بدون تشفير (إصدارات VIDAA الأقدم)
      final plainConnected = await _tryConnectMqtt(useTls: false);
      if (!plainConnected) {
        updateState(
          TvConnectionState.error,
          error:
              'تعذر الاتصال بشاشة VIDAA على (${device.ip}:36669). تأكد أن الشاشة مفتوحة أو جرب بروتوكول Android TV إذا كانت شاشتك تعمل بنظام جوجل.',
        );
        return;
      }
    }

    _setupSubscriptions();

    updateState(TvConnectionState.connected);
    // لا نرسل gettvstate إذا كانت الشاشة مقترنة مسبقاً حتى لا تعيد شاشات VIDAA إظهار نافذة كود جديد
    if (!device.isPaired) {
      _publishRaw(
        '/remoteapp/tv/ui_service/$_clientId/actions/gettvstate',
        '',
      );
    }
  }

  Future<bool> _tryConnectMqtt({required bool useTls}) async {
    final sessionMqttId = 'pyvidaa_${DateTime.now().millisecondsSinceEpoch}';
    final client = MqttServerClient.withPort(
      device.ip,
      sessionMqttId,
      device.port,
    );
    client.logging(on: false);
    client.keepAlivePeriod = 30;
    client.connectTimeoutPeriod = 4500;
    client.setProtocolV311();
    client.secure = useTls;
    if (useTls) {
      client.onBadCertificate = (dynamic _) => true;
    }

    client.onDisconnected = () {
      if (state == TvConnectionState.connected) {
        updateState(TvConnectionState.disconnected);
      }
    };

    client.connectionMessage = MqttConnectMessage()
        .withClientIdentifier(sessionMqttId)
        .authenticateAs(_mqttUser, _mqttPass)
        .startClean();

    try {
      final status = await client.connect();
      if (status?.state == MqttConnectionState.connected) {
        _client = client;
        return true;
      }
    } catch (_) {}

    try {
      client.disconnect();
    } catch (_) {}
    return false;
  }

  void _setupSubscriptions() {
    if (_client == null) return;
    _client!.subscribe(
      '/remoteapp/mobile/$_clientId/#',
      MqttQos.atMostOnce,
    );
    _client!.subscribe(
      '/remoteapp/mobile/broadcast/#',
      MqttQos.atMostOnce,
    );

    _updatesSub = _client!.updates?.listen((events) {
      if (events.isEmpty) return;
      final topic = events.first.topic;
      final msg = events.first.payload;
      if (msg is! MqttPublishMessage) return;

      final payload =
          MqttPublishPayload.bytesToStringAsString(msg.payload.message);

      // فحص طلب الاقتران بكود 4 أرقام من الشاشة
      if (topic.contains('authentication') && !topic.contains('authenticationcode')) {
        if (topic.endsWith('/authentication') ||
            payload.contains('"authentication"')) {
          updateState(TvConnectionState.awaitingPin);
        }
      }

      if (topic.endsWith('/authenticationcode')) {
        // رد الشاشة على كود الـ PIN: {"result": 1} يعني نجاح الاقتران
        if (payload.contains('"result":1') ||
            payload.contains('"result": 1')) {
          notifyDeviceUpdated(device.copyWith(isPaired: true));
          updateState(TvConnectionState.connected);
          _publishRaw(
            '/remoteapp/tv/ui_service/$_clientId/actions/authenticationcodeclose',
            '',
          );
          _publishRaw(
            '/remoteapp/tv/platform_service/$_clientId/data/gettoken',
            jsonEncode({'refreshtoken': ''}),
          );
        } else {
          updateState(
            TvConnectionState.awaitingPin,
            error: 'كود الـ PIN غير صحيح. أدخل الـ 4 أرقام الظاهرة على الشاشة.',
          );
        }
      }
    });
  }

  @override
  Future<void> submitPairingPin(String pin) async {
    final cleanPin = pin
        .trim()
        .replaceAllMapped(
          RegExp(r'[٠-٩]'),
          (m) => String.fromCharCode(0x30 + (m.group(0)!.codeUnitAt(0) - 0x0660)),
        )
        .replaceAllMapped(
          RegExp(r'[۰-۹]'),
          (m) => String.fromCharCode(0x30 + (m.group(0)!.codeUnitAt(0) - 0x06f0)),
        );
    final pinInt = int.tryParse(cleanPin);
    if (pinInt == null) return;
    // يجب إرسال authNum كرقم صحيح Integer وليس نصاً وفق بروتوكول VIDAA
    final jsonBody = jsonEncode({
      'authNum': pinInt,
    });
    _publishRaw(
      '/remoteapp/tv/ui_service/$_clientId/actions/authenticationcode',
      jsonBody,
    );
  }

  @override
  Future<void> sendKey(RemoteKey key) async {
    if (key == RemoteKey.power &&
        state != TvConnectionState.connected &&
        device.macAddress != null &&
        device.macAddress!.isNotEmpty) {
      await WolService.wakeUp(
        macAddress: device.macAddress!,
        targetIp: device.ip,
      );
      return;
    }

    if (_client == null ||
        _client!.connectionStatus?.state != MqttConnectionState.connected) {
      await connect();
      if (_client == null) return;
    }

    final vidaaKey = mapKeyToVidaaCode(key);
    _publishRaw(
      '/remoteapp/tv/remote_service/$_clientId/actions/sendkey',
      vidaaKey,
    );
  }

  @override
  Future<void> sendText(String text) async {
    if (_client == null) return;
    for (final rune in text.runes) {
      final ch = String.fromCharCode(rune);
      final token = ch == ' '
          ? 'Lit_SPACE'
          : (ch == '\n' ? 'Lit_ENTER' : 'Lit_$ch');
      _publishRaw(
        '/remoteapp/tv/remote_service/$_clientId/actions/input',
        token,
      );
      await Future<void>.delayed(const Duration(milliseconds: 160));
    }
  }

  @override
  Future<void> launchApp(TvAppShortcut app) async {
    if (_client == null) await connect();
    if (_client == null) return;

    if (app.vidaaKeyOrApp.startsWith('KEY_')) {
      _publishRaw(
        '/remoteapp/tv/remote_service/$_clientId/actions/sendkey',
        app.vidaaKeyOrApp,
      );
    } else {
      final payload = jsonEncode({
        'name': app.vidaaKeyOrApp,
        'urlType': 37,
        'storeType': 0,
        'url': app.androidTvDeepLink,
      });
      _publishRaw(
        '/remoteapp/tv/ui_service/$_clientId/actions/launchapp',
        payload,
      );
    }
  }

  void _publishRaw(String topic, String message) {
    if (_client?.connectionStatus?.state != MqttConnectionState.connected) {
      return;
    }
    final builder = MqttClientPayloadBuilder()..addUTF8String(message);
    _client!.publishMessage(topic, MqttQos.atMostOnce, builder.payload!);
  }

  static String mapKeyToVidaaCode(RemoteKey key) {
    switch (key) {
      case RemoteKey.power:
        return 'KEY_POWER';
      case RemoteKey.source:
        return 'KEY_SOURCES';
      case RemoteKey.menu:
        return 'KEY_MENU';
      case RemoteKey.info:
        return 'KEY_INFO';
      case RemoteKey.guide:
        return 'KEY_EPG';
      case RemoteKey.up:
        return 'KEY_UP';
      case RemoteKey.down:
        return 'KEY_DOWN';
      case RemoteKey.left:
        return 'KEY_LEFT';
      case RemoteKey.right:
        return 'KEY_RIGHT';
      case RemoteKey.ok:
        return 'KEY_OK';
      case RemoteKey.back:
        return 'KEY_RETURNS';
      case RemoteKey.home:
        return 'KEY_HOME';
      case RemoteKey.exit:
        return 'KEY_EXIT';
      case RemoteKey.volUp:
        return 'KEY_VOLUMEUP';
      case RemoteKey.volDown:
        return 'KEY_VOLUMEDOWN';
      case RemoteKey.mute:
        return 'KEY_MUTE';
      case RemoteKey.chUp:
        return 'KEY_CHANNELUP';
      case RemoteKey.chDown:
        return 'KEY_CHANNELDOWN';
      case RemoteKey.chList:
        return 'KEY_CH_LIST';
      case RemoteKey.red:
        return 'KEY_RED';
      case RemoteKey.green:
        return 'KEY_GREEN';
      case RemoteKey.yellow:
        return 'KEY_YELLOW';
      case RemoteKey.blue:
        return 'KEY_BLUE';
      case RemoteKey.num0:
        return 'KEY_0';
      case RemoteKey.num1:
        return 'KEY_1';
      case RemoteKey.num2:
        return 'KEY_2';
      case RemoteKey.num3:
        return 'KEY_3';
      case RemoteKey.num4:
        return 'KEY_4';
      case RemoteKey.num5:
        return 'KEY_5';
      case RemoteKey.num6:
        return 'KEY_6';
      case RemoteKey.num7:
        return 'KEY_7';
      case RemoteKey.num8:
        return 'KEY_8';
      case RemoteKey.num9:
        return 'KEY_9';
      case RemoteKey.play:
        return 'KEY_PLAY';
      case RemoteKey.pause:
        return 'KEY_PAUSE';
      case RemoteKey.playPause:
        return 'KEY_PLAY';
      case RemoteKey.stop:
        return 'KEY_STOP';
      case RemoteKey.rewind:
        return 'KEY_BACKENDS';
      case RemoteKey.fastForward:
        return 'KEY_FORWARDS';
    }
  }

  @override
  Future<void> disconnect() async {
    await _updatesSub?.cancel();
    _updatesSub = null;
    try {
      _client?.disconnect();
    } catch (_) {}
    _client = null;
    if (state != TvConnectionState.disconnected) {
      updateState(TvConnectionState.disconnected);
    }
  }
}
