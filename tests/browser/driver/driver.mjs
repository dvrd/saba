// Loads a Saba fixture page in Firefox or WebKit through Playwright, for the
// Odin UI suites that otherwise drive Chromium directly.
//
//   node tests/browsers/driver.mjs ENGINE dump URL [SECONDS]
//     Prints the document once its <pre id="result"> holds a result, like
//     Chromium's --dump-dom.
//   node tests/browsers/driver.mjs ENGINE navigate URL [SECONDS]
//     Opens the page and keeps the browser alive while the page navigates and
//     reports to the fixture server itself. Ends after SECONDS or on SIGTERM.
//   node tests/browsers/driver.mjs ENGINE probe
//     Prints the browser build's version, or skips.
//   node tests/browsers/driver.mjs ENGINE forms URL [SECONDS [CHROMIUM]]
//     Sends the form at URL with script and again without, and prints what
//     the page showed as JSON (see forms_test.odin).
//   node tests/browsers/driver.mjs ENGINE layouts ORIGIN [SECONDS [CHROMIUM]]
//     Moves between the pages of a layout and prints what failed as JSON (see
//     layouts.mjs and layouts_test.odin).
//   node tests/browsers/driver.mjs ENGINE static DIRECTORY [SECONDS [CHROMIUM]]
//     The same for a build exported to DIRECTORY, which the driver serves as
//     plain files (see static.mjs and static_test.odin).
//
// ENGINE is firefox or webkit, or chromium for forms, layouts and static, with CHROMIUM naming the
// browser to launch. Exits with 77 and a one-line reason when
// Playwright or the engine's browser build is not installed.
// PLAYWRIGHT_PATH can name a Playwright package outside tests/browsers.
import { existsSync } from "node:fs";
import { createRequire } from "node:module";
import { checkLayouts } from "./layouts.mjs";
import { checkStatic } from "./static.mjs";

const SKIP = 77;
const [engine, mode, url, seconds = "30", chromium] = process.argv.slice(2);
const engines = ["forms", "layouts", "static"].includes(mode) ? ["chromium", "firefox", "webkit"] : ["firefox", "webkit"];
if (!engines.includes(engine) || !["dump", "navigate", "probe", "forms", "layouts", "static"].includes(mode) || (!url && mode !== "probe")) {
  console.error("usage: driver.mjs firefox|webkit dump|navigate|probe|forms|layouts|static [URL [SECONDS [CHROMIUM]]]");
  process.exit(2);
}

let playwright;
try {
  playwright = createRequire(import.meta.url)(process.env.PLAYWRIGHT_PATH || "playwright");
} catch {
  console.log("SKIP: Playwright is not installed. Run npm ci in tests/browsers or set PLAYWRIGHT_PATH.");
  process.exit(SKIP);
}
const type = playwright[engine];
if (engine !== "chromium" && !existsSync(type.executablePath())) {
  console.log(`SKIP: Playwright's ${engine} build is missing. Run npx playwright install ${engine} in tests/browsers.`);
  process.exit(SKIP);
}

const deadline = Number(seconds) * 1000;
// Playwright turns Firefox's back/forward cache off, because it loses a page
// that comes back from it: goBack times out and the page's address stays the
// one it left. The native history fixture moves by itself and needs the cache,
// so it is on where the driver only watches. Playwright's WebKit build never
// restores a page from its back/forward cache (see browser_test.odin).
const watches = ["dump", "navigate"].includes(mode);
const browser = await type.launch({
  headless: true,
  executablePath: engine === "chromium" ? chromium : undefined,
  firefoxUserPrefs: engine === "firefox" && watches ? { "fission.bfcacheInParent": true } : undefined,
});
let closing = false;
async function close(code) {
  if (closing) return;
  closing = true;
  await browser.close().catch(() => {});
  process.exit(code);
}
process.on("SIGTERM", () => close(0));
process.on("SIGINT", () => close(130));

try {
  if (mode === "probe") {
    console.log(browser.version());
    await close(0);
  }
  if (mode === "forms") {
    process.stdout.write(JSON.stringify(await sendForms(url, deadline)));
    await close(0);
  }
  if (mode === "layouts") {
    process.stdout.write(JSON.stringify(await checkLayouts(browser, url, deadline)));
    await close(0);
  }
  if (mode === "static") {
    process.stdout.write(JSON.stringify(await checkStatic(browser, url, deadline)));
    await close(0);
  }
  const page = await browser.newPage();
  // The navigate log is shown only when the fixture fails; dump output is not.
  if (mode === "navigate") page.on("console", message => console.error(`console.${message.type()}: ${message.text()}`));
  page.on("pageerror", error => console.error(`page error: ${error.stack || error}`));
  await page.goto(url, { waitUntil: mode === "dump" ? "load" : "commit" });
  if (mode === "dump") {
    await page.waitForFunction(() => {
      const text = document.getElementById("result")?.textContent;
      return text && text !== "pending";
    }, null, { timeout: deadline, polling: 50 });
    process.stdout.write(await page.content());
    await close(0);
  } else {
    await new Promise(resolve => setTimeout(resolve, deadline));
    await close(0);
  }
} catch (error) {
  console.error(error.stack || String(error));
  await close(1);
}

// The note form (tests/fixtures/ui/note.jsx): refused, then saved, once with
// script and once without.
async function sendForms(url, timeout) {
  const report = {};
  const slot = (page, name) => page.textContent(`[data-saba-error="${name}"]`);
  {
    const page = await browser.newPage();
    page.setDefaultTimeout(timeout);
    page.on("pageerror", error => console.error(`page error: ${error.stack || error}`));
    await page.goto(url);
    await page.waitForSelector("[data-saba-host]:not([data-saba-pending])", { state: "attached" });
    await page.fill("input[name=title]", "");
    await page.click("button");
    await page.waitForFunction(() => document.querySelector('[data-saba-error="title"]').textContent !== "");
    report.script = {
      refused: await slot(page, "title"),
      invalid: await page.getAttribute("input[name=title]", "aria-invalid"),
      url: new URL(page.url()).pathname,
    };
    await page.fill("input[name=title]", "Plan");
    await page.click("button");
    await page.waitForFunction(() => document.getElementById("saved").textContent !== "");
    Object.assign(report.script, {
      saved: await page.textContent("#saved"),
      cleared: await slot(page, "title"),
      value: await page.inputValue("input[name=title]"),
      valid: await page.getAttribute("input[name=title]", "aria-invalid"),
    });
    await page.close();
  }
  {
    const context = await browser.newContext({ javaScriptEnabled: false });
    const page = await context.newPage();
    page.setDefaultTimeout(timeout);
    await page.goto(url);
    await page.fill("input[name=title]", "taken <b>");
    const [refused] = await Promise.all([page.waitForNavigation(), page.click("button")]);
    report.native = {
      status: refused.status(),
      refused: await slot(page, "title"),
      value: await page.inputValue("input[name=title]"),
      invalid: await page.getAttribute("input[name=title]", "aria-invalid"),
    };
    await page.fill("input[name=title]", "Plan");
    const [saved] = await Promise.all([page.waitForNavigation(), page.click("button")]);
    const posted = saved.request().redirectedFrom();
    Object.assign(report.native, {
      redirect: posted ? (await posted.response())?.status() ?? 0 : 0,
      url: new URL(page.url()).pathname,
      afterValue: await page.inputValue("input[name=title]"),
      busy: await page.getAttribute("[data-saba-host]", "aria-busy") ?? "",
    });
    // The recovery link would appear after four seconds; reloading cannot
    // start a page without script, so it stays hidden.
    await page.waitForTimeout(4500);
    report.native.recoveryShown = await page.isVisible("[data-saba-recover]");
    await context.close();
  }
  return report;
}
