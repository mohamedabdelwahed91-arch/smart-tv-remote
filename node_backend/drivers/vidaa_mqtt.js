'use strict';

const fs = require('fs');
const os = require('os');
const net = require('net');
const path = require('path');
const http = require('http');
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
 * في شاشات TOSHIBA 55U5965 (Platform 1.0 / transport_protocol=1001) يجب تطابق
 * معرف اتصال الـ MQTT (clientId) مع معرف المسار (<MAC>$normal).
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

function httpGetText(url, timeout = 1800) {
  return new Promise((resolve) => {
    const req = http.get(url, { timeout }, (res) => {
      if (res.statusCode !== 200) {
        res.resume();
        return resolve(null);
      }
      let body = '';
      res.on('data', (c) => (body += c));
      res.on('end', () => resolve({ body, headers: res.headers }));
    });
    req.on('error', () => resolve(null));
    req.on('timeout', () => {
      req.destroy();
      resolve(null);
    });
  });
}

/**
 * جلب البيانات الكاملة لشاشة توشيبا VIDAA من منفذي UPnP 38400 و DIAL 56790
 */
async function fetchVidaaXmlMetadata(ip) {
  const [upnp, dial] = await Promise.all([
    httpGetText(`http://${ip}:38400/MediaServer/rendererdevicedesc.xml`, 1800),
    httpGetText(`http://${ip}:56790/dd.xml`, 1500),
  ]);

  if (!upnp && !dial) return null;

  const xml = upnp?.body || '';
  const dialXml = dial?.body || '';

  const friendlyMatch =
    /<friendlyName>([^<]+)<\/friendlyName>/i.exec(dialXml) ||
    /<friendlyName>([^<]+)<\/friendlyName>/i.exec(xml);
  const dialModelMatch = /<modelName>([^<]+)<\/modelName>/i.exec(dialXml);
  const boardModelMatch = /model_name=([^\r\n<]+)/i.exec(xml);
  const wifiMacMatch =
    /macWifi=([0-9a-fA-F]{12})/i.exec(xml) ||
    /mac=([0-9a-fA-F:]{17})/i.exec(xml);
  const ethMacMatch =
    /macEthernet=([0-9a-fA-F]{12})/i.exec(xml) ||
    /\bmac=([0-9a-fA-F]{12})/i.exec(xml);
  const protoMatch = /transport_protocol=(\d+)/i.exec(xml);

  const dialAppsHeader = dial?.headers?.['application-url'];
  const dialAppsUrl = dialAppsHeader
    ? dialAppsHeader.endsWith('/')
      ? dialAppsHeader
      : `${dialAppsHeader}/`
    : dial
    ? `http://${ip}:56789/apps/`
    : null;

  const retailModel = dialModelMatch ? dialModelMatch[1].trim() : null;
  const boardModel = boardModelMatch ? boardModelMatch[1].trim() : null;

  return {
    friendlyName: friendlyMatch ? friendlyMatch[1].trim() : null,
    macWifi: wifiMacMatch ? formatRawMac(wifiMacMatch[1]) : null,
    macEth: ethMacMatch ? formatRawMac(ethMacMatch[1]) : null,
    modelName: retailModel || boardModel,
    boardModel,
    transportProtocol: protoMatch ? Number(protoMatch[1]) : null,
    upnpRenderingControlUrl: `http://${ip}:38400/upnp/control/mingusrcr`,
    upnpAvTransportUrl: `http://${ip}:38400/upnp/control/mingusavtr`,
    dialAppsUrl,
  };
}

/**
 * استدعاء UPnP SOAP مباشر على منفذ 38400 (يعمل فوراً بدون أي اقتران PIN!)
 */
function sendUpnpSoap(controlUrl, serviceType, action, innerXml) {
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
          port: u.port || 38400,
          path: u.pathname + u.search,
          method: 'POST',
          timeout: 2000,
          headers: {
            'Content-Type': 'text/xml; charset="utf-8"',
            'Content-Length': Buffer.byteLength(envelope, 'utf8'),
            SOAPAction: `"${serviceType}#${action}"`,
          },
        },
        (res) => {
          let body = '';
          res.on('data', (c) => (body += c));
          res.on('end', () => resolve({ ok: res.statusCode === 200, status: res.statusCode, body }));
        }
      );
      req.on('error', () => resolve({ ok: false, status: 0, body: '' }));
      req.on('timeout', () => {
        req.destroy();
        resolve({ ok: false, status: 0, body: '' });
      });
      req.write(envelope);
      req.end();
    } catch (_) {
      resolve({ ok: false, status: 0, body: '' });
    }
  });
}

/**
 * تشغيل التطبيقات مباشرة عبر بروتوكول DIAL REST API على منفذ 56789 (بدون أي اقتران PIN!)
 */
function launchViaDialRest(ip, dialBaseUrl, dialAppName, extraHeaders = {}, payload = '') {
  const base = dialBaseUrl || `http://${ip}:56789/apps/`;
  const targetUrl = `${base.replace(/\/+$/, '')}/${dialAppName}`;

  return new Promise((resolve) => {
    try {
      const u = new URL(targetUrl);
      const bodyBuf = Buffer.from(payload, 'utf8');
      const req = http.request(
        {
          hostname: u.hostname,
          port: u.port || 56789,
          path: u.pathname + u.search,
          method: 'POST',
          timeout: 2500,
          headers: {
            'Content-Type': 'text/plain; charset="utf-8"',
            'Content-Length': bodyBuf.length,
            ...extraHeaders,
          },
        },
        (res) => {
          res.resume();
          resolve(res.statusCode >= 200 && res.statusCode < 300);
        }
      );
      req.on('error', () => resolve(false));
      req.on('timeout', () => {
        req.destroy();
        resolve(false);
      });
      if (bodyBuf.length > 0) req.write(bodyBuf);
      req.end();
    } catch (_) {
      resolve(false);
    }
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
  subtitle: 'KEY_SUBTITLE',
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

const VIDAA_SOURCE_IDS = {
  tv: { sourceid: '0', sourcename: 'TV' },
  av: { sourceid: '1', sourcename: 'AV' },
  hdmi1: { sourceid: '3', sourcename: 'HDMI 1' },
  hdmi2: { sourceid: '4', sourcename: 'HDMI 2' },
  hdmi3: { sourceid: '5', sourcename: 'HDMI 3' },
  hdmi4: { sourceid: '6', sourcename: 'HDMI 4' },
};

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
    this.currentVolume = null;
    this.currentMuted = false;
    this._appsWaitResolve = null;
    this._pinResolve = null;
    this._pinDialogOpenOnTv = false;
    this._justPairedUntil = 0;
    this._wakeReconnectTimer = null;
  }

  _setState(state, error = null) {
    this.state = state;
    this.lastError = error;
    this.emit('state', { state, error });
  }

  _rcUrl() {
    return (
      this.device.upnpRenderingControlUrl ||
      `http://${this.device.ip}:38400/upnp/control/mingusrcr`
    );
  }

  _avtUrl() {
    return (
      this.device.upnpAvTransportUrl ||
      `http://${this.device.ip}:38400/upnp/control/mingusavtr`
    );
  }

  async connect() {
    this.disconnect();
    this._setState('connecting');
    logVidaa(
      `CONNECT start ip=${this.device.ip} isPaired=${Boolean(this.device.isPaired)} clientId=${TOPIC_CLIENT_ID}`
    );

    // جلب البيانات الكاملة من 38400 و 56790 + قراءة مستوى الصوت الحالي في الخلفية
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
      if (meta.modelName && this.device.modelName !== meta.modelName) {
        this.device.modelName = meta.modelName;
        changed = true;
      }
      if (meta.dialAppsUrl && this.device.dialAppsUrl !== meta.dialAppsUrl) {
        this.device.dialAppsUrl = meta.dialAppsUrl;
        changed = true;
      }
      if (
        !this.device.userRenamed &&
        meta.friendlyName &&
        (this.device.name.startsWith('شاشة توشيبا VIDAA (') ||
          this.device.name === `شاشة توشيبا ${meta.friendlyName}`) &&
        meta.modelName
      ) {
        const pretty = `توشيبا ${meta.modelName} (${meta.friendlyName})`;
        if (this.device.name !== pretty) {
          this.device.name = pretty;
          changed = true;
        }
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

    this.getUpnpVolume().catch(() => {});

    let connected = await this._tryMqtt(true);
    if (!connected) {
      connected = await this._tryMqtt(false);
    }

    if (!connected) {
      logVidaa(`CONNECT failed (TV unreachable/standby) ip=${this.device.ip}`);
      this._setState(
        'error',
        `الشاشة حالياً مغلقة أو في وضع الاستعداد (${this.device.ip}). اضغط زر الطاقة الأحمر (⏻) لتشغيلها عبر الواي فاي.`
      );
      return;
    }

    logVidaa(`MQTT connected over TLSv1.2 ip=${this.device.ip}`);

    this.mqtt.on('error', (err) => {
      logVidaa(`MQTT ERROR: ${err?.message || err}`);
      if (this.state === 'connected' || this.state === 'awaitingPin') {
        this._setState('disconnected');
      }
    });

    this.mqtt.on('close', () => {
      logVidaa('MQTT CLOSED');
      this._pinDialogOpenOnTv = false;
      if (this.state === 'connected' || this.state === 'awaitingPin') {
        this._setState('disconnected');
      }
    });

    this.mqtt.on('message', (topic, payload, meta) => {
      if (meta?.retain) {
        logVidaa(`SKIP RETAINED ${topic} => ${payload}`);
        return;
      }

      logVidaa(`IN  ${topic} => ${payload}`);

      // إشعار دخول الشاشة وضع الاستعداد
      if (topic.endsWith('/platform_service/actions/tvsleep')) {
        logVidaa('TV entered standby (tvsleep)');
        this.disconnect();
        return;
      }

      // تحديث مستوى الصوت من البث المباشر للشاشة
      if (topic.includes('volumechange') || topic.endsWith('/ui_service/volume')) {
        try {
          const vObj = JSON.parse(payload);
          if (typeof vObj?.volume_value === 'number') {
            if (vObj.volume_type === 2) {
              this.currentMuted = vObj.volume_value === 1;
            } else {
              this.currentVolume = vObj.volume_value;
            }
          }
        } catch (_) {}
        return;
      }

      // 1. الشاشة تعرض كود الـ 4 أرقام الآن
      if (topic.endsWith('/ui_service/data/authentication')) {
        if (Date.now() < this._justPairedUntil) {
          logVidaa('Ignored transient authentication push right after PIN accept');
          return;
        }
        this._pinDialogOpenOnTv = true;
        this.device.isPaired = false;
        this.emit('deviceUpdated', this.device);
        this._setState('awaitingPin');
        return;
      }

      // إشعار إغلاق/انتهاء مهلة نافذة الكود على شاشة التلفزيون (بعد ~30 ثانية)
      if (topic.endsWith('/ui_service/data/authenticationcodeclose')) {
        this._pinDialogOpenOnTv = false;
        if (!this.device.isPaired && this.state === 'awaitingPin') {
          this._setState(
            'awaitingPin',
            'اختفت نافذة الكود من على التلفزيون (انتهت مهلة الـ 30 ثانية). اضغط "🔄 كود جديد" بالأسفل لإظهار رقم جديد واكتبه فوراً.'
          );
        }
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
          logVidaa('PIN ACCEPTED (result === 1)! Pairing complete.');
          this._pinDialogOpenOnTv = false;
          this._justPairedUntil = Date.now() + 3000;
          this.device.isPaired = true;
          this.emit('deviceUpdated', this.device);
          this._setState('connected');

          // إغلاق مربع الكود على شاشة التلفزيون وطلب التوكن إن وجد دون إرسال gettvstate
          this.mqtt?.publish(
            `/remoteapp/tv/ui_service/${TOPIC_CLIENT_ID}/actions/authenticationcodeclose`,
            ''
          );
          this.mqtt?.publish(
            `/remoteapp/tv/platform_service/${TOPIC_CLIENT_ID}/data/gettoken`,
            JSON.stringify({ refreshtoken: '' })
          );
        }
        return;
      }

      // 3. استلام التوكن (إن أصدرته الشاشة)
      if (topic.includes('/platform_service/data/tokenissuance')) {
        try {
          const tok = JSON.parse(payload);
          if (tok?.accesstoken) {
            this.device.pairingToken = tok.accesstoken;
            this.device.isPaired = true;
            this.emit('deviceUpdated', this.device);
          }
        } catch (_) {}
        return;
      }

      // 4. حفظ قائمة التطبيقات المثبتة
      if (topic.endsWith('/ui_service/data/applist')) {
        try {
          const parsedApps = JSON.parse(payload);
          const arr = Array.isArray(parsedApps) ? parsedApps : parsedApps?.applist;
          if (Array.isArray(arr)) {
            this.installedApps = arr;
          }
        } catch (_) {}
        if (this._appsWaitResolve) {
          const r = this._appsWaitResolve;
          this._appsWaitResolve = null;
          r(this.installedApps);
        }
        return;
      }

      // 5. حالة الواجهة (/ui_service/state أو /ui_service/data/statetype)
      if (
        !topic.includes('/broadcast/') &&
        (topic.endsWith('/ui_service/state') ||
          topic.endsWith('/ui_service/data/statetype') ||
          topic.endsWith('/ui_service/data/sourcelist'))
      ) {
        let parsed = null;
        try {
          parsed = JSON.parse(payload);
        } catch (_) {}
        if (parsed?.statetype === 'authentication' || parsed?.statetype === 'authenticationcode') {
          this._pinDialogOpenOnTv = true;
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

    // الاشتراك في جميع مسارات RemoteNOW القياسية لشاشة TOSHIBA 55U5965
    this.mqtt.subscribe(`/remoteapp/mobile/${TOPIC_CLIENT_ID}/ui_service/state`);
    this.mqtt.subscribe(`/remoteapp/mobile/${TOPIC_CLIENT_ID}/#`);
    this.mqtt.subscribe('/remoteapp/mobile/broadcast/ui_service/state');
    this.mqtt.subscribe('/remoteapp/mobile/broadcast/#');

    await new Promise((r) => setTimeout(r, 180));

    this._setState('connected');
    if (!this.device.isPaired && !this._pinDialogOpenOnTv) {
      const stateTopic = `/remoteapp/tv/ui_service/${TOPIC_CLIENT_ID}/actions/gettvstate`;
      logVidaa(`OUT (initial pairing trigger) ${stateTopic}`);
      this.mqtt.publish(stateTopic, '');
    }
  }

  async _tryMqtt(useTls) {
    // مطابقة clientId في حزمة MQTT CONNECT مع TOPIC_CLIENT_ID (<MAC>$normal) تماماً كما في RemoteNOW
    const password = this.device.pairingToken || 'multimqttservice';
    const client = new LiteMqttClient({
      host: this.device.ip,
      port: this.device.port || 36669,
      clientId: TOPIC_CLIENT_ID,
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
    // إذا كانت هناك نافذة كود سابقة على الشاشة نغلقها أولاً وننتظر قليلاً حتى لا ترسل الشاشة authenticationcodetoast
    if (this._pinDialogOpenOnTv) {
      this.mqtt.publish(
        `/remoteapp/tv/ui_service/${TOPIC_CLIENT_ID}/actions/authenticationcodeclose`,
        ''
      );
      this._pinDialogOpenOnTv = false;
      await new Promise((r) => setTimeout(r, 450));
    }
    const stateTopic = `/remoteapp/tv/ui_service/${TOPIC_CLIENT_ID}/actions/gettvstate`;
    logVidaa(`OUT (refresh PIN) ${stateTopic}`);
    this.mqtt.publish(stateTopic, '');
    this._setState('awaitingPin');
  }

  async submitPairingPin(pin) {
    logVidaa(
      `submitPairingPin("${pin}") mqttConnected=${Boolean(this.mqtt?.connected)} state=${this.state}`
    );
    if (!this.mqtt?.connected) {
      this.device.isPaired = false;
      await this.connect();
      this._setState(
        'awaitingPin',
        'تم تجديد الاتصال وإظهار كود جديد من 4 أرقام على شاشة التلفزيون الآن — اكتب الكود الجديد الظاهر أمامك.'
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
        }, 4500);

        this._pinResolve = (res) => {
          clearTimeout(timer);
          resolve(res);
        };

        const body = JSON.stringify({ authNum: val });
        const authTopic = `/remoteapp/tv/ui_service/${TOPIC_CLIENT_ID}/actions/authenticationcode`;
        logVidaa(`OUT ${authTopic} => ${body} (typeof=${typeof val})`);
        this.mqtt.publish(authTopic, body);
      });

    // 1) المحاولة الأولى: كنص String {"authNum":"XXXX"} وفق مواصفة TOSHIBA 55U5965 (Platform 1.0 / protocol 1001)
    let response = await sendCodeAttempt(String(clean));

    // 2) المحاولة الثانية الفورية على نفس الكود النشط (خلال 40ms): كرقم Integer {"authNum":XXXX} لإصدارات VIDAA الأحدث
    if (!response.ok && !response.timeout) {
      await new Promise((r) => setTimeout(r, 40));
      response = await sendCodeAttempt(parseInt(clean, 10));
    }

    if (response.ok) {
      return;
    }

    if (response.timeout) {
      this._pinDialogOpenOnTv = false;
      this._setState(
        'awaitingPin',
        'انتهت مهلة الكود السابق على الشاشة. تم إظهار كود جديد من 4 أرقام على التلفزيون الآن!'
      );
      this.mqtt?.publish(`/remoteapp/tv/ui_service/${TOPIC_CLIENT_ID}/actions/gettvstate`, '');
      return;
    }

    logVidaa(`PIN rejected by TV (both string & int): ${JSON.stringify(response)}`);
    this._setState(
      'awaitingPin',
      'رفضت الشاشة الكود (قد تكون مهلة الـ 30 ثانية انتهت). اضغط "🔄 كود جديد" بالأسفل واكتب الرقم الجديد فور ظهوره.'
    );
  }

  // ---------------------------------------------------------------------------
  // التحكم الفوري بالصوت والميديا عبر UPnP SOAP منفذ 38400 (بدون أي اقتران PIN!)
  // ---------------------------------------------------------------------------
  async getUpnpVolume() {
    const res = await sendUpnpSoap(
      this._rcUrl(),
      'urn:schemas-upnp-org:service:RenderingControl:1',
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
    return this.currentVolume ?? 15;
  }

  async setExactVolume(volume) {
    const clamped = Math.max(0, Math.min(100, Math.round(Number(volume) || 0)));
    this.currentVolume = clamped;

    // 1. عبر UPnP RenderingControl منفذ 38400 (فوري بدون أي اقتران!)
    const upnpOk = await sendUpnpSoap(
      this._rcUrl(),
      'urn:schemas-upnp-org:service:RenderingControl:1',
      'SetVolume',
      `<InstanceID>0</InstanceID><Channel>Master</Channel><DesiredVolume>${clamped}</DesiredVolume>`
    );

    // 2. إذا كان MQTT مقترناً نرسل أيضاً changevolume لإظهار شريط الصوت على الشاشة
    if (this.mqtt?.connected && this.device.isPaired && this.state === 'connected') {
      this.mqtt.publish(
        `/remoteapp/tv/platform_service/${TOPIC_CLIENT_ID}/actions/changevolume`,
        String(clamped)
      );
    }
    return upnpOk.ok;
  }

  async _stepUpnpVolume(delta) {
    const base =
      this.currentVolume !== null ? this.currentVolume : await this.getUpnpVolume();
    const next = Math.max(0, Math.min(100, base + delta));
    return this.setExactVolume(next);
  }

  async _toggleUpnpMute() {
    const getRes = await sendUpnpSoap(
      this._rcUrl(),
      'urn:schemas-upnp-org:service:RenderingControl:1',
      'GetMute',
      '<InstanceID>0</InstanceID><Channel>Master</Channel>'
    );
    let currentlyMuted = this.currentMuted;
    if (getRes.ok) {
      const m = /<CurrentMute>\s*([01]|true|false)\s*<\/CurrentMute>/i.exec(getRes.body);
      if (m) currentlyMuted = m[1] === '1' || m[1].toLowerCase() === 'true';
    }
    const nextMute = currentlyMuted ? 0 : 1;
    this.currentMuted = nextMute === 1;
    const setRes = await sendUpnpSoap(
      this._rcUrl(),
      'urn:schemas-upnp-org:service:RenderingControl:1',
      'SetMute',
      `<InstanceID>0</InstanceID><Channel>Master</Channel><DesiredMute>${nextMute}</DesiredMute>`
    );
    return setRes.ok;
  }

  async _sendUpnpMediaAction(action) {
    const res = await sendUpnpSoap(
      this._avtUrl(),
      'urn:schemas-upnp-org:service:AVTransport:1',
      action,
      action === 'Play'
        ? '<InstanceID>0</InstanceID><Speed>1</Speed>'
        : '<InstanceID>0</InstanceID>'
    );
    return res.ok;
  }

  // ---------------------------------------------------------------------------
  // تغيير مداخل الشاشة (TV / HDMI 1 / HDMI 2 / HDMI 3 / AV) عبر MQTT
  // ---------------------------------------------------------------------------
  async changeSource(sourceKey) {
    const src = VIDAA_SOURCE_IDS[sourceKey];
    if (!src) return;
    if (!this.mqtt?.connected) await this.connect();
    if (!this.mqtt?.connected || this.state === 'awaitingPin') return;

    const payload = JSON.stringify(src);
    logVidaa(`OUT changesource => ${payload}`);
    this.mqtt.publish(
      `/remoteapp/tv/platform_service/${TOPIC_CLIENT_ID}/actions/changesource`,
      payload
    );
    this.mqtt.publish(
      `/remoteapp/tv/ui_service/${TOPIC_CLIENT_ID}/actions/changesource`,
      payload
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

    clearInterval(this._wakeReconnectTimer);
    let tries = 0;
    this._wakeReconnectTimer = setInterval(async () => {
      tries++;
      if (this.mqtt?.connected || tries > 10) {
        clearInterval(this._wakeReconnectTimer);
        return;
      }
      const portOpen = await new Promise((resolve) => {
        const s = net.connect({ host: this.device.ip, port: this.device.port || 36669 }, () => {
          s.destroy();
          resolve(true);
        });
        s.setTimeout(900, () => {
          s.destroy();
          resolve(false);
        });
        s.on('error', () => resolve(false));
      });
      if (portOpen) {
        clearInterval(this._wakeReconnectTimer);
        this.connect();
      }
    }, 2800);
  }

  async sendKey(key) {
    // 1. تشغيل الشاشة وهي مغلقة عبر Wake-on-LAN (مدعوم رسمياً network_wakeup=1)
    if (key === 'power' && (!this.mqtt?.connected || (this.state !== 'connected' && this.state !== 'awaitingPin'))) {
      if (this.device.macAddress || this.device.altMacAddress) {
        this._setState('connecting');
        await this._wakeTvViaWol();
        return;
      }
    }

    // 2. إذا لم تكن الشاشة مقترنة بعد على MQTT، ننفذ أوامر الصوت والكتم والميديا فوراً عبر UPnP منفذ 38400 بدون انتظار اقتران!
    const mqttReadyAndPaired =
      Boolean(this.mqtt?.connected) && this.device.isPaired && this.state === 'connected';

    if (!mqttReadyAndPaired) {
      if (key === 'volUp') {
        await this._stepUpnpVolume(2);
        return;
      }
      if (key === 'volDown') {
        await this._stepUpnpVolume(-2);
        return;
      }
      if (key === 'mute') {
        await this._toggleUpnpMute();
        return;
      }
      if (key === 'play' || key === 'playPause') {
        await this._sendUpnpMediaAction('Play');
        return;
      }
      if (key === 'pause') {
        await this._sendUpnpMediaAction('Pause');
        return;
      }
      if (key === 'stop') {
        await this._sendUpnpMediaAction('Stop');
        return;
      }
    }

    if (!this.mqtt?.connected) {
      await this.connect();
      if (!this.mqtt?.connected || this.state === 'awaitingPin') return;
    }

    if (this.state === 'awaitingPin') {
      if (!this._pinDialogOpenOnTv) {
        this.mqtt.publish(`/remoteapp/tv/ui_service/${TOPIC_CLIENT_ID}/actions/gettvstate`, '');
      }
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
    if (this.installedApps.length > 0 || !this.mqtt?.connected || !this.device.isPaired) {
      return this.installedApps;
    }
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
    // 1. التشغيل الفوري المباشر عبر بروتوكول DIAL REST API على منفذ 56789 (يعمل بدون أي اقتران PIN!)
    const dialDirectMap = {
      youtube: { name: 'YouTube', headers: { Origin: 'https://www.youtube.com' } },
      netflix: { name: 'Netflix', headers: {} },
      primeVideo: { name: 'AmazonInstantVideo', headers: {} },
    };

    if (dialDirectMap[appKey]) {
      const { name, headers } = dialDirectMap[appKey];
      const dialLaunched = await launchViaDialRest(
        this.device.ip,
        this.device.dialAppsUrl,
        name,
        headers
      );
      if (dialLaunched) {
        logVidaa(`Launched ${name} directly via DIAL REST port 56789!`);
        return;
      }
    }

    // 2. إذا كان MQTT متصلاً ومقترناً، نبحث في applist ونشغل التطبيق عبر MQTT
    if (!this.mqtt?.connected) {
      await this.connect();
    }
    if (!this.mqtt?.connected || this.state === 'awaitingPin') return;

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

    await this._ensureInstalledApps();
    if (this.installedApps.length > 0) {
      const found = this.installedApps.find((item) => {
        const nm = String(item.name || '').toLowerCase();
        const u = String(item.url || '').toLowerCase();
        return meta.keywords.some((kw) => nm.includes(kw) || u.includes(kw));
      });
      if (found) {
        this.mqtt.publish(
          `/remoteapp/tv/ui_service/${TOPIC_CLIENT_ID}/actions/launchapp`,
          JSON.stringify({ appId: found.appId, name: found.name, url: found.url })
        );
        return;
      }
    }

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
    this._pinDialogOpenOnTv = false;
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
  sendUpnpSoap,
  launchViaDialRest,
  CLIENT_MAC,
  TOPIC_CLIENT_ID,
};
