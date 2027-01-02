import { inspect } from "./bundle.js";
import { MachOError } from "./macho.js";
const source = (file) => ({
  size: file.size, modified: file.lastModified ?? 0,
  read: async (o, n) => new Uint8Array(await file.slice(o, o + n).arrayBuffer()),
});
onmessage = async ({ data }) => {
  try {
    const report = await inspect(data.map((f) => ({ path: f.path, source: source(f.file) })), {
      onProgress: (done, total) => postMessage({ type: "progress", done, total }),
    });
    postMessage({ type: "done", report });
  } catch (e) {
    postMessage({ type: "error", message: e instanceof MachOError ? e.message : "The browser could not read that. Try dropping it again." });
  }
};
