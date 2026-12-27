import 'dart:io';
import 'dart:typed_data';

/// خدمة Wake-on-LAN (WoL) لتشغيل الشاشة عبر الواي فاي وهي في وضع الاستعداد (Standby)
class WolService {
  /// بناء حزمة الـ Magic Packet القياسية: 6 بايت (0xFF) متبوعة بعنوان الـ MAC مكرر 16 مرة (102 بايت)
  static Uint8List buildMagicPacket(String macAddress) {
    final cleaned = macAddress.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
    if (cleaned.length != 12) {
      throw FormatException('عنوان MAC غير صالح: $macAddress');
    }

    final macBytes = Uint8List(6);
    for (var i = 0; i < 6; i++) {
      macBytes[i] = int.parse(cleaned.substring(i * 2, i * 2 + 2), radix: 16);
    }

    final packet = Uint8List(6 + 16 * 6);
    for (var i = 0; i < 6; i++) {
      packet[i] = 0xFF;
    }
    for (var rep = 0; rep < 16; rep++) {
      packet.setRange(6 + rep * 6, 6 + (rep + 1) * 6, macBytes);
    }
    return packet;
  }

  /// إرسال حزمة التشغيل إلى عنوان البث العام وعنوان الشبكة الفرعية للشاشة على منافذ 9 و 7
  static Future<void> wakeUp({
    required String macAddress,
    String? targetIp,
  }) async {
    final packet = buildMagicPacket(macAddress);
    final targets = <InternetAddress>{
      InternetAddress('255.255.255.255'),
    };

    if (targetIp != null) {
      final parts = targetIp.split('.');
      if (parts.length == 4) {
        final subnetBroadcast = '${parts[0]}.${parts[1]}.${parts[2]}.255';
        final parsed = InternetAddress.tryParse(subnetBroadcast);
        if (parsed != null) targets.add(parsed);
      }
      final direct = InternetAddress.tryParse(targetIp);
      if (direct != null) targets.add(direct);
    }

    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket.broadcastEnabled = true;

      // نرسل الحزمة 3 مرات متتالية لضمان التقاط كارت الشبكة في الشاشة للإشارة
      for (var attempt = 0; attempt < 3; attempt++) {
        for (final address in targets) {
          socket.send(packet, address, 9);
          socket.send(packet, address, 7);
        }
        if (attempt < 2) {
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
      }
    } finally {
      socket?.close();
    }
  }
}
