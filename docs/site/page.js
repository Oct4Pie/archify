import { Pyramid } from "./pyramid.js";
import { plan, keptArchitecture } from "./reader/bundle.js";
import { entriesOf, collect } from "./reader/files.js";

const $ = (id) => document.getElementById(id);

/* Light and dark */
const look = $("look");
const nameLook = () => look.setAttribute("aria-label", document.documentElement.dataset.theme === "dark" ? "Use the light look" : "Use the dark look");
look.hidden = false;
look.addEventListener("click", () => { window.switchLook(); nameLook(); });
addEventListener("themechange", nameLook);
nameLook();

/* The first screen: what one scan found, from the bottom up */
const found = [["blue", 12.22], ["teal", 9.8], ["amber", 37.5], ["violet", 9.04], ["rose", 1.05]].map(([tone, share]) => ({ tone, share, color: 1 }));
const overview = new Pyramid($("overview"), { layers: found.map((l) => ({ ...l, color: 0 })), spread: 0.25 });
// In a tab opened in the background this shows the colors at once.
setTimeout(() => overview.show(found, { time: 1100 }), 50);
const rows = [...$("layers").querySelectorAll("a")];
const toneOf = (a) => a.querySelector("i").className;
const point = (tone) => {
  overview.point(tone === null ? null : found.findIndex((l) => l.tone === tone));
  rows.forEach((a) => a.classList.toggle("on", toneOf(a) === tone));
};
for (const a of rows) {
  a.addEventListener("pointerenter", () => point(toneOf(a)));
  a.addEventListener("focus", () => a.matches(":focus-visible") && point(toneOf(a)));
  for (const e of ["pointerleave", "blur"]) a.addEventListener(e, () => point(null));
}
$("overview").addEventListener("pointermove", (e) => {
  const i = e.pointerType === "touch" ? null : overview.at(e.offsetX, e.offsetY);
  point(i === null ? null : found[i].tone);
});
$("overview").addEventListener("pointerleave", () => point(null));

for (const c of document.querySelectorAll(".mark")) {
  new Pyramid(c, { layers: [1, 1, 1].map((share) => ({ tone: c.dataset.tone, share })), spread: 0.9, glow: false });
}
new Pyramid($("end"), { layers: [3, 2.2, 1.6].map((share, i) => ({ tone: ["blue", "blue", "sky"][i], share })) });

/* On a phone the windows are wider than the screen. Start past the sidebar. */
for (const pane of document.querySelectorAll(".pane")) {
  const start = () => {
    if (pane.scrollWidth <= pane.clientWidth) return pane.removeAttribute("tabindex");
    pane.tabIndex = 0;
    if (!pane.scrollLeft) pane.scrollLeft = 124;
  };
  new ResizeObserver(start).observe(pane);
}

/* An app, taken apart. Firefox 154 was read once and its sizes kept here. */
const size = (n) => {
  const [d, unit] = n >= 1e9 ? [1e9, "GB"] : n >= 1e6 ? [1e6, "MB"] : [1e3, "KB"];
  const v = n / d;
  return [v >= 100 ? String(Math.round(v)) : v >= 10 ? String(+v.toFixed(1)) : String(+v.toFixed(2)), unit];
};
const text = (n) => size(n).join("\u00a0");
const firefox = {
  name: "Firefox 154", total: 528022266,
  plans: {
    arm64: { kept: "arm64", removable: 221109696, code: 203921824, other: 102990746, removed: new Map([["x86_64", 1]]) },
    x86_64: { kept: "x86_64", removable: 203839136, code: 221192384, other: 102990746, removed: new Map([["arm64", 1]]) },
  },
};
const hint = $("app-note").textContent;
let shown = { name: firefox.name, total: firefox.total, plan: (t) => firefox.plans[t] };
let isOut = false;
const mac = () => document.querySelector('input[name="mac"]:checked').value;
const layersOf = (p) => [
  { tone: "slate", share: p.other },
  { tone: "sky", share: p.code },
  { tone: "blue", share: isOut ? 0 : p.removable },
];
const app = new Pyramid($("app"), { layers: layersOf(shown.plan("arm64")) });
const kindName = (archs) => (archs.every((a) => a.startsWith("arm64")) ? "Apple silicon" : archs.every((a) => /^(x86_64|i386)/.test(a)) ? "Intel" : "other");

function showApp(note) {
  const p = shown.plan(mac());
  if (!p.removable) isOut = false;
  const [n, unit] = size(shown.total - (isOut ? p.removable : 0));
  $("app-name").textContent = shown.name;
  $("app-size").textContent = n;
  $("app-unit").textContent = unit;
  $("cut-name").textContent = p.removable ? `Code for ${kindName([...p.removed.keys()])} Macs` : "Code for other Macs";
  $("cut").textContent = p.removable ? text(p.removable) : "None";
  $("code").textContent = text(p.code);
  $("other").textContent = text(p.other);
  $("cut-row").classList.toggle("gone", isOut);
  const take = $("take");
  take.disabled = !p.removable;
  take.textContent = isOut ? "Put it back" : "Take out the extra code";
  take.setAttribute("aria-pressed", String(isOut));
  app.show(layersOf(p));
  if (note !== undefined) $("app-note").textContent = note;
}
function noteFor(p) {
  if (p.removable) return "This is an estimate from file sizes. If macOS already stores the app compressed, Archify saves less than this.";
  if (!p.kept) return "Parts of this app need different kinds of code, so Archify leaves all of it in. Compressing may still make the app smaller.";
  return "There’s no extra code in this app. Archify may still make it smaller by compressing it.";
}
$("take").addEventListener("click", () => { isOut = !isOut; showApp(); });
for (const r of document.querySelectorAll('input[name="mac"]')) {
  r.addEventListener("change", () => showApp(shown.name === firefox.name ? undefined : noteFor(shown.plan(mac()))));
}
showApp();

/* Dropping one of your own apps. A worker reads it, so the page stays quick. */
let worker, reading;
const hasFiles = (e) => [...(e.dataTransfer?.types ?? [])].includes("Files");
let depth = 0;
const dropping = (on) => { if (!on) depth = 0; $("drop").classList.toggle("on", on); };
addEventListener("dragenter", (e) => { if (hasFiles(e)) { e.preventDefault(); depth++; dropping(true); } });
addEventListener("dragleave", (e) => { if (hasFiles(e) && --depth <= 0) dropping(false); });
addEventListener("dragover", (e) => { if (hasFiles(e)) { e.preventDefault(); e.dataTransfer.dropEffect = "copy"; } });
addEventListener("drop", async (e) => {
  if (!hasFiles(e)) return;
  e.preventDefault();
  dropping(false);
  reading?.abort();
  reading = new AbortController();
  const entries = entriesOf(e.dataTransfer), { signal } = reading, isStale = () => signal.aborted;
  const say = (t) => { if (!isStale()) $("app-note").textContent = t; };
  $("inside").scrollIntoView({ block: "center" });
  say("Reading the app…");
  worker?.terminate();
  try {
    const { files, unread } = await collect(entries, (n) => say(`Reading the app, ${n.toLocaleString("en")} files so far…`), signal);
    if (isStale()) return;
    if (unread) return say("Your browser couldn’t read the whole app. Try dropping it again.");
    worker = new Worker(new URL("./reader/worker.js", import.meta.url), { type: "module" });
    worker.onerror = () => say("Your browser couldn’t read that. Try dropping the app again.");
    worker.onmessage = ({ data }) => {
      if (isStale()) return;
      if (data.type === "progress") return say(`Reading the app, ${data.done.toLocaleString("en")} of ${data.total.toLocaleString("en")} files…`);
      worker.terminate();
      if (data.type === "error") return say(data.message);
      const r = data.report;
      if (r.damaged.length) return say("Your browser couldn’t read all the code in that app.");
      if (!r.binaries.length) return say("There’s no Mac code in that. Drop an app from your Applications folder.");
      shown = { name: r.name.replace(/\.app$/i, ""), total: r.total, plan: (t) => plan(r, t) };
      isOut = false;
      showApp(noteFor(shown.plan(mac())));
    };
    worker.postMessage(files);
  } catch (x) {
    say(x instanceof RangeError ? "That has too many files to read here. Drop one app at a time." : "Your browser couldn’t read that. Try dropping the app again.");
  }
});
// A phone has no apps to drag here.
if (matchMedia("(hover: none)").matches) $("app-note").textContent = "On a Mac, you can drag one of your own apps onto this page to look inside it.";
else $("app-note").textContent = hint;

/* Two copies, merged, then one of them edited */
const copies = $("copies");
copies.querySelectorAll(".blocks").forEach((g, side) => {
  for (let n = 0; n < 24; n++) {
    const b = document.createElement("b");
    b.style.setProperty("--n", n);
    if (side && n >= 14 && n < 17) b.className = "own";
    g.append(b);
  }
});
const steps = {
  two: ["9.6", "Each file takes its own space."],
  merged: ["4.8", "Both files are still there, and share the same space."],
  edited: ["5.4", "Only the part that changed takes new space. The other file stays as it was."],
};
for (const r of copies.querySelectorAll("input")) {
  r.addEventListener("change", () => {
    copies.dataset.step = r.value;
    [$("copies-size").textContent, $("copies-note").textContent] = steps[r.value];
  });
}
