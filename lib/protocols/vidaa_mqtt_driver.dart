import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/remote_command.dart';
import '../models/tv_device.dart';
import '../services/wol_service.dart';
import 'tv_driver.dart';

/// مشغل شاشات توشيبا وهايسنس بنظام VIDAA OS (تم التحقق منه على TOSHIBA 55U5965 / 55M5303EXT)
/// يجمع بين 3 بروتوكولات حقيقية معاً:
/// 1. MQTT فوق TLSv1.2 على منفذ 36669 للتحكم الكامل بكل الأزرار والمداخل.
/// 2. UPnP SOAP RenderingControl / AVTransport على منفذ 38400 للتحكم الفوري بالصوت والميديا حتى بدون اقتران!
/// 3. DIAL REST API على منفذ 56789 لتشغيل يوتيوب ونتفليكس وبرايم فيديو مباشرة بدون اقتران!
class VidaaMqttDriver extends TvDriver {
  static const String _mqttUser = 'hisenseservice';
  static const String _mqttPass = 'multimqttservice';
  static const String _prefClientMac = 'vidaa_virtual_client_mac_v1';
  static String? _cachedDeviceMac;

  MqttServerClient? _client;
  StreamSubscription<List<MqttReceivedMessage<MqttMessage>>>? _updatesSub;
  String _clientId = '02:1A:2B:3C:4D:5E\$normal';
  int? _cachedVolume;
  bool _cachedMuted = false;
  bool _pinDialogOpenOnTv = false;
  DateTime _justPairedUntil = DateTime.fromMillisecondsSinceEpoch(0);
  Completer<bool>? _pinAttemptCompleter;
  List<Map<String, dynamic>> _installedApps = [];
  Completer<void>? _appsWaitCompleter;
  Timer? _wakePollTimer;

  VidaaMqttDriver(super.device);

  @override
  int? get currentVolume => _cachedVolume;

  String get _rcUrl =>
      device.upnpRenderingControlUrl ??
      'http://${device.ip}:38400/upnp/control/mingusrcr';

  String get _avtUrl =>
      device.upnpAvTransportUrl ??
      'http://${device.ip}:38400/upnp/control/mingusavtr';

  Future<String> _resolvePersistentClientId() async {
    if (_cachedDeviceMac != null) {
      return '$_cachedDeviceMac\$normal';
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      var savedMac = prefs.getString(_prefClientMac);
      if (savedMac == null || savedMac.length != 17) {
        final rnd = Random.secure();
        final bytes = [
          0x02,
          rnd.nextInt(256),
          rnd.nextInt(256),
          rnd.nextInt(256),
          rnd.nextInt(256),
          rnd.nextInt(256),
        ];
        savedMac = bytes
            .map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase())
            .join(':');
        await prefs.setString(_prefClientMac, savedMac);
      }
      _cachedDeviceMac = savedMac;
      return '$savedMac\$normal';
    } catch (_) {
      return '02:1A:2B:3C:4D:5E\$normal';
    }
  }

  @override
  Future<void> connect() async {
    await disconnect();
    updateState(TvConnectionState.connecting);

    _clientId = await _resolvePersistentClientId();
    unawaited(_refreshVidaaMetadataIfMissing());
    unawaited(_readUpnpVolume());

    final tlsConnected = await _tryConnectMqtt(useTls: true);
    if (!tlsConnected) {
      final plainConnected = await _tryConnectMqtt(useTls: false);
      if (!plainConnected) {
        updateState(
          TvConnectionState.error,
          error:
              'الشاشة حالياً مغلقة أو في وضع الاستعداد (${device.ip}). اضغط زر الطاقة لتشغيلها عبر الواي فاي.',
        );
        return;
      }
    }

    _setupSubscriptions();

    updateState(TvConnectionState.connected);
    if (!device.isPaired && !_pinDialogOpenOnTv) {
      _publishRaw(
        '/remoteapp/tv/ui_service/$_clientId/actions/gettvstate',
        '',
      );
    }
  }

  Future<bool> _tryConnectMqtt({required bool useTls}) async {
    final client = MqttServerClient.withPort(
      device.ip,
      _clientId,
      device.port,
    );
    client.logging(on: false);
    client.keepAlivePeriod = 20;
    client.connectTimeoutPeriod = 4500;
    client.setProtocolV311();
    client.secure = useTls;
    if (useTls) {
      client.onBadCertificate = (dynamic _) => true;
    }

    client.onDisconnected = () {
      _pinDialogOpenOnTv = false;
      if (state == TvConnectionState.connected ||
          state == TvConnectionState.awaitingPin) {
        updateState(TvConnectionState.disconnected);
      }
    };

    client.connectionMessage = MqttConnectMessage()
        .withClientIdentifier(_clientId)
        .authenticateAs(_mqttUser, device.pairingToken ?? _mqttPass)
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
      '/remoteapp/mobile/$_clientId/ui_service/state',
      MqttQos.atMostOnce,
    );
    _client!.subscribe(
      '/remoteapp/mobile/$_clientId/#',
      MqttQos.atMostOnce,
    );
    _client!.subscribe(
      '/remoteapp/mobile/broadcast/ui_service/state',
      MqttQos.atMostOnce,
    );
    _client!.subscribe(
      '/remoteapp/mobile/broadcast/#',
      MqttQos.atMostOnce,
    );

    _updatesSub = _client!.updates?.listen((events) {
      if (events.isEmpty) return;
      final rec = events.first;
      final topic = rec.topic;
      final msg = rec.payload;
      if (msg is! MqttPublishMessage) return;
      if (msg.header?.retain == true) return;

      final payload =
          MqttPublishPayload.bytesToStringAsString(msg.payload.message);

      if (topic.endsWith('/platform_service/actions/tvsleep')) {
        disconnect();
        return;
      }

      if (topic.endsWith('/ui_service/data/authentication')) {
        if (DateTime.now().isBefore(_justPairedUntil)) return;
        _pinDialogOpenOnTv = true;
        notifyDeviceUpdated(device.copyWith(isPaired: false));
        updateState(TvConnectionState.awaitingPin);
        return;
      }

      if (topic.endsWith('/ui_service/data/authenticationcodeclose')) {
        _pinDialogOpenOnTv = false;
        if (!device.isPaired && state == TvConnectionState.awaitingPin) {
          updateState(
            TvConnectionState.awaitingPin,
            error:
                'اختفت نافذة الكود من على الشاشة. اضغط "كود جديد" لإظهار رقم جديد واكتبه فوراً.',
          );
        }
        return;
      }

      if (topic.endsWith('/ui_service/data/applist')) {
        try {
          final decoded = jsonDecode(payload);
          final list = decoded is List
              ? decoded
              : (decoded is Map<String, dynamic> ? decoded['applist'] : null);
          if (list is List) {
            _installedApps = list.whereType<Map<String, dynamic>>().toList();
          }
        } catch (_) {}
        if (_appsWaitCompleter != null && !_appsWaitCompleter!.isCompleted) {
          _appsWaitCompleter!.complete();
        }
        return;
      }

      if (topic.endsWith('/authenticationcode')) {
        final ok = payload.contains('"result":1') ||
            payload.contains('"result": 1');
        if (_pinAttemptCompleter != null &&
            !_pinAttemptCompleter!.isCompleted) {
          _pinAttemptCompleter!.complete(ok);
        }
        if (ok) {
          _pinDialogOpenOnTv = false;
          _justPairedUntil = DateTime.now().add(const Duration(seconds: 3));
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
        }
      }
    });
  }

  @override
  Future<void> requestNewPin() async {
    notifyDeviceUpdated(device.copyWith(isPaired: false));
    if (_client?.connectionStatus?.state != MqttConnectionState.connected) {
      await connect();
      return;
    }
    if (_pinDialogOpenOnTv) {
      _publishRaw(
        '/remoteapp/tv/ui_service/$_clientId/actions/authenticationcodeclose',
        '',
      );
      _pinDialogOpenOnTv = false;
      await Future<void>.delayed(const Duration(milliseconds: 450));
    }
    _publishRaw(
      '/remoteapp/tv/ui_service/$_clientId/actions/gettvstate',
      '',
    );
    updateState(TvConnectionState.awaitingPin);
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
    if (!RegExp(r'^\d{4}$').hasMatch(cleanPin)) return;

    Future<bool> attempt(Object authVal) async {
      final completer = Completer<bool>();
      _pinAttemptCompleter = completer;
      _publishRaw(
        '/remoteapp/tv/ui_service/$_clientId/actions/authenticationcode',
        jsonEncode({'authNum': authVal}),
      );
      return completer.future.timeout(
        const Duration(seconds: 4),
        onTimeout: () => false,
      );
    }

    // 1. كنص String {"authNum":"XXXX"} (تم التحقق منه بنجاح على TOSHIBA 55U5965 protocol 1001)
    var accepted = await attempt(cleanPin);
    // 2. كرقم Integer {"authNum":XXXX} لإصدارات VIDAA الأحدث
    if (!accepted) {
      await Future<void>.delayed(const Duration(milliseconds: 40));
      final pinInt = int.tryParse(cleanPin);
      if (pinInt != null) {
        accepted = await attempt(pinInt);
      }
    }

    if (!accepted) {
      updateState(
        TvConnectionState.awaitingPin,
        error:
            'رفضت الشاشة الكود (قد تكون مهلة الـ 30 ثانية انتهت). اضغط "كود جديد" واكتب الرقم الجديد فوراً.',
      );
    }
  }

  // ---------------------------------------------------------------------------
  // التحكم الفوري بالصوت والميديا عبر UPnP SOAP منفذ 38400 (بدون أي اقتران!)
  // ---------------------------------------------------------------------------
  Future<http.Response?> _sendUpnpSoap(
    String url,
    String serviceType,
    String action,
    String innerXml,
  ) async {
    final envelope = '<?xml version="1.0" encoding="utf-8"?>'
        '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
        's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">'
        '<s:Body><u:$action xmlns:u="$serviceType">$innerXml</u:$action></s:Body>'
        '</s:Envelope>';
    try {
      return await http
          .post(
            Uri.parse(url),
            headers: {
              'Content-Type': 'text/xml; charset="utf-8"',
              'SOAPAction': '"$serviceType#$action"',
            },
            body: envelope,
          )
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      return null;
    }
  }

  Future<int> _readUpnpVolume() async {
    final resp = await _sendUpnpSoap(
      _rcUrl,
      'urn:schemas-upnp-org:service:RenderingControl:1',
      'GetVolume',
      '<InstanceID>0</InstanceID><Channel>Master</Channel>',
    );
    if (resp != null && resp.statusCode == 200) {
      final m =
          RegExp(r'<CurrentVolume>\s*(\d+)\s*</CurrentVolume>').firstMatch(resp.body);
      if (m != null) {
        _cachedVolume = int.tryParse(m.group(1)!);
        if (_cachedVolume != null) return _cachedVolume!;
      }
    }
    return _cachedVolume ?? 15;
  }

  @override
  Future<void> setVolumeLevel(int volume) async {
    final clamped = volume.clamp(0, 100);
    _cachedVolume = clamped;
    await _sendUpnpSoap(
      _rcUrl,
      'urn:schemas-upnp-org:service:RenderingControl:1',
      'SetVolume',
      '<InstanceID>0</InstanceID><Channel>Master</Channel><DesiredVolume>$clamped</DesiredVolume>',
    );
    if (_client?.connectionStatus?.state == MqttConnectionState.connected &&
        device.isPaired) {
      _publishRaw(
        '/remoteapp/tv/platform_service/$_clientId/actions/changevolume',
        '$clamped',
      );
    }
  }

  Future<void> _stepUpnpVolume(int delta) async {
    final base = _cachedVolume ?? await _readUpnpVolume();
    await setVolumeLevel((base + delta).clamp(0, 100));
  }

  Future<void> _toggleUpnpMute() async {
    final resp = await _sendUpnpSoap(
      _rcUrl,
      'urn:schemas-upnp-org:service:RenderingControl:1',
      'GetMute',
      '<InstanceID>0</InstanceID><Channel>Master</Channel>',
    );
    if (resp != null && resp.statusCode == 200) {
      final m = RegExp(r'<CurrentMute>\s*([01]|true|false)\s*</CurrentMute>')
          .firstMatch(resp.body);
      if (m != null) {
        _cachedMuted = m.group(1) == '1' || m.group(1)!.toLowerCase() == 'true';
      }
    }
    final next = _cachedMuted ? 0 : 1;
    _cachedMuted = !_cachedMuted;
    await _sendUpnpSoap(
      _rcUrl,
      'urn:schemas-upnp-org:service:RenderingControl:1',
      'SetMute',
      '<InstanceID>0</InstanceID><Channel>Master</Channel><DesiredMute>$next</DesiredMute>',
    );
  }

  @override
  Future<void> changeInputSource(String sourceKey) async {
    const sourceMap = {
      'tv': {'sourceid': '0', 'sourcename': 'TV'},
      'av': {'sourceid': '1', 'sourcename': 'AV'},
      'hdmi1': {'sourceid': '3', 'sourcename': 'HDMI 1'},
      'hdmi2': {'sourceid': '4', 'sourcename': 'HDMI 2'},
      'hdmi3': {'sourceid': '5', 'sourcename': 'HDMI 3'},
    };
    final src = sourceMap[sourceKey];
    if (src == null) return;
    if (_client?.connectionStatus?.state != MqttConnectionState.connected) {
      await connect();
    }
    if (state == TvConnectionState.awaitingPin) return;
    final body = jsonEncode(src);
    _publishRaw(
      '/remoteapp/tv/platform_service/$_clientId/actions/changesource',
      body,
    );
    _publishRaw(
      '/remoteapp/tv/ui_service/$_clientId/actions/changesource',
      body,
    );
  }

  Future<void> _refreshVidaaMetadataIfMissing() async {
    if (device.macAddress != null &&
        device.macAddress!.isNotEmpty &&
        device.modelName != null) {
      return;
    }
    try {
      final results = await Future.wait([
        http
            .get(Uri.parse('http://${device.ip}:38400/MediaServer/rendererdevicedesc.xml'))
            .timeout(const Duration(milliseconds: 1500))
            .then<http.Response?>((r) => r.statusCode == 200 ? r : null)
            .catchError((_) => null),
        http
            .get(Uri.parse('http://${device.ip}:56790/dd.xml'))
            .timeout(const Duration(milliseconds: 1300))
            .then<http.Response?>((r) => r.statusCode == 200 ? r : null)
            .catchError((_) => null),
      ]);
      final xml = results[0]?.body ?? '';
      final dialXml = results[1]?.body ?? '';
      if (xml.isEmpty && dialXml.isEmpty) return;

      final wifiHex =
          RegExp(r'macWifi=([0-9a-fA-F:]{12,17})').firstMatch(xml)?.group(1);
      final ethHex = RegExp(r'(?:macEthernet|\bmac)=([0-9a-fA-F:]{12,17})')
          .firstMatch(xml)
          ?.group(1);
      final retailModel = RegExp(r'<modelName>([^<]+)</modelName>', caseSensitive: false)
          .firstMatch(dialXml)
          ?.group(1)
          ?.trim();
      final boardModel =
          RegExp(r'model_name=([^\r\n<]+)').firstMatch(xml)?.group(1)?.trim();
      final macWifi = TvDevice.normalizeMac(wifiHex) ?? TvDevice.normalizeMac(ethHex);
      final macEth = TvDevice.normalizeMac(ethHex);
      final model = retailModel ?? boardModel;

      if (macWifi != null || model != null) {
        notifyDeviceUpdated(
          device.copyWith(
            macAddress: macWifi ?? device.macAddress,
            altMacAddress: macEth ?? device.altMacAddress,
            modelName: model ?? device.modelName,
          ),
        );
      }
    } catch (_) {}
  }

  Future<void> _wakeAndPollReconnect(Set<String> macs) async {
    for (final mac in macs) {
      await WolService.wakeUp(macAddress: mac, targetIp: device.ip);
    }
    _wakePollTimer?.cancel();
    var tries = 0;
    _wakePollTimer = Timer.periodic(const Duration(milliseconds: 2800), (t) async {
      tries++;
      if ((_client?.connectionStatus?.state == MqttConnectionState.connected &&
              state == TvConnectionState.connected) ||
          tries > 10) {
        t.cancel();
        return;
      }
      Socket? probe;
      var reachable = false;
      try {
        probe = await Socket.connect(
          device.ip,
          device.port,
          timeout: const Duration(milliseconds: 850),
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
    if (key == RemoteKey.power && state != TvConnectionState.connected) {
      final macs = <String>{
        if (device.macAddress != null && device.macAddress!.isNotEmpty)
          device.macAddress!,
        if (device.altMacAddress != null && device.altMacAddress!.isNotEmpty)
          device.altMacAddress!,
      };
      if (macs.isNotEmpty) {
        updateState(TvConnectionState.connecting);
        await _wakeAndPollReconnect(macs);
        return;
      }
    }

    final mqttPairedReady =
        _client?.connectionStatus?.state == MqttConnectionState.connected &&
            device.isPaired &&
            state == TvConnectionState.connected;

    if (!mqttPairedReady) {
      if (key == RemoteKey.volUp) {
        await _stepUpnpVolume(2);
        return;
      }
      if (key == RemoteKey.volDown) {
        await _stepUpnpVolume(-2);
        return;
      }
      if (key == RemoteKey.mute) {
        await _toggleUpnpMute();
        return;
      }
      if (key == RemoteKey.play || key == RemoteKey.playPause) {
        await _sendUpnpSoap(
          _avtUrl,
          'urn:schemas-upnp-org:service:AVTransport:1',
          'Play',
          '<InstanceID>0</InstanceID><Speed>1</Speed>',
        );
        return;
      }
      if (key == RemoteKey.pause) {
        await _sendUpnpSoap(
          _avtUrl,
          'urn:schemas-upnp-org:service:AVTransport:1',
          'Pause',
          '<InstanceID>0</InstanceID>',
        );
        return;
      }
      if (key == RemoteKey.stop) {
        await _sendUpnpSoap(
          _avtUrl,
          'urn:schemas-upnp-org:service:AVTransport:1',
          'Stop',
          '<InstanceID>0</InstanceID>',
        );
        return;
      }
    }

    if (_client == null ||
        _client!.connectionStatus?.state != MqttConnectionState.connected) {
      await connect();
      if (_client == null || state == TvConnectionState.awaitingPin) return;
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

  Future<void> _ensureAppsList() async {
    if (_installedApps.isNotEmpty ||
        _client?.connectionStatus?.state != MqttConnectionState.connected ||
        !device.isPaired) {
      return;
    }
    final c = Completer<void>();
    _appsWaitCompleter = c;
    _publishRaw('/remoteapp/tv/ui_service/$_clientId/actions/applist', '');
    await c.future.timeout(
      const Duration(milliseconds: 850),
      onTimeout: () {},
    );
  }

  @override
  Future<void> launchApp(TvAppShortcut app) async {
    // 1. تشغيل فوري عبر DIAL REST API على منفذ 56789 (بدون أي اقتران!)
    final dialName = switch (app) {
      TvAppShortcut.youtube => 'YouTube',
      TvAppShortcut.netflix => 'Netflix',
      TvAppShortcut.primeVideo => 'AmazonInstantVideo',
      _ => null,
    };

    if (dialName != null) {
      try {
        final resp = await http
            .post(
              Uri.parse('http://${device.ip}:56789/apps/$dialName'),
              headers: {
                'Content-Type': 'text/plain; charset="utf-8"',
                if (app == TvAppShortcut.youtube)
                  'Origin': 'https://www.youtube.com',
              },
            )
            .timeout(const Duration(seconds: 2));
        if (resp.statusCode >= 200 && resp.statusCode < 300) {
          return;
        }
      } catch (_) {}
    }

    // 2. عبر MQTT إذا كانت الشاشة مقترنة
    if (_client == null) await connect();
    if (_client == null || state == TvConnectionState.awaitingPin) return;

    await _ensureAppsList();
    if (_installedApps.isNotEmpty) {
      final keywords = switch (app) {
        TvAppShortcut.youtube => ['youtube'],
        TvAppShortcut.netflix => ['netflix'],
        TvAppShortcut.primeVideo => ['prime', 'amazon'],
        TvAppShortcut.shahid => ['shahid', 'شاهد'],
        TvAppShortcut.watchit => ['watch it', 'watchit', 'واتش'],
        TvAppShortcut.osnplus => ['osn', 'wavo'],
        TvAppShortcut.yangoplay => ['yango', 'يانغو'],
        TvAppShortcut.browser => ['browser', 'internet', 'متصفح'],
      };
      for (final item in _installedApps) {
        final nm = (item['name']?.toString() ?? '').toLowerCase();
        final u = (item['url']?.toString() ?? '').toLowerCase();
        if (keywords.any((kw) => nm.contains(kw) || u.contains(kw))) {
          _publishRaw(
            '/remoteapp/tv/ui_service/$_clientId/actions/launchapp',
            jsonEncode({
              'appId': item['appId'],
              'name': item['name'],
              'url': item['url'],
            }),
          );
          return;
        }
      }
    }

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
      case RemoteKey.subtitle:
        return 'KEY_SUBTITLE';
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
        return 'KEY_BACK';
      case RemoteKey.fastForward:
        return 'KEY_FORWARDS';
    }
  }

  @override
  Future<void> disconnect() async {
    _wakePollTimer?.cancel();
    _pinDialogOpenOnTv = false;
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
