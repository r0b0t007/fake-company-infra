// Record the user guide's screenshots and videos by playing each flow on a demo site (CHW-113).
// Run through scripts/docs-record.sh, which prepares flows.json and the environment:
//   PWCORE        path to a playwright-core package
//   CHROME        Chromium executable
//   FFMPEG        ffmpeg executable (mp4 conversion)
//   BASE_URL      demo site, e.g. http://docs.localhost:8000
//   FLOWS_JSON    site + flows as JSON (docs-sites/tools/flows_json.py)
//   MEDIA_DIR     output: <slug>/<step>.png, <slug>.mp4, <slug>.jpg
//   DEMO_PASSWORD password of the demo users (never printed)
//   ONLY          optional comma-separated flow slugs
//   PACE          optional pause multiplier for the videos (default 1.6: slow enough to follow)
//   SLOWMO        optional delay in ms added to every browser action (default 80)
// Each step is played as its role's demo user (site.yml demo_users). A failed action is logged and
// the flow goes on, so one broken selector does not lose the whole video; the summary lists them.
"use strict";
const fs = require("fs");
const os = require("os");
const path = require("path");
const { execFileSync } = require("child_process");
const pw = require(process.env.PWCORE);

const BASE = process.env.BASE_URL.replace(/\/$/, "");
const DATA = JSON.parse(fs.readFileSync(process.env.FLOWS_JSON, "utf8"));
const MEDIA = process.env.MEDIA_DIR;
const ONLY = (process.env.ONLY || "").split(",").filter(Boolean);
const PASSWORD = process.env.DEMO_PASSWORD;
const VIEW = { width: 1280, height: 800 };
const RUN = new Date().toISOString().slice(2, 16).replace(/[-T:]/g, "").slice(0, 10); // yymmddHHMM
const problems = [];
const PACE = +(process.env.PACE || 1.6);
const SLOWMO = +(process.env.SLOWMO || 80);
const pause = (page, ms) => page.waitForTimeout(ms * PACE);

// ---- visible cursor -----------------------------------------------------------------------
// Headless videos show no pointer: an arrow follows the mouse and each click leaves a ripple.
// Hidden until the mouse first moves, and for the screenshots.
const CURSOR_SCRIPT = `(() => {
  const install = () => {
    if (document.getElementById("guide-cursor") || !document.body) return;
    const c = document.createElement("div");
    c.id = "guide-cursor";
    c.style.cssText = "position:fixed;left:0;top:0;width:26px;height:26px;z-index:2147483647;pointer-events:none;" +
      "transform:translate(-3px,-2px);opacity:0;transition:opacity .2s";
    c.innerHTML = '<svg width="26" height="26" viewBox="0 0 26 26"><path d="M3 2 L3 21 L8 16.5 L11.5 24 L15 22.5 L11.6 15.2 L18 15.2 Z" ' +
      'fill="#2a1b1c" stroke="#fff" stroke-width="1.6" stroke-linejoin="round"/></svg>';
    document.body.appendChild(c);
    window.addEventListener("mousemove", (e) => {
      if (window.__guideCursorHidden) return;
      c.style.left = e.clientX + "px"; c.style.top = e.clientY + "px"; c.style.opacity = "1";
    }, true);
    window.addEventListener("mousedown", (e) => {
      if (window.__guideCursorHidden) return;
      const r = document.createElement("div");
      r.style.cssText = "position:fixed;z-index:2147483646;pointer-events:none;border-radius:50%;" +
        "left:" + e.clientX + "px;top:" + e.clientY + "px;width:14px;height:14px;margin:-7px 0 0 -7px;" +
        "background:rgba(241,93,105,.35);border:2px solid #f15d69;transition:all .55s ease-out";
      document.body.appendChild(r);
      requestAnimationFrame(() => { r.style.width = r.style.height = "54px"; r.style.margin = "-27px 0 0 -27px"; r.style.opacity = "0"; });
      setTimeout(() => r.remove(), 700);
    }, true);
  };
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", install); else install();
})();`;

async function showCursor(page, shown) {
  await page.evaluate((v) => {
    window.__guideCursorHidden = !v;
    const c = document.getElementById("guide-cursor");
    if (c) c.style.visibility = v ? "visible" : "hidden";
  }, shown).catch(() => {});
}

// Move the mouse to an element the way a person would, so the video shows where it goes.
async function glide(page, locator) {
  try {
    await locator.scrollIntoViewIfNeeded({ timeout: 3000 });
    const box = await locator.boundingBox();
    if (!box) return;
    await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2, { steps: 22 });
    await pause(page, 220);
  } catch {
    // nothing to point at: the action goes on without the glide
  }
}

async function glideClick(page, locator) {
  await glide(page, locator);
  await locator.click();
}

const site = DATA.site;
const brand = site.brand;
const logo = "data:image/svg+xml;base64," + fs.readFileSync(path.join(DATA.site_dir, "assets", brand.logo_light)).toString("base64");

function fill(value) {
  if (typeof value !== "string") return value;
  const day = (n) => { const d = new Date(); d.setDate(d.getDate() + n); return d.toISOString().slice(0, 10); };
  return value
    .replace(/\{run\}/g, RUN)
    .replace(/\{date\+(\d+)\}/g, (_, n) => day(+n))
    .replace(/\{date\}/g, day(0));
}

// ---- cards and captions -------------------------------------------------------------------
function card(kind, flow) {
  const roles = (flow.roles || []).map((r) => site.roles[r].label).join(" · ");
  const body = kind === "intro"
    ? `<p class="k">Flux ${flow.number}</p><h1>${flow.title}</h1><span class="rule"></span><p class="s">${roles}</p>`
    : `<p class="sig">${brand.signature}</p><p class="s">${brand.contact_line}</p>`;
  return `<!doctype html><html><head><meta charset="utf-8">
  <link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=Jost:wght@400;600;700&display=swap">
  <style>html,body{margin:0;height:100%;background:#fdf8f4;font-family:Jost,'Century Gothic',sans-serif;color:#222}
  main{height:100%;display:flex;flex-direction:column;justify-content:center;padding:0 120px;gap:6px}
  img{width:300px;margin-bottom:46px}.k{font-weight:600;letter-spacing:.14em;text-transform:uppercase;color:#be3343;margin:0}
  h1{font-size:68px;line-height:1.05;margin:8px 0 0;font-weight:700}.rule{display:block;width:140px;height:8px;border-radius:99px;background:#f15d69;margin:26px 0}
  .s{font-size:24px;color:#6b5a58;margin:0}.sig{font-size:30px;letter-spacing:.34em;font-weight:500;margin:0 0 14px}
  ${kind === "outro" ? "main{align-items:center;text-align:center}img{width:380px}" : ""}</style></head>
  <body><main><img src="${logo}" alt="">${body}</main></body></html>`;
}

async function caption(page, text, sub) {
  await page.evaluate(([t, s]) => {
    let el = document.getElementById("guide-caption");
    if (!el) {
      el = document.createElement("div");
      el.id = "guide-caption";
      el.style.cssText = "position:fixed;left:50%;bottom:22px;transform:translateX(-50%);z-index:99999;max-width:86%;" +
        "background:rgba(42,27,28,.93);color:#fdf8f4;font:500 19px/1.35 Jost,'Century Gothic',sans-serif;" +
        "padding:12px 22px 13px;border-radius:999px;box-shadow:0 10px 30px rgba(0,0,0,.25);pointer-events:none;text-align:center";
      document.body.appendChild(el);
    }
    el.innerHTML = (s ? `<span style="color:#f79667;font-weight:600;letter-spacing:.08em;text-transform:uppercase;font-size:14px;margin-right:10px">${s}</span>` : "") + t;
  }, [text, sub || ""]).catch(() => {});
}

async function hideCaption(page, hidden) {
  await page.evaluate((h) => { const el = document.getElementById("guide-caption"); if (el) el.style.visibility = h ? "hidden" : "visible"; }, hidden).catch(() => {});
}

// ---- Frappe desk helpers ------------------------------------------------------------------
async function settle(page, ms = 600) {
  await page.waitForLoadState("networkidle", { timeout: 20000 }).catch(() => {});
  await page.waitForFunction(() => !window.frappe || !frappe.dom || !document.querySelector(".freeze:not(.hide)"), null, { timeout: 15000 }).catch(() => {});
  await page.waitForTimeout(ms);
}

async function login(page, role) {
  const user = site.demo_users[role];
  if (!user) throw new Error(`no demo user for role ${role}`);
  await page.context().clearCookies();
  // From inside the page: Chromium resolves *.localhost, Node's request client does not.
  if (!page.url().startsWith(BASE)) await page.goto(`${BASE}/login`, { waitUntil: "domcontentloaded" });
  const status = await page.evaluate(async ([usr, pwd]) => {
    const body = new URLSearchParams({ usr, pwd });
    const r = await fetch("/api/method/login", { method: "POST", body, headers: { Accept: "application/json" } });
    return r.status;
  }, [user, PASSWORD]);
  if (status !== 200) throw new Error(`login ${user} failed: HTTP ${status}`);
}

function control(name) {
  return `.frappe-control[data-fieldname="${name}"]`;
}

async function typeInto(page, locator, value) {
  await glideClick(page, locator);
  await locator.fill("");
  await locator.pressSequentially(String(value), { delay: 45 });
}

async function setLink(page, scope, name, value, pick) {
  const input = page.locator(`${scope} ${control(name)} input`).first();
  try {
    await input.waitFor({ state: "visible", timeout: 5000 });
  } catch {
    return frmSet(page, name, pick || value); // field hidden (tab, collapsed section): set it
  }
  try {
    await typeInto(page, input, value);
    const option = page.locator(".awesomplete ul[role=listbox] li, .awesomplete li").filter({ hasText: pick || value }).first();
    try {
      await option.waitFor({ state: "visible", timeout: 6000 });
      await page.waitForTimeout(250);
      await glideClick(page, option);
    } catch {
      await input.evaluate((e) => e.blur());
    }
  } catch {
    // covered or not clickable: the value is set below
  }
  await settle(page, 300);
  // The dropdown can miss on a slow list: make sure the form holds the value.
  const held = await page.evaluate((n) => window.cur_frm && cur_frm.doc[n], name).catch(() => null);
  if (held !== (pick || value)) await frmSet(page, name, pick || value);
}

async function frmSet(page, name, value) {
  await page.evaluate(([n, v]) => cur_frm.set_value(n, v), [name, value]);
  await settle(page, 300);
}

async function gridRowByModel(page, spec) {
  await page.evaluate(([s]) => {
    const rows = cur_frm.doc[s.table] || [];
    let row = s.add || !rows.length ? cur_frm.add_child(s.table) : s.index === "last" ? rows[rows.length - 1] : rows[(s.index || 1) - 1];
    return frappe.model.set_value(row.doctype, row.name, s.field, s.value);
  }, [spec]);
  await page.evaluate((t) => cur_frm.refresh_field(t), spec.table);
  await settle(page, 600);
}

async function gridRow(page, spec) {
  const table = page.locator(`.layout-main-section ${control(spec.table)}`).first();
  if (!(await table.isVisible().catch(() => false))) return gridRowByModel(page, spec);
  await table.scrollIntoViewIfNeeded();
  if (spec.add) {
    await glideClick(page, table.locator(".grid-add-row").first());
    await page.waitForTimeout(400);
  }
  const rows = table.locator(".grid-body .grid-row");
  const count = await rows.count();
  const idx = spec.index === "last" || spec.add ? count : spec.index || 1;
  const row = table.locator(`.grid-body .grid-row[data-idx="${idx}"]`);
  try {
    await glideClick(page, row.locator(`.grid-static-col[data-fieldname="${spec.field}"]`));
    const input = row.locator(`${control(spec.field)} input`).first();
    await input.waitFor({ state: "visible", timeout: 5000 });
    await typeInto(page, input, spec.value);
    if (spec.link) {
      const option = page.locator(".awesomplete li").filter({ hasText: spec.value }).first();
      try { await option.waitFor({ state: "visible", timeout: 6000 }); await option.click(); } catch {}
    }
    // Blur rather than Tab: Tab on the last column of the last row adds an empty row.
    await input.evaluate((e) => e.blur());
  } catch {
    return gridRowByModel(page, { ...spec, add: false, index: idx });
  }
  await settle(page, 400);
}

async function clickText(page, spec) {
  const texts = [spec.text, spec.alt].filter(Boolean);
  for (const t of texts) {
    const el = page.locator(`button:visible, a:visible, .dropdown-item:visible, .btn:visible`).filter({ hasText: t }).first();
    if (await el.count()) { await glideClick(page, el); await settle(page, 500); return; }
  }
  throw new Error(`no button or link "${texts.join('" / "')}"`);
}

async function clickPrimary(page) {
  const btn = page.locator(".page-head:visible .primary-action:visible, .page-actions .btn-primary:visible").first();
  await glideClick(page, btn);
}

async function save(page) {
  const saved = () => page.waitForFunction(() => window.cur_frm && !cur_frm.is_dirty() && !cur_frm.is_new(), null, { timeout: 6000 }).then(() => true, () => false);
  const button = page.locator(".page-head:visible .primary-action:visible").first();
  if (await button.count()) await glideClick(page, button).catch(() => page.keyboard.press("Control+s"));
  else await page.keyboard.press("Control+s");
  if (!(await saved())) {
    // No focus for the shortcut: the Save button, as a user would.
    await page.locator(".page-head:visible .primary-action:visible").first().click().catch(() => {});
    if (!(await saved())) {
      await page.evaluate(() => cur_frm.save());
      await page.waitForFunction(() => !cur_frm.is_dirty() && !cur_frm.is_new(), null, { timeout: 20000 });
    }
  }
  await settle(page, 700);
}

async function submit(page, spec) {
  const expectError = spec && spec.expect_error;
  await clickPrimary(page);
  const confirm = page.locator(".modal.show").getByRole("button", { name: /^\s*(Oui|Yes)\s*$/ }).last();
  // The confirmation comes after a server check: it can take a while.
  try { await confirm.waitFor({ state: "visible", timeout: 20000 }); await page.waitForTimeout(500); await glideClick(page, confirm); } catch {}
  if (expectError) {
    await page.locator(".modal.show .msgprint, .modal.show .modal-body").first().waitFor({ state: "visible", timeout: 15000 });
    await settle(page, 900);
    return;
  }
  await page.waitForFunction(() => window.cur_frm && cur_frm.doc.docstatus === 1, null, { timeout: 30000 });
  await settle(page, 900);
}

async function createNext(page, label) {
  const group = page.locator(".page-actions .inner-group-button, .page-actions .btn-group").filter({ hasText: /Créer|Create/ }).first();
  await glideClick(page, group.locator("button").first());
  await page.waitForTimeout(400);
  const item = page.locator(":is(.dropdown-menu.show, [role=menu]) :is(.dropdown-item, a, button, [role=menuitem])").filter({ hasText: label }).first();
  await item.waitFor({ state: "visible", timeout: 8000 });
  await page.waitForTimeout(300);
  await glideClick(page, item);
  await settle(page, 1500);
}

async function ensureDesk(page) {
  // After a picture (show_file, cards) the page holds no app: load the desk again.
  // setContent keeps the window (and window.frappe): pictures mark it, see showFile.
  const ready = await page.evaluate(() => !!(window.frappe && frappe.set_route && frappe.db) && !window.__guidePicture).catch(() => false);
  if (!ready) {
    await page.goto(BASE + "/app", { waitUntil: "domcontentloaded" });
    await page.waitForFunction(() => window.frappe && frappe.set_route && frappe.db, null, { timeout: 30000 });
    await settle(page, 800);
  }
}

async function routeTo(page, route) {
  await page.evaluate((r) => frappe.set_route(...r), route);
  await settle(page, 1200);
}

async function firstName(page, doctype, filters) {
  return page.evaluate(async ([dt, f]) => {
    const r = await frappe.db.get_list(dt, { filters: f, fields: ["name"], order_by: "creation desc", limit: 1 });
    return r.length ? r[0].name : null;
  }, [doctype, filters]);
}

async function highlight(page, target) {
  const sel = target.startsWith(".") || target.startsWith("#") ? target : `.layout-main-section ${control(target)}`;
  await page.evaluate((s) => {
    document.querySelectorAll("[data-guide-hl]").forEach((e) => { e.style.outline = ""; e.removeAttribute("data-guide-hl"); });
    const el = document.querySelector(s);
    if (!el) return;
    el.scrollIntoView({ block: "center", behavior: "smooth" });
    el.setAttribute("data-guide-hl", "1");
    el.style.outline = "3px solid #f15d69";
    el.style.outlineOffset = "4px";
    el.style.borderRadius = "10px";
  }, sel);
  await page.waitForTimeout(900);
  // point at it too
  await glide(page, page.locator(sel).first());
}

async function showFile(page, spec) {
  const file = path.join(DATA.site_dir, "demo", spec.path);
  const rows = fs.readFileSync(file, "utf8").trim().split(/\r?\n/).map((l) => l.split(","));
  const cells = (r, tag) => r.map((c) => `<${tag}>${c.replace(/^"|"$/g, "")}</${tag}>`).join("");
  await page.setContent(`<!doctype html><meta charset="utf-8"><style>
    body{margin:0;background:#f3f3f3;font:14px Calibri,'Segoe UI',sans-serif}
    .bar{background:#217346;color:#fff;padding:10px 18px;font:600 15px 'Segoe UI'}
    table{border-collapse:collapse;margin:18px;background:#fff}td,th{border:1px solid #d4d4d4;padding:6px 12px;white-space:nowrap}
    th{background:#e9f2ec;font-weight:600}</style>
    <div class="bar">${spec.path}</div><table><tr>${cells(rows[0], "th")}</tr>${rows.slice(1).map((r) => `<tr>${cells(r, "td")}</tr>`).join("")}</table>`);
  await page.evaluate(() => { window.__guidePicture = true; });
  await page.waitForTimeout(600);
}

// The « ⋯ » menu of a form or a list, then one of its items.
async function pageMenu(page, label) {
  await glideClick(page, page.locator(".page-actions:visible .menu-btn-group > button:visible").first());
  await page.waitForTimeout(400);
  // Frappe 16 draws the open menu as its own element at the end of the page (.es-menu)
  const item = page.locator(".es-menu__item:visible, .dropdown-menu.show .dropdown-item:visible").filter({ hasText: label }).first();
  await item.waitFor({ state: "visible", timeout: 8000 });
  await page.waitForTimeout(300);
  await glideClick(page, item);
  await settle(page, 1000);
}

// A button that opens a PDF in a new tab (a statement): the video stays on one page, so the PDF
// is shown over the desk in a frame of the same site (the session cookie goes with it), with the
// cursor and the caption still on top. The next step loads the desk again (see ensureDesk).
async function popupPdf(page, spec) {
  const [popup] = await Promise.all([page.context().waitForEvent("page", { timeout: 20000 }), clickText(page, spec)]);
  await popup.waitForLoadState("commit").catch(() => {});
  const url = popup.url();
  await popup.close();
  await page.evaluate((u) => {
    document.querySelectorAll(".modal, .modal-backdrop").forEach((el) => el.remove());
    const frame = document.createElement("iframe");
    frame.src = u;
    frame.style.cssText = "position:fixed;inset:0;width:100%;height:100%;border:0;z-index:99990;background:#525659";
    document.body.appendChild(frame);
    window.__guidePicture = true;
  }, url);
  await page.waitForTimeout(spec.wait || 3500);
}

async function attach(page, spec) {
  const file = path.join(DATA.site_dir, "demo", spec.path);
  await page.locator(`.layout-main-section ${control(spec.name)} button`).first().click();
  const input = page.locator(".modal.show input[type=file]").first();
  await input.waitFor({ state: "attached", timeout: 8000 });
  await input.setInputFiles(file);
  await page.waitForTimeout(700);
  const upload = page.locator(".modal.show .file-uploader .btn-primary, .modal.show .modal-footer .btn-primary").first();
  await upload.click();
  await page.waitForFunction((n) => window.cur_frm && cur_frm.doc[n], spec.name, { timeout: 20000 }).catch(() => {});
  await settle(page, 1500);
}

// Data Import: Frappe 16's import wizard is its own bundle; upload and start through its server
// methods, the wizard then shows the preview and the log as it would after a drop.
async function importUpload(page, spec) {
  const file = path.join(DATA.site_dir, "demo", spec.path);
  const content = fs.readFileSync(file).toString("base64");
  await page.evaluate(async ([name, b64]) => {
    const bytes = Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));
    const form = new FormData();
    form.append("file", new Blob([bytes], { type: "text/csv" }), name);
    form.append("is_private", "1");
    form.append("doctype", "Data Import");
    form.append("docname", cur_frm.doc.name);
    form.append("fieldname", "import_file");
    const r = await fetch("/api/method/upload_file", { method: "POST", body: form, headers: { "X-Frappe-CSRF-Token": frappe.csrf_token, Accept: "application/json" } });
    const url = (await r.json()).message.file_url;
    await cur_frm.set_value("import_file", url);
    await cur_frm.save();
  }, [path.basename(file), content]);
  await settle(page, 2500);
}

async function importStart(page) {
  await page.evaluate(async () => {
    await frappe.call({ method: "frappe.core.doctype.data_import.data_import.form_start_import", args: { data_import: cur_frm.doc.name } });
  });
  await page.waitForFunction(async () => {
    const r = await frappe.db.get_value("Data Import", cur_frm.doc.name, "status");
    return ["Success", "Partial Success", "Error"].includes(r.message.status);
  }, null, { timeout: 120000, polling: 2000 });
  await page.evaluate(() => cur_frm.reload_doc());
  await settle(page, 2500);
}

async function act(page, action) {
  const [kind, raw] = Object.entries(action)[0];
  const spec = typeof raw === "object" && raw !== null ? JSON.parse(fill(JSON.stringify(raw))) : fill(raw);
  switch (kind) {
    case "goto": await page.goto(BASE + spec, { waitUntil: "domcontentloaded" }); return settle(page, 1200);
    case "open": {
      await ensureDesk(page);
      const name = await firstName(page, spec.doctype, spec.filters || {});
      if (!name) throw new Error(`no ${spec.doctype} matching ${JSON.stringify(spec.filters)}`);
      return routeTo(page, ["Form", spec.doctype, name]);
    }
    case "list": await ensureDesk(page); await page.evaluate((s) => { frappe.route_options = s.filters; frappe.set_route("List", s.doctype); }, spec); return settle(page, 1500);
    case "report": await ensureDesk(page); await page.evaluate((s) => { frappe.route_options = s.filters || {}; frappe.set_route("query-report", s.name); }, spec); return settle(page, 2500);
    case "field": {
      const el = page.locator(`.layout-main-section ${control(spec.name)} :is(input, textarea)`).first();
      try { await el.waitFor({ state: "visible", timeout: 6000 }); await typeInto(page, el, spec.value); await el.evaluate((e) => e.blur()); }
      catch { await frmSet(page, spec.name, spec.value); } // shown only after another field changes
      return settle(page, 300);
    }
    case "link": return setLink(page, ".layout-main-section", spec.name, spec.value, spec.pick);
    case "select": return frmSet(page, spec.name, spec.value);
    case "date": return frmSet(page, spec.name, spec.value); // ISO date; the field shows the site format
    case "row": return gridRow(page, spec);
    case "save": return save(page);
    case "submit": return submit(page, spec === true ? {} : spec);
    case "create": return createNext(page, spec);
    case "primary": await clickPrimary(page); return settle(page, 1500);
    case "import_upload": return importUpload(page, spec);
    case "import_start": return importStart(page);
    case "click": return clickText(page, typeof spec === "string" ? { text: spec } : spec);
    case "tab": await glideClick(page, page.locator(".form-tabs .nav-link:visible").filter({ hasText: spec }).first()); return settle(page, 700);
    case "scroll": { const el = page.locator(`.layout-main-section ${control(spec)}`).first(); if (await el.isVisible().catch(() => false)) await el.scrollIntoViewIfNeeded(); return page.waitForTimeout(600); }
    case "highlight": return highlight(page, spec);
    case "wait": return page.waitForTimeout(+spec);
    case "wait_text": return page.locator(`text=/${spec.text}|${spec.alt || spec.text}/`).first().waitFor({ timeout: spec.timeout || 20000 });
    case "close_dialog": await page.keyboard.press("Escape"); return page.waitForTimeout(400);
    case "show_file": return showFile(page, spec);
    case "menu": return pageMenu(page, spec);
    case "popup_pdf": return popupPdf(page, typeof spec === "string" ? { text: spec } : spec);
    case "attach": return attach(page, spec);
    default: throw new Error(`unknown action ${kind}`);
  }
}

// ---- one flow -------------------------------------------------------------------------------
async function recordFlow(browser, flow) {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "guide-"));
  const ctx = await browser.newContext({ viewport: VIEW, locale: "fr-FR", timezoneId: "Africa/Casablanca", recordVideo: { dir: tmp, size: VIEW } });
  await ctx.addInitScript(CURSOR_SCRIPT);
  const page = await ctx.newPage();
  page.setDefaultTimeout(15000);
  fs.mkdirSync(path.join(MEDIA, flow.slug), { recursive: true });

  await page.setContent(card("intro", flow));
  await pause(page, 2600);

  let role = null;
  for (const [i, step] of flow.steps.entries()) {
    const label = `${i + 1}. ${step.title}`;
    try {
      if (step.role && step.role !== role) {
        await login(page, step.role);
        role = step.role;
        await page.goto(BASE + "/app", { waitUntil: "domcontentloaded" });
        await settle(page, 800);
        await caption(page, `Connecté en tant que ${site.roles[role].label}`, "Rôle");
        await pause(page, 1600);
      }
      await caption(page, label, site.roles[step.role || role]?.label);
      for (const action of step.do || []) {
        try {
          await act(page, action);
          await caption(page, label, site.roles[step.role || role]?.label);
          await pause(page, 450);
        } catch (e) {
          problems.push(`${flow.slug} step ${step.id} ${Object.keys(action)[0]}: ${e.message.split("\n")[0]}`);
        }
      }
      await pause(page, 700);
      if (step.shot !== false) {
        await hideCaption(page, true);
        await showCursor(page, false);
        await page.screenshot({ path: path.join(MEDIA, flow.slug, `${step.id}.png`) });
        await showCursor(page, true);
        await hideCaption(page, false);
      }
      await pause(page, 1800);
      if (await page.locator(".modal.show").count()) { await page.keyboard.press("Escape"); await page.waitForTimeout(300); }
    } catch (e) {
      problems.push(`${flow.slug} step ${step.id}: ${e.message.split("\n")[0]}`);
    }
  }

  await page.setContent(card("outro", flow));
  await pause(page, 2200);
  const video = page.video();
  await ctx.close();
  const webm = await video.path();
  const mp4 = path.join(MEDIA, `${flow.slug}.mp4`);
  execFileSync(process.env.FFMPEG, ["-loglevel", "error", "-y", "-i", webm, "-c:v", "libx264", "-preset", "slow", "-crf", "27",
    "-pix_fmt", "yuv420p", "-movflags", "+faststart", "-an", mp4]);
  execFileSync(process.env.FFMPEG, ["-loglevel", "error", "-y", "-ss", "1.4", "-i", mp4, "-frames:v", "1", "-q:v", "3", path.join(MEDIA, `${flow.slug}.jpg`)]);
  fs.rmSync(tmp, { recursive: true, force: true });
  console.log(`>> ${flow.slug}: ${flow.steps.length} steps, ${(fs.statSync(mp4).size / 1e6).toFixed(1)} MB`);
}

(async () => {
  if (!PASSWORD) throw new Error("DEMO_PASSWORD is not set");
  const browser = await pw.chromium.launch({ executablePath: process.env.CHROME, headless: true, slowMo: SLOWMO });
  for (const flow of DATA.flows) {
    if (ONLY.length && !ONLY.includes(flow.slug)) continue;
    await recordFlow(browser, flow);
  }
  await browser.close();
  if (problems.length) {
    console.log(`\n${problems.length} action(s) to look at:`);
    for (const p of problems) console.log("  - " + p);
    process.exitCode = 3;
  } else console.log("\nall actions played");
})().catch((e) => { console.error(e.message); process.exit(1); });
