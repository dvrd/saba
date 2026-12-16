import {Denied, Each, Else, Failed, Loading, Ready, Show, Status, mount, signal} from "/__saba/dom.js";
import {createDataCache} from "/__saba/data.js";

function check(condition, message) {
  if (!condition) throw new Error(message);
}
const tick = () => new Promise(resolve => setTimeout(resolve, 0));

// <Status> shows one branch per state, keeps <Ready> mounted through a reload
// and shows nothing, with a development warning, for a state it was not given.
async function statusBranches(host) {
  const requests = [];
  const cache = createDataCache({load: (key, signal) => {
    const request = Promise.withResolvers();
    requests.push(request);
    return request.promise;
  }});
  const owner = new AbortController();
  const user = cache.watch(["user", 1], {owner: owner.signal});
  const warnings = [];
  const warn = console.warn;
  console.warn = message => warnings.push(message);
  globalThis.__sabaDevelopment = true;
  const dispose = mount(host, () => <section aria-busy={user.busy()}>
    <Status of={user}>
      <Loading><p class="loading">Loading…</p></Loading>
      <Failed><p class="failed">{user.error().message}</p></Failed>
      <Ready>
        <h1>{user.value().name}</h1>
      </Ready>
    </Status>
  </section>);
  try {
    const section = host.querySelector("section");
    check(section.querySelector(".loading") && !section.querySelector("h1"), "loading did not show <Loading>");
    await tick();
    requests[0].resolve({name: "Ada"});
    await tick();
    const heading = section.querySelector("h1");
    check(heading?.textContent === "Ada" && !section.querySelector(".loading"), "ready did not replace <Loading> with <Ready>");
    check(section.getAttribute("aria-busy") === "false", "a settled watch was busy");

    user.reload();
    await tick();
    check(section.querySelector("h1") === heading && section.getAttribute("aria-busy") === "true",
      "a reload rebuilt <Ready> or was not busy");
    requests[1].resolve({name: "Ada Lovelace"});
    await tick();
    check(section.querySelector("h1") === heading && heading.textContent === "Ada Lovelace",
      "a new value rebuilt <Ready> instead of updating it");

    user.reload();
    await tick();
    requests[2].reject(new Error("offline"));
    await tick();
    check(section.querySelector(".failed")?.textContent === "offline" && !section.querySelector("h1"),
      "failed did not show <Failed>");

    user.reload();
    await tick();
    requests[3].reject(Object.assign(new Error("hidden"), {status: 404}));
    await tick();
    check(!section.querySelector("p, h1"), "a state without a branch showed something");
    check(warnings.length === 1 && /no <Denied> branch/.test(warnings[0]), "a missing branch was not reported once: " + warnings);
  } finally {
    console.warn = warn;
    delete globalThis.__sabaDevelopment;
    dispose();
    cache.close();
  }
}

// <Each> keeps a row's element while its key stays, and its row accessor
// follows the new record.
function eachRows(host) {
  const rows = signal([{id: 1, title: "one"}, {id: 2, title: "two"}]);
  const dispose = mount(host, () => <ul>
    <Each of={rows()} key="id">{row => <li>{row().title}</li>}</Each>
  </ul>);
  try {
    const list = host.querySelector("ul");
    const [first, second] = list.children;
    check(list.textContent === "onetwo", "rows did not render in order");
    rows.set([{id: 2, title: "two"}, {id: 1, title: "first"}, {id: 3, title: "three"}]);
    check(list.textContent === "twofirstthree", "rows did not follow the new items");
    check(list.children[0] === second && list.children[1] === first, "a kept key rebuilt its row");
    rows.set([]);
    check(list.children.length === 0, "an empty list kept rows");
  } finally { dispose(); }
}

// <Show> flips between its children and <Else>, and rebuilds only on a flip.
function showBranches(host) {
  const count = signal(0);
  const dispose = mount(host, () => <div>
    <Show when={count() > 0}>
      <b>{count()}</b>
      <Else><i>none</i></Else>
    </Show>
  </div>);
  try {
    const box = host.querySelector("div");
    check(box.querySelector("i")?.textContent === "none" && !box.querySelector("b"), "false did not show <Else>");
    count.set(1);
    const bold = box.querySelector("b");
    check(bold?.textContent === "1" && !box.querySelector("i"), "true did not show the children");
    count.set(2);
    check(box.querySelector("b") === bold && bold.textContent === "2", "a truthy change rebuilt the branch");
    count.set(0);
    check(box.querySelector("i") && !box.querySelector("b"), "flipping back did not show <Else>");
  } finally { dispose(); }
}

// Misplaced branches are refused by name.
function refusals(host) {
  const refused = (render, pattern) => {
    try { mount(host, render)(); } catch (error) { return pattern.test(error.message); }
    return false;
  };
  check(refused(() => <Ready><p/></Ready>, /<Ready> belongs directly inside <Status>/), "a lone <Ready> rendered");
  const cache = createDataCache({load: async () => 1});
  const owner = new AbortController();
  const watch = cache.watch(["item", 1], {owner: owner.signal});
  check(refused(() => <Status of={watch}><p/></Status>, /takes only <Loading>/), "<Status> took a plain element");
  check(refused(() => <Status of={{}}><Ready/></Status>, /needs a watch/), "<Status> took something that is not a watch");
  check(refused(() => <ul><Each of={[]}>{() => <li/>}</Each></ul>, /needs key/), "<Each> rendered without a key");
  cache.close();
}

// An element's only child, in a cloned subtree, fills the empty Text the
// clone carries: text writes it, and anything else, or nothing, replaces it.
function soleChildren(host) {
  const value = signal("one");
  const empty = "", nothing = null, word = "plain", number = 7;
  const dispose = mount(host, () => <table><tbody><tr>
    <td class="live">{value()}</td>
    <td class="empty">{empty}</td>
    <td class="nothing">{nothing}</td>
    <td class="word">{word}</td>
    <td class="number">{number}</td>
    <td class="element">{<b>bold</b>}</td>
  </tr></tbody></table>);
  try {
    const cell = name => host.querySelector("td." + name);
    const shape = name => [...cell(name).childNodes].map(node => node.nodeName + ":" + (node.data ?? node.textContent)).join("|");
    check(shape("live") === "#text:one", "live text did not fill its cell: " + shape("live"));
    check(cell("empty").childNodes.length === 0, "an empty string left a node: " + shape("empty"));
    check(cell("nothing").childNodes.length === 0, "null left a node: " + shape("nothing"));
    check(shape("word") === "#text:plain" && shape("number") === "#text:7", "static text did not fill its cell");
    check(shape("element") === "B:bold", "an element did not replace the empty Text: " + shape("element"));
    const text = cell("live").firstChild;
    value.set("two");
    check(cell("live").firstChild === text && text.data === "two", "a text update replaced the node");
    value.set(<i>node</i>);
    check(shape("live") === "I:node", "an element did not replace text: " + shape("live"));
    value.set(null);
    check(cell("live").childNodes.length === 0, "null left content: " + shape("live"));
    value.set("back");
    check(shape("live") === "#text:back", "text after nothing did not show: " + shape("live"));
  } finally { dispose(); }
}

export async function observeControl(host) {
  await statusBranches(host);
  eachRows(host);
  showBranches(host);
  refusals(host);
  soleChildren(host);
  return true;
}
