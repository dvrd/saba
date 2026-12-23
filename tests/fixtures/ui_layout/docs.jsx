export const title = "Docs";

export default function Docs(props) {
  return <section id="docs"><h1>Docs</h1><p id="params">{JSON.stringify(props.params)}</p></section>;
}
