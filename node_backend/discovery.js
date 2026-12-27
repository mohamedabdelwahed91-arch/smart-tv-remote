'use strict';

const os = require('os');
const net = require('net');
const dgram = require('dgram');
const http = require('http');
const https = require('https');
const { execSync } = require('child_process');

function decodeHtmlEntities(str) {
  return String(str || '')
    .replace(/&quot;/gi, '"')
    .replace(/&#34;/g, '"')
    .replace(/&#39;|&apos;/gi, "'")
    .replace(/&amp;/gi, '&')
    .replace(/&lt;/gi, '<')
    .replace(/&gt;/gi, '>');
}

/**
 * استخراج جميع عناوين الـ Wi-Fi / LAN الخاصة بالجهاز لعرض رابط فتح الريموت على الموبايل وفحص الشبكة
 */
function getLocalIpv4Addresses() {
  const interfaces = os.networkInterfaces();
  const results = [];
  for (const [name, addrs] of Object.entries(interfaces)) {
    for (const addr of addrs || []) {
      if (addr.family === 'IPv4' && !addr.internal) {
        const isWifi = /wi-?fi|wlan|wireless/i.test(name);
        results.push({ name, ip: addr.address, isWifi });
      }
    }
  }
  results.sort((a, b) => Number(b.isWifi) - Number(a.isWifi));
  return results;
}

function detectBrandFromText(text) {
  const lower = String(text || '').toLowerCase();
  if (lower.includes('samsung') || lower.includes('tizen')) return 'samsung';
  if (
    lower.includes('toshiba') ||
    lower.includes('regza') ||
    lower.includes('hisense') ||
    lower.includes('vidaa')
  ) {
    return 'toshiba';
  }
  if (lower.includes('haier')) return 'haier';
  return 'generic';
}

function formatHexMac(hex12) {
  const clean = String(hex12 || '').replace(/[^0-9a-fA-F]/g, '').toUpperCase();
  return clean.length === 12 ? clean.match(/.{2}/g).join(':') : null;
}

function parseVidaaModelDescription(xml) {
  const desc = extractXmlTag(xml, 'modelDescription') || '';
  if (!desc.includes('#CAP#') && !desc.includes('mqttport=')) return null;
  const wifiMac = /macWifi=([0-9a-fA-F]{12})/i.exec(desc);
  const ethMac = /\bmac=([0-9a-fA-F]{12})/i.exec(desc);
  const model = /model_name=([^\r\n<]+)/i.exec(desc);
  return {
    macWifi: wifiMac ? formatHexMac(wifiMac[1]) : null,
    macEth: ethMac ? formatHexMac(ethMac[1]) : null,
    modelName: model ? model[1].trim() : null,
  };
}
function extractXmlTag(xml, tag) {
  const m = new RegExp(`<${tag}[^>]*>([\\s\\S]*?)</${tag}>`, 'i').exec(xml);
  return m ? m[1].trim() : null;
}

function extractUpnpControlUrl(xml, baseUrl, serviceKeyword) {
  const regex = /<service>([\s\S]*?)<\/service>/gi;
  let match;
  while ((match = regex.exec(xml)) !== null) {
    const block = match[1];
    if (block.toLowerCase().includes(serviceKeyword.toLowerCase())) {
      const ctrl = extractXmlTag(block, 'controlURL');
      if (ctrl) {
        try {
          return new URL(ctrl, baseUrl).toString();
        } catch (_) {}
      }
    }
  }
  return null;
}

function httpGetText(urlStr, timeoutMs = 2000) {
  const mod = urlStr.startsWith('https:') ? https : http;
  const opts = urlStr.startsWith('https:')
    ? { timeout: timeoutMs, rejectUnauthorized: false }
    : { timeout: timeoutMs };
  return new Promise((resolve) => {
    try {
      const req = mod.get(urlStr, opts, (res) => {
        if (res.statusCode !== 200) {
          res.resume();
          return resolve(null);
        }
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
      });
      req.on('timeout', () => {
        req.destroy();
        resolve(null);
      });
      req.on('error', () => resolve(null));
    } catch (_) {
      resolve(null);
    }
  });
}

function isTcpPortOpen(ip, port, timeoutMs = 380) {
  return new Promise((resolve) => {
    const sock = new net.Socket();
    let done = false;
    const finish = (ok) => {
      if (done) return;
      done = true;
      sock.destroy();
      resolve(ok);
    };
    sock.setTimeout(timeoutMs);
    sock.once('connect', () => finish(true));
    sock.once('timeout', () => finish(false));
    sock.once('error', () => finish(false));
    sock.connect(port, ip);
  });
}

async function fetchSamsungInfo(ip, fallbackMac = null) {
  const body =
    (await httpGetText(`http://${ip}:8001/api/v2/`, 2200)) ||
    (await httpGetText(`https://${ip}:8002/api/v2/`, 2200));
  if (!body) return null;
  try {
    const data = JSON.parse(body);
    const dev = data.device || {};
    let name = dev.name || data.name || `شاشة سامسونج (${ip})`;
    if (!name.startsWith('[TV]') && /^[A-Za-z0-9+/=]{8,}$/.test(name) && name.length % 4 === 0) {
      try {
        name = Buffer.from(name, 'base64').toString('utf8');
      } catch (_) {}
    }
    name = decodeHtmlEntities(name).trim();
    const modelName = dev.modelName || null;
    if (modelName && !name.includes(modelName)) {
      name = `${name} (${modelName})`;
    }
    const tokenAuth = String(dev.TokenAuthSupport ?? 'true') === 'true';
    const wifiMac =
      dev.wifiMac && dev.wifiMac !== 'none'
        ? dev.wifiMac.toUpperCase()
        : fallbackMac;
    return {
      id: `${ip}_samsungTizen`,
      name,
      ip,
      port: tokenAuth ? 8002 : 8001,
      brand: 'samsung',
      protocol: 'samsungTizen',
      macAddress: wifiMac,
      modelName,
    };
  } catch (_) {
    return null;
  }
}

async function fetchRokuInfo(ip, preferredBrand) {
  const xml = await httpGetText(`http://${ip}:8060/query/device-info`, 1200);
  if (!xml) return null;
  const friendly =
    extractXmlTag(xml, 'user-device-name') ||
    extractXmlTag(xml, 'friendly-device-name') ||
    `شاشة Roku (${ip})`;
  const vendor = extractXmlTag(xml, 'vendor-name') || '';
  const model = extractXmlTag(xml, 'model-name');
  const mac = extractXmlTag(xml, 'wifi-mac');
  const detected = detectBrandFromText(`${friendly} ${vendor} ${model || ''}`);
  return {
    id: `${ip}_rokuEcp`,
    name: friendly,
    ip,
    port: 8060,
    brand: detected === 'generic' ? preferredBrand || 'toshiba' : detected,
    protocol: 'rokuEcp',
    macAddress: mac,
    modelName: model,
    isPaired: true,
  };
}

class DiscoveryEngine {
  constructor() {
    this.ssdpMetaByIp = new Map();
  }

  /**
   * فحص عنوان IP واحد يدوياً مع اكتشاف نوع الشاشة والبروتوكول تلقائياً
   */
  async probeSingleIp(ip, { customName, preferredBrand = 'samsung', forcedProtocol } = {}) {
    const cleanIp = String(ip).trim();

    if (forcedProtocol) {
      if (forcedProtocol === 'samsungTizen') {
        const sam = await fetchSamsungInfo(cleanIp);
        if (sam) {
          if (customName) sam.name = customName;
          return sam;
        }
      }
      const defaultPorts = {
        samsungTizen: 8002,
        samsungLegacy: 55000,
        androidTvV2: 6466,
        vidaaMqtt: 36669,
        rokuEcp: 8060,
        dlnaUpnp: 1900,
      };
      return {
        id: `${cleanIp}_${forcedProtocol}`,
        name: customName || `شاشة (${cleanIp})`,
        ip: cleanIp,
        port: defaultPorts[forcedProtocol] || 8002,
        brand: preferredBrand,
        protocol: forcedProtocol,
      };
    }

    const samsung = await fetchSamsungInfo(cleanIp);
    if (samsung) {
      if (customName) samsung.name = customName;
      return samsung;
    }

    if (await isTcpPortOpen(cleanIp, 8002, 550)) {
      return {
        id: `${cleanIp}_samsungTizen`,
        name: customName || `شاشة سامسونج (${cleanIp})`,
        ip: cleanIp,
        port: 8002,
        brand: 'samsung',
        protocol: 'samsungTizen',
      };
    }

    if (await isTcpPortOpen(cleanIp, 6466, 550)) {
      const meta = this.ssdpMetaByIp.get(cleanIp);
      const brand =
        preferredBrand !== 'generic'
          ? preferredBrand
          : meta?.brand && meta.brand !== 'generic'
          ? meta.brand
          : 'toshiba';
      return {
        id: `${cleanIp}_androidTvV2`,
        name: customName || meta?.friendlyName || `شاشة Android TV (${cleanIp})`,
        ip: cleanIp,
        port: 6466,
        brand,
        protocol: 'androidTvV2',
        modelName: meta?.modelName || null,
      };
    }

    if (await isTcpPortOpen(cleanIp, 36669, 550)) {
      const meta = this.ssdpMetaByIp.get(cleanIp);
      return {
        id: `${cleanIp}_vidaaMqtt`,
        name: customName || meta?.friendlyName || `شاشة توشيبا VIDAA (${cleanIp})`,
        ip: cleanIp,
        port: 36669,
        brand: preferredBrand || meta?.brand || 'toshiba',
        protocol: 'vidaaMqtt',
        modelName: meta?.modelName || null,
      };
    }

    const roku = await fetchRokuInfo(cleanIp, preferredBrand);
    if (roku) {
      if (customName) roku.name = customName;
      return roku;
    }

    if (await isTcpPortOpen(cleanIp, 55000, 550)) {
      return {
        id: `${cleanIp}_samsungLegacy`,
        name: customName || `شاشة سامسونج كلاسيك (${cleanIp})`,
        ip: cleanIp,
        port: 55000,
        brand: 'samsung',
        protocol: 'samsungLegacy',
      };
    }

    const fallbackProtocol =
      preferredBrand === 'samsung' ? 'samsungTizen' : 'androidTvV2';
    return {
      id: `${cleanIp}_${fallbackProtocol}`,
      name: customName || `شاشة (${cleanIp})`,
      ip: cleanIp,
      port: fallbackProtocol === 'samsungTizen' ? 8002 : 6466,
      brand: preferredBrand || 'toshiba',
      protocol: fallbackProtocol,
    };
  }

  /**
   * بحث شامل على شبكة الواي فاي عبر SSDP + mDNS + فحص المنافذ السريع
   */
  async scanNetwork(onFound, timeoutMs = 5500) {
    const seen = new Map();
    const emit = (dev) => {
      if (!dev || !dev.id) return;
      const prev = seen.get(dev.id);
      if (prev) {
        // ترقية بيانات الشاشة إذا وصلت تفاصيل SSDP أدق (الاسم الحقيقي أو الـ MAC) بعد فحص المنافذ السريع
        if ((!prev.macAddress && dev.macAddress) || prev.name.includes('(') && !dev.name.includes('(')) {
          const merged = { ...prev, ...dev };
          seen.set(dev.id, merged);
          onFound(merged);
        }
        return;
      }
      seen.set(dev.id, dev);
      onFound(dev);
    };

    await Promise.allSettled([
      this._runSsdp(emit, timeoutMs),
      this._runMdnsAndroidTv(emit, timeoutMs),
      this._runSubnetPortScan(emit),
    ]);
  }

  _runSsdp(onFound, timeoutMs) {
    return new Promise((resolve) => {
      const sock = dgram.createSocket({ type: 'udp4', reuseAddr: true });
      const checkedUrls = new Set();
      const tasks = [];

      sock.on('error', () => {
        try { sock.close(); } catch (_) {}
        resolve();
      });

      sock.on('message', (msg, rinfo) => {
        const text = msg.toString('utf8');
        const locMatch = /^LOCATION:\s*(.+)$/im.exec(text);
        if (locMatch) {
          const url = locMatch[1].trim();
          if (!checkedUrls.has(url)) {
            checkedUrls.add(url);
            tasks.push(this._inspectSsdpLocation(rinfo.address, url, onFound));
          }
        }
      });

      sock.bind(0, () => {
        const targets = [
          'urn:samsung.com:device:RemoteControlReceiver:1',
          'urn:dial-multiscreen-org:service:dial:1',
          'urn:schemas-upnp-org:device:MediaRenderer:1',
          'roku:ecp',
        ];
        for (const st of targets) {
          const pkt = Buffer.from(
            `M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: "ssdp:discover"\r\nMX: 3\r\nST: ${st}\r\n\r\n`
          );
          sock.send(pkt, 1900, '239.255.255.250');
        }
      });

      setTimeout(async () => {
        try { sock.close(); } catch (_) {}
        await Promise.allSettled(tasks);
        resolve();
      }, Math.round(timeoutMs * 0.65));
    });
  }

  async _inspectSsdpLocation(ip, locationUrl, onFound) {
    const xml = await httpGetText(locationUrl, 1600);
    if (!xml) return;

    const friendlyName = extractXmlTag(xml, 'friendlyName') || `شاشة ذكية (${ip})`;
    const manufacturer = extractXmlTag(xml, 'manufacturer') || '';
    const vidaaCaps = parseVidaaModelDescription(xml);
    const modelName = vidaaCaps?.modelName || extractXmlTag(xml, 'modelName');
    const brand = vidaaCaps
      ? 'toshiba'
      : detectBrandFromText(`${friendlyName} ${manufacturer} ${modelName || ''}`);
    const renderingUrl = extractUpnpControlUrl(xml, locationUrl, 'RenderingControl');
    const avTransportUrl = extractUpnpControlUrl(xml, locationUrl, 'AVTransport');

    this.ssdpMetaByIp.set(ip, {
      friendlyName,
      brand,
      modelName,
      macAddress: vidaaCaps?.macWifi || vidaaCaps?.macEth || null,
      altMacAddress: vidaaCaps?.macEth || null,
      renderingUrl,
      avTransportUrl,
    });

    if (brand === 'samsung' || (await isTcpPortOpen(ip, 8001, 400))) {
      const sam = await fetchSamsungInfo(ip);
      if (sam) return onFound(sam);
    }

    if (await isTcpPortOpen(ip, 6466, 400)) {
      return onFound({
        id: `${ip}_androidTvV2`,
        name: friendlyName,
        ip,
        port: 6466,
        brand: brand === 'generic' ? 'toshiba' : brand,
        protocol: 'androidTvV2',
        modelName,
        upnpRenderingControlUrl: renderingUrl,
        upnpAvTransportUrl: avTransportUrl,
      });
    }

    if (await isTcpPortOpen(ip, 36669, 400)) {
      return onFound({
        id: `${ip}_vidaaMqtt`,
        name: vidaaCaps ? `شاشة توشيبا ${friendlyName}` : friendlyName,
        ip,
        port: 36669,
        brand: brand === 'generic' ? 'toshiba' : brand,
        protocol: 'vidaaMqtt',
        modelName,
        macAddress: vidaaCaps?.macWifi || vidaaCaps?.macEth || null,
        altMacAddress: vidaaCaps?.macEth || null,
        upnpRenderingControlUrl: renderingUrl,
        upnpAvTransportUrl: avTransportUrl,
      });
    }

    const roku = await fetchRokuInfo(ip, brand);
    if (roku) return onFound(roku);

    if (renderingUrl || avTransportUrl) {
      let port = 1900;
      try { port = Number(new URL(locationUrl).port) || 1900; } catch (_) {}
      onFound({
        id: `${ip}_dlnaUpnp`,
        name: friendlyName,
        ip,
        port,
        brand,
        protocol: 'dlnaUpnp',
        modelName,
        isPaired: true,
        upnpRenderingControlUrl: renderingUrl,
        upnpAvTransportUrl: avTransportUrl,
      });
    }
  }

  _runMdnsAndroidTv(onFound, timeoutMs) {
    return new Promise((resolve) => {
      const sock = dgram.createSocket({ type: 'udp4', reuseAddr: true });
      sock.on('error', () => {
        try { sock.close(); } catch (_) {}
        resolve();
      });

      sock.on('message', (msg, rinfo) => {
        const latin = msg.toString('latin1');
        if (!latin.includes('_androidtvremote2')) return;
        const ip = rinfo.address;
        const utf = msg.toString('utf8');
        const idx = utf.indexOf('._androidtvremote2');
        let instanceName = null;
        if (idx > 0) {
          let s = idx - 1;
          while (s >= 0 && utf.charCodeAt(s) >= 32 && utf.charCodeAt(s) < 127) s--;
          const cand = utf.slice(s + 1, idx).trim();
          if (cand.length >= 2) instanceName = cand;
        }
        const meta = this.ssdpMetaByIp.get(ip);
        const name = instanceName || meta?.friendlyName || `شاشة Android TV (${ip})`;
        const detected = detectBrandFromText(name);
        onFound({
          id: `${ip}_androidTvV2`,
          name,
          ip,
          port: 6466,
          brand: detected === 'generic' ? 'toshiba' : detected,
          protocol: 'androidTvV2',
        });
      });

      sock.bind(0, () => {
        try { sock.addMembership('224.0.0.251'); } catch (_) {}
        const query = this._buildMdnsPtrQuery('_androidtvremote2._tcp.local');
        sock.send(query, 5353, '224.0.0.251');
        setTimeout(() => {
          try { sock.send(query, 5353, '224.0.0.251'); } catch (_) {}
        }, 800);
      });

      setTimeout(() => {
        try { sock.close(); } catch (_) {}
        resolve();
      }, Math.round(timeoutMs * 0.55));
    });
  }

  _buildMdnsPtrQuery(service) {
    const parts = [Buffer.from([0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0])];
    for (const label of service.split('.')) {
      const b = Buffer.from(label, 'utf8');
      parts.push(Buffer.from([b.length]), b);
    }
    parts.push(Buffer.from([0x00, 0x00, 0x0c, 0x00, 0x01]));
    return Buffer.concat(parts);
  }

  async _runSubnetPortScan(onFound) {
    const addrs = getLocalIpv4Addresses();
    if (!addrs.length) return;

    // مسح جميع شبكات الـ IPv4 المتصلة بها بطاقات الشبكة
    for (const iface of addrs) {
      const parts = iface.ip.split('.');
      if (parts.length !== 4) continue;
      const prefix = `${parts[0]}.${parts[1]}.${parts[2]}`;
      const selfHost = Number(parts[3]);

      // المرحلة 1: تنشيط جدول الـ ARP عبر حزم UDP خفيفة لا تستهلك طابور TCP في ويندوز
      const arpMap = await this._warmupAndReadArp(prefix);
      const aliveIps = [...arpMap.keys()].filter((ip) => ip !== iface.ip && !ip.endsWith('.1'));

      // فحص الأجهزة الحية المؤكدة أولاً بدقة عالية ومهلة مريحة (1400ms) وبـ 4 أجهزة في الدفعة فقط
      for (let i = 0; i < aliveIps.length; i += 4) {
        const slice = aliveIps.slice(i, i + 4);
        await Promise.all(
          slice.map((ip) => this._probeHostFast(ip, onFound, 1400, arpMap.get(ip)))
        );
      }

      // المرحلة 2: فحص احتياطي هادئ لبقية العناوين (8 عناوين في الدفعة لعدم خنق طابور TCP في ويندوز)
      const scannedSet = new Set(aliveIps);
      const remaining = [];
      for (let h = 2; h <= 254; h++) {
        const ip = `${prefix}.${h}`;
        if (h !== selfHost && !scannedSet.has(ip)) remaining.push(ip);
      }
      for (let i = 0; i < remaining.length; i += 10) {
        const slice = remaining.slice(i, i + 10);
        await Promise.all(slice.map((ip) => this._probeHostFast(ip, onFound, 550, null)));
      }
    }
  }

  async _warmupAndReadArp(prefix) {
    const arpMap = new Map();
    await new Promise((resolve) => {
      const sock = dgram.createSocket('udp4');
      const pkt = Buffer.from(
        'M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: "ssdp:discover"\r\nMX: 1\r\nST: ssdp:all\r\n\r\n'
      );
      sock.on('error', () => {
        try { sock.close(); } catch (_) {}
        resolve();
      });
      sock.bind(0, async () => {
        for (let i = 1; i <= 254; i++) {
          sock.send(pkt, 1900, `${prefix}.${i}`);
          if (i % 32 === 0) await new Promise((r) => setTimeout(r, 20));
        }
        setTimeout(() => {
          try { sock.close(); } catch (_) {}
          resolve();
        }, 550);
      });
    });

    try {
      const out = execSync('arp -a').toString('utf8');
      const escapedPrefix = prefix.replace(/\./g, '\\.');
      const re = new RegExp(
        `(${escapedPrefix}\\.\\d+)\\s+([0-9a-f]{2}(?:-[0-9a-f]{2}){5})\\s+dynamic`,
        'gi'
      );
      let m;
      while ((m = re.exec(out)) !== null) {
        if (!m[1].endsWith('.255')) {
          arpMap.set(m[1], m[2].replace(/-/g, ':').toUpperCase());
        }
      }
    } catch (_) {}

    return arpMap;
  }

  async _probeHostFast(ip, onFound, timeoutMs = 900, knownMac = null) {
    const [p8001, p8002, p6466, p36669, p8060, p55000] = await Promise.all([
      isTcpPortOpen(ip, 8001, timeoutMs),
      isTcpPortOpen(ip, 8002, timeoutMs),
      isTcpPortOpen(ip, 6466, timeoutMs),
      isTcpPortOpen(ip, 36669, timeoutMs),
      isTcpPortOpen(ip, 8060, timeoutMs),
      isTcpPortOpen(ip, 55000, timeoutMs),
    ]);

    if (p8001 || p8002) {
      const sam = await fetchSamsungInfo(ip, knownMac);
      onFound(
        sam || {
          id: `${ip}_samsungTizen`,
          name: `شاشة سامسونج (${ip})`,
          ip,
          port: 8002,
          brand: 'samsung',
          protocol: 'samsungTizen',
          macAddress: knownMac,
        }
      );
    }
    if (p6466) {
      const meta = this.ssdpMetaByIp.get(ip);
      onFound({
        id: `${ip}_androidTvV2`,
        name: meta?.friendlyName || `شاشة Android TV - توشيبا/هاير (${ip})`,
        ip,
        port: 6466,
        brand: meta?.brand === 'haier' ? 'haier' : 'toshiba',
        protocol: 'androidTvV2',
        macAddress: knownMac,
        modelName: meta?.modelName || null,
      });
    }
    if (p36669) {
      const meta = this.ssdpMetaByIp.get(ip);
      onFound({
        id: `${ip}_vidaaMqtt`,
        name: meta?.friendlyName || `شاشة توشيبا VIDAA (${ip})`,
        ip,
        port: 36669,
        brand: 'toshiba',
        protocol: 'vidaaMqtt',
        macAddress: meta?.macAddress || knownMac,
        altMacAddress: meta?.altMacAddress || null,
      });
    }
    if (p8060) {
      const roku = await fetchRokuInfo(ip);
      if (roku) onFound(roku);
    }
    if (p55000) {
      onFound({
        id: `${ip}_samsungLegacy`,
        name: `شاشة سامسونج كلاسيك (${ip})`,
        ip,
        port: 55000,
        brand: 'samsung',
        protocol: 'samsungLegacy',
        macAddress: knownMac,
      });
    }
  }
}

module.exports = { DiscoveryEngine, getLocalIpv4Addresses, fetchSamsungInfo };
