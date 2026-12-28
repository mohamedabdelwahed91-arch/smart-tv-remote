import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:network_info_plus/network_info_plus.dart';

import '../models/tv_brand.dart';
import '../models/tv_device.dart';

/// محرك اكتشاف الشاشات الذكية الفائق السرعة (~3 ثوانٍ لكامل الشبكة)
/// يكتشف جميع شاشات سامسونج وتوشيبا وهاير المتعددة على نفس الشبكة في وقت واحد:
/// 1. SSDP / UPnP Multicast مزدوج الإرسال (239.255.255.250:1900)
/// 2. mDNS Multicast (_androidtvremote2._tcp.local على 224.0.0.251:5353)
/// 3. مسح منافذ الشبكة الكامل (1..254) بدفعات سريعة (32 عنوان × 280ms) دون حجب جلب البيانات
/// 4. استيراد اختياري للأجهزة المسجلة (حتى المغلقة حالياً) إن وجد جسر محلي على منفذ 3000
class DiscoveryService {
  static const MethodChannel _multicastChannel =
      MethodChannel('com.smartremote.tv/multicast');

  final Map<String, _SsdpMetadata> _ssdpCacheByIp = {};

  /// البحث الشامل عن جميع الشاشات وإرسال التحديثات والترقيات (الاسم والموديل والـ MAC) عبر Stream
  Stream<TvDevice> discoverDevices({
    Duration timeout = const Duration(seconds: 6),
    void Function(TvDevice bridgeSavedDevice)? onBridgeSavedDeviceFound,
  }) {
    final controller = StreamController<TvDevice>();
    final byIpProto = <String, TvDevice>{};

    void emitDevice(TvDevice device) {
      if (controller.isClosed || device.ip.isEmpty) return;
      final key = '${device.ip}_${device.protocol.name}';
      final prev = byIpProto[key];

      if (prev != null) {
        final mergedMac = device.macAddress ?? prev.macAddress;
        final betterName = !TvDevice.isGenericFallbackName(device.name)
            ? device.name
            : prev.name;
        final upgraded = prev.copyWith(
          name: betterName,
          macAddress: mergedMac,
          altMacAddress: device.altMacAddress ?? prev.altMacAddress,
          modelName: device.modelName ?? prev.modelName,
          port: device.port,
          upnpRenderingControlUrl:
              device.upnpRenderingControlUrl ?? prev.upnpRenderingControlUrl,
          upnpAvTransportUrl:
              device.upnpAvTransportUrl ?? prev.upnpAvTransportUrl,
        );
        final changed = upgraded.id != prev.id ||
            upgraded.name != prev.name ||
            upgraded.macAddress != prev.macAddress ||
            upgraded.modelName != prev.modelName ||
            upgraded.upnpRenderingControlUrl != prev.upnpRenderingControlUrl;
        byIpProto[key] = upgraded;
        if (changed && !controller.isClosed) {
          controller.add(upgraded);
        }
        return;
      }

      byIpProto[key] = device;
      controller.add(device);
    }

    () async {
      await _acquireMulticastLock();
      try {
        await Future.wait([
          _runSsdpDiscovery(emitDevice, timeout: timeout),
          _runMdnsAndroidTvDiscovery(emitDevice, timeout: timeout),
          _runSubnetPortScan(
            emitDevice,
            onBridgeSavedDeviceFound: onBridgeSavedDeviceFound,
          ),
        ]).timeout(const Duration(seconds: 16), onTimeout: () => []);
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

  /// فحص عنوان IP محدد يدوياً واكتشاف نوع الشاشة والبروتوكول والـ MAC بسرعة فائقة (حتى لو الشاشة مغلقة!)
  Future<TvDevice> probeSingleIp(
    String ip, {
    String? customName,
    TvBrand? preferredBrand,
    TvProtocol? forcedProtocol,
    String? knownMac,
  }) async {
    final cleanIp = ip.trim();
    final normMac = TvDevice.normalizeMac(knownMac);

    if (forcedProtocol != null) {
      if (forcedProtocol == TvProtocol.samsungTizen) {
        final samsungInfo =
            await _fetchSamsungApiInfo(cleanIp, fallbackMac: normMac);
        if (samsungInfo != null) {
          return samsungInfo.copyWith(
            name: customName ?? samsungInfo.name,
            macAddress: normMac ?? samsungInfo.macAddress,
          );
        }
      } else if (forcedProtocol == TvProtocol.vidaaMqtt) {
        final vidaaInfo =
            await _fetchVidaaDescriptor(cleanIp, fallbackMac: normMac);
        if (vidaaInfo != null) {
          return vidaaInfo.copyWith(
            name: customName ?? vidaaInfo.name,
            brand: preferredBrand ?? vidaaInfo.brand,
            macAddress: normMac ?? vidaaInfo.macAddress,
          );
        }
      }
      final b = preferredBrand ?? TvBrand.generic;
      return TvDevice.create(
        name: customName ?? 'شاشة ${b.arabicName} ($cleanIp)',
        ip: cleanIp,
        brand: b,
        protocol: forcedProtocol,
        macAddress: normMac,
      );
    }

    // فحص جميع منافذ الشاشات بالتوازي في 650ms فقط حتى لا يتأخر التسجيل اليدوي لشاشة مغلقة!
    final ports = await Future.wait([
      _isTcpPortOpen(cleanIp, 8001, timeoutMs: 650),
      _isTcpPortOpen(cleanIp, 8002, timeoutMs: 650),
      _isTcpPortOpen(cleanIp, 36669, timeoutMs: 650),
      _isTcpPortOpen(cleanIp, 6466, timeoutMs: 650),
      _isTcpPortOpen(cleanIp, 8060, timeoutMs: 650),
      _isTcpPortOpen(cleanIp, 55000, timeoutMs: 650),
    ]);

    if (ports[0] || ports[1]) {
      final samsungDevice =
          await _fetchSamsungApiInfo(cleanIp, fallbackMac: normMac);
      if (samsungDevice != null) {
        return customName != null
            ? samsungDevice.copyWith(name: customName)
            : samsungDevice;
      }
      return TvDevice.create(
        name: customName ?? 'شاشة سامسونج ($cleanIp)',
        ip: cleanIp,
        brand: TvBrand.samsung,
        protocol: TvProtocol.samsungTizen,
        port: 8002,
        macAddress: normMac,
      );
    }

    if (ports[2]) {
      final vidaa = await _fetchVidaaDescriptor(cleanIp, fallbackMac: normMac);
      if (vidaa != null) {
        return vidaa.copyWith(
          name: customName ?? vidaa.name,
          brand: preferredBrand == TvBrand.haier ? TvBrand.haier : vidaa.brand,
        );
      }
      final brand = preferredBrand ?? TvBrand.toshiba;
      return TvDevice.create(
        name: customName ?? 'شاشة ${brand.arabicName} VIDAA ($cleanIp)',
        ip: cleanIp,
        brand: brand,
        protocol: TvProtocol.vidaaMqtt,
        port: 36669,
        macAddress: normMac,
      );
    }

    if (ports[3]) {
      final meta = _ssdpCacheByIp[cleanIp];
      final brand = preferredBrand ?? meta?.brand ?? TvBrand.toshiba;
      return TvDevice.create(
        name: customName ??
            meta?.friendlyName ??
            'شاشة ${brand.arabicName} Android TV ($cleanIp)',
        ip: cleanIp,
        brand: brand,
        protocol: TvProtocol.androidTvV2,
        port: 6466,
        macAddress: normMac ?? meta?.macAddress,
        modelName: meta?.modelName,
      );
    }

    if (ports[4]) {
      final rokuDevice = await _fetchRokuInfo(
        cleanIp,
        preferredBrand: preferredBrand,
        fallbackMac: normMac,
      );
      if (rokuDevice != null) {
        return customName != null
            ? rokuDevice.copyWith(name: customName)
            : rokuDevice;
      }
    }

    if (ports[5]) {
      return TvDevice.create(
        name: customName ?? 'شاشة سامسونج كلاسيك ($cleanIp)',
        ip: cleanIp,
        brand: TvBrand.samsung,
        protocol: TvProtocol.samsungLegacy,
        port: 55000,
        macAddress: normMac,
      );
    }

    // الشاشة مغلقة حالياً — نحفظها فوراً بالبروتوكول الافتراضي المناسب للماركة
    final fallbackBrand = preferredBrand ?? TvBrand.samsung;
    final defaultProto = switch (fallbackBrand) {
      TvBrand.samsung => TvProtocol.samsungTizen,
      TvBrand.toshiba => TvProtocol.vidaaMqtt,
      TvBrand.haier => TvProtocol.androidTvV2,
      TvBrand.generic => TvProtocol.androidTvV2,
    };
    return TvDevice.create(
      name: customName ?? 'شاشة ${fallbackBrand.arabicName} ($cleanIp)',
      ip: cleanIp,
      brand: fallbackBrand,
      protocol: defaultProto,
      macAddress: normMac,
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
  // 1. محرك SSDP / UPnP Multicast (مزدوج النبضات لاكتشاف جميع الشاشات بدون فقد حزم UDP)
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
      const searchTargets = [
        'ssdp:all',
        'upnp:rootdevice',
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
          if (checkedLocations.add('$ip|$locationUrl')) {
            pendingTasks.add(
              _inspectSsdpLocation(ip, locationUrl, onFound),
            );
          }
        }
      });

      void sendAllSearches() {
        for (final st in searchTargets) {
          final packet = 'M-SEARCH * HTTP/1.1\r\n'
              'HOST: 239.255.255.250:1900\r\n'
              'MAN: "ssdp:discover"\r\n'
              'MX: 2\r\n'
              'ST: $st\r\n\r\n';
          try {
            socket?.send(utf8.encode(packet), multicastAddr, 1900);
          } catch (_) {}
        }
      }

      sendAllSearches();
      await Future<void>.delayed(const Duration(milliseconds: 750));
      sendAllSearches();

      await Future<void>.delayed(
        Duration(milliseconds: (timeout.inMilliseconds * 0.6).round()),
      );
      await Future.wait(pendingTasks);
    } catch (_) {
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
          await http.get(uri).timeout(const Duration(milliseconds: 1600));
      if (resp.statusCode != 200) return;

      final xml = resp.body;
      final friendlyName =
          _extractXmlTag(xml, 'friendlyName') ?? 'شاشة ذكية ($ip)';
      final manufacturer = _extractXmlTag(xml, 'manufacturer') ?? '';
      final modelDesc = _extractXmlTag(xml, 'modelDescription') ?? '';
      final isVidaaXml =
          modelDesc.contains('#CAP#') || modelDesc.contains('mqttport=');
      final boardModel =
          RegExp(r'model_name=([^\r\n<]+)').firstMatch(modelDesc)?.group(1)?.trim();
      final modelName = _extractXmlTag(xml, 'modelName') ?? boardModel;
      final wifiHex =
          RegExp(r'macWifi=([0-9a-fA-F:]{12,17})').firstMatch(modelDesc)?.group(1);
      final ethHex =
          RegExp(r'(?:macEthernet|\bmac)=([0-9a-fA-F:]{12,17})')
              .firstMatch(modelDesc)
              ?.group(1);

      var brand = TvBrand.detectFromText(
        '$friendlyName $manufacturer ${modelName ?? ''}',
      );
      if (isVidaaXml && brand == TvBrand.generic) {
        brand = TvBrand.toshiba;
      }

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

      final prev = _ssdpCacheByIp[ip];
      final mergedMeta = _SsdpMetadata(
        friendlyName: friendlyName,
        brand: brand != TvBrand.generic ? brand : (prev?.brand ?? TvBrand.generic),
        modelName: modelName ?? prev?.modelName,
        macAddress: TvDevice.normalizeMac(wifiHex) ??
            TvDevice.normalizeMac(ethHex) ??
            prev?.macAddress,
        altMacAddress: TvDevice.normalizeMac(ethHex) ?? prev?.altMacAddress,
        renderingControlUrl: renderingUrl ?? prev?.renderingControlUrl,
        avTransportUrl: avTransportUrl ?? prev?.avTransportUrl,
      );
      _ssdpCacheByIp[ip] = mergedMeta;

      if (brand == TvBrand.samsung ||
          await _isTcpPortOpen(ip, 8001, timeoutMs: 350) ||
          await _isTcpPortOpen(ip, 8002, timeoutMs: 350)) {
        final samsung = await _fetchSamsungApiInfo(
          ip,
          fallbackMac: mergedMeta.macAddress,
        );
        if (samsung != null) {
          onFound(samsung);
          return;
        }
        if (brand == TvBrand.samsung) {
          final disp = (modelName != null && !friendlyName.contains(modelName))
              ? '$friendlyName ($modelName)'
              : friendlyName;
          onFound(
            TvDevice.create(
              name: disp,
              ip: ip,
              brand: TvBrand.samsung,
              protocol: TvProtocol.samsungTizen,
              port: 8002,
              macAddress: mergedMeta.macAddress,
              modelName: modelName,
              upnpRenderingControlUrl: mergedMeta.renderingControlUrl,
              upnpAvTransportUrl: mergedMeta.avTransportUrl,
            ),
          );
          return;
        }
      }

      if (isVidaaXml || await _isTcpPortOpen(ip, 36669, timeoutMs: 350)) {
        final vidaa = await _fetchVidaaDescriptor(
          ip,
          fallbackMac: mergedMeta.macAddress,
        );
        if (vidaa != null) {
          onFound(vidaa);
          return;
        }
      }

      if (await _isTcpPortOpen(ip, 6466, timeoutMs: 350)) {
        onFound(
          TvDevice.create(
            name: (modelName != null && !friendlyName.contains(modelName))
                ? '$friendlyName ($modelName)'
                : friendlyName,
            ip: ip,
            brand: brand == TvBrand.generic ? TvBrand.toshiba : brand,
            protocol: TvProtocol.androidTvV2,
            port: 6466,
            macAddress: mergedMeta.macAddress,
            modelName: modelName,
            upnpRenderingControlUrl: mergedMeta.renderingControlUrl,
            upnpAvTransportUrl: mergedMeta.avTransportUrl,
          ),
        );
        return;
      }

      final roku = await _fetchRokuInfo(
        ip,
        preferredBrand: brand,
        fallbackMac: mergedMeta.macAddress,
      );
      if (roku != null) {
        onFound(roku);
        return;
      }

      if (renderingUrl != null || avTransportUrl != null) {
        onFound(
          TvDevice.create(
            name: friendlyName,
            ip: ip,
            brand: brand,
            protocol: TvProtocol.dlnaUpnp,
            port: uri.port,
            macAddress: mergedMeta.macAddress,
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
          final meta = _ssdpCacheByIp[senderIp];
          final readableName = _extractReadableMdnsInstanceName(dg.data) ??
              meta?.friendlyName ??
              'شاشة Android TV ($senderIp)';
          final detectedBrand = TvBrand.detectFromText(readableName);
          onFound(
            TvDevice.create(
              name: readableName,
              ip: senderIp,
              brand: detectedBrand == TvBrand.generic
                  ? (meta?.brand ?? TvBrand.toshiba)
                  : detectedBrand,
              protocol: TvProtocol.androidTvV2,
              port: 6466,
              macAddress: meta?.macAddress,
            ),
          );
        }
      });

      final queryPacket = _buildMdnsPtrQuery('_androidtvremote2._tcp.local');
      socket.send(queryPacket, mdnsGroup, 5353);
      await Future<void>.delayed(const Duration(milliseconds: 750));
      socket.send(queryPacket, mdnsGroup, 5353);
      await Future<void>.delayed(
        Duration(milliseconds: (timeout.inMilliseconds * 0.5).round()),
      );
    } catch (_) {
    } finally {
      socket?.close();
    }
  }

  Uint8List _buildMdnsPtrQuery(String serviceName) {
    final builder = BytesBuilder();
    builder.add(
      [0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00],
    );
    for (final label in serviceName.split('.')) {
      final bytes = utf8.encode(label);
      builder.addByte(bytes.length);
      builder.add(bytes);
    }
    builder.addByte(0x00);
    builder.add([0x00, 0x0C, 0x00, 0x01]);
    return builder.toBytes();
  }

  String? _extractReadableMdnsInstanceName(Uint8List data) {
    final text = utf8.decode(data, allowMalformed: true);
    final idx = text.indexOf('._androidtvremote2');
    if (idx <= 0) return null;

    var start = idx - 1;
    while (start >= 0 &&
        text.codeUnitAt(start) >= 32 &&
        text.codeUnitAt(start) < 127) {
      start--;
    }
    final candidate = text.substring(start + 1, idx).trim();
    return candidate.length >= 2 ? candidate : null;
  }

  // ---------------------------------------------------------------------------
  // 3. مسح منافذ الشبكة الكامل بسرعة ~2.2 ثانية (32 عنوان × 280ms) دون حجب جلب البيانات!
  // ---------------------------------------------------------------------------
  Future<void> _runSubnetPortScan(
    void Function(TvDevice) onFound, {
    void Function(TvDevice bridgeSavedDevice)? onBridgeSavedDeviceFound,
  }) async {
    final localIps = await _resolveLocalWifiIps();
    if (localIps.isEmpty) return;

    final enrichmentTasks = <Future<void>>[];
    final scannedPrefixes = <String>{};

    for (final localIp in localIps) {
      final parts = localIp.split('.');
      if (parts.length != 4) continue;
      final prefix = '${parts[0]}.${parts[1]}.${parts[2]}';
      if (!scannedPrefixes.add(prefix)) continue;

      final selfHost = int.tryParse(parts[3]) ?? -1;

      const batchSize = 32;
      for (var start = 2; start <= 254; start += batchSize) {
        final end = (start + batchSize - 1).clamp(2, 254);
        final futures = <Future<void>>[];
        for (var host = start; host <= end; host++) {
          if (host == selfHost) continue;
          final targetIp = '$prefix.$host';
          futures.add(
            _probeHostPortsFast(
              targetIp,
              onFound,
              enrichmentTasks,
              onBridgeSavedDeviceFound: onBridgeSavedDeviceFound,
            ),
          );
        }
        await Future.wait(futures);
      }
    }

    if (enrichmentTasks.isNotEmpty) {
      await Future.wait(enrichmentTasks);
    }
  }

  Future<void> _probeHostPortsFast(
    String ip,
    void Function(TvDevice) onFound,
    List<Future<void>> enrichmentTasks, {
    void Function(TvDevice bridgeSavedDevice)? onBridgeSavedDeviceFound,
  }) async {
    final results = await Future.wait([
      _isTcpPortOpen(ip, 8001, timeoutMs: 280), // Samsung Tizen HTTP/WS
      _isTcpPortOpen(ip, 8002, timeoutMs: 280), // Samsung Tizen HTTPS/WSS
      _isTcpPortOpen(ip, 6466, timeoutMs: 280), // Toshiba & Haier Android TV
      _isTcpPortOpen(ip, 36669, timeoutMs: 280), // Toshiba VIDAA MQTT
      _isTcpPortOpen(ip, 8060, timeoutMs: 280), // Toshiba/Haier Roku ECP
      _isTcpPortOpen(ip, 55000, timeoutMs: 280), // Samsung Legacy
      _isTcpPortOpen(ip, 3000, timeoutMs: 260), // Optional Local Bridge Sync
    ]);

    if (results[0] || results[1]) {
      final meta = _ssdpCacheByIp[ip];
      onFound(
        TvDevice.create(
          name: meta?.friendlyName ?? 'شاشة سامسونج ($ip)',
          ip: ip,
          brand: TvBrand.samsung,
          protocol: TvProtocol.samsungTizen,
          port: 8002,
          macAddress: meta?.macAddress,
          modelName: meta?.modelName,
        ),
      );
      enrichmentTasks.add(
        _fetchSamsungApiInfo(ip, fallbackMac: meta?.macAddress).then((sam) {
          if (sam != null) onFound(sam);
        }),
      );
    }

    if (results[2]) {
      final meta = _ssdpCacheByIp[ip];
      final brand =
          meta?.brand == TvBrand.haier ? TvBrand.haier : TvBrand.toshiba;
      onFound(
        TvDevice.create(
          name: meta?.friendlyName ?? 'شاشة Android TV ($ip)',
          ip: ip,
          brand: brand,
          protocol: TvProtocol.androidTvV2,
          port: 6466,
          macAddress: meta?.macAddress,
          modelName: meta?.modelName,
        ),
      );
    }

    if (results[3]) {
      final meta = _ssdpCacheByIp[ip];
      onFound(
        TvDevice.create(
          name: meta?.friendlyName ?? 'شاشة توشيبا VIDAA ($ip)',
          ip: ip,
          brand: meta?.brand == TvBrand.haier ? TvBrand.haier : TvBrand.toshiba,
          protocol: TvProtocol.vidaaMqtt,
          port: 36669,
          macAddress: meta?.macAddress,
          altMacAddress: meta?.altMacAddress,
          modelName: meta?.modelName,
        ),
      );
      enrichmentTasks.add(
        _fetchVidaaDescriptor(ip, fallbackMac: meta?.macAddress).then((vidaa) {
          if (vidaa != null) onFound(vidaa);
        }),
      );
    }

    if (results[4]) {
      enrichmentTasks.add(
        _fetchRokuInfo(ip).then((roku) {
          if (roku != null) onFound(roku);
        }),
      );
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

    if (results[6] && onBridgeSavedDeviceFound != null) {
      enrichmentTasks.add(_tryImportSavedFromLocalBridge(ip, onBridgeSavedDeviceFound));
    }
  }

  /// استيراد تلقائي لأي شاشات مسجلة مسبقاً على الجسر المحلي (حتى المغلقة في الغرف الأخرى مع عناوين الـ MAC الخاصة بها!)
  Future<void> _tryImportSavedFromLocalBridge(
    String bridgeIp,
    void Function(TvDevice) onBridgeSavedDeviceFound,
  ) async {
    try {
      final resp = await http
          .get(Uri.parse('http://$bridgeIp:3000/api/state'))
          .timeout(const Duration(milliseconds: 1400));
      if (resp.statusCode != 200) return;
      final json = jsonDecode(resp.body);
      if (json is! Map<String, dynamic>) return;
      final list = json['savedDevices'];
      if (list is! List) return;
      for (final item in list) {
        if (item is Map<String, dynamic>) {
          try {
            final dev = TvDevice.fromMap(item);
            if (dev.ip.isNotEmpty) {
              onBridgeSavedDeviceFound(dev.copyWith(isRegistered: true));
            }
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  // ---------------------------------------------------------------------------
  // دوال الاستعلام المساعدة (Samsung HTTP 8001 + HTTPS 8002 / VIDAA XML / Roku XML)
  // ---------------------------------------------------------------------------
  Future<String?> _httpOrHttpsGet(String url, {int timeoutMs = 1800}) async {
    if (!url.startsWith('https://')) {
      try {
        final resp = await http
            .get(Uri.parse(url))
            .timeout(Duration(milliseconds: timeoutMs));
        return resp.statusCode == 200 ? resp.body : null;
      } catch (_) {
        return null;
      }
    }

    HttpClient? client;
    try {
      client = HttpClient()
        ..connectionTimeout = Duration(milliseconds: timeoutMs)
        ..badCertificateCallback = (cert, host, port) => true;
      final req = await client
          .getUrl(Uri.parse(url))
          .timeout(Duration(milliseconds: timeoutMs));
      final res =
          await req.close().timeout(Duration(milliseconds: timeoutMs));
      if (res.statusCode != 200) return null;
      return await res
          .transform(utf8.decoder)
          .join()
          .timeout(Duration(milliseconds: timeoutMs));
    } catch (_) {
      return null;
    } finally {
      client?.close(force: true);
    }
  }

  Future<TvDevice?> _fetchSamsungApiInfo(
    String ip, {
    String? fallbackMac,
  }) async {
    try {
      final results = await Future.wait([
        _httpOrHttpsGet('http://$ip:8001/api/v2/', timeoutMs: 1800),
        _httpOrHttpsGet('https://$ip:8002/api/v2/', timeoutMs: 2000),
      ]);
      final body = results[0] ?? results[1];
      if (body == null) return null;

      final data = jsonDecode(body) as Map<String, dynamic>;
      final deviceInfo =
          data['device'] as Map<String, dynamic>? ?? <String, dynamic>{};
      final meta = _ssdpCacheByIp[ip];
      final rawName = (deviceInfo['name'] as String?) ??
          (data['name'] as String?) ??
          meta?.friendlyName ??
          'شاشة سامسونج ($ip)';
      var decodedName = _decodePossibleBase64Name(rawName);
      final modelName =
          (deviceInfo['modelName'] as String?) ?? meta?.modelName;
      if (modelName != null &&
          modelName.isNotEmpty &&
          !decodedName.contains(modelName)) {
        decodedName = '$decodedName ($modelName)';
      }

      final wifiMac = deviceInfo['wifiMac'] as String?;
      final normMac =
          TvDevice.normalizeMac((wifiMac != null && wifiMac != 'none') ? wifiMac : null) ??
              TvDevice.normalizeMac(fallbackMac) ??
              meta?.macAddress;
      final tokenAuth =
          (deviceInfo['TokenAuthSupport']?.toString() ?? 'true') == 'true';

      return TvDevice.create(
        name: decodedName,
        ip: ip,
        brand: TvBrand.samsung,
        protocol: TvProtocol.samsungTizen,
        port: tokenAuth ? 8002 : 8001,
        macAddress: normMac,
        modelName: modelName,
        upnpRenderingControlUrl: meta?.renderingControlUrl ??
            'http://$ip:9197/upnp/control/RenderingControl1',
        upnpAvTransportUrl: meta?.avTransportUrl,
      );
    } catch (_) {
      return null;
    }
  }

  Future<TvDevice?> _fetchRokuInfo(
    String ip, {
    TvBrand? preferredBrand,
    String? fallbackMac,
  }) async {
    try {
      final uri = Uri.parse('http://$ip:8060/query/device-info');
      final resp =
          await http.get(uri).timeout(const Duration(milliseconds: 1200));
      if (resp.statusCode != 200) return null;

      final xml = resp.body;
      final friendly = _extractXmlTag(xml, 'user-device-name') ??
          _extractXmlTag(xml, 'friendly-device-name') ??
          'شاشة Roku ($ip)';
      final vendor = _extractXmlTag(xml, 'vendor-name') ?? '';
      final model = _extractXmlTag(xml, 'model-name');
      final wifiMac =
          TvDevice.normalizeMac(_extractXmlTag(xml, 'wifi-mac')) ??
              TvDevice.normalizeMac(fallbackMac);
      final detected =
          TvBrand.detectFromText('$friendly $vendor ${model ?? ''}');

      return TvDevice.create(
        name: (model != null && !friendly.contains(model))
            ? '$friendly ($model)'
            : friendly,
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

  Future<TvDevice?> _fetchVidaaDescriptor(
    String ip, {
    String? fallbackMac,
  }) async {
    try {
      final results = await Future.wait([
        http
            .get(
              Uri.parse('http://$ip:38400/MediaServer/rendererdevicedesc.xml'),
            )
            .timeout(const Duration(milliseconds: 1500))
            .then<http.Response?>((r) => r.statusCode == 200 ? r : null)
            .catchError((_) => null),
        http
            .get(Uri.parse('http://$ip:56790/dd.xml'))
            .timeout(const Duration(milliseconds: 1300))
            .then<http.Response?>((r) => r.statusCode == 200 ? r : null)
            .catchError((_) => null),
      ]);

      final upnpResp = results[0];
      final dialResp = results[1];
      final meta = _ssdpCacheByIp[ip];
      if (upnpResp == null && dialResp == null && meta == null) return null;

      final xml = upnpResp?.body ?? '';
      final dialXml = dialResp?.body ?? '';

      final friendly = _extractXmlTag(dialXml, 'friendlyName') ??
          _extractXmlTag(xml, 'friendlyName') ??
          meta?.friendlyName;
      final retailModel = _extractXmlTag(dialXml, 'modelName');
      final boardModel =
          RegExp(r'model_name=([^\r\n<]+)').firstMatch(xml)?.group(1)?.trim();
      final model = retailModel ?? boardModel ?? meta?.modelName;
      final wifiHex =
          RegExp(r'macWifi=([0-9a-fA-F:]{12,17})').firstMatch(xml)?.group(1);
      final ethHex = RegExp(r'(?:macEthernet|\bmac)=([0-9a-fA-F:]{12,17})')
          .firstMatch(xml)
          ?.group(1);

      final manufacturer = _extractXmlTag(dialXml, 'manufacturer') ??
          _extractXmlTag(xml, 'manufacturer') ??
          '';
      final detected =
          TvBrand.detectFromText('${friendly ?? ''} $manufacturer ${model ?? ''}');
      final brand = detected == TvBrand.haier ? TvBrand.haier : TvBrand.toshiba;
      final brandAr = brand.arabicName;

      final macWifi = TvDevice.normalizeMac(wifiHex) ??
          TvDevice.normalizeMac(ethHex) ??
          meta?.macAddress ??
          TvDevice.normalizeMac(fallbackMac);
      final macEth = TvDevice.normalizeMac(ethHex) ?? meta?.altMacAddress;

      final displayName = (friendly != null && friendly.isNotEmpty)
          ? (model != null && model.isNotEmpty
              ? '$brandAr $model ($friendly)'
              : 'شاشة $brandAr $friendly')
          : (model != null && model.isNotEmpty
              ? 'شاشة $brandAr $model ($ip)'
              : 'شاشة $brandAr VIDAA ($ip)');

      return TvDevice.create(
        name: displayName,
        ip: ip,
        brand: brand,
        protocol: TvProtocol.vidaaMqtt,
        port: 36669,
        macAddress: macWifi,
        altMacAddress: macEth,
        modelName: model,
        upnpRenderingControlUrl:
            meta?.renderingControlUrl ?? 'http://$ip:38400/upnp/control/mingusrcr',
        upnpAvTransportUrl:
            meta?.avTransportUrl ?? 'http://$ip:38400/upnp/control/mingusavtr',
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
    if (xml.isEmpty) return null;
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
    int timeoutMs = 280,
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

  /// استخراج عناوين الـ Wi-Fi المحلية مع إعطاء الأولوية لواجهات wlan / en0 وشبكات 192.168.* على شبكات البيانات الخلوية 10.*
  Future<List<String>> _resolveLocalWifiIps() async {
    final candidates = <({String ip, int score})>[];

    try {
      final info = NetworkInfo();
      final wifiIp = await info.getWifiIP();
      if (wifiIp != null && _isPrivateIpv4(wifiIp)) {
        candidates.add((ip: wifiIp, score: 100));
      }
    } catch (_) {}

    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final iface in interfaces) {
        final lower = iface.name.toLowerCase();
        if (lower.contains('rmnet') ||
            lower.contains('ccmni') ||
            lower.contains('pdp_ip') ||
            lower.contains('tun') ||
            lower.contains('ppp')) {
          continue;
        }
        final isWifiName = lower.contains('wlan') ||
            lower.contains('wifi') ||
            lower.contains('en0') ||
            lower.contains('eth');
        for (final addr in iface.addresses) {
          final ip = addr.address;
          if (_isPrivateIpv4(ip)) {
            var score = isWifiName ? 80 : 30;
            if (ip.startsWith('192.168.')) score += 15;
            candidates.add((ip: ip, score: score));
          }
        }
      }
    } catch (_) {}

    candidates.sort((a, b) => b.score.compareTo(a.score));
    final unique = <String>[];
    final seenPrefixes = <String>{};
    for (final c in candidates) {
      final p = c.ip.split('.');
      if (p.length == 4 && seenPrefixes.add('${p[0]}.${p[1]}.${p[2]}')) {
        unique.add(c.ip);
      }
    }
    return unique;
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
  final String? macAddress;
  final String? altMacAddress;
  final String? renderingControlUrl;
  final String? avTransportUrl;

  const _SsdpMetadata({
    required this.friendlyName,
    required this.brand,
    this.modelName,
    this.macAddress,
    this.altMacAddress,
    this.renderingControlUrl,
    this.avTransportUrl,
  });
}
