'use strict';

const fs = require('fs');
const path = require('path');
const tls = require('tls');
const crypto = require('crypto');
const { EventEmitter } = require('events');
const { wakeUp } = require('../wol');

const REMOTE_PORT = 6466;
const PAIRING_PORT = 6467;

const ANDROID_KEY_CODES = {
  power: 26,
  source: 178,
  menu: 82,
  info: 165,
  guide: 172,
  subtitle: 175,
  up: 19,
  down: 20,
  left: 21,
  right: 22,
  ok: 23,
  back: 4,
  home: 3,
  exit: 4,
  volUp: 24,
  volDown: 25,
  mute: 164,
  chUp: 166,
  chDown: 167,
  chList: 172,
  red: 183,
  green: 184,
  yellow: 185,
  blue: 186,
  num0: 7,
  num1: 8,
  num2: 9,
  num3: 10,
  num4: 11,
  num5: 12,
  num6: 13,
  num7: 14,
  num8: 15,
  num9: 16,
  play: 126,
  pause: 127,
  playPause: 85,
  stop: 86,
  rewind: 89,
  fastForward: 90,
};

const ANDROID_APP_LINKS = {
  youtube: 'https://www.youtube.com',
  netflix: 'https://www.netflix.com/title',
  shahid: 'https://shahid.mbc.net',
  watchit: 'https://www.watchit.com',
  osnplus: 'https://osnplus.com',
  yangoplay: 'https://play.yango.com',
  primeVideo: 'https://app.primevideo.com',
  browser: 'https://www.google.com',
};

// ---------------------------------------------------------------------------
// 1. توليد وحفظ شهادة X.509 RSA-2048 ذاتية التوقيع بـ Node.js النقي
// ---------------------------------------------------------------------------
function derLen(len) {
  if (len < 128) return Buffer.from([len]);
  const bytes = [];
  let n = len;
  while (n > 0) {
    bytes.unshift(n & 0xff);
    n >>= 8;
  }
  return Buffer.from([0x80 | bytes.length, ...bytes]);
}
const derTag = (tag, content) => Buffer.concat([Buffer.from([tag]), derLen(content.length), content]);
const derSeq = (...items) => derTag(0x30, Buffer.concat(items));
const derSet = (...items) => derTag(0x31, Buffer.concat(items));
const derOid = (bytes) => derTag(0x06, Buffer.from(bytes));
const derUtf8 = (str) => derTag(0x0c, Buffer.from(str, 'utf8'));
const derUtcTime = (str) => derTag(0x17, Buffer.from(str, 'ascii'));
const derInt = (buf) => {
  let b = Buffer.isBuffer(buf) ? buf : Buffer.from([buf]);
  if (b[0] & 0x80) b = Buffer.concat([Buffer.from([0x00]), b]);
  return derTag(0x02, b);
};
const derBitStr = (buf) => derTag(0x03, Buffer.concat([Buffer.from([0x00]), buf]));

function generateSelfSignedCert() {
  const { publicKey, privateKey } = crypto.generateKeyPairSync('rsa', {
    modulusLength: 2048,
  });
  const spki = publicKey.export({ type: 'spki', format: 'der' });
  const algId = derSeq(
    derOid([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b]),
    Buffer.from([0x05, 0x00])
  );
  const subject = derSeq(derSet(derSeq(derOid([0x55, 0x04, 0x03]), derUtf8('atvremote'))));
  const validity = derSeq(derUtcTime('240101000000Z'), derUtcTime('361231235959Z'));
  const version = derTag(0xa0, derInt(2));
  let serialBytes = crypto.randomBytes(8);
  serialBytes[0] &= 0x7f;
  if (serialBytes[0] === 0) serialBytes[0] = 1;
  const serial = derInt(serialBytes);

  const tbs = derSeq(version, serial, algId, subject, validity, subject, spki);
  const sig = crypto.sign('sha256', tbs, privateKey);
  const certDer = derSeq(tbs, algId, derBitStr(sig));
  const certPem =
    '-----BEGIN CERTIFICATE-----\n' +
    certDer.toString('base64').match(/.{1,64}/g).join('\n') +
    '\n-----END CERTIFICATE-----\n';
  const keyPem = privateKey.export({ type: 'pkcs8', format: 'pem' });

  return { certPem, keyPem, certDer };
}

function loadOrCreateClientCert(dataDir) {
  const file = path.join(dataDir, 'atv_client_cert.json');
  if (fs.existsSync(file)) {
    try {
      const saved = JSON.parse(fs.readFileSync(file, 'utf8'));
      const x509 = new crypto.X509Certificate(saved.certPem);
      return { certPem: saved.certPem, keyPem: saved.keyPem, certDer: x509.raw };
    } catch (_) {}
  }
  fs.mkdirSync(dataDir, { recursive: true });
  const generated = generateSelfSignedCert();
  fs.writeFileSync(
    file,
    JSON.stringify({ certPem: generated.certPem, keyPem: generated.keyPem }, null, 2),
    'utf8'
  );
  return generated;
}

/**
 * حساب هاش التحقق SHA-256 لكود الـ PIN السداسي العشري (Polo Challenge)
 */
function computePairingSecret(clientCertDer, serverCertDer, sixCharHexPin) {
  const cleanPin = String(sixCharHexPin || '').trim().toUpperCase();
  if (!/^[0-9A-F]{6}$/.test(cleanPin)) {
    throw new Error('كود الاقتران يجب أن يتكون من 6 حروف أو أرقام (0-9 و A-F).');
  }

  const clientJwk = new crypto.X509Certificate(clientCertDer).publicKey.export({ format: 'jwk' });
  const serverJwk = new crypto.X509Certificate(serverCertDer).publicKey.export({ format: 'jwk' });

  const clientMod = Buffer.from(clientJwk.n, 'base64url');
  const clientExp = Buffer.from(clientJwk.e, 'base64url');
  const serverMod = Buffer.from(serverJwk.n, 'base64url');
  const serverExp = Buffer.from(serverJwk.e, 'base64url');

  const expectedFirstByte = parseInt(cleanPin.slice(0, 2), 16);
  const nonce = Buffer.from(cleanPin.slice(2, 6), 'hex');

  const digest = crypto
    .createHash('sha256')
    .update(clientMod)
    .update(clientExp)
    .update(serverMod)
    .update(serverExp)
    .update(nonce)
    .digest();

  if (digest[0] !== expectedFirstByte) {
    throw new Error('كود الـ PIN غير صحيح! تأكد من كتابة الـ 6 حروف/أرقام الظاهرة على الشاشة حالياً.');
  }
  return digest;
}

// ---------------------------------------------------------------------------
// 2. أدوات ترميز وفك ترميز Protobuf لبروتوكول Android TV Remote v2
// ---------------------------------------------------------------------------
function encodeVarint(val) {
  const out = [];
  let v = val >>> 0;
  while (v >= 0x80) {
    out.push((v & 0x7f) | 0x80);
    v >>>= 7;
  }
  out.push(v & 0x7f);
  return Buffer.from(out);
}

function tryDecodeVarint(buf, offset = 0) {
  let res = 0;
  let shift = 0;
  for (let i = offset; i < buf.length; i++) {
    const b = buf[i];
    res |= (b & 0x7f) << shift;
    if ((b & 0x80) === 0) return { value: res >>> 0, bytesRead: i - offset + 1 };
    shift += 7;
    if (shift > 35) throw new Error('Varint overflow');
  }
  return null;
}

const pbVarint = (field, val) => Buffer.concat([encodeVarint((field << 3) | 0), encodeVarint(val)]);
const pbBytes = (field, buf) =>
  Buffer.concat([encodeVarint((field << 3) | 2), encodeVarint(buf.length), buf]);
const pbStr = (field, str) => pbBytes(field, Buffer.from(str, 'utf8'));
const wrapFrame = (msg) => Buffer.concat([encodeVarint(msg.length), msg]);

function parsePbFields(buf) {
  const fields = new Map();
  let idx = 0;
  while (idx < buf.length) {
    const tag = tryDecodeVarint(buf, idx);
    if (!tag) break;
    idx += tag.bytesRead;
    const fieldNum = tag.value >>> 3;
    const wire = tag.value & 0x07;
    if (wire === 0) {
      const val = tryDecodeVarint(buf, idx);
      if (!val) break;
      idx += val.bytesRead;
      if (!fields.has(fieldNum)) fields.set(fieldNum, []);
      fields.get(fieldNum).push(val.value);
    } else if (wire === 2) {
      const len = tryDecodeVarint(buf, idx);
      if (!len) break;
      idx += len.bytesRead;
      const sub = buf.subarray(idx, idx + len.value);
      idx += len.value;
      if (!fields.has(fieldNum)) fields.set(fieldNum, []);
      fields.get(fieldNum).push(sub);
    } else if (wire === 5) idx += 4;
    else if (wire === 1) idx += 8;
    else break;
  }
  return fields;
}

class FrameReader {
  constructor() {
    this.buf = Buffer.alloc(0);
  }
  push(chunk) {
    this.buf = Buffer.concat([this.buf, chunk]);
    const frames = [];
    while (this.buf.length > 0) {
      const lenInfo = tryDecodeVarint(this.buf, 0);
      if (!lenInfo) break;
      const total = lenInfo.bytesRead + lenInfo.value;
      if (this.buf.length < total) break;
      frames.push(this.buf.subarray(lenInfo.bytesRead, total));
      this.buf = this.buf.subarray(total);
    }
    return frames;
  }
  clear() {
    this.buf = Buffer.alloc(0);
  }
}

// رسائل الاقتران والريموت
const buildPairingRequest = () =>
  wrapFrame(
    Buffer.concat([
      pbVarint(1, 2),
      pbVarint(2, 200),
      pbBytes(10, Buffer.concat([pbStr(1, 'atvremote'), pbStr(2, 'Smart TV Remote')])),
    ])
  );

const buildPairingOption = () => {
  const enc = Buffer.concat([pbVarint(1, 3), pbVarint(2, 6)]);
  const opt = Buffer.concat([pbBytes(1, enc), pbVarint(3, 1)]);
  return wrapFrame(Buffer.concat([pbVarint(1, 2), pbVarint(2, 200), pbBytes(20, opt)]));
};

const buildPairingConfig = () => {
  const enc = Buffer.concat([pbVarint(1, 3), pbVarint(2, 6)]);
  const cfg = Buffer.concat([pbBytes(1, enc), pbVarint(2, 1)]);
  return wrapFrame(Buffer.concat([pbVarint(1, 2), pbVarint(2, 200), pbBytes(30, cfg)]));
};

const buildPairingSecret = (secretBuf) =>
  wrapFrame(Buffer.concat([pbVarint(1, 2), pbVarint(2, 200), pbBytes(40, pbBytes(1, secretBuf))]));

const buildRemoteConfigure = () => {
  const devInfo = Buffer.concat([
    pbStr(1, 'SmartRemote'),
    pbStr(2, 'NodePWA'),
    pbVarint(3, 1),
    pbStr(4, '1'),
    pbStr(5, 'com.smartremote.tv'),
    pbStr(6, '1.0.0'),
  ]);
  const cfg = Buffer.concat([pbVarint(1, 622), pbBytes(2, devInfo)]);
  return wrapFrame(pbBytes(1, cfg));
};

const buildRemoteSetActive = () => wrapFrame(pbBytes(2, pbVarint(1, 622)));
const buildRemotePong = (val1) => wrapFrame(pbBytes(9, pbVarint(1, val1)));
const buildRemoteKeyInject = (keyCode, dir = 3) =>
  wrapFrame(pbBytes(10, Buffer.concat([pbVarint(1, keyCode), pbVarint(2, dir)])));
const buildRemoteAppLink = (url) => wrapFrame(pbBytes(90, pbStr(1, url)));

// ---------------------------------------------------------------------------
// 3. مشغل Android TV الرئيسي لشاشات توشيبا وهاير
// ---------------------------------------------------------------------------
class AndroidTvDriver extends EventEmitter {
  constructor(device, dataDir) {
    super();
    this.device = { ...device };
    this.cert = loadOrCreateClientCert(dataDir);
    this.state = 'disconnected';
    this.lastError = null;

    this.remoteSocket = null;
    this.remoteReader = new FrameReader();
    this.handshakeOk = false;

    this.pairingSocket = null;
    this.pairingReader = new FrameReader();
    this.serverCertDer = null;
    this.secretAckCallback = null;
  }

  _setState(state, error = null) {
    this.state = state;
    this.lastError = error;
    this.emit('state', { state, error });
  }

  async connect() {
    this.disconnect();
    this._setState('connecting');

    if (!this.device.isPaired) {
      this._startPairing();
    } else {
      this._connectRemoteControl();
    }
  }

  _connectRemoteControl() {
    this.remoteReader.clear();
    this.handshakeOk = false;

    const sock = tls.connect({
      host: this.device.ip,
      port: REMOTE_PORT,
      cert: this.cert.certPem,
      key: this.cert.keyPem,
      rejectUnauthorized: false,
    });

    sock.setTimeout(6000, () => {
      if (!this.handshakeOk) {
        sock.destroy();
        this._setState(
          'error',
          `انتهت مهلة الاتصال بشاشة Android TV (${this.device.ip}:6466). تأكد أن الشاشة مفتوحة.`
        );
      }
    });

    this.remoteSocket = sock;

    sock.on('data', (chunk) => {
      for (const frame of this.remoteReader.push(chunk)) {
        this._onRemoteFrame(frame);
      }
    });

    sock.on('close', () => {
      if (!this.handshakeOk && this.state === 'connecting') {
        this.device.isPaired = false;
        this.emit('deviceUpdated', this.device);
        this._startPairing();
      } else if (this.state === 'connected') {
        this._setState('disconnected');
      }
    });

    sock.on('error', () => {
      if (!this.handshakeOk) {
        this._setState(
          'error',
          `تعذر الاتصال بخدمة Android TV على (${this.device.ip}). إذا كانت شاشتك توشيبا بنظام VIDAA غير النظام من الإعدادات.`
        );
      }
    });
  }

  _onRemoteFrame(frame) {
    const fields = parsePbFields(frame);

    if (fields.has(3) && !this.handshakeOk) {
      this.device.isPaired = false;
      this.emit('deviceUpdated', this.device);
      this._startPairing();
      return;
    }

    if (fields.has(1)) {
      this.remoteSocket?.write(buildRemoteConfigure());
      this.handshakeOk = true;
      this.remoteSocket?.setTimeout(0);
      this._setState('connected');
    }

    if (fields.has(2)) {
      this.remoteSocket?.write(buildRemoteSetActive());
      if (!this.handshakeOk) {
        this.handshakeOk = true;
        this.remoteSocket?.setTimeout(0);
        this._setState('connected');
      }
    }

    if (fields.has(8)) {
      const pingFields = parsePbFields(fields.get(8)[0]);
      const val1 = pingFields.get(1)?.[0] || 0;
      this.remoteSocket?.write(buildRemotePong(val1));
    }
  }

  _startPairing() {
    this._closePairing();
    this.pairingReader.clear();
    this._setState('connecting');

    const sock = tls.connect(
      {
        host: this.device.ip,
        port: PAIRING_PORT,
        cert: this.cert.certPem,
        key: this.cert.keyPem,
        rejectUnauthorized: false,
      },
      () => {
        const peer = sock.getPeerCertificate(true);
        if (!peer || !peer.raw) {
          this._setState('error', 'لم تُرسل الشاشة شهادة الاقتران.');
          return;
        }
        this.serverCertDer = peer.raw;
        sock.setTimeout(0);
        sock.write(buildPairingRequest());
      }
    );

    sock.setTimeout(6000, () => {
      sock.destroy();
      this._setState(
        'error',
        `تعذر فتح منفذ الاقتران (6467) على (${this.device.ip}). تأكد أن الشاشة مفتوحة وتعمل بنظام Android TV / Google TV.`
      );
    });

    this.pairingSocket = sock;

    sock.on('data', (chunk) => {
      for (const frame of this.pairingReader.push(chunk)) {
        const fields = parsePbFields(frame);
        const status = fields.get(2)?.[0] || 0;
        if (status !== 200) {
          if (this.secretAckCallback) this.secretAckCallback(false);
          this._setState('error', `رفضت الشاشة طلب الاقتران (كود: ${status}). أعد المحاولة.`);
          return;
        }
        if (fields.has(11)) sock.write(buildPairingOption());
        else if (fields.has(20)) sock.write(buildPairingConfig());
        else if (fields.has(31)) this._setState('awaitingPin');
        else if (fields.has(41) && this.secretAckCallback) this.secretAckCallback(true);
      }
    });

    sock.on('error', () => {
      if (this.state !== 'error') {
        this._setState('error', 'انقطع اتصال الاقتران مع شاشة Android TV.');
      }
    });
  }

  async submitPairingPin(pin) {
    if (!this.pairingSocket || !this.serverCertDer) {
      this._startPairing();
      return;
    }

    let secret;
    try {
      secret = computePairingSecret(this.cert.certDer, this.serverCertDer, pin);
    } catch (err) {
      this._setState('awaitingPin', err.message);
      return;
    }

    const accepted = await new Promise((resolve) => {
      const timer = setTimeout(() => resolve(false), 6000);
      this.secretAckCallback = (ok) => {
        clearTimeout(timer);
        this.secretAckCallback = null;
        resolve(ok);
      };
      this.pairingSocket.write(buildPairingSecret(secret));
    });

    if (accepted) {
      this._closePairing();
      this.device.isPaired = true;
      this.emit('deviceUpdated', this.device);
      setTimeout(() => this._connectRemoteControl(), 350);
    } else {
      this._setState('error', 'لم تقبل الشاشة الكود. أعد الاتصال وأدخل الكود الجديد.');
    }
  }

  async requestNewPin() {
    this.device.isPaired = false;
    this.emit('deviceUpdated', this.device);
    await this._startPairing();
  }

  async changeSource(sourceKey) {
    const map = { tv: 170, hdmi1: 243, hdmi2: 244, hdmi3: 245, av: 247 };
    const code = map[sourceKey];
    if (!code) return this.sendKey('source');
    if (!this.remoteSocket || this.state !== 'connected') {
      await this.connect();
      if (this.state !== 'connected') return;
    }
    this.remoteSocket.write(buildRemoteKeyInject(code));
  }

  async sendKey(key) {
    if (key === 'power' && this.state !== 'connected' && this.device.macAddress) {
      await wakeUp(this.device.macAddress, this.device.ip);
      return;
    }
    if (!this.remoteSocket || this.state !== 'connected') {
      await this.connect();
      if (this.state !== 'connected') return;
    }
    const code = ANDROID_KEY_CODES[key] || 23;
    this.remoteSocket.write(buildRemoteKeyInject(code));
  }

  async sendText(text) {
    if (!this.remoteSocket || this.state !== 'connected') return;
    for (const ch of String(text).toLowerCase()) {
      const c = ch.charCodeAt(0);
      let keyCode = null;
      if (c >= 0x30 && c <= 0x39) keyCode = 7 + (c - 0x30);
      else if (c >= 0x61 && c <= 0x7a) keyCode = 29 + (c - 0x61);
      else if (c === 0x20) keyCode = 62;
      else if (c === 0x2e) keyCode = 56;
      if (keyCode !== null) {
        this.remoteSocket.write(buildRemoteKeyInject(keyCode));
        await new Promise((r) => setTimeout(r, 35));
      }
    }
  }

  async launchApp(appKey) {
    const link = ANDROID_APP_LINKS[appKey];
    if (!link) return;
    if (!this.remoteSocket || this.state !== 'connected') return;
    this.remoteSocket.write(buildRemoteAppLink(link));
  }

  _closePairing() {
    if (this.pairingSocket) {
      try { this.pairingSocket.destroy(); } catch (_) {}
      this.pairingSocket = null;
    }
  }

  disconnect() {
    this._closePairing();
    if (this.remoteSocket) {
      try { this.remoteSocket.destroy(); } catch (_) {}
      this.remoteSocket = null;
    }
    if (this.state !== 'disconnected') this._setState('disconnected');
  }
}

module.exports = {
  AndroidTvDriver,
  generateSelfSignedCert,
  computePairingSecret,
  encodeVarint,
  tryDecodeVarint,
  FrameReader,
};
