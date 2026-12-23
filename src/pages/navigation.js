// A page in a layout: the document's first page is attached or mounted with
// its layout, and a press on a link to another page of the same layout then
// replaces only the page. The server decides every move: it is asked for the
// page's description with the route's own checks. A build with navigation =
// .Files wrote the descriptions as files instead, for a host that only serves
// files. Whenever anything is not as expected the browser opens the address as
// a document.
import { countReportsAgain } from "/__saba/report.js";
import { batch, emptyBetween, layoutPlace, mount, mountBefore } from "/__saba/dom.js";
import { findOutlet } from "/__saba/attach.js";
import { askAhead, dropAhead } from "/__saba/http.js";
import { embeddedData, reveal, routeParams, servedHost, started } from "/__saba/template-entry.js";
import { unavailable } from "/__saba/page-entry.js";

// How long a move may take before the browser opens the document instead.
const MOVE_TIMEOUT_MS = 10_000;
// A pointer resting this long on a link asks for its page, and that answer
// serves a press for this long. One page is held at a time.
const REST_MS = 200;
const WARM_FOR_MS = 10_000;
// A page's own first get()s take the answers asked for ahead of it. One left
// after this is let go, so a later get() never shows an old answer.
const AHEAD_FOR_MS = 3_000;
// How long a restored scroll position is held while the page still fills.
const RESTORE_FOR_MS = 3_000;
const SCROLL_STORE = "saba.scroll";
const SCROLL_ENTRIES = 50;
// A step back to an entry has been taken by then, or there was none to take.
const RETURN_TIMEOUT_MS = 3_000;

// The pages whose entries have run, by route and language.
const entries = new Map();
// The layout on screen and the page in it, once started.
let session = null;
let pending = null;
let warmed = null;
// The open question of onLeave, and the way back to an entry (see putBack).
let question = null;
let returning = null;

const entryKey = (route, language) => language + " " + route;
const address = (url = location) => url.pathname + url.search;

// Each page's entry calls this as it runs. The document's own starts the
// layout; one a move loads only makes its page known.
export function openPage(entry) {
  entries.set(entryKey(entry.route, entry.language), entry);
  if (session) return;
  if (entry.legacy) startLegacy(entry);
  else startCompiled(entry);
}

function layoutProps(place) {
  return { get params() { return place.params(); }, data: embeddedData("script[data-saba-layout-data]") };
}

function startCompiled(entry) {
  let host, recovery, layout, page;
  try {
    ({ host, recovery } = servedHost(entry.generation, entry.route, entry.language));
    const params = routeParams(entry.route, location.pathname);
    if (!params) throw new Error("Unexpected page path.");
    const place = layoutPlace();
    place.params.set(params);
    place.outlet = findOutlet(host);
    if (!place.outlet) throw new Error("The layout has no <Page>.");
    place.building = true;
    layout = entry.attachLayout(host, layoutProps(place));
    place.building = false;
    page = entry.attachPage(place.outlet, { params, data: embeddedData("script[data-saba-data]") });
  } catch (error) {
    // The static document stays as served. It is no longer waiting for anything.
    host?.removeAttribute("aria-busy");
    layout?.();
    reveal(document.querySelector("[data-saba-recover]"));
    throw error;
  }
  started(host, recovery);
  begin(entry, host, layout, page);
}

function startLegacy(entry) {
  let layout;
  try {
    const script = document.querySelector("script[data-saba-page]");
    const params = routeParams(entry.route, location.pathname);
    if (!script || !params) throw new Error("Unexpected page path.");
    document.title = legacyTitle(entry);
    const place = layoutPlace();
    place.params.set(params);
    place.open = place.building = true;
    layout = mount(document.getElementById("app"), entry.Layout, layoutProps(place));
    place.building = false;
    if (!place.outlet) throw new Error("The layout has no <Page>.");
    begin(entry, script, layout, show(entry, { params }));
  } catch (error) {
    layout?.();
    unavailable(error);
  }
}

function legacyTitle(entry) {
  if (typeof entry.Page !== "function" || typeof entry.title !== "string") {
    throw new Error("Pages must export a default component and a title.");
  }
  return entry.title;
}

function show(entry, props) {
  const { start, end } = layoutPlace().outlet;
  return mountBefore(start.parentNode, end, entry.Page, props);
}

function begin(entry, routeHolder, layout, page) {
  session = {
    generation: entry.generation, frame: entry.frame, table: entry.table,
    routeHolder, layout, page,
    address: address(), path: location.pathname,
    // The history entry the reader is at, and the one the page on screen was
    // shown for: they differ while Back or Forward loads a page.
    key: null, shownKey: null,
    // The same two by place in the history: { position, href }.
    at: null, shown: null,
    scrolled: null,
    announcer: announcer(),
  };
  // The browser would restore a position before the page it belongs to shows.
  history.scrollRestoration = "manual";
  const visited = keyOf(history.state);
  trackPositions();
  session.key = session.shownKey = currentKey(false);
  if (visited) restoreScroll(savedScroll(visited));
  document.addEventListener("click", pressed);
  document.addEventListener("pointerover", rested);
  document.addEventListener("pointerdown", rested);
  document.addEventListener("scroll", ({ target }) => {
    if (target === document || target.contains(layoutPlace().outlet.start)) session.scrolled = scrollPositions();
  }, { capture: true, passive: true });
  addEventListener("popstate", traversed);
  addEventListener("pagehide", (event) => {
    cancel();
    saveScroll(session.shownKey, scrollPositions());
    if (event.persisted) return;
    quietly(session.page);
    quietly(session.layout);
  });
  // A page kept by the back/forward cache while it was loading another.
  addEventListener("pageshow", (event) => {
    if (event.persisted && session.path !== location.pathname) move(location.href, "traverse");
  });
}

// --- Which links open in place -------------------------------------------

// The link an event is for, when a page of the layout can open there.
function linkOf(event) {
  const link = event.composedPath().find((node) => node.localName === "a" && node.hasAttribute?.("href"));
  return link && opensInPlace(link) ? link : null;
}

// A link the browser would open in this same tab, to a page of this layout.
export function opensInPlace(link, table = session.table, frame = session.frame) {
  const target = link.getAttribute("target");
  if ((target && target.toLowerCase() !== "_self") || link.hasAttribute("download") ||
      link.hasAttribute("data-saba-reload") || link.hasAttribute("data-saba-recover") || link.isContentEditable ||
      /(^|\s)external(\s|$)/i.test(link.getAttribute("rel") ?? "")) return false;
  let url;
  try { url = new URL(link.href); } catch { return false; } // an SVG link, or no URL
  return url.origin === location.origin && !url.username && !url.password &&
    frameAt(table, url.pathname)?.includes(frame) === true;
}

const covers = (prefix, path) => prefix.endsWith("/") ? path.startsWith(prefix) : path === prefix;

// The frames of the page route that answers a path, or null where something
// else answers.
export function frameAt(table, pathname) {
  return routeAt(table, pathname)?.frames ?? null;
}

// The page route that answers a path, chosen as the server chooses it: its
// frames, the params, and in a build of files the one for each frame.
function routeAt(table, pathname) {
  let path;
  try { path = decodeURIComponent(pathname); } catch { return null; }
  if (path === "/__saba" || path.startsWith("/__saba/")) return null;
  if (table.reserved.some((prefix) => covers(prefix, path) || covers(prefix, pathname))) return null;
  for (const [route, frames, files] of table.routes) {
    const params = routeParams(route, pathname);
    if (params) return { frames, files, params };
  }
  return null;
}

// A press the browser would answer by opening the link in this tab.
export function plainPress(event) {
  return !event.defaultPrevented && event.button === 0 &&
    !event.metaKey && !event.ctrlKey && !event.shiftKey && !event.altKey;
}

function pressed(event) {
  if (!plainPress(event)) return;
  const link = linkOf(event);
  if (!link) return;
  const url = new URL(link.href);
  const here = address(url) === address();
  // The browser moves within the page shown.
  if (here && link.href.includes("#") && location.pathname === session.path) return;
  event.preventDefault();
  move(url.href, here ? "replace" : "push");
}

// --- Asking ahead ----------------------------------------------------------

let restTimer = null;
let restedOn = null;

function rested(event) {
  const link = linkOf(event);
  if (event.type === "pointerover" && link === restedOn) return;
  clearTimeout(restTimer);
  restedOn = link;
  if (!link || !session.table.warm || link.hasAttribute("data-saba-no-prefetch") || navigator.connection?.saveData) return;
  const url = new URL(link.href);
  if (address(url) === session.address || session.table.quiet.some((prefix) => covers(prefix, url.pathname))) return;
  if (event.type === "pointerdown") {
    if (plainPress(event)) warm(url);
  } else restTimer = setTimeout(warm, REST_MS, url);
}

function warm(url) {
  const href = pageHref(url);
  if (pending || (warmed?.href === href && Date.now() - warmed.at < WARM_FOR_MS)) return;
  warmed?.controller.abort();
  const controller = new AbortController();
  const answer = describe(href, controller.signal).catch(() => null);
  answer.then((description) => { if (description) preload(description); });
  warmed = { href, controller, answer, at: Date.now() };
}

// A description is of an address; the fragment is the browser's own.
const pageHref = (url) => url.origin + address(url);

// The description of a page, from the server or the build's file for it, or
// null for any other answer: a redirect, a refusal, a host's own HTML, another
// build, another layout.
async function describe(href, signal) {
  const options = { credentials: "same-origin", redirect: "manual", signal };
  const at = routeAt(session.table, new URL(href).pathname);
  const file = at?.files?.[at.frames.indexOf(session.frame)];
  if (at?.files && !file) return null;
  // A file never changes in its generation, so any cached copy is right.
  const response = await (file
    ? fetch(file, { ...options, headers: { Accept: "application/json" } })
    : fetch(href, { ...options, cache: "no-store", headers: { Accept: "application/json", "Saba-Navigate": "1" } }));
  if (!response.ok || !response.headers.get("Content-Type")?.startsWith("application/json")) {
    response.body?.cancel().catch(() => {});
    return null;
  }
  const page = await response.json();
  // A file is the same for every address of its route.
  if (file && page) Object.assign(page, { params: at.params, starts: [] });
  const files = `/__saba/build/${session.generation}/`;
  return page?.generation === session.generation && page.frame === session.frame &&
    typeof page.entry === "string" && page.entry.startsWith(files) ? page : null;
}

const preloaded = new Set();
function preload({ entry, preload }) {
  for (const href of [entry, ...preload]) {
    if (preloaded.has(href)) continue;
    preloaded.add(href);
    const link = document.createElement("link");
    link.rel = "modulepreload";
    link.href = href;
    document.head.append(link);
  }
}

// Runs a page's entry, which calls openPage. A script element, so the page's
// Content-Security-Policy applies as it does to the document's own entry.
function run(src) {
  return new Promise((resolve, reject) => {
    const script = document.createElement("script");
    script.type = "module";
    script.src = src;
    script.onload = () => { script.remove(); resolve(); };
    script.onerror = () => { script.remove(); reject(new Error(`Could not load ${src}`)); };
    document.head.append(script);
  });
}

// --- Moving ------------------------------------------------------------------

function cancel() {
  if (!pending) return;
  const stopped = pending;
  pending = null;
  clearTimeout(stopped.timer);
  stopped.controller.abort();
  layoutPlace().navigating.set(false);
}

// The browser opens the address as a document, whatever its answer is. An
// address the history already holds is loaded again where it is.
function openDocument(attempt) {
  if (pending !== attempt) return;
  cancel();
  if (attempt.entered) location.reload();
  else location.assign(attempt.href);
}

// how: "push" for a new history entry, "replace" for the address already
// shown, "traverse" when Back or Forward has already changed it.
async function move(href, how) {
  if (question || returning || (pending?.href === href && pending.how === how)) return;
  cancel();
  if (layoutPlace().leaving.size && !await mayLeave()) return;
  const controller = new AbortController();
  const attempt = pending = { href, how, controller, entered: how === "traverse", timer: null };
  attempt.timer = setTimeout(openDocument, MOVE_TIMEOUT_MS, attempt);
  try {
    layoutPlace().navigating.set(true);
    const page = await describeOnce(pageHref(new URL(href)), controller.signal);
    if (pending !== attempt) return;
    if (!page) return openDocument(attempt);
    dropAhead();
    for (const url of page.starts) askAhead(url);
    const key = entryKey(page.route, page.language);
    if (!entries.has(key)) {
      preload(page);
      await run(page.entry);
      if (pending !== attempt) return;
    }
    const entry = entries.get(key);
    if (!entry) return openDocument(attempt); // it threw as it ran
    transition(() => { if (pending === attempt) swap(attempt, page, entry); });
  } catch {
    openDocument(attempt);
  }
}

function describeOnce(href, signal) {
  const ready = warmed;
  warmed = null;
  if (ready?.href !== href || Date.now() - ready.at >= WARM_FOR_MS) {
    ready?.controller.abort();
    return describe(href, signal);
  }
  signal.addEventListener("abort", () => ready.controller.abort(), { once: true });
  return ready.answer;
}

function transition(change) {
  if (!session.table.transitions || !document.startViewTransition || document.visibilityState === "hidden" ||
      matchMedia("(prefers-reduced-motion: reduce)").matches) return change();
  const fade = document.startViewTransition(change);
  // Skipped by a newer one, or by the browser: the change itself still ran.
  fade.ready.catch(() => {});
  fade.finished.catch(() => {});
}

function quietly(dispose) {
  try { dispose?.(); } catch (error) { reportError(error); }
}

// The page before leaves, the address changes, then the new page is built, so
// a page reads its own address as it starts.
function swap(attempt, page, entry) {
  clearTimeout(attempt.timer);
  const place = layoutPlace();
  const { start, end } = place.outlet;
  if (attempt.how !== "traverse") saveScroll(currentKey(), scrollPositions());
  quietly(session.page);
  session.page = null;
  quietly(() => emptyBetween(start, end));
  try {
    if (attempt.how === "push") {
      history.pushState({ saba: { key: newKey() } }, "", attempt.href);
      attempt.entered = true;
    }
    session.address = address();
    session.path = location.pathname;
    session.key = session.shownKey = currentKey();
    session.shown = session.at;
    session.routeHolder.dataset.route = page.route;
    countReportsAgain();
    const params = Object.freeze(Object.assign(Object.create(null), page.params));
    document.title = entry.legacy ? legacyTitle(entry) : page.title;
    batch(() => {
      place.path.set(location.pathname);
      place.params.set(params);
    });
    session.page = show(entry, { params, data: freeze(page.data) });
  } catch (error) {
    // Reported like any uncaught error; the document then has its own try.
    reportError(error);
    attempt.entered = true;
    openDocument(attempt);
    return;
  }
  pending = null;
  setTimeout(() => { if (!pending) dropAhead(); }, AHEAD_FOR_MS);
  const recovery = document.querySelector("[data-saba-recover]");
  if (recovery) recovery.hidden = true;
  const target = attempt.how === "traverse" ? null : fragmentTarget(attempt.href);
  focusPage(target);
  if (attempt.how === "traverse") restoreScroll(savedScroll(session.key) ?? []);
  else if (target) target.scrollIntoView();
  else restoreScroll([]);
  session.announcer.textContent = document.title;
  place.navigating.set(false);
}

function freeze(value) {
  if (value && typeof value === "object") Object.freeze(value), Object.values(value).forEach(freeze);
  return value ?? undefined;
}

// --- Leaving -----------------------------------------------------------------

// Asks what the page registered with onLeave, in order, until one refuses. The
// page before stays as it is, and no limit runs, while an answer is awaited.
// Anything but an answer keeps the reader here, so a fault loses no draft.
async function mayLeave() {
  question = { at: session.at };
  let leave = true;
  try {
    for (const { callback } of layoutPlace().leaving) {
      leave = await callback();
      if (typeof leave !== "boolean") throw new TypeError("An onLeave callback answers true or false.");
      if (!leave) break;
    }
  } catch (error) {
    leave = false;
    reportError(error);
  }
  // Back or Forward has already moved the history: a refusal undoes that. An
  // allowed move goes on from its own entry, should a dropped one have left it.
  await putBack(leave ? question.at : session.shown);
  question = null;
  return leave;
}

// Returns the history to an entry it was at. The popstate events of the way
// back are not the reader's moves: traversed() passes them to stepBack().
function putBack(to) {
  if (returning) returning.to = to;
  else {
    if (sameEntry(session.at, to)) return;
    returning = { to, by: 0, timer: null };
    returning.done = new Promise((resolve) => { returning.resolve = resolve; });
    stepBack();
  }
  return returning?.done;
}

function stepBack() {
  const { to, timer } = returning;
  clearTimeout(timer);
  if (sameEntry(session.at, to)) return arrived();
  if (to.position === null || session.at.position === null) return placeAgain();
  returning.by = to.position - session.at.position;
  returning.timer = setTimeout(placeAgain, RETURN_TIMEOUT_MS);
  history.go(returning.by);
}

// The entry cannot be found: a page wrote over what marks its place. Its
// address is entered again, which only costs the entries ahead of it.
function placeAgain() {
  const { to } = returning;
  history.pushState({ saba: { key: newKey() } }, "", to.href);
  if (to === session.shown) session.shown = session.at;
  if (to === question?.at) question.at = session.at;
  arrived();
}

function arrived() {
  const { resolve, timer } = returning;
  clearTimeout(timer);
  returning = null;
  session.key = currentKey();
  if (session.at === session.shown) session.shownKey = session.key;
  resolve();
}

// --- History -----------------------------------------------------------------

const newKey = () => Date.now().toString(36) + Math.random().toString(36).slice(2, 8);
const keyOf = (state) => state?.saba?.key ?? null;

// Every entry holds its place among those of this document, so a refused Back
// or Forward knows the way back. The page's own pushState and replaceState are
// followed for it, as routers do: the entry they write keeps the page's state,
// with the place beside it. A state that is no plain object is left as it is.
function trackPositions() {
  session.at = session.shown = { position: positionOf(history.state) ?? 0, href: location.href };
  for (const [name, step] of [["pushState", 1], ["replaceState", 0]]) {
    const write = history[name];
    history[name] = function (state, ...rest) {
      const { at, shown } = session;
      const position = at.position === null ? null : at.position + step;
      write.call(this, plain(state) ? { ...state, saba: { ...state?.saba, position } } : state, ...rest);
      session.at = { position, href: location.href };
      // A dialog may push an entry while it asks about a Back: that move's own
      // entry is still the one below it.
      if (question?.at === at && (!step || at === shown)) question.at = session.at;
      if (at === shown) session.shown = session.at;
      // Entered over the shown page's entry, or below it, which ends it.
      else if (step && position <= shown.position) shown.position = null;
    };
  }
  if (positionOf(history.state) === null) history.replaceState(history.state, "");
}

const plain = (state) => state == null || Object.prototype.toString.call(state) === "[object Object]";
const positionOf = (state) => state?.saba?.position ?? null;
const sameEntry = (a, b) => a === b || (a.position !== null && a.position === b.position);

// Notes the entry a popstate shows. One without any state is a fragment the
// browser just opened: a new entry, or the same one for the same address.
function standAt(state) {
  const { at: from, shown } = session;
  const opened = state === null && from.position !== null;
  const position = opened ? from.position + (location.href === from.href ? 0 : 1) : positionOf(state);
  const at = session.at = { position, href: location.href };
  if (sameEntry(at, shown)) session.shown = at;
  if (question && sameEntry(at, question.at)) question.at = at;
  return { position, by: position - from.position };
}

// The key of the history entry the reader is at, given to it on first use. An
// application's own state on the entry stays. One without a key was made by
// the page shown (its own pushState, or a fragment): within says so.
function currentKey(within = true) {
  const state = history.state;
  const key = keyOf(state) ?? newKey();
  if (!keyOf(state) && plain(state)) {
    history.replaceState({ ...state, saba: { key, within } }, "");
  }
  return key;
}

function traversed(event) {
  const { position, by } = standAt(event.state);
  if (returning) {
    // Another Back may come first; the step back then lands beside its entry.
    if (position === null || by === returning.by) stepBack();
    return;
  }
  const known = keyOf(event.state);
  const own = known && !event.state.saba.within;
  // An entry the page made itself, at its own path, is the page's to answer.
  const within = address() === session.address || (!own && location.pathname === session.path);
  // The open question stands, where it was asked, and this move is dropped.
  if (question && !(within && question.at === session.shown)) {
    putBack(question.at);
    return;
  }
  // The browser may already have scrolled to a fragment it just opened, which
  // is an entry with no key yet: the last position seen is the one left.
  if (session.shownKey === session.key) {
    saveScroll(session.key, known ? scrollPositions() : session.scrolled ?? scrollPositions());
  }
  session.key = currentKey();
  if (within) {
    cancel();
    session.shownKey = session.key;
    if (question) question.at = session.at;
    session.shown = session.at;
    if (known) restoreScroll(savedScroll(known));
    return;
  }
  move(location.href, "traverse");
}

// --- Scroll --------------------------------------------------------------------

// What scrolls the page: the document, and any element of the layout around
// the outlet that scrolls on its own.
function scrollers() {
  const found = [document.scrollingElement ?? document.documentElement];
  for (let node = layoutPlace().outlet.start.parentElement; node; node = node.parentElement) {
    if (node === found[0] || node === document.body || node === document.documentElement) continue;
    if (/auto|scroll/.test(getComputedStyle(node).overflow)) found.push(node);
  }
  return found;
}

const scrollPositions = () => scrollers().map((node) => [Math.round(node.scrollLeft), Math.round(node.scrollTop)]);

// Kept for the tab, so a reload in the middle of the history restores too.
function scrollStore() {
  try { return JSON.parse(sessionStorage.getItem(SCROLL_STORE)) ?? {}; } catch { return {}; }
}

function savedScroll(key) {
  return scrollStore()[key];
}

function saveScroll(key, positions) {
  if (!key) return;
  const store = scrollStore();
  delete store[key]; // so it is the newest again
  store[key] = positions;
  for (const old of Object.keys(store).slice(0, -SCROLL_ENTRIES)) delete store[old];
  try { sessionStorage.setItem(SCROLL_STORE, JSON.stringify(store)); } catch { /* storage is full or refused */ }
}

let stopRestoring = null;

// Scrolls to positions, or to the top for none given ([]). A page that still
// waits for its data is too short at first, and data that arrives above the
// position moves it, so a saved one is applied again as the page's size
// changes, for a while or until the reader takes over.
function restoreScroll(positions) {
  stopRestoring?.();
  if (!positions) return;
  const nodes = scrollers();
  const apply = () => {
    for (const [index, node] of nodes.entries()) {
      const [left, top] = positions[index] ?? [0, 0];
      node.scrollTo({ left, top, behavior: "instant" });
    }
  };
  apply();
  if (!positions.length) return;
  const observer = new ResizeObserver(apply);
  const taken = ["wheel", "touchmove", "keydown", "pointerdown"];
  const stop = stopRestoring = () => {
    stopRestoring = null;
    observer.disconnect();
    clearTimeout(timer);
    for (const type of taken) removeEventListener(type, stop, true);
  };
  const timer = setTimeout(stop, RESTORE_FOR_MS);
  for (const type of taken) addEventListener(type, stop, true);
  for (const node of pageElements()) observer.observe(node);
}

// --- Focus and announcement ----------------------------------------------------

function pageElements() {
  const { start, end } = layoutPlace().outlet;
  const found = [];
  for (let node = start.nextSibling; node && node !== end; node = node.nextSibling) {
    if (node.nodeType === Node.ELEMENT_NODE) found.push(node);
  }
  return found;
}

function fragmentTarget(href) {
  const fragment = new URL(href).hash.slice(1);
  if (!fragment) return null;
  let id = fragment;
  try { id = decodeURIComponent(fragment); } catch { /* the raw text may still name one */ }
  return document.getElementById(id) ?? document.getElementById(fragment);
}

// Focus goes where reading starts: the fragment's element, what the page marks
// autofocus, its first heading, or its first element.
function focusPage(target) {
  const elements = pageElements();
  const first = (selector) => {
    for (const node of elements) {
      const found = node.matches(selector) ? node : node.querySelector(selector);
      if (found) return found;
    }
    return null;
  };
  for (const node of [target, first("[autofocus]"), first("h1, h2, h3, h4, h5, h6, [role=heading]"), elements[0]]) {
    if (!node) continue;
    node.focus({ preventScroll: true });
    if (document.activeElement === node) return;
    if (node.hasAttribute("tabindex")) continue;
    // Focusable only while it holds the focus, so a press on it later is plain.
    node.setAttribute("tabindex", "-1");
    node.focus({ preventScroll: true });
    if (document.activeElement === node) {
      node.addEventListener("blur", () => node.removeAttribute("tabindex"), { once: true });
      return;
    }
    node.removeAttribute("tabindex");
  }
}

// Tells assistive technology the new page's title, as a document's load does.
// Styled through the DOM, which style-src 'self' allows.
function announcer() {
  const region = document.createElement("div");
  region.setAttribute("aria-live", "polite");
  region.setAttribute("aria-atomic", "true");
  region.setAttribute("data-saba-announcer", "");
  Object.assign(region.style, {
    position: "absolute", width: "1px", height: "1px", overflow: "hidden", clipPath: "inset(50%)", whiteSpace: "nowrap",
  });
  document.body.append(region);
  return region;
}
