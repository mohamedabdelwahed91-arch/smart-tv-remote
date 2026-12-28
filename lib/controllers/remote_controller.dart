import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/remote_command.dart';
import '../models/tv_brand.dart';
import '../models/tv_device.dart';
import '../protocols/tv_driver.dart';
import '../services/discovery_service.dart';

/// المتحكم الرئيسي (State Controller) مع سجل الأجهزة المسجلة دائماً (Permanent Multi-TV Registry)
/// وحوض اتصالات متزامنة بكل الشاشات (يدعم عدداً غير محدود من شاشات سامسونج وتوشيبا وهاير معاً).
class RemoteController extends ChangeNotifier {
  static const String _prefSavedDevices = 'saved_tv_devices_v1';
  static const String _prefLastDeviceId = 'last_selected_tv_id_v1';
  static const String _prefHapticEnabled = 'remote_haptic_enabled_v1';

  final DiscoveryService _discoveryService = DiscoveryService();

  final List<TvDevice> _savedDevices = [];
  final List<TvDevice> _discoveredDevices = [];

  final Map<String, TvDriver> _driverPool = {};
  final Map<String, TvConnectionState> _deviceStates = {};
  final Map<String, String?> _deviceErrors = {};
  final Map<String, StreamSubscription<TvConnectionState>> _stateSubs = {};
  final Map<String, StreamSubscription<TvDevice>> _deviceSubs = {};

  TvDevice? _activeDevice;
  StreamSubscription<TvDevice>? _scanSub;
  Timer? _autoReconnectTimer;
  Future<void> _persistChain = Future<void>.value();

  bool _isScanning = false;
  bool _hapticEnabled = true;

  List<TvDevice> get savedDevices => List.unmodifiable(_savedDevices);
  List<TvDevice> get discoveredDevices => List.unmodifiable(_discoveredDevices);

  /// الشاشات الجديدة المكتشفة على الشبكة وغير المسجلة بعد في أجهزتي
  List<TvDevice> get unregisteredDiscoveredDevices =>
      List.unmodifiable(_discoveredDevices.where((d) => !isDeviceRegistered(d)));

  TvDevice? get activeDevice => _activeDevice;

  TvConnectionState get connectionState => _activeDevice != null
      ? (_deviceStates[_activeDevice!.id] ?? TvConnectionState.disconnected)
      : TvConnectionState.disconnected;

  String? get errorMessage =>
      _activeDevice != null ? _deviceErrors[_activeDevice!.id] : null;

  TvConnectionState stateForDevice(String id) =>
      _deviceStates[id] ?? TvConnectionState.disconnected;

  bool get isScanning => _isScanning;
  bool get hapticEnabled => _hapticEnabled;
  bool get isConnected => connectionState == TvConnectionState.connected;
  int? get currentVolume => _activeDriver?.currentVolume;

  bool isDeviceRegistered(TvDevice candidate) {
    return _findMatchingSavedIndex(candidate) >= 0;
  }

  /// مطابقة ذكية تعتمد على عنوان الـ MAC الفيزيائي أولاً لمنع تداخل شاشتين من نفس الماركة حتى لو الراوتر غيّر الـ IP
  int _findMatchingSavedIndex(TvDevice candidate) {
    final candMac = TvDevice.normalizeMac(candidate.macAddress);
    final candAlt = TvDevice.normalizeMac(candidate.altMacAddress);

    if (candMac != null || candAlt != null) {
      final byMac = _savedDevices.indexWhere((s) {
        final sMac = TvDevice.normalizeMac(s.macAddress);
        final sAlt = TvDevice.normalizeMac(s.altMacAddress);
        return (candMac != null && (candMac == sMac || candMac == sAlt)) ||
            (candAlt != null && (candAlt == sMac || candAlt == sAlt));
      });
      if (byMac >= 0) return byMac;
    }

    final byId = _savedDevices.indexWhere((s) {
      if (s.id != candidate.id) return false;
      final sMac = TvDevice.normalizeMac(s.macAddress);
      if (candMac != null && sMac != null && candMac != sMac) return false;
      return true;
    });
    if (byId >= 0) return byId;

    final byIpProto = _savedDevices.indexWhere((s) {
      if (s.ip != candidate.ip || s.protocol != candidate.protocol) {
        return false;
      }
      final sMac = TvDevice.normalizeMac(s.macAddress);
      if (candMac != null && sMac != null && candMac != sMac) return false;
      return true;
    });
    return byIpProto;
  }

  TvDevice _mergeSavedWithIncoming(
    TvDevice existing,
    TvDevice incoming, {
    bool forceRename = false,
  }) {
    final mergedMac = TvDevice.normalizeMac(incoming.macAddress) ??
        TvDevice.normalizeMac(existing.macAddress);
    final mergedAlt = TvDevice.normalizeMac(incoming.altMacAddress) ??
        TvDevice.normalizeMac(existing.altMacAddress);
    final liveIp = incoming.ip.isNotEmpty ? incoming.ip : existing.ip;
    final protocol = incoming.protocol;

    var chosenName = existing.name;
    if (forceRename && incoming.name.trim().isNotEmpty) {
      chosenName = incoming.name.trim();
    } else if (!existing.userRenamed) {
      if (!TvDevice.isGenericFallbackName(incoming.name)) {
        chosenName = incoming.name;
      }
    }

    final chosenBrand = existing.userEditedBrand
        ? existing.brand
        : (incoming.brand != TvBrand.generic ? incoming.brand : existing.brand);

    final ipChanged = existing.ip != liveIp;

    return TvDevice(
      id: TvDevice.buildStableId(liveIp, protocol, mergedMac),
      name: chosenName,
      ip: liveIp,
      port: incoming.port,
      brand: chosenBrand,
      protocol: protocol,
      macAddress: mergedMac,
      altMacAddress: mergedAlt,
      modelName: incoming.modelName ?? existing.modelName,
      pairingToken: incoming.pairingToken ?? existing.pairingToken,
      isPaired: existing.isPaired || incoming.isPaired,
      userRenamed: existing.userRenamed || incoming.userRenamed || forceRename,
      userEditedBrand: existing.userEditedBrand || incoming.userEditedBrand,
      isRegistered: true,
      upnpRenderingControlUrl: ipChanged
          ? incoming.upnpRenderingControlUrl
          : (incoming.upnpRenderingControlUrl ??
              existing.upnpRenderingControlUrl),
      upnpAvTransportUrl: ipChanged
          ? incoming.upnpAvTransportUrl
          : (incoming.upnpAvTransportUrl ?? existing.upnpAvTransportUrl),
    );
  }

  void _migrateDriverPoolKey(String oldId, TvDevice newDevice) {
    if (oldId == newDevice.id) return;
    final drv = _driverPool.remove(oldId);
    final st = _deviceStates.remove(oldId);
    final err = _deviceErrors.remove(oldId);
    final stSub = _stateSubs.remove(oldId);
    final devSub = _deviceSubs.remove(oldId);

    if (drv != null) {
      drv.device = newDevice;
      _driverPool[newDevice.id] = drv;
    }
    if (st != null) _deviceStates[newDevice.id] = st;
    if (err != null) _deviceErrors[newDevice.id] = err;
    if (stSub != null) _stateSubs[newDevice.id] = stSub;
    if (devSub != null) _deviceSubs[newDevice.id] = devSub;

    if (_activeDevice?.id == oldId) {
      _activeDevice = newDevice;
    }
  }

  Future<void> initialize() async {
    final prefs = await SharedPreferences.getInstance();
    _hapticEnabled = prefs.getBool(_prefHapticEnabled) ?? true;

    final rawList = prefs.getStringList(_prefSavedDevices) ?? [];
    _savedDevices.clear();
    for (final raw in rawList) {
      try {
        final dev = TvDevice.fromJson(raw);
        if (dev.ip.isEmpty) continue;
        final existingIdx = _findMatchingSavedIndex(dev);
        if (existingIdx >= 0) {
          _savedDevices[existingIdx] =
              _mergeSavedWithIncoming(_savedDevices[existingIdx], dev);
        } else {
          _savedDevices.add(dev.copyWith(isRegistered: true));
        }
      } catch (_) {}
    }

    final lastId = prefs.getString(_prefLastDeviceId);
    if (_savedDevices.isNotEmpty) {
      final match = lastId != null
          ? (_savedDevices
                  .where(
                    (d) =>
                        d.id == lastId ||
                        '${d.ip}_${d.protocol.name}' == lastId,
                  )
                  .firstOrNull ??
              _savedDevices.first)
          : _savedDevices.first;
      _activeDevice = match;
      await _persistSavedDevices();

      for (final dev in List<TvDevice>.from(_savedDevices)) {
        if (dev.isPaired || dev.id == match.id) {
          unawaited(
            _ensurePersistentDriver(
              dev,
              silentBackground: dev.id != match.id,
            ),
          );
        }
      }
    } else {
      // عند أول تشغيل للتطبيق على الموبايل نبحث تلقائياً في الخلفية لاكتشاف الشاشات واستيراد أي أجهزة مسجلة
      unawaited(startDiscovery());
    }

    _autoReconnectTimer?.cancel();
    _autoReconnectTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      for (final dev in List<TvDevice>.from(_savedDevices)) {
        final st = _deviceStates[dev.id];
        if (dev.isPaired &&
            st != TvConnectionState.connected &&
            st != TvConnectionState.connecting &&
            st != TvConnectionState.awaitingPin &&
            st != TvConnectionState.awaitingTvApproval) {
          unawaited(_ensurePersistentDriver(dev, silentBackground: true));
        }
      }
    });

    notifyListeners();
  }

  Future<void> toggleHaptic() async {
    _hapticEnabled = !_hapticEnabled;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefHapticEnabled, _hapticEnabled);
  }

  /// تسجيل شاشة مكتشفة بشكل دائم في أجهزتي
  Future<TvDevice> registerDevicePermanently(
    TvDevice device, {
    bool connectNow = false,
    String? customName,
  }) async {
    final hasName = customName != null && customName.trim().isNotEmpty;
    final toSave = device.copyWith(
      name: hasName ? customName.trim() : device.name,
      userRenamed: hasName ? true : device.userRenamed,
      isRegistered: true,
    );
    final saved = await _upsertSavedDevice(toSave, forceRename: hasName);
    if (_activeDevice == null) {
      _activeDevice = saved;
      await _persistSavedDevices();
    }
    if (connectNow) {
      await connectToDevice(saved);
    } else {
      unawaited(_ensurePersistentDriver(saved, silentBackground: true));
      notifyListeners();
    }
    return saved;
  }

  /// تعديل شامل ودائم لبيانات أي شاشة مسجلة (الاسم، الماركة، الـ IP، الـ MAC، البروتوكول)
  Future<void> updateDeviceDetails({
    required String id,
    required String name,
    required TvBrand brand,
    required String ip,
    String? macAddress,
    TvProtocol? protocol,
  }) async {
    final trimmedName = name.trim();
    if (trimmedName.isEmpty) return;

    final existing = _savedDevices.where((d) => d.id == id).firstOrNull ??
        _discoveredDevices.where((d) => d.id == id).firstOrNull;
    if (existing == null) return;

    final validIp = RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(ip.trim())
        ? ip.trim()
        : existing.ip;
    final nextProto = protocol ?? existing.protocol;
    final nextMac = TvDevice.normalizeMac(macAddress) ?? existing.macAddress;
    final connChanged = validIp != existing.ip || nextProto != existing.protocol;

    if (connChanged) {
      await _disposeDriverForId(existing.id);
    }

    final updated = existing.copyWith(
      id: TvDevice.buildStableId(validIp, nextProto, nextMac),
      name: trimmedName,
      brand: brand,
      ip: validIp,
      protocol: nextProto,
      port: nextProto != existing.protocol ? nextProto.defaultPort : existing.port,
      macAddress: nextMac,
      userRenamed: true,
      userEditedBrand: true,
      isRegistered: true,
    );

    final idx = _savedDevices.indexWhere((d) => d.id == existing.id);
    if (idx >= 0) {
      _savedDevices[idx] = updated;
    } else {
      _savedDevices.add(updated);
    }

    _migrateDriverPoolKey(existing.id, updated);
    if (_activeDevice?.id == existing.id || _activeDevice?.id == updated.id) {
      _activeDevice = updated;
    }

    final discIdx = _discoveredDevices.indexWhere(
      (d) => d.id == existing.id || (d.ip == updated.ip && d.protocol == updated.protocol),
    );
    if (discIdx >= 0) {
      _discoveredDevices[discIdx] = updated;
    }

    final drv = _driverPool[updated.id];
    if (drv != null) {
      drv.device = updated;
    } else if (connChanged && _activeDevice?.id == updated.id) {
      unawaited(connectToDevice(updated, forceReconnect: true));
    }

    await _persistSavedDevices();
    notifyListeners();
  }

  /// تسمية سريعة للشاشة بشكل دائم
  Future<void> renameDevice(String id, String newName) async {
    final existing = _savedDevices.where((d) => d.id == id).firstOrNull ??
        _discoveredDevices.where((d) => d.id == id).firstOrNull;
    if (existing == null) return;
    await updateDeviceDetails(
      id: id,
      name: newName,
      brand: existing.brand,
      ip: existing.ip,
      macAddress: existing.macAddress,
      protocol: existing.protocol,
    );
  }

  /// البحث التلقائي السريع (~3 ثوانٍ) عن جميع شاشات سامسونج وتوشيبا وهاير المتعددة على الواي فاي
  Future<void> startDiscovery() async {
    await stopDiscovery();
    _discoveredDevices.clear();
    _isScanning = true;
    notifyListeners();

    _scanSub = _discoveryService
        .discoverDevices(
      onBridgeSavedDeviceFound: (bridgeSaved) {
        // استيراد تلقائي لأي شاشة مسجلة على الجسر المحلي (حتى لو مغلقة حالياً في غرفة أخرى!)
        unawaited(() async {
          final saved = await _upsertSavedDevice(bridgeSaved);
          _activeDevice ??= saved;
          notifyListeners();
        }());
      },
    )
        .listen(
      (device) {
        final savedIdx = _findMatchingSavedIndex(device);
        var displayDev = device;

        if (savedIdx >= 0) {
          // الشاشة مسجلة بالفعل في أجهزتي: نحدّث الـ IP والـ MAC والبيانات الحية دون تكرارها أو مسح اسمها!
          final merged = _mergeSavedWithIncoming(_savedDevices[savedIdx], device);
          final oldId = _savedDevices[savedIdx].id;
          _savedDevices[savedIdx] = merged;
          _migrateDriverPoolKey(oldId, merged);
          if (_activeDevice?.id == merged.id) {
            _activeDevice = merged;
          }
          displayDev = merged;
          unawaited(_persistSavedDevices());

          final st = _deviceStates[merged.id];
          if (merged.isPaired &&
              st != TvConnectionState.connected &&
              st != TvConnectionState.connecting) {
            unawaited(_ensurePersistentDriver(merged, silentBackground: true));
          }
        }

        final existingIdx = _discoveredDevices.indexWhere(
          (d) =>
              d.id == displayDev.id ||
              (d.ip == displayDev.ip && d.protocol == displayDev.protocol),
        );
        if (existingIdx == -1) {
          _discoveredDevices.add(displayDev);
        } else {
          _discoveredDevices[existingIdx] = displayDev;
        }
        notifyListeners();
      },
      onDone: () {
        _isScanning = false;
        notifyListeners();
      },
      onError: (_) {
        _isScanning = false;
        notifyListeners();
      },
    );
  }

  Future<void> stopDiscovery() async {
    await _scanSub?.cancel();
    _scanSub = null;
    if (_isScanning) {
      _isScanning = false;
      notifyListeners();
    }
  }

  /// تسجيل شاشة جديدة بالـ IP بشكل دائم (يعمل فوراً حتى لو الشاشة مغلقة حالياً!)
  Future<TvDevice> addManualDevice({
    required String ip,
    required TvBrand brand,
    String? customName,
    TvProtocol? protocol,
    String? macAddress,
    bool saveOnly = false,
  }) async {
    final hasCustomName = customName != null && customName.trim().isNotEmpty;
    final normMac = TvDevice.normalizeMac(macAddress);
    var device = await _discoveryService.probeSingleIp(
      ip,
      customName: hasCustomName ? customName.trim() : null,
      preferredBrand: brand,
      forcedProtocol: protocol,
      knownMac: normMac,
    );

    device = device.copyWith(
      name: hasCustomName ? customName.trim() : device.name,
      brand: brand,
      userRenamed: hasCustomName,
      userEditedBrand: true,
      macAddress: normMac ?? device.macAddress,
      isRegistered: true,
    );

    final saved = await _upsertSavedDevice(device, forceRename: hasCustomName);
    if (saveOnly) {
      _activeDevice ??= saved;
      await _persistSavedDevices();
      unawaited(_ensurePersistentDriver(saved, silentBackground: true));
      notifyListeners();
    } else {
      await connectToDevice(saved);
    }
    return saved;
  }

  Future<void> switchDeviceProtocol(TvProtocol newProtocol) async {
    final current = _activeDevice;
    if (current == null) return;

    final oldId = current.id;
    await _disposeDriverForId(oldId);

    final updated = TvDevice.create(
      name: current.name,
      ip: current.ip,
      brand: current.brand,
      protocol: newProtocol,
      macAddress: current.macAddress,
      altMacAddress: current.altMacAddress,
      modelName: current.modelName,
      userRenamed: current.userRenamed,
      userEditedBrand: current.userEditedBrand,
      isRegistered: true,
      upnpRenderingControlUrl: current.upnpRenderingControlUrl,
      upnpAvTransportUrl: current.upnpAvTransportUrl,
    );

    final idx = _savedDevices.indexWhere((d) => d.id == oldId);
    if (idx >= 0) {
      _savedDevices[idx] = updated;
    } else {
      _savedDevices.add(updated);
    }

    await _persistSavedDevices();
    await connectToDevice(updated, forceReconnect: true);
  }

  Future<TvDriver> _ensurePersistentDriver(
    TvDevice device, {
    bool forceReconnect = false,
    bool silentBackground = false,
  }) async {
    final target = await _upsertSavedDevice(device.copyWith(isRegistered: true));

    final existing = _driverPool[target.id];
    final currentSt = _deviceStates[target.id];
    if (existing != null &&
        !forceReconnect &&
        (currentSt == TvConnectionState.connected ||
            currentSt == TvConnectionState.connecting ||
            currentSt == TvConnectionState.awaitingPin ||
            currentSt == TvConnectionState.awaitingTvApproval)) {
      existing.device = target;
      notifyListeners();
      return existing;
    }

    await _disposeDriverForId(target.id);

    final driver = TvDriver.create(target);
    _driverPool[target.id] = driver;
    _deviceStates[target.id] = TvConnectionState.connecting;
    _deviceErrors[target.id] = null;
    notifyListeners();

    _stateSubs[target.id] = driver.stateStream.listen((newState) {
      final curId = driver.device.id;
      _deviceStates[curId] = newState;
      _deviceErrors[curId] =
          (silentBackground && newState == TvConnectionState.error)
              ? null
              : driver.lastError;
      notifyListeners();
    });

    _deviceSubs[target.id] = driver.deviceUpdatedStream.listen((updatedDevice) {
      final oldId = driver.device.id;
      unawaited(() async {
        final saved = await _upsertSavedDevice(updatedDevice);
        driver.device = saved;
        _migrateDriverPoolKey(oldId, saved);
        if (_activeDevice?.id == oldId || _activeDevice?.id == saved.id) {
          _activeDevice = saved;
        }
        notifyListeners();
      }());
    });

    await driver.connect();
    return driver;
  }

  /// اختيار شاشة والتبديل الفوري إليها مع الحفاظ على اتصال باقي الشاشات مفتوحاً في الخلفية
  Future<void> connectToDevice(
    TvDevice device, {
    bool forceReconnect = false,
  }) async {
    final targetDevice =
        await _upsertSavedDevice(device.copyWith(isRegistered: true));

    _activeDevice = targetDevice;
    notifyListeners();

    await _persistSavedDevices();

    await _ensurePersistentDriver(
      targetDevice,
      forceReconnect: forceReconnect,
      silentBackground: false,
    );
  }

  TvDriver? get _activeDriver =>
      _activeDevice != null ? _driverPool[_activeDevice!.id] : null;

  Future<void> refreshPin() async {
    final drv = _activeDriver;
    if (drv == null) return;
    _deviceErrors[_activeDevice!.id] = null;
    notifyListeners();
    await drv.requestNewPin();
  }

  Future<void> setVolumeLevel(int volume) async {
    if (_activeDevice == null) return;
    final drv = _activeDriver ?? await _ensurePersistentDriver(_activeDevice!);
    await drv.setVolumeLevel(volume);
    notifyListeners();
  }

  Future<void> changeInputSource(String sourceKey) async {
    if (_hapticEnabled) {
      HapticFeedback.selectionClick();
    }
    if (_activeDevice == null) return;
    final drv = _activeDriver ?? await _ensurePersistentDriver(_activeDevice!);
    await drv.changeInputSource(sourceKey);
  }

  Future<void> submitPin(String pin) async {
    final drv = _activeDriver;
    if (drv == null) return;
    _deviceErrors[_activeDevice!.id] = null;
    notifyListeners();
    await drv.submitPairingPin(pin);
  }

  Future<void> pressKey(RemoteKey key) async {
    if (_hapticEnabled) {
      HapticFeedback.lightImpact();
    }
    if (_activeDevice == null) return;
    final drv = _activeDriver ?? await _ensurePersistentDriver(_activeDevice!);
    await drv.sendKey(key);
  }

  Future<void> sendKeyboardText(String text) async {
    if (text.isEmpty || _activeDevice == null) return;
    if (_hapticEnabled) {
      HapticFeedback.selectionClick();
    }
    final drv = _activeDriver ?? await _ensurePersistentDriver(_activeDevice!);
    await drv.sendText(text);
  }

  Future<void> launchTvApp(TvAppShortcut app) async {
    if (_hapticEnabled) {
      HapticFeedback.mediumImpact();
    }
    if (_activeDevice == null) return;
    final drv = _activeDriver ?? await _ensurePersistentDriver(_activeDevice!);
    await drv.launchApp(app);
  }

  Future<void> removeSavedDevice(String id) async {
    await _disposeDriverForId(id);
    _savedDevices.removeWhere((d) => d.id == id);
    if (_activeDevice?.id == id) {
      _activeDevice = _savedDevices.isNotEmpty ? _savedDevices.first : null;
    }
    await _persistSavedDevices();
    notifyListeners();
  }

  Future<void> reconnect() async {
    if (_activeDevice != null) {
      await connectToDevice(_activeDevice!, forceReconnect: true);
    }
  }

  Future<TvDevice> _upsertSavedDevice(
    TvDevice device, {
    bool forceRename = false,
  }) async {
    final idx = _findMatchingSavedIndex(device);
    late final TvDevice saved;

    if (idx >= 0) {
      final prev = _savedDevices[idx];
      final oldId = prev.id;
      saved = _mergeSavedWithIncoming(prev, device, forceRename: forceRename);
      _savedDevices[idx] = saved;
      _migrateDriverPoolKey(oldId, saved);
    } else {
      saved = device.copyWith(isRegistered: true);
      _savedDevices.add(saved);
    }

    if (_activeDevice != null &&
        (_activeDevice!.id == saved.id ||
            (_activeDevice!.ip == saved.ip &&
                _activeDevice!.protocol == saved.protocol))) {
      _activeDevice = saved;
    }

    await _persistSavedDevices();
    return saved;
  }

  Future<void> _persistSavedDevices() {
    _persistChain = _persistChain.then((_) async {
      final prefs = await SharedPreferences.getInstance();
      final raw = _savedDevices.map((d) => d.toJson()).toList();
      await prefs.setStringList(_prefSavedDevices, raw);
      if (_activeDevice != null) {
        await prefs.setString(_prefLastDeviceId, _activeDevice!.id);
      }
    }).catchError((_) {});
    return _persistChain;
  }

  Future<void> _disposeDriverForId(String id) async {
    await _stateSubs.remove(id)?.cancel();
    await _deviceSubs.remove(id)?.cancel();
    final drv = _driverPool.remove(id);
    _deviceStates.remove(id);
    _deviceErrors.remove(id);
    if (drv != null) {
      await drv.disconnect();
      drv.dispose();
    }
  }

  @override
  void dispose() {
    _autoReconnectTimer?.cancel();
    stopDiscovery();
    for (final id in List<String>.from(_driverPool.keys)) {
      _disposeDriverForId(id);
    }
    super.dispose();
  }
}
