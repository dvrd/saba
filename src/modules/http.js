// JSON over HTTP, with every outcome returned as a value.
//
//   const result = await http.get("/api/users/42", {signal, timeoutMs: 20_000});
//   switch (result.status) {
//     case "ok":         result.data; break
//     case "rejected":   result.httpStatus; result.code; break   // the server answered 4xx or 5xx
//     case "offline":    break                                    // no connection
//     case "timeout":    break                                    // no answer within timeoutMs
//     case "cancelled":  result.reason; break                     // the caller's signal aborted
//     case "unreadable": result.httpStatus; break                 // the body was not valid JSON
//   }
//
// Nothing here throws for those outcomes. A sentence for the user comes from
// messageFor(result), and only when the caller asks for one.

// Every result this module returns, so a consumer such as the data cache can
// tell a result from data that happens to have a "status" field.
const results = new WeakSet();
function result(fields) {
  const value = Object.freeze(fields);
  results.add(value);
  return value;
}
export function isResult(value) {
  return results.has(value);
}

// Used when a call gives no timeoutMs. Pass Infinity to wait without a limit.
export const DEFAULT_TIMEOUT_MS = 20_000;

// Requests sent ahead of the code that reads them, by URL: a page's starts,
// asked for while its module still loads. The first plain get() of the URL
// takes the answer instead of asking again.
const ahead = new Map();

export function askAhead(url) {
  const controller = new AbortController();
  const response = fetch(url, { ...requestInit("GET"), signal: controller.signal });
  response.catch(() => {}); // the get() that takes it sees the failure
  ahead.set(new URL(url, location.href).href, { controller, response });
}

// Lets go of every answer nothing took, so a later get() asks for a new one.
export function dropAhead() {
  for (const { controller } of ahead.values()) controller.abort();
  ahead.clear();
}

function takeAhead(url, signal) {
  if (!ahead.size) return null;
  const key = new URL(url, location.href).href;
  const sent = ahead.get(key);
  if (!sent) return null;
  ahead.delete(key);
  signal.addEventListener("abort", () => sent.controller.abort(), { once: true });
  return sent.response;
}

function requestInit(method, headers = {}) {
  return { method, credentials: "same-origin", cache: "no-store", headers: { ...headers, Accept: "application/json" } };
}

export function get(url, options = {}) {
  return send("GET", url, undefined, options);
}

// body is sent as JSON, except URLSearchParams, which is sent as a form.
// The request carries same-origin credentials and bypasses the HTTP cache.
export async function send(method, url, body, { signal, timeoutMs = DEFAULT_TIMEOUT_MS, headers: extra } = {}) {
  if (signal?.aborted) return result({ status: "cancelled", reason: signal.reason });
  const controller = new AbortController();
  let timedOut = false;
  const cancel = () => controller.abort(signal.reason);
  signal?.addEventListener("abort", cancel, { once: true });
  const timer = Number.isFinite(timeoutMs)
    ? setTimeout(() => { timedOut = true; controller.abort(); }, timeoutMs)
    : null;
  const init = requestInit(method, extra);
  if (body !== undefined) {
    init.headers["Content-Type"] = body instanceof URLSearchParams
      ? "application/x-www-form-urlencoded"
      : "application/json";
  }
  try {
    const taken = method === "GET" && !extra ? takeAhead(url, controller.signal) : null;
    const response = await (taken ?? fetch(url, {
      ...init,
      body: body === undefined || body instanceof URLSearchParams ? body : JSON.stringify(body),
      signal: controller.signal,
    }));
    const json = response.headers.get("Content-Type")?.includes("application/json");
    let data = null;
    if (json) {
      try {
        data = await response.json();
      } catch (error) {
        if (controller.signal.aborted) throw error;
        return result({ status: "unreadable", httpStatus: response.status });
      }
    }
    if (signal?.aborted) return result({ status: "cancelled", reason: signal.reason });
    if (!response.ok) {
      const rejected = { status: "rejected", httpStatus: response.status, code: data?.error, data };
      // An action's refusal also names a message and the fields it refused.
      if (typeof data?.message === "string") rejected.message = data.message;
      if (data?.fields && typeof data.fields === "object") rejected.fields = data.fields;
      return result(rejected);
    }
    return result({ status: "ok", httpStatus: response.status, data });
  } catch (error) {
    if (signal?.aborted) return result({ status: "cancelled", reason: signal.reason });
    if (timedOut) return result({ status: "timeout", timeoutMs });
    if (error instanceof TypeError) return result({ status: "offline" });
    throw error;
  } finally {
    if (timer !== null) clearTimeout(timer);
    signal?.removeEventListener("abort", cancel);
  }
}

// A server action by name, as "saba/actions" exports it. Calling it sends the
// input as JSON to /__saba/actions/<name> and returns the results send()
// returns: ok with the action's output, or rejected with its code, message and
// fields ({name: message} for each input field it refused).
//
// Given as a form's action (<form action={renameNote}>), the form posts to the
// action without script, and with script the runtime calls submit() instead.
export function action(name) {
  const url = "/__saba/actions/" + name;
  const call = (input = {}, options = {}) =>
    send("POST", url, input, { ...options, headers: { ...options.headers, "Saba-Action": "1" } });
  Object.defineProperties(call, {
    url: { value: url },
    actionName: { value: name },
    submit: { value: (form, submitter) => submitForm(call, form, submitter) },
  });
  return Object.freeze(call);
}

// Sends the form's fields as the browser would, then writes the outcome into
// it as the server does for a form sent without script: each <FieldError
// name> shows its field's message and the field is marked aria-invalid; the
// form's own <FieldError> shows the rest. A form that succeeded is reset. The
// form then gets a "result" event whose detail is the result. One submission
// runs at a time: the form is aria-busy until it is answered.
async function submitForm(call, form, submitter) {
  if (form.getAttribute("aria-busy") === "true") return;
  const body = new URLSearchParams();
  for (const [key, value] of new FormData(form, submitter)) {
    if (typeof value === "string") body.append(key, value);
  }
  form.setAttribute("aria-busy", "true");
  let result;
  try {
    result = await call(body);
  } finally {
    form.removeAttribute("aria-busy");
  }
  showResult(form, result);
  if (result.status === "ok") form.reset();
  form.dispatchEvent(new CustomEvent("result", { detail: result }));
}

function showResult(form, result) {
  const slots = new Map();
  for (const slot of form.querySelectorAll("[data-saba-error]")) {
    if (slot.closest("form") !== form) continue;
    slot.textContent = "";
    slots.set(slot.getAttribute("data-saba-error"), slot);
  }
  for (const element of form.elements) {
    if (element.hasAttribute("aria-invalid")) element.removeAttribute("aria-invalid");
  }
  if (result.status === "ok" || result.status === "cancelled") return;
  const fields = (result.status === "rejected" && result.fields) || {};
  const rest = [];
  let first = null;
  for (const [name, message] of Object.entries(fields)) {
    const slot = name !== "" && slots.get(name);
    if (slot) slot.textContent = message;
    else rest.push(message);
    const element = form.elements.namedItem(name);
    for (const field of element instanceof RadioNodeList ? element : element ? [element] : []) {
      field.setAttribute("aria-invalid", "true");
      first ??= field;
    }
  }
  const general = Object.keys(fields).length ? result.message ?? "" : messageFor(result);
  const own = [general, ...rest].filter(Boolean).join(" ");
  if (slots.has("")) slots.get("").textContent = own;
  first?.focus();
}

// A sentence for the user. messages maps a server error code (the JSON body's
// "error" field) to the caller's own wording; without one, the server's own
// message is used when it sent one. A cancelled request has none.
export function messageFor(result, messages = {}) {
  switch (result?.status) {
    case "ok":
    case "cancelled":
      return "";
    case "rejected":
      if (result.code !== undefined && messages[result.code]) return messages[result.code];
      if (typeof result.message === "string" && result.message) return result.message;
      return result.httpStatus === 429
        ? "Too many attempts. Wait a minute, then try again."
        : "We couldn’t complete that right now. Please try again.";
    case "offline":
      return "We couldn’t connect. Check your connection and try again.";
    case "timeout":
      return "That took too long. Please try again.";
    case "unreadable":
      return "We couldn’t read the server’s response. Please try again.";
    default:
      return result?.message || "Something went wrong. Please try again.";
  }
}
