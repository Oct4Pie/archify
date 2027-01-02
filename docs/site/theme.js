// Runs before the page is drawn, so it never flashes the other look.
(() => {
  const root = document.documentElement, system = matchMedia("(prefers-color-scheme: dark)");
  let chosen = null;
  try { chosen = localStorage.getItem("look"); } catch {}
  const apply = () => {
    root.dataset.theme = chosen ?? (system.matches ? "dark" : "light");
    dispatchEvent(new Event("themechange"));
  };
  system.addEventListener?.("change", apply);
  window.switchLook = () => {
    const next = root.dataset.theme === "dark" ? "light" : "dark";
    // Back to what the Mac uses: nothing to remember.
    chosen = next === (system.matches ? "dark" : "light") ? null : next;
    try { chosen ? localStorage.setItem("look", chosen) : localStorage.removeItem("look"); } catch {}
    apply();
  };
  apply();
})();
