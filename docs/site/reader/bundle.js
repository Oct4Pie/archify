// Walks the files of a dropped app and estimates savings the way Archify's
// own scan does (UniversalApps.analyzeApplication and SealedResourceIndex).
import { parseMachO, sniff, preferredSlice, MachOError } from "./macho.js";

export const MAX_FILES = 80000;
const MAX_SEAL_BYTES = 48 * 1024 * 1024;
const MIN_UNIVERSAL = 4096;

const ext = (p) => { const n = p.slice(p.lastIndexOf("/") + 1); const i = n.lastIndexOf("."); return i > 0 ? n.slice(i + 1).toLowerCase() : ""; };

const GROUPS = [
  ["Images and icons", "png jpg jpeg gif heic webp tiff tif bmp icns car svg pdf ico"],
  ["Interface files", "nib storyboardc xib"],
  ["Text and languages", "strings stringsdict loctable txt html htm rtf md lproj"],
  ["Scripts and web code", "js mjs cjs css map ts py pyc lua sh rb pl asar json"],
  ["Fonts", "ttf otf ttc woff woff2"],
  ["Sound and video", "mp3 mp4 mov m4a m4v aac caf wav aiff ogg opus"],
  ["Packed archives", "zip gz xz 7z dmg jar ja bz2 zst br lz4 pkg"],
  ["Data", "dat bin db sqlite pak plist xml yaml yml csv metallib mlmodelc"],
];
const GROUP = new Map(GROUPS.flatMap(([g, s]) => s.split(" ").map((x) => [x, g])));

/** Kinds of file not worth opening to look for code. Large apps hold tens of thousands of them. */
const NEVER_CODE = new Set(["Images and icons", "Interface files", "Text and languages", "Fonts", "Sound and video"]);

/** Reads the parts of an XML property list that a CodeResources file uses. */
export function sealedPaths(xml) {
  const root = parsePlist(xml);
  const files = root?.get?.("files2") ?? root?.get?.("files");
  if (!(files instanceof Map)) throw new MachOError("Your browser couldn’t read the app’s signature.");
  const out = new Set();
  for (const [path, e] of files) {
    if (e instanceof Map && (e.has("cdhash") || e.has("symlink"))) continue;
    out.add(path.normalize("NFC"));
  }
  return out;
}
const ENT = { lt: "<", gt: ">", amp: "&", quot: '"', apos: "'" };
const unescape = (s) => s.includes("&") ? s.replace(/&(#x?[0-9a-f]{1,6}|\w{2,4});/gi, (m, e) => {
  if (e[0] !== "#") return ENT[e] ?? m;
  const n = e[1] === "x" ? parseInt(e.slice(2), 16) : +e.slice(1);
  return n > 0 && n <= 0x10ffff ? String.fromCodePoint(n) : m;
}) : s;
export function parsePlist(xml) {
  const re = /<!--[^]*?(?:-->|$)|<(\/?)([a-z]+)(?:\s[^<>]*)?(\/?)>([^<]*)/g;
  const stack = [];
  let root;
  const put = (v) => {
    const t = stack.at(-1);
    if (!t) root ??= v;
    else if (Array.isArray(t.c)) t.c.push(v);
    else if (t.key !== null) { t.c.set(t.key, v); t.key = null; }
  };
  for (let m; (m = re.exec(xml)); ) {
    const [, close, tag, self, text] = m;
    if (!tag || tag === "plist") continue;
    if (tag === "dict" || tag === "array") {
      if (close) stack.pop();
      else {
        const c = tag === "dict" ? new Map() : [];
        put(c);
        if (!self) { if (stack.length > 32) return null; stack.push({ c, key: null }); }
      }
    } else if (close) continue;
    else if (tag === "key") { const t = stack.at(-1); if (t) t.key = unescape(text); }
    else if (tag === "true" || tag === "false") put(tag === "true");
    else put(tag === "string" ? unescape(text) : text);
  }
  return stack.length ? null : root;
}

const SEAL = "/_CodeSignature/CodeResources";

/** Inside a framework, browsers may follow the usual links and list the same file twice. */
export function dropLinked(files) {
  const byPath = new Map(files.map((f) => [f.path, f]));
  const versions = new Map();
  for (const { path } of files) {
    const m = /^(.*?\.framework)\/Versions\/([^/]+)\//.exec(path);
    if (m && m[2] !== "Current") versions.set(m[1], (versions.get(m[1]) ?? new Set()).add(m[2]));
  }
  if (!versions.size) return { files, linked: 0 };
  const same = (a, b) => b && b !== a && a.source.size === b.source.size && a.source.modified === b.source.modified;
  const kept = files.filter((f) => {
    // every framework level in the path can carry its own links
    for (const m of f.path.matchAll(/\.framework\//g)) {
      const root = f.path.slice(0, m.index + 10);
      const vs = versions.get(root);
      if (!vs) continue;
      const rest = f.path.slice(root.length + 1);
      const tail = rest.startsWith("Versions/Current/") ? rest.slice(17) : rest.startsWith("Versions/") ? null : rest;
      if (tail !== null && [...vs].some((v) => same(f, byPath.get(`${root}/Versions/${v}/${tail}`)))) return false;
    }
    return true;
  });
  return { files: kept, linked: files.length - kept.length };
}

/**
 * files: [{ path: "Name.app/Contents/…", source }]
 * Returns everything the page needs, for any target, without re-reading the files.
 */
export async function inspect(input, { onProgress, shouldStop } = {}) {
  if (!input.length) throw new MachOError("There are no files in there.");
  if (input.length > MAX_FILES) throw new MachOError(`That folder has more than ${MAX_FILES.toLocaleString("en")} files. Try one app at a time.`);
  const { files, linked } = dropLinked(input);
  const single = files.length === 1 && !files[0].path.includes("/");
  const root = single ? "" : files[0].path.split("/")[0];

  // Which files does a signature hash as plain data? Archify leaves those alone.
  const seals = new Map();
  let sealBytes = 0;
  for (const f of files) {
    if (!f.path.endsWith(SEAL)) continue;
    const dir = f.path.slice(0, -SEAL.length);
    sealBytes += f.source.size;
    if (sealBytes > MAX_SEAL_BYTES) throw new MachOError("The app’s signatures are too large to read here.");
    const bytes = await f.source.read(0, f.source.size);
    if (String.fromCharCode(...bytes.subarray(0, 6)) === "bplist") throw new MachOError("Your browser couldn’t read the app’s signature.");
    seals.set(dir, sealedPaths(new TextDecoder().decode(bytes)));
  }
  const isSealed = (path) => {
    for (let i = path.lastIndexOf("/"); i > 0; i = path.lastIndexOf("/", i - 1)) {
      if (seals.get(path.slice(0, i))?.has(path.slice(i + 1).normalize("NFC"))) return true;
    }
    return false;
  };

  const binaries = [];
  const damaged = [];
  const groups = new Map();
  let total = 0;
  let done = 0;
  let last = 0;
  let next = 0;
  let stopped = false;
  const worker = async () => {
    while (next < files.length) {
      if (stopped || (stopped = !!shouldStop?.())) return;
      const f = files[next++];
      const size = f.source.size;
      total += size;
      let info = null;
      try {
        if (size >= MIN_UNIVERSAL && !NEVER_CODE.has(GROUP.get(ext(f.path))) && await sniff(f.source)) info = await parseMachO(f.source);
      } catch (e) {
        damaged.push({ path: f.path, size, message: e instanceof MachOError ? e.message : "This file could not be read." });
      }
      if (info) binaries.push({ path: f.path, size, info, sealed: isSealed(f.path) });
      else {
        const g = GROUP.get(ext(f.path)) ?? "Other files";
        const e = groups.get(g) ?? { name: g, bytes: 0, count: 0 };
        e.bytes += size; e.count++;
        groups.set(g, e);
      }
      if (++done - last >= 200) { last = done; onProgress?.(done, files.length); }
    }
  };
  await Promise.all(Array.from({ length: 12 }, worker));
  if (stopped) return null;
  onProgress?.(files.length, files.length);
  binaries.sort((a, b) => b.size - a.size);
  return {
    name: single ? files[0].path : root, single, total, fileCount: files.length, linked,
    binaries, damaged, groups: [...groups.values()].sort((a, b) => b.bytes - a.bytes),
  };
}

/**
 * The one kind of code the whole app can keep, or null when its parts need
 * different kinds. The same rule as ArchitectureUtilities.keptArchitecture.
 */
export function keptArchitecture(images, target) {
  const isApple = (i) => i.archs.some((a) => a.startsWith("arm64") && a !== "arm64_32");
  const isIntel = (i) => i.archs.some((a) => a === "x86_64" || a === "x86_64h");
  const all = images.filter((i) => isApple(i) || isIntel(i)); // macOS can't run i386 or PowerPC code
  const programs = all.filter((i) => i.isProgram);
  const loaders = programs.length ? programs : all;
  const wantsApple = target.startsWith("arm64");
  const has = wantsApple ? isApple : isIntel;
  const isForOther = all.length > 0 && !loaders.some(has);
  if (!all.every(isForOther ? (wantsApple ? isIntel : isApple) : has)) return null;
  const goal = !isForOther ? target : wantsApple ? "x86_64" : "arm64";
  const kept = new Set(loaders.map((i) => preferredSlice([...i.archs, "none"], goal)).filter(Boolean));
  if (kept.size > 1) return null;
  const choice = [...kept][0] ?? goal;
  return all.every((i) => i.archs.includes(choice) || (choice === "x86_64h" && i.archs.includes("x86_64"))) ? choice : null;
}

/** What Archify would keep and remove for one kind of Mac. */
export function plan(report, target) {
  const images = report.binaries.filter((b) => b.size >= MIN_UNIVERSAL
    && ["executable", "dynamic library", "bundle"].includes(b.info.slices[0]?.fileType)).map((b) => ({
    archs: b.info.slices.map((s) => s.arch), isProgram: b.info.slices[0].fileType === "executable",
  }));
  const kept = keptArchitecture(images, target);
  let removable = 0;
  let code = 0;
  const removed = new Map();
  for (const b of report.binaries) {
    if (!b.info.slices.every((s) => s.contents === "mach-o")) continue;
    code += b.size;
    if (!kept || b.sealed || b.size < MIN_UNIVERSAL) continue;
    const sizes = new Map();
    for (const s of b.info.slices) sizes.set(s.arch, (sizes.get(s.arch) ?? 0) + s.size);
    const keep = preferredSlice([...sizes.keys()], kept);
    if (keep) for (const [a, n] of sizes) if (a !== keep) {
      removable += n;
      removed.set(a, (removed.get(a) ?? 0) + n);
    }
  }
  return { kept, total: report.total, removable, code: code - removable, other: report.total - code, removed };
}
