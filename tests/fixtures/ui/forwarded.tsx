import { batch, mount, onCleanup, signal } from "/__saba/dom.js";

// Written in TypeScript, so the browser suite also runs a .tsx module: the
// types must leave the build without changing what the component does.
type Callback = () => string;
interface BadgeProps {
  count: number;
  callback?: Callback;
}
export interface Forwarding {
  initial: string;
  after: string;
  sameNode: boolean;
  snapshot: string | null;
  setups: number[];
  cleanups: number;
  readsAfterRemoval: number;
  connectedAfterRemoval: boolean;
  finalDetachedText: string;
  callbackIdentity: boolean;
}

export function observeForwarding(host: HTMLElement): Forwarding {
  const setups: [number, number, number] = [0, 0, 0];
  let cleanups = 0, reads = 0;
  const callback: Callback = () => "callback";
  let passedCallback: Callback | undefined;

  function Badge(props: BadgeProps) {
    setups[2]++;
    const snapshot = props.count;
    passedCallback = props.callback;
    onCleanup(() => cleanups++);
    function readCount(): number {
      reads++;
      return props.count;
    }
    return <span><output>{readCount()}</output><small>{snapshot}</small></span>;
  }
  function Forward<P extends BadgeProps>(props: P) {
    setups[1]++;
    return <Badge {...props}/>;
  }
  function Parent() {
    setups[0]++;
    const count = signal<number>(2);
    const visible = signal(true);
    return <main>
      <button id="increment" onClick={() => count.set(count() + 1)}>Increment</button>
      <button id="remove" onClick={() => batch(() => {
        visible.set(false);
        count.set(4);
      })}>Remove</button>
      {visible() && <Forward count={count()} callback={callback}/>}
    </main>;
  }

  const dispose = mount(host, Parent);
  try {
    const output = host.querySelector("output")!;
    const text = Array.from(output.childNodes).find(n => n.nodeType === Node.TEXT_NODE) as Text;
    const initial = text.data;
    host.querySelector<HTMLButtonElement>("#increment")!.click();
    const after = text.data;
    const sameNode = host.querySelector("output") === output && output.contains(text);
    const snapshot = host.querySelector("small")!.textContent;
    const beforeRemoval = reads;
    host.querySelector<HTMLButtonElement>("#remove")!.click();
    host.querySelector<HTMLButtonElement>("#increment")!.click();
    return {
      initial, after, sameNode, snapshot, setups, cleanups,
      readsAfterRemoval: reads - beforeRemoval,
      connectedAfterRemoval: output.isConnected,
      finalDetachedText: text.data,
      callbackIdentity: passedCallback === callback
    };
  } finally {
    dispose();
  }
}
