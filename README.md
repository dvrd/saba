# Saba

Saba is a web server and UI framework written in Odin.

- **Server** (`src/core`, imported as `shared:saba/core`): HTTP/1.1, HTTP/2 and
  HTTP/3 on one non-blocking task runtime, with TLS, gzip and Brotli response
  coding, streamed and deferred responses, request and connection budgets,
  keep-alive, graceful drain and request observability.
- **Facade** (`src/saba.odin`, imported as `shared:saba`): a `Server` that adds
  static assets, file-based pages bundled with their JSX modules, development
  hot reload
  and an optional SQLite database handle (kakunou) on top of the core server.
- **UI**: JSX components compiled at build time. Markup the compiler can prove
  is emitted as HTML; the rest becomes plain JavaScript that attaches in the
  browser with signals and fine-grained bindings. There is no per-request
  rendering and no hydration.
- **Adapters**: offloaded work (`src/offload`), upstream HTTP (`src/upstream`),
  WebSocket (`src/websocket`) and S3 (`src/s3`).

[docs/system.html](docs/system.html) explains the architecture with diagrams,
[docs/architecture.html](docs/architecture.html) steps through a page from JSX
to a live binding with the real source at each step, and
[docs/features.html](docs/features.html) walks through each feature the same way.
The other notes in [docs/](docs/) record UI work and measurements.

## Requirements

- The owner's Odin fork, [dvrd/Odin](https://github.com/dvrd/Odin). Saba does
  not build with upstream Odin. Set `ODIN` to use a compiler that is not on `PATH`.
- [krs](https://github.com/dvrd/krs) to install the dependencies pinned in
  `.krs/packages.json` (async, surf, aws, kakunou, kessel).
- [Task](https://taskfile.dev) to run the suites.
- Optional, for some suites: Node and Chrome for the browser and JavaScript
  tests, and libcurl, OpenSSL, ngtcp2 and nghttp3 (through pkg-config) for the
  interoperability tests. A suite whose tool is missing is skipped with a
  notice. [tests/README.md](tests/README.md) lists them.

## Tests

```sh
task test                          # every suite
task vet                           # strict vet of every package
task test -- unit                  # one kind: unit, integration, e2e, interop, browser, javascript
task test -- integration/core      # one suite
task test -- --help
```

Every suite is Odin except the JavaScript runtime's own tests. What each kind
covers and where fixtures live is in [tests/README.md](tests/README.md).

`task test` copies the checkout to a temporary directory and runs
`krs install --frozen` into a private root, so it tests the locked
dependencies, not sibling working copies. `--shared PATH` (or
`WEBTOOLS_SHARED`) uses an existing collection instead.

## Operating a server

- **Signals.** SIGTERM and SIGINT start a graceful drain by default: the
  listener closes, admitted requests finish within `drain_timeout` (five
  seconds when zero) and `serve` returns. A second signal terminates the
  process. Handlers are installed only while `serve` runs and only for signals
  still at their default disposition. Set `signals = {disabled = true}` to
  handle signals in the application and call `drain_server` from a thread.
- **Deadlines follow progress.** Header and idle timeouts are fixed. Body and
  response timeouts are stall budgets on HTTP/1: each byte of progress re-arms
  them while the transfer keeps a minimum average rate, so a slow but live
  peer is served and a stalled or trickling one is cut off. A request that
  times out before it is received answers 408. A handler, deferred response,
  offload job or upstream call that finishes after its deadline answers 504,
  because its effects may have happened (an expired deferred response on
  HTTP/2 or HTTP/3 resets its stream instead).
- **Handlers must not block a worker.** Workers default to one per logical
  core (at least four) and are never preempted. A handler that sleeps or waits
  on I/O holds its worker; when all are held nothing is accepted, read or timed
  out. Return a deferred or streamed response, or use `src/offload`, for work
  that waits.
- **Memory in handlers.** A handler, and the callbacks of the response it
  returns (deferred poll, stream producer, upgrade handler, their drops), run
  with the request's heap as `context.allocator`. It is the process heap with
  a record of what the request holds: memory is freed as usual, and whatever
  is left when the request ends is freed then, so a handler that forgets to
  free does not leak. `context.temp_allocator` is the request's arena, as
  before. Memory that must outlive the request (a cache entry, a session, a
  map or dynamic array the application fills over time, state handed to
  another thread) needs an allocator the application names; a free of memory
  the request did not allocate is refused and logged. Set
  `handler_allocator = runtime.heap_allocator()` to give every handler the
  process heap instead.
- **Request bodies.** `request_body_limit` says how large a body a request
  may send (4 KiB unless raised). Storage follows the bytes received and is
  charged once to the request's budget (`resources.operation_limits`, 32 MiB
  by default), so a body can be as large as that budget has room for. One
  that does not fit is answered 503, one over the limit 413. On HTTP/1.1 such
  an answer comes while the client is still uploading: the connection reads
  and discards the rest for up to 30 s before it closes, so the client finds
  the answer and not a reset connection.
- **Requests and responses are async's HTTP types.** A `Request` holds an
  `async.HTTP_Received_Request` and a `Response` an `async.HTTP_Response`, each
  as its `http` field, and their fields read directly: `request.path`,
  `response.status`. So a request goes to `shared:auth/http` as
  `&request.http`, and its answer comes back as `{http = answer}`, uncopied.
  `request.method` is an `HTTP_Method`: compare it with `.GET`, and match a
  route with `match_route(request, .GET, "/items/:id")`. A token nobody
  registered is `.Unknown`, and `request.method_text` has it as sent.
- **Response bodies.** A body allocated with the request's heap or arena, and
  the request's own body handed back, are sent from where they are. Any other
  body is copied into the request first. All of it counts against the
  request's budget until the request ends: stream what is larger. A final
  response carries `Date` unless the handler set one.
- **Request heads look the same on every protocol.** Each protocol takes a
  request head of up to 16 KiB (`REQUEST_HEADER_LIMIT`). HTTP/2 and HTTP/3
  clients may split a Cookie field into one field per crumb; a handler sees
  them joined with `; ` as one `cookie` header, as over HTTP/1.1. A head or
  trailer section over the header limit is answered 431 on every protocol,
  and the handler does not run.
- **Response compression.** A response the client accepts gzip or Brotli for
  is compressed when that makes it smaller, buffered or streamed. Each encoder
  holds up to a few MiB while it runs, so `max_encoders` caps how many run at
  once across the server (16 unless set; negative turns the cap off). A
  response that finds every place taken is sent uncompressed, with `Vary:
  Accept-Encoding` as usual.
- **Prepared encodings.** Modules, assets and pages are compressed once at
  start, Brotli at its best level, on every core. `encoding_cache` names a
  directory that keeps those encodings across restarts, so a start whose
  content did not change reads them instead (about 125 times faster here). A
  file is used only after it decodes to exactly its body, and one nobody has
  used for 30 days is removed at the next start.
- **Deprecated blocking helpers.** The facade's `read_connection`,
  `write_connection` and `send_response` block the calling worker on the raw
  socket and fail on TLS connections. Return a `Response` instead.
- **Programs the server starts** (a tool run from a handler, a development
  build) inherit none of its sockets. The listening sockets, the accepted
  connections, the HTTP/3 socket and the connections the upstream client
  opens are all close-on-exec, so such a program cannot keep a port bound or
  a connection open after the server stops.
- **What a connection holds.** `max_connections` (4096 unless set) counts
  connections; `resources.global_limits` (256 MiB unless set) bounds what
  they and their requests hold together, and a connection it has no room for
  is refused. An idle connection holds nothing of that budget on plain
  HTTP/1.1, about 25 KiB over TLS and about 153 KiB on HTTP/2, plus under
  1 KiB for each further stream an HTTP/2 connection has had open at once.
  The default budget therefore has room for about 10500 idle TLS connections
  or 1700 idle HTTP/2 connections: raise `global_limits` for more.
- **`backlog`** sets the listen queue length. Zero keeps 128; the kernel may
  clamp larger values.
- **`dedicated_poller`** (off by default) runs the reactor on its own thread,
  so accepts, timers, deadlines and drain become ready on time while every
  worker is busy. A ready connection still waits for a free worker: it keeps
  bookkeeping timely but does not make blocking handlers safe. Each readiness
  costs one thread handoff.
- **HTTP/2 receive window** (`Http2_Config.receive_window_bytes`). The server
  advertises a 1 MiB flow-control window for each stream and for the
  connection. A client's upload moves at most one window per round trip, so
  the protocol's own 65535 held an upload on a 50 ms path near 1 MiB/s; with
  1 MiB the same upload measured 11 MiB/s. The window is also what a
  connection may hold of tunnel data the application has not read yet: set it
  lower, down to 65535, to hold less, or up to 16 MiB for faster uploads on
  long paths.
- **HTTP/3 listener limits** (`Http3_Config`). `max_request_fields` (default
  128, the maximum) and `max_request_field_bytes` (default 16 KiB, at most
  48 KiB) bound one request's field section; a request over either answers
  431. `max_connections_per_address` (default 8) caps the connections one
  client address holds in the table (`max_connections`, default 32); a value
  of `max_connections` or more lifts it. Without `retry` tokens the listener
  keeps its own Retry key and challenges a new connection when the table is
  under pressure; `retry_above` of -1 turns that off. With tokens, a new
  connection skips the Retry round trip while fewer than `retry_above` are
  held (default half the table); `retry_every_connection` challenges every
  new connection. A connection with no open request is closed after the idle
  timeout even while PINGs continue (`request_idle_timeout` of 0; a negative
  value turns that off). A response the peer accepts slower than 500 bytes a
  second, after 20 seconds, is cancelled (`response_min_rate`; a negative
  value turns that off). A request body that arrives slower than 500 bytes a
  second, after 20 seconds, is cancelled too (`body_min_rate`; a negative
  value turns that off); it may hold `max_request_body` (default 8 MiB) at
  most, whatever `request_body_limit` allows. `early_request_policy` decides
  at the headers, before the body. A burst of resets and refused requests closes the
  connection after 200 of them, refilled at 50 a second (`unproductive_frames`;
  a negative value turns that off). One connection may carry 100 request
  streams at once (`max_request_streams`; at most 128).
- **HTTP/3 receive buffer.** The listener asks the system for a 4 MiB UDP
  receive buffer (`Http3_Config.receive_buffer_bytes`; -1 keeps the system's
  default): handshakes that arrive in a burst wait there while the listener
  is busy, and what does not fit is dropped. The system caps the request. On
  Linux the cap is `net.core.rmem_max`, about 208 KiB unless raised, so set it
  to at least the size asked for (`sysctl -w net.core.rmem_max=4194304`).
- **Served paths are typed without opening them.** Asset, module and page
  lookups name each entry with `lstat(2)` (and `stat(2)` for a symbolic link)
  before resolving it. Only a regular file or a directory is resolved and
  served, so a FIFO or device under a served root is never opened.

### Upstream HTTP

`attach` in `shared:saba/upstream` initializes the Surf client from the
`surf.Client_Config` it is given, then dispatches its completions; the
application closes the client, calls `detach` and destroys it. Outbound URLs
often carry request data, so by default the client refuses any upstream
address that is not global unicast (`address_policy_public_only`: loopback,
private, link-local, metadata and similar ranges), checked after DNS and
before every dial, including redirects. An application with an internal
upstream supplies its own `config.http.address_policy`, with any state it
needs in `address_policy_data`, for example one that accepts only that
upstream's addresses. A refused upstream answers 502 Bad Gateway; a request
whose deadline passes answers 504 Gateway Timeout.

### S3

The S3 adapter lives in `shared:saba/s3`; the facade re-exports the calls
below.

- **Servers lease cached credentials.** Call `credential_cache_init` once at
  startup (`credential_clock_system` is the wall clock it takes), keep the
  cache filled with `credential_refresh` from a maintenance thread or timer
  (it blocks on the provider), and in a request handler take
  `credential_lease_cached`, which never blocks or does I/O. Sign with
  `lease_credentials(lease)` and return every lease with
  `credential_lease_release`. The cache holds one copy of the secret and wipes
  it once it is replaced and no lease holds it.
- **Signing without sending.** `s3_put_request`, `s3_delete_request`,
  `s3_get_request` and `s3_head_request` build a signed request with no I/O;
  send it through an asynchronous transport such as the upstream adapter.
- **Scripts only.** `aws_credentials` resolves again on every call and can
  block for seconds. `s3_put` and `s3_delete` hold the calling thread for up
  to 15 seconds and `s3_put_file` for up to 120 seconds of upload. None of them
  is safe on a request worker; call them from scripts, tools or a worker pool.

### Pages and modules

- **One generation.** A server holds the generation it built, and in
  development also the one before it, so a page opened before a change still
  loads its files until the reload client refreshes it. Nothing is kept
  across restarts. A page from a generation the server no longer holds gets
  404 for a file it has not loaded yet, and shows its recovery link.
- **Page routes.** `Compiled_Page.path` is literal segments and captures:
  `/items/[id]` takes one segment, a last `[...rest]` takes the rest of the
  path (one or more segments) and `[[...rest]]` also matches the path without
  it, so one document serves a whole subtree. A literal wins at each
  position, then a single capture, then a catch-all. The page reads captures
  as `props.params`; a catch-all's value keeps its slashes, such as
  `guide/intro`. The core matcher spells them `:id`, `*rest` and `*rest?`.
  A catch-all page answers any GET under it that no mount serves, so list the
  handler's own paths in `handler_routes`.
- **Page host.** A compiled page attaches to `<div id="app">` inside body.
  With `Compiled_Page.host = .Body` it attaches to body itself, so the page's
  root nodes are body's children. The startup script finds the host by its
  `data-saba-host` attribute.
- **Layouts.** `Template_Build.layouts` declares each `Page_Layout{name,
  variants, host, head}`, and `Compiled_Page.layout`, or `Page_Mount.layout`
  for the pages of a shell, names the one a page is drawn in. A layout is a
  component compiled like a page, with one `<Page />` from `saba` where its
  page goes. That must be in the layout's own markup, in a block element such
  as `main` or `div`; a layout that holds none, or more than one, fails the
  build. The document is served whole, with the page inside the layout, so it
  reads the same without script. The layout has one variant per language of
  its pages, or one without a language for all of them. It names the host, and
  its compiled pages leave theirs unset; the shell's pages need the default
  host. In the layout, `props.params` is the current page's captures and
  `props.data` the layout variant's own data. `currentPath()` from `saba` is
  the path shown, for `aria-current`, and `navigating()` is true while the
  next page loads; both are tracked reads. A page without a layout is served
  as before.
- **In-place navigation.** A plain press on an `<a href>` to a page in the
  same layout swaps only the page: the layout keeps its nodes, state and
  timers, and the page before is disposed. Links stay links, so a modified
  press, `target`, `download`, `rel="external"` and a press the page prevented
  are the browser's, and `data-saba-reload` on a link always opens a document.
  By default the server decides every move: the request goes to the page's own
  address with a `Saba-Navigate` header, `authorize`, `language` and `starts`
  run as for a document, and the answer is a short JSON description, never
  stored.
  A redirect, a refusal, another build, a module that fails, a page that
  throws as it starts, or no answer in 10 seconds opens the address as a
  document instead. So does a page whose language or head differs from the one
  shown, or a shell's page from a compiled one; the build warns when pages of
  one layout and language have different heads. The address changes as the page
  starts, the title is the page's, focus goes to the link's fragment, else an
  `autofocus` element, else the page's first heading, and a polite live region
  says the title. Back and Forward also swap in place and restore the scroll of the
  document and of what scrolls around the page, also after a reload. An entry
  the page itself pushes at its own path is left to the page. Saba keeps its
  own `saba` field beside the page's state in `history.state`, also in the
  entries the page writes with `pushState` and `replaceState`.
- **Static hosting.** With `Template_Build.navigation = .Files` the build also
  writes each description as a file, one per route and language, such as
  `entry-0-0.json` beside the entry `entry-0-0.mjs`, and the browser reads that
  instead of the page's address; it takes the captures from the address
  itself. Any host that serves files can then open pages in place, with no
  Saba process. An export calls `application.prepare`, copies every entry of
  `state.pages.build.files` to its own path, and writes the document of each
  address a reader can open from `state.pages.build.documents`. The host serves the
  documents at the routes' addresses, without a trailing slash, `.mjs` as
  `text/javascript`, `.css` as `text/css` and `.json` as `application/json`;
  the files under `/__saba/build/` never change, so they can be cached for
  good. Keep the files of the last deploy for the pages still open. A file
  that is missing, a redirect or an HTML answer opens the document. A file
  cannot answer for one request, so the build fails, and names the page, when
  a page in a layout has `authorize`, `language` or `starts`. Pages without a
  layout are not affected. A Saba server serves such a build as any other and
  still answers `Saba-Navigate`, though its pages do not ask. What a server
  adds to a document is not there on a static host: no `Speculation-Rules`, so
  no prefetch of other documents, and no `/__saba/errors`, so set
  `client_errors.disabled`.
- **Holding a move.** `beforeunload` does not fire on a move in place, since
  the document stays. A page with a draft calls `onLeave(callback)` from
  `saba` as it is built, like `onCleanup`, and is asked until it is disposed;
  a layout cannot. The callback returns `true` to go on or `false` to stay, or
  a promise of either, such as a dialog's. It is asked for a link, and for
  Back and Forward, whose address changes first and is put back on a refusal,
  with the entries before and after as they were. Several callbacks are asked
  in order until one refuses. While one is open, other presses and steps are
  dropped, `navigating()` is false and no time limit runs. A callback that
  throws, rejects or answers anything else keeps the page and is reported as
  an uncaught error. It holds moves in place only: closing the tab, a reload,
  and any link or step that opens a document ask just `beforeunload`, which
  Saba does not register. A page that wants both writes both:

  ```jsx
  onLeave(() => !dirty() || confirm("Discard the draft?"));
  run(() => {
    const ask = (event) => { if (dirty()) event.preventDefault(); };
    addEventListener("beforeunload", ask);
    return () => removeEventListener("beforeunload", ask);
  });
  ```
- **Page head.** `Template_Build.head`, `Page_Layout.head`,
  `Layout_Variant.head`, `Compiled_Page.head` and `Template_Variant.head` add
  trusted HTML to the document head in that order, after the title and before Saba's module preloads: stylesheets,
  `color-scheme`, a favicon, font preloads, a script that runs before first
  paint. Saba refuses a head that sets title, base, charset, html, head or
  body, or that passes 64 KiB.
- **Variant data.** `Template_Variant.data` is JSON embedded in that
  variant's document and passed to the page, frozen, as `props.data`. It is
  checked at build time and is the same for every request that selects the
  variant, such as one language's texts.
- **Externals and aliases.** `Template_Build.externals` lists same-origin
  modules the application serves itself, as root-absolute paths or prefixes
  ending in `/`. An import that resolves to one stays as written, so the page
  shares one module instance with the application's other pages; it is not
  bundled, preloaded or versioned. An alias key ending in `/` replaces that
  prefix; an exact key wins, then the longest prefix.
- **Import map.** `Template_Build.import_map` maps bare specifiers to modules
  that carry their own version, such as `"mesa" -> "/vendor/mesa.js?v=3"`; a
  key ending in `/` maps a prefix. A value is a root-absolute path outside
  `/__saba/`, which may have a query, or an `https://` URL. Saba writes the
  map into every compiled page before the head's own scripts, and an import
  matching a key stays as written, so every module on the page shares the
  mapped instance. A static mapped import is preloaded at its URL. The map is
  an inline script: add `import_map_source(build)`, its `'sha256-...'`
  source, to the application's `script-src`. A head may not hold another
  import map.
- **Bundled pages.** A build generation is one bundle of every page,
  compiled or legacy: each page's entry, a file for the code several pages
  share, and a file for each module a page imports dynamically, which loads
  only when it is used. A release bundle is minified, with local, top-level,
  function and class names shortened; a development bundle is not. Files are
  served under the generation's URL as `entry-N-M.mjs` (compiled pages),
  `legacy-N.mjs` (legacy pages) and `chunk-<name>.mjs`, with
  `chunk-runtime.mjs` for the helpers files share when there is more than
  one; no per-module URL exists. A single page with no dynamic import is one
  file.
- **Module mounts.** A `Module_Mount` is build input only. Its modules are
  named by the mount's prefix and their path, with `.jsx`, `.tsx` and `.ts`
  named `.js`, and pages import them by that name; none has a URL, and
  neither have Saba's own modules. A script in HTML the application handler
  writes itself is an ordinary file, served by an asset mount or the handler,
  and the build does not touch it.
- **TypeScript.** A `.tsx` or `.ts` source has its types stripped by Kessel
  before Saba compiles its JSX, so it behaves exactly like the same `.jsx` or
  `.js` without types. Nothing checks the types: run `tsc --noEmit` for that.
  `enum` and `namespace` compile to JavaScript; `import x = require()` and
  `export =` are refused. Source maps and compile errors name lines and
  columns in the TypeScript. A `.d.ts` file is never loaded or served. Two
  sources that compile to the same name (`view.jsx` and `view.tsx`) refuse
  the mount. A compiled page's `Template_Variant.source_file` may be `.tsx`;
  `Template_Variant.source` is always JSX.
- **Legacy pages.** Each `.jsx` or `.tsx` under `Page_Mount.directory` (or
  `Page_Mount.files`) names a route, and its module must be in a module mount
  under `Page_Mount.module_prefix`. The page's document is the shell: the
  preloads of every file its entry imports statically close the shell's
  head, and the entry's script stands where the shell has
  `<!--saba:page-->`, so the browser asks for all of them at once. The
  entry mounts the page's default export into `#app` and sets the title from
  its `title` export. A page whose module is missing or fails to link fails
  the build, or answers 503 under `isolate_page_failures`. Legacy documents
  revalidate by ETag.
- **Imports.** A page imports Saba's modules by name: `saba` (the runtime in
  `/__saba/dom.js`), `saba/http`, `saba/data`, `saba/mutations`,
  `saba/editor`, `saba/attach`, `saba/sliding-window`, `saba/slot-window`,
  `saba/scalar-records` and `saba/actions`. An application alias or import map entry of the same
  name wins. A build import may leave off `.js`, or name a directory for its
  `index.js`. An import that resolves to nothing fails the build with the
  module, line and column.
- **Preloads.** A page preloads the files its entry imports statically.
  `Compiled_Page.preload` names more, such as a module the page imports
  dynamically: each is resolved as an import from the variant's `module_url`,
  and the file that holds it is preloaded with the files that file imports.
  One that does not resolve fails the build.
- **Document caching.** A compiled document revalidates by ETag
  (`private, no-cache` under `authorize`, which still runs on every
  request), so a return visit or a prefetch is a 304. `Compiled_Page.no_store`
  answers in full each time, and so does a page with `language` and no
  `vary`, since a cache could not know what selects it.
- **Prefetch.** Each generation serves `speculation-rules.json`, and every
  document names it in a `Speculation-Rules` header, so no inline script is
  needed. Chromium prefetches a link to one of the build's pages once the
  pointer rests on it or as it is pressed (eagerness `moderate`). Only page
  routes match, never `/__saba/` or the application's `handler_routes`, and
  only as a prefetch, so no page's script runs before the reader opens it.
  `Template_Build.prefetch_exclude` adds paths (a prefix ends in `/`), a
  link with `data-saba-no-prefetch` is skipped, and `prefetch = .Off` sends
  no rules. Other browsers ignore the header. In a layout, the rules leave out
  the pages that open in place. For those, in every browser, a pointer that
  rests on the link, or a press as it starts, asks for the page's description
  and preloads its modules, under the same exclusions; the move that follows
  takes that answer.
- **Page transitions.** The build stylesheet turns on cross-document View
  Transitions, so moving between the build's pages cross-fades where the
  browser supports it, and switches at once under
  `prefers-reduced-motion: reduce`. A move in place cross-fades the same way,
  as a same-document transition. `view_transitions = .Off` leaves the first to
  the application's CSS and makes a move in place switch at once.
- **Data starts.** `Compiled_Page.starts(data, request)` returns the
  same-origin paths the page's script will `get()` as it starts, such as
  `/api/users/42`. It runs after `authorize`. A browser that sends `Sec-CH-UA`
  (Chromium and its kin) gets them as a `Link` preload on the document, so the
  data is on its way before the script has loaded, and the page's `get()`
  takes that answer. Firefox and WebKit fetch a preloaded `get()` a second
  time, so they get no preload and ask from the page as before. On a move in
  place every browser asks for them beside the page's module, and the first
  plain `get()` of each address takes that answer, once. The document
  varies on `Sec-CH-UA`. A start that is not a root-absolute path outside
  `/__saba/`, or that holds a space, `<`, `>`, `"`, `,`, `;`, `#` or `\`, is
  logged and left out; at most 16 are sent.
- **Failure isolation.** With `Template_Build.isolate_page_failures` and
  `Module_Mount.isolate_failures`, a page or JSX module that fails to read,
  compile or link is logged, and the page's route answers 503 with
  `Retry-After` after its `authorize` hook runs. Every other route still
  serves. A configuration error fails the build either way.
- **Page hooks.** `language` and `authorize` receive `Compiled_Page.data`
  before the request, as a core handler receives its `handler_data`.
- **Recovery link.** The served document carries a reload link with the
  variant's `recovery_label`, so a reader still has a way out when the entry
  script never loads. It stays invisible for four seconds and shows at once if
  startup fails. A page that starts in time hides it before it shows, and a
  browser with script turned off never shows it. Its rule
  is a stylesheet in the build generation, linked from the head, so a page
  holds no inline style or script and works under `style-src 'self'` and
  `script-src 'self'`.
- **Response headers.** `Server.response_headers` (or
  `application.Config.response_headers`) is added to every response Saba
  answers itself: pages, their build files, asset mounts, and
  everything under `/__saba/`, including 304s and 404s. Use it for the
  security policy (`Content-Security-Policy`, `X-Frame-Options`,
  `Referrer-Policy`). A field the response already carries keeps its own
  value, so a configured `Cache-Control` does not override an asset's.
  Responses from the application handler get none of these; the handler sets
  its own. A field the server would refuse, or a `Content-Length`, fails
  startup.
- **Cross-site writes.** A POST, PUT, PATCH or DELETE that a browser sends
  from another site is refused with 403 before any handler runs, the check
  browsers make possible with `Sec-Fetch-Site` and, in older browsers,
  `Origin` against `Host`. GET, HEAD and OPTIONS pass, and so does a request
  with neither header, which no browser page sent (curl, server-to-server
  calls). `Server.trusted_origins` lists exact origins, such as
  `https://admin.example.com`, that may write anyway;
  `Server.cross_origin_writes` turns the check off for an application that
  does its own. `core.cross_origin_refused` is the same check for a server
  built on the core alone.
- **Cloned subtrees.** Two or more nested HTML elements in JSX compile to one
  prototype, built once with `createElement` and cloned for each use; only
  their props, events and holes run per element, in source order. An element
  keeps its attributes in the prototype only when every one is quoted and
  written as is, so URLs, events and live properties still pass the runtime's
  checks. SVG, MathML, custom elements and a lone element are built by
  `jsx()` as before.
- **Text holes.** A value the compiler can't prove is text is drawn between two
  comment markers, so the element's `firstChild` is a comment. Write
  `` {`${x}`} `` when the hole must be a single text node.
- **Development.** The development server builds pages as a release does,
  without minifying, and builds them again when a file under
  `hot_reload_directory` changes; open pages reload once the new build
  serves. A build that fails is logged, and the previous one keeps serving.
- **Bundle source maps.** Every bundle file has a map that leads through the
  bundler and the JSX compiler back to the JSX and JavaScript the application
  wrote. A release keeps the maps on the server, in `Build_Cache.source_maps`
  by file URL, and serves none. A development build serves each beside its
  file, named by `//# sourceMappingURL=<file>.mjs.map`, with the sources
  embedded. A release never serves them: they embed the source.
- **Error reports.** A page sends each uncaught error and unhandled
  rejection to `POST /__saba/errors`, at most eight different ones per page
  shown, whether as a document or in place, including errors thrown while the application's modules load. The
  server reads every stack frame in the current generation's files back to
  the source the application wrote, through the kept maps, and logs the
  report as an error, or hands it to `Template_Build.client_errors.on_report`.
  A report from another generation is logged as the browser wrote it. Reports
  past 16 KiB are refused, and past 20 a second across the process are
  dropped, with a warning. `client_errors.disabled` turns reporting off; the
  path then belongs to the application handler, like every method other than
  GET and HEAD under `/__saba/`. A report's text comes from the browser:
  treat it as untrusted.
- **HTTP results.** `/__saba/http.js` has `get(url, {signal, timeoutMs})`,
  `send(method, url, body, options)` and `action(name)`. They never throw for an expected
  failure: the result is `{status: "ok", data}`, `"rejected"` (with
  `httpStatus`, `code` and `data`), `"offline"`, `"timeout"`, `"cancelled"`
  (with the signal's `reason`) or `"unreadable"`. The default timeout is
  `DEFAULT_TIMEOUT_MS` (20 s); `Infinity` waits without one.
  `messageFor(result, messages)` gives a sentence for the user, using
  `messages[code]` when the server sent that error code, else the server's
  `message`.
- **Server actions.** `actions.list` on the server config (or
  `application.Config`) names typed procedures a page calls like functions:

  ```odin
  rename :: proc(call: ^saba.Call, input: Note) -> saba.Outcome(Renamed) {
  	if input.title == "" {
  		return saba.invalid("title", "Give the note a title")
  	}
  	return Renamed{title = input.title, by = call.caller}
  }
  actions = {list = {saba.action("renameNote", rename)}, identify = who}
  ```

  ```ts
  import { renameNote } from "saba/actions";
  const result = await renameNote({ title: "Plan" }); // an http result
  ```

  Each is `POST /__saba/actions/<name>` with a JSON or urlencoded body, decoded
  strictly into the input struct: an unknown field or a value of the wrong
  type is a 422 naming the field. The answer is the output as JSON, enums by
  name, or the rejection: `{"error": code, "message", "fields": {name:
  message}}`, which `saba/http` returns as `code`, `message` and `fields`.
  `identify(data, request)` names the caller, in `Call.caller`; returning
  false answers 401 `signed_out` before the input is read. A call from
  another site is refused with 403 like any other write. An action runs on
  the worker, so it must not block; one given `lane` runs on that offload
  pool, where it may wait, with its input copied into the job.
  `Call.allocator` is the request heap inline and the job's arena on a lane.
  The list is checked at startup: names are unique JavaScript identifiers,
  inputs and outputs are named structs of strings, numbers, booleans, enums,
  `Maybe`, slices, fixed arrays and other such structs. A page importing a
  name that is not declared fails the build. `types_file` writes TypeScript
  declarations for `saba/actions` there at startup, for editors and `tsc`.
- **Forms.** A form whose `action` is an imported action posts to it:

  ```jsx
  import { FieldError } from "saba";
  import { renameNote } from "saba/actions";

  <form action={renameNote} onResult={(event) => event.detail /* the result */}>
    <input name="title" />
    <FieldError name="title" />
    <FieldError />
    <button>Save</button>
  </form>
  ```

  The fields are sent as a urlencoded form (dotted names for nested structs,
  repeated names for slices). `<FieldError name>` renders `<output
  data-saba-error>` for that field's message, and `<FieldError />` for the
  rejection's own message and any field without a slot. With script, the
  runtime sends the form with `Saba-Action`. While the form waits for the
  answer it is `aria-busy`, and a second submission is ignored. Messages are
  then written into the slots and refused fields get `aria-invalid`. A form
  that succeeded is reset. A `result` event follows, whose `detail` is the
  result. A submit handler that calls `preventDefault()` keeps the form from
  being sent.

  In a compiled page the form and its slots are in the served document, so
  the form also works when no script runs. The browser posts it without
  `Saba-Action`, and the server answers like a classic form endpoint:
  - Success is a 303 back to the page (the same-origin `Referer`, or `/`).
  - A refusal answers with the rejection's status and the page again, with
    the submitted values (never passwords or files) and the messages written
    into the first form of that action.
  - If that page cannot be shown, the refusal is answered in JSON.

  A page with such a form is not served `aria-busy`, since without script
  nothing would clear it. The recovery link stays hidden for any reader
  without script (`@media (scripting: none)`), since reloading would not
  start the page.

  Only an import named directly in `action={...}`, and `<FieldError>` with a
  literal name, are written into the page. A legacy page renders in the
  browser, so its forms need script.
- **Server data.** `createDataCache({load, groupOf, ...})` in `/__saba/data.js`
  is one cache per signed-in session. `load(key, signal)` returns an http
  result, the value, or throws; a 401 closes the cache and a 403 or 404 denies
  the key (its whole group when `groupOf` is given). `cache.watch(key)`
  returns a handle whose `state()` is `loading`, `ready`, `reloading`,
  `failed`, `denied`, `paused` (the page came back from the back/forward cache
  and the session is checked again) or `stopped`, with readers `value()`,
  `error()`, `busy()` and `hasMore()`. `setKey(key)` watches another key; with
  `whileLoading: "keep-old-value"` the old value stays, marked `stale: true`,
  until the new key answers, unless that key or the identity is denied or
  doubted. With `nextCursor(page)`, `loadMore()` loads the next page under
  `[...key, cursor]` and appends it; `join(pages)` turns the pages into one
  value and `state().next` is `available`, `loading`, `failed` or `end`.
  `reload()`, `setKey()` and `loadMore()` return `untilSettled()`, which
  resolves with the first state that is not waiting for an answer and never
  rejects. `cache.reloadGroup(name)` reloads a group and
  `cache.publishSaved(key, value)` shows what a save returned.
- **Kept and refreshed data.** An answer stays in the cache for
  `keepUnwatchedFor` (30 s) after its last watch ends, so a view that comes
  back soon shows it at once, as `reloading`, while it loads again; a key
  still loading when nobody watches it is cancelled. When the page becomes
  visible again or the browser comes back online, every watch whose answer
  is `refreshAfter` (30 s) old, or failed, loads again with its value kept on
  screen. `keepUnwatchedFor: 0` and `refreshAfter: Infinity` turn them off.
  A group reload drops the group's unwatched answers instead of loading them.
- **Template components.** `<Status of={watch}>` shows its `<Loading>`,
  `<Ready>`, `<Failed>` or `<Denied>` branch (`paused` shows `<Loading>`,
  `reloading` keeps `<Ready>` mounted, `stopped` shows nothing). A state
  without a branch shows nothing and, under the development server, logs a
  warning. `<Each of={items} key="id">{row => …}</Each>` keeps each row's
  DOM while its key stays and passes the item as an accessor.
  `<Show when={…}>` shows its children or its `<Else>` branch. None of them
  renders an element of its own.
- **First paint.** A page's HTML carries what works before its script runs:
  links (`href` only when it is plainly not `javascript:`), images with
  `src`, `alt`, `width` and `height`, form `action` and `method`, and the
  `<Loading>` branch of a `<Status>` imported from the runtime when that
  branch is plain markup. Attaching replaces the served branch with the one
  the runtime builds.
- **Signal writes.** An event handler's writes update the page once, after it
  returns; the handler still reads its own writes. A `computed` that writes a
  signal throws. `linkedSignal(fn)` is a signal that resets to `fn()` when
  that value changes, and `selector(source)` returns `is(key)`, which wakes
  only the old and new key's readers.
- **Files held in memory.** An application that carries its web files in its
  binary hands them to Saba instead of a directory, so nothing has to ship
  beside the executable. `Asset_Mount.files` and `Module_Mount.files` take a
  `[]Embedded_File` (a name relative to the mount, `/`-separated, and its
  bytes), the type `#load_directory` yields, in place of `directory`. Legacy
  pages take `Page_Mount.files` in place of `directory` and
  `Page_Mount.shell_source` in place of `shell`, and a compiled page's
  `Template_Variant.source` holds the JSX text in place of `source_file`
  (`#load("ui/en.jsx", string)`). Each mount names exactly one of the two;
  both or neither refuses the server at startup.

  ```odin
  web := #load_directory("web")
  config.assets = {{files = web, prefix = "/assets/"}}
  config.modules = {{files = web, prefix = "/ui/"}}
  ```

  `#load_directory` reads one directory level, so a nested tree is the
  concatenation of several lists with their names prefixed (`img/logo.svg`).
  In-memory files go through what a directory's files go through: the same
  limits, content types, JSX compile, exclusions, encodings and validators,
  so a request or a build gets the same bytes. Hidden names (a `.DS_Store`
  that `#load_directory` picked up) and `.jsx`, `.tsx` and `.ts` sources in
  an asset mount are
  skipped, as in a directory. A name no directory could hold (empty,
  absolute, a trailing slash, an empty, `.` or `..` segment, a backslash, a
  colon or a control character) or a name given twice refuses the mount.
  Saba borrows the bytes, so they must outlive the server, as
  `#load_directory` data does. Nothing on disk changes in-memory files, so an
  edit to them needs a new binary. Development still watches
  `hot_reload_directory` (`web` when empty), which must exist; to edit while
  the server runs, point the mounts at directories in development.
  In development the reload client is added before `</head>` of each identity
  HTML response; a fragment without a head, or a compressed body, is served
  unchanged.

## Branches and releases

Work lands on `develop`. Releases reach `main` through a pull request from
`develop`, merged with a merge commit that keeps GitHub's subject
(`Merge pull request #N from <owner>/develop`): a squash, a rebase or an
edited subject publishes nothing. When that merge reaches `main` and the pull
request's `test` check has passed, `.github/workflows/release.yml` publishes a GitHub release and its
tag. The version follows the commit subjects since the last release: a
breaking change (`type!:` or a `BREAKING CHANGE:` line) raises the minor
number before v1.0.0, a `feat:` raises the minor, anything else the patch.
Nobody tags by hand.

## License

Saba is released under the MIT License. See [LICENSE](LICENSE).
