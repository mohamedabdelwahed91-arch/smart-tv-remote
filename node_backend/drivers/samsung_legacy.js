'use strict';

const net = require('net');
const { EventEmitter } = require('events');
const { SAMSUNG_KEY_MAP } = require('./samsung_tizen');

function lenPrefixedAscii(str) {
  const b = Buffer.from(str, 'ascii');
  const len = Buffer.alloc(2);
  len.writeUInt16LE(b.length, 0);
  return Buffer.concat([len, b]);
}

function buildAuthPacket(localIp = '192.168.1.10', remoteName = 'Smart TV Remote') {
  const ipB64 = Buffer.from(localIp).toString('base64');
  const macB64 = Buffer.from('00-11-22-33-44-55').toString('base64');
  const nameB64 = Buffer.from(remoteName).toString('base64');

  const inner = Buffer.concat([
    Buffer.from([0x64, 0x00]),
    lenPrefixedAscii(ipB64),
    lenPrefixedAscii(macB64),
    lenPrefixedAscii(nameB64),
  ]);

  const innerLen = Buffer.alloc(2);
  innerLen.writeUInt16LE(inner.length, 0);

  return Buffer.concat([
    Buffer.from([0x00]),
    lenPrefixedAscii('iphone..iapp.samsung'),
    innerLen,
    inner,
  ]);
}

function buildKeyPacket(samsungKey) {
  const keyB64 = Buffer.from(samsungKey).toString('base64');
  const inner = Buffer.concat([Buffer.from([0x00, 0x00, 0x00]), lenPrefixedAscii(keyB64)]);
  const innerLen = Buffer.alloc(2);
  innerLen.writeUInt16LE(inner.length, 0);

  return Buffer.concat([
    Buffer.from([0x00]),
    lenPrefixedAscii('iphone.UN60F6300.iapp.samsung'),
    innerLen,
    inner,
  ]);
}

class SamsungLegacyDriver extends EventEmitter {
  constructor(device) {
    super();
    this.device = { ...device };
    this.state = 'disconnected';
    this.lastError = null;
    this.socket = null;
  }

  _setState(state, error = null) {
    this.state = state;
    this.lastError = error;
    this.emit('state', { state, error });
  }

  connect() {
    this.disconnect();
    this._setState('connecting');

    return new Promise((resolve) => {
      const sock = net.connect({ host: this.device.ip, port: this.device.port || 55000 });
      sock.setTimeout(4000);

      sock.once('connect', () => {
        sock.setTimeout(0);
        this.socket = sock;
        sock.write(buildAuthPacket(sock.localAddress || '192.168.1.2'));
        this.device.isPaired = true;
        this.emit('deviceUpdated', this.device);
        this._setState('connected');
        resolve();
      });

      sock.on('error', () => {
        this._setState(
          'error',
          'تعذر الاتصال بشاشة سامسونج على منفذ 55000. للموديلات الحديثة (2016+) اختر Samsung Tizen.'
        );
        resolve();
      });

      sock.on('timeout', () => {
        sock.destroy();
        this._setState('error', 'انتهت مهلة الاتصال بمنفذ 55000.');
        resolve();
      });
    });
  }

  async sendKey(key) {
    if (!this.socket || this.socket.destroyed || this.state !== 'connected') {
      await this.connect();
      if (!this.socket) return;
    }
    const code = key === 'power' ? 'KEY_POWEROFF' : SAMSUNG_KEY_MAP[key] || 'KEY_ENTER';
    this.socket.write(buildKeyPacket(code));
  }

  async sendText() {}
  async launchApp() {}

  disconnect() {
    if (this.socket) {
      try { this.socket.destroy(); } catch (_) {}
      this.socket = null;
    }
    if (this.state !== 'disconnected') this._setState('disconnected');
  }
}

module.exports = { SamsungLegacyDriver, buildAuthPacket, buildKeyPacket };
