import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:basic_utils/basic_utils.dart';
import 'package:crypto/crypto.dart';
import 'package:pointycastle/asymmetric/api.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// مدير شهادات mTLS وحساب التحدي المشفر (Polo SHA-256 Challenge) لبروتوكول Android TV Remote v2
class AndroidTvCertManager {
  static const String _prefCertPem = 'atv_client_cert_pem_v1';
  static const String _prefKeyPem = 'atv_client_key_pem_v1';

  String? _certPem;
  String? _privateKeyPem;
  Uint8List? _clientCertDer;

  /// تحميل أو توليد شهادة RSA-2048 ذاتية التوقيع تُحفظ بشكل دائم على الهاتف كهوية للريموت
  Future<void> ensureInitialized() async {
    if (_certPem != null && _privateKeyPem != null && _clientCertDer != null) {
      return;
    }

    final prefs = await SharedPreferences.getInstance();
    var savedCert = prefs.getString(_prefCertPem);
    var savedKey = prefs.getString(_prefKeyPem);

    if (savedCert == null || savedKey == null) {
      final pair = CryptoUtils.generateRSAKeyPair(keySize: 2048);
      final pubKey = pair.publicKey as RSAPublicKey;
      final privKey = pair.privateKey as RSAPrivateKey;

      final dn = {
        'CN': 'atvremote',
        'O': 'Android',
        'OU': 'Remote',
        'C': 'EG',
      };
      final csr = X509Utils.generateRsaCsrPem(dn, privKey, pubKey);
      savedCert = X509Utils.generateSelfSignedCertificate(
        privKey,
        csr,
        3650, // صالحة لمدة 10 سنوات
      );
      savedKey = CryptoUtils.encodeRSAPrivateKeyToPem(privKey);

      await prefs.setString(_prefCertPem, savedCert);
      await prefs.setString(_prefKeyPem, savedKey);
    }

    _certPem = savedCert;
    _privateKeyPem = savedKey;
    _clientCertDer = pemToDer(savedCert);
  }

  Uint8List get clientCertDer {
    if (_clientCertDer == null) {
      throw StateError('لم يتم تهيئة AndroidTvCertManager بعد.');
    }
    return _clientCertDer!;
  }

  SecurityContext createSecurityContext() {
    if (_certPem == null || _privateKeyPem == null) {
      throw StateError('لم يتم تهيئة AndroidTvCertManager بعد.');
    }
    final ctx = SecurityContext(withTrustedRoots: false);
    ctx.useCertificateChainBytes(utf8.encode(_certPem!));
    ctx.usePrivateKeyBytes(utf8.encode(_privateKeyPem!));
    return ctx;
  }

  /// تحويل شهادة PEM إلى مصفوفة بايتات DER
  static Uint8List pemToDer(String pem) {
    final cleaned = pem
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty && !line.startsWith('-----'))
        .join();
    return base64Decode(cleaned);
  }

  /// حساب السر المشفر (32 بايت SHA-256) لإثبات كود الـ PIN المكون من 6 حروف/أرقام سداسية عشرية (Hex)
  /// المعادلة القياسية في Android TV Remote v2:
  /// SHA256(clientModulus || clientExponent || serverModulus || serverExponent || hexDecode(pin[2..6]))
  /// مع التحقق المحلي الفوري من أن أول بايت في الهاش يطابق أول حرفين في الـ PIN (pin[0..2])
  static Uint8List computePairingSecret({
    required Uint8List clientCertDer,
    required Uint8List serverCertDer,
    required String sixCharHexPin,
  }) {
    final cleanPin = sixCharHexPin.trim().toUpperCase();
    if (!RegExp(r'^[0-9A-F]{6}$').hasMatch(cleanPin)) {
      throw const FormatException(
        'كود الاقتران يجب أن يتكون من 6 حروف أو أرقام (0-9 و A-F).',
      );
    }

    final clientKey = extractRsaKeyComponentsFromCertDer(clientCertDer);
    final serverKey = extractRsaKeyComponentsFromCertDer(serverCertDer);

    final expectedFirstByte = int.parse(cleanPin.substring(0, 2), radix: 16);
    final nonceBytes = Uint8List.fromList([
      int.parse(cleanPin.substring(2, 4), radix: 16),
      int.parse(cleanPin.substring(4, 6), radix: 16),
    ]);

    final payload = BytesBuilder()
      ..add(clientKey.modulusBytes)
      ..add(clientKey.exponentBytes)
      ..add(serverKey.modulusBytes)
      ..add(serverKey.exponentBytes)
      ..add(nonceBytes);

    final digestBytes =
        Uint8List.fromList(sha256.convert(payload.toBytes()).bytes);

    if (digestBytes[0] != expectedFirstByte) {
      throw const FormatException(
        'كود الـ PIN غير صحيح! تأكد من كتابة الـ 6 حروف/أرقام كما تظهر على الشاشة حالياً.',
      );
    }

    return digestBytes;
  }

  /// استخراج معاملات مفتاح RSA العام (Modulus & Exponent بدون أصفار بادئة) مباشرة من شهادة X.509 DER
  static ({Uint8List modulusBytes, Uint8List exponentBytes})
      extractRsaKeyComponentsFromCertDer(Uint8List certDer) {
    // OID rsaEncryption (1.2.840.113549.1.1.1) في ترميز ASN.1 DER
    const rsaOid = <int>[
      0x06,
      0x09,
      0x2A,
      0x86,
      0x48,
      0x86,
      0xF7,
      0x0D,
      0x01,
      0x01,
      0x01,
    ];

    int oidIndex = -1;
    for (var i = 0; i <= certDer.length - rsaOid.length; i++) {
      var match = true;
      for (var j = 0; j < rsaOid.length; j++) {
        if (certDer[i + j] != rsaOid[j]) {
          match = false;
          break;
        }
      }
      if (match) {
        // نبحث عن أول ظهور داخل SubjectPublicKeyInfo (وليس توقيع الشهادة في آخر الملف)
        oidIndex = i;
        // في شهادات التوقيع الذاتي قد يظهر OID التوقيع أولاً كـ sha256WithRSAEncryption (ينتهي بـ 0x0B وليس 0x01)
        // لذلك 1.2.840.113549.1.1.1 هو حصرياً مفتاح SubjectPublicKeyInfo!
        break;
      }
    }

    if (oidIndex == -1) {
      throw const FormatException('لم يتم العثور على مفتاح RSA داخل شهادة الشاشة.');
    }

    var cursor = oidIndex + rsaOid.length;
    // تخطي معاملات الخوارزمية الاختيارية مثل NULL (0x05 0x00) للوصول لـ BIT STRING (0x03)
    if (cursor < certDer.length && certDer[cursor] == 0x05) {
      final nullLen = _readAsn1Length(certDer, cursor + 1);
      cursor = nullLen.nextOffset + nullLen.length;
    }

    if (cursor >= certDer.length || certDer[cursor] != 0x03) {
      throw const FormatException('بنية BIT STRING غير صالحة في شهادة X.509.');
    }
    final bitStringLen = _readAsn1Length(certDer, cursor + 1);
    cursor = bitStringLen.nextOffset;
    // أول بايت داخل BIT STRING هو عدد البتات غير المستخدمة (0x00)
    cursor += 1;

    // الآن نقرأ SEQUENCE (0x30) الخاصة بـ RSAPublicKey ::= SEQUENCE { modulus INTEGER, publicExponent INTEGER }
    if (cursor >= certDer.length || certDer[cursor] != 0x30) {
      throw const FormatException('بنية RSAPublicKey SEQUENCE غير صالحة.');
    }
    final seqLen = _readAsn1Length(certDer, cursor + 1);
    cursor = seqLen.nextOffset;

    // 1. قراءة الـ Modulus (INTEGER 0x02)
    final modResult = _readUnsignedAsn1Integer(certDer, cursor);
    cursor = modResult.nextOffset;

    // 2. قراءة الـ Public Exponent (INTEGER 0x02)
    final expResult = _readUnsignedAsn1Integer(certDer, cursor);

    return (
      modulusBytes: modResult.unsignedBytes,
      exponentBytes: expResult.unsignedBytes,
    );
  }

  static ({Uint8List unsignedBytes, int nextOffset}) _readUnsignedAsn1Integer(
    Uint8List data,
    int offset,
  ) {
    if (offset >= data.length || data[offset] != 0x02) {
      throw const FormatException('متوقع ASN.1 INTEGER (0x02).');
    }
    final lenInfo = _readAsn1Length(data, offset + 1);
    var start = lenInfo.nextOffset;
    final end = start + lenInfo.length;

    // إزالة البايت الصفري البادئ (0x00) الذي يضيفه ASN.1 لتمثيل الأعداد الموجبة
    while (start < end - 1 && data[start] == 0x00) {
      start++;
    }

    return (
      unsignedBytes: Uint8List.sublistView(data, start, end),
      nextOffset: end,
    );
  }

  static ({int length, int nextOffset}) _readAsn1Length(
    Uint8List data,
    int offset,
  ) {
    final first = data[offset];
    if ((first & 0x80) == 0) {
      return (length: first, nextOffset: offset + 1);
    }
    final numBytes = first & 0x7F;
    var length = 0;
    for (var i = 0; i < numBytes; i++) {
      length = (length << 8) | data[offset + 1 + i];
    }
    return (length: length, nextOffset: offset + 1 + numBytes);
  }
}
