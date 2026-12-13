import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import { homedir } from "node:os";
import { basename, resolve } from "node:path";
import type {
  ExtensionAPI,
  ExtensionContext,
} from "@earendil-works/pi-coding-agent";
import type { ViewerDirtyState } from "./protocol.ts";
import { canonicalFilePath } from "./transport.ts";

interface FileSnapshot {
  path: string;
  fingerprint?: string | null;
}

export interface FileGuardDependencies {
  queryDirty(path: string, signal?: AbortSignal): Promise<ViewerDirtyState>;
  queryOpenTabsDirty(signal?: AbortSignal): Promise<ViewerDirtyState>;
  fingerprintFile(path: string, signal?: AbortSignal): Promise<string>;
  delay(milliseconds: number, signal?: AbortSignal): Promise<void>;
}

export const fingerprintFile = async (path: string, signal?: AbortSignal) =>
  createHash("sha256")
    .update(await readFile(path, { signal }))
    .digest("hex");

export function registerFileGuards(
  pi: ExtensionAPI,
  dependencies: FileGuardDependencies,
) {
  const batchSnapshots = new Map<string, FileSnapshot>();
  const preflightDirtyPaths = new Set<string>();
  let batchOnlyOffline = true;
  let batchHadDirtyWait = false;
  const unsafeWrites = new Map<string, string>();
  let lifecycle = new AbortController();

  // Only definite absence throughout the checks (including a nested tab inventory)
  // can excuse a missing fingerprint. A failed probe isn't evidence of absence.
  async function probeDirty(signal: AbortSignal, path?: string) {
    let state: ViewerDirtyState = "unavailable";
    try {
      state =
        path === undefined
          ? await dependencies.queryOpenTabsDirty(signal)
          : await dependencies.queryDirty(path, signal);
      return state;
    } finally {
      if (!signal.aborted && state !== "offline") batchOnlyOffline = false;
    }
  }

  function resetBatch() {
    batchSnapshots.clear();
    preflightDirtyPaths.clear();
    batchOnlyOffline = true;
    batchHadDirtyWait = false;
    unsafeWrites.clear();
  }
  function cancel() {
    lifecycle.abort();
    lifecycle = new AbortController();
    resetBatch();
  }
  pi.on("session_start", cancel);
  pi.on("session_shutdown", cancel);
  pi.on("session_tree", cancel);
  pi.on("message_end", async (event, ctx) => {
    if (event.message.role !== "assistant") return;
    const signal = ctx.signal
      ? AbortSignal.any([ctx.signal, lifecycle.signal])
      : lifecycle.signal;
    resetBatch();
    const calls = event.message.content.filter(
      (call) => call.type === "toolCall",
    );
    // A human Save can finish before even the first dirty probe returns.
    for (const call of calls) {
      if (!isMutatingTool(call.name)) continue;
      const path = fileToolPath(call.name, call.arguments, ctx.cwd);
      if (!path) continue;
      const snapshot: FileSnapshot = { path };
      try {
        snapshot.fingerprint = await fingerprintOrMissing(path, signal);
      } catch {
        // Keep the failed baseline; never substitute bytes from after a dirty observation.
      }
      if (signal.aborted) return;
      batchSnapshots.set(call.id, snapshot);
    }
    const siblingPaths = calls
      .filter((call) =>
        ["read", "edit", "write"].includes(call.name.split(".").at(-1) ?? ""),
      )
      .map((call) => ({
        id: call.id,
        path: fileToolPath(call.name, call.arguments, ctx.cwd),
      }));
    const unsafeSiblings = new Map<string, string>();
    if (
      siblingPaths.length > 1 &&
      calls.some((call) => call.name.split(".").at(-1) === "write")
    ) {
      for (const sibling of siblingPaths) {
        if (!sibling.path) continue;
        let state: ViewerDirtyState;
        try {
          state = await probeDirty(signal, sibling.path);
          if (state !== "clean" && state !== "offline")
            unsafeSiblings.set(sibling.id, `${sibling.path}: ${state}.`);
        } catch (error) {
          state = "unavailable";
          unsafeSiblings.set(
            sibling.id,
            `${sibling.path}: ${failureDetail(error)}`,
          );
        }
        if (signal.aborted) return;
        if (state === "dirty") {
          preflightDirtyPaths.add(sibling.path);
          preflightDirtyPaths.add(canonicalFilePath(sibling.path));
        }
      }
    }
    for (const call of calls) {
      if (call.name.split(".").at(-1) !== "write") continue;
      for (const [id, reason] of unsafeSiblings) {
        if (id === call.id) continue;
        unsafeWrites.set(call.id, reason);
        break;
      }
    }
  });

  pi.on("tool_call", async (event, ctx) => {
    const signal = ctx.signal
      ? AbortSignal.any([ctx.signal, lifecycle.signal])
      : lifecycle.signal;
    // Nested calls have no transcript siblings to inspect before a write starts.
    if (
      event.parentToolCallId &&
      event.toolName.split(".").at(-1) === "write"
    ) {
      let state: ViewerDirtyState = "unavailable";
      let detail = "";
      try {
        state = await probeDirty(signal);
      } catch (error) {
        detail = ` ${failureDetail(error)}`;
      }
      if (signal.aborted)
        return {
          block: true,
          reason: "Canceled while checking Galley Proof tabs.",
        };
      if (state !== "clean" && state !== "offline") {
        const cause =
          state === "dirty"
            ? "an open tab has unsaved edits"
            : "it could not verify all open tabs";
        return {
          block: true,
          reason: `Galley Proof blocked this nested write because ${cause}.${detail} For an independent write, use the direct write tool if available, outside codemode in its own tool turn. The target is still checked.`,
        };
      }
    }
    if (unsafeWrites.has(event.toolCallId))
      return {
        block: true,
        reason: `Another file tool in this batch targets a file with unsaved or unverifiable Galley Proof edits. ${unsafeWrites.get(event.toolCallId)} Re-read and retry this write in a new turn.`,
      };
    const toolPath = fileToolPath(event.toolName, event.input, ctx.cwd);
    if (toolPath) {
      const blocked = await waitForCleanFile(
        toolPath,
        isMutatingTool(event.toolName),
        ctx,
        signal,
        batchSnapshots.get(event.toolCallId),
      );
      if (blocked) return blocked;
    }
    if (signal.aborted)
      return { block: true, reason: "Canceled while checking Galley Proof." };
  });
  async function waitForCleanFile(
    path: string,
    mutating: boolean,
    ctx: ExtensionContext,
    signal: AbortSignal,
    batchSnapshot?: FileSnapshot,
  ): Promise<{ block: true; reason: string } | undefined> {
    const runtimeSignal = lifecycle.signal;
    let waiting = false;
    try {
      const dirtyAtPreflight =
        preflightDirtyPaths.size > 0 &&
        (preflightDirtyPaths.has(path) ||
          preflightDirtyPaths.has(canonicalFilePath(path)));
      let originalFingerprint: string | null | undefined;
      if (mutating) {
        const matchingSnapshot =
          batchSnapshot &&
          (batchSnapshot.path === path ||
            canonicalFilePath(batchSnapshot.path) === canonicalFilePath(path));
        if (
          (batchHadDirtyWait || preflightDirtyPaths.size > 0) &&
          !matchingSnapshot
        ) {
          return {
            block: true,
            reason: `Pi waited for human edits in this tool batch, but cannot verify the original ${path}. Tool did not run; re-read the file and retry.`,
          };
        }
        if (matchingSnapshot) {
          originalFingerprint = batchSnapshot.fingerprint;
        } else {
          try {
            originalFingerprint = await fingerprintOrMissing(path, signal);
          } catch {
            // An absent viewer on first contact doesn't require a disk baseline.
            signal.throwIfAborted();
          }
        }
      }
      let state = await probeDirty(signal, path);
      signal.throwIfAborted();
      if (state === "dirty") batchHadDirtyWait = true;
      if (mutating && originalFingerprint === undefined) {
        if (state === "offline" && batchOnlyOffline) return;
        return {
          block: true,
          reason: `Could not snapshot ${path} before checking human edits. Tool did not run; re-read the file and retry.`,
        };
      }
      if (state === "dirty") {
        waiting = true;
        if (ctx.hasUI) {
          ctx.ui?.notify(
            `Waiting for edits to ${path} to be saved or discarded in Galley Proof.`,
            "info",
          );
        }
        if (ctx.mode === "tui") {
          ctx.ui?.setStatus(
            "galley-wait",
            `Waiting for Galley Proof: ${basename(path)}`,
          );
        }
        while (state === "dirty" && !signal.aborted) {
          await dependencies.delay(300, signal);
          if (!signal.aborted) state = await probeDirty(signal, path);
        }
      }
      if (signal.aborted) {
        return {
          block: true,
          reason: `Canceled while waiting for Galley Proof: ${path}`,
        };
      }
      if (
        state === "unavailable" ||
        state === "unsupported" ||
        (state === "offline" &&
          (waiting || dirtyAtPreflight || batchHadDirtyWait))
      ) {
        return {
          block: true,
          reason:
            state === "unsupported"
              ? `Galley Proof cannot report whether ${path} has unsaved edits. Update the viewer and retry.`
              : state === "offline"
                ? `Galley Proof closed while waiting for edits to ${path}. Tool did not run; reopen the viewer and retry.`
                : `Galley Proof could not verify ${path}. Tool did not run; retry.`,
        };
      }
      if (
        mutating &&
        (dirtyAtPreflight || waiting || (batchSnapshot && batchHadDirtyWait))
      ) {
        let currentFingerprint: string | null;
        try {
          currentFingerprint = await fingerprintOrMissing(path, signal);
        } catch {
          return {
            block: true,
            reason: signal.aborted
              ? `Canceled while waiting for Galley Proof: ${path}`
              : `Could not verify ${path} after human edits. Tool did not run; re-read the file and retry.`,
          };
        }
        if (originalFingerprint !== currentFingerprint) {
          return {
            block: true,
            reason: `The file changed while Pi waited for Galley Proof: ${path}. Tool did not run; re-read the file before editing it.`,
          };
        }
      }
      // No viewer at the start, or no dirty tab for this path.
      return undefined;
    } catch (error) {
      return {
        block: true,
        reason: signal.aborted
          ? `Canceled while waiting for Galley Proof: ${path}`
          : `Galley Proof could not check unsaved edits in ${path}. ${failureDetail(error)} Tool did not run; retry.`,
      };
    } finally {
      if (waiting && ctx.mode === "tui" && !runtimeSignal.aborted) {
        try {
          ctx.ui?.setStatus("galley-wait", undefined);
        } catch {
          /* Extension may have reloaded. */
        }
      }
    }
  }

  async function fingerprintOrMissing(
    path: string,
    signal?: AbortSignal,
  ): Promise<string | null> {
    try {
      return await dependencies.fingerprintFile(path, signal);
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === "ENOENT") return null;
      throw error;
    }
  }
}

function failureDetail(error: unknown): string {
  return error instanceof Error ? error.message : "Unknown viewer error.";
}

export function isMutatingTool(toolName: string): boolean {
  const name = toolName.split(".").at(-1);
  return name === "write" || name === "edit";
}

export function fileToolPath(
  toolName: string,
  input: unknown,
  cwd: string,
): string | undefined {
  const name = toolName.split(".").at(-1);
  if (name !== "read" && name !== "edit" && name !== "write") return;
  return resolveToolPath(input, cwd);
}

function resolveToolPath(input: unknown, cwd: string): string | undefined {
  if (!input || typeof input !== "object") return;
  const value = (input as { path?: unknown }).path;
  if (typeof value !== "string" || value.length === 0) return;
  const path = value.startsWith("@") ? value.slice(1) : value;
  if (path === "~") return homedir();
  if (path.startsWith("~/")) return resolve(homedir(), path.slice(2));
  return resolve(cwd, path);
}
