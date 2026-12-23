import { Page, currentPath, navigating, onCleanup, run, signal } from "saba";

// The layout: a counter and a timer of its own, which a move must not touch.
export default function Desk(props) {
  const count = signal(0);
  const ticks = signal(0);
  run(() => {
    const timer = setInterval(() => ticks.set(ticks() + 1), 50);
    return () => clearInterval(timer);
  });
  // A test may name a socket for the layout to hold open.
  const live = signal(0);
  run(() => {
    if (!globalThis.liveAddress) return;
    const socket = new WebSocket(globalThis.liveAddress);
    socket.onmessage = (event) => live.set(Number(event.data));
    return () => socket.close();
  });
  const current = (path) => (currentPath() === path ? "page" : null);
  return <div class="desk">
    <nav aria-label="Modules">
      <button id="count" onClick={() => count.set(count() + 1)}>{count()}</button>
      <output id="ticks">{ticks()}</output>
      <output id="live">{live()}</output>
      <output id="busy">{navigating() ? "yes" : "no"}</output>
      <output id="where">{currentPath()}</output>
      <output id="param">{props.params.id ?? "none"}</output>
      <a id="to-home" href="/" aria-current={current("/")}>Home</a>
      <a id="to-seven" href="/items/7" aria-current={current("/items/7")}>Seven</a>
      <a id="to-eight" href="/items/8">Eight</a>
      <a id="to-part" href="/items/7#part">Part</a>
      <a id="to-private" href="/private">Private</a>
      <a id="to-broken" href="/broken">Broken</a>
      <a id="to-form" href="/form">Form</a>
      <a id="to-draft" href="/draft">Draft</a>
      <a id="to-other" href="/other">Other</a>
      <a id="to-plain" href="/plain">Plain</a>
      <a id="to-reload" href="/items/9" data-saba-reload>Reload</a>
      <a id="to-prevented" href="/items/7" onClick={(event) => event.preventDefault()}>Prevented</a>
    </nav>
    <main><Page /></main>
  </div>;
}
