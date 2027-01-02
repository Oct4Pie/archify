// Mach-O and universal ("fat") binary parser. No dependencies, no DOM.
//
// It reads through a small `source` object, { size, read(offset, length) },
// so the same code runs in the page's worker (over File.slice) and in Node
// (over a file descriptor) for the checks in scripts/verify.mjs.
//
// Every offset and count in the file is treated as hostile. Reads are bounded
// by the slice they belong to, counts are capped, and nothing is allocated
// from a number the file supplies without checking it first.

export const LIMITS = {
  fatEntries: 64, // the same cap Archify uses
  loadCommands: 20000,
  commandBytes: 16 * 1024 * 1024,
  sectionsPerSegment: 1024,
  sections: 8192,
  signatureBlobs: 64,
  string: 512,
};

export class MachOError extends Error {}

const FAT = {
  0xcafebabe: { le: false, wide: false },
  0xbebafeca: { le: true, wide: false },
  0xcafebabf: { le: false, wide: true },
  0xbfbafeca: { le: true, wide: true },
};
const THIN = {
  0xfeedface: { le: false, wide: false },
  0xcefaedfe: { le: true, wide: false },
  0xfeedfacf: { le: false, wide: true },
  0xcffaedfe: { le: true, wide: true },
};
const FILE_TYPES = {
  1: "object file", 2: "executable", 3: "fixed library", 4: "core file", 5: "preloaded", 6: "dynamic library",
  7: "dynamic linker", 8: "bundle", 9: "library stub", 10: "debug symbols", 11: "kernel extension", 12: "file set",
};
const LC = { SEGMENT: 0x1, SEGMENT_64: 0x19, UUID: 0x1b, SIGNATURE: 0x1d, ENCRYPT: 0x21, ENCRYPT_64: 0x2c, MIN_MACOS: 0x24, BUILD: 0x32 };
const DYLIB = new Set([0xc, 0x80000018, 0x8000001f, 0x80000023, 0x20]);

/** Same names Archify and lipo use. */
export function archName(type, subtype) {
  const sub = subtype & 0xffffff;
  switch (type) {
    case 7: return "i386";
    case 0x01000007: return sub === 3 ? "x86_64" : sub === 8 ? "x86_64h" : `x86_64_subtype_${sub}`;
    case 12: return "arm";
    case 0x0100000c: return sub < 2 ? "arm64" : sub === 2 ? "arm64e" : sub === 12 ? "arm64e.x1" : `arm64_subtype_${sub}`;
    case 0x0200000c: return "arm64_32";
    case 18: return "ppc";
    case 0x01000012: return "ppc64";
    default: return `cpu_${type}_subtype_${sub}`;
  }
}

/** A DataView whose reads throw a MachOError instead of a RangeError. */
class Reader {
  constructor(bytes, le) {
    this.v = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    this.b = bytes;
    this.le = le;
  }
  need(o, n) {
    if (!Number.isSafeInteger(o) || o < 0 || o + n > this.b.length) throw new MachOError("The file ends before its header says it should.");
  }
  u32(o) { this.need(o, 4); return this.v.getUint32(o, this.le); }
  u64(o) {
    this.need(o, 8);
    const n = this.v.getBigUint64(o, this.le);
    if (n > BigInt(Number.MAX_SAFE_INTEGER)) throw new MachOError("A size in this file is impossibly large.");
    return Number(n);
  }
  word(o, wide) { return wide ? this.u64(o) : this.u32(o); }
  str(o, max) {
    this.need(o, max);
    let s = "";
    for (let i = 0; i < max && this.b[o + i]; i++) s += this.b[o + i] < 127 && this.b[o + i] > 31 ? String.fromCharCode(this.b[o + i]) : "?";
    return s;
  }
}

async function readExact(src, off, len) {
  if (!Number.isSafeInteger(off) || off < 0 || len < 0 || off + len > src.size) throw new MachOError("The file ends before its header says it should.");
  const b = await src.read(off, len);
  if (b.length !== len) throw new MachOError("The file could not be read completely.");
  return b;
}

const be32 = (b, o = 0) => ((b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3]) >>> 0;
const version = (n) => `${n >>> 16}.${(n >>> 8) & 255}`;

/** Is it worth parsing? Reads four bytes. */
export async function sniff(src) {
  if (src.size < 12) return false;
  const m = be32(await src.read(0, 4));
  return m in FAT || m in THIN;
}

/**
 * @returns {Promise<null | {fat: null|"fat32"|"fat64", size, slices, padding, warnings}>}
 * null when the file is not Mach-O at all. Throws MachOError when it claims to be and is broken.
 */
export async function parseMachO(src, { deep = true } = {}) {
  if (src.size < 12) return null;
  const magic = be32(await readExact(src, 0, 4));
  if (magic in THIN) {
    const slice = await parseSlice(src, 0, src.size, null, deep);
    return { fat: null, size: src.size, slices: [slice], padding: 0, warnings: slice.warnings };
  }
  const f = FAT[magic];
  if (!f) return null;

  const count = new Reader(await readExact(src, 0, 8), f.le).u32(4);
  const entry = f.wide ? 32 : 20;
  // Java class files start with the same four bytes. Their next four hold a
  // version number (45 or more), where a universal binary has a slice count.
  if (!f.wide && !f.le && count >= 45 && src.size < 8 + count * entry + 16) return null;
  if (count === 0) throw new MachOError("This universal binary lists no slices.");
  if (count > LIMITS.fatEntries) {
    if (!f.wide && !f.le) return null;
    throw new MachOError(`This file claims ${count} slices. That is not a real universal binary.`);
  }
  const headerBytes = 8 + count * entry;
  const r = new Reader(await readExact(src, 0, headerBytes), f.le);
  const table = [];
  for (let i = 0; i < count; i++) {
    const o = 8 + i * entry;
    const offset = r.word(o + 8, f.wide);
    const size = r.word(o + (f.wide ? 16 : 12), f.wide);
    const align = r.u32(o + (f.wide ? 24 : 16));
    table.push({ cputype: r.u32(o), cpusubtype: r.u32(o + 4), offset, size, align });
  }
  if (count >= 45 && table.some((t) => t.offset + t.size > src.size)) return null; // a Java class after all
  const warnings = [];
  const sorted = [...table].sort((a, b) => a.offset - b.offset);
  let end = headerBytes;
  for (const t of sorted) {
    if (t.offset + t.size > src.size) throw new MachOError("A slice runs past the end of the file. It may be truncated.");
    if (t.offset < end) throw new MachOError("Two slices in this file overlap, so it is damaged.");
    if (t.align > 31) throw new MachOError("A slice has an impossible alignment.");
    if (t.offset % 2 ** t.align) warnings.push("A slice is not aligned the way its header says.");
    end = t.offset + t.size;
  }
  const slices = [];
  let used = 0;
  for (const t of table) {
    used += t.size;
    let s;
    try {
      s = await parseSlice(src, t.offset, t.size, t, deep);
    } catch (e) {
      if (!(e instanceof MachOError)) throw e;
      s = { ...base(t.cputype, t.cpusubtype, t.offset, t.size), contents: "damaged", warnings: [e.message] };
    }
    s.align = t.align;
    warnings.push(...s.warnings.map((w) => `${s.arch}: ${w}`));
    slices.push(s);
  }
  return { fat: f.wide ? "fat64" : "fat32", size: src.size, slices, padding: src.size - used, headerBytes, warnings };
}

const base = (type, sub, offset, size) => ({
  arch: archName(type, sub), cputype: type, cpusubtype: sub, offset, size, align: 0, contents: "mach-o",
  bits: null, fileType: null, commands: 0, dylibs: 0, segments: [], signature: null, uuid: null, minOS: null, encrypted: false, warnings: [],
});

async function parseSlice(src, offset, size, fat, deep) {
  if (size < 8) throw new MachOError("A slice is too small to hold any code.");
  const head = await readExact(src, offset, Math.min(32, size));
  const m = THIN[be32(head)];
  if (!m) {
    if (!fat) throw new MachOError("Not a Mach-O file.");
    const s = base(fat.cputype, fat.cpusubtype, offset, size);
    const archive = String.fromCharCode(...head.subarray(0, 8)) === "!<arch>\n";
    s.contents = archive ? "static library" : "unknown";
    if (!archive) s.warnings.push("This slice does not start with a Mach-O header.");
    return s;
  }
  const h = new Reader(head, m.le);
  const s = base(h.u32(4), h.u32(8), offset, size);
  if (fat && (fat.cputype !== s.cputype || (fat.cpusubtype & 0xffffff) !== (s.cpusubtype & 0xffffff))) {
    s.warnings.push("The universal header and the slice disagree about the CPU type.");
    s.arch = archName(fat.cputype, fat.cpusubtype); // lipo trusts the universal header
  }
  s.bits = m.wide ? 64 : 32;
  s.fileType = FILE_TYPES[h.u32(12)] ?? "other";
  const ncmds = h.u32(16);
  const bytes = h.u32(20);
  s.commands = ncmds;
  if (!deep) return s;
  const start = m.wide ? 32 : 28;
  if (ncmds > LIMITS.loadCommands || bytes > LIMITS.commandBytes) throw new MachOError("This file claims more load commands than any real binary has.");
  if (start + bytes > size) throw new MachOError("The load commands run past the end of the slice.");
  if (ncmds * 8 > bytes) throw new MachOError("The load commands do not fit the space reserved for them.");

  const c = new Reader(await readExact(src, offset + start, bytes), m.le);
  let o = 0;
  let sections = 0;
  let sig = null;
  for (let i = 0; i < ncmds; i++) {
    const cmd = c.u32(o);
    const len = c.u32(o + 4);
    if (len < 8 || len % 4 || o + len > bytes) throw new MachOError(`Load command ${i + 1} has a bad size.`);
    const wide = cmd === LC.SEGMENT_64;
    if (wide || cmd === LC.SEGMENT) {
      const [hdr, sec] = wide ? [72, 80] : [56, 68];
      if (len < hdr) throw new MachOError("A segment command is too short.");
      const seg = {
        name: c.str(o + 8, 16),
        vmsize: c.word(o + (wide ? 32 : 28), wide),
        fileoff: c.word(o + (wide ? 40 : 32), wide),
        filesize: c.word(o + (wide ? 48 : 36), wide),
        sections: [],
      };
      if (seg.fileoff + seg.filesize > size) throw new MachOError(`Segment ${seg.name || "(unnamed)"} runs past the end of the slice.`);
      const n = c.u32(o + (wide ? 64 : 48));
      if (n > LIMITS.sectionsPerSegment || (sections += n) > LIMITS.sections || hdr + n * sec > len) throw new MachOError("A segment lists more sections than fit in it.");
      for (let k = 0; k < n; k++) {
        const p = o + hdr + k * sec;
        seg.sections.push({ name: c.str(p, 16), size: c.word(p + (wide ? 40 : 36), wide) });
      }
      s.segments.push(seg);
    } else if (cmd === LC.SIGNATURE && len >= 16) {
      sig = { offset: c.u32(o + 8), size: c.u32(o + 12) };
    } else if (cmd === LC.UUID && len >= 24) {
      s.uuid = [...c.b.subarray(o + 8, o + 24)].map((x) => x.toString(16).padStart(2, "0")).join("").toUpperCase();
    } else if ((cmd === LC.ENCRYPT || cmd === LC.ENCRYPT_64) && len >= 20) {
      s.encrypted = c.u32(o + 16) !== 0;
    } else if (cmd === LC.BUILD && len >= 24) {
      s.minOS = version(c.u32(o + 12));
    } else if (cmd === LC.MIN_MACOS && len >= 16) {
      s.minOS = version(c.u32(o + 8));
    } else if (DYLIB.has(cmd)) s.dylibs++;
    o += len;
  }
  if (sig) s.signature = await parseSignature(src, offset, size, sig, s.warnings);
  return s;
}

/** Presence and kind only. This never checks that a signature is valid. */
async function parseSignature(src, offset, size, sig, warnings) {
  const out = { offset: sig.offset, size: sig.size, kind: "unreadable", identifier: null, team: null, hardened: false };
  if (sig.size < 12 || sig.offset + sig.size > size) {
    warnings.push("The code signature points outside the slice.");
    return out;
  }
  try {
    const at = offset + sig.offset;
    const head = new Reader(await readExact(src, at, 12), false);
    if (head.u32(0) !== 0xfade0cc0) return out;
    const total = head.u32(4);
    const n = head.u32(8);
    if (total > sig.size || n > LIMITS.signatureBlobs || 12 + n * 8 > total) return out;
    const idx = new Reader(await readExact(src, at + 12, n * 8), false);
    let flags = 0;
    let cms = false;
    for (let i = 0; i < n; i++) {
      const slot = idx.u32(i * 8);
      const o = idx.u32(i * 8 + 4);
      if (o + 8 > total) return out;
      const blob = new Reader(await readExact(src, at + o, Math.min(56, total - o)), false);
      if (slot === 0 && blob.u32(0) === 0xfade0c02) {
        flags = blob.u32(12);
        const str = async (rel) => {
          if (!rel || o + rel >= total) return null;
          const b = await readExact(src, at + o + rel, Math.min(LIMITS.string, total - o - rel));
          return new Reader(b, false).str(0, b.length) || null;
        };
        out.identifier = await str(blob.u32(20));
        if (blob.u32(8) >= 0x20200) out.team = await str(blob.u32(48));
        out.hardened = (flags & 0x10000) !== 0;
      } else if (slot === 0x10000) cms = blob.u32(4) > 8;
    }
    out.kind = cms ? "certificate" : flags & 2 ? "ad-hoc" : "no certificate";
  } catch (e) {
    if (!(e instanceof MachOError)) throw e;
  }
  return out;
}

/* ---- the same choice Archify makes about which slice to keep ---- */
export function preferredSlice(archs, target) {
  if (archs.length < 2) return null;
  const has = (a) => archs.includes(a);
  if (has(target)) return target;
  const order = { arm64: ["arm64e", "arm64e.x1", "x86_64"], arm64e: ["arm64", "arm64e.x1", "x86_64"], x86_64: ["x86_64h"] }[target] ?? [];
  return order.find(has) ?? null;
}
