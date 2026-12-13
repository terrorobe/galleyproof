import { isAbsolute, resolve } from "node:path";
import type { TUnsafe } from "typebox";
import type {
  ChangeReference,
  Checkpoint,
  ReviewOperation,
  ReviewState,
  WorkspaceState,
} from "./protocol.ts";

export type ReviewArguments =
  | ({ action: "present"; workspaceID?: string; checkout?: string } & Omit<
      Checkpoint,
      "id"
    >)
  | { action: "state"; workspaceID?: string }
  | { action: "acknowledge"; workspaceID: string; changes: ChangeReference[] }
  | { action: "reveal" | "release" | "close"; workspaceID: string };

const text = { type: "string", minLength: 1 };
const paths = { type: "array", items: text };
// JSON Schema is also the wire-facing tool declaration; TUnsafe supplies its static argument type.
export const reviewParameters = {
  type: "object",
  additionalProperties: false,
  required: ["action"],
  properties: {
    action: {
      type: "string",
      enum: ["present", "state", "reveal", "acknowledge", "release", "close"],
    },
    workspaceID: text,
    checkout: text,
    title: text,
    targetURL: {
      ...text,
      description:
        "Main GitHub issue or PR URL for present. Set it explicitly to bind or replace the workspace target; omit to preserve it.",
    },
    comparison: {
      type: "object",
      additionalProperties: false,
      required: ["scope"],
      properties: {
        scope: {
          type: "string",
          enum: [
            "committed",
            "staged",
            "unstaged",
            "uncommitted",
            "branchAndLocal",
            "custom",
          ],
        },
        base: text,
        target: text,
        sinceDivergence: { type: "boolean" },
        includeUntracked: { type: "boolean" },
      },
    },
    drafts: {
      type: "array",
      items: {
        type: "object",
        additionalProperties: false,
        required: ["path", "role"],
        properties: {
          path: text,
          role: { type: "string", enum: ["body", "draft"] },
        },
      },
    },
    remove: paths,
    detach: paths,
    order: paths,
    selected: text,
    focus: { type: "boolean" },
    changes: {
      type: "array",
      minItems: 1,
      items: {
        type: "object",
        additionalProperties: false,
        required: ["id", "revision"],
        properties: { id: text, revision: text },
      },
    },
  },
} as unknown as TUnsafe<ReviewArguments>;

export interface ManagementHost {
  sessionID: string;
  cwd: string;
  newID(): string;
  review(
    operation: ReviewOperation,
    signal?: AbortSignal,
    requestID?: string,
  ): Promise<ReviewState>;
  ensureViewer(signal?: AbortSignal): Promise<void>;
  heartbeat(signal?: AbortSignal): Promise<ReviewState>;
  hasDelivered(workspaceID: string, change: ChangeReference): boolean;
}

export class ReviewManagement {
  private readonly host: ManagementHost;
  private readonly pending = new Map<
    string,
    { epoch: string; checkpointID: string }
  >();
  constructor(host: ManagementHost) {
    this.host = host;
  }

  cancel() {
    this.pending.clear();
  }

  async execute(
    args: ReviewArguments,
    signal?: AbortSignal,
  ): Promise<ReviewState> {
    validateArguments(args);
    if (args.action === "state")
      return this.host.review(
        { action: "state", workspaceID: args.workspaceID },
        signal,
      );
    if (args.action === "present") {
      await this.host.ensureViewer(signal);
      const heartbeat = await this.host.heartbeat(signal);
      if (args.targetURL !== undefined && heartbeat.supportsTargetURL !== true)
        throw new Error(
          "This viewer does not support targetURL. Update Galley Proof before presenting this target.",
        );
      const claimID = this.host.newID();
      const claimed = await this.host.review(
        {
          action: "claim",
          workspaceID: args.workspaceID,
          checkout:
            args.checkout === undefined
              ? undefined
              : resolve(this.host.cwd, args.checkout),
          title: args.title,
        },
        signal,
        claimID,
      );
      const workspace = ownedWorkspace(
        claimed,
        this.host.sessionID,
        args.workspaceID,
      );
      const checkpoint: Checkpoint = { id: this.host.newID() };
      for (const key of [
        "title",
        "targetURL",
        "comparison",
        "drafts",
        "remove",
        "detach",
        "order",
        "selected",
        "focus",
      ] as const) {
        if (args[key] !== undefined)
          Object.assign(checkpoint, { [key]: args[key] });
      }
      const state = await this.host.review(
        {
          action: "stage",
          workspaceID: workspace.id,
          epoch: workspace.epoch,
          checkpoint,
        },
        signal,
      );
      const staged = ownedWorkspace(state, this.host.sessionID, workspace.id);
      if (staged.pendingCheckpointID !== checkpoint.id)
        throw new Error("Viewer did not confirm the staged checkpoint.");
      this.pending.set(workspace.id, {
        epoch: workspace.epoch,
        checkpointID: checkpoint.id,
      });
      return state;
    }
    const heartbeat = await this.host.heartbeat(signal);
    if (args.action === "reveal") {
      if (heartbeat.supportsReveal !== true)
        throw new Error(
          "This viewer does not support reveal. Update Galley Proof; do not open a substitute.",
        );
      const state = await this.host.review(
        { action: "reveal", workspaceID: args.workspaceID },
        signal,
      );
      const [revealed] = state.workspaces;
      if (
        state.workspaces.length !== 1 ||
        revealed.id !== args.workspaceID ||
        !revealed.isOpen
      )
        throw new Error("Viewer did not confirm the requested open workspace.");
      return state;
    }
    const state = await this.host.review(
      { action: "state", workspaceID: args.workspaceID },
      signal,
    );
    const existing = state.workspaces.find(
      (workspace) => workspace.id === args.workspaceID,
    );
    if (!existing || existing.ownerSessionID !== this.host.sessionID)
      throw new Error("This session does not own that workspace.");
    // A reconnect must claim: an epoch read from a session file is never an ownership credential.
    const claimed = await this.host.review(
      { action: "claim", workspaceID: args.workspaceID },
      signal,
    );
    const workspace = ownedWorkspace(
      claimed,
      this.host.sessionID,
      args.workspaceID,
    );
    if (args.action === "acknowledge") {
      for (const reference of args.changes) {
        const change = workspace.changes.find(
          (item) =>
            item.id === reference.id && item.revision === reference.revision,
        );
        // A resend can outlive its revision in workspace state. The viewer
        // validates retained references against the recipient's saved batches.
        if (
          change?.saved === false ||
          (change?.kind !== "document" &&
            !this.host.hasDelivered(workspace.id, reference))
        )
          throw new Error(
            "Acknowledge requires exact saved revisions; feedback must be delivered on the active Pi branch first.",
          );
      }
      return this.host.review(
        {
          action: "acknowledge",
          workspaceID: workspace.id,
          epoch: workspace.epoch,
          changes: args.changes,
        },
        signal,
      );
    }
    const result = await this.host.review(
      {
        action: args.action,
        workspaceID: workspace.id,
        epoch: workspace.epoch,
      },
      signal,
    );
    if (args.action === "close") {
      const closed = result.workspaces.find((item) => item.id === workspace.id);
      if (
        !closed ||
        closed.isOpen ||
        closed.ownerSessionID != null ||
        closed.pendingCheckpointID != null ||
        closed.pendingReady
      )
        throw new Error("Viewer did not confirm the workspace was closed.");
    }
    this.pending.delete(workspace.id);
    return result;
  }

  async settled(aborted: boolean, signal?: AbortSignal): Promise<void> {
    const pending = [...this.pending];
    this.pending.clear();
    if (aborted) return;
    const errors: unknown[] = [];
    for (const [workspaceID, checkpoint] of pending) {
      signal?.throwIfAborted();
      try {
        await this.host.review(
          { action: "publish", workspaceID, ...checkpoint },
          signal,
        );
      } catch (error) {
        errors.push(error);
      }
    }
    // Do not retry at an unrelated settlement. A failed publication needs another explicit present.
    if (errors.length)
      throw new AggregateError(
        errors,
        "Review publication failed; inspect state and explicitly present again.",
      );
  }
}

export function presentationStatus(workspace: WorkspaceState): string {
  if (workspace.pendingCheckpointID) {
    const phase = workspace.pendingReady
      ? "Update queued, not displayed."
      : "Update staged, not published or displayed.";
    return workspace.blockedReason
      ? `${phase} ${workspace.blockedReason}`
      : phase;
  }
  if (!workspace.isOpen) return "Workspace closed. No update pending.";
  return workspace.displayedCheckpointID
    ? "Checkpoint applied in this workspace. No update pending."
    : "Workspace open. No Pi checkpoint displayed.";
}

function ownedWorkspace(
  state: ReviewState,
  sessionID: string,
  workspaceID?: string,
): WorkspaceState & { epoch: string } {
  const candidates = state.workspaces.filter(
    (workspace) => workspaceID === undefined || workspace.id === workspaceID,
  );
  if (
    candidates.length !== 1 ||
    candidates[0].ownerSessionID !== sessionID ||
    !candidates[0].ownerActive ||
    !candidates[0].epoch
  )
    throw new Error(
      "Viewer did not return an unambiguous current workspace lease.",
    );
  return candidates[0] as WorkspaceState & { epoch: string };
}

// Parse the literal address: URL would silently normalize dot segments, backslashes and ports.
function validTargetURL(input: string): boolean {
  const match =
    /^https:\/\/([A-Za-z0-9.-]+)\/([A-Za-z0-9._-]+)\/([A-Za-z0-9._-]+)\/(?:issues|pull)\/([1-9][0-9]*)\/?$/.exec(
      input,
    );
  if (!match) return false;
  const [, host, owner, repo, number] = match;
  const hostLabel = /^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$/i;
  return (
    host.split(".").every((label) => hostLabel.test(label)) &&
    ![owner, repo].some((name) => name === "." || name === "..") &&
    Number(number) <= 2_147_483_647
  );
}

function validateArguments(args: ReviewArguments) {
  const allowed =
    args.action === "present"
      ? [
          "action",
          "workspaceID",
          "checkout",
          "title",
          "targetURL",
          "comparison",
          "drafts",
          "remove",
          "detach",
          "order",
          "selected",
          "focus",
        ]
      : args.action === "acknowledge"
        ? ["action", "workspaceID", "changes"]
        : ["action", "workspaceID"];
  if (
    !["present", "state", "reveal", "acknowledge", "release", "close"].includes(
      args.action,
    ) ||
    Object.keys(args).some((key) => !allowed.includes(key))
  )
    throw new Error("Unsupported review operation or fields.");
  if (args.action === "present") {
    if (args.workspaceID && args.checkout)
      throw new Error("Choose workspaceID or checkout, not both.");
    if (args.targetURL !== undefined && !validTargetURL(args.targetURL))
      throw new Error(
        "targetURL requires a bare HTTPS issue or pull request URL.",
      );
    for (const field of ["remove", "detach", "order"] as const) {
      const list = args[field];
      if (list && new Set(list).size !== list.length)
        throw new Error(`Duplicate attachment paths in ${field}.`);
    }
    const documentPaths = [
      ...(args.drafts ?? []).map((draft) => draft.path),
      ...(args.remove ?? []),
      ...(args.detach ?? []),
      ...(args.order ?? []),
    ];
    if (args.selected !== undefined && args.selected !== "code")
      documentPaths.push(args.selected);
    if (
      documentPaths.some(
        (path) => !isAbsolute(path) || !/\.(md|markdown)$/i.test(path),
      )
    )
      throw new Error("Review attachments must be absolute Markdown paths.");
    if ((args.drafts ?? []).filter((draft) => draft.role === "body").length > 1)
      throw new Error("A workspace may have only one body.");
  } else if (args.action !== "state" && !args.workspaceID) {
    throw new Error("workspaceID is required.");
  }
  if (args.action === "acknowledge" && !args.changes?.length)
    throw new Error("Exact changes are required.");
}
