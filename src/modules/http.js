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
  const headers = { ...extra, Accept: "application/json" };
  if (body !== undefined) {
    headers["Content-Type"] = body instanceof URLSearchParams
      ? "application/x-www-form-urlencoded"
      : "application/json";
  }
  try {
    const response = await fetch(url, {
      method,
      credentials: "same-origin",
      cache: "no-store",
      headers,
      body: body === undefined || body instanceof URLSearchParams ? body : JSON.stringify(body),
      signal: controller.signal,
    });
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
// fields ({name: message} for each input field it refused). The function also
// carries url and actionName, which <Form> reads.
export function action(name) {
  const url = "/__saba/actions/" + name;
  const call = (input = {}, options = {}) =>
    send("POST", url, input, { ...options, headers: { ...options.headers, "Saba-Action": "1" } });
  Object.defineProperties(call, { url: { value: url }, actionName: { value: name } });
  return Object.freeze(call);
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
