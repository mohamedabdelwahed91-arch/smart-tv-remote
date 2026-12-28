'use strict';

const fs = require('fs');
const net = require('net');
const path = require('path');
const http = require('http');
const { execSync } = require('child_process');

const {
  DiscoveryEngine,
  getLocalIpv4Addresses,
  normalizeMac,
  buildStableDeviceId,
  isGenericFallbackName,
} = require('./node_backend/discovery');
const { generateQrSvg } = require('./node_backend/qr_svg');
const { SamsungTizenDriver } = require('./node_backend/drivers/samsung_tizen');
const { SamsungLegacyDriver } = require('./node_backend/drivers/samsung_legacy');
const { AndroidTvDriver } = require('./node_backend/drivers/android_tv');
const { VidaaMqttDriver } = require('./node_backend/drivers/vidaa_mqtt');
const { RokuEcpDriver, DlnaUpnpDriver } = require('./node_backend/drivers/roku_dlna');

const ROOT_DIR = __dirname;
const DATA_DIR = path.join(ROOT_DIR, 'data');
const WEB_DIR = path.join(ROOT_DIR, 'web_pwa');
const SAVED_FILE = path.join(DATA_DIR, 'saved_tvs.json');

// مسار بدء التشغيل التلقائي مع الويندوز (Windows Startup)
const STARTUP_VBS_PATH =
  process.platform === 'win32' && process.env.APPDATA
    ? path.join(
        process.env.APPDATA,
        'Microsoft',
        'Windows',
        'Start Menu',
        'Programs',
        'Startup',
        'SmartTvRemoteAutoStart.vbs'
      )
    : null;

fs.mkdirSync(DATA_DIR, { recursive: true });

// ---------------------------------------------------------------------------
// سجل الأجهزة الدائم (Permanent Registered TVs) + حوض الاتصالات المتزامنة
// يدعم عدداً غير محدود من الشاشات من نفس الماركة (سامسونج 1، سامسونج 2، توشيبا، هاير...)
// ---------------------------------------------------------------------------
const discovery = new DiscoveryEngine();
let savedDevices = [];
let discoveredDevices = [];
let activeDevice = null;

/** @type {Map<string, any>} */
const driverPool = new Map();
/** @type {Map<string, { state: string, error: string | null }>} */
const deviceStates = new Map();

let isScanning = false;
let activePort = Number(process.env.PORT) || 3000;
const sseClients = new Set();

function isAutoStartEnabled() {
  if (!STARTUP_VBS_PATH) return false;
  return fs.existsSync(STARTUP_VBS_PATH);
}

function setAutoStartEnabled(enable) {
  if (!STARTUP_VBS_PATH) return false;
  try {
    if (enable) {
      const nodeExe = process.execPath;
      const serverScript = path.join(ROOT_DIR, 'server.js');
      const vbsContent = [
        'Set WshShell = CreateObject("WScript.Shell")',
        `WshShell.CurrentDirectory = "${ROOT_DIR}"`,
        `WshShell.Run """${nodeExe}"" ""${serverScript}""", 0, False`,
        '',
      ].join('\r\n');
      fs.writeFileSync(STARTUP_VBS_PATH, vbsContent, 'utf8');
    } else if (fs.existsSync(STARTUP_VBS_PATH)) {
      fs.unlinkSync(STARTUP_VBS_PATH);
    }
    return isAutoStartEnabled();
  } catch (_) {
    return isAutoStartEnabled();
  }
}

function getActiveState() {
  if (!activeDevice) return { state: 'disconnected', error: null };
  return deviceStates.get(activeDevice.id) || { state: 'disconnected', error: null };
}

/**
 * مطابقة ذكية تعتمد على عنوان الـ MAC أولاً لمنع تداخل شاشتين من نفس الماركة حتى لو الراوتر بدّل عناوين الـ IP بينهما!
 */
function findMatchingSavedIndex(candidate) {
  if (!candidate) return -1;
  const candMac = normalizeMac(candidate.macAddress);
  const candAltMac = normalizeMac(candidate.altMacAddress);

  // 1. المطابقة القطعية بعنوان الـ MAC الفيزيائي للشاشة
  if (candMac || candAltMac) {
    const byMac = savedDevices.findIndex((s) => {
      const sMac = normalizeMac(s.macAddress);
      const sAlt = normalizeMac(s.altMacAddress);
      return (
        (candMac && (candMac === sMac || candMac === sAlt)) ||
        (candAltMac && (candAltMac === sMac || candAltMac === sAlt))
      );
    });
    if (byMac >= 0) return byMac;
  }

  // 2. المطابقة بمعرف الشاشة الثابت (id) بشرط عدم تعارض الـ MAC بين شاشتين مختلفتين!
  if (candidate.id) {
    const byId = savedDevices.findIndex((s) => {
      if (s.id !== candidate.id) return false;
      const sMac = normalizeMac(s.macAddress);
      if (candMac && sMac && candMac !== sMac) return false;
      return true;
    });
    if (byId >= 0) return byId;
  }

  // 3. المطابقة بـ IP + Protocol فقط إذا لم يكن لأحدهما MAC معروف مختلف (مثلاً شاشة سُجلت يدوياً بالـ IP وهي مغلقة ثم فُتحت)
  if (candidate.ip && candidate.protocol) {
    const byIp = savedDevices.findIndex((s) => {
      if (s.ip !== candidate.ip || s.protocol !== candidate.protocol) return false;
      const sMac = normalizeMac(s.macAddress);
      if (candMac && sMac && candMac !== sMac) return false;
      return true;
    });
    if (byIp >= 0) return byIp;
  }

  return -1;
}

/**
 * دمج بيانات الشاشة المسجلة دائماً مع أحدث بيانات الشبكة الحية دون فقدان التوكن أو الاسم أو الـ IP الجديد!
 */
function mergeSavedWithIncoming(existing, incoming, { forceRename = false } = {}) {
  const mergedMac = normalizeMac(incoming.macAddress) || normalizeMac(existing.macAddress);
  const mergedAltMac =
    normalizeMac(incoming.altMacAddress) || normalizeMac(existing.altMacAddress);
  const protocol = incoming.protocol || existing.protocol;
  const liveIp = incoming.ip || existing.ip;
  const stableId = buildStableDeviceId(liveIp, protocol, mergedMac);

  let chosenName = existing.name;
  if (forceRename && incoming.name) {
    chosenName = incoming.name;
  } else if (!existing.userRenamed) {
    if (incoming.name && !isGenericFallbackName(incoming.name)) {
      chosenName = incoming.name;
    } else if (!chosenName) {
      chosenName = incoming.name;
    }
  }

  const chosenBrand = existing.userEditedBrand
    ? existing.brand
    : incoming.brand && incoming.brand !== 'generic'
    ? incoming.brand
    : existing.brand || 'samsung';

  const ipChanged = existing.ip && liveIp && existing.ip !== liveIp;

  return {
    ...existing,
    ...incoming,
    id: stableId,
    ip: liveIp,
    port: incoming.port || existing.port,
    protocol,
    brand: chosenBrand,
    name: chosenName,
    room: incoming.room !== undefined ? incoming.room : existing.room || null,
    userRenamed: Boolean(existing.userRenamed || incoming.userRenamed || forceRename),
    userEditedBrand: Boolean(existing.userEditedBrand || incoming.userEditedBrand),
    macAddress: mergedMac,
    altMacAddress: mergedAltMac,
    modelName: incoming.modelName || existing.modelName || null,
    pairingToken:
      incoming.pairingToken !== undefined
        ? incoming.pairingToken || existing.pairingToken || null
        : existing.pairingToken || null,
    isPaired:
      incoming.isPaired !== undefined
        ? Boolean(incoming.isPaired || existing.isPaired)
        : Boolean(existing.isPaired),
    isRegistered: true,
    upnpRenderingControlUrl: ipChanged
      ? incoming.upnpRenderingControlUrl || null
      : incoming.upnpRenderingControlUrl || existing.upnpRenderingControlUrl || null,
    upnpAvTransportUrl: ipChanged
      ? incoming.upnpAvTransportUrl || null
      : incoming.upnpAvTransportUrl || existing.upnpAvTransportUrl || null,
    dialAppsUrl: ipChanged
      ? incoming.dialAppsUrl || null
      : incoming.dialAppsUrl || existing.dialAppsUrl || null,
  };
}

function migrateDriverKey(oldId, newDevice) {
  if (!oldId || oldId === newDevice.id) return;
  const drv = driverPool.get(oldId);
  const st = deviceStates.get(oldId);
  if (drv) {
    driverPool.delete(oldId);
    drv.device = { ...drv.device, ...newDevice };
    driverPool.set(newDevice.id, drv);
  }
  if (st) {
    deviceStates.delete(oldId);
    deviceStates.set(newDevice.id, st);
  }
  if (activeDevice?.id === oldId) {
    activeDevice = newDevice;
  }
}

function loadSavedState() {
  if (!fs.existsSync(SAVED_FILE)) return;
  try {
    const data = JSON.parse(fs.readFileSync(SAVED_FILE, 'utf8'));
    const rawList = Array.isArray(data.savedDevices) ? data.savedDevices : [];
    const migrated = [];

    for (const raw of rawList) {
      if (!raw || !raw.ip || !raw.protocol) continue;
      const normMac = normalizeMac(raw.macAddress);
      const stableId = buildStableDeviceId(raw.ip, raw.protocol, normMac);
      let prettyName = raw.name;
      if (
        !raw.userRenamed &&
        raw.protocol === 'vidaaMqtt' &&
        raw.modelName &&
        isGenericFallbackName(raw.name)
      ) {
        prettyName = `توشيبا ${raw.modelName}`;
      }
      const cleanDev = {
        ...raw,
        id: stableId,
        name: prettyName,
        macAddress: normMac,
        altMacAddress: normalizeMac(raw.altMacAddress),
        isRegistered: true,
      };
      // منع أي تكرار لنفس الـ MAC
      const dupIdx = migrated.findIndex(
        (m) =>
          (normMac && m.macAddress === normMac) ||
          m.id === cleanDev.id
      );
      if (dupIdx >= 0) {
        migrated[dupIdx] = mergeSavedWithIncoming(migrated[dupIdx], cleanDev);
      } else {
        migrated.push(cleanDev);
      }
    }

    savedDevices = migrated;

    if (data.lastDeviceId) {
      activeDevice =
        savedDevices.find(
          (d) =>
            d.id === data.lastDeviceId ||
            `${d.ip}_${d.protocol}` === data.lastDeviceId
        ) ||
        savedDevices[0] ||
        null;
    } else {
      activeDevice = savedDevices[0] || null;
    }

    persistState();

    // الاتصال التلقائي الدائم بجميع الشاشات المسجلة عند بدء التشغيل!
    setTimeout(() => {
      for (const dev of savedDevices) {
        if (dev.isPaired || dev.id === activeDevice?.id) {
          ensurePersistentConnection(dev, { silentBackground: dev.id !== activeDevice?.id });
        }
      }
    }, 300);
  } catch (_) {}
}

function persistState() {
  try {
    fs.writeFileSync(
      SAVED_FILE,
      JSON.stringify(
        {
          savedDevices,
          lastDeviceId: activeDevice?.id || null,
        },
        null,
        2
      ),
      'utf8'
    );
  } catch (_) {}
}

/**
 * تسجيل / تحديث شاشة في سجل الأجهزة الدائم (أجهزتي المسجلة)
 */
function upsertSavedDevice(dev, { forceRename = false } = {}) {
  const idx = findMatchingSavedIndex(dev);
  let result;

  if (idx >= 0) {
    const prev = savedDevices[idx];
    const oldId = prev.id;
    result = mergeSavedWithIncoming(prev, dev, { forceRename });
    delete result._forceRename;
    savedDevices[idx] = result;
    migrateDriverKey(oldId, result);
    if (activeDevice?.id === result.id) {
      activeDevice = result;
    }
  } else {
    const normMac = normalizeMac(dev.macAddress);
    result = {
      ...dev,
      id: buildStableDeviceId(dev.ip, dev.protocol, normMac),
      macAddress: normMac,
      altMacAddress: normalizeMac(dev.altMacAddress),
      isRegistered: true,
    };
    delete result._forceRename;
    savedDevices.push(result);
  }

  // مزامنة القائمة المكتشفة إن وجدت
  const dIdx = discoveredDevices.findIndex(
    (d) =>
      d.id === result.id ||
      (result.macAddress && normalizeMac(d.macAddress) === result.macAddress) ||
      (d.ip === result.ip && d.protocol === result.protocol)
  );
  if (dIdx >= 0) {
    discoveredDevices[dIdx] = { ...discoveredDevices[dIdx], ...result };
  }

  persistState();
  return result;
}

function getPhoneUrls() {
  const ips = getLocalIpv4Addresses();
  return ips.map((item) => ({
    name: item.name,
    ip: item.ip,
    isWifi: item.isWifi,
    url: `http://${item.ip}:${activePort}`,
  }));
}

function buildPublicSnapshot() {
  const phoneUrls = getPhoneUrls();
  const primaryUrl = phoneUrls[0]?.url || `http://localhost:${activePort}`;
  const activeSt = getActiveState();

  const statesObj = {};
  for (const [id, st] of deviceStates.entries()) {
    statesObj[id] = st.state;
  }

  const activeDrv = activeDevice ? driverPool.get(activeDevice.id) : null;

  return {
    activeDevice,
    connectionState: activeSt.state,
    errorMessage: activeSt.error,
    currentVolume: activeDrv?.currentVolume ?? null,
    deviceStates: statesObj,
    savedDevices,
    discoveredDevices,
    isScanning,
    autoStartEnabled: isAutoStartEnabled(),
    phoneUrls,
    primaryUrl,
    qrSvg: generateQrSvg(primaryUrl, 190),
  };
}

function broadcastState() {
  const payload = `data: ${JSON.stringify(buildPublicSnapshot())}\n\n`;
  for (const res of sseClients) {
    try {
      res.write(payload);
    } catch (_) {
      sseClients.delete(res);
    }
  }
}

function createDriver(device) {
  switch (device.protocol) {
    case 'samsungTizen':
      return new SamsungTizenDriver(device);
    case 'samsungLegacy':
      return new SamsungLegacyDriver(device);
    case 'androidTvV2':
      return new AndroidTvDriver(device, DATA_DIR);
    case 'vidaaMqtt':
      return new VidaaMqttDriver(device);
    case 'rokuEcp':
      return new RokuEcpDriver(device);
    case 'dlnaUpnp':
      return new DlnaUpnpDriver(device);
    default:
      return new AndroidTvDriver(device, DATA_DIR);
  }
}

/**
 * فتح اتصال دائم بالشاشة والاحتفاظ به في driverPool دون قطع اتصال الشاشات الأخرى!
 */
async function ensurePersistentConnection(
  rawDevice,
  { forceReconnect = false, silentBackground = false } = {}
) {
  const target = upsertSavedDevice(rawDevice);

  let driver = driverPool.get(target.id);
  const currentSt = deviceStates.get(target.id)?.state;

  if (
    driver &&
    !forceReconnect &&
    (currentSt === 'connected' ||
      currentSt === 'connecting' ||
      currentSt === 'awaitingPin' ||
      currentSt === 'awaitingTvApproval')
  ) {
    driver.device = { ...driver.device, ...target };
    broadcastState();
    return driver;
  }

  if (driver) {
    driver.removeAllListeners();
    driver.disconnect();
    driverPool.delete(target.id);
  }

  if (silentBackground) {
    const portToProbe = target.protocol === 'samsungTizen' ? 8002 : target.port;
    const reachable =
      (await quickTcpCheck(target.ip, portToProbe, 700)) ||
      (target.protocol === 'samsungTizen' && (await quickTcpCheck(target.ip, 8001, 700)));
    if (!reachable) {
      deviceStates.set(target.id, { state: 'disconnected', error: null });
      broadcastState();
      return null;
    }
  }

  driver = createDriver(target);
  driverPool.set(target.id, driver);
  deviceStates.set(target.id, { state: 'connecting', error: null });
  broadcastState();

  driver.on('state', ({ state, error }) => {
    const curId = driver.device?.id || target.id;
    deviceStates.set(curId, {
      state,
      error: silentBackground && state === 'error' ? null : error || null,
    });
    broadcastState();
  });

  driver.on('deviceUpdated', (updated) => {
    const oldId = driver.device?.id || target.id;
    const saved = upsertSavedDevice(updated);
    driver.device = { ...driver.device, ...saved };
    migrateDriverKey(oldId, saved);
    broadcastState();
  });

  await driver.connect();
  return driver;
}

async function selectAndConnectDevice(rawDevice, { forceReconnect = false } = {}) {
  const registered = upsertSavedDevice(rawDevice);
  activeDevice = registered;
  persistState();
  broadcastState();
  await ensurePersistentConnection(registered, { forceReconnect, silentBackground: false });
}

function quickTcpCheck(ip, port, timeoutMs = 700) {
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

function readArpMacToIpMap() {
  const macToIp = new Map();
  try {
    const out = execSync('arp -a').toString('utf8');
    const re = /(\d+\.\d+\.\d+\.\d+)\s+([0-9a-f]{2}(?:[-:][0-9a-f]{2}){5})/gi;
    let m;
    while ((m = re.exec(out)) !== null) {
      const ip = m[1];
      const mac = normalizeMac(m[2]);
      if (!ip.endsWith('.255') && mac) macToIp.set(mac, ip);
    }
  } catch (_) {}
  return macToIp;
}

// مراقب الاتصال الدائم في الخلفية كل 12 ثانية لجميع الشاشات المسجلة (حتى لو أكثر من شاشة سامسونج وتوشيبا معاً!)
setInterval(async () => {
  if (savedDevices.length === 0) return;
  const macToIp = readArpMacToIpMap();

  for (const dev of [...savedDevices]) {
    const knownMac = normalizeMac(dev.macAddress);
    const arpIp = knownMac ? macToIp.get(knownMac) : null;
    if (arpIp && arpIp !== dev.ip) {
      const oldDrv = driverPool.get(dev.id);
      if (oldDrv) {
        oldDrv.removeAllListeners();
        oldDrv.disconnect();
        driverPool.delete(dev.id);
      }
      deviceStates.delete(dev.id);
      upsertSavedDevice({ ...dev, ip: arpIp });
      broadcastState();
    }

    const st = deviceStates.get(dev.id)?.state;
    if (
      dev.isPaired &&
      st !== 'connected' &&
      st !== 'connecting' &&
      st !== 'awaitingPin' &&
      st !== 'awaitingTvApproval'
    ) {
      await ensurePersistentConnection(dev, { silentBackground: true });
    }
  }
}, 12000);

async function triggerScan() {
  if (isScanning) return;
  isScanning = true;
  discoveredDevices = [];
  broadcastState();

  try {
    await discovery.scanNetwork((found) => {
      const savedIdx = findMatchingSavedIndex(found);
      let displayDev = found;

      if (savedIdx >= 0) {
        // الشاشة مسجلة دائماً بالفعل: نحدّث الـ IP الحي وبياناتها دون إنشاء نسخة مكررة أو مسح اسمها المخصص!
        displayDev = upsertSavedDevice(found);
        // إذا كانت مقترنة أو غير متصلة نربطها في الخلفية تلقائياً فور ظهورها
        const st = deviceStates.get(displayDev.id)?.state;
        if (displayDev.isPaired && st !== 'connected' && st !== 'connecting') {
          ensurePersistentConnection(displayDev, { silentBackground: true });
        }
      } else {
        displayDev = { ...found, isRegistered: false };
      }

      const idx = discoveredDevices.findIndex(
        (d) =>
          d.id === displayDev.id ||
          (displayDev.macAddress && normalizeMac(d.macAddress) === displayDev.macAddress) ||
          (d.ip === displayDev.ip && d.protocol === displayDev.protocol)
      );
      if (idx === -1) {
        discoveredDevices.push(displayDev);
      } else {
        discoveredDevices[idx] = { ...discoveredDevices[idx], ...displayDev };
      }
      broadcastState();
    });
  } finally {
    isScanning = false;
    broadcastState();
  }
}

// ---------------------------------------------------------------------------
// خادم HTTP + REST API + SSE + ملفات تطبيق الموبايل PWA
// ---------------------------------------------------------------------------
const MIME_TYPES = {
  '.html': 'text/html; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.ico': 'image/x-icon',
};

function readJsonBody(req) {
  return new Promise((resolve) => {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      try {
        resolve(JSON.parse(Buffer.concat(chunks).toString('utf8') || '{}'));
      } catch (_) {
        resolve({});
      }
    });
  });
}

function sendJson(res, status, obj) {
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
    'Access-Control-Allow-Origin': '*',
  });
  res.end(JSON.stringify(obj));
}

const server = http.createServer(async (req, res) => {
  const urlObj = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
  const pathname = urlObj.pathname;

  if (req.method === 'OPTIONS') {
    res.writeHead(204, {
      'Access-Control-Allow-Origin': '*',
      'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
      'Access-Control-Allow-Headers': 'Content-Type',
    });
    return res.end();
  }

  if (req.method === 'GET' && pathname === '/api/events') {
    res.writeHead(200, {
      'Content-Type': 'text/event-stream; charset=utf-8',
      'Cache-Control': 'no-cache, no-transform',
      Connection: 'keep-alive',
    });
    res.write(`data: ${JSON.stringify(buildPublicSnapshot())}\n\n`);
    sseClients.add(res);
    req.on('close', () => sseClients.delete(res));
    return;
  }

  if (req.method === 'GET' && pathname === '/api/state') {
    return sendJson(res, 200, buildPublicSnapshot());
  }

  if (req.method === 'POST' && pathname === '/api/scan') {
    triggerScan();
    return sendJson(res, 200, { ok: true });
  }

  // تسجيل شاشة مكتشفة بشكل دائم في أجهزتي دون إغلاق نافذة البحث (أو مع الاتصال الفوري)
  if (req.method === 'POST' && pathname === '/api/register-device') {
    const body = await readJsonBody(req);
    const dev =
      body.device ||
      discoveredDevices.find((d) => d.id === body.deviceId) ||
      savedDevices.find((d) => d.id === body.deviceId);
    if (!dev) return sendJson(res, 400, { ok: false, error: 'الشاشة غير موجودة' });
    const customName = body.name ? String(body.name).trim() : null;
    const saved = upsertSavedDevice(
      {
        ...dev,
        ...(customName ? { name: customName, userRenamed: true } : {}),
        ...(body.room ? { room: String(body.room).trim() } : {}),
      },
      { forceRename: Boolean(customName) }
    );
    if (!activeDevice) {
      activeDevice = saved;
      persistState();
    }
    if (body.connectNow) {
      selectAndConnectDevice(saved);
    } else {
      ensurePersistentConnection(saved, { silentBackground: true });
      broadcastState();
    }
    return sendJson(res, 200, { ok: true, device: saved });
  }

  if (req.method === 'POST' && pathname === '/api/connect') {
    const body = await readJsonBody(req);
    const dev =
      body.device ||
      savedDevices.find((d) => d.id === body.deviceId) ||
      discoveredDevices.find((d) => d.id === body.deviceId);
    if (!dev) return sendJson(res, 400, { ok: false, error: 'الشاشة غير موجودة' });
    selectAndConnectDevice(dev);
    return sendJson(res, 200, { ok: true });
  }

  if (req.method === 'POST' && pathname === '/api/reconnect') {
    if (activeDevice) {
      selectAndConnectDevice(activeDevice, { forceReconnect: true });
    }
    return sendJson(res, 200, { ok: true });
  }

  // تعديل شامل لبيانات أي شاشة مسجلة (الاسم، الغرفة، الماركة، الـ IP، الـ MAC، البروتوكول)
  if (
    req.method === 'POST' &&
    (pathname === '/api/rename-device' || pathname === '/api/update-device')
  ) {
    const body = await readJsonBody(req);
    const targetId = body.id || activeDevice?.id;
    const existing =
      savedDevices.find((d) => d.id === targetId) ||
      discoveredDevices.find((d) => d.id === targetId);
    if (!existing) {
      return sendJson(res, 404, { ok: false, error: 'الشاشة غير موجودة' });
    }

    const newName = body.name !== undefined ? String(body.name).trim() : existing.name;
    if (!newName) {
      return sendJson(res, 400, { ok: false, error: 'الاسم مطلوب' });
    }

    const newIp = body.ip && /^\d{1,3}(\.\d{1,3}){3}$/.test(String(body.ip).trim())
      ? String(body.ip).trim()
      : existing.ip;
    const newProto = body.protocol || existing.protocol;
    const newBrand = body.brand || existing.brand;
    const newMac =
      body.macAddress !== undefined
        ? normalizeMac(body.macAddress) || existing.macAddress
        : existing.macAddress;

    const ports = {
      samsungTizen: 8002,
      samsungLegacy: 55000,
      androidTvV2: 6466,
      vidaaMqtt: 36669,
      rokuEcp: 8060,
      dlnaUpnp: 1900,
    };

    const connectionChanged = newIp !== existing.ip || newProto !== existing.protocol;
    if (connectionChanged) {
      const oldDrv = driverPool.get(existing.id);
      if (oldDrv) {
        oldDrv.removeAllListeners();
        oldDrv.disconnect();
        driverPool.delete(existing.id);
      }
      deviceStates.delete(existing.id);
    }

    const idx = savedDevices.findIndex((d) => d.id === existing.id);
    const newId = buildStableDeviceId(newIp, newProto, newMac);
    const updated = {
      ...existing,
      id: newId,
      name: newName,
      room: body.room !== undefined ? String(body.room || '').trim() || null : existing.room || null,
      ip: newIp,
      brand: newBrand,
      protocol: newProto,
      port: newProto !== existing.protocol ? ports[newProto] || existing.port : existing.port,
      macAddress: newMac,
      userRenamed: true,
      userEditedBrand: body.brand ? true : Boolean(existing.userEditedBrand),
      isRegistered: true,
    };

    if (idx >= 0) {
      savedDevices[idx] = updated;
    } else {
      savedDevices.push(updated);
    }

    migrateDriverKey(existing.id, updated);
    if (activeDevice?.id === existing.id || activeDevice?.id === updated.id) {
      activeDevice = updated;
    }

    const drv = driverPool.get(updated.id);
    if (drv) {
      drv.device = { ...drv.device, ...updated };
    } else if (connectionChanged && activeDevice?.id === updated.id) {
      ensurePersistentConnection(updated, { forceReconnect: true });
    }

    persistState();
    broadcastState();
    return sendJson(res, 200, { ok: true, device: updated });
  }

  if (req.method === 'POST' && pathname === '/api/autostart') {
    const body = await readJsonBody(req);
    const enabled = setAutoStartEnabled(Boolean(body.enabled));
    broadcastState();
    return sendJson(res, 200, { ok: true, autoStartEnabled: enabled });
  }

  // تسجيل جهاز جديد بشكل دائم (يعمل حتى لو الشاشة مغلقة حالياً بدون أي فشل!)
  if (req.method === 'POST' && pathname === '/api/add-manual') {
    const body = await readJsonBody(req);
    const ip = String(body.ip || '').trim();
    if (!/^\d{1,3}(\.\d{1,3}){3}$/.test(ip)) {
      return sendJson(res, 400, { ok: false, error: 'عنوان IP غير صالح' });
    }
    const customName = body.name ? String(body.name).trim() : undefined;
    const manualMac = normalizeMac(body.macAddress);
    const dev = await discovery.probeSingleIp(ip, {
      customName,
      preferredBrand: body.brand || 'samsung',
      forcedProtocol: body.protocol || undefined,
      knownMac: manualMac,
    });
    if (customName) {
      dev.name = customName;
      dev.userRenamed = true;
    }
    if (body.brand) {
      dev.brand = body.brand;
      dev.userEditedBrand = true;
    }
    if (body.room) {
      dev.room = String(body.room).trim();
    }
    if (manualMac) {
      dev.macAddress = manualMac;
    }

    const saved = upsertSavedDevice(dev, { forceRename: Boolean(customName) });
    if (body.saveOnly) {
      if (!activeDevice) {
        activeDevice = saved;
        persistState();
      }
      ensurePersistentConnection(saved, { silentBackground: true });
      broadcastState();
    } else {
      selectAndConnectDevice(saved);
    }
    return sendJson(res, 200, { ok: true, device: saved });
  }

  if (req.method === 'POST' && pathname === '/api/switch-protocol') {
    const body = await readJsonBody(req);
    if (!activeDevice || !body.protocol) {
      return sendJson(res, 400, { ok: false });
    }
    const oldId = activeDevice.id;
    const oldDrv = driverPool.get(oldId);
    if (oldDrv) {
      oldDrv.removeAllListeners();
      oldDrv.disconnect();
      driverPool.delete(oldId);
    }
    deviceStates.delete(oldId);

    const ports = {
      samsungTizen: 8002,
      samsungLegacy: 55000,
      androidTvV2: 6466,
      vidaaMqtt: 36669,
      rokuEcp: 8060,
      dlnaUpnp: 1900,
    };
    const updated = {
      ...activeDevice,
      id: buildStableDeviceId(activeDevice.ip, body.protocol, activeDevice.macAddress),
      protocol: body.protocol,
      port: ports[body.protocol] || activeDevice.port,
      isPaired: false,
      isRegistered: true,
    };
    savedDevices = savedDevices.map((d) => (d.id === oldId ? updated : d));
    selectAndConnectDevice(updated, { forceReconnect: true });
    return sendJson(res, 200, { ok: true });
  }

  if (req.method === 'POST' && pathname === '/api/refresh-pin') {
    const drv = activeDevice ? driverPool.get(activeDevice.id) : null;
    if (drv && typeof drv.requestNewPin === 'function') {
      await drv.requestNewPin();
    } else if (activeDevice) {
      await selectAndConnectDevice(activeDevice, { forceReconnect: true });
    }
    return sendJson(res, 200, { ok: true });
  }

  if (req.method === 'POST' && pathname === '/api/pin') {
    const body = await readJsonBody(req);
    const drv = activeDevice ? driverPool.get(activeDevice.id) : null;
    if (drv && typeof drv.submitPairingPin === 'function') {
      await drv.submitPairingPin(body.pin);
    }
    return sendJson(res, 200, { ok: true });
  }

  if (req.method === 'POST' && pathname === '/api/volume') {
    const body = await readJsonBody(req);
    if (!activeDevice) return sendJson(res, 400, { ok: false });
    let drv = driverPool.get(activeDevice.id);
    if (!drv) {
      drv = await ensurePersistentConnection(activeDevice);
    }
    if (drv && typeof drv.setExactVolume === 'function') {
      await drv.setExactVolume(body.volume);
      broadcastState();
    }
    return sendJson(res, 200, { ok: true, volume: drv?.currentVolume ?? null });
  }

  if (req.method === 'POST' && pathname === '/api/source') {
    const body = await readJsonBody(req);
    if (!activeDevice || !body.source) return sendJson(res, 400, { ok: false });
    let drv = driverPool.get(activeDevice.id);
    if (!drv) {
      drv = await ensurePersistentConnection(activeDevice);
    }
    if (drv) {
      if (typeof drv.changeSource === 'function') {
        await drv.changeSource(body.source);
      } else {
        await drv.sendKey('source');
      }
    }
    return sendJson(res, 200, { ok: true });
  }

  if (req.method === 'POST' && pathname === '/api/key') {
    const body = await readJsonBody(req);
    if (!activeDevice) {
      return sendJson(res, 400, { ok: false, error: 'اختر شاشة أولاً من الأعلى للاتصال بها.' });
    }
    let drv = driverPool.get(activeDevice.id);
    if (!drv) {
      drv = await ensurePersistentConnection(activeDevice);
    }
    if (drv) {
      await drv.sendKey(body.key);
    }
    return sendJson(res, 200, { ok: true });
  }

  if (req.method === 'POST' && pathname === '/api/text') {
    const body = await readJsonBody(req);
    const drv = activeDevice ? driverPool.get(activeDevice.id) : null;
    if (drv && body.text) {
      await drv.sendText(body.text);
    }
    return sendJson(res, 200, { ok: true });
  }

  if (req.method === 'POST' && pathname === '/api/app') {
    const body = await readJsonBody(req);
    if (!activeDevice || !body.app) return sendJson(res, 400, { ok: false });
    let drv = driverPool.get(activeDevice.id);
    if (!drv) {
      drv = await ensurePersistentConnection(activeDevice);
    }
    if (drv) {
      await drv.launchApp(body.app);
    }
    return sendJson(res, 200, { ok: true });
  }

  if (req.method === 'POST' && pathname === '/api/delete-device') {
    const body = await readJsonBody(req);
    const drv = driverPool.get(body.id);
    if (drv) {
      drv.removeAllListeners();
      drv.disconnect();
      driverPool.delete(body.id);
    }
    deviceStates.delete(body.id);
    savedDevices = savedDevices.filter((d) => d.id !== body.id);
    if (activeDevice?.id === body.id) {
      activeDevice = savedDevices[0] || null;
    }
    persistState();
    broadcastState();
    return sendJson(res, 200, { ok: true });
  }

  const relPath = pathname === '/' ? 'index.html' : pathname.replace(/^\/+/, '');
  const safePath = path.normalize(path.join(WEB_DIR, relPath));
  if (
    !safePath.startsWith(WEB_DIR) ||
    !fs.existsSync(safePath) ||
    fs.statSync(safePath).isDirectory()
  ) {
    res.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
    return res.end('Not Found');
  }

  const ext = path.extname(safePath).toLowerCase();
  res.writeHead(200, {
    'Content-Type': MIME_TYPES[ext] || 'application/octet-stream',
    'Cache-Control': 'no-store, no-cache, must-revalidate',
  });
  fs.createReadStream(safePath).pipe(res);
});

function startServer(portToTry) {
  activePort = portToTry;
  server.once('error', (err) => {
    if (err.code === 'EADDRINUSE' && portToTry < 3010) {
      startServer(portToTry + 1);
    } else {
      console.error('Server error:', err);
    }
  });

  server.listen(portToTry, '0.0.0.0', () => {
    loadSavedState();
    const urls = getPhoneUrls();
    console.log('\n============================================================');
    console.log('  📺 ريموت الشاشات الذكي v1.2.0 يعمل الآن! (أجهزة متعددة مسجلة دائماً)');
    console.log('============================================================');
    console.log(`  💻 على الكمبيوتر: http://localhost:${activePort}`);
    if (urls.length > 0) {
      console.log('  📱 على الموبايل:');
      for (const u of urls) {
        console.log(`     👉 ${u.url}   (${u.name})`);
      }
    }
    console.log('============================================================\n');
  });
}

process.on('uncaughtException', (err) => {
  console.error('[SafeGuard] Uncaught error:', err.message);
});
process.on('unhandledRejection', (err) => {
  console.error('[SafeGuard] Unhandled rejection:', err);
});

if (require.main === module) {
  startServer(activePort);
}

module.exports = { server, startServer, setAutoStartEnabled };
