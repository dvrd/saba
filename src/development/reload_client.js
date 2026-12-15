// Template components warn about states a page does not handle, only here.
globalThis.__sabaDevelopment = true

let connectedBefore = false
let reloading = false
let socket = null

function reloadPage() {
  if (reloading) return
  reloading = true
  location.reload()
}

function connectReload() {
  const protocol = location.protocol === "https:" ? "wss:" : "ws:"
  socket = new WebSocket(
    `${protocol}//${location.host}/__reload`
  )

  socket.addEventListener("open", () => {
    if (connectedBefore) {
      reloadPage();
      return;
    }

    connectedBefore = true;
  });

  socket.addEventListener("message", (event) => {
    if (event.data === "reload") reloadPage();
  });

  const own = socket
  own.addEventListener("close", () => {
    if (!reloading && socket === own) setTimeout(connectReload, 500);
  });

  own.addEventListener("error", () => {
    own.close();
  });
}

// An open socket keeps the page out of the back/forward cache. Close it when
// the page is hidden there, and open a fresh one when it comes back.
addEventListener("pagehide", (event) => {
  if (!event.persisted || !socket) return
  const closing = socket
  socket = null
  closing.close()
})
addEventListener("pageshow", (event) => {
  if (!event.persisted || socket) return
  connectedBefore = false
  connectReload()
})

connectReload()
