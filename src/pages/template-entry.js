import "/__saba/report.js";

// A literal import may outlive the deployment's asset retention period.
export function unavailable(error) {
  reveal(document.querySelector("[data-saba-recover]"));
  throw error;
}

// The served style keeps the link invisible for a while; a failure shows it now.
export function reveal(recovery) {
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

// The JSON the document embeds for a script, frozen, or undefined.
export function embeddedData(selector) {
  const embedded = document.querySelector(selector);
  return embedded ? deepFreeze(JSON.parse(embedded.textContent)) : undefined;
}

export function startPage(generation, route, locale, attach) {
  try {
    start(generation, route, locale, attach);
  } catch (error) {
    reveal(document.querySelector("[data-saba-recover]"));
    throw error;
  }
}

// The host the document was served with, checked to be this entry's.
export function servedHost(generation, route, locale) {
  const host = document.querySelector("[data-saba-host]");
  const recovery = document.querySelector("[data-saba-recover]");
  if (!host || host.dataset.generation !== generation || host.dataset.route !== route ||
      document.documentElement.lang !== locale || !recovery) throw new Error("Incompatible page document.");
  return {host, recovery};
}

// The captures of a path the route matches, or null for any other path.
export function routeParams(route, pathname) {
  const path = pathname.slice(1);
  const parts = path === "" ? [] : path.split("/").map(decodeURIComponent);
  const pattern = route === "/" ? [] : route.slice(1).split("/");
  // A last *name takes the rest of the path, one or more segments; *name? may
  // take none. The value keeps its slashes, as on the server.
  const rest = pattern.at(-1)?.startsWith("*") ? pattern.pop() : null;
  if (rest ? parts.length < pattern.length : parts.length !== pattern.length) return null;
  const params = Object.create(null);
  for (const [index, name] of pattern.entries()) {
    const value = parts[index];
    if (name.startsWith(":") && value && !value.includes("/") && !value.includes("\\")) params[name.slice(1)] = value;
    else if (value !== name) return null;
  }
  if (rest) {
    const optional = rest.endsWith("?");
    const values = parts.slice(pattern.length);
    if ((!values.length && !optional) || values.some(value => !value || value.includes("/") || value.includes("\\"))) return null;
    params[rest.slice(1, optional ? -1 : undefined)] = values.join("/");
  }
  return Object.freeze(params);
}

function start(generation, route, locale, attach) {
  const {host, recovery} = servedHost(generation, route, locale);
  const params = routeParams(route, location.pathname);
  if (!params) throw new Error("Unexpected page path.");
  let dispose;
  try {
    dispose = attach(host, {params, data: embeddedData("script[data-saba-data]")});
  } catch (error) {
    // The static document stays as served. It is no longer waiting for anything.
    // reveal runs in startPage.
    host.removeAttribute("aria-busy");
    throw error;
  }
  started(host, recovery);
  addEventListener("pagehide", event => { if (!event.persisted) dispose(); });
}

export function started(host, recovery) {
  host.inert = false;
  host.removeAttribute("aria-busy");
  host.removeAttribute("data-saba-pending");
  recovery.hidden = true;
}
