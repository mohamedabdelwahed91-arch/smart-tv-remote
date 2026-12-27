import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/remote_command.dart';
import '../models/tv_brand.dart';
import '../models/tv_device.dart';
import '../protocols/tv_driver.dart';
import '../services/discovery_service.dart';

/// المتحكم الرئيسي (State Controller) مع حوض اتصالات دائمة متزامنة بكل الشاشات (Persistent Multi-TV Pool)،
/// وإعادة الاتصال التلقائي في الخلفية، ودعم تسمية كل شاشة باسم مخصص دائم.
class RemoteController extends ChangeNotifier {
  static const String _prefSavedDevices = 'saved_tv_devices_v1';
  static const String _prefLastDeviceId = 'last_selected_tv_id_v1';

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

  bool _isScanning = false;
  bool _hapticEnabled = true;

  List<TvDevice> get savedDevices => List.unmodifiable(_savedDevices);
  List<TvDevice> get discoveredDevices => List.unmodifiable(_discoveredDevices);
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

  Future<void> initialize() async {
    final prefs = await SharedPreferences.getInstance();
    final rawList = prefs.getStringList(_prefSavedDevices) ?? [];
    _savedDevices.clear();
    for (final raw in rawList) {
      try {
        _savedDevices.add(TvDevice.fromJson(raw));
      } catch (_) {}
    }

    final lastId = prefs.getString(_prefLastDeviceId);
    if (_savedDevices.isNotEmpty) {
      final match = lastId != null
          ? (_savedDevices.where((d) => d.id == lastId).firstOrNull ??
              _savedDevices.first)
          : _savedDevices.first;
      _activeDevice = match;
      // فتح اتصال دائم بجميع الشاشات المقترنة المحفوظة + الشاشة النشطة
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
    }

    // مراقب الاتصال الدائم في الخلفية كل 15 ثانية لإعادة ربط أي شاشة مقترنة فور تشغيلها
    _autoReconnectTimer?.cancel();
    _autoReconnectTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      for (final dev in List<TvDevice>.from(_savedDevices)) {
        final st = _deviceStates[dev.id];
        if (dev.isPaired &&
            st != TvConnectionState.connected &&
            st != TvConnectionState.connecting &&
            st != TvConnectionState.awaitingPin) {
          unawaited(_ensurePersistentDriver(dev, silentBackground: true));
        }
      }
    });

    notifyListeners();
  }

  void toggleHaptic() {
    _hapticEnabled = !_hapticEnabled;
    notifyListeners();
  }

  /// تسمية / إعادة تسمية أي شاشة باسم مخصص دائم (مثلاً: شاشة الصالة، شاشة غرفة النوم)
  Future<void> renameDevice(String id, String newName) async {
    final trimmed = newName.trim();
    if (trimmed.isEmpty) return;

    final idx = _savedDevices.indexWhere((d) => d.id == id);
    TvDevice? updated;
    if (idx >= 0) {
      updated = _savedDevices[idx].copyWith(name: trimmed, userRenamed: true);
      _savedDevices[idx] = updated;
    } else {
      final disc = _discoveredDevices.where((d) => d.id == id).firstOrNull;
      if (disc != null) {
        updated = disc.copyWith(name: trimmed, userRenamed: true);
        _savedDevices.insert(0, updated);
      }
    }

    if (updated == null) return;

    final discIdx = _discoveredDevices.indexWhere((d) => d.id == id);
    if (discIdx >= 0) {
      _discoveredDevices[discIdx] = updated;
    }
    if (_activeDevice?.id == id) {
      _activeDevice = updated;
    }
    final drv = _driverPool[id];
    if (drv != null) {
      drv.device = updated;
    }

    await _persistSavedDevices();
    notifyListeners();
  }

  /// بدء البحث التلقائي عن شاشات سامسونج وتوشيبا وهاير على الواي فاي
  Future<void> startDiscovery() async {
    await stopDiscovery();
    _discoveredDevices.clear();
    _isScanning = true;
    notifyListeners();

    _scanSub = _discoveryService.discoverDevices().listen(
      (device) {
        final saved = _savedDevices.where((s) => s.id == device.id).firstOrNull;
        final merged = saved != null
            ? device.copyWith(
                name: saved.userRenamed ? saved.name : device.name,
                userRenamed: saved.userRenamed,
                pairingToken: saved.pairingToken ?? device.pairingToken,
                isPaired: saved.isPaired || device.isPaired,
                macAddress: saved.macAddress ?? device.macAddress,
                altMacAddress: saved.altMacAddress ?? device.altMacAddress,
              )
            : device;

        unawaited(_upsertSavedDevice(merged));

        final existingIdx =
            _discoveredDevices.indexWhere((d) => d.id == merged.id);
        if (existingIdx == -1) {
          _discoveredDevices.add(merged);
        } else {
          _discoveredDevices[existingIdx] = merged;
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

  /// إضافة شاشة يدوياً عبر عنوان الـ IP مع كشف البروتوكول المناسب أو تحديده
  Future<TvDevice> addManualDevice({
    required String ip,
    required TvBrand brand,
    String? customName,
    TvProtocol? protocol,
    String? macAddress,
  }) async {
    final hasCustomName = customName != null && customName.trim().isNotEmpty;
    var device = await _discoveryService.probeSingleIp(
      ip,
      customName: hasCustomName ? customName.trim() : null,
      preferredBrand: brand,
      forcedProtocol: protocol,
    );

    if (hasCustomName) {
      device = device.copyWith(userRenamed: true);
    }
    if (macAddress != null && macAddress.trim().isNotEmpty) {
      device = device.copyWith(macAddress: macAddress.trim().toUpperCase());
    }

    await _upsertSavedDevice(device);
    await connectToDevice(device);
    return device;
  }

  /// تغيير البروتوكول للشاشة الحالية
  Future<void> switchDeviceProtocol(TvProtocol newProtocol) async {
    final current = _activeDevice;
    if (current == null) return;

    await _disposeDriverForId(current.id);
    _savedDevices.removeWhere((d) => d.id == current.id);

    final updated = TvDevice.create(
      name: current.name,
      ip: current.ip,
      brand: current.brand,
      protocol: newProtocol,
      macAddress: current.macAddress,
      altMacAddress: current.altMacAddress,
      modelName: current.modelName,
      userRenamed: current.userRenamed,
      upnpRenderingControlUrl: current.upnpRenderingControlUrl,
      upnpAvTransportUrl: current.upnpAvTransportUrl,
    );

    await _upsertSavedDevice(updated);
    await connectToDevice(updated, forceReconnect: true);
  }

  Future<TvDriver> _ensurePersistentDriver(
    TvDevice device, {
    bool forceReconnect = false,
    bool silentBackground = false,
  }) async {
    final saved = _savedDevices.where((d) => d.id == device.id).firstOrNull;
    final target = saved != null
        ? device.copyWith(
            name: saved.userRenamed ? saved.name : device.name,
            userRenamed: saved.userRenamed,
            pairingToken: saved.pairingToken ?? device.pairingToken,
            isPaired: saved.isPaired || device.isPaired,
            macAddress: saved.macAddress ?? device.macAddress,
            altMacAddress: saved.altMacAddress ?? device.altMacAddress,
          )
        : device;

    await _upsertSavedDevice(target);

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
      _deviceStates[target.id] = newState;
      _deviceErrors[target.id] =
          (silentBackground && newState == TvConnectionState.error)
              ? null
              : driver.lastError;
      notifyListeners();
    });

    _deviceSubs[target.id] = driver.deviceUpdatedStream.listen((updatedDevice) {
      final prev = _savedDevices.where((d) => d.id == updatedDevice.id).firstOrNull;
      final kept = (prev != null && prev.userRenamed)
          ? updatedDevice.copyWith(name: prev.name, userRenamed: true)
          : updatedDevice;
      if (_activeDevice?.id == kept.id) {
        _activeDevice = kept;
      }
      _upsertSavedDevice(kept);
      notifyListeners();
    });

    await driver.connect();
    return driver;
  }

  /// اختيار شاشة والتبديل الفوري إليها مع الحفاظ على اتصال باقي الشاشات مفتوحاً في الخلفية
  Future<void> connectToDevice(
    TvDevice device, {
    bool forceReconnect = false,
  }) async {
    final saved = _savedDevices.where((d) => d.id == device.id).firstOrNull;
    final targetDevice = saved ?? device;

    _activeDevice = targetDevice;
    notifyListeners();

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefLastDeviceId, targetDevice.id);

    await _ensurePersistentDriver(
      targetDevice,
      forceReconnect: forceReconnect,
      silentBackground: false,
    );
  }

  TvDriver? get _activeDriver =>
      _activeDevice != null ? _driverPool[_activeDevice!.id] : null;

  /// طلب إظهار كود PIN جديد على الشاشة
  Future<void> refreshPin() async {
    final drv = _activeDriver;
    if (drv == null) return;
    _deviceErrors[_activeDevice!.id] = null;
    notifyListeners();
    await drv.requestNewPin();
  }

  /// ضبط مستوى الصوت المباشر (0–100)
  Future<void> setVolumeLevel(int volume) async {
    if (_activeDevice == null) return;
    final drv = _activeDriver ?? await _ensurePersistentDriver(_activeDevice!);
    await drv.setVolumeLevel(volume);
    notifyListeners();
  }

  /// تحويل مدخل الشاشة المباشر (TV / HDMI 1 / HDMI 2 / HDMI 3 / AV)
  Future<void> changeInputSource(String sourceKey) async {
    if (_hapticEnabled) {
      HapticFeedback.selectionClick();
    }
    if (_activeDevice == null) return;
    final drv = _activeDriver ?? await _ensurePersistentDriver(_activeDevice!);
    await drv.changeInputSource(sourceKey);
  }

  /// إرسال كود الـ PIN الظاهر على شاشات Android TV (6 خانات) أو VIDAA (4 أرقام)
  Future<void> submitPin(String pin) async {
    final drv = _activeDriver;
    if (drv == null) return;
    _deviceErrors[_activeDevice!.id] = null;
    notifyListeners();
    await drv.submitPairingPin(pin);
  }

  /// إرسال ضغطة زر من الريموت إلى الشاشة مع استجابة اهتزازية سريعة
  Future<void> pressKey(RemoteKey key) async {
    if (_hapticEnabled) {
      HapticFeedback.lightImpact();
    }
    if (_activeDevice == null) {
      return;
    }
    final drv = _activeDriver ?? await _ensurePersistentDriver(_activeDevice!);
    await drv.sendKey(key);
  }

  /// إرسال نص من كيبورد الموبايل إلى بحث الشاشة
  Future<void> sendKeyboardText(String text) async {
    if (text.isEmpty || _activeDevice == null) return;
    if (_hapticEnabled) {
      HapticFeedback.selectionClick();
    }
    final drv = _activeDriver ?? await _ensurePersistentDriver(_activeDevice!);
    await drv.sendText(text);
  }

  /// تشغيل تطبيق مباشرة على الشاشة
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

  Future<void> _upsertSavedDevice(TvDevice device) async {
    final idx = _savedDevices.indexWhere((d) => d.id == device.id);
    if (idx >= 0) {
      final existing = _savedDevices[idx];
      final keepName =
          (existing.userRenamed && !device.userRenamed) ? existing.name : device.name;
      _savedDevices[idx] = device.copyWith(
        name: keepName,
        userRenamed: existing.userRenamed || device.userRenamed,
      );
    } else {
      _savedDevices.insert(0, device);
    }
    await _persistSavedDevices();
  }

  Future<void> _persistSavedDevices() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = _savedDevices.map((d) => d.toJson()).toList();
    await prefs.setStringList(_prefSavedDevices, raw);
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
