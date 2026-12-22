import { onCleanup } from "saba";

export const title = "Home";

export default function Home() {
  onCleanup(() => { globalThis.homesLeft = (globalThis.homesLeft ?? 0) + 1; });
  return <section id="home">
    <h1>Home</h1>
    <div class="tall">Tall</div>
    <a id="deep" href="/items/8">Eight, from the end</a>
  </section>;
}
