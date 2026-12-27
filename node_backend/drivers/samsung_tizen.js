'use strict';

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

/**
 * قائمة التطبيقات المدعومة على شاشات سامسونج Tizen:
 * - ids: قائمة المعرفات الرسمية عبر أجيال Tizen المختلفة (تم التحقق منها حياً على موديلات مصر UXEG)
 * - keywords: كلمات البحث التلقائي في قائمة التطبيقات المثبتة على الشاشة
 * - url: الرابط المباشر للتشغيل عبر متصفح سامسونج الذكي في حال اختلاف المعرف الإقليمي أو عدم التثبيت
 */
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

class SamsungTizenDriver extends EventEmitter {
  constructor(device) {
    super();
    this.device = { ...device };
    this.state = 'disconnected';
    this.lastError = null;
    this.ws = null;
    this.installedApps = [];
  }

  _setState(state, error = null) {
    this.state = state;
    this.lastError = error;
    this.emit('state', { state, error });
  }

  async connect() {
    this.disconnect();
    this._setState(this.device.pairingToken ? 'connecting' : 'awaitingTvApproval');

    if (!this.device.macAddress) {
      fetchSamsungInfo(this.device.ip).then((info) => {
        if (info?.macAddress) {
          this.device.macAddress = info.macAddress;
          this.emit('deviceUpdated', this.device);
        }
      });
    }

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
        `تعذر الاتصال بشاشة سامسونج (${this.device.ip}). تأكد أن الشاشة مفتوحة وعلى نفس الواي فاي.`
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

            // طلب قائمة التطبيقات المثبتة إن كان الموديل يدعم إرسالها عبر WebSocket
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
            this._setState(
              'error',
              'تم رفض الإذن على شاشة سامسونج. اضغط إعادة المحاولة واختر "سماح / Allow" بالريموت الأصلي على الشاشة.'
            );
          } else if (msg.event === 'ms.channel.timeOut') {
            this._setState(
              'error',
              'انتهت مهلة الموافقة على شاشة سامسونج. أعد الاتصال ووافق على الشاشة.'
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

  async sendKey(key) {
    if (key === 'power' && (this.state !== 'connected' || !this.ws?.isOpen)) {
      if (this.device.macAddress) {
        await wakeUp(this.device.macAddress, this.device.ip);
        return;
      }
    }

    if (!this.ws?.isOpen || this.state !== 'connected') {
      await this.connect();
      if (!this.ws?.isOpen) return;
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

    if (!this.ws?.isOpen || this.state !== 'connected') {
      await this.connect();
    }

    // 1. البحث أولاً في قائمة التطبيقات المثبتة إن توفرت من الشاشة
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

    // 2. فحص المعرفات الرسمية عبر REST API لتشغيل التطبيق الأصلي المثبت فوراً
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

    // 3. في حال كان للتطبيق معرف إقليمي مختلف أو غير مثبت بعد: نفتحه مباشرة عبر متصفح سامسونج الذكي بالرابط الرسمي!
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
