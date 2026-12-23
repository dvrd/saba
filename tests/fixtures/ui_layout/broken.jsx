export const title = "Broken";

const refuse = () => { throw new Error("broken-in-place"); };

// Fails only where a layout shows it in place: the document must recover.
export default function Broken() {
  globalThis.moved && refuse();
  return <section id="broken"><h1>Broken</h1></section>;
}
