function check(value, message) {
  if (!value) throw new Error(message);
}

// A served host waits for its module. It announces that with data-saba-pending;
// a document built before that marker existed is inert instead.
const waiting = host => host.hasAttribute('data-saba-pending') || host.inert;
const active = host => !host.hasAttribute('data-saba-pending') && !host.inert && !host.hasAttribute('aria-busy');

function loaded(frame, action) {
  const next = new Promise(resolve => frame.addEventListener('load', resolve, {once: true}));
  action();
  return next;
}

async function publish() {
  const response = await fetch('/publish', {method: 'POST'});
  check(response.ok, 'Could not publish the next fixture build');
}

function release(doc) {
  const entry = doc.querySelector('script[type="text/plain"]');
  const script = doc.createElement('script');
  script.type = 'module';
  script.src = entry.src;
  const done = new Promise(resolve => {
    script.onload = () => resolve(true);
    script.onerror = () => resolve(false);
  });
  entry.replaceWith(script);
  return done;
}

function nextClick(doc) {
  const done = new Promise(resolve => doc.addEventListener('details-settled', resolve, {once: true}));
  doc.querySelector('button').click();
  return done;
}

async function verify() {
  const frame = document.createElement('iframe');
  await loaded(frame, () => { frame.src = '/product'; document.body.append(frame); });
  let doc = frame.contentDocument;
  const host = doc.querySelector('[data-saba-host]'), heading = doc.querySelector('h1');
  check(frame.contentWindow.getComputedStyle(doc.body).backgroundColor === 'rgb(1, 2, 3)', 'The page head did not style the first paint');
  check(frame.contentWindow.getComputedStyle(doc.querySelector('[data-saba-recover]')).visibility === 'hidden', 'The recovery link showed before it was needed');
  const preloads = [...doc.querySelectorAll('link[rel="modulepreload"]')].map(link => new URL(link.href).pathname);
  const entry = new URL(doc.querySelector('script[src]').src).pathname;
  check(waiting(host) && heading.textContent === 'Product A' && !doc.querySelector('[data-saba-recover]').hidden, 'Release A must be readable before its entry runs');
  // The release is one bundle: its entry, the files the entry imports, and a
  // file for each lazily imported module, which startup leaves alone.
  const generation = '/__saba/build/' + host.dataset.generation + '/';
  check(entry.startsWith(generation) && preloads.every(url => url.startsWith(generation)), 'Startup must load only its own generation');
  check(!preloads.some(url => /details|nested/.test(url)), 'Optional modules must stay outside the startup preloads');
  // WebKit can fire the document's load event before its module preloads
  // finish; wait for each to be fetched before counting the transfers.
  let transfers;
  for (let tries = 0; tries < 100; tries++) {
    transfers = await (await fetch('/requests')).json();
    if (preloads.every(url => transfers[url] > 0)) break;
    await new Promise(resolve => setTimeout(resolve, 50));
  }
  check(transfers[entry] === 0 && preloads.every(url => transfers[url] === 1), 'Held A must preload each startup dependency once without fetching its entry: ' + JSON.stringify({entry, preloads, transfers}));
  // A starts and loads its optional modules while it is still the live build.
  check(await release(doc), 'The A entry failed to load');
  check(doc.querySelector('#data').textContent === 'A', 'A did not receive its embedded data');
  check(doc.querySelector('h1') === heading && active(host) && doc.querySelector('[data-saba-recover]').hidden && doc.querySelector('#version').textContent === 'A', 'A document attached with a different release or replaced its heading');
  await nextClick(doc);
  check(doc.querySelector('output').textContent === 'details A', 'Delayed optional import or nested import came from a different release');
  transfers = await (await fetch('/requests')).json();
  check(preloads.every(url => transfers[url] === 1) && transfers[entry] === 1, 'Activation fetched a startup dependency twice');
  const prefix = '/__saba/build/' + host.dataset.generation;
  check(transfers[prefix + '/chunk-details.mjs'] === 1 && transfers[prefix + '/chunk-nested.mjs'] === 1, 'Expected both delayed requests against A: ' + JSON.stringify(transfers));

  // The server holds only the live build: a page from a retired one reaches
  // its recovery link instead of its files.
  await publish();
  await loaded(frame, () => { frame.src = '/product'; });
  doc = frame.contentDocument;
  check(doc.querySelector('h1').textContent === 'Product B' && waiting(doc.querySelector('[data-saba-host]')), 'Expected delayed B document');
  await publish();
  check(!await release(doc), 'Retired B entry must fail to load');
  const recover = doc.querySelector('[data-saba-recover]');
  check(waiting(doc.querySelector('[data-saba-host]')) && !recover.hidden && doc.querySelector('h1').textContent === 'Product B', 'Missing startup module lost the readable B document or its recovery link');
  await loaded(frame, () => recover.click());
  doc = frame.contentDocument;
  const c = doc.querySelector('[data-saba-host]');
  check(active(c) && doc.querySelector('#version').textContent === 'C', 'Native recovery navigation failed to activate C');
  check(c === doc.body && c.firstElementChild.localName === 'main' && !doc.getElementById('app'), 'C did not attach to body');
  check(doc.querySelector('#data').textContent === 'C', 'C did not receive its embedded data');
  // An uncaught error goes to the server, which the test reads back after the run.
  doc.querySelector('#boom').click();
  await new Promise(resolve => setTimeout(resolve, 200));
  const output = doc.querySelector('output');
  const message = output.textContent;
  await publish();
  await nextClick(doc);
  const retry = doc.querySelector('[data-saba-recover]');
  check(!retry.hidden && active(c) && doc.querySelector('output') === output && output.textContent === message, 'Expired optional import changed the previous value or omitted recovery');
  await loaded(frame, () => retry.click());
  check(frame.contentDocument.querySelector('#version').textContent === 'D', 'Native recovery after an optional feature failure did not activate D');
}

try {
  await verify();
  document.getElementById('result').textContent = 'PASS';
} catch (error) {
  document.getElementById('result').textContent = error.stack?.includes(error.message) ? error.stack : error.message + '\n' + error.stack;
}
