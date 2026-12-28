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

function normalizeMac(mac) {
  if (!mac) return null;
  const hex = String(mac).replace(/[^0-9a-fA-F]/g, '').toUpperCase();
  if (hex.length !== 12 || hex === '000000000000' || hex === 'FFFFFFFFFFFF') return null;
  return hex.match(/.{2}/g).join(':');
}

function buildStableDeviceId(ip, protocol, macAddress) {
  const normMac = normalizeMac(macAddress);
  if (normMac) {
    return `mac_${normMac.replace(/:/g, '')}_${protocol}`;
  }
  return `${ip}_${protocol}`;
}

function isGenericFallbackName(name) {
  if (!name) return true;
  return (
    /^شاشة\s+(سامسونج|توشيبا|هاير|ذكية|Android TV|Roku)/i.test(name.trim()) &&
    /\(\d+\.\d+\.\d+\.\d+\)$/.test(name.trim())
  );
}

/**
 * استخراج جميع عناوين الـ Wi-Fi / LAN الخاصة بالجهاز لعرض رابط فتح الريموت على الموبايل وفحص الشبكة
 */
function getLocalIpv4Addresses() {
  const interfaces = os.networkInterfaces();
  const results = [];
  for (const [name, addrs] of Object.entries(interfaces)) {
    if (/virtual|vmware|vbox|wsl|hyper-v|loopback|docker|bluetooth/i.test(name)) continue;
    for (const addr of addrs || []) {
      if (addr.family === 'IPv4' && !addr.internal && !addr.address.startsWith('169.254.')) {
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
  if (lower.includes('haier')) return 'haier';
  if (
    lower.includes('toshiba') ||
    lower.includes('regza') ||
    lower.includes('hisense') ||
    lower.includes('vidaa')
  ) {
    return 'toshiba';
  }
  return 'generic';
}

function extractXmlTag(xml, tag) {
  const m = new RegExp(`<${tag}[^>]*>([\\s\\S]*?)</${tag}>`, 'i').exec(xml);
  return m ? decodeHtmlEntities(m[1].trim()) : null;
}

function parseVidaaModelDescription(xml) {
  const desc = extractXmlTag(xml, 'modelDescription') || '';
  if (!desc.includes('#CAP#') && !desc.includes('mqttport=')) return null;
  const wifiMac = /macWifi=([0-9a-fA-F:]{12,17})/i.exec(desc);
  const ethMac =
    /macEthernet=([0-9a-fA-F:]{12,17})/i.exec(desc) || /\bmac=([0-9a-fA-F:]{12,17})/i.exec(desc);
  const model = /model_name=([^\r\n<]+)/i.exec(desc);
  return {
    macWifi: wifiMac ? normalizeMac(wifiMac[1]) : null,
    macEth: ethMac ? normalizeMac(ethMac[1]) : null,
    modelName: model ? model[1].trim() : null,
  };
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

function httpGetText(urlStr, timeoutMs = 1800) {
  const isHttps = urlStr.startsWith('https:');
  const mod = isHttps ? https : http;
  const opts = isHttps
    ? { timeout: timeoutMs, rejectUnauthorized: false, maxVersion: 'TLSv1.2', minVersion: 'TLSv1' }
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

function isTcpPortOpen(ip, port, timeoutMs = 280) {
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

async function fetchSamsungInfo(ip, fallbackMac = null, ssdpMeta = null) {
  const [http8001, https8002] = await Promise.all([
    httpGetText(`http://${ip}:8001/api/v2/`, 1800),
    httpGetText(`https://${ip}:8002/api/v2/`, 2000),
  ]);
  const body = http8001 || https8002;
  if (!body) return null;
  try {
    const data = JSON.parse(body);
    const dev = data.device || {};
    let name = dev.name || data.name || ssdpMeta?.friendlyName || `شاشة سامسونج (${ip})`;
    if (!name.startsWith('[TV]') && /^[A-Za-z0-9+/=]{8,}$/.test(name) && name.length % 4 === 0) {
      try {
        name = Buffer.from(name, 'base64').toString('utf8');
      } catch (_) {}
    }
    name = decodeHtmlEntities(name).trim();
    const modelName = dev.modelName || ssdpMeta?.modelName || null;
    if (modelName && !name.includes(modelName)) {
      name = `${name} (${modelName})`;
    }
    const tokenAuth = String(dev.TokenAuthSupport ?? 'true') === 'true';
    const wifiMac =
      normalizeMac(dev.wifiMac && dev.wifiMac !== 'none' ? dev.wifiMac : null) ||
      normalizeMac(fallbackMac) ||
      normalizeMac(ssdpMeta?.macAddress);
    return {
      id: buildStableDeviceId(ip, 'samsungTizen', wifiMac),
      name,
      ip,
      port: tokenAuth ? 8002 : 8001,
      brand: 'samsung',
      protocol: 'samsungTizen',
      macAddress: wifiMac,
      modelName,
      upnpRenderingControlUrl:
        ssdpMeta?.renderingUrl || `http://${ip}:9197/upnp/control/RenderingControl1`,
      upnpAvTransportUrl: ssdpMeta?.avTransportUrl || null,
    };
  } catch (_) {
    return null;
  }
}

async function fetchVidaaInfo(ip, fallbackMac = null, ssdpMeta = null) {
  const [upnpXml, dialXml] = await Promise.all([
    httpGetText(`http://${ip}:38400/MediaServer/rendererdevicedesc.xml`, 1500),
    httpGetText(`http://${ip}:56790/dd.xml`, 1300),
  ]);
  if (!upnpXml && !dialXml && !ssdpMeta) return null;

  const caps = upnpXml ? parseVidaaModelDescription(upnpXml) : null;
  const friendly =
    (dialXml && extractXmlTag(dialXml, 'friendlyName')) ||
    (upnpXml && extractXmlTag(upnpXml, 'friendlyName')) ||
    ssdpMeta?.friendlyName ||
    null;
  const retailModel = (dialXml && extractXmlTag(dialXml, 'modelName')) || null;
  const modelName = retailModel || caps?.modelName || ssdpMeta?.modelName || null;
  const manufacturer =
    (dialXml && extractXmlTag(dialXml, 'manufacturer')) ||
    (upnpXml && extractXmlTag(upnpXml, 'manufacturer')) ||
    '';
  const detectedBrand = detectBrandFromText(`${friendly || ''} ${manufacturer} ${modelName || ''}`);
  const brand = detectedBrand === 'haier' ? 'haier' : 'toshiba';
  const brandAr = brand === 'haier' ? 'هاير' : 'توشيبا';

  const macWifi =
    caps?.macWifi ||
    caps?.macEth ||
    normalizeMac(ssdpMeta?.macAddress) ||
    normalizeMac(fallbackMac);
  const macEth = caps?.macEth || normalizeMac(ssdpMeta?.altMacAddress) || null;

  const displayName = friendly
    ? modelName
      ? `${brandAr} ${modelName} (${friendly})`
      : `شاشة ${brandAr} ${friendly}`
    : modelName
    ? `شاشة ${brandAr} ${modelName} (${ip})`
    : `شاشة ${brandAr} VIDAA (${ip})`;

  return {
    id: buildStableDeviceId(ip, 'vidaaMqtt', macWifi),
    name: displayName,
    ip,
    port: 36669,
    brand,
    protocol: 'vidaaMqtt',
    modelName,
    macAddress: macWifi,
    altMacAddress: macEth,
    upnpRenderingControlUrl:
      ssdpMeta?.renderingUrl || `http://${ip}:38400/upnp/control/mingusrcr`,
    upnpAvTransportUrl:
      ssdpMeta?.avTransportUrl || `http://${ip}:38400/upnp/control/mingusavtr`,
    dialAppsUrl: `http://${ip}:56789/apps/`,
  };
}

async function fetchRokuInfo(ip, preferredBrand, fallbackMac = null) {
  const xml = await httpGetText(`http://${ip}:8060/query/device-info`, 1200);
  if (!xml) return null;
  const friendly =
    extractXmlTag(xml, 'user-device-name') ||
    extractXmlTag(xml, 'friendly-device-name') ||
    `شاشة Roku (${ip})`;
  const vendor = extractXmlTag(xml, 'vendor-name') || '';
  const model = extractXmlTag(xml, 'model-name');
  const mac = normalizeMac(extractXmlTag(xml, 'wifi-mac')) || normalizeMac(fallbackMac);
  const detected = detectBrandFromText(`${friendly} ${vendor} ${model || ''}`);
  return {
    id: buildStableDeviceId(ip, 'rokuEcp', mac),
    name: model && !friendly.includes(model) ? `${friendly} (${model})` : friendly,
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
   * فحص عنوان IP واحد يدوياً مع اكتشاف نوع الشاشة والبروتوكول والـ MAC تلقائياً (سريع حتى لو الشاشة مغلقة!)
   */
  async probeSingleIp(ip, { customName, preferredBrand = 'samsung', forcedProtocol, knownMac } = {}) {
    const cleanIp = String(ip).trim();
    const normKnownMac = normalizeMac(knownMac);

    const defaultPorts = {
      samsungTizen: 8002,
      samsungLegacy: 55000,
      androidTvV2: 6466,
      vidaaMqtt: 36669,
      rokuEcp: 8060,
      dlnaUpnp: 1900,
    };

    if (forcedProtocol) {
      if (forcedProtocol === 'samsungTizen') {
        const sam = await fetchSamsungInfo(cleanIp, normKnownMac, this.ssdpMetaByIp.get(cleanIp));
        if (sam) {
          if (customName) sam.name = customName;
          return sam;
        }
      } else if (forcedProtocol === 'vidaaMqtt') {
        const vidaa = await fetchVidaaInfo(cleanIp, normKnownMac, this.ssdpMetaByIp.get(cleanIp));
        if (vidaa) {
          if (customName) vidaa.name = customName;
          if (preferredBrand && preferredBrand !== 'generic') vidaa.brand = preferredBrand;
          return vidaa;
        }
      }
      const brandLabels = { samsung: 'سامسونج', toshiba: 'توشيبا', haier: 'هاير', generic: 'ذكية' };
      return {
        id: buildStableDeviceId(cleanIp, forcedProtocol, normKnownMac),
        name: customName || `شاشة ${brandLabels[preferredBrand] || 'ذكية'} (${cleanIp})`,
        ip: cleanIp,
        port: defaultPorts[forcedProtocol] || 8002,
        brand: preferredBrand,
        protocol: forcedProtocol,
        macAddress: normKnownMac,
      };
    }

    // فحص جميع منافذ التحكم بالتوازي في 650ms فقط حتى لا يتأخر الحفظ اليدوي لشاشة مغلقة!
    const [p8001, p8002, p6466, p36669, p8060, p55000] = await Promise.all([
      isTcpPortOpen(cleanIp, 8001, 650),
      isTcpPortOpen(cleanIp, 8002, 650),
      isTcpPortOpen(cleanIp, 6466, 650),
      isTcpPortOpen(cleanIp, 36669, 650),
      isTcpPortOpen(cleanIp, 8060, 650),
      isTcpPortOpen(cleanIp, 55000, 650),
    ]);

    if (p8001 || p8002) {
      const samsung = await fetchSamsungInfo(cleanIp, normKnownMac, this.ssdpMetaByIp.get(cleanIp));
      if (samsung) {
        if (customName) samsung.name = customName;
        return samsung;
      }
      return {
        id: buildStableDeviceId(cleanIp, 'samsungTizen', normKnownMac),
        name: customName || `شاشة سامسونج (${cleanIp})`,
        ip: cleanIp,
        port: 8002,
        brand: 'samsung',
        protocol: 'samsungTizen',
        macAddress: normKnownMac,
      };
    }

    if (p36669) {
      const vidaa = await fetchVidaaInfo(cleanIp, normKnownMac, this.ssdpMetaByIp.get(cleanIp));
      if (vidaa) {
        if (customName) vidaa.name = customName;
        if (preferredBrand === 'haier') vidaa.brand = 'haier';
        return vidaa;
      }
      return {
        id: buildStableDeviceId(cleanIp, 'vidaaMqtt', normKnownMac),
        name: customName || `شاشة توشيبا VIDAA (${cleanIp})`,
        ip: cleanIp,
        port: 36669,
        brand: preferredBrand === 'haier' ? 'haier' : 'toshiba',
        protocol: 'vidaaMqtt',
        macAddress: normKnownMac,
      };
    }

    if (p6466) {
      const meta = this.ssdpMetaByIp.get(cleanIp);
      const brand =
        preferredBrand && preferredBrand !== 'generic'
          ? preferredBrand
          : meta?.brand && meta.brand !== 'generic'
          ? meta.brand
          : 'toshiba';
      return {
        id: buildStableDeviceId(cleanIp, 'androidTvV2', normKnownMac || meta?.macAddress),
        name: customName || meta?.friendlyName || `شاشة Android TV (${cleanIp})`,
        ip: cleanIp,
        port: 6466,
        brand,
        protocol: 'androidTvV2',
        macAddress: normKnownMac || normalizeMac(meta?.macAddress),
        modelName: meta?.modelName || null,
      };
    }

    if (p8060) {
      const roku = await fetchRokuInfo(cleanIp, preferredBrand, normKnownMac);
      if (roku) {
        if (customName) roku.name = customName;
        return roku;
      }
    }

    if (p55000) {
      return {
        id: buildStableDeviceId(cleanIp, 'samsungLegacy', normKnownMac),
        name: customName || `شاشة سامسونج كلاسيك (${cleanIp})`,
        ip: cleanIp,
        port: 55000,
        brand: 'samsung',
        protocol: 'samsungLegacy',
        macAddress: normKnownMac,
      };
    }

    // الشاشة مغلقة حالياً — نحفظها بالبروتوكول الافتراضي المناسب للماركة المختارة
    const defaultProtoByBrand = {
      samsung: 'samsungTizen',
      toshiba: 'vidaaMqtt',
      haier: 'androidTvV2',
      generic: 'androidTvV2',
    };
    const fallbackProtocol = defaultProtoByBrand[preferredBrand] || 'androidTvV2';
    const brandLabels = { samsung: 'سامسونج', toshiba: 'توشيبا', haier: 'هاير', generic: 'ذكية' };
    return {
      id: buildStableDeviceId(cleanIp, fallbackProtocol, normKnownMac),
      name: customName || `شاشة ${brandLabels[preferredBrand] || 'ذكية'} (${cleanIp})`,
      ip: cleanIp,
      port: defaultPorts[fallbackProtocol] || 8002,
      brand: preferredBrand || 'toshiba',
      protocol: fallbackProtocol,
      macAddress: normKnownMac,
    };
  }

  /**
   * بحث فائق السرعة (~3 ثوانٍ لكامل الشبكة) يكتشف جميع الشاشات من نفس الماركة معاً
   */
  async scanNetwork(onFound, timeoutMs = 4500) {
    const byIpProto = new Map();

    const emit = (dev) => {
      if (!dev || !dev.ip || !dev.protocol) return;
      const normMac = normalizeMac(dev.macAddress);
      const normalized = {
        ...dev,
        macAddress: normMac,
        altMacAddress: normalizeMac(dev.altMacAddress),
        id: buildStableDeviceId(dev.ip, dev.protocol, normMac),
      };

      const key = `${normalized.ip}_${normalized.protocol}`;
      const prev = byIpProto.get(key);
      if (prev) {
        const mergedMac = normalized.macAddress || prev.macAddress;
        const chooseName = !isGenericFallbackName(normalized.name)
          ? normalized.name
          : prev.name || normalized.name;
        const upgraded = {
          ...prev,
          ...normalized,
          name: chooseName,
          macAddress: mergedMac,
          altMacAddress: normalized.altMacAddress || prev.altMacAddress,
          modelName: normalized.modelName || prev.modelName,
          upnpRenderingControlUrl:
            normalized.upnpRenderingControlUrl || prev.upnpRenderingControlUrl,
          upnpAvTransportUrl: normalized.upnpAvTransportUrl || prev.upnpAvTransportUrl,
          dialAppsUrl: normalized.dialAppsUrl || prev.dialAppsUrl,
          id: buildStableDeviceId(normalized.ip, normalized.protocol, mergedMac),
        };
        const changed =
          upgraded.id !== prev.id ||
          upgraded.name !== prev.name ||
          upgraded.macAddress !== prev.macAddress ||
          upgraded.modelName !== prev.modelName ||
          upgraded.upnpRenderingControlUrl !== prev.upnpRenderingControlUrl;
        byIpProto.set(key, upgraded);
        if (changed) onFound(upgraded);
        return;
      }

      byIpProto.set(key, normalized);
      onFound(normalized);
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
          const key = `${rinfo.address}|${url}`;
          if (!checkedUrls.has(key)) {
            checkedUrls.add(key);
            tasks.push(this._inspectSsdpLocation(rinfo.address, url, onFound));
          }
        }
      });

      const sendSearches = () => {
        const targets = [
          'ssdp:all',
          'upnp:rootdevice',
          'urn:samsung.com:device:RemoteControlReceiver:1',
          'urn:dial-multiscreen-org:service:dial:1',
          'urn:schemas-upnp-org:device:MediaRenderer:1',
          'roku:ecp',
        ];
        for (const st of targets) {
          const pkt = Buffer.from(
            `M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: "ssdp:discover"\r\nMX: 2\r\nST: ${st}\r\n\r\n`
          );
          try {
            sock.send(pkt, 1900, '239.255.255.250');
          } catch (_) {}
        }
      };

      sock.bind(0, () => {
        sendSearches();
        setTimeout(sendSearches, 750);
      });

      setTimeout(async () => {
        try { sock.close(); } catch (_) {}
        await Promise.allSettled(tasks);
        resolve();
      }, Math.round(timeoutMs * 0.72));
    });
  }

  async _inspectSsdpLocation(ip, locationUrl, onFound) {
    const xml = await httpGetText(locationUrl, 1600);
    if (!xml) return;

    const friendlyName = extractXmlTag(xml, 'friendlyName') || `شاشة ذكية (${ip})`;
    const manufacturer = extractXmlTag(xml, 'manufacturer') || '';
    const vidaaCaps = parseVidaaModelDescription(xml);
    const modelName = vidaaCaps?.modelName || extractXmlTag(xml, 'modelName');
    const detected = detectBrandFromText(`${friendlyName} ${manufacturer} ${modelName || ''}`);
    const brand = vidaaCaps ? (detected === 'haier' ? 'haier' : 'toshiba') : detected;
    const renderingUrl = extractUpnpControlUrl(xml, locationUrl, 'RenderingControl');
    const avTransportUrl = extractUpnpControlUrl(xml, locationUrl, 'AVTransport');

    const prevMeta = this.ssdpMetaByIp.get(ip) || {};
    const mergedMeta = {
      friendlyName: friendlyName || prevMeta.friendlyName,
      brand: brand !== 'generic' ? brand : prevMeta.brand || 'generic',
      modelName: modelName || prevMeta.modelName,
      macAddress: vidaaCaps?.macWifi || vidaaCaps?.macEth || prevMeta.macAddress || null,
      altMacAddress: vidaaCaps?.macEth || prevMeta.altMacAddress || null,
      renderingUrl: renderingUrl || prevMeta.renderingUrl,
      avTransportUrl: avTransportUrl || prevMeta.avTransportUrl,
    };
    this.ssdpMetaByIp.set(ip, mergedMeta);

    if (
      brand === 'samsung' ||
      (await isTcpPortOpen(ip, 8001, 350)) ||
      (await isTcpPortOpen(ip, 8002, 350))
    ) {
      const sam = await fetchSamsungInfo(ip, mergedMeta.macAddress, mergedMeta);
      if (sam) return onFound(sam);
      // عدم إسقاط شاشة سامسونج أبداً حتى لو تأخر رد منفذ 8001 لحظياً!
      if (brand === 'samsung') {
        const dispName =
          modelName && !friendlyName.includes(modelName)
            ? `${friendlyName} (${modelName})`
            : friendlyName;
        return onFound({
          id: buildStableDeviceId(ip, 'samsungTizen', mergedMeta.macAddress),
          name: dispName,
          ip,
          port: 8002,
          brand: 'samsung',
          protocol: 'samsungTizen',
          modelName,
          macAddress: mergedMeta.macAddress,
          upnpRenderingControlUrl: mergedMeta.renderingUrl,
          upnpAvTransportUrl: mergedMeta.avTransportUrl,
        });
      }
    }

    if (vidaaCaps || (await isTcpPortOpen(ip, 36669, 350))) {
      const vidaa = await fetchVidaaInfo(ip, mergedMeta.macAddress, mergedMeta);
      if (vidaa) return onFound(vidaa);
    }

    if (await isTcpPortOpen(ip, 6466, 350)) {
      return onFound({
        id: buildStableDeviceId(ip, 'androidTvV2', mergedMeta.macAddress),
        name:
          modelName && !friendlyName.includes(modelName)
            ? `${friendlyName} (${modelName})`
            : friendlyName,
        ip,
        port: 6466,
        brand: brand === 'generic' ? 'toshiba' : brand,
        protocol: 'androidTvV2',
        modelName,
        macAddress: mergedMeta.macAddress,
        upnpRenderingControlUrl: mergedMeta.renderingUrl,
        upnpAvTransportUrl: mergedMeta.avTransportUrl,
      });
    }

    const roku = await fetchRokuInfo(ip, brand, mergedMeta.macAddress);
    if (roku) return onFound(roku);

    if (renderingUrl || avTransportUrl) {
      let port = 1900;
      try {
        port = Number(new URL(locationUrl).port) || 1900;
      } catch (_) {}
      onFound({
        id: buildStableDeviceId(ip, 'dlnaUpnp', mergedMeta.macAddress),
        name: friendlyName,
        ip,
        port,
        brand,
        protocol: 'dlnaUpnp',
        modelName,
        macAddress: mergedMeta.macAddress,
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
          id: buildStableDeviceId(ip, 'androidTvV2', meta?.macAddress),
          name,
          ip,
          port: 6466,
          brand: detected === 'generic' ? meta?.brand || 'toshiba' : detected,
          protocol: 'androidTvV2',
          macAddress: meta?.macAddress || null,
        });
      });

      sock.bind(0, () => {
        try { sock.addMembership('224.0.0.251'); } catch (_) {}
        const query = this._buildMdnsPtrQuery('_androidtvremote2._tcp.local');
        try { sock.send(query, 5353, '224.0.0.251'); } catch (_) {}
        setTimeout(() => {
          try { sock.send(query, 5353, '224.0.0.251'); } catch (_) {}
        }, 700);
      });

      setTimeout(() => {
        try { sock.close(); } catch (_) {}
        resolve();
      }, Math.round(timeoutMs * 0.6));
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

    const enrichmentTasks = [];

    for (const iface of addrs) {
      const parts = iface.ip.split('.');
      if (parts.length !== 4) continue;
      const prefix = `${parts[0]}.${parts[1]}.${parts[2]}`;
      const selfHost = Number(parts[3]);

      const arpMap = this._readArpMap(prefix);
      const aliveIps = [...arpMap.keys()].filter((ip) => ip !== iface.ip && !ip.endsWith('.1'));

      // 1. فحص فوري للأجهزة الموجودة في جدول ARP أولاً (خلال < 400ms)
      if (aliveIps.length > 0) {
        await Promise.all(
          aliveIps.map((ip) =>
            this._probeHostFast(ip, onFound, 450, arpMap.get(ip), enrichmentTasks)
          )
        );
      }

      // 2. مسح كامل الـ 254 عنوان في ~2.2 ثانية فقط (32 عنوان في الدفعة × 280ms) دون انتظار طلبات HTTP البطيئة داخل حلقة الفحص!
      const scannedSet = new Set(aliveIps);
      const remaining = [];
      for (let h = 2; h <= 254; h++) {
        const ip = `${prefix}.${h}`;
        if (h !== selfHost && !scannedSet.has(ip)) remaining.push(ip);
      }

      const batchSize = 32;
      for (let i = 0; i < remaining.length; i += batchSize) {
        const slice = remaining.slice(i, i + batchSize);
        await Promise.all(
          slice.map((ip) => this._probeHostFast(ip, onFound, 280, null, enrichmentTasks))
        );
      }

      // بعد انتهاء المسح ربما امتلأ جدول ARP بعناوين الـ MAC الجديدة للشاشات المكتشفة
      await Promise.allSettled(enrichmentTasks);
    }
  }

  _readArpMap(prefix) {
    const arpMap = new Map();
    try {
      const out = execSync('arp -a').toString('utf8');
      const escapedPrefix = prefix.replace(/\./g, '\\.');
      const re = new RegExp(
        `(${escapedPrefix}\\.\\d+)\\s+([0-9a-f]{2}(?:[-:][0-9a-f]{2}){5})`,
        'gi'
      );
      let m;
      while ((m = re.exec(out)) !== null) {
        const ip = m[1];
        const mac = normalizeMac(m[2]);
        if (!ip.endsWith('.255') && mac) {
          arpMap.set(ip, mac);
        }
      }
    } catch (_) {}
    return arpMap;
  }

  async _probeHostFast(ip, onFound, timeoutMs = 280, knownMac = null, enrichmentTasks = []) {
    const [p8001, p8002, p6466, p36669, p8060, p55000] = await Promise.all([
      isTcpPortOpen(ip, 8001, timeoutMs),
      isTcpPortOpen(ip, 8002, timeoutMs),
      isTcpPortOpen(ip, 6466, timeoutMs),
      isTcpPortOpen(ip, 36669, timeoutMs),
      isTcpPortOpen(ip, 8060, timeoutMs),
      isTcpPortOpen(ip, 55000, timeoutMs),
    ]);

    if (p8001 || p8002) {
      const mac = knownMac || this._lookupSingleArpMac(ip);
      onFound({
        id: buildStableDeviceId(ip, 'samsungTizen', mac),
        name: `شاشة سامسونج (${ip})`,
        ip,
        port: 8002,
        brand: 'samsung',
        protocol: 'samsungTizen',
        macAddress: mac,
      });
      enrichmentTasks.push(
        fetchSamsungInfo(ip, mac, this.ssdpMetaByIp.get(ip)).then((sam) => {
          if (sam) onFound(sam);
        })
      );
    }

    if (p6466) {
      const mac = knownMac || this._lookupSingleArpMac(ip);
      const meta = this.ssdpMetaByIp.get(ip);
      onFound({
        id: buildStableDeviceId(ip, 'androidTvV2', mac || meta?.macAddress),
        name: meta?.friendlyName || `شاشة Android TV (${ip})`,
        ip,
        port: 6466,
        brand: meta?.brand === 'haier' ? 'haier' : 'toshiba',
        protocol: 'androidTvV2',
        macAddress: mac || meta?.macAddress || null,
        modelName: meta?.modelName || null,
      });
    }

    if (p36669) {
      const mac = knownMac || this._lookupSingleArpMac(ip);
      const meta = this.ssdpMetaByIp.get(ip);
      onFound({
        id: buildStableDeviceId(ip, 'vidaaMqtt', meta?.macAddress || mac),
        name: meta?.friendlyName || `شاشة توشيبا VIDAA (${ip})`,
        ip,
        port: 36669,
        brand: meta?.brand === 'haier' ? 'haier' : 'toshiba',
        protocol: 'vidaaMqtt',
        macAddress: meta?.macAddress || mac,
        altMacAddress: meta?.altMacAddress || null,
      });
      enrichmentTasks.push(
        fetchVidaaInfo(ip, mac, meta).then((vidaa) => {
          if (vidaa) onFound(vidaa);
        })
      );
    }

    if (p8060) {
      const mac = knownMac || this._lookupSingleArpMac(ip);
      enrichmentTasks.push(
        fetchRokuInfo(ip, null, mac).then((roku) => {
          if (roku) onFound(roku);
        })
      );
    }

    if (p55000) {
      const mac = knownMac || this._lookupSingleArpMac(ip);
      onFound({
        id: buildStableDeviceId(ip, 'samsungLegacy', mac),
        name: `شاشة سامسونج كلاسيك (${ip})`,
        ip,
        port: 55000,
        brand: 'samsung',
        protocol: 'samsungLegacy',
        macAddress: mac,
      });
    }
  }

  _lookupSingleArpMac(ip) {
    const parts = ip.split('.');
    if (parts.length !== 4) return null;
    const map = this._readArpMap(`${parts[0]}.${parts[1]}.${parts[2]}`);
    return map.get(ip) || null;
  }
}

module.exports = {
  DiscoveryEngine,
  getLocalIpv4Addresses,
  fetchSamsungInfo,
  fetchVidaaInfo,
  normalizeMac,
  buildStableDeviceId,
  isGenericFallbackName,
};
