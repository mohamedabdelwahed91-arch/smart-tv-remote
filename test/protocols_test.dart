import 'dart:typed_data';

import 'package:basic_utils/basic_utils.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/asymmetric/api.dart';

import 'package:smart_tv_remote/models/remote_command.dart';
import 'package:smart_tv_remote/models/tv_brand.dart';
import 'package:smart_tv_remote/models/tv_device.dart';
import 'package:smart_tv_remote/protocols/android_tv_cert_manager.dart';
import 'package:smart_tv_remote/protocols/android_tv_proto.dart';
import 'package:smart_tv_remote/protocols/samsung_legacy_driver.dart';
import 'package:smart_tv_remote/protocols/samsung_tizen_driver.dart';
import 'package:smart_tv_remote/protocols/vidaa_mqtt_driver.dart';
import 'package:smart_tv_remote/services/wol_service.dart';

void main() {
  group('Wake-on-LAN Magic Packet Tests', () {
    test('builds valid 102-byte magic packet from MAC address', () {
      final packet = WolService.buildMagicPacket('AA:BB:CC:11:22:33');
      expect(packet.length, 102);

      // أول 6 بايت يجب أن تكون 0xFF
      for (var i = 0; i < 6; i++) {
        expect(packet[i], 0xFF);
      }

      // عنوان الـ MAC مكرر 16 مرة
      final expectedMac = [0xAA, 0xBB, 0xCC, 0x11, 0x22, 0x33];
      for (var rep = 0; rep < 16; rep++) {
        expect(
          packet.sublist(6 + rep * 6, 6 + (rep + 1) * 6),
          expectedMac,
        );
      }
    });

    test('throws FormatException on invalid MAC', () {
      expect(
        () => WolService.buildMagicPacket('INVALID-MAC'),
        throwsFormatException,
      );
    });
  });

  group('Brand & Device Model Tests', () {
    test('detects Samsung, Toshiba, and Haier from discovery text', () {
      expect(TvBrand.detectFromText('[TV] Samsung 7 Series'), TvBrand.samsung);
      expect(TvBrand.detectFromText('Toshiba 55U7950 Android'), TvBrand.toshiba);
      expect(TvBrand.detectFromText('VIDAA Hisense TV'), TvBrand.toshiba);
      expect(TvBrand.detectFromText('Haier Smart TV H55K66'), TvBrand.haier);
    });

    test('serializes and deserializes TvDevice cleanly', () {
      final device = TvDevice.create(
        name: 'شاشة الصالة',
        ip: '192.168.1.45',
        brand: TvBrand.samsung,
        protocol: TvProtocol.samsungTizen,
        macAddress: '10:20:30:40:50:60',
        pairingToken: '98765432',
        isPaired: true,
      );

      final restored = TvDevice.fromJson(device.toJson());
      expect(restored.id, device.id);
      expect(restored.name, 'شاشة الصالة');
      expect(restored.ip, '192.168.1.45');
      expect(restored.brand, TvBrand.samsung);
      expect(restored.protocol, TvProtocol.samsungTizen);
      expect(restored.pairingToken, '98765432');
      expect(restored.isPaired, isTrue);
    });
  });

  group('Samsung Tizen & Legacy Protocol Tests', () {
    test('maps Samsung Tizen payload properly', () {
      final code = SamsungTizenDriver.mapKeyToSamsungCode(RemoteKey.volUp);
      expect(code, 'KEY_VOLUP');

      final payload = SamsungTizenDriver.buildKeyPayload(code);
      expect(payload['method'], 'ms.remote.control');
      expect((payload['params'] as Map)['DataOfCmd'], 'KEY_VOLUP');
    });

    test('builds non-empty binary packets for Samsung Legacy port 55000', () {
      final auth = SamsungLegacyDriver.buildAuthPacket(localIp: '192.168.1.10');
      final key = SamsungLegacyDriver.buildKeyPacket('KEY_MUTE');
      expect(auth.first, 0x00);
      expect(auth.length, greaterThan(30));
      expect(key.first, 0x00);
      expect(key.length, greaterThan(20));
    });
  });

  group('Android TV Remote v2 Protobuf & Crypto Tests (Toshiba & Haier)', () {
    test('encodes and decodes Protobuf varints and chunked frames', () {
      final encoded = AndroidTvProto.encodeVarint(622);
      final decoded = AndroidTvProto.tryDecodeVarint(encoded);
      expect(decoded, isNotNull);
      expect(decoded!.value, 622);

      final pingFrame = AndroidTvProto.buildRemotePingResponseFrame(42);
      final reader = AndroidTvFrameReader();
      // تقسيم الإطار على جزأين لمحاكاة تجزئة حزم TCP
      expect(reader.addChunk(pingFrame.sublist(0, 2)), isEmpty);
      final frames = reader.addChunk(pingFrame.sublist(2));
      expect(frames.length, 1);
    });

    test('extracts RSA modulus/exponent from X.509 DER and verifies Polo PIN hash', () {
      final clientPair = CryptoUtils.generateRSAKeyPair(keySize: 2048);
      final clientPub = clientPair.publicKey as RSAPublicKey;
      final clientPriv = clientPair.privateKey as RSAPrivateKey;
      final clientCsr = X509Utils.generateRsaCsrPem(
        {'CN': 'client'},
        clientPriv,
        clientPub,
      );
      final clientPem =
          X509Utils.generateSelfSignedCertificate(clientPriv, clientCsr, 365);
      final clientDer = AndroidTvCertManager.pemToDer(clientPem);

      final serverPair = CryptoUtils.generateRSAKeyPair(keySize: 2048);
      final serverPub = serverPair.publicKey as RSAPublicKey;
      final serverPriv = serverPair.privateKey as RSAPrivateKey;
      final serverCsr = X509Utils.generateRsaCsrPem(
        {'CN': 'tv_server'},
        serverPriv,
        serverPub,
      );
      final serverPem =
          X509Utils.generateSelfSignedCertificate(serverPriv, serverCsr, 365);
      final serverDer = AndroidTvCertManager.pemToDer(serverPem);

      final clientExtracted =
          AndroidTvCertManager.extractRsaKeyComponentsFromCertDer(clientDer);
      final serverExtracted =
          AndroidTvCertManager.extractRsaKeyComponentsFromCertDer(serverDer);

      expect(clientExtracted.modulusBytes.length, 256); // 2048-bit RSA = 256 bytes
      expect(serverExtracted.modulusBytes.length, 256);

      // محاكاة توليد الشاشة لكود PIN سداسي عشري بعشوائية Nonce = 0xB4C9
      final nonce = Uint8List.fromList([0xB4, 0xC9]);
      final expectedHash = sha256.convert([
        ...clientExtracted.modulusBytes,
        ...clientExtracted.exponentBytes,
        ...serverExtracted.modulusBytes,
        ...serverExtracted.exponentBytes,
        ...nonce,
      ]).bytes;
      final firstHex = expectedHash[0].toRadixString(16).padLeft(2, '0').toUpperCase();
      final validPin = '${firstHex}B4C9';

      final secret = AndroidTvCertManager.computePairingSecret(
        clientCertDer: clientDer,
        serverCertDer: serverDer,
        sixCharHexPin: validPin,
      );
      expect(secret, Uint8List.fromList(expectedHash));
    });
  });

  group('Toshiba VIDAA MQTT Mapping Tests', () {
    test('maps standard keys to VIDAA keycodes', () {
      expect(VidaaMqttDriver.mapKeyToVidaaCode(RemoteKey.volUp), 'KEY_VOLUMEUP');
      expect(VidaaMqttDriver.mapKeyToVidaaCode(RemoteKey.back), 'KEY_RETURNS');
      expect(VidaaMqttDriver.mapKeyToVidaaCode(RemoteKey.ok), 'KEY_OK');
    });
  });
}
