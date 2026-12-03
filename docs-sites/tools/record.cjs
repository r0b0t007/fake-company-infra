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
  const r = await page.request.post(`${BASE}/api/method/login`, { form: { usr: user, pwd: PASSWORD } });
  if (!r.ok()) throw new Error(`login ${user} failed: HTTP ${r.status()}`);
}

function control(name) {
  return `.frappe-control[data-fieldname="${name}"]`;
}

async function typeInto(page, locator, value) {
  await locator.click();
  await locator.fill("");
  await locator.pressSequentially(String(value), { delay: 45 });
}

async function setLink(page, scope, name, value, pick) {
  const input = page.locator(`${scope} ${control(name)} input`).first();
  await typeInto(page, input, value);
  const option = page.locator(".awesomplete ul[role=listbox] li, .awesomplete li").filter({ hasText: pick || value }).first();
  try {
    await option.waitFor({ state: "visible", timeout: 6000 });
    await page.waitForTimeout(250);
    await option.click();
  } catch {
    await input.press("Tab");
  }
  await settle(page, 300);
}

async function frmSet(page, name, value) {
  await page.evaluate(([n, v]) => cur_frm.set_value(n, v), [name, value]);
  await settle(page, 300);
}

async function gridRow(page, spec) {
  const table = page.locator(`.layout-main-section ${control(spec.table)}`).first();
  await table.scrollIntoViewIfNeeded();
  if (spec.add) {
    await table.locator(".grid-add-row").first().click();
    await page.waitForTimeout(400);
  }
  const rows = table.locator(".grid-body .grid-row");
  const count = await rows.count();
  const idx = spec.index === "last" || spec.add ? count : spec.index || 1;
  const row = table.locator(`.grid-body .grid-row[data-idx="${idx}"]`);
  await row.locator(`.grid-static-col[data-fieldname="${spec.field}"]`).click();
  const input = row.locator(`${control(spec.field)} input`).first();
  await input.waitFor({ state: "visible", timeout: 5000 });
  if (spec.link) {
    await typeInto(page, input, spec.value);
    const option = page.locator(".awesomplete li").filter({ hasText: spec.value }).first();
    try { await option.waitFor({ state: "visible", timeout: 6000 }); await option.click(); } catch { await input.press("Tab"); }
  } else {
    await typeInto(page, input, spec.value);
    await input.press("Tab");
  }
  await settle(page, 400);
}

async function clickText(page, spec) {
  const texts = [spec.text, spec.alt].filter(Boolean);
  for (const t of texts) {
    const el = page.locator(`button:visible, a:visible, .dropdown-item:visible, .btn:visible`).filter({ hasText: t }).first();
    if (await el.count()) { await el.click(); await settle(page, 500); return; }
  }
  throw new Error(`no button or link "${texts.join('" / "')}"`);
}

async function clickPrimary(page) {
  const btn = page.locator(".page-head:visible .primary-action:visible, .page-actions .btn-primary:visible").first();
  await btn.click();
}

async function save(page) {
  await page.keyboard.press("Control+s");
  await page.waitForFunction(() => window.cur_frm && !cur_frm.is_dirty() && !cur_frm.is_new(), null, { timeout: 20000 });
  await settle(page, 700);
}

async function submit(page, spec) {
  const expectError = spec && spec.expect_error;
  await clickPrimary(page);
  const confirm = page.locator(".modal.show .btn-primary").filter({ hasText: /Oui|Yes/ }).first();
  try { await confirm.waitFor({ state: "visible", timeout: 5000 }); await page.waitForTimeout(400); await confirm.click(); } catch {}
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
  await group.locator("button").first().click();
  await page.waitForTimeout(400);
  await page.locator(".dropdown-menu.show .dropdown-item, .dropdown-menu.show a").filter({ hasText: label }).first().click();
  await settle(page, 1200);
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
  await page.waitForTimeout(600);
}

async function attach(page, spec) {
  const file = path.join(DATA.site_dir, "demo", spec.path);
  await page.locator(`.layout-main-section ${control(spec.name)} button`).first().click();
  const input = page.locator(".modal.show input[type=file]").first();
  await input.waitFor({ state: "attached", timeout: 8000 });
  await input.setInputFiles(file);
  await page.waitForTimeout(700);
  await page.locator(".modal.show .btn-primary").filter({ hasText: /Télécharger|Envoyer|Upload/ }).first().click();
  await settle(page, 1500);
}

async function act(page, action) {
  const [kind, raw] = Object.entries(action)[0];
  const spec = typeof raw === "object" && raw !== null ? JSON.parse(fill(JSON.stringify(raw))) : fill(raw);
  switch (kind) {
    case "goto": await page.goto(BASE + spec, { waitUntil: "domcontentloaded" }); return settle(page, 1200);
    case "open": {
      const name = await firstName(page, spec.doctype, spec.filters || {});
      if (!name) throw new Error(`no ${spec.doctype} matching ${JSON.stringify(spec.filters)}`);
      return routeTo(page, ["Form", spec.doctype, name]);
    }
    case "list": await page.evaluate((s) => { frappe.route_options = s.filters; frappe.set_route("List", s.doctype); }, spec); return settle(page, 1500);
    case "report": await page.evaluate((s) => { frappe.route_options = s.filters || {}; frappe.set_route("query-report", s.name); }, spec); return settle(page, 2500);
    case "field": return typeInto(page, page.locator(`.layout-main-section ${control(spec.name)} :is(input, textarea)`).first(), spec.value).then(() => settle(page, 300));
    case "link": return setLink(page, ".layout-main-section", spec.name, spec.value, spec.pick);
    case "select": return frmSet(page, spec.name, spec.value);
    case "row": return gridRow(page, spec);
    case "save": return save(page);
    case "submit": return submit(page, spec === true ? {} : spec);
    case "create": return createNext(page, spec);
    case "click": return clickText(page, typeof spec === "string" ? { text: spec } : spec);
    case "tab": await page.locator(".form-tabs .nav-link").filter({ hasText: spec }).first().click(); return settle(page, 700);
    case "scroll": await page.locator(`.layout-main-section ${control(spec)}`).first().scrollIntoViewIfNeeded(); return page.waitForTimeout(600);
    case "highlight": return highlight(page, spec);
    case "wait": return page.waitForTimeout(+spec);
    case "wait_text": return page.locator(`text=/${spec.text}|${spec.alt || spec.text}/`).first().waitFor({ timeout: spec.timeout || 20000 });
    case "close_dialog": await page.keyboard.press("Escape"); return page.waitForTimeout(400);
    case "show_file": return showFile(page, spec);
    case "attach": return attach(page, spec);
    default: throw new Error(`unknown action ${kind}`);
  }
}

// ---- one flow -------------------------------------------------------------------------------
async function recordFlow(browser, flow) {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "guide-"));
  const ctx = await browser.newContext({ viewport: VIEW, locale: "fr-FR", timezoneId: "Africa/Casablanca", recordVideo: { dir: tmp, size: VIEW } });
  const page = await ctx.newPage();
  page.setDefaultTimeout(15000);
  fs.mkdirSync(path.join(MEDIA, flow.slug), { recursive: true });

  await page.setContent(card("intro", flow));
  await page.waitForTimeout(2600);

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
        await page.waitForTimeout(1600);
      }
      await caption(page, label, site.roles[step.role || role]?.label);
      for (const action of step.do || []) {
        try {
          await act(page, action);
          await caption(page, label, site.roles[step.role || role]?.label);
        } catch (e) {
          problems.push(`${flow.slug} step ${step.id} ${Object.keys(action)[0]}: ${e.message.split("\n")[0]}`);
        }
      }
      await page.waitForTimeout(700);
      if (step.shot !== false) {
        await hideCaption(page, true);
        await page.screenshot({ path: path.join(MEDIA, flow.slug, `${step.id}.png`) });
        await hideCaption(page, false);
      }
      await page.waitForTimeout(1800);
      if (await page.locator(".modal.show").count()) { await page.keyboard.press("Escape"); await page.waitForTimeout(300); }
    } catch (e) {
      problems.push(`${flow.slug} step ${step.id}: ${e.message.split("\n")[0]}`);
    }
  }

  await page.setContent(card("outro", flow));
  await page.waitForTimeout(2200);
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
  const browser = await pw.chromium.launch({ executablePath: process.env.CHROME, headless: true });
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
