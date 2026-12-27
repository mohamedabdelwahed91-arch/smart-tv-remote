import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../models/remote_command.dart';
import '../models/tv_device.dart';
import '../services/wol_service.dart';
import 'tv_driver.dart';

/// مشغل شاشات سامسونج الذكية الحديثة (Tizen OS 2016+)
/// يدعم الاتصال المشفر WSS على منفذ 8002 مع حفظ الـ Token لمنع تكرار رسالة السماح،
/// والرجوع التلقائي لمنفذ 8001 للشاشات الأقدم، بالإضافة لتشغيل الشاشة عبر Wake-on-LAN.
class SamsungTizenDriver extends TvDriver {
  static final String _encodedAppName =
      base64Encode(utf8.encode('Smart TV Remote'));

  WebSocket? _ws;
  StreamSubscription<dynamic>? _wsSub;

  SamsungTizenDriver(super.device);

  @override
  Future<void> connect() async {
    await disconnect();
    updateState(
      device.pairingToken == null
          ? TvConnectionState.awaitingTvApproval
          : TvConnectionState.connecting,
    );

    // جلب عنوان الـ MAC للشاشة في الخلفية لدعم زر التشغيل (Wake-on-LAN)
    _refreshMacAddressIfMissing();

    final tokenQuery = device.pairingToken != null &&
            device.pairingToken!.isNotEmpty
        ? '&token=${Uri.encodeQueryComponent(device.pairingToken!)}'
        : '';

    // 1. المحاولة الأولى: منفذ 8002 المشفر (WSS) المعتمد في شاشات سامسونج 2018+
    final wssUrl =
        'wss://${device.ip}:8002/api/v2/channels/samsung.remote.control?name=$_encodedAppName$tokenQuery';
    try {
      final customClient = HttpClient()
        ..connectionTimeout = const Duration(seconds: 5)
        ..badCertificateCallback = (cert, host, port) => true;

      _ws = await WebSocket.connect(wssUrl, customClient: customClient)
          .timeout(const Duration(seconds: 7));
      _ws?.pingInterval = const Duration(seconds: 25);
      _attachWebSocketListener();
      return;
    } catch (_) {
      // 2. المحاولة البديلة: منفذ 8001 غير المشفر لشاشات سامسونج 2016-2017
    }

    final wsUrl =
        'ws://${device.ip}:8001/api/v2/channels/samsung.remote.control?name=$_encodedAppName$tokenQuery';
    try {
      _ws = await WebSocket.connect(wsUrl)
          .timeout(const Duration(seconds: 6));
      _ws?.pingInterval = const Duration(seconds: 25);
      _attachWebSocketListener();
    } catch (e) {
      updateState(
        TvConnectionState.error,
        error:
            'تعذر الاتصال بشاشة سامسونج (${device.ip}). تأكد أن الشاشة مفتوحة ومتصلة بنفس شبكة الواي فاي.',
      );
    }
  }

  void _attachWebSocketListener() {
    _wsSub = _ws?.listen(
      (dynamic rawMessage) {
        if (rawMessage is! String) return;
        try {
          final msg = jsonDecode(rawMessage) as Map<String, dynamic>;
          final event = msg['event'] as String?;

          if (event == 'ms.channel.connect') {
            final data = msg['data'] as Map<String, dynamic>?;
            final newToken = data?['token']?.toString();
            if (newToken != null && newToken.isNotEmpty) {
              notifyDeviceUpdated(
                device.copyWith(
                  pairingToken: newToken,
                  isPaired: true,
                ),
              );
            } else if (!device.isPaired) {
              notifyDeviceUpdated(device.copyWith(isPaired: true));
            }
            updateState(TvConnectionState.connected);
          } else if (event == 'ms.channel.unauthorized') {
            updateState(
              TvConnectionState.error,
              error:
                  'تم رفض الإذن على شاشة سامسونج. أعد الاتصال واضغط "سماح / Allow" بالريموت الأصلي على الشاشة.',
            );
          } else if (event == 'ms.channel.timeOut') {
            updateState(
              TvConnectionState.error,
              error:
                  'انتهت مهلة الموافقة على شاشة سامسونج. اضغط اتصال مرة أخرى ووافق على الشاشة.',
            );
          }
        } catch (_) {}
      },
      onDone: () {
        if (state == TvConnectionState.connected) {
          updateState(TvConnectionState.disconnected);
        }
      },
      onError: (_) {
        updateState(
          TvConnectionState.error,
          error: 'انقطع الاتصال بشاشة سامسونج.',
        );
      },
    );
  }

  Future<void> _refreshMacAddressIfMissing() async {
    if (device.macAddress != null && device.macAddress!.isNotEmpty) return;
    try {
      final resp = await http
          .get(Uri.parse('http://${device.ip}:8001/api/v2/'))
          .timeout(const Duration(seconds: 2));
      if (resp.statusCode == 200) {
        final json = jsonDecode(resp.body) as Map<String, dynamic>;
        final dev = json['device'] as Map<String, dynamic>?;
        final mac = dev?['wifiMac'] as String?;
        if (mac != null && mac.isNotEmpty && mac != 'none') {
          notifyDeviceUpdated(device.copyWith(macAddress: mac));
        }
      }
    } catch (_) {}
  }

  @override
  Future<void> sendKey(RemoteKey key) async {
    // في حالة زر الطاقة والشاشة مغلقة: نرسل حزمة Wake-on-LAN لتشغيلها!
    if (key == RemoteKey.power &&
        (state != TvConnectionState.connected || _ws == null)) {
      if (device.macAddress != null && device.macAddress!.isNotEmpty) {
        await WolService.wakeUp(
          macAddress: device.macAddress!,
          targetIp: device.ip,
        );
        return;
      }
      await connect();
    }

    if (_ws == null || state != TvConnectionState.connected) {
      await connect();
      if (_ws == null) return;
    }

    final samsungKey = mapKeyToSamsungCode(key);
    final payload = buildKeyPayload(samsungKey);
    _ws?.add(jsonEncode(payload));
  }

  @override
  Future<void> sendText(String text) async {
    if (_ws == null || state != TvConnectionState.connected) return;
    final base64Text = base64Encode(utf8.encode(text));
    final payload = {
      'method': 'ms.remote.control',
      'params': {
        'Cmd': base64Text,
        'DataOfCmd': 'base64',
        'TypeOfRemote': 'SendInputString',
      },
    };
    _ws?.add(jsonEncode(payload));
  }

  @override
  Future<void> launchApp(TvAppShortcut app) async {
    final candidateIds = <String>[
      app.samsungAppId,
      if (app == TvAppShortcut.shahid) ...['Ggl33q588H.MBC', '3201606009798'],
      if (app == TvAppShortcut.browser) ...['org.tizen.browser', '3201907018784'],
    ];

    // 1. عبر واجهة سامسونج REST API المباشرة (منفذ 8001)
    for (final id in candidateIds) {
      try {
        final resp = await http
            .post(
              Uri.parse('http://${device.ip}:8001/api/v2/applications/$id'),
            )
            .timeout(const Duration(seconds: 2));
        if (resp.statusCode == 200 || resp.statusCode == 201) {
          return;
        }
      } catch (_) {}
    }

    // 2. إذا لم يكن التطبيق مثبتاً كحزمة أصلية (مثل بعض التطبيقات الإقليمية)، نفتحه في متصفح سامسونج مباشرة
    for (final browserId in const ['3202010022079', 'org.tizen.browser', '3201907018784']) {
      try {
        final resp = await http
            .post(
              Uri.parse('http://${device.ip}:8001/api/v2/applications/$browserId'),
            )
            .timeout(const Duration(seconds: 2));
        if (resp.statusCode == 200 || resp.statusCode == 201) {
          if (_ws != null &&
              state == TvConnectionState.connected &&
              app != TvAppShortcut.browser) {
            _ws?.add(
              jsonEncode({
                'method': 'ms.channel.emit',
                'params': {
                  'event': 'ed.apps.launch',
                  'to': 'host',
                  'data': {
                    'appId': browserId,
                    'action_type': 'NATIVE_LAUNCH',
                    'metaTag': app.androidTvDeepLink,
                  },
                },
              }),
            );
          }
          return;
        }
      } catch (_) {}
    }

    // 3. بديل عبر WebSocket ed.apps.launch
    if (_ws != null && state == TvConnectionState.connected) {
      final wsLaunch = {
        'method': 'ms.channel.emit',
        'params': {
          'event': 'ed.apps.launch',
          'to': 'host',
          'data': {
            'appId': app.samsungAppId,
            'action_type': 'NATIVE_LAUNCH',
            'metaTag': app.androidTvDeepLink,
          },
        },
      };
      _ws?.add(jsonEncode(wsLaunch));
    }
  }

  static Map<String, dynamic> buildKeyPayload(String samsungKey) {
    return {
      'method': 'ms.remote.control',
      'params': {
        'Cmd': 'Click',
        'DataOfCmd': samsungKey,
        'Option': 'false',
        'TypeOfRemote': 'SendRemoteKey',
      },
    };
  }

  static String mapKeyToSamsungCode(RemoteKey key) {
    switch (key) {
      case RemoteKey.power:
        return 'KEY_POWER';
      case RemoteKey.source:
        return 'KEY_SOURCE';
      case RemoteKey.menu:
        return 'KEY_MENU';
      case RemoteKey.info:
        return 'KEY_INFO';
      case RemoteKey.guide:
        return 'KEY_GUIDE';
      case RemoteKey.subtitle:
        return 'KEY_CAPTION';
      case RemoteKey.up:
        return 'KEY_UP';
      case RemoteKey.down:
        return 'KEY_DOWN';
      case RemoteKey.left:
        return 'KEY_LEFT';
      case RemoteKey.right:
        return 'KEY_RIGHT';
      case RemoteKey.ok:
        return 'KEY_ENTER';
      case RemoteKey.back:
        return 'KEY_RETURN';
      case RemoteKey.home:
        return 'KEY_HOME';
      case RemoteKey.exit:
        return 'KEY_EXIT';
      case RemoteKey.volUp:
        return 'KEY_VOLUP';
      case RemoteKey.volDown:
        return 'KEY_VOLDOWN';
      case RemoteKey.mute:
        return 'KEY_MUTE';
      case RemoteKey.chUp:
        return 'KEY_CHUP';
      case RemoteKey.chDown:
        return 'KEY_CHDOWN';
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
        return 'KEY_REWIND';
      case RemoteKey.fastForward:
        return 'KEY_FF';
    }
  }

  @override
  Future<void> disconnect() async {
    await _wsSub?.cancel();
    _wsSub = null;
    try {
      await _ws?.close();
    } catch (_) {}
    _ws = null;
    if (state != TvConnectionState.disconnected) {
      updateState(TvConnectionState.disconnected);
    }
  }
}
