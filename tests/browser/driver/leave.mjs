// A page that holds a move with onLeave (tests/fixtures/ui_layout/draft.jsx),
// the same for a build a Saba server describes and for one of files.
export function checkLeave({ scenario, check, open, sameDocument, text, path }) {
  const asked = (page) => page.waitForSelector("#question:not([hidden])");
  const at = (page, where) => page.waitForFunction((where) => location.pathname + location.search + location.hash === where, where);
  const questions = (page) => page.evaluate(() => globalThis.questions ?? 0);
  // /, /items/7, /draft and /form, at the draft, with text in it.
  const drafting = async (page, unsaved = true) => {
    await open(page, "/");
    for (const [link, shown] of [["#to-seven", "#item"], ["#to-draft", "#draft"], ["#to-form", "#form"]]) {
      await page.click(link);
      await page.waitForSelector(shown);
    }
    await page.goBack();
    await page.waitForSelector("#draft");
    await page.fill("#note", "unsaved");
    await page.evaluate((unsaved) => { globalThis.unsaved = unsaved; }, unsaved);
  };
  // The page, its text, its title and its address are as they were.
  const kept = async (page, what, where = "/draft") => {
    await at(page, where);
    await page.waitForTimeout(150);
    check(`${what} leaves the reader where they were`,
      [path(page), await page.inputValue("#note"), await page.title(), await text(page, "#where"), await text(page, "#busy"), await sameDocument(page)],
      [where, "unsaved", "Draft", "/draft", "no", true]);
  };
  const saved = (page) => page.evaluate(() => { globalThis.unsaved = false; });
  const step = async (page, how, shown, where) => {
    await page[how]();
    await page.waitForSelector(shown);
    check(`${how} to ${where}`, [path(page), await sameDocument(page)], [where, true]);
  };

  scenario("onLeave and a link", {}, async (page) => {
    await drafting(page);
    const entries = await page.evaluate(() => history.length);
    await page.click("#to-seven");
    await asked(page);
    check("the address waits for the answer", [path(page), await text(page, "#busy")], ["/draft", "no"]);
    await page.click("#stay");
    await kept(page, "a refused link");
    check("a refused link adds no entry", await page.evaluate(() => history.length), entries);
    await page.click("#to-seven");
    await asked(page);
    await page.click("#leave");
    await page.waitForSelector("#item");
    check("an allowed link", [path(page), await sameDocument(page), await questions(page)], ["/items/7", true, 2]);
    await page.click("#to-form");
    await page.waitForSelector("#form");
    check("the question went with its page", await questions(page), 2);
  });

  scenario("onLeave and Back", {}, async (page) => {
    await drafting(page);
    // By the wheel, which also ends the hold on the scroll restored a moment ago.
    await page.mouse.move(200, 400);
    await page.mouse.wheel(0, 300);
    await page.waitForFunction(() => scrollY > 200);
    await page.waitForTimeout(500);
    const scrolled = await page.evaluate(() => Math.round(scrollY));
    await page.goBack();
    await asked(page);
    await page.evaluate(() => document.querySelector("#stay").click());
    await kept(page, "a refused Back");
    check("a refused Back keeps the scroll", await page.evaluate(() => Math.round(scrollY)), scrolled);
    await saved(page);
    await step(page, "goBack", "#item", "/items/7");
    await step(page, "goForward", "#draft", "/draft");
    await step(page, "goForward", "#form", "/form");
    await step(page, "goBack", "#draft", "/draft");
    await page.evaluate(() => { globalThis.unsaved = true; });
    await page.goBack();
    await asked(page);
    await page.click("#leave");
    await page.waitForSelector("#item");
    check("an allowed Back", [path(page), await sameDocument(page)], ["/items/7", true]);
    await step(page, "goBack", "#home", "/");
  });

  scenario("onLeave and Forward", {}, async (page) => {
    await drafting(page);
    await page.goForward();
    await asked(page);
    await page.click("#stay");
    await kept(page, "a refused Forward");
    await saved(page);
    await step(page, "goBack", "#item", "/items/7");
    await step(page, "goForward", "#draft", "/draft");
    await page.evaluate(() => { globalThis.unsaved = true; });
    await page.goForward();
    await asked(page);
    await page.click("#leave");
    await page.waitForSelector("#form");
    check("an allowed Forward", [path(page), await sameDocument(page)], ["/form", true]);
  });

  scenario("onLeave with confirm()", {}, async (page) => {
    await drafting(page, "confirm");
    let leave = false;
    page.on("dialog", (dialog) => leave ? dialog.accept() : dialog.dismiss());
    await page.click("#to-seven");
    await kept(page, "a dismissed confirm() on a link");
    await page.evaluate(() => history.back());
    await page.waitForFunction(() => globalThis.questions === 2);
    await kept(page, "a dismissed confirm() on Back");
    leave = true;
    await step(page, "goBack", "#item", "/items/7");
    check("each move asked once", await questions(page), 3);
  });

  scenario("a move while onLeave asks", {}, async (page) => {
    await drafting(page);
    await page.goBack();
    await asked(page);
    await page.click("#to-form");
    await page.evaluate(() => history.go(-1));
    await page.waitForTimeout(300);
    check("the question stands", [await questions(page), await page.isVisible("#question")], [1, true]);
    await page.click("#stay");
    await kept(page, "a refusal after dropped moves");
    await page.click("#to-seven");
    await asked(page);
    await page.evaluate(() => history.back());
    await page.waitForTimeout(300);
    check("a traversal is put back while a link asks", [path(page), await questions(page)], ["/draft", 2]);
    await page.click("#leave");
    await page.waitForSelector("#item");
    check("the asked move goes on", [path(page), await sameDocument(page)], ["/items/7", true]);
    await step(page, "goBack", "#draft", "/draft");
  });

  scenario("onLeave past the page's own entries", {}, async (page) => {
    await drafting(page);
    await page.click("#lower");
    await at(page, "/draft#low");
    await page.click("#lower");
    await page.evaluate(() => history.pushState({ mine: 1 }, "", "?tab=2"));
    await page.evaluate(() => history.go(-1));
    await at(page, "/draft#low");
    check("the page's own entries ask nothing", await questions(page), 0);
    await page.evaluate(() => history.go(1));
    await at(page, "/draft?tab=2");
    check("the page's state stays", await page.evaluate(() => history.state.mine), 1);
    await page.evaluate(() => history.go(-3));
    await asked(page);
    check("three back is another page", path(page), "/items/7");
    await page.evaluate(() => document.querySelector("#stay").click());
    await at(page, "/draft?tab=2");
    check("a refused step over them lands on the same entry", await page.evaluate(() => [history.state.mine, document.querySelector("#note").value]), [1, "unsaved"]);
    await saved(page);
    await page.evaluate(() => history.go(-3));
    await page.waitForSelector("#item");
    check("the entries are as they were", [path(page), await sameDocument(page)], ["/items/7", true]);
  });

  scenario("a link that opens a document", {}, async (page) => {
    await drafting(page);
    await page.click("#to-plain");
    await page.waitForSelector("#plain");
    check("onLeave holds moves in place only", [path(page), await sameDocument(page)], ["/plain", false]);
  });
}
