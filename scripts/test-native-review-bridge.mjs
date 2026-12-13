// Invoked only by the invisible native integration test; never launches an application.
import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { appendFileSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  feedbackJournalType,
  feedbackMessage,
  feedbackReceiptType,
  ReviewFeedback,
  verifyDurableEntry,
} from "../PiExtension/feedback.ts";
import { ReviewManagement } from "../PiExtension/management.ts";
import { createViewerTransport } from "../PiExtension/transport.ts";

const [socketPath, draftPath, cwd] = process.argv.slice(2);
const transport = createViewerTransport({
  profile: "default",
  socketPath,
  application: "/unused.app",
});
const session = { id: "wire-session", clientID: "wire-client", cwd };
const send = (operation) => transport.review(session, operation);
const waitFor = async (operation, predicate) => {
  for (let attempt = 0; attempt < 160; attempt++) {
    const response = await send(operation);
    if (predicate(response)) return response;
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
  throw new Error(`Native bridge timed out: ${operation.action}`);
};
await send({ action: "heartbeat", interactive: true, cwd });
const {
  workspaces: [workspace],
} = await send({ action: "claim", title: "Wire issue review" });
assert.equal(workspace.root ?? null, null);
const owned = { workspaceID: workspace.id, epoch: workspace.epoch };
await send({
  action: "stage",
  ...owned,
  checkpoint: {
    id: "wire-first",
    drafts: [{ path: draftPath, role: "body" }],
    selected: draftPath,
  },
});
await send({ action: "publish", ...owned, checkpointID: "wire-first" });
await waitFor(
  { action: "state", workspaceID: workspace.id },
  (result) => result.workspaces[0].displayedCheckpointID === "wire-first",
);
const receiveBatch = async () =>
  (await waitFor({ action: "receive" }, (result) => result.batches.length > 0))
    .batches[0];
const document = await receiveBatch();
const saved = createHash("sha256")
  .update(readFileSync(draftPath))
  .digest("hex");
assert.equal(document.changes[0].revision, saved);
// A direct read of a saved document can be acknowledged before Pi receives its batch.
await send({
  action: "acknowledge",
  ...owned,
  changes: [{ id: document.changes[0].id, revision: saved }],
});

// Synthetic active Pi branch, reopened from disk. Exercise the real fsync check and poll order.
const file = join(cwd, "pi-branch.jsonl");
writeFileSync(file, "");
const branch = () =>
  readFileSync(file, "utf8")
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line));
const confirmedReceipts = [];
function append(entry) {
  const row = {
    id: randomUUID(),
    parentId: branch().at(-1)?.id ?? null,
    timestamp: new Date().toISOString(),
    ...entry,
  };
  appendFileSync(file, `${JSON.stringify(row)}\n`);
}
function receiver(failMarker = false) {
  return new ReviewFeedback({
    profile: transport.profile,
    sessionID: session.id,
    context: {
      sessionManager: {
        getBranch: branch,
        getLeafEntry: () => branch().at(-1),
        getSessionFile: () => file,
      },
      isIdle: () => true,
      hasPendingMessages: () => false,
    },
    pi: {
      appendEntry(customType, data) {
        if (failMarker && customType === feedbackReceiptType)
          throw new Error("injected receipt-marker append failure");
        append({ type: "custom", customType, data });
      },
      sendUserMessage(content) {
        append({
          type: "message",
          message: { role: "user", content, timestamp: Date.now() },
        });
      },
    },
    async review(operation) {
      const result = await send(operation);
      if (operation.action === "receipt")
        confirmedReceipts.push(operation.batchID);
      return result;
    },
    current: () => true,
    durable: verifyDurableEntry,
  });
}
async function poll(feedback) {
  await feedback.receive();
  feedback.deliver();
}
await assert.rejects(
  poll(receiver(true)),
  /injected receipt-marker append failure/,
);
assert.deepEqual(confirmedReceipts, [document.id]);
assert.deepEqual(
  branch().map((entry) => entry.customType),
  [feedbackJournalType],
);
assert.deepEqual(branch()[0].data.batch, document);
const batch = await receiveBatch(); // The native fixture queued this only after pruning the first.
assert.match(batch.text, /Human question from the native fixture/);
assert.equal(batch.recipientSessionID, session.id);
assert.notEqual(batch.id, document.id);

const other = { ...session, id: "other-session", clientID: "other-client" };
await transport.review(other, { action: "heartbeat", interactive: true, cwd });
const foreignInbox = await transport.review(other, { action: "receive" });
assert.deepEqual(foreignInbox.batches, []);
await assert.rejects(
  transport.review(other, { action: "receipt", batchID: document.id }),
  /No submitted batch/,
);
await assert.rejects(
  send({ action: "receipt", batchID: "unknown" }),
  /No submitted batch/,
);

await send({ action: "disconnect" });
session.clientID = "restarted-client";
await send({ action: "heartbeat", interactive: true, cwd });
const restarted = receiver();
await poll(restarted);
await poll(restarted);
await poll(receiver()); // The actual branch messages suppress delivery after another reload.
assert.deepEqual(confirmedReceipts, [document.id, document.id, batch.id]);
const custom = (type) => branch().filter((entry) => entry.customType === type);
const journals = custom(feedbackJournalType).map((entry) => entry.data.batch);
assert.deepEqual(journals, [document, batch]);
assert.deepEqual(
  custom(feedbackReceiptType).map((entry) => entry.data.batchID),
  [document.id, batch.id],
);
const messages = branch().filter((entry) => entry.type === "message");
assert.deepEqual(
  messages.map((entry) => entry.message.content),
  journals.map((item) => feedbackMessage(transport.profile, item)),
);
const stale = { id: batch.changes[0].id, revision: "stale" };
assert.ok(restarted.hasDelivered(workspace.id, batch.changes[0]));
assert.ok(!restarted.hasDelivered(workspace.id, stale));

const reclaimed = await send({ action: "claim", workspaceID: workspace.id });
owned.epoch = reclaimed.workspaces[0].epoch;
await send({
  action: "stage",
  ...owned,
  checkpoint: { id: "wire-next", title: "Wire acknowledged" },
});
await send({ action: "publish", ...owned, checkpointID: "wire-next" });
const pending = await send({ action: "state", workspaceID: workspace.id });
assert.equal(pending.workspaces[0].displayedCheckpointID, "wire-first");
assert.match(pending.workspaces[0].blockedReason, /process the submitted feedback/);
await assert.rejects(
  send({ action: "acknowledge", ...owned, changes: [stale] }),
  /Only exact saved revisions/,
);
await send({
  action: "acknowledge",
  ...owned,
  changes: batch.changes.map(({ id, revision }) => ({ id, revision })),
});
await waitFor(
  { action: "state", workspaceID: workspace.id },
  (result) => result.workspaces[0].displayedCheckpointID === "wire-next",
);
// Close one presented workspace through Pi's management path while a refresh is staged.
const management = new ReviewManagement({
  sessionID: session.id,
  cwd,
  newID: randomUUID,
  review: (operation, signal, requestID) =>
    transport.review(session, operation, signal, requestID),
  ensureViewer: async () => {},
  heartbeat: () => send({ action: "heartbeat", interactive: true, cwd }),
});
const second = await management.execute({
  action: "present",
  title: "Finished review",
});
const workspaceID = second.workspaces[0].id;
await management.settled(false);
await waitFor(
  { action: "state", workspaceID },
  (result) => result.workspaces[0].isOpen,
);
const staged = await management.execute({
  action: "present",
  workspaceID,
  title: "Pending refresh",
});
const revealed = await management.execute({ action: "reveal", workspaceID });
assert.equal(revealed.workspaces[0].title, "Finished review");
assert.equal(
  revealed.workspaces[0].pendingCheckpointID,
  staged.workspaces[0].pendingCheckpointID,
);
const closed = await management.execute({ action: "close", workspaceID });
assert.equal(closed.workspaces[0].isOpen, false);
await management.settled(false); // The canceled refresh must not publish after close.
assert.equal(
  (await send({ action: "state", workspaceID })).workspaces[0].isOpen,
  false,
);
assert.equal(
  (await send({ action: "state", workspaceID: workspace.id })).workspaces[0]
    .isOpen,
  true,
);
await send({ action: "disconnect" });
console.log("native review wire OK");
