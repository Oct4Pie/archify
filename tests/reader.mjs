// Run with node tests/reader.mjs
import { inspect, plan } from "../docs/site/reader/bundle.js";

const check = (ok, message) => { if (!ok) throw Error(message); };
const source = (bytes) => ({ size: bytes.length, read: (start, length) => bytes.slice(start, start + length) });

function binary(types) {
  const bytes = new Uint8Array(4096 * (types.length + 1));
  const view = new DataView(bytes.buffer);
  view.setUint32(0, 0xcafebabe);
  view.setUint32(4, types.length);
  types.forEach((type, i) => {
    const cpu = i ? 0x01000007 : 0x0100000c;
    const sub = i ? 3 : 0;
    const start = (i + 1) * 4096;
    [cpu, sub, start, 4096, 12].forEach((v, k) => view.setUint32(8 + i * 20 + k * 4, v));
    if (type === "archive") bytes.set(new TextEncoder().encode("!<arch>\n"), start);
    else if (type) [0xfeedfacf, cpu, sub, type].forEach((v, k) => view.setUint32(start + k * 4, v, true));
  });
  return source(bytes);
}

async function savings(...files) {
  const report = await inspect(files.map((source, i) => ({ path: "Example.app/Contents/" + i, source })));
  return plan(report, "x86_64").removable;
}

const program = binary([2, 2]);
check(await savings(program) === 4096, "A universal program can lose one slice");
check(await savings(program, binary([6])) === 0, "A required library can rule out thinning");
check(await savings(program, binary(["archive", "archive"])) === 4096, "Static archives stay intact");
check(await savings(program, binary([1])) === 4096, "An object file cannot load the program");
check(await savings(binary([2, null])) === 0, "Missing code is not a saving");

import { collect } from "../docs/site/reader/files.js";
import { MAX_FILES } from "../docs/site/reader/bundle.js";

function folder(batch) {
  return { name: "Example.app", createReader: () => ({ readEntries: (done) => queueMicrotask(() => done(batch())) }) };
}
let batches = 0;
const empty = folder(() => []);
const many = folder(() => ++batches === 1 ? Array(MAX_FILES + 1).fill(empty) : []);
let limited = false;
try { await collect([many]); } catch (e) { limited = e instanceof RangeError; }
check(limited && batches === 1, "Stop oversized directory listings before building the queue");

const controller = new AbortController();
const canceled = folder(() => { controller.abort(); return [empty]; });
check((await collect([canceled], null, controller.signal)).files.length === 0, "A new drop stops the previous listing");
