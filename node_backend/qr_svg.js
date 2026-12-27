'use strict';

/**
 * مولد رمز QR Code SVG حقيقي وقابل للمسح بكاميرا أي هاتف (Byte Mode, ECC Level L, Versions 1-4)
 * مكتوب بلغة JavaScript النقية بدون أي مكتبات خارجية لتسهيل فتح الريموت على الموبايل فوراً!
 */

const EXP = new Uint8Array(512);
const LOG = new Uint8Array(256);
(() => {
  let x = 1;
  for (let i = 0; i < 255; i++) {
    EXP[i] = x;
    LOG[x] = i;
    x <<= 1;
    if (x & 0x100) x ^= 0x11d;
  }
  for (let i = 255; i < 512; i++) EXP[i] = EXP[i - 255];
})();

function gfMul(a, b) {
  if (a === 0 || b === 0) return 0;
  return EXP[LOG[a] + LOG[b]];
}

function rsGeneratorPoly(degree) {
  let poly = [1];
  for (let i = 0; i < degree; i++) {
    const next = new Array(poly.length + 1).fill(0);
    for (let j = 0; j < poly.length; j++) {
      next[j] ^= poly[j];
      next[j + 1] ^= gfMul(poly[j], EXP[i]);
    }
    poly = next;
  }
  return poly;
}

function rsEncode(data, ecCount) {
  const gen = rsGeneratorPoly(ecCount);
  const rem = new Uint8Array(ecCount);
  for (const byte of data) {
    const factor = byte ^ rem[0];
    rem.copyWithin(0, 1);
    rem[ecCount - 1] = 0;
    for (let i = 0; i < ecCount; i++) {
      rem[i] ^= gfMul(gen[i + 1], factor);
    }
  }
  return rem;
}

// مواصفات النسخ 1 إلى 4 (ECC Level L - 1 Block)
const VERSIONS = [
  null,
  { size: 21, totalData: 19, ec: 7, align: [] },
  { size: 25, totalData: 34, ec: 10, align: [6, 18] },
  { size: 29, totalData: 55, ec: 15, align: [6, 22] },
  { size: 33, totalData: 80, ec: 20, align: [6, 26] },
];

function generateQrSvg(text, pixelSize = 210) {
  const bytes = Buffer.from(String(text), 'utf8');
  let ver = 1;
  while (ver <= 4 && bytes.length + 2 > VERSIONS[ver].totalData) ver++;
  if (ver > 4) return null;

  const spec = VERSIONS[ver];
  const bits = [];
  const pushBits = (val, len) => {
    for (let i = len - 1; i >= 0; i--) bits.push((val >> i) & 1);
  };

  // Mode = Byte (0100), Length (8 bits for v1-9)
  pushBits(0b0100, 4);
  pushBits(bytes.length, 8);
  for (const b of bytes) pushBits(b, 8);

  const maxBits = spec.totalData * 8;
  pushBits(0, Math.min(4, maxBits - bits.length));
  while (bits.length % 8 !== 0) bits.push(0);

  const dataBytes = [];
  for (let i = 0; i < bits.length; i += 8) {
    let val = 0;
    for (let j = 0; j < 8; j++) val = (val << 1) | bits[i + j];
    dataBytes.push(val);
  }
  const pads = [0xec, 0x11];
  let padIdx = 0;
  while (dataBytes.length < spec.totalData) {
    dataBytes.push(pads[padIdx++ % 2]);
  }

  const ecBytes = rsEncode(dataBytes, spec.ec);
  const allCodewords = [...dataBytes, ...ecBytes];

  const N = spec.size;
  const grid = Array.from({ length: N }, () => new Array(N).fill(false));
  const reserved = Array.from({ length: N }, () => new Array(N).fill(false));

  const setMod = (r, c, dark) => {
    if (r >= 0 && r < N && c >= 0 && c < N) {
      grid[r][c] = Boolean(dark);
      reserved[r][c] = true;
    }
  };

  const placeFinder = (row, col) => {
    for (let dr = -1; dr <= 7; dr++) {
      for (let dc = -1; dc <= 7; dc++) {
        const dark =
          dr >= 0 &&
          dr <= 6 &&
          dc >= 0 &&
          dc <= 6 &&
          (dr === 0 || dr === 6 || dc === 0 || dc === 6 || (dr >= 2 && dr <= 4 && dc >= 2 && dc <= 4));
        setMod(row + dr, col + dc, dark);
      }
    }
  };

  placeFinder(0, 0);
  placeFinder(0, N - 7);
  placeFinder(N - 7, 0);

  // Alignment pattern
  if (spec.align.length) {
    const [a0, a1] = spec.align;
    const coords = [
      [a0, a0],
      [a0, a1],
      [a1, a0],
      [a1, a1],
    ];
    for (const [cr, cc] of coords) {
      if (reserved[cr][cc]) continue;
      for (let dr = -2; dr <= 2; dr++) {
        for (let dc = -2; dc <= 2; dc++) {
          const dark = Math.max(Math.abs(dr), Math.abs(dc)) !== 1;
          setMod(cr + dr, cc + dc, dark);
        }
      }
    }
  }

  // Timing patterns
  for (let i = 8; i < N - 8; i++) {
    if (!reserved[6][i]) setMod(6, i, i % 2 === 0);
    if (!reserved[i][6]) setMod(i, 6, i % 2 === 0);
  }

  // Dark module & reserve format info slots
  setMod(N - 8, 8, true);
  for (let i = 0; i < 9; i++) {
    if (!reserved[8][i]) reserved[8][i] = true;
    if (!reserved[i][8]) reserved[i][8] = true;
  }
  for (let i = 0; i < 8; i++) {
    reserved[8][N - 1 - i] = true;
    reserved[N - 1 - i][8] = true;
  }

  // Fill data bits (zig-zag upward/downward) + Mask 0 ((r + c) % 2 === 0)
  const fullBits = [];
  for (const cw of allCodewords) {
    for (let i = 7; i >= 0; i--) fullBits.push((cw >> i) & 1);
  }

  let bitPtr = 0;
  let upward = true;
  for (let col = N - 1; col >= 1; col -= 2) {
    if (col === 6) col--;
    for (let step = 0; step < N; step++) {
      const r = upward ? N - 1 - step : step;
      for (let dc = 0; dc < 2; dc++) {
        const c = col - dc;
        if (!reserved[r][c]) {
          const bit = bitPtr < fullBits.length ? fullBits[bitPtr++] : 0;
          const masked = ((r + c) % 2 === 0) ? bit ^ 1 : bit;
          grid[r][c] = Boolean(masked);
        }
      }
    }
    upward = !upward;
  }

  // Format Info for ECC Level L (01) + Mask 0 (000) -> precomputed BCH & XOR 0x5412 = 0x77c4
  const FORMAT_BITS = 0x77c4;
  const fBit = (i) => ((FORMAT_BITS >> i) & 1) === 1;

  for (let i = 0; i <= 5; i++) grid[8][i] = fBit(14 - i);
  grid[8][7] = fBit(8);
  grid[8][8] = fBit(7);
  grid[7][8] = fBit(6);
  for (let i = 9; i < 15; i++) grid[14 - i][8] = fBit(14 - i);

  for (let i = 0; i < 8; i++) grid[8][N - 1 - i] = fBit(i);
  for (let i = 8; i < 15; i++) grid[N - 15 + i][8] = fBit(i);

  const margin = 3;
  const total = N + margin * 2;
  const rects = [];
  for (let r = 0; r < N; r++) {
    for (let c = 0; c < N; c++) {
      if (grid[r][c]) {
        rects.push(`<rect x="${c + margin}" y="${r + margin}" width="1" height="1"/>`);
      }
    }
  }

  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${total} ${total}" width="${pixelSize}" height="${pixelSize}" shape-rendering="crispEdges">
  <rect width="${total}" height="${total}" rx="2" fill="#ffffff"/>
  <g fill="#0A0D14">${rects.join('')}</g>
</svg>`;
}

module.exports = { generateQrSvg };
