import 'dart:convert';
import 'dart:typed_data';

import '../models/remote_command.dart';

/// تنفيذ كامل وخفيف الوزن بلغة Dart النقية لرسائل Protocol Buffers
/// الخاصة ببروتوكول Android TV Remote v2:
/// - PairingMessage (منفذ 6467)
/// - RemoteMessage (منفذ 6466)
class AndroidTvProto {
  // ---------------------------------------------------------------------------
  // أدوات ترميز وفك ترميز Protobuf الأساسية (Varint + Length-Delimited)
  // ---------------------------------------------------------------------------
  static Uint8List encodeVarint(int value) {
    final out = <int>[];
    var v = value;
    while (v >= 0x80) {
      out.add((v & 0x7F) | 0x80);
      v >>= 7;
    }
    out.add(v & 0x7F);
    return Uint8List.fromList(out);
  }

  static ({int value, int bytesRead})? tryDecodeVarint(
    Uint8List buffer, [
    int offset = 0,
  ]) {
    var result = 0;
    var shift = 0;
    for (var i = offset; i < buffer.length; i++) {
      final byte = buffer[i];
      result |= (byte & 0x7F) << shift;
      if ((byte & 0x80) == 0) {
        return (value: result, bytesRead: i - offset + 1);
      }
      shift += 7;
      if (shift > 63) {
        throw const FormatException('Protobuf varint overflow');
      }
    }
    return null; // البيانات لم تكتمل بعد في الـ TCP Stream
  }

  /// تغليف الرسالة بطولها كـ Varint للإرسال عبر الـ TLS Socket
  static Uint8List wrapLengthPrefixedFrame(Uint8List messageBytes) {
    final b = BytesBuilder()
      ..add(encodeVarint(messageBytes.length))
      ..add(messageBytes);
    return b.toBytes();
  }

  static void _writeVarintField(BytesBuilder b, int fieldNumber, int value) {
    b.add(encodeVarint((fieldNumber << 3) | 0)); // Wire type 0 = Varint
    b.add(encodeVarint(value));
  }

  static void _writeBytesField(
    BytesBuilder b,
    int fieldNumber,
    List<int> bytes,
  ) {
    b.add(encodeVarint((fieldNumber << 3) | 2)); // Wire type 2 = Length-delimited
    b.add(encodeVarint(bytes.length));
    b.add(bytes);
  }

  static void _writeStringField(BytesBuilder b, int fieldNumber, String text) {
    _writeBytesField(b, fieldNumber, utf8.encode(text));
  }

  /// قارئ عام لحقول رسالة Protobuf إلى خريطة أرقام الحقول
  static Map<int, List<Object>> parseFields(Uint8List bytes) {
    final fields = <int, List<Object>>{};
    var idx = 0;
    while (idx < bytes.length) {
      final tagInfo = tryDecodeVarint(bytes, idx);
      if (tagInfo == null) break;
      idx += tagInfo.bytesRead;

      final fieldNumber = tagInfo.value >> 3;
      final wireType = tagInfo.value & 0x07;

      if (wireType == 0) {
        final valInfo = tryDecodeVarint(bytes, idx);
        if (valInfo == null) break;
        idx += valInfo.bytesRead;
        fields.putIfAbsent(fieldNumber, () => []).add(valInfo.value);
      } else if (wireType == 2) {
        final lenInfo = tryDecodeVarint(bytes, idx);
        if (lenInfo == null) break;
        idx += lenInfo.bytesRead;
        final end = (idx + lenInfo.value).clamp(idx, bytes.length);
        final sub = Uint8List.sublistView(bytes, idx, end);
        idx = end;
        fields.putIfAbsent(fieldNumber, () => []).add(sub);
      } else if (wireType == 5) {
        idx += 4;
      } else if (wireType == 1) {
        idx += 8;
      } else {
        break;
      }
    }
    return fields;
  }

  // ---------------------------------------------------------------------------
  // 1. رسائل الاقتران PairingMessage (منفذ TLS 6467)
  // ---------------------------------------------------------------------------

  /// خطوة 1: إرسال طلب الاقتران المبدئي (field 10 = PairingRequest)
  static Uint8List buildPairingRequestFrame({
    String serviceName = 'atvremote',
    String clientName = 'Smart TV Remote',
  }) {
    final req = BytesBuilder();
    _writeStringField(req, 1, serviceName);
    _writeStringField(req, 2, clientName);

    final outer = BytesBuilder();
    _writeVarintField(outer, 1, 2); // protocol_version = 2
    _writeVarintField(outer, 2, 200); // status = STATUS_OK (200)
    _writeBytesField(outer, 10, req.toBytes());
    return wrapLengthPrefixedFrame(outer.toBytes());
  }

  /// خطوة 2: إرسال خيارات الترميز (field 20 = PairingOption، كود سداسي عشري من 6 خانات)
  static Uint8List buildPairingOptionFrame() {
    final encoding = BytesBuilder();
    _writeVarintField(encoding, 1, 3); // ENCODING_TYPE_HEXADECIMAL = 3
    _writeVarintField(encoding, 2, 6); // symbol_length = 6

    final option = BytesBuilder();
    _writeBytesField(option, 1, encoding.toBytes()); // input_encodings
    _writeVarintField(option, 3, 1); // preferred_role = ROLE_TYPE_INPUT (1)

    final outer = BytesBuilder();
    _writeVarintField(outer, 1, 2);
    _writeVarintField(outer, 2, 200);
    _writeBytesField(outer, 20, option.toBytes());
    return wrapLengthPrefixedFrame(outer.toBytes());
  }

  /// خطوة 3: تأكيد إعدادات عرض كود الـ PIN على شاشة التلفزيون (field 30 = PairingConfiguration)
  static Uint8List buildPairingConfigurationFrame() {
    final encoding = BytesBuilder();
    _writeVarintField(encoding, 1, 3); // ENCODING_TYPE_HEXADECIMAL = 3
    _writeVarintField(encoding, 2, 6); // symbol_length = 6

    final config = BytesBuilder();
    _writeBytesField(config, 1, encoding.toBytes()); // encoding
    _writeVarintField(config, 2, 1); // client_role = ROLE_TYPE_INPUT (1)

    final outer = BytesBuilder();
    _writeVarintField(outer, 1, 2);
    _writeVarintField(outer, 2, 200);
    _writeBytesField(outer, 30, config.toBytes());
    return wrapLengthPrefixedFrame(outer.toBytes());
  }

  /// خطوة 4: إرسال هاش التحقق من كود الـ PIN (field 40 = PairingSecret)
  static Uint8List buildPairingSecretFrame(Uint8List secretBytes) {
    final secret = BytesBuilder();
    _writeBytesField(secret, 1, secretBytes);

    final outer = BytesBuilder();
    _writeVarintField(outer, 1, 2);
    _writeVarintField(outer, 2, 200);
    _writeBytesField(outer, 40, secret.toBytes());
    return wrapLengthPrefixedFrame(outer.toBytes());
  }

  /// تحليل رد الشاشة أثناء الاقتران
  static ({
    int status,
    bool hasRequestAck,
    bool hasOption,
    bool hasConfigAck,
    bool hasSecretAck,
  }) parsePairingMessage(Uint8List framePayload) {
    final fields = parseFields(framePayload);
    final status = (fields[2]?.first as int?) ?? 0;
    return (
      status: status,
      hasRequestAck: fields.containsKey(11),
      hasOption: fields.containsKey(20),
      hasConfigAck: fields.containsKey(31),
      hasSecretAck: fields.containsKey(41),
    );
  }

  // ---------------------------------------------------------------------------
  // 2. رسائل التحكم المباشر RemoteMessage (منفذ TLS 6466)
  // ---------------------------------------------------------------------------

  static Uint8List buildRemoteConfigureFrame() {
    final deviceInfo = BytesBuilder();
    _writeStringField(deviceInfo, 1, 'SmartRemote'); // model
    _writeStringField(deviceInfo, 2, 'Flutter'); // vendor
    _writeVarintField(deviceInfo, 3, 1);
    _writeStringField(deviceInfo, 4, '1');
    _writeStringField(deviceInfo, 5, 'com.smartremote.tv'); // package_name
    _writeStringField(deviceInfo, 6, '1.0.0'); // app_version

    final config = BytesBuilder();
    _writeVarintField(config, 1, 622); // active feature flags mask
    _writeBytesField(config, 2, deviceInfo.toBytes());

    final outer = BytesBuilder();
    _writeBytesField(outer, 1, config.toBytes()); // remote_configure = 1
    return wrapLengthPrefixedFrame(outer.toBytes());
  }

  static Uint8List buildRemoteSetActiveFrame({int active = 622}) {
    final setActive = BytesBuilder();
    _writeVarintField(setActive, 1, active);

    final outer = BytesBuilder();
    _writeBytesField(outer, 2, setActive.toBytes()); // remote_set_active = 2
    return wrapLengthPrefixedFrame(outer.toBytes());
  }

  static Uint8List buildRemotePingResponseFrame(int pingVal1) {
    final pong = BytesBuilder();
    _writeVarintField(pong, 1, pingVal1);

    final outer = BytesBuilder();
    _writeBytesField(outer, 9, pong.toBytes()); // remote_ping_response = 9
    return wrapLengthPrefixedFrame(outer.toBytes());
  }

  static Uint8List buildRemoteKeyInjectFrame(
    int androidKeyCode, {
    int direction = 3, // SHORT = 3, START_LONG = 1, END_LONG = 2
  }) {
    final inject = BytesBuilder();
    _writeVarintField(inject, 1, androidKeyCode);
    _writeVarintField(inject, 2, direction);

    final outer = BytesBuilder();
    _writeBytesField(outer, 10, inject.toBytes()); // remote_key_inject = 10
    return wrapLengthPrefixedFrame(outer.toBytes());
  }

  static Uint8List buildRemoteAppLinkLaunchFrame(String deepLinkUrl) {
    final launch = BytesBuilder();
    _writeStringField(launch, 1, deepLinkUrl);

    final outer = BytesBuilder();
    // remote_app_link_launch_request = 90
    _writeBytesField(outer, 90, launch.toBytes());
    return wrapLengthPrefixedFrame(outer.toBytes());
  }

  static ({
    bool hasConfigure,
    bool hasSetActive,
    bool hasError,
    int? pingRequestVal,
  }) parseRemoteMessage(Uint8List framePayload) {
    final fields = parseFields(framePayload);
    int? pingVal;
    if (fields.containsKey(8)) {
      final pingBytes = fields[8]!.first as Uint8List;
      final pingFields = parseFields(pingBytes);
      pingVal = (pingFields[1]?.first as int?) ?? 0;
    }
    return (
      hasConfigure: fields.containsKey(1),
      hasSetActive: fields.containsKey(2),
      hasError: fields.containsKey(3),
      pingRequestVal: pingVal,
    );
  }

  /// تحويل أزرار الريموت إلى أكواد Android KeyEvent الرسمية لشاشات توشيبا وهاير (Android TV)
  static int mapKeyToAndroidKeyCode(RemoteKey key) {
    switch (key) {
      case RemoteKey.power:
        return 26; // KEYCODE_POWER
      case RemoteKey.source:
        return 178; // KEYCODE_TV_INPUT
      case RemoteKey.menu:
        return 82; // KEYCODE_MENU
      case RemoteKey.info:
        return 165; // KEYCODE_INFO
      case RemoteKey.guide:
        return 172; // KEYCODE_GUIDE
      case RemoteKey.subtitle:
        return 175; // KEYCODE_CAPTIONS
      case RemoteKey.up:
        return 19; // KEYCODE_DPAD_UP
      case RemoteKey.down:
        return 20; // KEYCODE_DPAD_DOWN
      case RemoteKey.left:
        return 21; // KEYCODE_DPAD_LEFT
      case RemoteKey.right:
        return 22; // KEYCODE_DPAD_RIGHT
      case RemoteKey.ok:
        return 23; // KEYCODE_DPAD_CENTER
      case RemoteKey.back:
        return 4; // KEYCODE_BACK
      case RemoteKey.home:
        return 3; // KEYCODE_HOME
      case RemoteKey.exit:
        return 4; // KEYCODE_BACK
      case RemoteKey.volUp:
        return 24; // KEYCODE_VOLUME_UP
      case RemoteKey.volDown:
        return 25; // KEYCODE_VOLUME_DOWN
      case RemoteKey.mute:
        return 164; // KEYCODE_VOLUME_MUTE
      case RemoteKey.chUp:
        return 166; // KEYCODE_CHANNEL_UP
      case RemoteKey.chDown:
        return 167; // KEYCODE_CHANNEL_DOWN
      case RemoteKey.chList:
        return 172; // KEYCODE_GUIDE
      case RemoteKey.red:
        return 183; // KEYCODE_PROG_RED
      case RemoteKey.green:
        return 184; // KEYCODE_PROG_GREEN
      case RemoteKey.yellow:
        return 185; // KEYCODE_PROG_YELLOW
      case RemoteKey.blue:
        return 186; // KEYCODE_PROG_BLUE
      case RemoteKey.num0:
        return 7;
      case RemoteKey.num1:
        return 8;
      case RemoteKey.num2:
        return 9;
      case RemoteKey.num3:
        return 10;
      case RemoteKey.num4:
        return 11;
      case RemoteKey.num5:
        return 12;
      case RemoteKey.num6:
        return 13;
      case RemoteKey.num7:
        return 14;
      case RemoteKey.num8:
        return 15;
      case RemoteKey.num9:
        return 16;
      case RemoteKey.play:
        return 126; // KEYCODE_MEDIA_PLAY
      case RemoteKey.pause:
        return 127; // KEYCODE_MEDIA_PAUSE
      case RemoteKey.playPause:
        return 85; // KEYCODE_MEDIA_PLAY_PAUSE
      case RemoteKey.stop:
        return 86; // KEYCODE_MEDIA_STOP
      case RemoteKey.rewind:
        return 89; // KEYCODE_MEDIA_REWIND
      case RemoteKey.fastForward:
        return 90; // KEYCODE_MEDIA_FAST_FORWARD
    }
  }
}

/// مجمّع إطارات الـ TCP المقسمة حسب طول Varint في تدفق بيانات الشاشة
class AndroidTvFrameReader {
  final List<int> _buffer = [];

  List<Uint8List> addChunk(List<int> chunk) {
    _buffer.addAll(chunk);
    final frames = <Uint8List>[];

    while (_buffer.isNotEmpty) {
      final currentBytes = Uint8List.fromList(_buffer);
      final lenInfo = AndroidTvProto.tryDecodeVarint(currentBytes, 0);
      if (lenInfo == null) break;

      final totalFrameSize = lenInfo.bytesRead + lenInfo.value;
      if (_buffer.length < totalFrameSize) break;

      final framePayload = Uint8List.fromList(
        _buffer.sublist(lenInfo.bytesRead, totalFrameSize),
      );
      frames.add(framePayload);
      _buffer.removeRange(0, totalFrameSize);
    }

    return frames;
  }

  void clear() => _buffer.clear();
}
