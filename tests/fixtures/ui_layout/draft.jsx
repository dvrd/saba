import { onLeave, signal } from "saba";

export const title = "Draft";

// A page with unsaved text. The test turns the question on, as a dialog of
// the page or as the browser's own confirm().
export default function Draft() {
  const asked = signal(null);
  const answer = (leave) => { const resolve = asked(); asked.set(null); resolve(leave); };
  onLeave(() => {
    if (!globalThis.unsaved) return true;
    globalThis.questions = (globalThis.questions ?? 0) + 1;
    if (globalThis.unsaved === "confirm") return confirm("Leave?");
    return new Promise((resolve) => asked.set(resolve));
  });
  return <section id="draft">
    <h1>Draft</h1>
    <input id="note" aria-label="Note" />
    <p id="question" hidden={asked() === null}>
      <button id="stay" type="button" onClick={() => answer(false)}>Stay</button>
      <button id="leave" type="button" onClick={() => answer(true)}>Leave</button>
    </p>
    <a id="lower" href="#low">Lower</a>
    <div class="tall">Tall</div>
    <h2 id="low">Low</h2>
  </section>;
}
