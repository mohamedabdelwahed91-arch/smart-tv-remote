'use strict';

const net = require('net');
const tls = require('tls');
const { EventEmitter } = require('events');

/**
 * عميل MQTT v3.1.1 خفيف بلغة Node.js النقية بدون أي مكتبات خارجية
 * مخصص لشاشات توشيبا وهايسنس بنظام VIDAA OS على منفذ 36669 (يدعم TLS و TCP العادي)
 */
class LiteMqttClient extends EventEmitter {
  constructor({ host, port = 36669, clientId, username, password, useTls = true }) {
    super();
    this.host = host;
    this.port = port;
    this.clientId = clientId;
    this.username = username;
    this.password = password;
    this.useTls = useTls;
    this.socket = null;
    this.connected = false;
    this._buffer = Buffer.alloc(0);
    this._packetId = 1;
    this._pingTimer = null;
  }

  connect(timeoutMs = 4500) {
    return new Promise((resolve, reject) => {
      let settled = false;
      const done = (err) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        if (err) {
          this.close();
          reject(err);
        } else {
          resolve(true);
        }
      };

      const timer = setTimeout(() => done(new Error('MQTT connect timeout')), timeoutMs);

      const onTcpReady = () => {
        this.socket.write(this._buildConnectPacket());
      };

      if (this.useTls) {
        this.socket = tls.connect(
          {
            host: this.host,
            port: this.port,
            rejectUnauthorized: false,
            minVersion: 'TLSv1',
            maxVersion: 'TLSv1.2',
          },
          onTcpReady
        );
      } else {
        this.socket = net.connect({ host: this.host, port: this.port }, onTcpReady);
      }

      this.socket.on('data', (chunk) => {
        this._buffer = Buffer.concat([this._buffer, chunk]);
        this._processPackets(done);
      });

      this.socket.on('error', (err) => {
        if (!settled) done(err);
        else this.emit('error', err);
      });

      this.socket.on('close', () => {
        const wasConnected = this.connected;
        this.connected = false;
        clearInterval(this._pingTimer);
        if (!settled) done(new Error('MQTT socket closed during handshake'));
        else if (wasConnected) this.emit('close');
      });
    });
  }

  _encodeStr(str) {
    const b = Buffer.from(String(str), 'utf8');
    const len = Buffer.alloc(2);
    len.writeUInt16BE(b.length, 0);
    return Buffer.concat([len, b]);
  }

  _encodeRemainingLength(len) {
    const bytes = [];
    let x = len;
    do {
      let encoded = x % 128;
      x = Math.floor(x / 128);
      if (x > 0) encoded |= 0x80;
      bytes.push(encoded);
    } while (x > 0);
    return Buffer.from(bytes);
  }

  _buildConnectPacket() {
    const protoName = this._encodeStr('MQTT');
    const protoLevel = Buffer.from([0x04]); // v3.1.1
    let flags = 0x02; // Clean session
    const parts = [this._encodeStr(this.clientId)];

    if (this.username) {
      flags |= 0x80;
      parts.push(this._encodeStr(this.username));
    }
    if (this.password) {
      flags |= 0x40;
      parts.push(this._encodeStr(this.password));
    }

    const keepAlive = Buffer.from([0x00, 0x14]); // 20s
    const body = Buffer.concat([
      protoName,
      protoLevel,
      Buffer.from([flags]),
      keepAlive,
      ...parts,
    ]);

    return Buffer.concat([
      Buffer.from([0x10]),
      this._encodeRemainingLength(body.length),
      body,
    ]);
  }

  subscribe(topic) {
    if (!this.connected || !this.socket) return;
    const pktId = Buffer.alloc(2);
    pktId.writeUInt16BE(this._packetId++ & 0xffff || 1, 0);
    const body = Buffer.concat([pktId, this._encodeStr(topic), Buffer.from([0x00])]);
    this.socket.write(
      Buffer.concat([Buffer.from([0x82]), this._encodeRemainingLength(body.length), body])
    );
  }

  publish(topic, message) {
    if (!this.connected || !this.socket) return false;
    const topicBuf = this._encodeStr(topic);
    const payloadBuf = Buffer.isBuffer(message)
      ? message
      : Buffer.from(String(message), 'utf8');
    const body = Buffer.concat([topicBuf, payloadBuf]);
    this.socket.write(
      Buffer.concat([Buffer.from([0x30]), this._encodeRemainingLength(body.length), body])
    );
    return true;
  }

  _processPackets(handshakeCallback) {
    while (this._buffer.length >= 2) {
      const type = this._buffer[0] >> 4;
      const flags = this._buffer[0] & 0x0f;

      let multiplier = 1;
      let remLen = 0;
      let idx = 1;
      let completeLen = false;

      while (idx < this._buffer.length && idx <= 4) {
        const byte = this._buffer[idx++];
        remLen += (byte & 0x7f) * multiplier;
        if ((byte & 0x80) === 0) {
          completeLen = true;
          break;
        }
        multiplier *= 128;
      }

      if (!completeLen || this._buffer.length < idx + remLen) return;

      const body = this._buffer.subarray(idx, idx + remLen);
      this._buffer = this._buffer.subarray(idx + remLen);

      if (type === 2) {
        // CONNACK
        const returnCode = body[1];
        if (returnCode === 0) {
          this.connected = true;
          this._pingTimer = setInterval(() => {
            if (this.connected && this.socket) {
              this.socket.write(Buffer.from([0xc0, 0x00])); // PINGREQ
            }
          }, 15000);
          handshakeCallback(null);
        } else {
          handshakeCallback(new Error(`MQTT CONNACK rejected: ${returnCode}`));
        }
      } else if (type === 3) {
        // PUBLISH
        const retain = (flags & 0x01) === 1;
        const topicLen = body.readUInt16BE(0);
        const topic = body.subarray(2, 2 + topicLen).toString('utf8');
        const qos = (flags >> 1) & 0x03;
        const payloadOffset = 2 + topicLen + (qos > 0 ? 2 : 0);
        const payload = body.subarray(payloadOffset).toString('utf8');
        this.emit('message', topic, payload, { retain, qos });
      }
    }
  }

  close() {
    this.connected = false;
    clearInterval(this._pingTimer);
    if (this.socket && !this.socket.destroyed) {
      try {
        this.socket.end();
        this.socket.destroy();
      } catch (_) {}
    }
    this.socket = null;
  }
}

module.exports = { LiteMqttClient };
