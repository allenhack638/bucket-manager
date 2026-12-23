import { confirm } from "@tauri-apps/plugin-dialog";
import { api } from "./api";

/**
 * Asks an OK/Cancel question and waits for the answer.
 *
 * Do not use window.confirm: the dialog plugin replaces it with an async
 * version that returns a Promise, so `if (!window.confirm(...))` never waited
 * and a cancelled delete went ahead anyway.
 */
export async function confirmAction(message: string, title: string, okLabel: string) {
  // The UI tests answer here instead of in a native dialog (test mode only).
  // If that call fails, ask normally rather than silently doing nothing.
  let scripted: boolean | null = null;
  try {
    scripted = await api.testDialogConfirm(message);
  } catch {
    scripted = null;
  }
  if (scripted !== null) return scripted;
  return confirm(message, { title, kind: "warning", okLabel, cancelLabel: "Cancel" });
}
