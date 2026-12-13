export const protocolVersion = 3;

export interface SessionIdentity {
  id: string;
  file?: string;
  cwd: string;
  clientID: string;
}

export interface ChangeReference {
  id: string;
  revision: string;
}

export interface ReviewChange extends ChangeReference {
  kind: string;
  path?: string;
  saved: boolean;
  submitted?: boolean;
  acknowledged?: boolean;
}

export interface Attachment {
  path: string;
  role: "body" | "draft";
}

export interface Comparison {
  scope:
    | "committed"
    | "staged"
    | "unstaged"
    | "uncommitted"
    | "branchAndLocal"
    | "custom";
  base?: string;
  target?: string;
  sinceDivergence?: boolean;
  includeUntracked?: boolean;
}

export interface Checkpoint {
  id: string;
  title?: string;
  targetURL?: string;
  comparison?: Comparison;
  drafts?: Attachment[];
  remove?: string[];
  detach?: string[];
  order?: string[];
  selected?: string;
  focus?: boolean;
}

export interface WorkspaceState {
  id: string;
  title: string;
  root?: string | null;
  epoch?: string;
  ownerSessionID?: string | null;
  ownerActive: boolean;
  isOpen: boolean;
  drafts: Attachment[];
  displayedCheckpointID?: string | null;
  pendingCheckpointID?: string | null;
  pendingReady: boolean;
  blockedReason?: string | null;
  changes: ReviewChange[];
}

export interface FeedbackBatch {
  id: string;
  workspaceID: string;
  recipientSessionID: string;
  checkpointID?: string | null;
  createdAt: string;
  changes: ReviewChange[];
  text: string;
  delivered: boolean;
}

export interface ReviewState {
  supportsTargetURL?: boolean;
  supportsReveal?: boolean;
  workspaces: WorkspaceState[];
  batches: FeedbackBatch[];
}

export type ReviewOperation =
  | {
      action: "heartbeat";
      interactive: true;
      sessionFile?: string;
      cwd: string;
    }
  | { action: "claim"; workspaceID?: string; checkout?: string; title?: string }
  | { action: "state"; workspaceID?: string }
  | { action: "reveal"; workspaceID: string }
  | {
      action: "stage";
      workspaceID: string;
      epoch: string;
      checkpoint: Checkpoint;
    }
  | {
      action: "publish";
      workspaceID: string;
      epoch: string;
      checkpointID: string;
    }
  | {
      action: "acknowledge";
      workspaceID: string;
      epoch: string;
      changes: ChangeReference[];
    }
  | { action: "written"; path: string; revision: string }
  | { action: "receive" }
  | { action: "receipt"; batchID: string }
  | { action: "release" | "close"; workspaceID: string; epoch: string }
  | { action: "disconnect" };

export interface ViewerRequest {
  command: string;
  listDetail?: "probe" | "paths";
  path?: string;
  sessionID?: string;
  sessionFile?: string;
  cwd?: string;
  protocolVersion?: number;
  clientID?: string;
  requestID?: string;
  activityGeneration?: number;
  activityActive?: boolean;
  review?: ReviewOperation;
}

export type ViewerDirtyState =
  | "offline"
  | "clean"
  | "dirty"
  | "unsupported"
  | "unavailable";

export function isRecord(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

export function isChange(value: unknown): value is ReviewChange {
  return (
    isRecord(value) &&
    typeof value.id === "string" &&
    value.id.length > 0 &&
    typeof value.revision === "string" &&
    value.revision.length > 0 &&
    typeof value.kind === "string" &&
    value.kind.length > 0 &&
    typeof value.saved === "boolean" &&
    (value.path === undefined || typeof value.path === "string")
  );
}

export function isFeedbackBatch(value: unknown): value is FeedbackBatch {
  return (
    isRecord(value) &&
    typeof value.id === "string" &&
    value.id.length > 0 &&
    typeof value.workspaceID === "string" &&
    typeof value.recipientSessionID === "string" &&
    typeof value.createdAt === "string" &&
    typeof value.text === "string" &&
    typeof value.delivered === "boolean" &&
    Array.isArray(value.changes) &&
    value.changes.every(isChange)
  );
}

export function parseReviewState(value: unknown): ReviewState {
  if (!isRecord(value)) throw new Error("Viewer omitted review state.");
  const workspaces = value.workspaces === undefined ? [] : value.workspaces;
  const batches = value.batches === undefined ? [] : value.batches;
  if (
    !Array.isArray(workspaces) ||
    !Array.isArray(batches) ||
    !batches.every(isFeedbackBatch) ||
    !workspaces.every(
      (workspace) =>
        isRecord(workspace) &&
        typeof workspace.id === "string" &&
        typeof workspace.title === "string" &&
        typeof workspace.ownerActive === "boolean" &&
        typeof workspace.isOpen === "boolean" &&
        typeof workspace.pendingReady === "boolean" &&
        (workspace.epoch === undefined ||
          typeof workspace.epoch === "string") &&
        Array.isArray(workspace.drafts) &&
        workspace.drafts.every(
          (draft) =>
            isRecord(draft) &&
            typeof draft.path === "string" &&
            (draft.role === "body" || draft.role === "draft"),
        ) &&
        Array.isArray(workspace.changes) &&
        workspace.changes.every(isChange),
    )
  ) {
    throw new Error("Viewer returned malformed review state.");
  }
  return {
    workspaces: workspaces as WorkspaceState[],
    batches,
    ...(value.supportsTargetURL === true ? { supportsTargetURL: true } : {}),
    ...(value.supportsReveal === true ? { supportsReveal: true } : {}),
  };
}
