import { FieldError, signal } from "saba";
import { renameNote } from "saba/actions";

export const title = "Note";

// A form that posts to a server action: with script it is answered in place,
// and without script the server sends this page back with the messages.
export default function NotePage() {
  const saved = signal("");
  const remember = (event) => {
    if (event.detail.status === "ok") saved.set(event.detail.data.title);
  };
  return <main>
    <form action={renameNote} onResult={remember}>
      <label>Title <input name="title" /></label>
      <FieldError name="title" />
      <FieldError />
      <button>Save</button>
    </form>
    <p id="saved">{saved()}</p>
  </main>;
}
