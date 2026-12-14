import { randomUUID } from "node:crypto";
import type {
  ExtensionAPI,
  ExtensionContext,
  SessionEntry,
} from "@earendil-works/pi-coding-agent";
import { ReviewFeedback, verifyDurableEntry } from "./feedback.ts";
import type { FileGuardDependencies } from "./file-guards.ts";
import {
  fileToolPath,
  fingerprintFile,
  registerFileGuards,
} from "./file-guards.ts";
import {
  presentationStatus,
  ReviewManagement,
  reviewParameters,
} from "./management.ts";
import type {
  ReviewOperation,
  SessionIdentity,
  ViewerRequest,
} from "./protocol.ts";
import { protocolVersion } from "./protocol.ts";
import type { ViewerTransport } from "./transport.ts";
import {
  configuredViewerTransport,
  delay,
  ViewerError,
  ViewerTimeout,
} from "./transport.ts";

export type { ViewerDirtyState, ViewerRequest } from "./protocol.ts";
export { isViewerOfflineConnectionError } from "./transport.ts";

export interface ViewerIntegrationDependencies extends FileGuardDependencies {
  newID(): string;
  transport: ViewerTransport;
  send(request: ViewerRequest, signal?: AbortSignal): Promise<boolean>;
  durable: typeof verifyDurableEntry;
  every(milliseconds: number, callback: () => void): () => void;
}

interface Runtime {
  identity: SessionIdentity;
  ctx: ExtensionContext;
  controller: AbortController;
  stopTimer?: () => void;
  management?: ReviewManagement;
  feedback?: ReviewFeedback;
  heartbeatBusy: boolean;
  activityActive: boolean;
  activityGeneration: number;
}

export function createGalleyProofExtension(
  overrides: Partial<ViewerIntegrationDependencies> = {},
) {
  // Configuration is resolved on load, but sockets and timers start only with a session.
  return function galleyProofExtension(pi: ExtensionAPI) {
    const transport = overrides.transport ?? configuredViewerTransport();
    const dependencies: ViewerIntegrationDependencies = {
      transport,
      newID: randomUUID,
      send: transport.send,
      queryDirty: transport.queryDirty,
      queryOpenTabsDirty: transport.queryOpenTabsDirty,
      fingerprintFile,
      delay,
      durable: verifyDurableEntry,
      every: (milliseconds, callback) => {
        const timer = setInterval(callback, milliseconds);
        timer.unref();
        return () => clearInterval(timer);
      },
      ...overrides,
    };
    let runtime: Runtime | undefined;
    let treeTarget: SessionEntry | undefined;
    const mutations = new Map<string, { path: string; runtime: Runtime }>();

    registerFileGuards(pi, dependencies);

    function current(owner: Runtime) {
      return (
        runtime === owner &&
        !owner.controller.signal.aborted &&
        owner.ctx.sessionManager.getSessionId() === owner.identity.id
      );
    }
    function signalFor(owner: Runtime, signal?: AbortSignal) {
      return signal
        ? AbortSignal.any([signal, owner.controller.signal])
        : owner.controller.signal;
    }
    async function review(
      owner: Runtime,
      operation: ReviewOperation,
      signal?: AbortSignal,
      requestID?: string,
    ) {
      if (!current(owner))
        throw new Error("Galley Proof runtime was replaced.");
      const combined = signalFor(owner, signal);
      const result = await transport.review(
        owner.identity,
        operation,
        combined,
        requestID,
      );
      combined.throwIfAborted();
      if (!current(owner))
        throw new Error("Galley Proof runtime was replaced.");
      return result;
    }
    async function heartbeat(owner: Runtime, signal?: AbortSignal) {
      if (owner.ctx.mode !== "tui")
        throw new Error("Review management requires an interactive Pi TUI.");
      const state = await review(
        owner,
        {
          action: "heartbeat",
          interactive: true,
          cwd: owner.identity.cwd,
          sessionFile: owner.identity.file,
        },
        signal,
      );
      await register(owner, signalFor(owner, signal));
      return state;
    }
    function warn(owner: Runtime, error: unknown) {
      if (current(owner) && owner.ctx.mode === "tui")
        owner.ctx.ui.notify(
          `Galley Proof: ${error instanceof Error ? error.message : String(error)}`,
          "warning",
        );
    }
    async function sendSessionLifecycleNotification(
      owner: Runtime,
      request: ViewerRequest,
      signal = owner.controller.signal,
    ) {
      if (!current(owner)) return;
      await dependencies.send(
        {
          ...request,
          protocolVersion,
          sessionID: owner.identity.id,
          clientID: owner.identity.clientID,
        },
        signal,
      );
    }
    async function register(owner: Runtime, signal = owner.controller.signal) {
      await sendSessionLifecycleNotification(
        owner,
        {
          command: "sessionRegister",
          sessionFile: owner.identity.file,
          cwd: owner.identity.cwd,
          activityActive: owner.activityActive,
          activityGeneration: owner.activityGeneration,
        },
        signal,
      );
    }
    async function stop() {
      const previous = runtime;
      runtime = undefined;
      treeTarget = undefined;
      mutations.clear();
      if (!previous) return;
      previous.stopTimer?.();
      previous.controller.abort();
      previous.management?.cancel();
      // Separate bounded requests: all old callbacks have already been invalidated.
      if (previous.ctx.mode === "tui") {
        try {
          await transport.review(previous.identity, { action: "disconnect" });
        } catch {
          /* Lease expires if offline. */
        }
      }
      await dependencies.send({
        command: "sessionShutdown",
        protocolVersion,
        sessionID: previous.identity.id,
        clientID: previous.identity.clientID,
        activityGeneration: previous.activityGeneration,
      });
    }
    async function start(ctx: ExtensionContext, selected?: SessionEntry) {
      await stop();
      const owner: Runtime = {
        identity: {
          id: ctx.sessionManager.getSessionId(),
          file: ctx.sessionManager.getSessionFile(),
          cwd: ctx.cwd,
          clientID: dependencies.newID(),
        },
        ctx,
        controller: new AbortController(),
        heartbeatBusy: false,
        activityActive: false,
        activityGeneration: 0,
      };
      runtime = owner;
      await register(owner);
      if (!current(owner) || ctx.mode !== "tui") return;
      owner.feedback = new ReviewFeedback(
        {
          profile: transport.profile,
          sessionID: owner.identity.id,
          context: ctx,
          pi,
          review: (operation, signal) => review(owner, operation, signal),
          current: () => current(owner),
          durable: dependencies.durable,
        },
        selected,
      );
      owner.management = new ReviewManagement({
        sessionID: owner.identity.id,
        cwd: ctx.cwd,
        newID: dependencies.newID,
        review: (operation, signal, requestID) =>
          review(owner, operation, signal, requestID),
        heartbeat: (signal) => heartbeat(owner, signal),
        hasDelivered: (workspaceID, change) =>
          owner.feedback?.hasDelivered(workspaceID, change) ?? false,
        async ensureViewer(signal) {
          const combined = signalFor(owner, signal);
          try {
            await transport.request(
              { command: "list", listDetail: "probe" },
              combined,
            );
            return;
          } catch (error) {
            if (!(error instanceof ViewerError) || error.kind !== "offline")
              throw error;
          }
          combined.throwIfAborted();
          await transport.startViewer(combined);
          for (let attempt = 0; attempt < 25; attempt++) {
            await dependencies.delay(200, combined);
            try {
              await transport.request(
                { command: "list", listDetail: "probe" },
                combined,
              );
              if (!current(owner))
                throw new Error("Galley Proof runtime was replaced.");
              await register(owner);
              return;
            } catch (error) {
              if (!(error instanceof ViewerError) || error.kind !== "offline")
                throw error;
            }
          }
          throw new Error("Galley Proof did not start; no review was staged.");
        },
      });
      let transientFailures = 0;
      let failureGeneration = 0;
      let feedbackBusy = false;
      const warnedBackgroundErrors = new Set<string>();
      const resetBackgroundFailures = () => {
        transientFailures = 0;
        warnedBackgroundErrors.clear();
      };
      const backgroundFailure = (error: unknown) => {
        if (!current(owner)) return;
        failureGeneration++;
        // Suspend/resume can exhaust socket deadlines. Keep polling without notifying the TUI.
        if (error instanceof ViewerTimeout) return;
        if (error instanceof ViewerError && error.kind === "offline") {
          resetBackgroundFailures();
          return;
        }
        // Sleep/wake can interrupt a socket request or expire the heartbeat before receipt.
        // Only background polling gets this grace; tool errors and safety gates stay strict.
        const transient =
          error instanceof ViewerError &&
          (error.kind === "unavailable" ||
            (error.kind === "rejected" &&
              error.message ===
                "A current interactive heartbeat is required."));
        const key = transient ? "transient" : String(error);
        if (warnedBackgroundErrors.has(key)) return;
        if (transient && ++transientFailures < 3) return;
        warnedBackgroundErrors.add(key);
        warn(
          owner,
          transient
            ? new Error(
                `Background sync interrupted. Retrying automatically. ${error.message}`,
              )
            : error,
        );
      };
      const tick = async () => {
        if (!current(owner) || owner.heartbeatBusy) return;
        owner.heartbeatBusy = true;
        try {
          await heartbeat(owner);
          // Keep renewing during slow feedback, but never treat a skipped poll as recovery.
          const feedback = owner.feedback;
          if (!feedback || feedbackBusy) return;
          feedbackBusy = true;
          const generation = failureGeneration;
          void feedback
            .receive(owner.controller.signal)
            .then(() => {
              if (!current(owner)) return;
              feedback.deliver();
              // An older poll cannot clear a heartbeat failure that happened while it ran.
              if (generation === failureGeneration) resetBackgroundFailures();
            })
            .catch(backgroundFailure)
            .finally(() => {
              feedbackBusy = false;
            });
        } catch (error) {
          backgroundFailure(error);
        } finally {
          owner.heartbeatBusy = false;
        }
      };
      owner.stopTimer = dependencies.every(5000, () => {
        void tick();
      });
      await tick();
    }

    // A trusted local UI can navigate open reviews without receiving the viewer's
    // client identity, draft contents, feedback, or a general control capability.
    pi.events.on("galley:open-reviews", (accept) => {
      const owner = runtime;
      if (typeof accept !== "function" || !owner?.management || !current(owner))
        return;
      const management = owner.management;
      const list = async () => {
        const state = await management.execute(
          { action: "state" },
          owner.controller.signal,
        );
        return state.workspaces
          .filter((w) => w.isOpen && w.ownerSessionID === owner.identity.id)
          .map(({ id, title }) => ({ id, title }));
      };
      accept({
        sessionID: owner.identity.id,
        list,
        async reveal(id: string) {
          if (!(await list()).some((w) => w.id === id))
            throw new Error("This review is no longer open for this session.");
          await management.execute(
            { action: "reveal", workspaceID: id },
            owner.controller.signal,
          );
        },
      });
    });

    pi.on("session_start", async (_event, ctx) => start(ctx));
    pi.on("session_before_tree", (event, ctx) => {
      treeTarget = ctx.sessionManager.getEntry(event.preparation.targetId);
    });
    pi.on("session_tree", async (_event, ctx) => start(ctx, treeTarget));
    pi.on("session_shutdown", stop);
    pi.on("agent_start", async () => {
      const owner = runtime;
      if (!owner || owner.activityActive) return;
      owner.activityActive = true;
      owner.activityGeneration++;
      await register(owner);
      await sendSessionLifecycleNotification(owner, {
        command: "sessionActivityStart",
        activityGeneration: owner.activityGeneration,
      });
    });
    pi.on("agent_settled", async (event) => {
      const owner = runtime;
      if (!owner) return;
      if (owner.activityActive) {
        owner.activityActive = false;
        await sendSessionLifecycleNotification(owner, {
          command: "sessionActivitySettled",
          activityGeneration: owner.activityGeneration,
        });
      }
      if (!current(owner)) return;
      try {
        await owner.management?.settled(event.aborted, owner.controller.signal);
      } catch (error) {
        warn(owner, error);
      }
      // Feedback is delivered by the idle poll, not from this notification-only hook.
    });

    pi.registerTool({
      name: "review_workspace",
      label: "Review workspace",
      executionMode: "sequential",
      description: [
        "Manage code and Markdown review workspaces in an interactive Pi TUI. Ordinary writes do not open reviews. No Git/GitHub mutations or automatic fix/review loops.",
        'Inspect one workspace with {"action":"state","workspaceID":"<id>"}. Omit workspaceID to list workspaces.',
        "For present, use checkout to start a code review or a title without checkout to start a document-only review. Update an existing review with its workspaceID. Never pass both checkout and workspaceID.",
        "present stages a meaningful checkpoint for publication when the agent settles. A staged or queued update is not displayed. For completed code changes, supply the intended comparison explicitly, preferably custom with exact base/target commits. Omitting comparison retains the existing view.",
        "Omitted attachment lists retain drafts. remove closes attachments, never files; detach returns them to standalone windows.",
        "For acknowledge, pass only action, workspaceID and changes with the exact id and revision of each human change you read and processed. Never acknowledge merely to clear an update blocker.",
        "For reveal, release and close, pass only action and workspaceID. reveal focuses the open review without claiming or presenting it. release gives up ownership and leaves the review open. Use close for a finished review owned by this session. If blocked, report the reason; never clear human work just to close.",
      ].join(" "),
      promptGuidelines: [
        "Use review_workspace with the original workspaceID for the same review. If its lease expired, re-present the intended update there from the owning session. Report any remaining blocker and stop; ask before opening a standalone file, another workspace, or another Git worktree to show the same review.",
        'Omit unused review_workspace fields rather than sending empty lists or placeholders. On "Unsupported review operation or fields.", check the actual arguments for that action before retrying.',
        'After renaming an attached draft, call review_workspace with action "state" and the original workspaceID. Galley Proof follows verified renames. Include the old path in remove only if the workspace still lists it in drafts.',
      ],
      parameters: reviewParameters,
      outputSchema: {
        type: "object",
        required: ["workspaces"],
        additionalProperties: false,
        properties: {
          workspaces: { type: "array", items: { type: "object" } },
          publication: { type: "string" },
        },
      },
      annotations: { destructiveHint: false, openWorldHint: false },
      async execute(_id, args, signal, _onUpdate, ctx) {
        const owner = runtime;
        if (
          !owner ||
          !current(owner) ||
          ctx.mode !== "tui" ||
          !owner.management
        )
          throw new Error(
            "Review management requires the active interactive Pi TUI.",
          );
        const result = await owner.management.execute(
          args,
          signalFor(owner, signal),
        );
        const state = {
          workspaces: result.workspaces.map((workspace) => ({
            status: `${args.action === "reveal" ? "Revealed the existing workspace. " : ""}${presentationStatus(workspace)}`,
            ...workspace,
          })),
          ...(args.action === "present"
            ? { publication: "staged; publish at agent_settled" }
            : {}),
        };
        const text = JSON.stringify(state);
        return {
          content: [{ type: "text", text }],
          structuredContent: JSON.parse(text),
          details: state,
        };
      },
    });

    pi.on("tool_call", (event, ctx) => {
      const owner = runtime;
      if (
        !owner ||
        !current(owner) ||
        !["write", "edit", "functions.write", "functions.edit"].includes(
          event.toolName,
        )
      )
        return;
      const path = fileToolPath(event.toolName, event.input, ctx.cwd);
      if (path && /\.(md|markdown)$/i.test(path))
        mutations.set(event.toolCallId, { path, runtime: owner });
    });
    pi.on("tool_result", async (event) => {
      const mutation = mutations.get(event.toolCallId);
      mutations.delete(event.toolCallId);
      if (!mutation || event.isError || !current(mutation.runtime)) return;
      const owner = mutation.runtime;
      try {
        const revision = await dependencies.fingerprintFile(
          mutation.path,
          owner.controller.signal,
        );
        if (!current(owner)) return;
        await review(owner, {
          action: "written",
          path: mutation.path,
          revision,
        });
      } catch {
        /* Receipt failure cannot undo a successful file write or acknowledge a human edit. */
      }
    });
  };
}

export default createGalleyProofExtension();
