'use strict';

const http = require('http');
const { EventEmitter } = require('events');
const { wakeUp } = require('../wol');

function httpRequest(urlStr, { method = 'POST', headers = {}, body = '' } = {}) {
  return new Promise((resolve) => {
    try {
      const req = http.request(urlStr, { method, headers, timeout: 2500 }, (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () =>
          resolve({ status: res.statusCode, text: Buffer.concat(chunks).toString('utf8') })
        );
      });
      req.on('error', () => resolve({ status: 0, text: '' }));
      req.on('timeout', () => {
        req.destroy();
        resolve({ status: 0, text: '' });
      });
      if (body) req.write(body);
      req.end();
    } catch (_) {
      resolve({ status: 0, text: '' });
    }
  });
}

const ROKU_KEYS = {
  power: 'Power',
  source: 'InputHDMI1',
  menu: 'Info',
  info: 'Info',
  guide: 'Guide',
  subtitle: 'Info',
  chList: 'Guide',
  up: 'Up',
  down: 'Down',
  left: 'Left',
  right: 'Right',
  ok: 'Select',
  back: 'Back',
  exit: 'Back',
  home: 'Home',
  volUp: 'VolumeUp',
  volDown: 'VolumeDown',
  mute: 'VolumeMute',
  chUp: 'ChannelUp',
  chDown: 'ChannelDown',
  red: 'InstantReplay',
  green: 'Search',
  yellow: 'Info',
  blue: 'Play',
  num0: 'Lit_0',
  num1: 'Lit_1',
  num2: 'Lit_2',
  num3: 'Lit_3',
  num4: 'Lit_4',
  num5: 'Lit_5',
  num6: 'Lit_6',
  num7: 'Lit_7',
  num8: 'Lit_8',
  num9: 'Lit_9',
  play: 'Play',
  pause: 'Play',
  playPause: 'Play',
  stop: 'Back',
  rewind: 'Rev',
  fastForward: 'Fwd',
};

const ROKU_CHANNELS = {
  youtube: '837',
  netflix: '12',
  primeVideo: '13',
  shahid: '150908',
  osnplus: '593291',
  watchit: '614832',
  yangoplay: '742910',
};

class RokuEcpDriver extends EventEmitter {
  constructor(device) {
    super();
    this.device = { ...device };
    this.state = 'disconnected';
    this.lastError = null;
  }

  _setState(state, error = null) {
    this.state = state;
    this.lastError = error;
    this.emit('state', { state, error });
  }

  async connect() {
    this._setState('connecting');
    const res = await httpRequest(
      `http://${this.device.ip}:${this.device.port || 8060}/query/device-info`,
      { method: 'GET' }
    );
    if (res.status === 200) {
      this.device.isPaired = true;
      this.emit('deviceUpdated', this.device);
      this._setState('connected');
    } else {
      this._setState('error', `تعذر الوصول لشاشة Roku على (${this.device.ip}:8060).`);
    }
  }

  async sendKey(key) {
    if (key === 'power' && this.state !== 'connected' && this.device.macAddress) {
      await wakeUp(this.device.macAddress, this.device.ip);
    }
    const rKey = ROKU_KEYS[key] || 'Select';
    const res = await httpRequest(
      `http://${this.device.ip}:${this.device.port || 8060}/keypress/${rKey}`
    );
    if (res.status === 200 && this.state !== 'connected') this._setState('connected');
  }

  async sendText(text) {
    for (const ch of String(text)) {
      await httpRequest(
        `http://${this.device.ip}:${this.device.port || 8060}/keypress/Lit_${encodeURIComponent(ch)}`
      );
    }
  }

  async launchApp(appKey) {
    const id = ROKU_CHANNELS[appKey];
    if (!id) return this.sendKey('home');
    await httpRequest(`http://${this.device.ip}:${this.device.port || 8060}/launch/${id}`);
  }

  disconnect() {
    if (this.state !== 'disconnected') this._setState('disconnected');
  }
}

class DlnaUpnpDriver extends EventEmitter {
  constructor(device) {
    super();
    this.device = { ...device };
    this.state = 'disconnected';
    this.lastError = null;
    this.volume = 25;
    this.muted = false;
  }

  _setState(state, error = null) {
    this.state = state;
    this.lastError = error;
    this.emit('state', { state, error });
  }

  async connect() {
    this._setState('connecting');
    if (!this.device.upnpRenderingControlUrl && !this.device.upnpAvTransportUrl) {
      this._setState(
        'error',
        'هذه الشاشة تحتاج البحث التلقائي لاكتشاف رابط التحكم بـ DLNA / UPnP.'
      );
      return;
    }
    await this._syncVolume();
    this._setState('connected');
  }

  async _soap(url, serviceType, action, innerXml) {
    if (!url) return null;
    const body = `<?xml version="1.0" encoding="utf-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
  <s:Body>
    <u:${action} xmlns:u="urn:schemas-upnp-org:service:${serviceType}:1">
      <InstanceID>0</InstanceID>
      ${innerXml}
    </u:${action}>
  </s:Body>
</s:Envelope>`;
    return httpRequest(url, {
      method: 'POST',
      headers: {
        'Content-Type': 'text/xml; charset="utf-8"',
        SOAPAction: `"urn:schemas-upnp-org:service:${serviceType}:1#${action}"`,
      },
      body,
    });
  }

  async _syncVolume() {
    const res = await this._soap(
      this.device.upnpRenderingControlUrl,
      'RenderingControl',
      'GetVolume',
      '<Channel>Master</Channel>'
    );
    const m = res?.text && /<CurrentVolume>(\d+)<\/CurrentVolume>/.exec(res.text);
    if (m) this.volume = Number(m[1]);
  }

  async sendKey(key) {
    if (key === 'volUp') {
      this.volume = Math.min(100, this.volume + 3);
      await this._soap(
        this.device.upnpRenderingControlUrl,
        'RenderingControl',
        'SetVolume',
        `<Channel>Master</Channel><DesiredVolume>${this.volume}</DesiredVolume>`
      );
    } else if (key === 'volDown') {
      this.volume = Math.max(0, this.volume - 3);
      await this._soap(
        this.device.upnpRenderingControlUrl,
        'RenderingControl',
        'SetVolume',
        `<Channel>Master</Channel><DesiredVolume>${this.volume}</DesiredVolume>`
      );
    } else if (key === 'mute') {
      this.muted = !this.muted;
      await this._soap(
        this.device.upnpRenderingControlUrl,
        'RenderingControl',
        'SetMute',
        `<Channel>Master</Channel><DesiredMute>${this.muted ? 1 : 0}</DesiredMute>`
      );
    } else if (key === 'play' || key === 'playPause') {
      await this._soap(this.device.upnpAvTransportUrl, 'AVTransport', 'Play', '<Speed>1</Speed>');
    } else if (key === 'pause') {
      await this._soap(this.device.upnpAvTransportUrl, 'AVTransport', 'Pause', '');
    } else if (key === 'stop') {
      await this._soap(this.device.upnpAvTransportUrl, 'AVTransport', 'Stop', '');
    }
  }

  async sendText() {}
  async launchApp() {}

  disconnect() {
    if (this.state !== 'disconnected') this._setState('disconnected');
  }
}

module.exports = { RokuEcpDriver, DlnaUpnpDriver };
