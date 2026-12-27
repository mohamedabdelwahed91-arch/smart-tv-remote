import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:network_info_plus/network_info_plus.dart';

import '../models/tv_brand.dart';
import '../models/tv_device.dart';

/// محرك اكتشاف الشاشات الذكية على شبكة الـ Wi-Fi
/// يجمع بين 3 تقنيات معاً لضمان العثور على شاشات سامسونج وتوشيبا وهاير حتى لو الراوتر يمنع الـ Multicast:
/// 1. SSDP / UPnP Multicast (239.255.255.250:1900)
/// 2. mDNS Multicast (_androidtvremote2._tcp.local على 224.0.0.251:5353)
/// 3. فحص سريع لمنافذ الشبكة المحلية (8001, 8002, 6466, 36669, 8060, 55000)
class DiscoveryService {
  static const MethodChannel _multicastChannel =
      MethodChannel('com.smartremote.tv/multicast');

  final Map<String, _SsdpMetadata> _ssdpCacheByIp = {};

  /// البحث الشامل عن الشاشات وإرسال كل شاشة فور اكتشافها عبر Stream
  Stream<TvDevice> discoverDevices({
    Duration timeout = const Duration(seconds: 7),
  }) {
    final controller = StreamController<TvDevice>();
    final discoveredIds = <String>{};

    void emitDevice(TvDevice device) {
      if (controller.isClosed) return;
      if (discoveredIds.add(device.id)) {
        controller.add(device);
      }
    }

    () async {
      await _acquireMulticastLock();
      try {
        await Future.wait([
          _runSsdpDiscovery(emitDevice, timeout: timeout),
          _runMdnsAndroidTvDiscovery(emitDevice, timeout: timeout),
          _runSubnetPortScan(emitDevice),
        ]).timeout(timeout + const Duration(seconds: 2), onTimeout: () => []);
      } catch (_) {
        // تجاهل أخطاء الشبكة الجزئية لإكمال النتائج المكتشفة
      } finally {
        await _releaseMulticastLock();
        if (!controller.isClosed) {
          await controller.close();
        }
      }
    }();

    return controller.stream;
  }

  /// فحص عنوان IP محدد يدوياً واكتشاف نوع الشاشة والبروتوكول والـ MAC تلقائياً
  Future<TvDevice> probeSingleIp(
    String ip, {
    String? customName,
    TvBrand? preferredBrand,
    TvProtocol? forcedProtocol,
  }) async {
    final cleanIp = ip.trim();

    if (forcedProtocol != null) {
      if (forcedProtocol == TvProtocol.samsungTizen) {
        final samsungInfo = await _fetchSamsungApiInfo(cleanIp);
        if (samsungInfo != null) {
          return samsungInfo.copyWith(name: customName ?? samsungInfo.name);
        }
      }
      return TvDevice.create(
        name: customName ??
            'شاشة ${(preferredBrand ?? TvBrand.generic).arabicName}',
        ip: cleanIp,
        brand: preferredBrand ?? TvBrand.generic,
        protocol: forcedProtocol,
      );
    }

    // 1. اختبار شاشات سامسونج Tizen (8001 / 8002)
    final samsungDevice = await _fetchSamsungApiInfo(cleanIp);
    if (samsungDevice != null) {
      return customName != null
          ? samsungDevice.copyWith(name: customName)
          : samsungDevice;
    }

    if (await _isTcpPortOpen(cleanIp, 8002)) {
      return TvDevice.create(
        name: customName ?? 'شاشة سامسونج الذكية',
        ip: cleanIp,
        brand: TvBrand.samsung,
        protocol: TvProtocol.samsungTizen,
        port: 8002,
      );
    }

    // 2. اختبار شاشات Android TV / Google TV (توشيبا وهاير - منفذ 6466)
    if (await _isTcpPortOpen(cleanIp, 6466)) {
      final meta = _ssdpCacheByIp[cleanIp];
      final brand =
          preferredBrand ?? meta?.brand ?? TvBrand.toshiba;
      return TvDevice.create(
        name: customName ??
            meta?.friendlyName ??
            'شاشة ${brand.arabicName} (Android TV)',
        ip: cleanIp,
        brand: brand,
        protocol: TvProtocol.androidTvV2,
        port: 6466,
        modelName: meta?.modelName,
      );
    }

    // 3. اختبار شاشات توشيبا / هايسنس بنظام VIDAA (منفذ MQTT 36669)
    if (await _isTcpPortOpen(cleanIp, 36669)) {
      final meta = _ssdpCacheByIp[cleanIp];
      final brand = preferredBrand ?? meta?.brand ?? TvBrand.toshiba;
      return TvDevice.create(
        name: customName ??
            meta?.friendlyName ??
            'شاشة ${brand.arabicName} (VIDAA)',
        ip: cleanIp,
        brand: brand,
        protocol: TvProtocol.vidaaMqtt,
        port: 36669,
        modelName: meta?.modelName,
      );
    }

    // 4. اختبار شاشات Roku TV (توشيبا / هاير - منفذ 8060)
    final rokuDevice =
        await _fetchRokuInfo(cleanIp, preferredBrand: preferredBrand);
    if (rokuDevice != null) {
      return customName != null
          ? rokuDevice.copyWith(name: customName)
          : rokuDevice;
    }

    // 5. اختبار سامسونج القديمة قبل 2016 (منفذ 55000)
    if (await _isTcpPortOpen(cleanIp, 55000)) {
      return TvDevice.create(
        name: customName ?? 'شاشة سامسونج (Legacy)',
        ip: cleanIp,
        brand: TvBrand.samsung,
        protocol: TvProtocol.samsungLegacy,
        port: 55000,
      );
    }

    // 6. إذا لم يفتح أي منفذ معروف، نستخدم البروتوكول الافتراضي للماركة المختارة
    final fallbackBrand = preferredBrand ?? TvBrand.toshiba;
    return TvDevice.create(
      name: customName ?? 'شاشة ${fallbackBrand.arabicName} ($cleanIp)',
      ip: cleanIp,
      brand: fallbackBrand,
      protocol: fallbackBrand.defaultProtocol,
    );
  }

  Future<void> _acquireMulticastLock() async {
    if (!Platform.isAndroid) return;
    try {
      await _multicastChannel.invokeMethod('acquireMulticastLock');
    } catch (_) {}
  }

  Future<void> _releaseMulticastLock() async {
    if (!Platform.isAndroid) return;
    try {
      await _multicastChannel.invokeMethod('releaseMulticastLock');
    } catch (_) {}
  }

  // ---------------------------------------------------------------------------
  // 1. محرك SSDP / UPnP Multicast
  // ---------------------------------------------------------------------------
  Future<void> _runSsdpDiscovery(
    void Function(TvDevice) onFound, {
    required Duration timeout,
  }) async {
    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket.broadcastEnabled = true;
      socket.multicastHops = 2;

      final multicastAddr = InternetAddress('239.255.255.250');
      final searchTargets = [
        'urn:samsung.com:device:RemoteControlReceiver:1',
        'urn:dial-multiscreen-org:service:dial:1',
        'urn:schemas-upnp-org:device:MediaRenderer:1',
        'roku:ecp',
      ];

      final checkedLocations = <String>{};
      final pendingTasks = <Future<void>>[];

      socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final datagram = socket?.receive();
        if (datagram == null) return;

        final response = utf8.decode(datagram.data, allowMalformed: true);
        final ip = datagram.address.address;
        final locationMatch = RegExp(
          r'^LOCATION:\s*(.+)$',
          caseSensitive: false,
          multiLine: true,
        ).firstMatch(response);

        if (locationMatch != null) {
          final locationUrl = locationMatch.group(1)!.trim();
          if (checkedLocations.add(locationUrl)) {
            pendingTasks.add(
              _inspectSsdpLocation(ip, locationUrl, onFound),
            );
          }
        }
      });

      for (final st in searchTargets) {
        final packet = 'M-SEARCH * HTTP/1.1\r\n'
            'HOST: 239.255.255.250:1900\r\n'
            'MAN: "ssdp:discover"\r\n'
            'MX: 3\r\n'
            'ST: $st\r\n\r\n';
        socket.send(utf8.encode(packet), multicastAddr, 1900);
      }

      await Future<void>.delayed(
        Duration(milliseconds: (timeout.inMilliseconds * 0.65).round()),
      );
      await Future.wait(pendingTasks);
    } catch (_) {
      // في حالة حظر SSDP على الشبكة يكمل فحص المنافذ
    } finally {
      socket?.close();
    }
  }

  Future<void> _inspectSsdpLocation(
    String ip,
    String locationUrl,
    void Function(TvDevice) onFound,
  ) async {
    try {
      final uri = Uri.parse(locationUrl);
      final resp =
          await http.get(uri).timeout(const Duration(milliseconds: 1800));
      if (resp.statusCode != 200) return;

      final xml = resp.body;
      final friendlyName = _extractXmlTag(xml, 'friendlyName') ?? 'شاشة ذكية';
      final manufacturer = _extractXmlTag(xml, 'manufacturer') ?? '';
      final modelName = _extractXmlTag(xml, 'modelName');
      final brand =
          TvBrand.detectFromText('$friendlyName $manufacturer ${modelName ?? ''}');

      final renderingUrl = _extractUpnpControlUrl(
        xml,
        uri,
        'RenderingControl',
      );
      final avTransportUrl = _extractUpnpControlUrl(
        xml,
        uri,
        'AVTransport',
      );

      _ssdpCacheByIp[ip] = _SsdpMetadata(
        friendlyName: friendlyName,
        brand: brand,
        modelName: modelName,
        renderingControlUrl: renderingUrl,
        avTransportUrl: avTransportUrl,
      );

      // تحديد أفضل بروتوكول تحكم كامل للشاشة المكتشفة
      if (brand == TvBrand.samsung || await _isTcpPortOpen(ip, 8001)) {
        final samsung = await _fetchSamsungApiInfo(ip);
        if (samsung != null) {
          onFound(samsung);
          return;
        }
      }

      if (await _isTcpPortOpen(ip, 6466)) {
        onFound(
          TvDevice.create(
            name: friendlyName,
            ip: ip,
            brand: brand == TvBrand.generic ? TvBrand.toshiba : brand,
            protocol: TvProtocol.androidTvV2,
            port: 6466,
            modelName: modelName,
            upnpRenderingControlUrl: renderingUrl,
            upnpAvTransportUrl: avTransportUrl,
          ),
        );
        return;
      }

      if (await _isTcpPortOpen(ip, 36669)) {
        onFound(
          TvDevice.create(
            name: friendlyName,
            ip: ip,
            brand: brand == TvBrand.generic ? TvBrand.toshiba : brand,
            protocol: TvProtocol.vidaaMqtt,
            port: 36669,
            modelName: modelName,
            upnpRenderingControlUrl: renderingUrl,
            upnpAvTransportUrl: avTransportUrl,
          ),
        );
        return;
      }

      final roku = await _fetchRokuInfo(ip, preferredBrand: brand);
      if (roku != null) {
        onFound(roku);
        return;
      }

      // إذا كانت شاشة Linux سمارت عادية تدعم DLNA / UPnP (توشيبا أو هاير أو غيرها)
      if (renderingUrl != null || avTransportUrl != null) {
        onFound(
          TvDevice.create(
            name: friendlyName,
            ip: ip,
            brand: brand,
            protocol: TvProtocol.dlnaUpnp,
            port: uri.port,
            modelName: modelName,
            isPaired: true,
            upnpRenderingControlUrl: renderingUrl,
            upnpAvTransportUrl: avTransportUrl,
          ),
        );
      }
    } catch (_) {}
  }

  // ---------------------------------------------------------------------------
  // 2. محرك mDNS لاكتشاف شاشات Android TV / Google TV (_androidtvremote2._tcp.local)
  // ---------------------------------------------------------------------------
  Future<void> _runMdnsAndroidTvDiscovery(
    void Function(TvDevice) onFound, {
    required Duration timeout,
  }) async {
    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        0,
        reuseAddress: true,
      );
      final mdnsGroup = InternetAddress('224.0.0.251');
      try {
        socket.joinMulticast(mdnsGroup);
      } catch (_) {}

      socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = socket?.receive();
        if (dg == null) return;

        final senderIp = dg.address.address;
        final asciiPayload = latin1.decode(dg.data);
        if (asciiPayload.contains('_androidtvremote2')) {
          final readableName = _extractReadableMdnsInstanceName(dg.data) ??
              _ssdpCacheByIp[senderIp]?.friendlyName ??
              'شاشة Android TV ($senderIp)';
          final detectedBrand = TvBrand.detectFromText(readableName);
          onFound(
            TvDevice.create(
              name: readableName,
              ip: senderIp,
              brand: detectedBrand == TvBrand.generic
                  ? TvBrand.toshiba
                  : detectedBrand,
              protocol: TvProtocol.androidTvV2,
              port: 6466,
            ),
          );
        }
      });

      final queryPacket =
          _buildMdnsPtrQuery('_androidtvremote2._tcp.local');
      socket.send(queryPacket, mdnsGroup, 5353);
      await Future<void>.delayed(const Duration(milliseconds: 900));
      socket.send(queryPacket, mdnsGroup, 5353);
      await Future<void>.delayed(
        Duration(milliseconds: (timeout.inMilliseconds * 0.5).round()),
      );
    } catch (_) {
    } finally {
      socket?.close();
    }
  }

  /// بناء حزمة DNS PTR Query قياسية لخدمة mDNS
  Uint8List _buildMdnsPtrQuery(String serviceName) {
    final builder = BytesBuilder();
    // DNS Header: ID=0x0000, Flags=0x0000, QDCOUNT=1, AN/NS/AR=0
    builder.add([0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]);
    for (final label in serviceName.split('.')) {
      final bytes = utf8.encode(label);
      builder.addByte(bytes.length);
      builder.add(bytes);
    }
    builder.addByte(0x00); // نهاية الاسم
    // QTYPE = PTR (0x000C), QCLASS = IN with QU bit (0x0001)
    builder.add([0x00, 0x0C, 0x00, 0x01]);
    return builder.toBytes();
  }

  String? _extractReadableMdnsInstanceName(Uint8List data) {
    final text = utf8.decode(data, allowMalformed: true);
    final idx = text.indexOf('._androidtvremote2');
    if (idx <= 0) return null;

    var start = idx - 1;
    while (start >= 0 && text.codeUnitAt(start) >= 32 && text.codeUnitAt(start) < 127) {
      start--;
    }
    final candidate = text.substring(start + 1, idx).trim();
    return candidate.length >= 2 ? candidate : null;
  }

  // ---------------------------------------------------------------------------
  // 3. فحص منافذ الشبكة المحلية السريع (Subnet TCP Scanner)
  // ---------------------------------------------------------------------------
  Future<void> _runSubnetPortScan(void Function(TvDevice) onFound) async {
    final localIp = await _resolveLocalWifiIp();
    if (localIp == null) return;

    final parts = localIp.split('.');
    if (parts.length != 4) return;
    final prefix = '${parts[0]}.${parts[1]}.${parts[2]}';
    final selfHost = int.tryParse(parts[3]) ?? -1;

    // مسح العناوين على دفعات متوازنة (14 عنوان في كل دفعة) لمنع امتلاء طابور TCP في الموبايل واكتشاف كل شاشات سامسونج وتوشيبا معاً
    const batchSize = 14;
    for (var start = 1; start <= 254; start += batchSize) {
      final end = (start + batchSize - 1).clamp(1, 254);
      final futures = <Future<void>>[];
      for (var host = start; host <= end; host++) {
        if (host == selfHost) continue;
        final targetIp = '$prefix.$host';
        futures.add(_probeHostPortsFast(targetIp, onFound));
      }
      await Future.wait(futures);
    }
  }

  Future<void> _probeHostPortsFast(
    String ip,
    void Function(TvDevice) onFound,
  ) async {
    // نفحص أشهر منافذ الشاشات بالتوازي
    final results = await Future.wait([
      _isTcpPortOpen(ip, 8001, timeoutMs: 550), // Samsung Tizen HTTP/WS
      _isTcpPortOpen(ip, 8002, timeoutMs: 550), // Samsung Tizen HTTPS/WSS
      _isTcpPortOpen(ip, 6466, timeoutMs: 500), // Toshiba & Haier Android TV
      _isTcpPortOpen(ip, 36669, timeoutMs: 500), // Toshiba VIDAA MQTT
      _isTcpPortOpen(ip, 8060, timeoutMs: 500), // Toshiba/Haier Roku ECP
      _isTcpPortOpen(ip, 55000, timeoutMs: 500), // Samsung Legacy
    ]);

    if (results[0] || results[1]) {
      final samsung = await _fetchSamsungApiInfo(ip);
      if (samsung != null) {
        onFound(samsung);
      } else {
        onFound(
          TvDevice.create(
            name: 'شاشة سامسونج ($ip)',
            ip: ip,
            brand: TvBrand.samsung,
            protocol: TvProtocol.samsungTizen,
            port: 8002,
          ),
        );
      }
    }

    if (results[2]) {
      final meta = _ssdpCacheByIp[ip];
      final brand = meta?.brand == TvBrand.haier
          ? TvBrand.haier
          : TvBrand.toshiba;
      onFound(
        TvDevice.create(
          name: meta?.friendlyName ?? 'شاشة Android TV - توشيبا/هاير ($ip)',
          ip: ip,
          brand: brand,
          protocol: TvProtocol.androidTvV2,
          port: 6466,
          modelName: meta?.modelName,
        ),
      );
    }

    if (results[3]) {
      final vidaa = await _fetchVidaaDescriptor(ip);
      if (vidaa != null) {
        onFound(vidaa);
      } else {
        final meta = _ssdpCacheByIp[ip];
        onFound(
          TvDevice.create(
            name: meta?.friendlyName ?? 'شاشة توشيبا VIDAA ($ip)',
            ip: ip,
            brand: TvBrand.toshiba,
            protocol: TvProtocol.vidaaMqtt,
            port: 36669,
            modelName: meta?.modelName,
          ),
        );
      }
    }

    if (results[4]) {
      final roku = await _fetchRokuInfo(ip);
      if (roku != null) onFound(roku);
    }

    if (results[5]) {
      onFound(
        TvDevice.create(
          name: 'شاشة سامسونج كلاسيك ($ip)',
          ip: ip,
          brand: TvBrand.samsung,
          protocol: TvProtocol.samsungLegacy,
          port: 55000,
        ),
      );
    }
  }

  // ---------------------------------------------------------------------------
  // دوال الاستعلام المساعدة (Samsung API / Roku XML / UPnP XML / Wi-Fi IP)
  // ---------------------------------------------------------------------------
  Future<TvDevice?> _fetchSamsungApiInfo(String ip) async {
    try {
      final uri = Uri.parse('http://$ip:8001/api/v2/');
      final resp =
          await http.get(uri).timeout(const Duration(milliseconds: 1200));
      if (resp.statusCode != 200) return null;

      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final deviceInfo =
          data['device'] as Map<String, dynamic>? ?? <String, dynamic>{};
      final rawName =
          (deviceInfo['name'] as String?) ?? (data['name'] as String?) ?? 'شاشة سامسونج';
      final modelName = deviceInfo['modelName'] as String?;
      final wifiMac = deviceInfo['wifiMac'] as String?;
      final tokenAuth =
          (deviceInfo['TokenAuthSupport']?.toString() ?? 'true') == 'true';

      return TvDevice.create(
        name: _decodePossibleBase64Name(rawName),
        ip: ip,
        brand: TvBrand.samsung,
        protocol: TvProtocol.samsungTizen,
        port: tokenAuth ? 8002 : 8001,
        macAddress: (wifiMac != null && wifiMac != 'none') ? wifiMac : null,
        modelName: modelName,
      );
    } catch (_) {
      return null;
    }
  }

  Future<TvDevice?> _fetchRokuInfo(
    String ip, {
    TvBrand? preferredBrand,
  }) async {
    try {
      final uri = Uri.parse('http://$ip:8060/query/device-info');
      final resp =
          await http.get(uri).timeout(const Duration(milliseconds: 1200));
      if (resp.statusCode != 200) return null;

      final xml = resp.body;
      final friendly = _extractXmlTag(xml, 'user-device-name') ??
          _extractXmlTag(xml, 'friendly-device-name') ??
          'شاشة Roku الذكية';
      final vendor = _extractXmlTag(xml, 'vendor-name') ?? '';
      final model = _extractXmlTag(xml, 'model-name');
      final wifiMac = _extractXmlTag(xml, 'wifi-mac');
      final detected = TvBrand.detectFromText('$friendly $vendor ${model ?? ''}');

      return TvDevice.create(
        name: friendly,
        ip: ip,
        brand: detected == TvBrand.generic
            ? (preferredBrand ?? TvBrand.toshiba)
            : detected,
        protocol: TvProtocol.rokuEcp,
        port: 8060,
        macAddress: wifiMac,
        modelName: model,
        isPaired: true,
      );
    } catch (_) {
      return null;
    }
  }

  Future<TvDevice?> _fetchVidaaDescriptor(String ip) async {
    try {
      final results = await Future.wait([
        http
            .get(Uri.parse('http://$ip:38400/MediaServer/rendererdevicedesc.xml'))
            .timeout(const Duration(milliseconds: 1400))
            .then<http.Response?>((r) => r.statusCode == 200 ? r : null)
            .catchError((_) => null),
        http
            .get(Uri.parse('http://$ip:56790/dd.xml'))
            .timeout(const Duration(milliseconds: 1200))
            .then<http.Response?>((r) => r.statusCode == 200 ? r : null)
            .catchError((_) => null),
      ]);

      final upnpResp = results[0];
      final dialResp = results[1];
      if (upnpResp == null && dialResp == null) return null;

      final xml = upnpResp?.body ?? '';
      final dialXml = dialResp?.body ?? '';

      final friendly =
          _extractXmlTag(dialXml, 'friendlyName') ?? _extractXmlTag(xml, 'friendlyName');
      final retailModel = _extractXmlTag(dialXml, 'modelName');
      final boardModel =
          RegExp(r'model_name=([^\r\n<]+)').firstMatch(xml)?.group(1)?.trim();
      final model = retailModel ?? boardModel;
      final wifiHex = RegExp(r'macWifi=([0-9a-fA-F]{12})').firstMatch(xml)?.group(1);
      final ethHex = RegExp(r'\bmac=([0-9a-fA-F]{12})').firstMatch(xml)?.group(1);

      String? fmtMac(String? h) {
        if (h == null || h.length != 12) return null;
        final up = h.toUpperCase();
        return List.generate(6, (i) => up.substring(i * 2, i * 2 + 2)).join(':');
      }

      final displayName = (friendly != null && friendly.isNotEmpty)
          ? (model != null && model.isNotEmpty
              ? 'توشيبا $model ($friendly)'
              : 'شاشة توشيبا $friendly')
          : 'شاشة توشيبا VIDAA ($ip)';

      return TvDevice.create(
        name: displayName,
        ip: ip,
        brand: TvBrand.toshiba,
        protocol: TvProtocol.vidaaMqtt,
        port: 36669,
        macAddress: fmtMac(wifiHex) ?? fmtMac(ethHex),
        altMacAddress: fmtMac(ethHex),
        modelName: model,
        upnpRenderingControlUrl: 'http://$ip:38400/upnp/control/mingusrcr',
        upnpAvTransportUrl: 'http://$ip:38400/upnp/control/mingusavtr',
      );
    } catch (_) {
      return null;
    }
  }

  String _decodeHtmlEntities(String input) {
    return input
        .replaceAll('&quot;', '"')
        .replaceAll('&#34;', '"')
        .replaceAll('&apos;', "'")
        .replaceAll('&#39;', "'")
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .trim();
  }

  String _decodePossibleBase64Name(String name) {
    final cleaned = _decodeHtmlEntities(name);
    if (!cleaned.startsWith('[TV]') &&
        RegExp(r'^[A-Za-z0-9+/=]+$').hasMatch(cleaned) &&
        cleaned.length % 4 == 0 &&
        cleaned.length >= 8) {
      try {
        return _decodeHtmlEntities(utf8.decode(base64Decode(cleaned)));
      } catch (_) {}
    }
    return cleaned;
  }

  String? _extractXmlTag(String xml, String tag) {
    final match = RegExp(
      '<$tag[^>]*>([\\s\\S]*?)</$tag>',
      caseSensitive: false,
    ).firstMatch(xml);
    final raw = match?.group(1)?.trim();
    return raw != null ? _decodeHtmlEntities(raw) : null;
  }

  String? _extractUpnpControlUrl(
    String xml,
    Uri baseUri,
    String serviceKeyword,
  ) {
    final serviceBlocks = RegExp(
      r'<service>([\s\S]*?)</service>',
      caseSensitive: false,
    ).allMatches(xml);

    for (final block in serviceBlocks) {
      final content = block.group(1) ?? '';
      if (content.toLowerCase().contains(serviceKeyword.toLowerCase())) {
        final controlPath = _extractXmlTag(content, 'controlURL');
        if (controlPath != null && controlPath.isNotEmpty) {
          return baseUri.resolve(controlPath).toString();
        }
      }
    }
    return null;
  }

  Future<bool> _isTcpPortOpen(
    String ip,
    int port, {
    int timeoutMs = 450,
  }) async {
    Socket? socket;
    try {
      socket = await Socket.connect(
        ip,
        port,
        timeout: Duration(milliseconds: timeoutMs),
      );
      return true;
    } catch (_) {
      return false;
    } finally {
      socket?.destroy();
    }
  }

  Future<String?> _resolveLocalWifiIp() async {
    try {
      final info = NetworkInfo();
      final wifiIp = await info.getWifiIP();
      if (wifiIp != null && _isPrivateIpv4(wifiIp)) {
        return wifiIp;
      }
    } catch (_) {}

    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          if (_isPrivateIpv4(addr.address)) {
            return addr.address;
          }
        }
      }
    } catch (_) {}
    return null;
  }

  bool _isPrivateIpv4(String ip) {
    return ip.startsWith('192.168.') ||
        ip.startsWith('10.') ||
        RegExp(r'^172\.(1[6-9]|2[0-9]|3[0-1])\.').hasMatch(ip);
  }
}

class _SsdpMetadata {
  final String friendlyName;
  final TvBrand brand;
  final String? modelName;
  final String? renderingControlUrl;
  final String? avTransportUrl;

  const _SsdpMetadata({
    required this.friendlyName,
    required this.brand,
    this.modelName,
    this.renderingControlUrl,
    this.avTransportUrl,
  });
}
