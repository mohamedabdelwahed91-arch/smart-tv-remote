import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../models/remote_command.dart';
import '../services/wol_service.dart';
import 'android_tv_cert_manager.dart';
import 'android_tv_proto.dart';
import 'tv_driver.dart';

/// مشغل شاشات Android TV و Google TV (المعتمد في أغلب شاشات توشيبا وهاير الذكية)
/// يستخدم بروتوكول Android TV Remote Service v2 الرسمي:
/// - الاقتران بكود PIN سداسي عشري على منفذ mTLS 6467
/// - التحكم الفوري ونبضات الاتصال (Heartbeat) على منفذ mTLS 6466
class AndroidTvDriver extends TvDriver {
  static const int _remotePort = 6466;
  static const int _pairingPort = 6467;

  final AndroidTvCertManager _certManager = AndroidTvCertManager();

  SecureSocket? _remoteSocket;
  StreamSubscription<Uint8List>? _remoteSub;
  final AndroidTvFrameReader _remoteReader = AndroidTvFrameReader();

  SecureSocket? _pairingSocket;
  StreamSubscription<Uint8List>? _pairingSub;
  final AndroidTvFrameReader _pairingReader = AndroidTvFrameReader();
  Uint8List? _serverCertDer;
  Completer<bool>? _secretAckCompleter;

  bool _receivedFirstRemoteHandshake = false;

  AndroidTvDriver(super.device);

  @override
  Future<void> connect() async {
    await disconnect();
    updateState(TvConnectionState.connecting);

    try {
      await _certManager.ensureInitialized();
    } catch (e) {
      updateState(
        TvConnectionState.error,
        error: 'فشل تجهيز شهادة الأمان لنظام Android TV: $e',
      );
      return;
    }

    if (!device.isPaired) {
      await _startPairingSession();
      return;
    }

    await _connectControlChannel();
  }

  Future<void> _connectControlChannel() async {
    _remoteReader.clear();
    _receivedFirstRemoteHandshake = false;

    try {
      final securityContext = _certManager.createSecurityContext();
      _remoteSocket = await SecureSocket.connect(
        device.ip,
        _remotePort,
        context: securityContext,
        onBadCertificate: (_) => true,
        timeout: const Duration(seconds: 6),
      );

      _remoteSub = _remoteSocket!.listen(
        (chunk) {
          final frames = _remoteReader.addChunk(chunk);
          for (final frame in frames) {
            _handleRemoteFrame(frame);
          }
        },
        onDone: () {
          // إذا أغلقت الشاشة منفذ 6466 فوراً قبل إتمام الـ Handshake، فهذا يعني أن الشهادة تحتاج اقتران PIN جديد
          if (!_receivedFirstRemoteHandshake) {
            notifyDeviceUpdated(device.copyWith(isPaired: false));
            _startPairingSession();
          } else if (state == TvConnectionState.connected) {
            updateState(TvConnectionState.disconnected);
          }
        },
        onError: (_) {
          if (!_receivedFirstRemoteHandshake) {
            notifyDeviceUpdated(device.copyWith(isPaired: false));
            _startPairingSession();
          } else {
            updateState(
              TvConnectionState.error,
              error: 'انقطع الاتصال بشاشة Android TV.',
            );
          }
        },
      );
    } catch (_) {
      updateState(
        TvConnectionState.error,
        error:
            'تعذر الوصول لخدمة Android TV Remote على (${device.ip}:$_remotePort). تأكد أن الشاشة مفتوحة وعلى نفس الواي فاي.',
      );
    }
  }

  void _handleRemoteFrame(Uint8List frame) {
    final parsed = AndroidTvProto.parseRemoteMessage(frame);

    if (parsed.hasError && !_receivedFirstRemoteHandshake) {
      // الشاشة تطلب إعادة الاقتران
      notifyDeviceUpdated(device.copyWith(isPaired: false));
      _startPairingSession();
      return;
    }

    if (parsed.hasConfigure) {
      _remoteSocket?.add(AndroidTvProto.buildRemoteConfigureFrame());
      _receivedFirstRemoteHandshake = true;
      updateState(TvConnectionState.connected);
    }

    if (parsed.hasSetActive) {
      _remoteSocket?.add(AndroidTvProto.buildRemoteSetActiveFrame());
      if (!_receivedFirstRemoteHandshake) {
        _receivedFirstRemoteHandshake = true;
        updateState(TvConnectionState.connected);
      }
    }

    if (parsed.pingRequestVal != null) {
      _remoteSocket?.add(
        AndroidTvProto.buildRemotePingResponseFrame(parsed.pingRequestVal!),
      );
    }
  }

  // ---------------------------------------------------------------------------
  // جلسة الاقتران (Pairing Session على منفذ 6467)
  // ---------------------------------------------------------------------------
  Future<void> _startPairingSession() async {
    await _closePairingSocket();
    _pairingReader.clear();
    updateState(TvConnectionState.connecting);

    try {
      final ctx = _certManager.createSecurityContext();
      _pairingSocket = await SecureSocket.connect(
        device.ip,
        _pairingPort,
        context: ctx,
        onBadCertificate: (_) => true,
        timeout: const Duration(seconds: 6),
      );

      final peerCert = _pairingSocket!.peerCertificate;
      if (peerCert == null) {
        updateState(
          TvConnectionState.error,
          error: 'لم تُرسل الشاشة شهادة الأمان اللازمة للاقتران.',
        );
        return;
      }
      _serverCertDer = Uint8List.fromList(peerCert.der);

      _pairingSub = _pairingSocket!.listen(
        (chunk) {
          final frames = _pairingReader.addChunk(chunk);
          for (final frame in frames) {
            _handlePairingFrame(frame);
          }
        },
        onError: (_) {
          if (state == TvConnectionState.awaitingPin) {
            updateState(
              TvConnectionState.error,
              error: 'انقطعت جلسة الاقتران مع الشاشة. أعد المحاولة.',
            );
          }
        },
      );

      // بدء خطوة 1: إرسال PairingRequest
      _pairingSocket!.add(AndroidTvProto.buildPairingRequestFrame());
    } catch (_) {
      updateState(
        TvConnectionState.error,
        error:
            'تعذر فتح منفذ الاقتران ($_pairingPort) مع الشاشة. تأكد أن الشاشة بنظام Android TV / Google TV أو جرب بروتوكول VIDAA في الإعدادات.',
      );
    }
  }

  void _handlePairingFrame(Uint8List frame) {
    final msg = AndroidTvProto.parsePairingMessage(frame);

    if (msg.status != 200) {
      if (_secretAckCompleter != null && !_secretAckCompleter!.isCompleted) {
        _secretAckCompleter!.complete(false);
      }
      updateState(
        TvConnectionState.error,
        error: 'رفضت الشاشة كود الاقتران (الحالة: ${msg.status}). حاول مجدداً.',
      );
      return;
    }

    if (msg.hasRequestAck) {
      _pairingSocket?.add(AndroidTvProto.buildPairingOptionFrame());
    } else if (msg.hasOption) {
      _pairingSocket?.add(AndroidTvProto.buildPairingConfigurationFrame());
    } else if (msg.hasConfigAck) {
      // الآن يظهر كود مكون من 6 حروف/أرقام على شاشة التلفزيون!
      updateState(TvConnectionState.awaitingPin);
    } else if (msg.hasSecretAck) {
      if (_secretAckCompleter != null && !_secretAckCompleter!.isCompleted) {
        _secretAckCompleter!.complete(true);
      }
    }
  }

  @override
  Future<void> submitPairingPin(String pin) async {
    if (_pairingSocket == null || _serverCertDer == null) {
      await _startPairingSession();
      return;
    }

    try {
      final secretBytes = AndroidTvCertManager.computePairingSecret(
        clientCertDer: _certManager.clientCertDer,
        serverCertDer: _serverCertDer!,
        sixCharHexPin: pin,
      );

      _secretAckCompleter = Completer<bool>();
      _pairingSocket!.add(AndroidTvProto.buildPairingSecretFrame(secretBytes));

      final accepted = await _secretAckCompleter!.future.timeout(
        const Duration(seconds: 6),
        onTimeout: () => false,
      );

      if (accepted) {
        await _closePairingSocket();
        notifyDeviceUpdated(device.copyWith(isPaired: true));
        // مهلة قصيرة لتسجيل الشاشة للشهادة قبل فتح قناة التحكم 6466
        await Future<void>.delayed(const Duration(milliseconds: 350));
        await _connectControlChannel();
      } else {
        updateState(
          TvConnectionState.error,
          error: 'لم تقبل الشاشة كود الـ PIN. أعد الاتصال وأدخل الكود الجديد.',
        );
      }
    } on FormatException catch (e) {
      // خطأ محلي في كتابة الكود (نبقي نافذة الـ PIN مفتوحة مع عرض التنبيه)
      updateState(TvConnectionState.awaitingPin, error: e.message);
    } catch (e) {
      updateState(
        TvConnectionState.error,
        error: 'حدث خطأ أثناء التحقق من الكود: $e',
      );
    }
  }

  @override
  Future<void> requestNewPin() async {
    notifyDeviceUpdated(device.copyWith(isPaired: false));
    await _startPairingSession();
  }

  @override
  Future<void> changeInputSource(String sourceKey) async {
    const sourceKeyCodes = {
      'tv': 170,
      'hdmi1': 243,
      'hdmi2': 244,
      'hdmi3': 245,
      'av': 247,
    };
    final code = sourceKeyCodes[sourceKey];
    if (code == null) {
      await sendKey(RemoteKey.source);
      return;
    }
    if (_remoteSocket == null || state != TvConnectionState.connected) {
      await connect();
      if (_remoteSocket == null || state != TvConnectionState.connected) return;
    }
    _remoteSocket?.add(AndroidTvProto.buildRemoteKeyInjectFrame(code));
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

    if (_remoteSocket == null || state != TvConnectionState.connected) {
      await connect();
      if (_remoteSocket == null || state != TvConnectionState.connected) return;
    }

    final keyCode = AndroidTvProto.mapKeyToAndroidKeyCode(key);
    _remoteSocket?.add(AndroidTvProto.buildRemoteKeyInjectFrame(keyCode));
  }

  @override
  Future<void> sendText(String text) async {
    if (_remoteSocket == null || state != TvConnectionState.connected) return;
    // إرسال الحروف والأرقام كأحداث لوحة مفاتيح أندرويد متتابعة للبحث السريع في يوتيوب وجوجل
    for (final rune in text.toLowerCase().runes) {
      final code = _asciiCharToAndroidKeyCode(rune);
      if (code != null) {
        _remoteSocket?.add(AndroidTvProto.buildRemoteKeyInjectFrame(code));
        await Future<void>.delayed(const Duration(milliseconds: 35));
      }
    }
  }

  int? _asciiCharToAndroidKeyCode(int rune) {
    if (rune >= 0x30 && rune <= 0x39) {
      return 7 + (rune - 0x30); // KEYCODE_0..9
    }
    if (rune >= 0x61 && rune <= 0x7A) {
      return 29 + (rune - 0x61); // KEYCODE_A..Z
    }
    if (rune == 0x20) return 62; // KEYCODE_SPACE
    if (rune == 0x2E) return 56; // KEYCODE_PERIOD
    return null;
  }

  @override
  Future<void> launchApp(TvAppShortcut app) async {
    if (_remoteSocket == null || state != TvConnectionState.connected) {
      await connect();
      if (_remoteSocket == null || state != TvConnectionState.connected) return;
    }
    _remoteSocket?.add(
      AndroidTvProto.buildRemoteAppLinkLaunchFrame(app.androidTvDeepLink),
    );
  }

  Future<void> _closePairingSocket() async {
    await _pairingSub?.cancel();
    _pairingSub = null;
    try {
      await _pairingSocket?.close();
      _pairingSocket?.destroy();
    } catch (_) {}
    _pairingSocket = null;
  }

  @override
  Future<void> disconnect() async {
    await _closePairingSocket();
    await _remoteSub?.cancel();
    _remoteSub = null;
    try {
      await _remoteSocket?.close();
      _remoteSocket?.destroy();
    } catch (_) {}
    _remoteSocket = null;
    if (state != TvConnectionState.disconnected) {
      updateState(TvConnectionState.disconnected);
    }
  }
}
