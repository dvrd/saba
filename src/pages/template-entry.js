// Uncaught errors and unhandled rejections go to the server, which reads each
// stack back to the sources through the generation's maps. This module is
// evaluated before the application's, so errors thrown while those load are
// reported too. A page reports when its host carries data-saba-report.
const REPORTS_PER_PAGE = 8;
const reported = new Set();

function sendReport(kind, error) {
  const host = document.querySelector("[data-saba-host]");
  if (!host?.hasAttribute("data-saba-report") || reported.size >= REPORTS_PER_PAGE) return;
  const message = String(error?.message ?? error ?? "").slice(0, 2000);
  const stack = typeof error?.stack === "string" ? error.stack.slice(0, 8000) : "";
  const key = message + "\n" + stack;
  if (reported.has(key)) return;
  reported.add(key);
  const body = JSON.stringify({
    generation: host.dataset.generation, route: host.dataset.route, page: location.pathname, kind, message, stack,
  });
  try {
    if (!navigator.sendBeacon?.("/__saba/errors", body)) {
      fetch("/__saba/errors", { method: "POST", body, keepalive: true }).catch(() => {});
    }
  } catch {
    // Reporting never adds an error of its own.
  }
}

addEventListener("error", event => sendReport("error", event.error ?? event.message));
addEventListener("unhandledrejection", event => sendReport("rejection", event.reason));

// A literal import may outlive the deployment's asset retention period.
export function unavailable(error) {
  reveal(document.querySelector("[data-saba-recover]"));
  throw error;
}

// The served style keeps the link invisible for a while; a failure shows it now.
function reveal(recovery) {
  if (!recovery) return;
  recovery.hidden = false;
  recovery.style.animation = "none";
}

function deepFreeze(value) {
  if (value && typeof value === "object") {
    for (const item of Object.values(value)) deepFreeze(item);
    Object.freeze(value);
  }
  return value;
}

export function startPage(generation, route, locale, attach) {
  try {
    start(generation, route, locale, attach);
  } catch (error) {
    reveal(document.querySelector("[data-saba-recover]"));
    throw error;
  }
}

function start(generation, route, locale, attach) {
  const host = document.querySelector("[data-saba-host]");
  const recovery = document.querySelector("[data-saba-recover]");
  if (!host || host.dataset.generation !== generation || host.dataset.route !== route ||
      document.documentElement.lang !== locale || !recovery) throw new Error("Incompatible page document.");
  const path = location.pathname.slice(1);
  const parts = path === "" ? [] : path.split("/").map(decodeURIComponent);
  const pattern = route === "/" ? [] : route.slice(1).split("/");
  // A last *name takes the rest of the path, one or more segments; *name? may
  // take none. The value keeps its slashes, as on the server.
  const rest = pattern.at(-1)?.startsWith("*") ? pattern.pop() : null;
  if (rest ? parts.length < pattern.length : parts.length !== pattern.length) throw new Error("Unexpected page path.");
  const params = Object.create(null);
  for (const [index, name] of pattern.entries()) {
    const value = parts[index];
    if (name.startsWith(":") && value && !value.includes("/") && !value.includes("\\")) params[name.slice(1)] = value;
    else if (value !== name) throw new Error("Unexpected page segment.");
  }
  if (rest) {
    const optional = rest.endsWith("?");
    const values = parts.slice(pattern.length);
    if ((!values.length && !optional) || values.some(value => !value || value.includes("/") || value.includes("\\"))) {
      throw new Error("Unexpected page path.");
    }
    params[rest.slice(1, optional ? -1 : undefined)] = values.join("/");
  }
  let dispose;
  try {
    const embedded = document.querySelector("script[data-saba-data]");
    const data = embedded ? deepFreeze(JSON.parse(embedded.textContent)) : undefined;
    dispose = attach(host, {params: Object.freeze(params), data});
  } catch (error) {
    // The static document stays as served. It is no longer waiting for anything.
    // reveal runs in startPage.
    host.removeAttribute("aria-busy");
    throw error;
  }
  host.inert = false;
  host.removeAttribute("aria-busy");
  host.removeAttribute("data-saba-pending");
  recovery.hidden = true;
  addEventListener("pagehide", event => { if (!event.persisted) dispose(); });
}
