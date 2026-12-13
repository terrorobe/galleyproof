import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync, readFileSync, realpathSync, statSync } from "node:fs";
import { createConnection } from "node:net";
import { homedir } from "node:os";
import { basename, dirname, isAbsolute, join, resolve } from "node:path";
import type {
  ReviewOperation,
  ReviewState,
  SessionIdentity,
  ViewerDirtyState,
  ViewerRequest,
} from "./protocol.ts";
import { isRecord, parseReviewState, protocolVersion } from "./protocol.ts";

export interface ViewerConfiguration {
  profile: string;
  socketPath: string;
  application: string;
  profileName?: string;
}

export function viewerConfiguration(
  environment = process.env,
  home = homedir(),
): ViewerConfiguration {
  let profileValue = environment.GALLEY_PROFILE;
  let application = environment.GALLEY_APP;
  if (profileValue === undefined && application === undefined) {
    const config = environment.GALLEY_CONFIG;
    const path =
      config ??
      resolve(
        environment.PI_CODING_AGENT_DIR ?? resolve(home, ".pi/agent"),
        "galley.json",
      );
    if (config !== undefined || existsSync(path)) {
      if (statSync(path).size > 16 * 1024)
        throw new Error("Galley Proof configuration is too large.");
      const value: unknown = JSON.parse(readFileSync(path, "utf8"));
      if (
        !isRecord(value) ||
        typeof value.application !== "string" ||
        typeof value.profile !== "string" ||
        Object.keys(value).some(
          (key) => !["application", "profile"].includes(key),
        )
      ) {
        throw new Error(
          "Galley Proof configuration requires only application and profile strings.",
        );
      }
      application = value.application;
      profileValue = value.profile === "default" ? "" : value.profile;
    }
  }
  const profileName = profileValue || undefined;
  if (profileName && !/^[a-zA-Z0-9_-]{1,40}$/.test(profileName))
    throw new Error("Invalid GALLEY_PROFILE.");
  if (
    (profileName && !application) ||
    (application && profileValue === undefined)
  )
    throw new Error(
      "Configure GALLEY_APP and GALLEY_PROFILE together (empty profile selects production).",
    );
  if (application !== undefined && (!application || !isAbsolute(application)))
    throw new Error("GALLEY_APP must be absolute.");
  return {
    profile: profileName ?? "default",
    profileName,
    socketPath: resolve(
      home,
      "Library/Application Support",
      profileName ? `Galley Proof-${profileName}` : "Galley Proof",
      "control.sock",
    ),
    application: application ?? resolve(home, "Applications/Galley Proof.app"),
  };
}

export class ViewerError extends Error {
  readonly kind: "offline" | "unavailable" | "incompatible" | "rejected";
  constructor(kind: ViewerError["kind"], message: string) {
    super(message);
    this.kind = kind;
  }
}

export class ViewerTimeout extends ViewerError {
  constructor(milliseconds: number) {
    super("unavailable", `No response within ${milliseconds} ms.`);
  }
}

function isFilePath(value: unknown): value is string {
  return (
    typeof value === "string" && isAbsolute(value) && !value.includes("\u0000")
  );
}

export function isViewerOfflineConnectionError(error: unknown): boolean {
  const code = (error as NodeJS.ErrnoException | undefined)?.code;
  return code === "ENOENT" || code === "ECONNREFUSED";
}

export function readViewerResponse(
  request: ViewerRequest,
  signal: AbortSignal | undefined,
  socketPath: string,
  timeoutMilliseconds = 1000,
): Promise<unknown> {
  if (signal?.aborted) return Promise.reject(signal.reason);
  return new Promise((resolveRequest, rejectRequest) => {
    let settled = false;
    const finish = (result: unknown, failed = false) => {
      if (settled) return;
      settled = true;
      clearTimeout(timeout);
      signal?.removeEventListener("abort", abort);
      socket.destroy();
      if (failed) rejectRequest(result);
      else resolveRequest(result);
    };
    const abort = () => finish(signal?.reason, true);
    const socket = createConnection(socketPath);
    const timeout = setTimeout(
      () => finish(new ViewerTimeout(timeoutMilliseconds), true),
      timeoutMilliseconds,
    );
    let response = "";
    signal?.addEventListener("abort", abort, { once: true });
    if (signal?.aborted) return abort();
    socket.setEncoding("utf8");
    socket.on("connect", () => socket.write(`${JSON.stringify(request)}\n`));
    socket.on("data", (chunk) => {
      response += chunk;
      // Feedback can be larger than tab metadata, but an unbounded peer is not trusted.
      if (Buffer.byteLength(response) > 8 * 1024 * 1024)
        return finish(
          new ViewerError("unavailable", "Response exceeds 8 MiB."),
          true,
        );
      const newline = response.indexOf("\n");
      if (newline === -1) return;
      try {
        finish(JSON.parse(response.slice(0, newline)));
      } catch {
        finish(new ViewerError("unavailable", "Invalid JSON response."), true);
      }
    });
    socket.on("error", (error: NodeJS.ErrnoException) =>
      finish(
        isViewerOfflineConnectionError(error)
          ? new ViewerError("offline", "Galley Proof is not running.")
          : new ViewerError(
              "unavailable",
              `Socket error: ${error.code ?? "unknown"}.`,
            ),
        true,
      ),
    );
    socket.on("end", () =>
      finish(
        new ViewerError(
          "unavailable",
          "Socket closed before a complete response.",
        ),
        true,
      ),
    );
  });
}

export interface ViewerTransport {
  profile: string;
  request(
    request: ViewerRequest,
    signal?: AbortSignal,
  ): Promise<Record<string, unknown>>;
  review(
    session: SessionIdentity,
    operation: ReviewOperation,
    signal?: AbortSignal,
    requestID?: string,
  ): Promise<ReviewState>;
  send(request: ViewerRequest, signal?: AbortSignal): Promise<boolean>;
  queryDirty(path: string, signal?: AbortSignal): Promise<ViewerDirtyState>;
  queryOpenTabsDirty(signal?: AbortSignal): Promise<ViewerDirtyState>;
  startViewer(signal?: AbortSignal): Promise<void>;
}

export function configuredViewerTransport(
  environment = process.env,
): ViewerTransport {
  try {
    return createViewerTransport(viewerConfiguration(environment));
  } catch (error) {
    // Do not fail extension loading: that would silently remove the file safety gates.
    const reject = async (): Promise<never> => {
      throw error;
    };
    return {
      profile: "invalid-configuration",
      request: reject,
      review: reject,
      startViewer: reject,
      send: async () => false,
      queryDirty: reject,
      queryOpenTabsDirty: reject,
    };
  }
}

export function createViewerTransport(
  config: ViewerConfiguration,
): ViewerTransport {
  function validate(response: unknown): Record<string, unknown> {
    if (!isRecord(response))
      throw new ViewerError(
        "unavailable",
        "Galley Proof did not return a valid response.",
      );
    if (
      response.protocolVersion !== protocolVersion ||
      response.profile !== config.profile
    )
      throw new ViewerError(
        "incompatible",
        `Galley Proof must use protocol ${protocolVersion} and profile ${config.profile}.`,
      );
    if (response.ok !== true || response.running !== true)
      throw new ViewerError(
        "rejected",
        typeof response.error === "string"
          ? response.error
          : "Galley Proof rejected the operation.",
      );
    return response;
  }
  function raw(request: ViewerRequest, signal?: AbortSignal) {
    const operation = request.review;
    const resolvesGit =
      request.command === "review" &&
      ((operation?.action === "claim" && operation.checkout !== undefined) ||
        (operation?.action === "stage" &&
          operation.checkpoint.comparison !== undefined));
    // Native checkout discovery and ref resolution can wait for a 30-second Git subprocess.
    return readViewerResponse(
      request,
      signal,
      config.socketPath,
      resolvesGit ? 35_000 : undefined,
    );
  }
  async function request(request: ViewerRequest, signal?: AbortSignal) {
    signal?.throwIfAborted();
    // Probe before every mutation, not just once per runtime: the socket owner can change.
    if (!["list", "checkDirty"].includes(request.command))
      validate(await raw({ command: "list", listDetail: "probe" }, signal));
    signal?.throwIfAborted();
    const response = validate(
      await raw({ ...request, protocolVersion }, signal),
    );
    signal?.throwIfAborted();
    return response;
  }
  // No viewer on first contact is safe; losing it after a timeout or listing is not.
  async function guardRequest(
    request: ViewerRequest,
    firstContact: boolean,
    signal?: AbortSignal,
  ) {
    const envelope = { ...request, protocolVersion };
    for (let retry = false; ; retry = true) {
      try {
        return validate(
          await readViewerResponse(
            envelope,
            signal,
            config.socketPath,
            retry ? 3000 : undefined,
          ),
        );
      } catch (error) {
        signal?.throwIfAborted();
        if (!retry && error instanceof ViewerTimeout) continue;
        if (
          !retry &&
          firstContact &&
          error instanceof ViewerError &&
          error.kind === "offline"
        )
          return undefined;
        const attempt = retry ? " retry (first attempt timed out)" : "";
        throw new ViewerError(
          "unavailable",
          `${request.command}${attempt}: ${error instanceof Error ? error.message : "Unknown failure."}`,
        );
      }
    }
  }
  async function checkDirty(
    path: string,
    firstContact: boolean,
    signal?: AbortSignal,
  ): Promise<ViewerDirtyState> {
    const live = await guardRequest(
      { command: "checkDirty", path },
      firstContact,
      signal,
    );
    if (!live) return "offline";
    return live.dirty === true
      ? "dirty"
      : live.dirty === false
        ? "clean"
        : "unsupported";
  }
  async function tabs(signal?: AbortSignal) {
    // Older viewers ignore listDetail and return their complete inventory instead.
    const response = await guardRequest(
      { command: "list", listDetail: "paths" },
      true,
      signal,
    );
    if (!response) return;
    if (
      !Array.isArray(response.tabs) ||
      !response.tabs.every((tab) => isRecord(tab) && isFilePath(tab.path))
    )
      throw new ViewerError(
        "unavailable",
        "list: Galley Proof omitted open tabs.",
      );
    return response.tabs as { path: string }[];
  }
  return {
    profile: config.profile,
    request,
    async review(session, review, signal, requestID = randomUUID()) {
      const envelope = {
        command: "review",
        sessionID: session.id,
        clientID: session.clientID,
        requestID,
        review,
      };
      for (let attempt = 0; ; attempt++) {
        try {
          return parseReviewState((await request(envelope, signal)).review);
        } catch (error) {
          signal?.throwIfAborted();
          if (
            attempt > 0 ||
            !(error instanceof ViewerError) ||
            !["offline", "unavailable"].includes(error.kind)
          )
            throw error;
        }
      }
    },
    async send(envelope, signal) {
      try {
        await request(envelope, signal);
        return true;
      } catch {
        return false;
      }
    },
    async queryDirty(path, signal) {
      if (!isFilePath(path))
        throw new ViewerError(
          "unavailable",
          "checkDirty requires an absolute file path.",
        );
      return checkDirty(canonicalFilePath(path), true, signal);
    },
    async queryOpenTabsDirty(signal) {
      const openTabs = await tabs(signal);
      if (!openTabs) return "offline";
      for (const tab of openTabs) {
        const state = await checkDirty(tab.path, false, signal);
        if (state !== "clean") return state;
      }
      return "clean";
    },
    startViewer: (signal) =>
      new Promise((resolveStart, rejectStart) => {
        if (signal?.aborted) return rejectStart(signal.reason);
        const child = spawn(
          "/usr/bin/open",
          [
            "-g",
            "-a",
            config.application,
            "--env",
            `GALLEY_PROFILE=${config.profileName ?? ""}`,
          ],
          { stdio: "ignore", signal, timeout: 5000 },
        );
        child.once("error", rejectStart);
        child.once("exit", (code) =>
          code === 0
            ? resolveStart()
            : rejectStart(new Error("Could not start Galley Proof.")),
        );
      }),
  };
}

export function canonicalFilePath(path: string): string {
  try {
    return realpathSync.native(path);
  } catch {
    try {
      return join(realpathSync.native(dirname(path)), basename(path));
    } catch {
      return path;
    }
  }
}

export function delay(
  milliseconds: number,
  signal?: AbortSignal,
): Promise<void> {
  return new Promise((resolveDelay, rejectDelay) => {
    if (signal?.aborted) return rejectDelay(signal.reason);
    const finish = () => {
      signal?.removeEventListener("abort", abort);
      resolveDelay();
    };
    const abort = () => {
      clearTimeout(timeout);
      rejectDelay(signal?.reason);
    };
    const timeout = setTimeout(finish, milliseconds);
    signal?.addEventListener("abort", abort, { once: true });
  });
}
