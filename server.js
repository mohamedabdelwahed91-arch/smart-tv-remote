'use strict';

const fs = require('fs');
const os = require('os');
const net = require('net');
const path = require('path');
const http = require('http');
const { execSync } = require('child_process');

const { DiscoveryEngine, getLocalIpv4Addresses } = require('./node_backend/discovery');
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
// الحالة المركزية + حوض الاتصالات الدائمة بكل الشاشات (Persistent Driver Pool)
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

function loadSavedState() {
  if (!fs.existsSync(SAVED_FILE)) return;
  try {
    const data = JSON.parse(fs.readFileSync(SAVED_FILE, 'utf8'));
    savedDevices = Array.isArray(data.savedDevices) ? data.savedDevices : [];

    // تحديد الشاشة النشطة الأخيرة
    if (data.lastDeviceId) {
      activeDevice = savedDevices.find((d) => d.id === data.lastDeviceId) || savedDevices[0] || null;
    } else {
      activeDevice = savedDevices[0] || null;
    }

    // الاتصال التلقائي الدائم بجميع الشاشات المقترنة المحفوظة عند بدء التشغيل!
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

function upsertSavedDevice(dev) {
  const idx = savedDevices.findIndex((d) => d.id === dev.id);
  if (idx >= 0) {
    const existing = savedDevices[idx];
    const keepName = existing.userRenamed && !dev._forceRename ? existing.name : dev.name || existing.name;
    const cleaned = { ...existing, ...dev, name: keepName };
    delete cleaned._forceRename;
    if (existing.userRenamed) cleaned.userRenamed = true;
    savedDevices[idx] = cleaned;
    if (activeDevice?.id === cleaned.id) {
      activeDevice = cleaned;
    }
    // تحديث كائن الشاشة في القائمة المكتشفة أيضاً
    const dIdx = discoveredDevices.findIndex((d) => d.id === cleaned.id);
    if (dIdx >= 0) discoveredDevices[dIdx] = { ...discoveredDevices[dIdx], ...cleaned };
  } else {
    const cleaned = { ...dev };
    delete cleaned._forceRename;
    savedDevices.unshift(cleaned);
  }
  persistState();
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
async function ensurePersistentConnection(rawDevice, { forceReconnect = false, silentBackground = false } = {}) {
  const saved = savedDevices.find((d) => d.id === rawDevice.id);
  const target = saved
    ? {
        ...rawDevice,
        ...saved,
        name: saved.userRenamed ? saved.name : rawDevice.name || saved.name,
        pairingToken: saved.pairingToken || rawDevice.pairingToken,
        isPaired: Boolean(saved.isPaired || rawDevice.isPaired),
        macAddress: saved.macAddress || rawDevice.macAddress,
        altMacAddress: saved.altMacAddress || rawDevice.altMacAddress,
      }
    : rawDevice;

  upsertSavedDevice(target);

  let driver = driverPool.get(target.id);
  const currentSt = deviceStates.get(target.id)?.state;

  // إذا كانت الشاشة متصلة بالفعل في الحوض الدائم لا نعيد الاتصال من الصفر! Switching فوري 0ms!
  if (driver && !forceReconnect && (currentSt === 'connected' || currentSt === 'connecting' || currentSt === 'awaitingPin' || currentSt === 'awaitingTvApproval')) {
    driver.device = { ...driver.device, ...target };
    broadcastState();
    return driver;
  }

  if (driver) {
    driver.removeAllListeners();
    driver.disconnect();
    driverPool.delete(target.id);
  }

  // في فحص الخلفية الصامت نتأكد أولاً أن منفذ الشاشة مفتوح حتى لا نظهر رسائل خطأ لشاشة مغلقة
  if (silentBackground) {
    const portToProbe = target.protocol === 'samsungTizen' ? 8001 : target.port;
    const reachable =
      (await quickTcpCheck(target.ip, portToProbe, 750)) ||
      (target.protocol === 'samsungTizen' && (await quickTcpCheck(target.ip, 8002, 750)));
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
    deviceStates.set(target.id, {
      state,
      error: silentBackground && state === 'error' ? null : error || null,
    });
    broadcastState();
  });

  driver.on('deviceUpdated', (updated) => {
    upsertSavedDevice(updated);
    broadcastState();
  });

  await driver.connect();
  return driver;
}

async function selectAndConnectDevice(rawDevice, { forceReconnect = false } = {}) {
  const saved = savedDevices.find((d) => d.id === rawDevice.id);
  activeDevice = saved || rawDevice;
  persistState();
  broadcastState();
  await ensurePersistentConnection(activeDevice, { forceReconnect, silentBackground: false });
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

/**
 * مراقب الاتصال الدائم في الخلفية (كل 12 ثانية):
 * 1. يتتبع عنوان الـ MAC في جدول الـ ARP لتحديث الـ IP تلقائياً لو الراوتر غيره!
 * 2. يعيد الاتصال تلقائياً بأي شاشة مقترنة بمجرد فتحها بدون أي تدخل من المستخدم!
 */
function readArpMacToIpMap() {
  const macToIp = new Map();
  try {
    const out = execSync('arp -a').toString('utf8');
    const re = /(\d+\.\d+\.\d+\.\d+)\s+([0-9a-f]{2}(?:-[0-9a-f]{2}){5})\s+dynamic/gi;
    let m;
    while ((m = re.exec(out)) !== null) {
      const ip = m[1];
      const mac = m[2].replace(/-/g, ':').toUpperCase();
      if (!ip.endsWith('.255')) macToIp.set(mac, ip);
    }
  } catch (_) {}
  return macToIp;
}

setInterval(async () => {
  if (savedDevices.length === 0) return;
  const macToIp = readArpMacToIpMap();

  for (const dev of [...savedDevices]) {
    // 1. فحص إذا تغير عنوان IP الشاشة في الراوتر بناءً على عنوان الـ MAC الثابت
    const knownMac = dev.macAddress?.toUpperCase();
    const arpIp = knownMac ? macToIp.get(knownMac) : null;
    if (arpIp && arpIp !== dev.ip) {
      const oldId = dev.id;
      const newId = `${arpIp}_${dev.protocol}`;
      const oldDriver = driverPool.get(oldId);
      if (oldDriver) {
        oldDriver.removeAllListeners();
        oldDriver.disconnect();
        driverPool.delete(oldId);
      }
      deviceStates.delete(oldId);

      dev.ip = arpIp;
      dev.id = newId;
      if (activeDevice?.id === oldId) activeDevice = dev;
      persistState();
      broadcastState();
    }

    // 2. إعادة الاتصال التلقائي الدائم بالشاشات المقترنة (أو الشاشة النشطة المقترنة) فور تشغيلها
    const st = deviceStates.get(dev.id)?.state;
    if (dev.isPaired && st !== 'connected' && st !== 'connecting' && st !== 'awaitingPin') {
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
      const saved = savedDevices.find(
        (s) => s.id === found.id || (s.macAddress && found.macAddress && s.macAddress === found.macAddress)
      );
      const merged = saved
        ? {
            ...found,
            ...saved,
            name: saved.userRenamed ? saved.name : found.name || saved.name,
            macAddress: saved.macAddress || found.macAddress,
            altMacAddress: saved.altMacAddress || found.altMacAddress,
          }
        : found;

      // حفظ أي شاشة مكتشفة تلقائياً في القائمة المحفوظة لتبقى دائماً جاهزة
      upsertSavedDevice(merged);

      const idx = discoveredDevices.findIndex((d) => d.id === merged.id);
      if (idx === -1) {
        discoveredDevices.push(merged);
      } else {
        discoveredDevices[idx] = { ...discoveredDevices[idx], ...merged };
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
  });
  res.end(JSON.stringify(obj));
}

const server = http.createServer(async (req, res) => {
  const urlObj = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
  const pathname = urlObj.pathname;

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

  // تسمية / إعادة تسمية أي شاشة بشكل دائم
  if (req.method === 'POST' && pathname === '/api/rename-device') {
    const body = await readJsonBody(req);
    const targetId = body.id || activeDevice?.id;
    const newName = String(body.name || '').trim();
    if (!targetId || !newName) {
      return sendJson(res, 400, { ok: false, error: 'الاسم مطلوب' });
    }
    const existing =
      savedDevices.find((d) => d.id === targetId) ||
      discoveredDevices.find((d) => d.id === targetId);
    if (!existing) {
      return sendJson(res, 404, { ok: false, error: 'الشاشة غير موجودة' });
    }

    const updated = {
      ...existing,
      name: newName,
      userRenamed: true,
      _forceRename: true,
    };
    upsertSavedDevice(updated);

    const drv = driverPool.get(targetId);
    if (drv) {
      drv.device.name = newName;
      drv.device.userRenamed = true;
    }

    broadcastState();
    return sendJson(res, 200, { ok: true, device: activeDevice });
  }

  // تفعيل / إلغاء التشغيل التلقائي الدائم للسيرفر مع بدء تشغيل الويندوز
  if (req.method === 'POST' && pathname === '/api/autostart') {
    const body = await readJsonBody(req);
    const enabled = setAutoStartEnabled(Boolean(body.enabled));
    broadcastState();
    return sendJson(res, 200, { ok: true, autoStartEnabled: enabled });
  }

  if (req.method === 'POST' && pathname === '/api/add-manual') {
    const body = await readJsonBody(req);
    const ip = String(body.ip || '').trim();
    if (!/^\d{1,3}(\.\d{1,3}){3}$/.test(ip)) {
      return sendJson(res, 400, { ok: false, error: 'عنوان IP غير صالح' });
    }
    const customName = body.name ? String(body.name).trim() : undefined;
    const dev = await discovery.probeSingleIp(ip, {
      customName,
      preferredBrand: body.brand || 'samsung',
      forcedProtocol: body.protocol || undefined,
    });
    if (customName) {
      dev.userRenamed = true;
    }
    if (body.macAddress && String(body.macAddress).trim()) {
      dev.macAddress = String(body.macAddress).trim().toUpperCase();
    }
    selectAndConnectDevice(dev);
    return sendJson(res, 200, { ok: true, device: dev });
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
      id: `${activeDevice.ip}_${body.protocol}`,
      protocol: body.protocol,
      port: ports[body.protocol] || activeDevice.port,
      isPaired: false,
    };
    savedDevices = savedDevices.filter((d) => d.id !== oldId);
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
    'Cache-Control': 'no-cache',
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
    console.log('  📺 ريموت الشاشات الذكي يعمل الآن! (اتصال دائم بكل الشاشات)');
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
