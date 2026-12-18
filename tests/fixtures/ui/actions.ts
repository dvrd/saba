import { countSlowly, renameNote } from "saba/actions";

// Server actions as a page calls them: a result value for every outcome, the
// caller the server identified, field errors from a refusal, and an action
// that runs on an offload lane.
export async function verifyActions(): Promise<boolean> {
  const renamed = await renameNote({ title: "Plan" });
  if (renamed.status !== "ok" || renamed.data.title !== "Plan!" || renamed.data.caller !== "operator") {
    throw new Error("renameNote answered " + JSON.stringify(renamed));
  }
  const refused = await renameNote({ title: "" });
  if (refused.status !== "rejected" || refused.httpStatus !== 422 || refused.code !== "invalid" ||
      refused.fields?.title !== "Give the note a title") {
    throw new Error("an empty title answered " + JSON.stringify(refused));
  }
  const counted = await countSlowly({ from: 41 });
  if (counted.status !== "ok" || counted.data.next !== 42) {
    throw new Error("countSlowly answered " + JSON.stringify(counted));
  }
  if (renameNote.url !== "/__saba/actions/renameNote" || renameNote.actionName !== "renameNote") {
    throw new Error("renameNote does not carry its URL");
  }
  return true;
}
