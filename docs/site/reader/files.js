// Turns a drop into [{ path, file }].
import { MAX_FILES } from "./bundle.js";
const MAX_DEPTH = 48;

/** Entries have to be taken from the event before it returns. */
export function entriesOf(dt) {
  const items = [...(dt.items ?? [])].filter((i) => i.kind === "file");
  const entries = items.map((i) => i.webkitGetAsEntry?.()).filter(Boolean);
  return entries.length ? entries : [...dt.files].map((file) => ({ isFile: true, name: file.name, plain: file }));
}

export async function collect(entries, onCount, signal) {
  const pick = entries.find((e) => /\.app$/i.test(e.name)) ?? entries[0];
  if (!pick) return { files: [], skipped: 0 };
  const out = [];
  let unread = 0;
  let listed = 0;
  const file = (e) => e.plain ?? new Promise((ok, no) => e.file(ok, no));
  const list = (e) => new Promise((ok, no) => {
    const r = e.createReader();
    const all = [];
    (function more() {
      r.readEntries((b) => {
        if (signal?.aborted) return ok([]);
        if (!b.length) return ok(all);
        listed += b.length;
        if (listed > MAX_FILES) return no(new RangeError());
        for (const entry of b) all.push(entry);
        more();
      }, no);
    })();
  });
  const queue = [[pick, pick.name, 0]];
  const work = async () => {
    while (queue.length) {
      if (signal?.aborted || listed > MAX_FILES) return;
      const [e, path, depth] = queue.pop();
      try {
        if (e.isFile) {
          out.push({ path, file: await file(e) });
          if (out.length > MAX_FILES) throw new RangeError();
          if (out.length % 200 === 0) onCount?.(out.length);
        } else if (depth < MAX_DEPTH) for (const c of await list(e)) queue.push([c, `${path}/${c.name}`, depth + 1]);
        else unread++;
      } catch (x) {
        if (x instanceof RangeError) throw x;
        unread++;
      }
    }
  };
  // Workers that find the queue empty may finish early, so go round until it stays empty.
  while (queue.length && !signal?.aborted) await Promise.all(Array.from({ length: 16 }, work));
  return { files: out, unread, others: entries.length - 1 };
}
