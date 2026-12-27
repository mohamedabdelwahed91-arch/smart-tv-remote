'use strict';

const assert = require('assert');
const http = require('http');
const crypto = require('crypto');

const { buildMagicPacket } = require('./wol');
const {
  generateSelfSignedCert,
  computePairingSecret,
  encodeVarint,
  tryDecodeVarint,
  FrameReader,
} = require('./drivers/android_tv');
const { buildAuthPacket, buildKeyPacket } = require('./drivers/samsung_legacy');
const { SamsungTizenDriver } = require('./drivers/samsung_tizen');
const { generateQrSvg } = require('./qr_svg');
const { server, startServer } = require('../server');

async function runTests() {
  // 1. اختبار Wake-on-LAN
  const magic = buildMagicPacket('AA:BB:CC:11:22:33');
  assert.strictEqual(magic.length, 102);
  for (let i = 0; i < 6; i++) assert.strictEqual(magic[i], 0xff);
  assert.strictEqual(magic[6], 0xaa);
  assert.strictEqual(magic[11], 0x33);
  console.log('✔ Wake-on-LAN Magic Packet OK');

  // 2. اختبار شهادة Android TV RSA-2048 وتحقق PIN المشفر (Polo SHA-256)
  const clientCert = generateSelfSignedCert();
  const serverCert = generateSelfSignedCert();

  const cJwk = new crypto.X509Certificate(clientCert.certDer).publicKey.export({ format: 'jwk' });
  const sJwk = new crypto.X509Certificate(serverCert.certDer).publicKey.export({ format: 'jwk' });
  const nonce = Buffer.from([0xd7, 0x4a]);
  const expectedDigest = crypto
    .createHash('sha256')
    .update(Buffer.from(cJwk.n, 'base64url'))
    .update(Buffer.from(cJwk.e, 'base64url'))
    .update(Buffer.from(sJwk.n, 'base64url'))
    .update(Buffer.from(sJwk.e, 'base64url'))
    .update(nonce)
    .digest();

  const pin = expectedDigest[0].toString(16).padStart(2, '0').toUpperCase() + 'D74A';
  const computed = computePairingSecret(clientCert.certDer, serverCert.certDer, pin);
  assert.ok(computed.equals(expectedDigest));
  console.log('✔ Android TV mTLS Certificate & Polo SHA-256 PIN Challenge OK');

  // 3. اختبار Protobuf Varint & FrameReader
  const v = encodeVarint(622);
  assert.strictEqual(tryDecodeVarint(v).value, 622);
  const reader = new FrameReader();
  const sampleFrame = Buffer.concat([encodeVarint(4), Buffer.from([1, 2, 3, 4])]);
  assert.strictEqual(reader.push(sampleFrame.subarray(0, 2)).length, 0);
  assert.strictEqual(reader.push(sampleFrame.subarray(2)).length, 1);
  console.log('✔ Android TV Protobuf Framing OK');

  // 4. اختبار Samsung Legacy Packets
  assert.ok(buildAuthPacket('192.168.1.5').length > 30);
  assert.ok(buildKeyPacket('KEY_VOLUP').length > 20);
  console.log('✔ Samsung Legacy TCP 55000 Packets OK');

  // 5. اختبار Samsung Tizen WebSocket مع محاكاة شاشة سامسونج حقيقية
  await new Promise((resolve, reject) => {
    const mockTv = http.createServer();
    let receivedCmd = null;

    mockTv.on('upgrade', (req, socket) => {
      const key = req.headers['sec-websocket-key'];
      const accept = crypto
        .createHash('sha1')
        .update(key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11')
        .digest('base64');

      socket.write(
        'HTTP/1.1 101 Switching Protocols\r\n' +
          'Upgrade: websocket\r\n' +
          'Connection: Upgrade\r\n' +
          `Sec-WebSocket-Accept: ${accept}\r\n\r\n`
      );

      // إرسال حدث ms.channel.connect مع token كما تفعل شاشة سامسونج
      const connectMsg = Buffer.from(
        JSON.stringify({ event: 'ms.channel.connect', data: { token: '77889900' } }),
        'utf8'
      );
      const frame = Buffer.concat([Buffer.from([0x81, connectMsg.length]), connectMsg]);
      socket.write(frame);

      socket.on('data', (buf) => {
        const masked = (buf[1] & 0x80) !== 0;
        let len = buf[1] & 0x7f;
        let offset = 2;
        if (len === 126) {
          len = buf.readUInt16BE(2);
          offset = 4;
        }
        const mask = buf.subarray(offset, offset + 4);
        const payload = Buffer.from(buf.subarray(offset + 4, offset + 4 + len));
        if (masked) {
          for (let i = 0; i < payload.length; i++) payload[i] ^= mask[i & 3];
        }
        receivedCmd = JSON.parse(payload.toString('utf8'));
        assert.strictEqual(receivedCmd.params.DataOfCmd, 'KEY_VOLUP');
        mockTv.close();
        resolve();
      });
    });

    mockTv.listen(8001, '127.0.0.1', async () => {
      const driver = new SamsungTizenDriver({
        id: '127.0.0.1_samsungTizen',
        name: 'Mock Samsung TV',
        ip: '127.0.0.1',
        port: 8001,
        brand: 'samsung',
        protocol: 'samsungTizen',
      });

      driver.on('state', async ({ state }) => {
        if (state === 'connected') {
          try {
            assert.strictEqual(driver.device.pairingToken, '77889900');
            await driver.sendKey('volUp');
            setTimeout(() => driver.disconnect(), 50);
          } catch (e) {
            reject(e);
          }
        }
      });

      await driver.connect();
    });

    setTimeout(() => {
      if (!receivedCmd) reject(new Error('Mock Samsung TV did not receive command'));
    }, 4000);
  }).then(() => console.log('✔ Samsung Tizen WebSocket Handshake, Token Save & Key Send OK'));

  // 6. اختبار مولد رمز الـ QR SVG
  const qr = generateQrSvg('http://192.168.1.15:3000');
  assert.ok(qr && qr.startsWith('<svg') && qr.includes('<rect'));
  console.log('✔ QR Code SVG Generator OK');

  // 7. اختبار تشغيل السيرفر الرئيسي وفحص صفحات الـ PWA والـ API
  startServer(3099);
  await new Promise((r) => setTimeout(r, 250));

  const fetchLocal = (p) =>
    new Promise((resolve, reject) => {
      http
        .get(`http://127.0.0.1:3099${p}`, (res) => {
          const chunks = [];
          res.on('data', (c) => chunks.push(c));
          res.on('end', () =>
            resolve({ status: res.statusCode, body: Buffer.concat(chunks).toString('utf8') })
          );
        })
        .on('error', reject);
    });

  const home = await fetchLocal('/');
  assert.strictEqual(home.status, 200);
  assert.ok(home.body.includes('ريموت الشاشات الذكي'));

  const manifest = await fetchLocal('/manifest.json');
  assert.strictEqual(manifest.status, 200);

  const apiState = await fetchLocal('/api/state');
  assert.strictEqual(apiState.status, 200);
  const parsedState = JSON.parse(apiState.body);
  assert.ok(Array.isArray(parsedState.savedDevices));

  server.close();
  console.log('✔ HTTP Server, PWA Assets & REST API OK');
  console.log('\n🎉 ALL AUTOMATED TESTS PASSED SUCCESSFULLY!');
  process.exit(0);
}

runTests().catch((err) => {
  console.error('Test failed:', err);
  process.exit(1);
});
