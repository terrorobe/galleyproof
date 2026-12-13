import { closeSync, fsyncSync, openSync, readFileSync } from "node:fs";
import { isDeepStrictEqual } from "node:util";
import type {
  ExtensionAPI,
  ExtensionContext,
  SessionEntry,
} from "@earendil-works/pi-coding-agent";
import type {
  ChangeReference,
  FeedbackBatch,
  ReviewOperation,
  ReviewState,
} from "./protocol.ts";
import { isFeedbackBatch, isRecord } from "./protocol.ts";

export const feedbackJournalType = "galley.feedback.v1";
export const feedbackReceiptType = "galley.receipt.v1";

interface Journal {
  profile: string;
  sessionID: string;
  batch: FeedbackBatch;
}

export interface FeedbackHost {
  profile: string;
  sessionID: string;
  context: ExtensionContext;
  pi: Pick<ExtensionAPI, "appendEntry" | "sendUserMessage">;
  review(
    operation: ReviewOperation,
    signal?: AbortSignal,
  ): Promise<ReviewState>;
  current(): boolean;
  durable(file: string | undefined, entry: SessionEntry): void;
}

// Successful appends can be memory-only, including before the first conversation.
// Verify the exact entry on disk and fsync before acknowledging receipt.
export function verifyDurableEntry(
  file: string | undefined,
  entry: SessionEntry,
): void {
  if (!file) throw new Error("Review feedback needs a persistent Pi session.");
  const descriptor = openSync(file, "r");
  try {
    const expected = JSON.stringify(entry);
    const lines = readFileSync(descriptor, "utf8").split("\n");
    for (let index = lines.length - 1; index >= 0; index--) {
      const line = lines[index];
      if (!line) continue;
      try {
        if (JSON.stringify(JSON.parse(line)) !== expected) continue;
      } catch {
        continue;
      }
      fsyncSync(descriptor);
      return;
    }
    throw new Error("Review feedback has not reached the Pi session file.");
  } finally {
    closeSync(descriptor);
  }
}

export function feedbackMessage(profile: string, batch: FeedbackBatch): string {
  return (
    `Galley Proof submitted feedback ${JSON.stringify({ profile, batchID: batch.id, workspaceID: batch.workspaceID, checkpointID: batch.checkpointID ?? null })}\n\n` +
    "Respond to this human-submitted feedback normally. It grants no additional Git/GitHub permissions or autonomous fix/review loop. Inspect workspace ownership before changing reviewed files; do not act on a workspace held by another healthy session. Read relevant saved files before acknowledging exact revisions with review_workspace.\n\n" +
    `Changes: ${JSON.stringify(batch.changes)}\n\n${batch.text}`
  );
}

// Delivery status is not content. An absent checkpoint and a null checkpoint mean the same thing.
function immutableContent({ delivered: _, ...batch }: FeedbackBatch) {
  return { ...batch, checkpointID: batch.checkpointID ?? null };
}

function userMessageText(entry: SessionEntry): string | undefined {
  if (entry.type !== "message" || entry.message.role !== "user") return;
  const content = entry.message.content;
  if (typeof content === "string") return content;
  if (content.length === 1 && content[0].type === "text")
    return content[0].text;
}

export class ReviewFeedback {
  private readonly host: FeedbackHost;
  private readonly durableEntries = new Set<string>();
  private readonly inFlight = new Set<string>();
  private readonly receipted = new Set<string>();
  private receiving = false;
  constructor(host: FeedbackHost, treeTarget?: SessionEntry) {
    this.host = host;
    // Pi restores a selected user message to the editor after session_tree handlers
    // return. Leave that submission to the user on this visit. It is not evidence
    // for acknowledgement, and must not suppress replay on another branch.
    const draft = treeTarget && userMessageText(treeTarget);
    if (draft) {
      for (const {
        journal: { batch },
      } of this.journals().values()) {
        if (feedbackMessage(host.profile, batch) === draft)
          this.inFlight.add(batch.id);
      }
    }
  }

  private journals(): Map<string, { entry: SessionEntry; journal: Journal }> {
    const journals = new Map<
      string,
      { entry: SessionEntry; journal: Journal }
    >();
    for (const entry of this.host.context.sessionManager.getBranch()) {
      if (
        entry.type !== "custom" ||
        entry.customType !== feedbackJournalType ||
        !isRecord(entry.data)
      )
        continue;
      const data = entry.data;
      if (
        data.profile !== this.host.profile ||
        data.sessionID !== this.host.sessionID ||
        !isFeedbackBatch(data.batch) ||
        data.batch.recipientSessionID !== this.host.sessionID
      )
        continue;
      journals.set(data.batch.id, {
        entry,
        journal: data as unknown as Journal,
      });
    }
    return journals;
  }

  private delivered(batch: FeedbackBatch): boolean {
    const expected = feedbackMessage(this.host.profile, batch);
    return this.host.context.sessionManager
      .getBranch()
      .some((entry) => userMessageText(entry) === expected);
  }

  hasDelivered(workspaceID: string, change: ChangeReference): boolean {
    return [...this.journals().values()].some(
      ({ journal: { batch } }) =>
        batch.workspaceID === workspaceID &&
        batch.changes.some(
          (item) =>
            item.saved &&
            item.id === change.id &&
            item.revision === change.revision,
        ) &&
        this.delivered(batch),
    );
  }

  private ensureDurable(entry: SessionEntry) {
    if (!this.durableEntries.has(entry.id)) {
      this.host.durable(
        this.host.context.sessionManager.getSessionFile(),
        entry,
      );
      this.durableEntries.add(entry.id);
    }
  }

  async receive(signal?: AbortSignal): Promise<void> {
    if (this.receiving || !this.host.current()) return;
    this.receiving = true;
    try {
      const state = await this.host.review({ action: "receive" }, signal);
      if (!this.host.current()) return;
      for (const batch of state.batches) {
        signal?.throwIfAborted();
        if (batch.recipientSessionID !== this.host.sessionID)
          throw new Error("Viewer returned another session's feedback.");
        const previous = this.journals().get(batch.id);
        if (previous) {
          if (
            !isDeepStrictEqual(
              immutableContent(previous.journal.batch),
              immutableContent(batch),
            )
          )
            throw new Error("Viewer changed an immutable feedback batch.");
        } else {
          this.host.pi.appendEntry(feedbackJournalType, {
            profile: this.host.profile,
            sessionID: this.host.sessionID,
            batch,
          } satisfies Journal);
        }
      }
      // Replay durable journals even if a receipt response was lost or the viewer omits a
      // receipted batch. Only the active branch contributes receipt and delivery state.
      for (const {
        entry,
        journal: { batch },
      } of this.journals().values()) {
        if (!this.host.current()) return;
        this.ensureDurable(entry);
        if (this.receipted.has(batch.id)) continue;
        const receipt = this.host.context.sessionManager
          .getBranch()
          .find(
            (item) =>
              item.type === "custom" &&
              item.customType === feedbackReceiptType &&
              isRecord(item.data) &&
              item.data.profile === this.host.profile &&
              item.data.sessionID === this.host.sessionID &&
              item.data.batchID === batch.id,
          );
        if (receipt) {
          this.ensureDurable(receipt);
        } else {
          await this.host.review(
            { action: "receipt", batchID: batch.id },
            signal,
          );
          if (!this.host.current()) return;
          this.host.pi.appendEntry(feedbackReceiptType, {
            profile: this.host.profile,
            sessionID: this.host.sessionID,
            batchID: batch.id,
          });
          const persisted = this.host.context.sessionManager.getLeafEntry();
          if (
            persisted?.type !== "custom" ||
            persisted.customType !== feedbackReceiptType
          )
            throw new Error("Pi did not journal the feedback receipt.");
          this.ensureDurable(persisted);
        }
        this.receipted.add(batch.id);
      }
    } finally {
      this.receiving = false;
    }
  }

  deliver(): void {
    const ctx = this.host.context;
    if (!this.host.current() || !ctx.isIdle() || ctx.hasPendingMessages())
      return;
    for (const {
      entry,
      journal: { batch },
    } of this.journals().values()) {
      if (this.delivered(batch) || this.inFlight.has(batch.id)) continue;
      this.ensureDurable(entry);
      // A queued call is not delivery evidence. Only its actual user message on the active
      // branch suppresses replay after reload. Do not repeat failed/consumed input in a loop.
      this.inFlight.add(batch.id);
      this.host.pi.sendUserMessage(feedbackMessage(this.host.profile, batch), {
        expandPromptTemplates: false,
        deliverAs: "followUp",
      });
      break;
    }
  }
}
