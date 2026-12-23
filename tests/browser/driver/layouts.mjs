// Moves between the pages of a layout (tests/fixtures/ui_layout), as a reader
// makes them. Returns how many facts were checked and the ones that failed.
import { checkLeave } from "./leave.mjs";

const AT_ONCE = 4;

// Addresses whose captures need decoding, and the captures. The server sends
// them in one mode and the browser reads them in the other.
const CAPTURES = [
  ["/docs/guide/intro", { rest: "guide/intro" }], ["/docs/a%20b/caf%C3%A9", { rest: "a b/caf\u00e9" }],
  ["/docs/50%25/%22q%22", { rest: '50%/"q"' }], ["/docs/a+b/%3Cc%3E?x=%20#y", { rest: "a+b/<c>" }],
  ["/all", { rest: "" }], ["/all/x/y%2By", { rest: "x/y+y" }], ["/one/%E2%82%AC%26", { name: "\u20ac&" }],
];

export function checkParams({ scenario, check, open, sameDocument, text }) {
  scenario("captures", {}, async (page) => {
    await open(page, "/");
    for (const [address, params] of CAPTURES) {
      await page.evaluate((href) => {
        document.querySelector("#docs")?.setAttribute("id", "before");
        const link = Object.assign(document.createElement("a"), { href });
        document.querySelector("nav").append(link);
        link.click();
      }, address);
      await page.waitForSelector("#docs");
      check(`the captures of ${address}`, [JSON.parse(await text(page, "#params")), await sameDocument(page)], [params, true]);
    }
  });
}

// What the scenarios of a layout share. run() plays them, and the function it
// returns gives the result.
export function createChecks(browser, base, timeout) {
  const failures = [];
  let checks = 0;
  const check = (what, actual, expected = true) => {
    checks++;
    if (JSON.stringify(actual) !== JSON.stringify(expected)) {
      failures.push(`${what}: got ${JSON.stringify(actual)}, expected ${JSON.stringify(expected)}`);
    }
  };
  // Each scenario has its own browser context, so one that fails says so and
  // the rest run, a few at a time.
  const scenarios = [];
  const scenario = (name, options, body) => scenarios.push({ name, options, body });
  const play = async ({ name, options, body }) => {
    const context = await browser.newContext(options);
    const page = await context.newPage();
    page.setDefaultTimeout(timeout);
    try {
      await body(page, context);
    } catch (error) {
      failures.push(`${name}: ${error.message.split("\n")[0]} (${error.stack.match(/\w+\.mjs:\d+/g)?.at(-1)}) at ${page.url()}`);
    } finally {
      await context.close();
    }
  };
  const open = async (page, path) => {
    await page.goto(base + path);
    await page.waitForSelector("[data-saba-host]:not([data-saba-pending])", { state: "attached" });
    await page.evaluate(() => { globalThis.moved = true; });
  };
  const sameDocument = (page) => page.evaluate(() => globalThis.moved === true);
  const text = (page, selector) => page.textContent(selector);
  const path = (page) => new URL(page.url()).pathname + new URL(page.url()).hash;
  const run = async () => {
    await Promise.all(Array.from({ length: AT_ONCE }, async () => {
      for (let next = scenarios.shift(); next; next = scenarios.shift()) await play(next);
    }));
    return () => ({ checks, failures });
  };
  return { check, scenario, open, sameDocument, text, path, run };
}

export async function checkLayouts(browser, base, timeout) {
  const checks = createChecks(browser, base, timeout);
  const { check, scenario, open, sameDocument, text, path } = checks;
  const read = async (path) => (await fetch(base + path)).json();
  const scroll = (page) => page.evaluate(() => Math.round(scrollY));
  const scrolledTo = (page, top) => page.waitForFunction((top) => Math.abs(scrollY - top) <= 1, top);

  checkParams(checks);
  checkLeave(checks);

  scenario("a move", {}, async (page) => {
    const documents = [], reads = [];
    page.on("request", (request) => {
      if (request.isNavigationRequest()) documents.push(request.url());
      if (request.url().includes("/api/items/")) reads.push(request.url());
    });
    await open(page, "/");
    check("the served current link", await page.getAttribute("#to-home", "aria-current"), "page");
    await page.click("#count");
    await page.click("#count");
    const ticks = Number(await text(page, "#ticks"));
    await page.evaluate(() => { globalThis.nav = document.querySelector("nav"); scrollTo(0, 300); });
    await page.click("#to-seven");
    await page.waitForSelector("#item");
    check("the document stayed", await sameDocument(page));
    check("one document was asked for", documents.length, 1);
    check("the layout's node stayed", await page.evaluate(() => nav === document.querySelector("nav")));
    check("the layout's counter", await text(page, "#count"), "2");
    await page.waitForFunction((before) => Number(document.querySelector("#ticks").textContent) > before, ticks);
    check("the page before is gone", await page.locator("#home").count(), 0);
    check("the page before was cleaned up", await page.evaluate(() => homesLeft), 1);
    check("the title", await page.title(), "Item");
    check("the address", path(page), "/items/7");
    check("the page read its own address", await text(page, "#built-at"), "/items/7");
    check("the page's data", await text(page, "#data"), "box");
    check("the layout's params", await text(page, "#param"), "7");
    check("the layout's path", await text(page, "#where"), "/items/7");
    check("the current link", [await page.getAttribute("#to-home", "aria-current"), await page.getAttribute("#to-seven", "aria-current")], [null, "page"]);
    check("the scroll", await scroll(page), 0);
    check("the focus", await page.evaluate(() => document.activeElement.textContent), "Item 7");
    check("the announcement", await text(page, "[data-saba-announcer]"), "Item");
    await page.waitForFunction(() => document.querySelector("#name").textContent === "Item number 7");
    check("the page's read took the start's answer", reads.length, 1);
    check("the hint is over", await text(page, "#busy"), "no");
    await page.click("#to-form");
    await page.waitForSelector("#form");
    check("autofocus", await page.evaluate(() => document.activeElement.id), "field");
    check("the counter still", await text(page, "#count"), "2");
  });

  scenario("history", {}, async (page) => {
    await open(page, "/");
    await page.evaluate(() => scrollTo(0, 900));
    await page.evaluate(() => document.querySelector("#to-seven").click());
    await page.waitForSelector("#item");
    await page.evaluate(() => scrollTo(0, 450));
    const entries = await page.evaluate(() => history.length);
    await page.evaluate(() => document.querySelector("#to-seven").click());
    await page.waitForFunction(() => scrollY === 0 && document.querySelector("#busy").textContent === "no" &&
      document.querySelector("#name").textContent !== "");
    check("the shown page's link adds no entry", await page.evaluate(() => history.length), entries);
    await page.evaluate(() => scrollTo(0, 450));
    await page.goBack();
    await page.waitForSelector("#home");
    await scrolledTo(page, 900);
    check("Back stayed in the document", await sameDocument(page));
    check("Back's title", await page.title(), "Home");
    await page.goForward();
    await page.waitForSelector("#item");
    await scrolledTo(page, 450);
    check("Forward", [path(page), await sameDocument(page)], ["/items/7", true]);

    // A reload in the middle of the history, then both directions again.
    await page.evaluate(() => document.querySelector("#to-form").click());
    await page.waitForSelector("#form");
    await page.goBack();
    await page.waitForSelector("#item");
    await scrolledTo(page, 450);
    await page.reload();
    await page.waitForSelector("#item");
    await scrolledTo(page, 450);
    check("the reload made a document", await sameDocument(page), false);
    await page.goBack();
    await page.waitForSelector("#home");
    await scrolledTo(page, 900);
    await page.goForward();
    await page.waitForSelector("#item");
    await page.goForward();
    await page.waitForSelector("#form");
    check("Forward after a reload", [path(page), await page.title()], ["/form", "Form"]);
  });

  scenario("fragments", {}, async (page) => {
    await open(page, "/");
    await page.click("#to-part");
    await page.waitForSelector("#item");
    const part = await scroll(page);
    check("a move to a fragment scrolls to it", part > 1500);
    check("a fragment's focus", await page.evaluate(() => document.activeElement.id), "part");
    await page.evaluate(() => scrollTo(0, 0));
    await page.click("#within");
    await page.waitForFunction(() => scrollY > 3000);
    check("a link within the page is the browser's", [path(page), await sameDocument(page)], ["/items/7#end", true]);
    await page.goBack();
    await page.goBack();
    await page.waitForSelector("#home");
    check("Back past fragments", [path(page), await sameDocument(page)], ["/", true]);
  });

  scenario("the page's own history", {}, async (page) => {
    await open(page, "/");
    await page.click("#to-seven");
    await page.waitForSelector("#item");
    await page.evaluate(() => { globalThis.item = document.querySelector("#item"); history.pushState({ mine: 1 }, "", "?tab=2"); });
    for (const step of ["goBack", "goForward", "goBack"]) {
      await page[step]();
      await page.waitForTimeout(100);
      check(`${step} between the page's own entries keeps it`, await page.evaluate(() => item === document.querySelector("#item")));
    }
  });

  scenario("the browser's own links", {}, async (page, context) => {
    await open(page, "/");
    const opened = context.waitForEvent("page");
    await page.click("#to-seven", { modifiers: ["ControlOrMeta"] });
    const tab = await opened;
    await tab.waitForSelector("#item");
    check("a modified press opens a tab", [path(tab), path(page), await page.locator("#home").count()], ["/items/7", "/", 1]);
    await tab.close();
    await page.click("#to-prevented");
    await page.waitForTimeout(200);
    check("a prevented press goes nowhere", path(page), "/");
    for (const [link, landed, selector] of [
      ["#to-reload", "/items/9", "#item"], ["#to-other", "/other", ".other #plain"], ["#to-plain", "/plain", "#plain"],
      ["#to-private", "/login", "#login"],
    ]) {
      await open(page, "/");
      await page.click(link);
      await page.waitForSelector(selector);
      check(`${link} opens a document`, [path(page), await sameDocument(page)], [landed, false]);
    }
    await page.goBack();
    await page.waitForSelector("#home");
    check("Back from the refused page", path(page), "/");
  });

  scenario("a page that throws", {}, async (page) => {
    await open(page, "/");
    await page.click("#to-broken");
    await page.waitForSelector("#broken");
    check("a throwing page opens as a document", [path(page), await sameDocument(page)], ["/broken", false]);
    let reports = [];
    for (let tries = 0; tries < 40 && !reports.length; tries++) {
      await page.waitForTimeout(50);
      reports = await read("/reports");
    }
    check("its error was reported", reports.some((message) => message.includes("broken-in-place")));
    await page.goBack();
    await page.waitForSelector("#home");
    check("it left one entry", path(page), "/");
  });

  scenario("a newer press", {}, async (page) => {
    await open(page, "/");
    let release;
    const held = new Promise((resolve) => { release = resolve; });
    await page.route("**/items/7", async (route) => {
      await held;
      await route.continue().catch(() => {});
    });
    await page.click("#to-seven");
    await page.waitForFunction(() => document.querySelector("#busy").textContent === "yes");
    check("the page before stays while the next loads", await page.locator("#home").count(), 1);
    check("the address waits too", path(page), "/");
    await page.click("#to-eight");
    await page.waitForSelector("#item");
    release();
    await page.waitForTimeout(200);
    check("the newer press wins", [path(page), await page.textContent("h1"), await sameDocument(page)], ["/items/8", "Item 8", true]);
    await page.goBack();
    await page.waitForSelector("#home");
    check("the older one left no entry", path(page), "/");
  });

  scenario("a failed answer", {}, async (page) => {
    await open(page, "/");
    let refused = 0;
    await page.route("**/items/7", (route) => {
      if (!route.request().headers()["saba-navigate"]) return route.continue();
      refused++;
      return route.abort();
    });
    await page.click("#to-seven");
    await page.waitForSelector("#item");
    check("a move with no answer opens the document", [refused, path(page), await sameDocument(page)], [1, "/items/7", false]);
    await page.unroute("**/items/7");
    // An entry file that cannot load.
    await open(page, "/");
    await page.route("**/entry-*.mjs", (route) => route.abort());
    await page.click("#to-form");
    await page.waitForSelector("#form");
    check("a move whose module fails opens the document", [path(page), await sameDocument(page)], ["/form", false]);
  });

  scenario("asking ahead", {}, async (page) => {
    await open(page, "/");
    const asked = [];
    page.on("request", (request) => { if (new URL(request.url()).pathname === "/items/7") asked.push(request.headers()["saba-navigate"] ?? "document"); });
    await page.hover("#to-seven");
    await page.waitForFunction(() => document.head.querySelectorAll("link[rel=modulepreload]").length > 0);
    await page.waitForTimeout(500);
    check("a rest asks for the description", asked, ["1"]);
    await page.click("#to-seven");
    await page.waitForSelector("#item");
    check("the press takes that answer", asked, ["1"]);
  });

  scenario("pages of a shell", {}, async (page) => {
    await page.goto(base + "/legacy/one");
    await page.waitForSelector("main > #one");
    await page.evaluate(() => { globalThis.moved = true; });
    await page.click("#count");
    await page.click("#to-two");
    await page.waitForSelector("main > #two");
    check("a move between them", [path(page), await page.title(), await text(page, "#count"), await sameDocument(page)], ["/legacy/two", "Two", "1", true]);
    check("the focus", await page.evaluate(() => document.activeElement.textContent), "Two");
    await page.goBack();
    await page.waitForSelector("#one");
    check("Back", [path(page), await text(page, "#count"), await sameDocument(page)], ["/legacy/one", "1", true]);
    // A compiled page's document has another head, so it opens whole.
    await page.click("#to-home");
    await page.waitForSelector("#home");
    check("a compiled page is another document", [path(page), await sameDocument(page)], ["/", false]);
  });

  scenario("a layout that scrolls its page", {}, async (page) => {
    await open(page, "/");
    const top = () => page.evaluate(() => document.querySelector("main").scrollTop);
    await page.evaluate(() => {
      const main = document.querySelector("main");
      Object.assign(main.style, { height: "400px", overflow: "auto" });
      main.scrollTop = 700;
      document.querySelector("#to-seven").click();
    });
    await page.waitForSelector("#item");
    check("a move starts at the top", await top(), 0);
    await page.goBack();
    await page.waitForSelector("#home");
    check("Back restores it", await top(), 700);
  });

  for (const [reducedMotion, fades] of [["no-preference", 1], ["reduce", 0]]) {
    scenario(`transitions with ${reducedMotion}`, { reducedMotion }, async (page) => {
      await open(page, "/");
      const supported = await page.evaluate(() => {
        globalThis.fades = 0;
        const real = document.startViewTransition;
        if (real) document.startViewTransition = function (change) { fades++; return real.call(this, change); };
        return Boolean(real);
      });
      await page.click("#to-seven");
      await page.waitForSelector("#item");
      if (supported) check(`cross-fades with ${reducedMotion}`, await page.evaluate(() => fades), fades);
    });
  }

  scenario("Back while a page loads", {}, async (page) => {
    await open(page, "/");
    await page.click("#to-seven");
    await page.waitForSelector("#item");
    let release;
    const held = new Promise((resolve) => { release = resolve; });
    await page.route("**/form", async (route) => {
      await held;
      await route.continue().catch(() => {});
    });
    await page.click("#to-form");
    await page.waitForFunction(() => document.querySelector("#busy").textContent === "yes");
    await page.goBack();
    await page.waitForSelector("#home");
    release();
    await page.waitForTimeout(200);
    check("Back cancels the move", [path(page), await page.locator("#form").count(), await text(page, "#busy")], ["/", 0, "no"]);
  });

  scenario("a visit without script", { javaScriptEnabled: false }, async (page) => {
    await page.goto(base + "/");
    check("the served page is whole", [await text(page, "nav #to-seven"), await text(page, "main h1")], ["Seven", "Home"]);
    await page.click("#to-seven");
    await page.waitForSelector("#item");
    check("links are documents without script", [path(page), await page.title()], ["/items/7", "Item"]);
  });

  return (await checks.run())();
}
