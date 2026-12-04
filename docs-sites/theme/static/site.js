// User guide: theme toggle, mobile menu, search over static/search.json, screenshot zoom.
(function () {
  const root = document.body.dataset.root || "";
  const html = document.documentElement;

  // Theme: remembered per browser; storage may be unavailable.
  try {
    const saved = localStorage.getItem("guide-theme");
    if (saved) html.dataset.theme = saved;
  } catch (e) {}
  document.querySelector(".theme-toggle")?.addEventListener("click", () => {
    const dark = html.dataset.theme
      ? html.dataset.theme === "dark"
      : matchMedia("(prefers-color-scheme: dark)").matches;
    html.dataset.theme = dark ? "light" : "dark";
    try { localStorage.setItem("guide-theme", html.dataset.theme); } catch (e) {}
    location.reload(); // diagrams pick their colours at load
  });

  // Mobile menu
  const nav = document.getElementById("nav");
  const menu = document.querySelector(".menu-toggle");
  menu?.addEventListener("click", () => {
    const open = nav.classList.toggle("is-open");
    menu.setAttribute("aria-expanded", String(open));
  });

  // Search
  const input = document.getElementById("q");
  const list = document.getElementById("results");
  let index = null;
  const norm = (s) => s.toLowerCase().normalize("NFD").replace(/[̀-ͯ]/g, "");
  async function load() {
    if (index) return index;
    const r = await fetch(root + "static/search.json");
    index = (await r.json()).map((d) => ({ ...d, k: norm(d.title + " " + d.text) }));
    return index;
  }
  function show(items) {
    list.replaceChildren();
    for (const d of items) {
      const li = document.createElement("li");
      const a = document.createElement("a");
      a.href = root + d.url;
      a.textContent = d.title;
      const small = document.createElement("small");
      small.textContent = d.text.slice(0, 110) + (d.text.length > 110 ? "…" : "");
      a.append(small);
      li.append(a);
      list.append(li);
    }
    if (!items.length) {
      const li = document.createElement("li");
      li.textContent = "Aucun résultat.";
      li.style.padding = "8px 12px";
      list.append(li);
    }
    list.hidden = false;
  }
  input?.addEventListener("input", async () => {
    const q = norm(input.value.trim());
    if (q.length < 2) { list.hidden = true; return; }
    const words = q.split(/\s+/);
    const hits = (await load())
      .map((d) => ({ d, s: words.every((w) => d.k.includes(w)) ? (norm(d.title).includes(words[0]) ? 2 : 1) : 0 }))
      .filter((x) => x.s)
      .sort((a, b) => b.s - a.s)
      .slice(0, 12)
      .map((x) => x.d);
    show(hits);
  });
  input?.addEventListener("keydown", (e) => { if (e.key === "Escape") { list.hidden = true; input.blur(); } });
  document.addEventListener("click", (e) => { if (!e.target.closest(".search")) list.hidden = true; });

  // Screenshot zoom
  const dialog = document.getElementById("zoom");
  document.querySelectorAll(".zoomable").forEach((b) =>
    b.addEventListener("click", () => {
      const img = dialog.querySelector("img");
      img.src = b.dataset.full;
      img.alt = b.querySelector("img")?.alt || "";
      dialog.showModal();
    })
  );
  dialog?.addEventListener("click", (e) => { if (e.target === dialog) dialog.close(); });
})();
