import { effect, signal } from "saba";
import { get } from "saba/http";

export const title = "Item";

export default function Item(props) {
  const name = signal("");
  // Its address is already its own while it is built.
  const path = location.pathname;
  effect(() => {
    get(`/api/items/${props.params.id}`).then((result) => name.set(result.status === "ok" ? result.data.name : result.status));
  });
  return <section id="item">
    <h1>Item {props.params.id}</h1>
    <p id="name">{name()}</p>
    <p id="built-at">{path}</p>
    <p id="data">{props.data.unit}</p>
    <a id="within" href="#end">Within</a>
    <div class="tall">Tall</div>
    <h2 id="part">Part</h2>
    <div class="tall">Tall</div>
    <h2 id="end">End</h2>
    <div class="tall">Tall</div>
  </section>;
}
