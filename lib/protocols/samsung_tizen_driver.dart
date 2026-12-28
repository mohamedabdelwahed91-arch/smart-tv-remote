import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../models/remote_command.dart';
import '../models/tv_device.dart';
import '../services/wol_service.dart';
import 'tv_driver.dart';

/// مشغل شاشات سامسونج الذكية الحديثة (Tizen OS 2016+)
/// يدعم الاتصال المشفر WSS على منفذ 8002 مع حفظ الـ Token لكل شاشة بشكل مستقل،
/// والتحكم الفوري بالصوت (0–100) عبر UPnP RenderingControl ومداخل HDMI المباشرة وWake-on-LAN.
class SamsungTizenDriver extends TvDriver {
  static final String _encodedAppName =
      base64Encode(utf8.encode('Smart TV Remote'));

  WebSocket? _ws;
  StreamSubscription<dynamic>? _wsSub;
  int? _cachedVolume;
  Future<void>? _connectingFuture;
  Timer? _wakePollTimer;

  SamsungTizenDriver(super.device);

  @override
  int? get currentVolume => _cachedVolume;

  String get _rcUrl =>
      device.upnpRenderingControlUrl ??
      'http://${device.ip}:9197/upnp/control/RenderingControl1';

  @override
  Future<void> connect() async {
    // عدم قطع نافذة الموافقة (Allow / سماح) المفتوحة على شاشة سامسونج أثناء انتظار المستخدم!
    if (_ws != null &&
        (state == TvConnectionState.awaitingTvApproval ||
            state == TvConnectionState.connected)) {
      return;
    }
    if (_connectingFuture != null) {
      return _connectingFuture!;
    }

    _connectingFuture = _doConnect();
    try {
      await _connectingFuture;
    } finally {
      _connectingFuture = null;
    }
  }

  Future<void> _doConnect() async {
    await disconnect();
    updateState(
      device.pairingToken == null || device.pairingToken!.isEmpty
          ? TvConnectionState.awaitingTvApproval
          : TvConnectionState.connecting,
    );

    unawaited(_refreshMetadataIfMissing());
    unawaited(_readUpnpVolume());

    final tokenQuery =
        device.pairingToken != null && device.pairingToken!.isNotEmpty
            ? '&token=${Uri.encodeQueryComponent(device.pairingToken!)}'
            : '';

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
    } catch (_) {}

    final wsUrl =
        'ws://${device.ip}:8001/api/v2/channels/samsung.remote.control?name=$_encodedAppName$tokenQuery';
    try {
      _ws = await WebSocket.connect(wsUrl).timeout(const Duration(seconds: 6));
      _ws?.pingInterval = const Duration(seconds: 25);
      _attachWebSocketListener();
    } catch (_) {
      updateState(
        TvConnectionState.error,
        error:
            'الشاشة مغلقة أو غير متصلة حالياً (${device.ip}). إذا كانت مغلقة اضغط زر الطاقة الأحمر لتشغيلها.',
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
            // مسح التوكن القديم المنتهي ليظهر مربع السماح النظيف عند إعادة المحاولة
            if (device.pairingToken != null) {
              notifyDeviceUpdated(
                device.copyWith(
                  clearPairingToken: true,
                  isPaired: false,
                ),
              );
            }
            updateState(
              TvConnectionState.error,
              error:
                  'طلبت شاشة سامسونج تأكيد الإذن من جديد. اضغط "إعادة المحاولة" ثم اختر "سماح / Allow" بالريموت الأصلي على الشاشة.',
            );
          } else if (event == 'ms.channel.timeOut') {
            updateState(
              TvConnectionState.error,
              error:
                  'انتهت مهلة الموافقة على شاشة سامسونج. اضغط إعادة المحاولة ووافق على الشاشة.',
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

  Future<void> _refreshMetadataIfMissing() async {
    if (device.macAddress != null &&
        device.macAddress!.isNotEmpty &&
        device.modelName != null) {
      return;
    }

    String? body;
    try {
      final resp = await http
          .get(Uri.parse('http://${device.ip}:8001/api/v2/'))
          .timeout(const Duration(seconds: 2));
      if (resp.statusCode == 200) body = resp.body;
    } catch (_) {}

    if (body == null) {
      HttpClient? client;
      try {
        client = HttpClient()
          ..connectionTimeout = const Duration(seconds: 2)
          ..badCertificateCallback = (cert, host, port) => true;
        final req = await client
            .getUrl(Uri.parse('https://${device.ip}:8002/api/v2/'))
            .timeout(const Duration(seconds: 2));
        final res = await req.close().timeout(const Duration(seconds: 2));
        if (res.statusCode == 200) {
          body = await res.transform(utf8.decoder).join();
        }
      } catch (_) {
      } finally {
        client?.close(force: true);
      }
    }

    if (body == null) return;
    try {
      final json = jsonDecode(body) as Map<String, dynamic>;
      final dev = json['device'] as Map<String, dynamic>?;
      final mac = TvDevice.normalizeMac(dev?['wifiMac'] as String?);
      final model = dev?['modelName'] as String?;
      if (mac != null || model != null) {
        notifyDeviceUpdated(
          device.copyWith(
            macAddress: mac ?? device.macAddress,
            modelName: model ?? device.modelName,
          ),
        );
      }
    } catch (_) {}
  }

  Future<http.Response?> _sendUpnpSoap(String action, String innerXml) async {
    const serviceType = 'urn:schemas-upnp-org:service:RenderingControl:1';
    final envelope = '<?xml version="1.0" encoding="utf-8"?>'
        '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
        's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">'
        '<s:Body><u:$action xmlns:u="$serviceType">$innerXml</u:$action></s:Body>'
        '</s:Envelope>';
    try {
      return await http
          .post(
            Uri.parse(_rcUrl),
            headers: {
              'Content-Type': 'text/xml; charset="utf-8"',
              'SOAPAction': '"$serviceType#$action"',
            },
            body: envelope,
          )
          .timeout(const Duration(milliseconds: 1600));
    } catch (_) {
      return null;
    }
  }

  Future<int?> _readUpnpVolume() async {
    final resp = await _sendUpnpSoap(
      'GetVolume',
      '<InstanceID>0</InstanceID><Channel>Master</Channel>',
    );
    if (resp != null && resp.statusCode == 200) {
      final m = RegExp(r'<CurrentVolume>\s*(\d+)\s*</CurrentVolume>')
          .firstMatch(resp.body);
      if (m != null) {
        _cachedVolume = int.tryParse(m.group(1)!);
      }
    }
    return _cachedVolume;
  }

  @override
  Future<void> setVolumeLevel(int volume) async {
    final clamped = volume.clamp(0, 100);
    final prev = _cachedVolume;
    _cachedVolume = clamped;

    final resp = await _sendUpnpSoap(
      'SetVolume',
      '<InstanceID>0</InstanceID><Channel>Master</Channel><DesiredVolume>$clamped</DesiredVolume>',
    );
    if (resp != null && resp.statusCode == 200) return;

    if (prev != null && _ws != null && state == TvConnectionState.connected) {
      final diff = (clamped - prev).clamp(-10, 10);
      final key = diff > 0 ? RemoteKey.volUp : RemoteKey.volDown;
      for (var i = 0; i < diff.abs(); i++) {
        await sendKey(key);
        await Future<void>.delayed(const Duration(milliseconds: 70));
      }
    }
  }

  @override
  Future<void> changeInputSource(String sourceKey) async {
    const map = {
      'tv': 'KEY_TV',
      'hdmi1': 'KEY_HDMI1',
      'hdmi2': 'KEY_HDMI2',
      'hdmi3': 'KEY_HDMI3',
      'av': 'KEY_AV1',
    };
    final code = map[sourceKey];
    if (code == null) {
      await sendKey(RemoteKey.source);
      return;
    }
    if (_ws == null && state != TvConnectionState.awaitingTvApproval) {
      await connect();
    }
    if (_ws == null || state != TvConnectionState.connected) return;
    _ws?.add(jsonEncode(buildKeyPayload(code)));
  }

  Future<void> _wakeAndPollReconnect() async {
    if (device.macAddress == null || device.macAddress!.isEmpty) return;
    await WolService.wakeUp(
      macAddress: device.macAddress!,
      targetIp: device.ip,
    );
    _wakePollTimer?.cancel();
    var tries = 0;
    _wakePollTimer = Timer.periodic(const Duration(milliseconds: 2500), (t) async {
      tries++;
      if ((_ws != null && state == TvConnectionState.connected) || tries > 10) {
        t.cancel();
        return;
      }
      Socket? probe;
      var reachable = false;
      try {
        probe = await Socket.connect(
          device.ip,
          8002,
          timeout: const Duration(milliseconds: 750),
        );
        reachable = true;
      } catch (_) {
      } finally {
        probe?.destroy();
      }
      if (reachable) {
        t.cancel();
        await connect();
      }
    });
  }

  @override
  Future<void> sendKey(RemoteKey key) async {
    if (key == RemoteKey.power &&
        (state != TvConnectionState.connected || _ws == null)) {
      if (device.macAddress != null && device.macAddress!.isNotEmpty) {
        updateState(TvConnectionState.connecting);
        await _wakeAndPollReconnect();
        return;
      }
    }

    if (_ws != null && state == TvConnectionState.awaitingTvApproval) {
      return;
    }

    if (_ws == null || state != TvConnectionState.connected) {
      await connect();
      if (_ws == null || state != TvConnectionState.connected) return;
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

    for (final browserId in const [
      '3202010022079',
      'org.tizen.browser',
      '3201907018784',
    ]) {
      try {
        final resp = await http
            .post(
              Uri.parse(
                'http://${device.ip}:8001/api/v2/applications/$browserId',
              ),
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
    _wakePollTimer?.cancel();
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
