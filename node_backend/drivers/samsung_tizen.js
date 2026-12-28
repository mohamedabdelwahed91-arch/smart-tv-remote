'use strict';

const net = require('net');
const http = require('http');
const { EventEmitter } = require('events');
const { LiteWebSocket } = require('../ws_client');
const { wakeUp } = require('../wol');
const { fetchSamsungInfo } = require('../discovery');

const APP_NAME_B64 = Buffer.from('Smart TV Remote', 'utf8').toString('base64');

const SAMSUNG_KEY_MAP = {
  power: 'KEY_POWER',
  source: 'KEY_SOURCE',
  menu: 'KEY_MENU',
  info: 'KEY_INFO',
  guide: 'KEY_GUIDE',
  subtitle: 'KEY_CAPTION',
  up: 'KEY_UP',
  down: 'KEY_DOWN',
  left: 'KEY_LEFT',
  right: 'KEY_RIGHT',
  ok: 'KEY_ENTER',
  back: 'KEY_RETURN',
  home: 'KEY_HOME',
  exit: 'KEY_EXIT',
  volUp: 'KEY_VOLUP',
  volDown: 'KEY_VOLDOWN',
  mute: 'KEY_MUTE',
  chUp: 'KEY_CHUP',
  chDown: 'KEY_CHDOWN',
  chList: 'KEY_CH_LIST',
  red: 'KEY_RED',
  green: 'KEY_GREEN',
  yellow: 'KEY_YELLOW',
  blue: 'KEY_BLUE',
  num0: 'KEY_0',
  num1: 'KEY_1',
  num2: 'KEY_2',
  num3: 'KEY_3',
  num4: 'KEY_4',
  num5: 'KEY_5',
  num6: 'KEY_6',
  num7: 'KEY_7',
  num8: 'KEY_8',
  num9: 'KEY_9',
  play: 'KEY_PLAY',
  pause: 'KEY_PAUSE',
  playPause: 'KEY_PLAY',
  stop: 'KEY_STOP',
  rewind: 'KEY_REWIND',
  fastForward: 'KEY_FF',
};

const SAMSUNG_SOURCE_KEYS = {
  tv: 'KEY_TV',
  hdmi1: 'KEY_HDMI1',
  hdmi2: 'KEY_HDMI2',
  hdmi3: 'KEY_HDMI3',
  av: 'KEY_AV1',
};

const SAMSUNG_APP_CATALOG = {
  youtube: {
    ids: ['111299001912', '9Ur5IzDKqV.TizenYouTube'],
    keywords: ['youtube'],
    url: 'https://www.youtube.com/tv',
  },
  netflix: {
    ids: ['3201907018807', '11101200001', 'org.tizen.netflix-app'],
    keywords: ['netflix'],
    url: 'https://www.netflix.com',
  },
  shahid: {
    ids: ['111477000821', 'Ggl33q588H.MBC', '3201606009798'],
    keywords: ['shahid', 'شاهد', 'mbc'],
    url: 'https://shahid.mbc.net',
  },
  watchit: {
    ids: ['3201905018434', '3202004020620', '3202103023285'],
    keywords: ['watch it', 'watchit', 'واتش'],
    url: 'https://www.watchit.com',
  },
  osnplus: {
    ids: ['3202402034135', '3201708014619', '3202203026950'],
    keywords: ['osn', 'wavo'],
    url: 'https://osnplus.com',
  },
  yangoplay: {
    ids: ['3202311033290', '3202401033850'],
    keywords: ['yango', 'يانغو'],
    url: 'https://play.yango.com',
  },
  primeVideo: {
    ids: ['3201910019365', '3201512006785'],
    keywords: ['prime video', 'amazon'],
    url: 'https://www.primevideo.com',
  },
  browser: {
    ids: ['3202010022079', '3201907018784', 'org.tizen.browser'],
    keywords: ['browser', 'internet'],
    url: 'https://www.google.com',
  },
};

const BROWSER_IDS = ['3202010022079', '3201907018784', 'org.tizen.browser'];

function sendSamsungUpnpSoap(controlUrl, action, innerXml) {
  const serviceType = 'urn:schemas-upnp-org:service:RenderingControl:1';
  const envelope =
    `<?xml version="1.0" encoding="utf-8"?>` +
    `<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">` +
    `<s:Body><u:${action} xmlns:u="${serviceType}">${innerXml}</u:${action}></s:Body>` +
    `</s:Envelope>`;

  return new Promise((resolve) => {
    try {
      const u = new URL(controlUrl);
      const req = http.request(
        {
          hostname: u.hostname,
          port: u.port || 9197,
          path: u.pathname + u.search,
          method: 'POST',
          timeout: 1800,
          headers: {
            'Content-Type': 'text/xml; charset="utf-8"',
            'Content-Length': Buffer.byteLength(envelope, 'utf8'),
            SOAPAction: `"${serviceType}#${action}"`,
          },
        },
        (res) => {
          let body = '';
          res.on('data', (c) => (body += c));
          res.on('end', () => resolve({ ok: res.statusCode === 200, body }));
        }
      );
      req.on('error', () => resolve({ ok: false, body: '' }));
      req.on('timeout', () => {
        req.destroy();
        resolve({ ok: false, body: '' });
      });
      req.write(envelope);
      req.end();
    } catch (_) {
      resolve({ ok: false, body: '' });
    }
  });
}

function probePort(ip, port, timeoutMs = 800) {
  return new Promise((resolve) => {
    const s = net.connect({ host: ip, port }, () => {
      s.destroy();
      resolve(true);
    });
    s.setTimeout(timeoutMs, () => {
      s.destroy();
      resolve(false);
    });
    s.on('error', () => resolve(false));
  });
}

class SamsungTizenDriver extends EventEmitter {
  constructor(device) {
    super();
    this.device = { ...device };
    this.state = 'disconnected';
    this.lastError = null;
    this.ws = null;
    this.installedApps = [];
    this.currentVolume = null;
    this._connectingPromise = null;
    this._wakeTimer = null;
  }

  _setState(state, error = null) {
    this.state = state;
    this.lastError = error;
    this.emit('state', { state, error });
  }

  _rcUrl() {
    return (
      this.device.upnpRenderingControlUrl ||
      `http://${this.device.ip}:9197/upnp/control/RenderingControl1`
    );
  }

  async connect() {
    // منع قطع نافذة الموافقة (Allow / سماح) المفتوحة على شاشة سامسونج أثناء انتظار ضغط المستخدم!
    if (this.ws?.isOpen && (this.state === 'awaitingTvApproval' || this.state === 'connected')) {
      return;
    }
    if (this._connectingPromise) {
      return this._connectingPromise;
    }

    this._connectingPromise = this._doConnect();
    try {
      await this._connectingPromise;
    } finally {
      this._connectingPromise = null;
    }
  }

  async _doConnect() {
    this.disconnect();
    this._setState(this.device.pairingToken ? 'connecting' : 'awaitingTvApproval');

    if (!this.device.macAddress || !this.device.modelName) {
      fetchSamsungInfo(this.device.ip).then((info) => {
        if (!info) return;
        let changed = false;
        if (info.macAddress && this.device.macAddress !== info.macAddress) {
          this.device.macAddress = info.macAddress;
          changed = true;
        }
        if (info.modelName && !this.device.modelName) {
          this.device.modelName = info.modelName;
          changed = true;
        }
        if (!this.device.userRenamed && info.name && this.device.name.startsWith('شاشة سامسونج (')) {
          this.device.name = info.name;
          changed = true;
        }
        if (changed) this.emit('deviceUpdated', this.device);
      });
    }

    this.getUpnpVolume().catch(() => {});

    const tokenParam = this.device.pairingToken
      ? `&token=${encodeURIComponent(this.device.pairingToken)}`
      : '';

    const wssUrl = `wss://${this.device.ip}:8002/api/v2/channels/samsung.remote.control?name=${APP_NAME_B64}${tokenParam}`;
    const connectedWss = await this._tryConnectUrl(wssUrl);
    if (connectedWss) return;

    const wsUrl = `ws://${this.device.ip}:8001/api/v2/channels/samsung.remote.control?name=${APP_NAME_B64}${tokenParam}`;
    const connectedWs = await this._tryConnectUrl(wsUrl);
    if (!connectedWs) {
      this._setState(
        'error',
        `الشاشة مغلقة أو غير متصلة حالياً (${this.device.ip}). إذا كانت مغلقة اضغط زر الطاقة الأحمر (⏻) لتشغيلها.`
      );
    }
  }

  _tryConnectUrl(url) {
    return new Promise((resolve) => {
      let resolved = false;
      const ws = new LiteWebSocket(url, { timeoutMs: 5500 });

      ws.on('open', () => {
        this.ws = ws;
        if (!resolved) {
          resolved = true;
          resolve(true);
        }
      });

      ws.on('message', (raw) => {
        try {
          const msg = JSON.parse(raw);
          if (msg.event === 'ms.channel.connect') {
            const newToken = msg.data?.token ? String(msg.data.token) : null;
            if (newToken) {
              this.device.pairingToken = newToken;
            }
            this.device.isPaired = true;
            this.emit('deviceUpdated', this.device);
            this._setState('connected');

            ws.send(
              JSON.stringify({
                method: 'ms.channel.emit',
                params: { event: 'ed.installedApp.get', to: 'host' },
              })
            );
          } else if (msg.event === 'ed.installedApp.get') {
            const list = msg.data?.data;
            if (Array.isArray(list)) {
              this.installedApps = list;
            }
          } else if (msg.event === 'ms.channel.unauthorized') {
            // إذا تغير التوكن المحفوظ أو تم مسح صلاحيات الأجهزة على شاشة سامسونج، نمسح التوكن القديم ليظهر طلب السماح من جديد
            if (this.device.pairingToken) {
              this.device.pairingToken = null;
              this.device.isPaired = false;
              this.emit('deviceUpdated', this.device);
            }
            this._setState(
              'error',
              'طلبت شاشة سامسونج تأكيد الإذن من جديد. اضغط "إعادة المحاولة" ثم اختر "سماح / Allow" بالريموت الأصلي على الشاشة.'
            );
          } else if (msg.event === 'ms.channel.timeOut') {
            this._setState(
              'error',
              'انتهت مهلة الموافقة على شاشة سامسونج. اضغط "إعادة المحاولة" ووافق على الشاشة.'
            );
          }
        } catch (_) {}
      });

      ws.on('error', () => {
        if (!resolved) {
          resolved = true;
          resolve(false);
        }
      });

      ws.on('close', () => {
        if (!resolved) {
          resolved = true;
          resolve(false);
        } else if (this.state === 'connected') {
          this._setState('disconnected');
        }
      });
    });
  }

  async getUpnpVolume() {
    const res = await sendSamsungUpnpSoap(
      this._rcUrl(),
      'GetVolume',
      '<InstanceID>0</InstanceID><Channel>Master</Channel>'
    );
    if (res.ok) {
      const m = /<CurrentVolume>\s*(\d+)\s*<\/CurrentVolume>/i.exec(res.body);
      if (m) {
        this.currentVolume = Number(m[1]);
        return this.currentVolume;
      }
    }
    return this.currentVolume;
  }

  async setExactVolume(volume) {
    const clamped = Math.max(0, Math.min(100, Math.round(Number(volume) || 0)));
    const prev = this.currentVolume;
    this.currentVolume = clamped;

    const res = await sendSamsungUpnpSoap(
      this._rcUrl(),
      'SetVolume',
      `<InstanceID>0</InstanceID><Channel>Master</Channel><DesiredVolume>${clamped}</DesiredVolume>`
    );
    if (res.ok) return true;

    // بديل عبر خطوات أزرار الصوت إذا كان UPnP مغلقاً على الشاشة
    if (typeof prev === 'number' && this.ws?.isOpen && this.state === 'connected') {
      const diff = Math.max(-10, Math.min(10, clamped - prev));
      const key = diff > 0 ? 'volUp' : 'volDown';
      for (let i = 0; i < Math.abs(diff); i++) {
        await this.sendKey(key);
        await new Promise((r) => setTimeout(r, 75));
      }
      return true;
    }
    return false;
  }

  async changeSource(sourceKey) {
    const code = SAMSUNG_SOURCE_KEYS[sourceKey];
    if (!code) return this.sendKey('source');
    if (!this.ws?.isOpen) {
      if (this.state !== 'awaitingTvApproval') await this.connect();
      if (!this.ws?.isOpen || this.state !== 'connected') return;
    }
    this.ws.send(
      JSON.stringify({
        method: 'ms.remote.control',
        params: {
          Cmd: 'Click',
          DataOfCmd: code,
          Option: 'false',
          TypeOfRemote: 'SendRemoteKey',
        },
      })
    );
  }

  async _wakeViaWol() {
    if (!this.device.macAddress) return;
    await wakeUp(this.device.macAddress, this.device.ip);
    clearInterval(this._wakeTimer);
    let tries = 0;
    this._wakeTimer = setInterval(async () => {
      tries++;
      if ((this.ws?.isOpen && this.state === 'connected') || tries > 10) {
        clearInterval(this._wakeTimer);
        return;
      }
      const open =
        (await probePort(this.device.ip, 8002, 750)) ||
        (await probePort(this.device.ip, 8001, 750));
      if (open) {
        clearInterval(this._wakeTimer);
        this.connect();
      }
    }, 2500);
  }

  async sendKey(key) {
    if (key === 'power' && (this.state !== 'connected' || !this.ws?.isOpen)) {
      if (this.device.macAddress) {
        this._setState('connecting');
        await this._wakeViaWol();
        return;
      }
    }

    // لا نقطع جلسة الموافقة المفتوحة على الشاشة إذا ضغط المستخدم زراً قبل الموافقة
    if (this.ws?.isOpen && this.state === 'awaitingTvApproval') {
      return;
    }

    if (!this.ws?.isOpen || this.state !== 'connected') {
      await this.connect();
      if (!this.ws?.isOpen || this.state !== 'connected') return;
    }

    const samsungKey = SAMSUNG_KEY_MAP[key] || 'KEY_ENTER';
    this.ws.send(
      JSON.stringify({
        method: 'ms.remote.control',
        params: {
          Cmd: 'Click',
          DataOfCmd: samsungKey,
          Option: 'false',
          TypeOfRemote: 'SendRemoteKey',
        },
      })
    );
  }

  async sendText(text) {
    if (!this.ws?.isOpen || this.state !== 'connected') return;
    const b64 = Buffer.from(String(text), 'utf8').toString('base64');
    this.ws.send(
      JSON.stringify({
        method: 'ms.remote.control',
        params: {
          Cmd: b64,
          DataOfCmd: 'base64',
          TypeOfRemote: 'SendInputString',
        },
      })
    );
  }

  _checkRestAppExists(appId) {
    return new Promise((resolve) => {
      const req = http.get(
        `http://${this.device.ip}:8001/api/v2/applications/${encodeURIComponent(appId)}`,
        { timeout: 1200 },
        (res) => {
          res.resume();
          resolve(res.statusCode === 200);
        }
      );
      req.on('error', () => resolve(false));
      req.on('timeout', () => {
        req.destroy();
        resolve(false);
      });
    });
  }

  _postRestAppLaunch(appId) {
    return new Promise((resolve) => {
      const req = http.request(
        `http://${this.device.ip}:8001/api/v2/applications/${encodeURIComponent(appId)}`,
        { method: 'POST', timeout: 2200 },
        (res) => {
          res.resume();
          resolve(res.statusCode === 200 || res.statusCode === 201);
        }
      );
      req.on('error', () => resolve(false));
      req.on('timeout', () => {
        req.destroy();
        resolve(false);
      });
      req.end();
    });
  }

  async launchApp(appKey) {
    const entry = SAMSUNG_APP_CATALOG[appKey];
    if (!entry) return;

    if (!this.ws?.isOpen && this.state !== 'awaitingTvApproval') {
      await this.connect();
    }

    const candidateIds = [...entry.ids];
    if (this.installedApps.length > 0) {
      const match = this.installedApps.find((a) => {
        const nm = String(a.name || '').toLowerCase();
        return entry.keywords.some((kw) => nm.includes(kw));
      });
      if (match?.appId && !candidateIds.includes(match.appId)) {
        candidateIds.unshift(match.appId);
      }
    }

    for (const id of candidateIds) {
      if (await this._checkRestAppExists(id)) {
        const launched = await this._postRestAppLaunch(id);
        if (launched) return;
        if (this.ws?.isOpen) {
          this.ws.send(
            JSON.stringify({
              method: 'ms.channel.emit',
              params: {
                event: 'ed.apps.launch',
                to: 'host',
                data: { appId: id, action_type: 'DEEP_LINK' },
              },
            })
          );
          return;
        }
      }
    }

    for (const bId of BROWSER_IDS) {
      if (bId === 'org.tizen.browser' || (await this._checkRestAppExists(bId))) {
        if (this.ws?.isOpen) {
          this.ws.send(
            JSON.stringify({
              method: 'ms.channel.emit',
              params: {
                event: 'ed.apps.launch',
                to: 'host',
                data: {
                  appId: bId,
                  action_type: bId === 'org.tizen.browser' ? 'NATIVE_LAUNCH' : 'DEEP_LINK',
                  metaTag: entry.url,
                  meta_tag: entry.url,
                },
              },
            })
          );
        }
        if (bId !== 'org.tizen.browser') {
          await this._postRestAppLaunch(bId);
        }
        return;
      }
    }
  }

  disconnect() {
    clearInterval(this._wakeTimer);
    if (this.ws) {
      this.ws.close();
      this.ws = null;
    }
    if (this.state !== 'disconnected') {
      this._setState('disconnected');
    }
  }
}

module.exports = { SamsungTizenDriver, SAMSUNG_KEY_MAP, SAMSUNG_APP_CATALOG };
