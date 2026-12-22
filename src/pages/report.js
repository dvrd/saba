// Uncaught errors and unhandled rejections go to the server, which reads each
// stack back to the sources through the generation's maps. Each page's entry
// imports this module before the application's, so errors thrown while those
// load are reported too. A page reports when an element carries
// data-saba-report, with its generation and route. A page is what the reader
// opened: a page a layout opens in place starts a new count, as a document does.
const REPORTS_PER_PAGE = 8;
const reported = new Set();

function sendReport(kind, error) {
  const host = document.querySelector("[data-saba-report]");
  if (!host || reported.size >= REPORTS_PER_PAGE) return;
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

export function countReportsAgain() {
  reported.clear();
}

addEventListener("error", event => sendReport("error", event.error ?? event.message));
addEventListener("unhandledrejection", event => sendReport("rejection", event.reason));
