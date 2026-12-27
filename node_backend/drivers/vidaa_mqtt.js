'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const http = require('http');
const crypto = require('crypto');
const { EventEmitter } = require('events');
const { LiteMqttClient } = require('../mqtt_lite');
const { wakeUp } = require('../wol');

const DEBUG_LOG = path.join(__dirname, '..', '..', 'data', 'vidaa_debug.log');
function logVidaa(msg) {
  const line = `[${new Date().toISOString()}] ${msg}\n`;
  try {
    fs.appendFileSync(DEBUG_LOG, line, 'utf8');
  } catch (_) {}
}

function normalizeDigits(str) {
  return String(str || '')
    .replace(/[٠-٩]/g, (d) => String(d.charCodeAt(0) - 0x0660))
    .replace(/[۰-۹]/g, (d) => String(d.charCodeAt(0) - 0x06f0))
    .trim();
}

/**
 * استخراج عنوان الـ MAC الحقيقي لكارت الشبكة في الكمبيوتر بصيغة XX:XX:XX:XX:XX:XX
 * لأن شاشات توشيبا وهايسنس بنظام VIDAA تعتمد هذا المعرف الثابت في مسار الـ MQTT وتخزن تصريحه دائماً بعد قبول الكود.
 */
function getClientMacAddress() {
  const ifaces = os.networkInterfaces();
  const candidates = [];
  for (const [name, list] of Object.entries(ifaces)) {
    for (const addr of list || []) {
      if (
        addr.family === 'IPv4' &&
        !addr.internal &&
        addr.mac &&
        addr.mac !== '00:00:00:00:00:00'
      ) {
        const isWifi = /wi-?fi|wlan|wireless/i.test(name);
        candidates.push({ mac: addr.mac.toUpperCase(), isWifi });
      }
    }
  }
  candidates.sort((a, b) => Number(b.isWifi) - Number(a.isWifi));
  return candidates[0]?.mac || '02:1A:2B:3C:4D:5E';
}

function formatRawMac(hex12) {
  const clean = String(hex12 || '').replace(/[^0-9a-fA-F]/g, '').toUpperCase();
  if (clean.length !== 12) return null;
  return clean.match(/.{2}/g).join(':');
}

/**
 * جلب بيانات الشاشة الحقيقية وعناوين الـ MAC الخاصة بـ Wake-on-LAN من منفذ VIDAA 38400
 */
function fetchVidaaXmlMetadata(ip) {
  return new Promise((resolve) => {
    const req = http.get(
      `http://${ip}:38400/MediaServer/rendererdevicedesc.xml`,
      { timeout: 1800 },
      (res) => {
        if (res.statusCode !== 200) {
          res.resume();
          return resolve(null);
        }
        let xml = '';
        res.on('data', (c) => (xml += c));
        res.on('end', () => {
          const friendlyMatch = /<friendlyName>([^<]+)<\/friendlyName>/i.exec(xml);
          const wifiMacMatch = /macWifi=([0-9a-fA-F]{12})/i.exec(xml);
          const ethMacMatch = /\bmac=([0-9a-fA-F]{12})/i.exec(xml);
          const modelMatch = /model_name=([^\r\n<]+)/i.exec(xml);
          const protoMatch = /transport_protocol=(\d+)/i.exec(xml);
          resolve({
            friendlyName: friendlyMatch ? friendlyMatch[1].trim() : null,
            macWifi: wifiMacMatch ? formatRawMac(wifiMacMatch[1]) : null,
            macEth: ethMacMatch ? formatRawMac(ethMacMatch[1]) : null,
            modelName: modelMatch ? modelMatch[1].trim() : null,
            transportProtocol: protoMatch ? Number(protoMatch[1]) : null,
            upnpRenderingControlUrl: `http://${ip}:38400/upnp/control/mingusrcr`,
            upnpAvTransportUrl: `http://${ip}:38400/upnp/control/mingusavtr`,
          });
        });
      }
    );
    req.on('error', () => resolve(null));
    req.on('timeout', () => {
      req.destroy();
      resolve(null);
    });
  });
}

const CLIENT_MAC = getClientMacAddress();
const TOPIC_CLIENT_ID = `${CLIENT_MAC}$normal`;

const VIDAA_KEYS = {
  power: 'KEY_POWER',
  source: 'KEY_SOURCES',
  menu: 'KEY_MENU',
  info: 'KEY_INFO',
  guide: 'KEY_EPG',
  up: 'KEY_UP',
  down: 'KEY_DOWN',
  left: 'KEY_LEFT',
  right: 'KEY_RIGHT',
  ok: 'KEY_OK',
  back: 'KEY_RETURNS',
  home: 'KEY_HOME',
  exit: 'KEY_EXIT',
  volUp: 'KEY_VOLUMEUP',
  volDown: 'KEY_VOLUMEDOWN',
  mute: 'KEY_MUTE',
  chUp: 'KEY_CHANNELUP',
  chDown: 'KEY_CHANNELDOWN',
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
  rewind: 'KEY_BACK',
  fastForward: 'KEY_FORWARDS',
};

// تطبيقات VIDAA الافتراضية المعتمدة في بروتوكول pyvidaa / RemoteNOW
const VIDAA_BUILTIN_APPS = {
  netflix: { appId: '1', name: 'Netflix', url: 'netflix' },
  primeVideo: { appId: '2', name: 'Prime Video', url: 'amazon' },
  youtube: { appId: '3', name: 'YouTube', url: 'youtube' },
};

class VidaaMqttDriver extends EventEmitter {
  constructor(device) {
    super();
    this.device = { ...device };
    this.state = 'disconnected';
    this.lastError = null;
    this.mqtt = null;
    this.installedApps = [];
    this._appsWaitResolve = null;
    this._pinResolve = null;
    this._justPairedUntil = 0;
    this._wakeReconnectTimer = null;
  }

  _setState(state, error = null) {
    this.state = state;
    this.lastError = error;
    this.emit('state', { state, error });
  }

  async connect() {
    this.disconnect();
    this._setState('connecting');
    logVidaa(`CONNECT start ip=${this.device.ip} isPaired=${Boolean(this.device.isPaired)} topicId=${TOPIC_CLIENT_ID}`);

    // تحديث بيانات الشاشة وعنوان الـ MAC في الخلفية لدعم التشغيل عبر Wake-on-LAN
    fetchVidaaXmlMetadata(this.device.ip).then((meta) => {
      if (!meta) return;
      let changed = false;
      if (meta.macWifi && this.device.macAddress !== meta.macWifi) {
        this.device.macAddress = meta.macWifi;
        changed = true;
      }
      if (meta.macEth && this.device.altMacAddress !== meta.macEth) {
        this.device.altMacAddress = meta.macEth;
        changed = true;
      }
      if (meta.modelName && !this.device.modelName) {
        this.device.modelName = meta.modelName;
        changed = true;
      }
      if (
        !this.device.userRenamed &&
        meta.friendlyName &&
        this.device.name.startsWith('شاشة توشيبا VIDAA (')
      ) {
        this.device.name = `شاشة توشيبا ${meta.friendlyName}`;
        changed = true;
      }
      if (meta.upnpRenderingControlUrl && !this.device.upnpRenderingControlUrl) {
        this.device.upnpRenderingControlUrl = meta.upnpRenderingControlUrl;
        this.device.upnpAvTransportUrl = meta.upnpAvTransportUrl;
        changed = true;
      }
      if (changed) {
        this.emit('deviceUpdated', this.device);
      }
    });

    let connected = await this._tryMqtt(true);
    if (!connected) {
      connected = await this._tryMqtt(false);
    }

    if (!connected) {
      logVidaa(`CONNECT failed (TV unreachable/standby) ip=${this.device.ip}`);
      this._setState(
        'error',
        `الشاشة حالياً مغلقة أو في وضع الاستعداد (${this.device.ip}). اضغط زر الطاقة الأحمر (⏻) لتشغيلها عبر الواي فاي، أو افتحها واضغط إعادة المحاولة.`
      );
      return;
    }

    logVidaa(`MQTT connected ip=${this.device.ip}`);

    this.mqtt.on('error', (err) => {
      logVidaa(`MQTT ERROR: ${err?.message || err}`);
      if (this.state === 'connected' || this.state === 'awaitingPin') {
        this._setState('disconnected');
      }
    });

    this.mqtt.on('close', () => {
      logVidaa('MQTT CLOSED');
      if (this.state === 'connected' || this.state === 'awaitingPin') {
        this._setState('disconnected');
      }
    });

    this.mqtt.on('message', (topic, payload, meta) => {
      // تجاهل الرسائل المخزنة القديمة (MQTT Retained) حتى لا تعيد فتح حالة قديمة
      if (meta?.retain) {
        logVidaa(`SKIP RETAINED ${topic} => ${payload}`);
        return;
      }

      logVidaa(`IN  ${topic} => ${payload}`);

      // إشعار إغلاق الشاشة / دخول وضع الاستعداد
      if (topic.endsWith('/platform_service/actions/tvsleep')) {
        logVidaa('TV entered standby (tvsleep)');
        this.disconnect();
        return;
      }

      // 1. الشاشة تطلب الاقتران وتعرض كود 4 أرقام الآن!
      if (topic.endsWith('/ui_service/data/authentication')) {
        if (Date.now() < this._justPairedUntil) {
          logVidaa('Ignored transient authentication push immediately after PIN accept');
          return;
        }
        this.device.isPaired = false;
        this.emit('deviceUpdated', this.device);
        this._setState('awaitingPin');
        return;
      }

      // 2. رد الشاشة على كود الـ 4 أرقام
      if (topic.endsWith('/ui_service/data/authenticationcode')) {
        let parsed = null;
        try {
          parsed = JSON.parse(payload);
        } catch (_) {}

        const ok = parsed?.result === 1 || /"result"\s*:\s*1\b/.test(payload);
        if (this._pinResolve) {
          const resolveFn = this._pinResolve;
          this._pinResolve = null;
          resolveFn({ ok, info: parsed?.info || payload, result: parsed?.result });
        }

        if (ok) {
          logVidaa('PIN ACCEPTED (result === 1)! Closing TV PIN dialog & persisting pairing.');
          this._justPairedUntil = Date.now() + 2500;
          this.device.isPaired = true;
          this.emit('deviceUpdated', this.device);
          this._setState('connected');

          // هام جداً في بروتوكول VIDAA (pyvidaa):
          // 1) إغلاق نافذة الكود على شاشة التلفزيون عبر authenticationcodeclose
          // 2) طلب التوكن إن وجد عبر gettoken
          // 3) عدم إرسال gettvstate إطلاقاً بعد قبول الكود لأن إصدارات VIDAA قبل 3000 تعيد فتح نافذة كود جديد عند استلام gettvstate!
          const closeTopic = `/remoteapp/tv/ui_service/${TOPIC_CLIENT_ID}/actions/authenticationcodeclose`;
          logVidaa(`OUT ${closeTopic}`);
          this.mqtt?.publish(closeTopic, '');

          const tokenTopic = `/remoteapp/tv/platform_service/${TOPIC_CLIENT_ID}/data/gettoken`;
          const tokenBody = JSON.stringify({ refreshtoken: '' });
          logVidaa(`OUT ${tokenTopic} => ${tokenBody}`);
          this.mqtt?.publish(tokenTopic, tokenBody);
        }
        return;
      }

      // 3. استلام توكن الجلسة (للموديلات الأحدث التي تصدر accesstoken)
      if (topic.includes('/platform_service/data/tokenissuance')) {
        try {
          const tok = JSON.parse(payload);
          if (tok?.accesstoken) {
            logVidaa('Token received from tokenissuance');
            this.device.pairingToken = tok.accesstoken;
            this.device.refreshToken = tok.refreshtoken || this.device.refreshToken;
            this.device.isPaired = true;
            this.emit('deviceUpdated', this.device);
          }
        } catch (_) {}
        return;
      }

      // 4. حفظ قائمة التطبيقات المثبتة على شاشة توشيبا VIDAA لتشغيلها بالمعرف الأصلي
      if (topic.endsWith('/ui_service/data/applist')) {
        try {
          const parsedApps = JSON.parse(payload);
          const arr = Array.isArray(parsedApps) ? parsedApps : parsedApps?.applist;
          if (Array.isArray(arr)) {
            this.installedApps = arr;
            logVidaa(`Loaded ${arr.length} installed apps from VIDAA TV`);
          }
        } catch (_) {}
        if (this._appsWaitResolve) {
          const r = this._appsWaitResolve;
          this._appsWaitResolve = null;
          r(this.installedApps);
        }
        return;
      }

      // 5. استلام حالة خاصة بمعرفنا (وليس broadcast عام)
      if (
        !topic.includes('/broadcast/') &&
        (topic.endsWith('/ui_service/data/statetype') || topic.endsWith('/ui_service/data/sourcelist'))
      ) {
        let parsed = null;
        try {
          parsed = JSON.parse(payload);
        } catch (_) {}
        if (parsed?.statetype === 'authentication' || parsed?.statetype === 'authenticationcode') {
          this.device.isPaired = false;
          this.emit('deviceUpdated', this.device);
          this._setState('awaitingPin');
          return;
        }
        if (!this.device.isPaired) {
          this.device.isPaired = true;
          this.emit('deviceUpdated', this.device);
        }
        if (this.state !== 'connected') {
          this._setState('connected');
        }
      }
    });

    // الاشتراك في قنوات الردود الخاصة بمعرف الـ MAC$normal
    this.mqtt.subscribe(`/remoteapp/mobile/${TOPIC_CLIENT_ID}/#`);
    this.mqtt.subscribe(`/remoteapp/mobile/${CLIENT_MAC}/#`);
    this.mqtt.subscribe('/remoteapp/mobile/broadcast/#');

    await new Promise((r) => setTimeout(r, 180));

    // هام جداً (من مواصفة pyvidaa الرسمية لشاشات VIDAA ذات transport_protocol < 3000 مثل توشيبا 55M5303EXT):
    // لا نرسل gettvstate أبداً إذا كانت الشاشة مقترنة بالفعل (isPaired === true)، لأن gettvstate يعيد إظهار نافذة PIN على الشاشة!
    // إذا كانت الشاشة غير مقترنة فقط (!isPaired) نرسل gettvstate مرة واحدة لإظهار كود الـ 4 أرقام على التلفزيون.
    this._setState('connected');
    if (!this.device.isPaired) {
      const stateTopic = `/remoteapp/tv/ui_service/${TOPIC_CLIENT_ID}/actions/gettvstate`;
      logVidaa(`OUT (initial pairing trigger) ${stateTopic}`);
      this.mqtt.publish(stateTopic, '');
    } else {
      logVidaa('Device already paired — skipping gettvstate to avoid re-triggering PIN popup.');
    }
  }

  async _tryMqtt(useTls) {
    // معرف جلسة الـ MQTT يجب أن يكون فريداً في كل اتصال حتى لا يطرد البروكر الجلسة، بينما TOPIC_CLIENT_ID يبقى ثابتاً دائماً
    const sessionClientId = `pyvidaa_${crypto.randomUUID().replace(/-/g, '').slice(0, 10)}`;
    const password = this.device.pairingToken || 'multimqttservice';
    const client = new LiteMqttClient({
      host: this.device.ip,
      port: this.device.port || 36669,
      clientId: sessionClientId,
      username: 'hisenseservice',
      password,
      useTls,
    });
    client.on('error', () => {});
    try {
      await client.connect(4000);
      this.mqtt = client;
      return true;
    } catch (_) {
      client.close();
      // إذا كان هناك pairingToken قديم مرفوض، نعيد المحاولة بكلمة السر الثابتة multimqttservice
      if (this.device.pairingToken) {
        const fallbackClient = new LiteMqttClient({
          host: this.device.ip,
          port: this.device.port || 36669,
          clientId: sessionClientId,
          username: 'hisenseservice',
          password: 'multimqttservice',
          useTls,
        });
        fallbackClient.on('error', () => {});
        try {
          await fallbackClient.connect(4000);
          this.device.pairingToken = undefined;
          this.mqtt = fallbackClient;
          return true;
        } catch (_) {
          fallbackClient.close();
        }
      }
      return false;
    }
  }

  async requestNewPin() {
    logVidaa('requestNewPin() called by user');
    this.device.isPaired = false;
    this.emit('deviceUpdated', this.device);
    if (!this.mqtt?.connected) {
      await this.connect();
      return;
    }
    this.mqtt.publish(`/remoteapp/tv/ui_service/${TOPIC_CLIENT_ID}/actions/authenticationcodeclose`, '');
    await new Promise((r) => setTimeout(r, 150));
    const stateTopic = `/remoteapp/tv/ui_service/${TOPIC_CLIENT_ID}/actions/gettvstate`;
    logVidaa(`OUT (refresh PIN) ${stateTopic}`);
    this.mqtt.publish(stateTopic, '');
    this._setState('awaitingPin');
  }

  async submitPairingPin(pin) {
    logVidaa(`submitPairingPin("${pin}") mqttConnected=${Boolean(this.mqtt?.connected)} state=${this.state}`);
    if (!this.mqtt?.connected) {
      this.device.isPaired = false;
      await this.connect();
      this._setState(
        'awaitingPin',
        'كان الاتصال مقطوعاً وتم إظهار كود جديد من 4 أرقام على التلفزيون الآن — اكتب الكود الجديد الظاهر أمامك.'
      );
      return;
    }

    const clean = normalizeDigits(pin);
    if (!/^\d{4}$/.test(clean)) {
      this._setState('awaitingPin', 'يرجى إدخال الـ 4 أرقام الظاهرة حالياً على شاشة التلفزيون.');
      return;
    }

    const sendCodeAttempt = (val) =>
      new Promise((resolve) => {
        const timer = setTimeout(() => {
          if (this._pinResolve) {
            this._pinResolve = null;
            resolve({ ok: false, timeout: true });
          }
        }, 5000);

        this._pinResolve = (res) => {
          clearTimeout(timer);
          resolve(res);
        };

        const body = JSON.stringify({ authNum: val });
        const authTopic = `/remoteapp/tv/ui_service/${TOPIC_CLIENT_ID}/actions/authenticationcode`;
        logVidaa(`OUT ${authTopic} => ${body} (typeof=${typeof val})`);
        this.mqtt.publish(authTopic, body);
      });

    // حاسم جداً في نظام VIDAA OS (توشيبا / هايسنس):
    // مكتبة cJSON داخل الشاشة تقرأ item->valueint كرقم صحيح Integer وليس نصاً!
    // عندما كان يُرسل كنص ("1234") كانت cJSON ترجع valueint = 0 وترفض كل الأكواد بـ Wrong authNum!!
    const pinInt = parseInt(clean, 10);
    let response = await sendCodeAttempt(pinInt);

    // احتياط إضافي فقط لو بدأ الكود بصفر (مثل 0123) ولم يقبله كرقم في إصدار مختلف
    if (!response.ok && !response.timeout && clean.startsWith('0')) {
      logVidaa('Retrying leading-zero PIN as string fallback');
      response = await sendCodeAttempt(clean);
    }

    if (response.ok) {
      return;
    }

    if (response.timeout) {
      logVidaa('PIN attempt timed out -> requesting fresh PIN');
      this._setState(
        'awaitingPin',
        'انتهت مهلة الكود السابق على الشاشة. تم إظهار كود جديد من 4 أرقام على التلفزيون الآن!'
      );
      this.mqtt?.publish(`/remoteapp/tv/ui_service/${TOPIC_CLIENT_ID}/actions/gettvstate`, '');
      return;
    }

    logVidaa(`PIN rejected by TV: ${JSON.stringify(response)}`);
    this._setState(
      'awaitingPin',
      'رفضت الشاشة هذا الكود (قد تكون مهلة الكود الظاهر انتهت). اضغط "🔄 كود جديد" بالأسفل لإظهار رقم جديد على التلفزيون واكتبه فوراً.'
    );
  }

  async _wakeTvViaWol() {
    const macs = new Set();
    if (this.device.macAddress) macs.add(this.device.macAddress);
    if (this.device.altMacAddress) macs.add(this.device.altMacAddress);

    logVidaa(`Sending Wake-on-LAN to MACs: ${[...macs].join(', ')}`);
    for (const mac of macs) {
      await wakeUp(mac, this.device.ip);
    }

    // محاولة إعادة الاتصال تلقائياً أثناء إقلاع الشاشة (حتى 28 ثانية)
    clearInterval(this._wakeReconnectTimer);
    let tries = 0;
    this._wakeReconnectTimer = setInterval(async () => {
      tries++;
      if (this.mqtt?.connected || tries > 10) {
        clearInterval(this._wakeReconnectTimer);
        return;
      }
      const ok = await this._tryMqtt(true);
      if (ok) {
        clearInterval(this._wakeReconnectTimer);
        this.connect();
      }
    }, 2800);
  }

  async sendKey(key) {
    // تشغيل الشاشة وهي مغلقة عبر Wake-on-LAN!
    if (key === 'power' && (!this.mqtt?.connected || this.state !== 'connected')) {
      if (this.device.macAddress || this.device.altMacAddress) {
        this._setState('connecting');
        await this._wakeTvViaWol();
        return;
      }
    }

    if (!this.mqtt?.connected) {
      await this.connect();
      if (!this.mqtt?.connected || this.state === 'awaitingPin') return;
    }

    if (this.state === 'awaitingPin') {
      this.mqtt.publish(`/remoteapp/tv/ui_service/${TOPIC_CLIENT_ID}/actions/gettvstate`, '');
      return;
    }

    const code = VIDAA_KEYS[key] || 'KEY_OK';
    const topic = `/remoteapp/tv/remote_service/${TOPIC_CLIENT_ID}/actions/sendkey`;
    logVidaa(`OUT ${topic} => ${code}`);
    this.mqtt.publish(topic, code);
  }

  async sendText(text) {
    if (!this.mqtt?.connected || this.state === 'awaitingPin') return;
    const topic = `/remoteapp/tv/remote_service/${TOPIC_CLIENT_ID}/actions/input`;
    for (const ch of String(text || '')) {
      let token = `Lit_${ch}`;
      if (ch === ' ') token = 'Lit_SPACE';
      else if (ch === '\n') token = 'Lit_ENTER';
      else if (ch === '\b') token = 'Lit_BACKSPACE';
      this.mqtt.publish(topic, token);
      await new Promise((r) => setTimeout(r, 160));
    }
  }

  async _ensureInstalledApps() {
    if (this.installedApps.length > 0 || !this.mqtt?.connected) return this.installedApps;
    return new Promise((resolve) => {
      const timer = setTimeout(() => {
        if (this._appsWaitResolve) {
          this._appsWaitResolve = null;
          resolve(this.installedApps);
        }
      }, 850);
      this._appsWaitResolve = (apps) => {
        clearTimeout(timer);
        resolve(apps);
      };
      this.mqtt.publish(`/remoteapp/tv/ui_service/${TOPIC_CLIENT_ID}/actions/applist`, '');
    });
  }

  async launchApp(appKey) {
    if (!this.mqtt?.connected) {
      await this.connect();
      if (!this.mqtt?.connected || this.state === 'awaitingPin') return;
    }

    const appCatalog = {
      youtube: { key: 'KEY_YOUTUBE', keywords: ['youtube'], url: 'https://www.youtube.com/tv' },
      netflix: { key: 'KEY_NETFLIX', keywords: ['netflix'], url: 'https://www.netflix.com' },
      primeVideo: { key: 'KEY_PRIME', keywords: ['prime', 'amazon'], url: 'https://www.primevideo.com' },
      shahid: { keywords: ['shahid', 'شاهد'], url: 'https://shahid.mbc.net' },
      watchit: { keywords: ['watch it', 'watchit', 'واتش'], url: 'https://www.watchit.com' },
      osnplus: { keywords: ['osn', 'wavo'], url: 'https://osnplus.com' },
      yangoplay: { keywords: ['yango', 'يانغو'], url: 'https://play.yango.com' },
      browser: { keywords: ['browser', 'internet', 'hisensebrowser', 'متصفح'], url: 'https://www.google.com' },
    };

    const meta = appCatalog[appKey];
    if (!meta) return;

    // 1. البحث في قائمة التطبيقات المثبتة فعلياً على شاشة توشيبا (applist) لتشغيل التطبيق الأصلي مباشرة
    await this._ensureInstalledApps();
    if (this.installedApps.length > 0) {
      const found = this.installedApps.find((item) => {
        const nm = String(item.name || '').toLowerCase();
        const u = String(item.url || '').toLowerCase();
        return meta.keywords.some((kw) => nm.includes(kw) || u.includes(kw));
      });
      if (found) {
        const launchPayload = JSON.stringify({
          appId: found.appId,
          name: found.name,
          url: found.url,
        });
        logVidaa(`OUT launchapp (from applist) => ${launchPayload}`);
        this.mqtt.publish(
          `/remoteapp/tv/ui_service/${TOPIC_CLIENT_ID}/actions/launchapp`,
          launchPayload
        );
        return;
      }
    }

    // 2. إذا كان من التطبيقات المدمجة في VIDAA (Netflix / YouTube / Prime Video)
    if (VIDAA_BUILTIN_APPS[appKey]) {
      this.mqtt.publish(
        `/remoteapp/tv/ui_service/${TOPIC_CLIENT_ID}/actions/launchapp`,
        JSON.stringify(VIDAA_BUILTIN_APPS[appKey])
      );
      if (meta.key) {
        this.mqtt.publish(
          `/remoteapp/tv/remote_service/${TOPIC_CLIENT_ID}/actions/sendkey`,
          meta.key
        );
      }
      return;
    }

    // 3. التشغيل المباشر بالرابط الرسمي عبر مشغل تطبيقات VIDAA
    this.mqtt.publish(
      `/remoteapp/tv/ui_service/${TOPIC_CLIENT_ID}/actions/launchapp`,
      JSON.stringify({
        name: appKey,
        urlType: 37,
        storeType: 0,
        url: meta.url,
      })
    );
  }

  disconnect() {
    clearInterval(this._wakeReconnectTimer);
    this._pinResolve = null;
    this._appsWaitResolve = null;
    if (this.mqtt) {
      this.mqtt.close();
      this.mqtt = null;
    }
    if (this.state !== 'disconnected') this._setState('disconnected');
  }
}

module.exports = {
  VidaaMqttDriver,
  fetchVidaaXmlMetadata,
  CLIENT_MAC,
  TOPIC_CLIENT_ID,
};
