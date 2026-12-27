'use strict';

const dgram = require('dgram');

/**
 * بناء حزمة الـ Magic Packet (102 بايت) لتشغيل الشاشة عبر الواي فاي (Wake-on-LAN)
 */
function buildMagicPacket(macAddress) {
  const cleaned = String(macAddress || '').replace(/[^0-9a-fA-F]/g, '');
  if (cleaned.length !== 12) {
    throw new Error(`عنوان MAC غير صالح: ${macAddress}`);
  }
  const macBytes = Buffer.alloc(6);
  for (let i = 0; i < 6; i++) {
    macBytes[i] = parseInt(cleaned.slice(i * 2, i * 2 + 2), 16);
  }
  const packet = Buffer.alloc(6 + 16 * 6);
  packet.fill(0xff, 0, 6);
  for (let rep = 0; rep < 16; rep++) {
    macBytes.copy(packet, 6 + rep * 6);
  }
  return packet;
}

/**
 * إرسال حزمة Wake-on-LAN 3 مرات إلى عنوان البث العام وعنوان الشبكة الفرعية للشاشة
 */
async function wakeUp(macAddress, targetIp) {
  const packet = buildMagicPacket(macAddress);
  const targets = new Set(['255.255.255.255']);

  if (targetIp && /^\d+\.\d+\.\d+\.\d+$/.test(targetIp)) {
    const parts = targetIp.split('.');
    targets.add(`${parts[0]}.${parts[1]}.${parts[2]}.255`);
    targets.add(targetIp);
  }

  return new Promise((resolve) => {
    const socket = dgram.createSocket('udp4');
    socket.on('error', () => {
      try { socket.close(); } catch (_) {}
      resolve(false);
    });

    socket.bind(0, () => {
      try {
        socket.setBroadcast(true);
      } catch (_) {}

      let attempt = 0;
      const sendWave = () => {
        for (const addr of targets) {
          socket.send(packet, 9, addr);
          socket.send(packet, 7, addr);
        }
        attempt++;
        if (attempt < 3) {
          setTimeout(sendWave, 75);
        } else {
          setTimeout(() => {
            try { socket.close(); } catch (_) {}
            resolve(true);
          }, 60);
        }
      };
      sendWave();
    });
  });
}

module.exports = { buildMagicPacket, wakeUp };
