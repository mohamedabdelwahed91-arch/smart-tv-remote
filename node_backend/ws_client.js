'use strict';

const net = require('net');
const tls = require('tls');
const crypto = require('crypto');
const { EventEmitter } = require('events');

/**
 * عميل WebSocket خفيف بلغة Node.js النقية (RFC 6455) بدون مكتبات خارجية
 * يدعم الاتصال المشفر wss:// مع قبول الشهادات الذاتية لشاشات سامسونج (منفذ 8002) والاتصال العادي ws:// (منفذ 8001)
 */
class LiteWebSocket extends EventEmitter {
  constructor(urlString, options = {}) {
    super();
    this.url = new URL(urlString);
    this.timeoutMs = options.timeoutMs || 6000;
    this.socket = null;
    this.isOpen = false;
    this._handshakeDone = false;
    this._buffer = Buffer.alloc(0);
    this._pingTimer = null;
    this._connect();
  }

  _connect() {
    const isSecure = this.url.protocol === 'wss:';
    const port = Number(this.url.port) || (isSecure ? 443 : 80);
    const host = this.url.hostname;
    const wsKey = crypto.randomBytes(16).toString('base64');

    const onConnected = () => {
      const pathWithQuery = `${this.url.pathname || '/'}${this.url.search || ''}`;
      const reqLines = [
        `GET ${pathWithQuery} HTTP/1.1`,
        `Host: ${host}:${port}`,
        'Upgrade: websocket',
        'Connection: Upgrade',
        `Sec-WebSocket-Key: ${wsKey}`,
        'Sec-WebSocket-Version: 13',
        '\r\n',
      ].join('\r\n');
      this.socket.write(reqLines);
    };

    if (isSecure) {
      const tlsOpts = {
        host,
        port,
        rejectUnauthorized: false,
        maxVersion: 'TLSv1.2',
      };
      if (!net.isIP(host)) {
        tlsOpts.servername = host;
      }
      this.socket = tls.connect(tlsOpts, onConnected);
    } else {
      this.socket = net.connect({ host, port }, onConnected);
    }

    this.socket.setTimeout(this.timeoutMs, () => {
      if (!this._handshakeDone) {
        this.emit('error', new Error('انتهت مهلة الاتصال بـ WebSocket'));
        this.close();
      }
    });

    this.socket.on('data', (chunk) => this._onData(chunk));
    this.socket.on('error', (err) => this.emit('error', err));
    this.socket.on('close', () => {
      const wasOpen = this.isOpen;
      this.isOpen = false;
      clearInterval(this._pingTimer);
      if (wasOpen || this._handshakeDone) {
        this.emit('close');
      }
    });
  }

  _onData(chunk) {
    this._buffer = Buffer.concat([this._buffer, chunk]);

    if (!this._handshakeDone) {
      const headerEnd = this._buffer.indexOf('\r\n\r\n');
      if (headerEnd === -1) return;

      const headerStr = this._buffer.subarray(0, headerEnd).toString('latin1');
      this._buffer = this._buffer.subarray(headerEnd + 4);

      if (!headerStr.startsWith('HTTP/1.1 101')) {
        this.emit('error', new Error(`فشل ترقية WebSocket: ${headerStr.split('\r\n')[0]}`));
        this.close();
        return;
      }

      this._handshakeDone = true;
      this.isOpen = true;
      this.socket.setTimeout(0);
      clearInterval(this._pingTimer);
      this._pingTimer = setInterval(() => {
        if (this.isOpen) {
          this._sendFrame(0x09, Buffer.from('ping'));
        }
      }, 25000);
      this.emit('open');
    }

    this._parseFrames();
  }

  _parseFrames() {
    while (this._buffer.length >= 2) {
      const firstByte = this._buffer[0];
      const secondByte = this._buffer[1];
      const opcode = firstByte & 0x0f;
      const isMasked = (secondByte & 0x80) !== 0;
      let payloadLen = secondByte & 0x7f;
      let offset = 2;

      if (payloadLen === 126) {
        if (this._buffer.length < 4) return;
        payloadLen = this._buffer.readUInt16BE(2);
        offset = 4;
      } else if (payloadLen === 127) {
        if (this._buffer.length < 10) return;
        payloadLen = Number(this._buffer.readBigUInt64BE(2));
        offset = 10;
      }

      const maskLen = isMasked ? 4 : 0;
      if (this._buffer.length < offset + maskLen + payloadLen) return;

      let payload = Buffer.from(
        this._buffer.subarray(offset + maskLen, offset + maskLen + payloadLen)
      );

      if (isMasked) {
        const mask = this._buffer.subarray(offset, offset + 4);
        for (let i = 0; i < payload.length; i++) {
          payload[i] ^= mask[i & 3];
        }
      }

      this._buffer = this._buffer.subarray(offset + maskLen + payloadLen);

      if (opcode === 0x01) {
        // رسالة نصية
        this.emit('message', payload.toString('utf8'));
      } else if (opcode === 0x08) {
        // إغلاق
        this.close();
        return;
      } else if (opcode === 0x09) {
        // Ping -> نرد بـ Pong
        this._sendFrame(0x0a, payload);
      }
    }
  }

  send(text) {
    if (!this.isOpen || !this.socket) return false;
    const payload = Buffer.isBuffer(text) ? text : Buffer.from(String(text), 'utf8');
    return this._sendFrame(0x01, payload);
  }

  _sendFrame(opcode, payload) {
    if (!this.socket || this.socket.destroyed) return false;
    const mask = crypto.randomBytes(4);
    const len = payload.length;
    let header;

    if (len < 126) {
      header = Buffer.alloc(2);
      header[0] = 0x80 | opcode;
      header[1] = 0x80 | len;
    } else if (len < 65536) {
      header = Buffer.alloc(4);
      header[0] = 0x80 | opcode;
      header[1] = 0x80 | 126;
      header.writeUInt16BE(len, 2);
    } else {
      header = Buffer.alloc(10);
      header[0] = 0x80 | opcode;
      header[1] = 0x80 | 127;
      header.writeBigUInt64BE(BigInt(len), 2);
    }

    const maskedPayload = Buffer.alloc(len);
    for (let i = 0; i < len; i++) {
      maskedPayload[i] = payload[i] ^ mask[i & 3];
    }

    this.socket.write(Buffer.concat([header, mask, maskedPayload]));
    return true;
  }

  close() {
    this.isOpen = false;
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

module.exports = { LiteWebSocket };
