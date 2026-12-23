// A layout's build served as files alone (tests/browser/static_test.odin):
// the documents and build files in a directory, a server that knows nothing
// of Saba, and moves between the pages as a reader makes them.
import { createHash } from "node:crypto";
import { cpSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { extname, join, normalize } from "node:path";
import { checkParams, createChecks } from "./layouts.mjs";
import { checkLeave } from "./leave.mjs";

const TYPES = {
  ".html": "text/html; charset=utf-8", ".css": "text/css", ".mjs": "text/javascript", ".js": "text/javascript",
  ".json": "application/json", ".txt": "text/plain",
};

const listen = (server) => new Promise((resolve) => server.listen(0, "127.0.0.1", () => resolve(server.address().port)));
const isFile = (path) => { try { return statSync(path).isFile(); } catch { return false; } };

// A file by its path, or by its path with .html, typed by its extension.
// answer(path) may take a request first: a host's sign-in or fallback page.
async function serveFiles(root, answer = () => null) {
  const asked = [];
  const server = createServer((request, response) => {
    const path = decodeURIComponent(new URL(request.url, "http://host").pathname);
    asked.push({ path, navigate: request.headers["saba-navigate"] });
    const send = (status, type, body, headers = {}) => {
      response.writeHead(status, { ...(type && { "Content-Type": type }), ...headers });
      response.end(body);
    };
    const own = answer(path);
    if (own) return send(own.status, own.type, own.body, own.headers);
    const named = join(root, normalize(path));
    const file = [named, named + ".html", join(named, "index.html")].find(isFile);
    if (!file) return send(404, "text/html; charset=utf-8", "<!doctype html><title>Not found</title>");
    send(200, TYPES[extname(file)] ?? "application/octet-stream", readFileSync(file));
  });
  const port = await listen(server);
  return {
    origin: `http://127.0.0.1:${port}`, asked,
    close() { server.closeAllConnections(); server.close(); },
  };
}

// The least WebSocket endpoint: it accepts, sends a count every 50 ms, and
// remembers how many sockets opened and closed.
async function serveSocket() {
  const seen = { opened: 0, closed: 0 };
  const sockets = new Set();
  const server = createServer((_, response) => { response.writeHead(426); response.end(); });
  server.on("upgrade", (request, socket) => {
    const accept = createHash("sha1").update(request.headers["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest("base64");
    socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
    seen.opened++;
    sockets.add(socket);
    let count = 0;
    const timer = setInterval(() => {
      const text = Buffer.from(String(++count));
      socket.write(Buffer.concat([Buffer.from([0x81, text.length]), text]));
    }, 50);
    // A close frame, or the end of the connection.
    const gone = () => { if (sockets.delete(socket)) { seen.closed++; clearInterval(timer); socket.destroy(); } };
    socket.on("data", (bytes) => { if ((bytes[0] & 15) === 8) gone(); });
    socket.on("close", gone);
    socket.on("error", gone);
  });
  const port = await listen(server);
  return {
    address: `ws://127.0.0.1:${port}/`, seen,
    close() { for (const socket of sockets) socket.destroy(); server.close(); },
  };
}

// Every description file below a directory.
function descriptions(root) {
  return readdirSync(join(root, "__saba/build"), { recursive: true }).filter((name) => /(entry|legacy)-[\d-]+\.json$/.test(name));
}

export async function checkStatic(browser, root, timeout) {
  const bare = mkdtempSync(join(tmpdir(), "saba-static-"));
  const open = [];
  const kept = async (server) => { open.push(server); return server; };
  try {
    const host = await kept(await serveFiles(root));
    const socket = await kept(await serveSocket());
    // The same export after its description files are deleted.
    cpSync(root, bare, { recursive: true });
    const files = descriptions(bare);
    for (const name of files) rmSync(join(bare, "__saba/build", name));
    const without = await kept(await serveFiles(bare));
    const isDescription = (path) => path.startsWith("/__saba/build/") && path.endsWith(".json");
    const fallback = await kept(await serveFiles(bare, (path) => isDescription(path) &&
      { status: 200, type: TYPES[".html"], body: readFileSync(join(bare, "index.html")) }));
    const signedOut = await kept(await serveFiles(root, (path) => isDescription(path) &&
      { status: 302, headers: { Location: "/plain" } }));

    const checks = createChecks(browser, host.origin, timeout);
    const { scenario, check, sameDocument, text, path } = checks;
    check("the export has description files", files.length > 0);

    scenario("moves on a static host", {}, async (page) => {
      const documents = [];
      page.on("request", (request) => { if (request.isNavigationRequest()) documents.push(request.url()); });
      await page.addInitScript((address) => { globalThis.liveAddress = address; }, socket.address);
      await checks.open(page, "/");
      await page.waitForFunction(() => Number(document.querySelector("#live").textContent) > 0);
      await page.click("#count");
      const live = Number(await text(page, "#live"));
      await page.evaluate(() => { globalThis.nav = document.querySelector("nav"); });
      await page.click("#to-seven");
      await page.waitForSelector("#item");
      check("a press keeps the layout's node", await page.evaluate(() => nav === document.querySelector("nav")));
      check("and its state", await text(page, "#count"), "1");
      check("the title, address and content", [await page.title(), path(page), await text(page, "h1"), await text(page, "#data")],
        ["Item", "/items/7", "Item 7", "box"]);
      check("the layout's params", await text(page, "#param"), "7");
      await page.goBack();
      await page.waitForSelector("#home");
      check("Back", [path(page), await page.title(), await sameDocument(page)], ["/", "Home", true]);
      await page.goForward();
      await page.waitForSelector("#item");
      check("Forward", [path(page), await page.title(), await sameDocument(page)], ["/items/7", "Item", true]);
      await page.waitForFunction((before) => Number(document.querySelector("#live").textContent) > before, live);
      check("the layout's socket opened once and is open", [socket.seen.opened, socket.seen.closed], [1, 0]);
      check("one document was asked for", documents.length, 1);
      await page.reload();
      await page.waitForSelector("#item");
      check("a reload", [path(page), await page.title(), await sameDocument(page)], ["/items/7", "Item", false]);
      await page.click("#to-form");
      await page.waitForSelector("#form");
      check("a move after a reload", [path(page), await page.title(), documents.length], ["/form", "Form", 2]);
    });

    checkParams(checks);
    checkLeave(checks);

    for (const [what, server] of [["deleted files", without], ["a fallback page", fallback], ["an expired sign-in", signedOut]]) {
      scenario(what, {}, async (page) => {
        await page.goto(server.origin + "/");
        await page.waitForSelector("[data-saba-host]:not([data-saba-pending])", { state: "attached" });
        await page.evaluate(() => { globalThis.moved = true; });
        await page.click("#to-seven");
        await page.waitForSelector("#item");
        check(`${what}: the press opens the document`, [path(page), await page.title(), await sameDocument(page)], ["/items/7", "Item", false]);
        check(`${what}: the file was asked for`, server.asked.some((request) => isDescription(request.path)));
      });
    }

    const report = await checks.run();
    check("no page was asked to describe itself", open.flatMap((server) => server.asked ?? []).filter((request) => request.navigate).length, 0);
    return report();
  } finally {
    for (const server of open) server.close();
    rmSync(bare, { recursive: true, force: true });
  }
}
