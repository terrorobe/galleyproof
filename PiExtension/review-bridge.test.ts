import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { pathToFileURL } from "node:url";
import type {
  ExtensionContext,
  SessionEntry,
} from "@earendil-works/pi-coding-agent";
import {
  feedbackJournalType,
  feedbackMessage,
  feedbackReceiptType,
  ReviewFeedback,
  verifyDurableEntry,
} from "./feedback.ts";
import type { ViewerIntegrationDependencies } from "./galley.ts";
import { createGalleyProofExtension } from "./galley.ts";
import type { ReviewArguments } from "./management.ts";
import type {
  FeedbackBatch,
  ReviewOperation,
  ReviewState,
  SessionIdentity,
  ViewerRequest,
  WorkspaceState,
} from "./protocol.ts";
import { parseReviewState } from "./protocol.ts";
import { installedPiModule } from "./test/installed-pi.ts";
import {
  configuredViewerTransport,
  createViewerTransport,
  ViewerError,
  ViewerTimeout,
  viewerConfiguration,
} from "./transport.ts";

const empty = (): ReviewState => ({ workspaces: [], batches: [] });
const flush = () => new Promise<void>((done) => setImmediate(done));
const batch = (
  id = "batch-1",
  recipientSessionID = "session-1",
): FeedbackBatch => ({
  id,
  workspaceID: "workspace-1",
  recipientSessionID,
  checkpointID: "checkpoint-0",
  createdAt: "2026-10-25T00:00:00Z",
  changes: [
    { id: "note-1", revision: "revision-1", kind: "annotation", saved: true },
  ],
  text: "Please explain this behavior, not an automatic fix.",
  delivered: false,
});
const workspace = (): WorkspaceState => ({
  id: "workspace-1",
  title: "Review",
  epoch: "epoch-1",
  ownerSessionID: "session-1",
  ownerActive: true,
  isOpen: false,
  drafts: [],
  changes: [],
  pendingReady: false,
});

type Tool = {
  name: string;
  execute(
    id: string,
    args: ReviewArguments,
    signal: AbortSignal | undefined,
    update: undefined,
    ctx: ExtensionContext,
  ): Promise<unknown>;
};
function harness(
  options: {
    mode?: "tui" | "rpc" | "json" | "print";
    branch?: SessionEntry[];
    review?: (
      operation: ReviewOperation,
      session: SessionIdentity,
      signal?: AbortSignal,
    ) => Promise<ReviewState>;
    dependencies?: Partial<ViewerIntegrationDependencies>;
  } = {},
) {
  const handlers = new Map<
    string,
    ((event: unknown, context: ExtensionContext) => unknown)[]
  >();
  const requests: ViewerRequest[] = [];
  const operations: ReviewOperation[] = [];
  const identities: SessionIdentity[] = [];
  const messages: string[] = [];
  const notifications: string[] = [];
  const timers = new Set<() => void>();
  let branch = options.branch ?? [];
  let nextID = 0;
  let tool: Tool | undefined;
  let idle = true;
  let pending = false;
  let viewerStarts = 0;
  let state = workspace();
  const ctx = {
    cwd: "/tmp/project",
    mode: options.mode ?? "tui",
    hasUI: true,
    isIdle: () => idle,
    hasPendingMessages: () => pending,
    ui: { notify: (text: string) => notifications.push(text), setStatus() {} },
    sessionManager: {
      getSessionId: () => "session-1",
      getSessionFile: () => "/tmp/session-1.jsonl",
      getBranch: () => branch,
      getEntry: (id: string) => branch.find((entry) => entry.id === id),
      getLeafEntry: () => branch.at(-1),
      getEntries: () => {
        throw new Error("Must not read abandoned branches.");
      },
    },
  } as unknown as ExtensionContext;
  const append = (entry: object) => {
    branch.push({
      id: `entry-${++nextID}`,
      parentId: branch.at(-1)?.id ?? null,
      timestamp: "now",
      ...entry,
    } as SessionEntry);
  };
  const extension = createGalleyProofExtension({
    transport: {
      profile: "default",
      request: async () => ({
        ok: true,
        running: true,
        profile: "default",
        protocolVersion: 3,
      }),
      async review(session, operation, signal) {
        operations.push(operation);
        identities.push(session);
        if (options.review) return options.review(operation, session, signal);
        if (operation.action === "heartbeat")
          return { ...empty(), supportsTargetURL: true, supportsReveal: true };
        if (operation.action === "claim" || operation.action === "state")
          return { workspaces: [state], batches: [] };
        if (operation.action === "stage")
          state = { ...state, pendingCheckpointID: operation.checkpoint.id };
        if (operation.action === "publish")
          state = {
            ...state,
            pendingReady: true,
            displayedCheckpointID: operation.checkpointID,
          };
        if (
          ["stage", "publish", "release", "acknowledge"].includes(
            operation.action,
          )
        )
          return { workspaces: [state], batches: [] };
        return empty();
      },
      async send(request) {
        requests.push(request);
        return true;
      },
      queryDirty: async () => "clean",
      queryOpenTabsDirty: async () => "clean",
      async startViewer() {
        viewerStarts++;
      },
    },
    newID: () => `id-${++nextID}`,
    durable: () => {},
    every(milliseconds, callback) {
      assert.equal(milliseconds, 5000);
      timers.add(callback);
      return () => {
        timers.delete(callback);
      };
    },
    ...options.dependencies,
  });
  const channels = new Map<string, (data: unknown) => void>();
  extension({
    events: {
      on: (key: string, fn: (data: unknown) => void) => channels.set(key, fn),
    },
    on(
      event: string,
      handler: (event: unknown, context: ExtensionContext) => unknown,
    ) {
      handlers.set(event, [...(handlers.get(event) ?? []), handler]);
    },
    registerTool(value: Tool) {
      tool = value;
    },
    appendEntry(customType: string, data: unknown) {
      append({ type: "custom", customType, data });
    },
    sendUserMessage(message: string, options: { deliverAs?: string }) {
      assert.equal(options.deliverAs, "followUp");
      messages.push(message);
    },
  } as never);
  return {
    ctx,
    channels,
    operations,
    requests,
    identities,
    messages,
    notifications,
    timers,
    get branch() {
      return branch;
    },
    set branch(value) {
      branch = value;
    },
    get viewerStarts() {
      return viewerStarts;
    },
    get definition() {
      assert.ok(tool);
      return tool;
    },
    set idle(value: boolean) {
      idle = value;
    },
    set pending(value: boolean) {
      pending = value;
    },
    delivered(message = messages.at(-1)) {
      assert.ok(message);
      append({
        type: "message",
        message: { role: "user", content: message, timestamp: 1 },
      });
    },
    async emit(event: string, payload: unknown = {}) {
      for (const handler of handlers.get(event) ?? []) {
        const result = await handler(payload, ctx);
        if (result && typeof result === "object" && "block" in result)
          return result;
      }
    },
    async tick() {
      for (const callback of timers) callback();
      await flush();
      await flush();
    },
    async run(args: ReviewArguments, signal?: AbortSignal) {
      assert.ok(tool);
      return tool.execute("tool-1", args, signal, undefined, ctx);
    },
    async start() {
      await this.emit("session_start");
      await flush();
    },
    async stop() {
      await this.emit("session_shutdown");
      await flush();
    },
  };
}

test("local navigation lists only owned open reviews and rechecks them before reveal", async () => {
  const target = { ...workspace(), isOpen: true };
  const h = harness({
    review: async (op) => {
      if (op.action === "heartbeat")
        return { ...empty(), supportsReveal: true };
      if (op.action === "reveal") return { ...empty(), workspaces: [target] };
      if (op.action !== "state") return empty();
      return {
        ...empty(),
        workspaces: [
          target,
          { ...target, id: "closed", isOpen: false },
          { ...target, id: "other", ownerSessionID: "another" },
        ],
      };
    },
  });
  await h.emit("session_start");
  type Navigation = {
    list(): Promise<unknown>;
    reveal(id: string): Promise<void>;
  };
  const navigate = h.channels.get("galley:open-reviews");
  assert.ok(navigate);
  const nav = await new Promise<Navigation>((resolve) => navigate(resolve));
  assert.deepEqual(await nav.list(), [{ id: target.id, title: target.title }]);
  await nav.reveal(target.id);
  target.isOpen = false;
  await assert.rejects(nav.reveal(target.id), /no longer open/);
  assert.deepEqual(
    h.operations.filter((op) => op.action === "reveal"),
    [{ action: "reveal", workspaceID: target.id }],
  );
  await h.emit("session_shutdown");
  await assert.rejects(nav.list());
});

test("profile and application configuration is paired and rejects ambiguous routing", () => {
  const production = viewerConfiguration({}, "/home/test");
  assert.equal(production.profile, "default");
  assert.equal(
    production.socketPath,
    "/home/test/Library/Application Support/Galley Proof/control.sock",
  );
  const preview = viewerConfiguration(
    { GALLEY_PROFILE: "preview-abc", GALLEY_APP: "/tmp/Preview.app" },
    "/home/test",
  );
  assert.equal(preview.profile, "preview-abc");
  assert.match(preview.socketPath, /Galley Proof-preview-abc\/control.sock$/);
  assert.throws(
    () => viewerConfiguration({ GALLEY_PROFILE: "preview" }),
    /together/,
  );
  assert.throws(
    () => viewerConfiguration({ GALLEY_APP: "/tmp/Preview.app" }),
    /together/,
  );
  assert.throws(
    () =>
      viewerConfiguration({
        GALLEY_PROFILE: "../escape",
        GALLEY_APP: "/tmp/Preview.app",
      }),
    /Invalid/,
  );
});

test("personal configuration routes the application and profile together", () => {
  const directory = mkdtempSync(join(tmpdir(), "galley-config-"));
  const path = join(directory, "galley.json");
  try {
    writeFileSync(
      path,
      JSON.stringify({
        application: "/tmp/Preview.app",
        profile: "preview-test",
      }),
    );
    const configuration = viewerConfiguration(
      { PI_CODING_AGENT_DIR: directory },
      "/home/test",
    );
    assert.equal(configuration.application, "/tmp/Preview.app");
    assert.equal(configuration.profile, "preview-test");
    assert.match(
      configuration.socketPath,
      /Galley Proof-preview-test\/control.sock$/,
    );
    assert.equal(
      viewerConfiguration({
        GALLEY_CONFIG: path,
        GALLEY_APP: "/tmp/Other.app",
        GALLEY_PROFILE: "other",
      }).profile,
      "other",
    );
    writeFileSync(path, JSON.stringify({ application: "/tmp/Preview.app" }));
    assert.throws(
      () => viewerConfiguration({ GALLEY_CONFIG: path }),
      /application and profile/,
    );
    writeFileSync(
      path,
      JSON.stringify({ application: "", profile: "default" }),
    );
    assert.throws(
      () => viewerConfiguration({ GALLEY_CONFIG: path }),
      /absolute/,
    );
    writeFileSync(path, "bad json");
    assert.throws(() => viewerConfiguration({ GALLEY_CONFIG: path }));
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("invalid configuration keeps editor guards and explicit management fail-closed", async () => {
  const transport = configuredViewerTransport({
    GALLEY_PROFILE: "preview-without-app",
  });
  const h = harness({ dependencies: { transport } });
  await h.start();
  const result = await h.emit("tool_call", {
    toolName: "write",
    toolCallId: "write",
    input: { path: "/tmp/draft.md" },
  });
  assert.ok(
    result && typeof result === "object" && "block" in result && result.block,
  );
  assert.match(String("reason" in result && result.reason), /together/);
  await assert.rejects(h.run({ action: "state" }), /together/);
  await h.stop();
});

test("transport probes profile/protocol before any mutation and retries stable IDs", async () => {
  const directory = mkdtempSync(join(tmpdir(), "galley-wire-"));
  const path = join(directory, "control.sock");
  const requests: ViewerRequest[] = [];
  let profile = "wrong";
  let protocol = 3;
  let drop = true;
  const server = createServer((connection) =>
    connection.once("data", (buffer) => {
      const request = JSON.parse(buffer.toString()) as ViewerRequest;
      requests.push(request);
      if (request.command === "review" && drop) {
        drop = false;
        connection.end();
        return;
      }
      connection.end(
        `${JSON.stringify({ protocolVersion: protocol, profile, ok: true, running: true, review: {}, tabs: [] })}\n`,
      );
    }),
  );
  try {
    await new Promise<void>((done) => server.listen(path, done));
    const transport = createViewerTransport({
      profile: "preview",
      socketPath: path,
      application: "/tmp/Preview.app",
    });
    const session = { id: "session", clientID: "client", cwd: "/tmp" };
    await assert.rejects(
      transport.review(session, {
        action: "heartbeat",
        interactive: true,
        cwd: "/tmp",
      }),
      /profile preview/,
    );
    assert.deepEqual(
      requests.map((request) => request.command),
      ["list"],
    );
    profile = "preview";
    protocol = 2;
    await assert.rejects(
      transport.review(session, { action: "receive" }),
      /protocol 3/,
    );
    assert.equal(
      requests.filter((request) => request.command === "review").length,
      0,
    );
    protocol = 3;
    assert.deepEqual(
      await transport.review(
        session,
        { action: "claim", title: "Docs" },
        undefined,
        "stable",
      ),
      empty(),
    );
    const claims = requests.filter((request) => request.command === "review");
    assert.equal(claims.length, 2);
    assert.ok(
      claims.every(
        (request) =>
          request.requestID === "stable" &&
          request.protocolVersion === 3 &&
          request.clientID === "client" &&
          request.sessionID === "session",
      ),
    );
  } finally {
    await new Promise<void>((done) => server.close(() => done()));
    rmSync(directory, { recursive: true, force: true });
  }
});

test("missing review arrays are empty but malformed state fails closed", () => {
  assert.deepEqual(parseReviewState({}), empty());
  assert.equal(
    parseReviewState({ supportsTargetURL: true }).supportsTargetURL,
    true,
  );
  assert.throws(() => parseReviewState(undefined));
  assert.throws(() => parseReviewState({ workspaces: [{}] }));
  assert.throws(() =>
    parseReviewState({ batches: [{ ...batch(), recipientSessionID: null }] }),
  );
});

test("idle interactive TUI heartbeats retain ownership without opening or claiming", async () => {
  const h = harness();
  await h.start();
  for (let index = 0; index < 6; index++) await h.tick();
  assert.ok(
    h.operations.filter((operation) => operation.action === "heartbeat")
      .length > 5,
  );
  assert.ok(
    h.operations.every(
      (operation) =>
        operation.action === "heartbeat" || operation.action === "receive",
    ),
  );
  assert.equal(h.viewerStarts, 0);
  await h.stop();
  assert.equal(h.timers.size, 0);
  assert.equal(h.operations.at(-1)?.action, "disconnect");
});

test("brief background interruptions recover quietly without claiming or publishing", async () => {
  let failure: "heartbeat" | "receive" | undefined;
  const h = harness({
    review: async (operation) => {
      if (operation.action === failure)
        throw failure === "heartbeat"
          ? new ViewerError(
              "unavailable",
              "Galley Proof did not return a valid response.",
            )
          : new ViewerError(
              "rejected",
              "A current interactive heartbeat is required.",
            );
      return empty();
    },
  });
  try {
    await h.start();
    // Repeat sleep/wake interruptions with a healthy poll between them.
    for (let wake = 0; wake < 3; wake++) {
      failure = "heartbeat";
      await h.tick();
      failure = "receive";
      await h.tick();
      failure = undefined;
      await h.tick();
    }
    assert.deepEqual(h.notifications, []);
    assert.ok(
      h.operations.every(
        (operation) =>
          operation.action === "heartbeat" || operation.action === "receive",
      ),
    );
    assert.equal(h.viewerStarts, 0);
  } finally {
    await h.stop();
  }
});

test("persistent alternating background failures warn once until a complete recovery", async () => {
  let failure: "heartbeat" | "receive" | undefined;
  const h = harness({
    review: async (operation) => {
      if (operation.action === failure)
        throw failure === "heartbeat"
          ? new ViewerError(
              "unavailable",
              "Galley Proof did not return a valid response.",
            )
          : new ViewerError(
              "rejected",
              "A current interactive heartbeat is required.",
            );
      return empty();
    },
  });
  try {
    await h.start();
    for (let outage = 0; outage < 2; outage++) {
      const before = h.notifications.length;
      for (let attempt = 0; attempt < 8; attempt++) {
        failure = attempt % 2 === 0 ? "heartbeat" : "receive";
        await h.tick();
        assert.equal(h.notifications.length, before + (attempt < 2 ? 0 : 1));
      }
      assert.match(h.notifications.at(-1) ?? "", /Retrying automatically/);
      failure = undefined;
      await h.tick();
    }
  } finally {
    await h.stop();
  }
});

test("healthy heartbeats cannot hide persistent feedback receipt failures", async () => {
  let rejectReceipt = true;
  const h = harness({
    review: async (operation) => {
      if (operation.action === "receipt" && rejectReceipt)
        throw new ViewerError(
          "rejected",
          "A current interactive heartbeat is required.",
        );
      return {
        workspaces: [],
        batches: operation.action === "receive" ? [batch()] : [],
      };
    },
  });
  try {
    await h.start();
    assert.deepEqual(h.notifications, []);
    for (let attempt = 0; attempt < 5; attempt++) await h.tick();
    assert.equal(h.notifications.length, 1);
    assert.deepEqual(h.messages, []);
    assert.equal(
      h.branch.filter(
        (entry) =>
          entry.type === "custom" && entry.customType === feedbackJournalType,
      ).length,
      1,
    );
    rejectReceipt = false;
    await h.tick();
    h.delivered();
    await h.tick();
    assert.equal(h.messages.length, 1);
    assert.ok(
      !h.operations.some((operation) => operation.action === "acknowledge"),
    );
  } finally {
    await h.stop();
  }
});

test("slow feedback completion cannot clear a newer heartbeat failure", async () => {
  let finish: ((state: ReviewState) => void) | undefined;
  let failHeartbeat = false;
  const h = harness({
    review: async (operation) => {
      if (operation.action === "heartbeat" && failHeartbeat)
        throw new ViewerError(
          "unavailable",
          "Galley Proof did not return a valid response.",
        );
      if (operation.action === "receive")
        return new Promise((done) => {
          finish = done;
        });
      return empty();
    },
  });
  try {
    await h.start();
    assert.ok(finish);
    failHeartbeat = true;
    await h.tick();
    finish(empty());
    await flush();
    await h.tick();
    assert.deepEqual(h.notifications, []);
    await h.tick();
    assert.equal(h.notifications.length, 1);
  } finally {
    await h.stop();
  }
});

test("skipping an in-flight feedback poll is not recovery", async () => {
  let finish: ((state: ReviewState) => void) | undefined;
  let failHeartbeat = false;
  const h = harness({
    review: async (operation) => {
      if (operation.action === "heartbeat" && failHeartbeat)
        throw new ViewerError(
          "unavailable",
          "Galley Proof did not return a valid response.",
        );
      if (operation.action === "receive")
        return new Promise((done) => {
          finish = done;
        });
      return empty();
    },
  });
  try {
    await h.start();
    failHeartbeat = true;
    await h.tick();
    failHeartbeat = false;
    await h.tick();
    failHeartbeat = true;
    await h.tick();
    assert.deepEqual(h.notifications, []);
    await h.tick();
    assert.equal(h.notifications.length, 1);
    assert.equal(
      h.operations.filter((operation) => operation.action === "receive").length,
      1,
    );
  } finally {
    await h.stop();
    finish?.(empty());
    await flush();
  }
});

test("background contract and persistence failures warn immediately without alternating spam", async () => {
  const errors = [
    new ViewerError(
      "incompatible",
      "Galley Proof must use protocol 3 and profile default.",
    ),
    new ViewerError(
      "rejected",
      "This session already has a healthy interactive runtime.",
    ),
    new Error("Review feedback has not reached the Pi session file."),
  ];
  let failure: Error | undefined;
  const h = harness({
    review: async () => {
      if (failure) throw failure;
      return empty();
    },
  });
  try {
    await h.start();
    for (let outage = 0; outage < 2; outage++) {
      const before = h.notifications.length;
      for (const [index, error] of errors.entries()) {
        failure = error;
        await h.tick();
        assert.equal(h.notifications.length, before + index + 1);
        assert.equal(h.notifications.at(-1), `Galley Proof: ${error.message}`);
      }
      for (const error of errors) {
        failure = error;
        await h.tick();
      }
      assert.equal(h.notifications.length, before + errors.length);
      failure = undefined;
      await h.tick();
    }
  } finally {
    await h.stop();
  }
});

test("an offline viewer is silent and does not count toward a new interruption", async () => {
  let failure: ViewerError | undefined;
  const unavailable = new ViewerError(
    "unavailable",
    "Galley Proof did not return a valid response.",
  );
  const h = harness({
    review: async () => {
      if (failure) throw failure;
      return empty();
    },
  });
  try {
    await h.start();
    failure = unavailable;
    await h.tick();
    await h.tick();
    failure = new ViewerError("offline", "Galley Proof is not running.");
    for (let attempt = 0; attempt < 5; attempt++) await h.tick();
    failure = unavailable;
    await h.tick();
    await h.tick();
    assert.deepEqual(h.notifications, []);
    await h.tick();
    assert.equal(h.notifications.length, 1);
    assert.equal(h.viewerStarts, 0);
  } finally {
    await h.stop();
  }
});

test("background socket timeouts stay silent while explicit operations report them", async () => {
  const error = new ViewerTimeout(1000);
  let stall: "receive" | "all" | undefined;
  const h = harness({
    review: async (operation) => {
      if (stall === "all" || operation.action === stall) throw error;
      return empty();
    },
  });
  try {
    await h.start();
    for (const phase of ["receive", "all"] as const) {
      stall = phase;
      for (let attempt = 0; attempt < 4; attempt++) await h.tick();
    }
    assert.deepEqual(h.notifications, []);
    await assert.rejects(
      h.run({ action: "state" }),
      (caught) => caught === error,
    );
    await assert.rejects(
      h.run({ action: "present", title: "Review" }),
      (caught) => caught === error,
    );
    assert.ok(!h.operations.some((operation) => operation.action === "claim"));
    stall = undefined;
    await h.tick();
    assert.equal(h.operations.at(-1)?.action, "receive");
  } finally {
    await h.stop();
  }
});

test("heartbeat registrations recover dropped activity edges without publishing or acknowledging", async () => {
  const delivered: ViewerRequest[] = [];
  let drop = false;
  let healthy = true;
  const h = harness({
    review: async (operation) => {
      if (operation.action === "heartbeat" && !healthy)
        throw new Error("Heartbeat unavailable");
      return empty();
    },
    dependencies: {
      async send(request) {
        if (drop) return false;
        delivered.push(request);
        return true;
      },
    },
  });
  try {
    await h.start();
    assert.deepEqual(
      delivered.map((request) => [
        request.activityActive,
        request.activityGeneration,
      ]),
      [
        [false, 0],
        [false, 0],
      ],
    );
    drop = true;
    await h.emit("agent_start");
    drop = false;
    await h.tick();
    assert.equal(delivered.at(-1)?.command, "sessionRegister");
    assert.equal(delivered.at(-1)?.activityActive, true);
    assert.equal(delivered.at(-1)?.activityGeneration, 1);
    assert.equal(delivered.at(-1)?.clientID, "id-1");
    assert.equal(delivered.at(-1)?.sessionID, "session-1");
    drop = true;
    await h.emit("agent_settled", { aborted: true });
    drop = false;
    healthy = false;
    const before = delivered.length;
    await h.tick();
    assert.equal(delivered.length, before);
    healthy = true;
    await h.tick();
    await h.tick();
    assert.ok(
      delivered
        .slice(before)
        .every(
          (request) =>
            request.command === "sessionRegister" &&
            request.activityActive === false &&
            request.activityGeneration === 1,
        ),
    );
    assert.ok(
      h.operations.every(
        (operation) =>
          operation.action === "heartbeat" || operation.action === "receive",
      ),
    );
    assert.equal(h.viewerStarts, 0);
  } finally {
    await h.stop();
  }
});

test("a heartbeat completing after runtime replacement cannot register stale activity", async () => {
  let finish: (() => void) | undefined;
  let block = false;
  const h = harness({
    review: async (operation) => {
      if (operation.action === "heartbeat" && block)
        await new Promise<void>((done) => {
          finish = done;
        });
      return empty();
    },
  });
  await h.start();
  await h.emit("agent_start");
  block = true;
  await h.tick();
  assert.ok(finish);
  block = false;
  await h.emit("session_tree");
  const before = h.requests.length;
  finish();
  await flush();
  await flush();
  assert.equal(h.requests.length, before);
  const latest = h.requests.at(-1);
  assert.equal(latest?.command, "sessionRegister");
  assert.equal(latest?.activityActive, false);
  assert.equal(latest?.activityGeneration, 0);
  assert.notEqual(latest?.clientID, "id-1");
  await h.stop();
});

test("non-TUI sessions never start a management connection or feedback receiver", async () => {
  for (const mode of ["rpc", "json", "print"] as const) {
    const h = harness({ mode });
    await h.start();
    await h.tick();
    await assert.rejects(h.run({ action: "state" }), /interactive Pi TUI/);
    await h.stop();
    assert.deepEqual(h.operations, []);
    assert.equal(h.timers.size, 0);
  }
});

test("present stages explicit attachments, publishes only at settlement, and supersedes older checkpoints", async () => {
  const h = harness();
  await h.start();
  await h.emit("agent_start");
  await h.run({
    action: "present",
    checkout: ".",
    title: "Review",
    targetURL: "https://hub.example/Org/Repo/pull/42",
    comparison: { scope: "branchAndLocal" },
    drafts: [{ path: "/tmp/reply.md", role: "draft" }],
    focus: false,
  });
  await h.run({
    action: "present",
    workspaceID: "workspace-1",
    selected: "code",
  });
  const stages = h.operations.filter(
    (operation) => operation.action === "stage",
  );
  assert.equal(stages.length, 2);
  assert.equal(stages[0].checkpoint.focus, false);
  assert.equal(
    stages[0].checkpoint.targetURL,
    "https://hub.example/Org/Repo/pull/42",
  );
  assert.equal(stages[1].checkpoint.targetURL, undefined);
  assert.equal(stages[1].checkpoint.drafts, undefined);
  await h.emit("agent_end");
  await h.tick();
  assert.ok(!h.operations.some((operation) => operation.action === "publish"));
  await h.emit("agent_settled", { aborted: false });
  await h.emit("agent_settled", { aborted: false });
  const publications = h.operations.filter(
    (operation) => operation.action === "publish",
  );
  assert.deepEqual(publications, [
    {
      action: "publish",
      workspaceID: "workspace-1",
      epoch: "epoch-1",
      checkpointID: stages[1].checkpoint.id,
    },
  ]);
  await h.stop();
});

test("targetURL requires an updated viewer; do not stage or publish an incomplete checkpoint", async () => {
  const h = harness({
    review: async () => empty(),
  });
  try {
    await h.start();
    await assert.rejects(
      h.run({
        action: "present",
        title: "Issue",
        targetURL: "https://github.com/o/r/issues/3",
      }),
      /does not support targetURL/,
    );
    await h.emit("agent_settled", { aborted: false });
    assert.ok(
      !h.operations.some(
        (op) =>
          op.action === "claim" ||
          op.action === "stage" ||
          op.action === "publish",
      ),
    );
  } finally {
    await h.stop();
  }
});

test("a slow Git presentation publishes at settlement only with a confirmed stage reply", async () => {
  const directory = mkdtempSync(join(tmpdir(), "galley-delayed-present-"));
  const socketPath = join(directory, "control.sock");
  const requests: ViewerRequest[] = [];
  const state = workspace();
  let stageReply: "delayed" | "lost" | "cancel" = "delayed";
  const controller = new AbortController();
  const server = createServer((socket) =>
    socket.once("data", async (buffer) => {
      const request = JSON.parse(buffer.toString()) as ViewerRequest;
      requests.push(request);
      const review = request.review;
      if (review?.action === "stage") {
        state.pendingCheckpointID = review.checkpoint.id;
        if (stageReply === "lost") return socket.end();
        if (stageReply === "cancel")
          return controller.abort(new Error("canceled stage"));
      }
      if (
        (review?.action === "claim" && review.checkout) ||
        review?.action === "stage"
      )
        await new Promise((done) => setTimeout(done, 2200));
      if (!socket.destroyed)
        socket.end(
          `${JSON.stringify({
            protocolVersion: 3,
            profile: "test",
            ok: true,
            running: true,
            review: { workspaces: [state] },
          })}\n`,
        );
    }),
  );
  await new Promise<void>((done) => server.listen(socketPath, done));
  const h = harness({
    dependencies: {
      transport: createViewerTransport({
        profile: "test",
        socketPath,
        application: "/unused-test-viewer.app",
      }),
    },
  });
  try {
    await h.start();
    const comparison = { scope: "uncommitted" } as const;
    await h.run({ action: "present", checkout: ".", comparison });
    const confirmed = state.pendingCheckpointID;
    assert.ok(confirmed);
    const attempts = (action: ReviewOperation["action"]) =>
      requests.filter((r) => r.review?.action === action);
    assert.equal(attempts("claim").length, 1);
    assert.equal(attempts("stage").length, 1);
    assert.deepEqual(attempts("publish"), []);
    await h.emit("agent_settled", { aborted: false });

    const restage = {
      action: "present",
      workspaceID: state.id,
      comparison,
    } as const;
    stageReply = "lost";
    await assert.rejects(h.run(restage), /closed before a complete response/);
    assert.notEqual(state.pendingCheckpointID, confirmed);
    const lost = attempts("stage").slice(1);
    assert.equal(lost.length, 2);
    assert.ok(lost[0].requestID);
    assert.deepEqual(lost[0], lost[1]);
    await h.emit("agent_settled", { aborted: false });

    stageReply = "cancel";
    await assert.rejects(h.run(restage, controller.signal), /canceled stage/);
    assert.equal(attempts("stage").length, 4);
    await h.emit("agent_settled", { aborted: false });
    assert.deepEqual(
      attempts("publish").map((r) => r.review),
      [
        {
          action: "publish",
          workspaceID: state.id,
          epoch: state.epoch,
          checkpointID: confirmed,
        },
      ],
    );
  } finally {
    await h.stop();
    await new Promise<void>((done) => server.close(() => done()));
    rmSync(directory, { recursive: true, force: true });
  }
});

test("abort, release, reload, and branch navigation cancel pending publications", async () => {
  for (const boundary of [
    "abort",
    "release",
    "session_shutdown",
    "session_tree",
  ]) {
    const h = harness();
    await h.start();
    await h.run({ action: "present", title: "Docs" });
    if (boundary === "release")
      await h.run({ action: "release", workspaceID: "workspace-1" });
    else if (boundary === "abort")
      await h.emit("agent_settled", { aborted: true });
    else await h.emit(boundary);
    await h.emit("agent_settled", { aborted: false });
    assert.ok(
      !h.operations.some((operation) => operation.action === "publish"),
    );
    await h.stop();
  }
});

test("reveal uses only the existing ID and preserves an armed publication", async () => {
  const state = {
    ...workspace(),
    isOpen: true,
    displayedCheckpointID: "original",
  };
  const h = harness({
    review: async (op) => {
      if (op.action === "heartbeat")
        return { ...empty(), supportsReveal: true };
      if (op.action === "stage") state.pendingCheckpointID = op.checkpoint.id;
      return { workspaces: [state], batches: [] };
    },
  });
  try {
    await h.start();
    await h.run({ action: "present", workspaceID: state.id });
    const before = h.operations.length;
    const result = (await h.run({
      action: "reveal",
      workspaceID: state.id,
    })) as { content: { text: string }[] };
    assert.match(
      result.content[0].text,
      /Revealed the existing workspace\. Update staged, not published or displayed\./,
    );
    assert.deepEqual(
      h.operations.slice(before).map((op) => op.action),
      ["heartbeat", "reveal"],
    );
    assert.deepEqual(h.operations.at(-1), {
      action: "reveal",
      workspaceID: state.id,
    });
    assert.equal(h.viewerStarts, 0);
    await h.emit("agent_settled", { aborted: false });
    assert.deepEqual(h.operations.at(-1), {
      action: "publish",
      workspaceID: state.id,
      epoch: state.epoch,
      checkpointID: state.pendingCheckpointID,
    });
  } finally {
    await h.stop();
  }
});

test("reveal fails closed on unsupported or unconfirmed targets without a fallback", async () => {
  let supportsReveal = false;
  const w = workspace();
  const h = harness({
    review: async (op) =>
      op.action === "heartbeat"
        ? { ...empty(), supportsReveal }
        : { workspaces: [w], batches: [] },
  });
  try {
    await h.start();
    const args = { action: "reveal", workspaceID: w.id } as const;
    await assert.rejects(h.run(args), /does not support reveal/);
    assert.ok(!h.operations.some((op) => op.action === "reveal"));
    supportsReveal = true;
    await assert.rejects(h.run(args), /did not confirm/); // closed
    w.isOpen = true;
    await assert.rejects(
      h.run({ ...args, workspaceID: "different" }),
      /did not confirm/,
    );
    await h.emit("agent_settled", { aborted: false });
    assert.ok(
      !h.operations.some((op) =>
        ["claim", "stage", "publish"].includes(op.action),
      ),
    );
    assert.equal(h.viewerStarts, 0);
  } finally {
    await h.stop();
  }
});

test("state leads with the pending update and its current blocker, not the older displayed checkpoint", async () => {
  const state: WorkspaceState = {
    ...workspace(),
    isOpen: true,
    displayedCheckpointID: "old",
    pendingCheckpointID: "new",
    pendingReady: true,
    blockedReason: "Waiting on private feedback. Leave it with the reviewer.",
  };
  const h = harness({
    review: async () => ({ workspaces: [state], batches: [] }),
  });
  try {
    await h.start();
    const status = async () => {
      const result = (await h.run({
        action: "state",
        workspaceID: state.id,
      })) as {
        content: { text: string }[];
        structuredContent: { workspaces: { status: string }[] };
      };
      assert.deepEqual(
        JSON.parse(result.content[0].text),
        result.structuredContent,
      );
      return result.structuredContent.workspaces[0].status;
    };
    assert.equal(
      await status(),
      `Update queued, not displayed. ${state.blockedReason}`,
    );
    state.pendingCheckpointID = null;
    state.pendingReady = false;
    state.blockedReason = null;
    assert.match(await status(), /Checkpoint applied.*No update pending/);
  } finally {
    await h.stop();
  }
});

test("close requires this session's ownership and a confirmed closed workspace", async () => {
  const target = workspace();
  target.isOpen = true;
  target.ownerSessionID = "other";
  const h = harness({
    review: async (operation) => {
      if (operation.action === "close")
        assert.deepEqual(operation, {
          action: "close",
          workspaceID: target.id,
          epoch: target.epoch,
        });
      return { workspaces: [target], batches: [] };
    },
  });
  const close = { action: "close", workspaceID: target.id } as const;
  await h.start();
  await assert.rejects(h.run(close), /does not own/);
  assert.ok(!h.operations.some((op) => ["claim", "close"].includes(op.action)));
  target.ownerSessionID = "session-1";
  await assert.rejects(h.run(close), /did not confirm/);
  assert.ok(h.operations.some((op) => op.action === "close"));
  assert.equal(h.viewerStarts, 0);
  await h.stop();
});

test("management rejects spoofed identities and unsafe arguments before claiming", async () => {
  const h = harness();
  await h.start();
  for (const args of [
    { action: "written", path: "/tmp/draft.md", revision: "abc" },
    { action: "present", sessionID: "someone-else" },
    { action: "release", workspaceID: "workspace-1", epoch: "spoof" },
    { action: "reveal" },
    { action: "reveal", workspaceID: "workspace-1", checkout: "." },
    { action: "reveal", workspaceID: "workspace-1", epoch: "spoof" },
    { action: "close" },
    { action: "close", workspaceID: "workspace-1", epoch: "spoof" },
    { action: "state", changes: [] },
    { action: "present", drafts: [{ path: "relative.md", role: "draft" }] },
    { action: "present", workspaceID: "workspace-1", checkout: "." },
  ])
    await assert.rejects(h.run(args as ReviewArguments));
  assert.ok(!h.operations.some((operation) => operation.action === "claim"));
  await h.stop();
});

test("lease conflicts and stale epochs fail closed without publication retry on unrelated settlement", async () => {
  let conflict = true;
  const state = workspace();
  const h = harness({
    review: async (operation) => {
      if (operation.action === "claim" && conflict)
        throw new Error("Healthy owner collision");
      if (operation.action === "stage")
        state.pendingCheckpointID = operation.checkpoint.id;
      if (operation.action === "publish") throw new Error("Stale epoch");
      return { workspaces: [state], batches: [] };
    },
  });
  await h.start();
  await assert.rejects(
    h.run({ action: "present", checkout: "." }),
    /collision/,
  );
  conflict = false;
  await h.run({ action: "present", workspaceID: "workspace-1" });
  await h.emit("agent_settled", { aborted: false });
  await h.emit("agent_settled", { aborted: false });
  assert.equal(
    h.operations.filter((operation) => operation.action === "publish").length,
    1,
  );
  assert.ok(
    h.notifications.some((message) => message.includes("publication failed")),
  );
  await h.stop();
});

test("Markdown writes emit path/hash receipts without filename inference or opening", async () => {
  const directory = mkdtempSync(join(tmpdir(), "galley-written-"));
  const h = harness();
  try {
    await h.start();
    await h.emit("agent_start");
    for (const [index, name] of [
      "owner--repo--pr-new--body.md",
      "reply-reviewcomment-1.md",
      "plain.txt",
    ].entries()) {
      const path = join(directory, name);
      await h.emit("tool_call", {
        toolName: index === 1 ? "functions.edit" : "write",
        toolCallId: name,
        input: { path },
        parentToolCallId: index === 1 ? "nested" : undefined,
      });
      writeFileSync(path, `new ${name}`);
      await h.emit("tool_result", { toolCallId: name, isError: false });
      if (name.endsWith(".md")) {
        assert.deepEqual(h.operations.at(-1), {
          action: "written",
          path,
          revision: createHash("sha256").update(`new ${name}`).digest("hex"),
        });
      } else {
        assert.ok(
          !h.operations.some(
            (operation) =>
              operation.action === "written" && operation.path === path,
          ),
        );
      }
    }
    await h.emit("tool_call", {
      toolName: "write",
      toolCallId: "failed",
      input: { path: join(directory, "failed.md") },
    });
    await h.emit("tool_result", { toolCallId: "failed", isError: true });
    await h.emit("agent_settled", { aborted: false });
    assert.equal(
      h.operations.filter((operation) => operation.action === "written").length,
      2,
    );
    assert.ok(
      !h.operations.some((operation) =>
        ["claim", "stage", "publish", "acknowledge"].includes(operation.action),
      ),
    );
    assert.ok(!h.requests.some((request) => request.command === "sessionOpen"));
    assert.equal(h.viewerStarts, 0);
  } finally {
    await h.stop();
    rmSync(directory, { recursive: true, force: true });
  }
});

test("feedback journals before receipt and waits through busy runs and pending user messages", async () => {
  let h: ReturnType<typeof harness>;
  h = harness({
    review: async (operation) => {
      if (operation.action === "receipt")
        assert.ok(
          h.branch.some(
            (entry) =>
              entry.type === "custom" &&
              entry.customType === feedbackJournalType,
          ),
        );
      return {
        workspaces: [],
        batches: operation.action === "receive" ? [batch()] : [],
      };
    },
  });
  h.idle = false;
  await h.start();
  await h.tick();
  assert.equal(h.messages.length, 0);
  assert.ok(h.operations.some((operation) => operation.action === "receipt"));
  assert.ok(
    !h.operations.some((operation) => operation.action === "acknowledge"),
  );
  await h.emit("agent_end");
  await h.tick();
  assert.equal(h.messages.length, 0);
  h.idle = true;
  h.pending = true;
  await h.tick();
  assert.equal(h.messages.length, 0);
  h.pending = false;
  await h.tick();
  assert.deepEqual(h.messages, [feedbackMessage("default", batch())]);
  h.delivered();
  await h.tick();
  assert.equal(h.messages.length, 1);
  assert.equal(
    h.branch.filter(
      (entry) =>
        entry.type === "custom" && entry.customType === feedbackJournalType,
    ).length,
    1,
  );
  await h.stop();
});

test("receipt and delivery survive reordered JSON and use only the active branch", async () => {
  const original = batch();
  let received = original;
  const review = async (operation: ReviewOperation) => ({
    workspaces: [],
    batches: operation.action === "receive" ? [received] : [],
  });
  const first = harness({ review });
  await first.start();
  await first.tick();
  assert.equal(first.messages.length, 1);
  const journalOnly = [...first.branch];
  first.delivered();
  const deliveredBranch = [...first.branch];
  await first.stop();
  received = {
    ...original,
    changes: original.changes.map(({ saved, kind, revision, id }) => ({
      saved,
      kind,
      revision,
      id,
    })),
  };
  assert.deepEqual(received, original);
  assert.notEqual(feedbackMessage("default", received), first.messages[0]);
  const resumed = harness({ review, branch: deliveredBranch });
  await resumed.start();
  await resumed.tick();
  assert.equal(resumed.messages.length, 0);
  assert.equal(
    resumed.operations.filter((operation) => operation.action === "receipt")
      .length,
    0,
  );
  // Pi moves the selected user leaf back to the editor after session_tree returns.
  const selected = deliveredBranch.at(-1);
  assert.ok(selected);
  await resumed.emit("session_before_tree", {
    preparation: { targetId: selected.id },
  });
  resumed.branch = [...journalOnly];
  await resumed.emit("session_tree");
  await resumed.tick();
  assert.deepEqual(resumed.messages, []);
  // Selecting the receipt itself on a subsequent visit still replays the journal.
  await resumed.emit("session_before_tree", {
    preparation: { targetId: journalOnly.at(-1)?.id },
  });
  await resumed.emit("session_tree");
  await resumed.tick();
  assert.deepEqual(resumed.messages, first.messages);
  await resumed.stop();
});

test("failed journaling never emits receipt or feedback; later durable retry succeeds", async () => {
  let durable = false;
  const h = harness({
    dependencies: {
      durable: () => {
        if (!durable) throw new Error("disk unavailable");
      },
    },
    review: async (operation) => ({
      workspaces: [],
      batches: operation.action === "receive" ? [batch()] : [],
    }),
  });
  await h.start();
  await h.tick();
  assert.equal(h.messages.length, 0);
  assert.ok(!h.operations.some((operation) => operation.action === "receipt"));
  durable = true;
  await h.tick();
  assert.equal(h.messages.length, 1);
  assert.equal(
    h.branch.filter(
      (entry) =>
        entry.type === "custom" && entry.customType === feedbackJournalType,
    ).length,
    1,
  );
  await h.stop();
});

test("foreign or changed batches fail closed", async () => {
  let received = batch("foreign", "other-session");
  const h = harness({
    review: async (operation) => ({
      workspaces: [],
      batches: operation.action === "receive" ? [received] : [],
    }),
  });
  await h.start();
  await h.tick();
  assert.equal(h.messages.length, 0);
  assert.equal(h.branch.length, 0);
  const first = batch().changes[0];
  const second = { ...first, id: "note-2" };
  const original = { ...batch(), changes: [first, second] };
  received = original;
  h.idle = false;
  await h.tick();
  h.idle = true;
  for (const change of [
    { recipientSessionID: "other-session" },
    { workspaceID: "another-workspace" },
    { checkpointID: "another-checkpoint" },
    { createdAt: "later" },
    { text: "changed" },
    { changes: [second, first] },
    { changes: [{ ...first, revision: "new" }, second] },
    { changes: [{ ...first, id: "another-note" }, second] },
    { changes: [{ ...first, path: "elsewhere" }, second] },
  ]) {
    received = { ...original, ...change };
    await h.tick();
    assert.deepEqual(h.messages, [], JSON.stringify(change));
  }
  assert.ok(
    h.notifications.some((message) =>
      message.includes("immutable feedback batch"),
    ),
  );
  await h.stop();
});

test("acknowledge requires actual branch delivery for feedback and exact saved document revisions", async () => {
  const state = workspace();
  state.changes = [
    ...batch().changes,
    {
      id: "doc",
      revision: "saved",
      kind: "document",
      path: "/tmp/draft.md",
      saved: true,
    },
    { id: "unsaved", revision: "buffer", kind: "document", saved: false },
  ];
  const h = harness({
    review: async (operation) => ({
      workspaces: [state],
      batches: operation.action === "receive" ? [batch()] : [],
    }),
  });
  h.idle = false;
  await h.start();
  await h.tick();
  const acknowledge = (id: string, revision: string) =>
    h.run({
      action: "acknowledge",
      workspaceID: state.id,
      changes: [{ id, revision }],
    });
  await assert.rejects(acknowledge("note-1", "revision-1"), /delivered/);
  await assert.rejects(acknowledge("doc", "older"), /exact saved/);
  await assert.rejects(acknowledge("unsaved", "buffer"), /exact saved/);
  await acknowledge("doc", "saved");
  h.idle = true;
  await h.tick();
  await assert.rejects(acknowledge("note-1", "revision-1"), /delivered/);
  h.delivered();
  await acknowledge("note-1", "revision-1");
  await h.stop();
});

test("a delivered resend can acknowledge a superseded revision absent from workspace state", async () => {
  const resend = batch("resend");
  const { id, revision } = resend.changes[0];
  const state = workspace();
  state.changes = [{ ...resend.changes[0], revision: "newer" }];
  const h = harness({
    review: async (operation) => ({
      workspaces: [state],
      batches: operation.action === "receive" ? [resend] : [],
    }),
  });
  const acknowledge = () =>
    h.run({
      action: "acknowledge",
      workspaceID: state.id,
      changes: [{ id, revision }],
    });
  await h.start();
  await h.tick();
  const beforeDelivery = [...h.branch];
  await assert.rejects(acknowledge(), /delivered/);
  h.delivered();
  await acknowledge();
  h.branch = beforeDelivery;
  await assert.rejects(acknowledge(), /delivered/);
  assert.deepEqual(
    h.operations.filter((op) => op.action === "acknowledge"),
    [
      {
        action: "acknowledge",
        workspaceID: state.id,
        epoch: state.epoch,
        changes: [{ id, revision }],
      },
    ],
  );
  await h.stop();
});

test("reload cancels outstanding receive and written callbacks without touching the next session", async () => {
  let finishReceive: ((state: ReviewState) => void) | undefined;
  let receivedSignal: AbortSignal | undefined;
  const h = harness({
    review: async (operation, _session, signal) => {
      if (operation.action === "receive") {
        receivedSignal = signal;
        return new Promise((done) => {
          finishReceive = done;
        });
      }
      return empty();
    },
  });
  await h.start();
  await h.stop();
  assert.equal(receivedSignal?.aborted, true);
  finishReceive?.({ workspaces: [], batches: [batch()] });
  await flush();
  assert.equal(h.branch.length, 0);
  assert.equal(h.messages.length, 0);
  assert.ok(!h.operations.some((operation) => operation.action === "receipt"));
});

test("late stage and write results cannot publish or send receipts after replacement", async () => {
  let finishStage: ((state: ReviewState) => void) | undefined;
  const h = harness({
    review: async (operation) => {
      if (operation.action === "claim")
        return { workspaces: [workspace()], batches: [] };
      if (operation.action === "stage")
        return new Promise((done) => {
          finishStage = () =>
            done({
              workspaces: [
                {
                  ...workspace(),
                  pendingCheckpointID: operation.checkpoint.id,
                },
              ],
              batches: [],
            });
        });
      return empty();
    },
  });
  await h.start();
  const pendingStage = h.run({ action: "present", title: "Docs" });
  const rejected = assert.rejects(pendingStage);
  await flush();
  await h.stop();
  finishStage?.(empty());
  await rejected;
  await h.start();
  await h.emit("agent_settled", { aborted: false });
  assert.ok(!h.operations.some((operation) => operation.action === "publish"));
  await h.stop();

  let calls = 0;
  let finishHash: ((hash: string) => void) | undefined;
  const writer = harness({
    dependencies: {
      fingerprintFile: async () => {
        if (++calls === 1) return "before";
        return new Promise((done) => {
          finishHash = done;
        });
      },
    },
  });
  await writer.start();
  await writer.emit("tool_call", {
    toolName: "write",
    toolCallId: "write",
    input: { path: "/tmp/draft.md" },
  });
  const pendingWrite = writer.emit("tool_result", {
    toolCallId: "write",
    isError: false,
  });
  await flush();
  await writer.stop();
  await writer.start();
  finishHash?.("a".repeat(64));
  await pendingWrite;
  assert.ok(
    !writer.operations.some((operation) => operation.action === "written"),
  );
  await writer.stop();
});

test("slow feedback polling never suppresses idle heartbeat renewal", async () => {
  let finish: ((state: ReviewState) => void) | undefined;
  const h = harness({
    review: async (operation) =>
      operation.action === "receive"
        ? new Promise((done) => {
            finish = done;
          })
        : empty(),
  });
  await h.start();
  for (let index = 0; index < 6; index++) await h.tick();
  assert.equal(
    h.operations.filter((operation) => operation.action === "receive").length,
    1,
  );
  assert.ok(
    h.operations.filter((operation) => operation.action === "heartbeat")
      .length > 5,
  );
  await h.stop();
  finish?.(empty());
  await flush();
});

test("an unconfirmed receipt is retried from the journal after reconnect", async () => {
  let rejectReceipt = true;
  const review = async (operation: ReviewOperation) => {
    if (operation.action === "receipt" && rejectReceipt)
      throw new Error("lost receipt reply");
    return {
      workspaces: [],
      batches: operation.action === "receive" ? [batch()] : [],
    };
  };
  const first = harness({ review });
  await first.start();
  await first.tick();
  assert.equal(first.messages.length, 0);
  await first.stop();
  rejectReceipt = false;
  const next = harness({ review, branch: first.branch });
  await next.start();
  await next.tick();
  assert.equal(next.messages.length, 1);
  assert.equal(
    next.operations.filter((operation) => operation.action === "receipt")
      .length,
    1,
  );
  await next.stop();
});

test("Pi validator coercion preserves explicit presentation intent and omits optional nulls", async (t) => {
  const { validateToolArguments } = await installedPiModule(
    "node_modules/@earendil-works/pi-ai/dist/utils/validation.js",
  );
  const draft = { path: "/tmp/body.md", role: "body" as const };
  const cases: {
    name: string;
    input: unknown;
    expected: Extract<ReviewArguments, { action: "present" }>;
  }[] = [
    {
      name: "singleton arrays and string booleans",
      input: {
        action: "present",
        title: "Review",
        drafts: draft,
        remove: "/tmp/remove.md",
        detach: "/tmp/detach.md",
        order: "/tmp/body.md",
        focus: "false",
        comparison: {
          scope: "uncommitted",
          sinceDivergence: "false",
          includeUntracked: "true",
        },
      },
      expected: {
        action: "present",
        title: "Review",
        drafts: [draft],
        remove: ["/tmp/remove.md"],
        detach: ["/tmp/detach.md"],
        order: ["/tmp/body.md"],
        focus: false,
        comparison: {
          scope: "uncommitted",
          sinceDivergence: false,
          includeUntracked: true,
        },
      },
    },
    {
      name: "optional nulls mean omission, not removal or focus",
      input: {
        action: "present",
        title: "Review",
        workspaceID: null,
        checkout: null,
        drafts: null,
        remove: null,
        detach: null,
        order: null,
        selected: null,
        focus: null,
        targetURL: null,
        comparison: {
          scope: "uncommitted",
          base: null,
          target: null,
          sinceDivergence: null,
          includeUntracked: null,
        },
      },
      expected: {
        action: "present",
        title: "Review",
        comparison: { scope: "uncommitted" },
      },
    },
    {
      name: "true focus and false untracked remain explicit booleans",
      input: {
        action: "present",
        title: "Review",
        focus: "true",
        comparison: { scope: "committed", includeUntracked: "false" },
      },
      expected: {
        action: "present",
        title: "Review",
        focus: true,
        comparison: { scope: "committed", includeUntracked: false },
      },
    },
  ];
  for (const { name, input, expected } of cases) {
    await t.test(name, async () => {
      const h = harness();
      try {
        await h.start();
        const original = structuredClone(input);
        const args = validateToolArguments(h.definition, {
          name: "review_workspace",
          id: "call",
          type: "toolCall",
          arguments: input,
        });
        assert.deepEqual(args, expected);
        assert.deepEqual(input, original);
        await h.run(args);
        const staged = h.operations.find(
          (operation) => operation.action === "stage",
        );
        assert.ok(staged?.action === "stage");
        const { id, ...checkpoint } = staged.checkpoint;
        assert.ok(id);
        const { action: _action, ...intent } = expected;
        assert.deepEqual(checkpoint, intent);
        assert.ok(
          !h.operations.some((operation) => operation.action === "publish"),
        );
      } finally {
        await h.stop();
      }
    });
  }
  const h = harness();
  try {
    await h.start();
    const args = validateToolArguments(h.definition, {
      name: "review_workspace",
      id: "call",
      type: "toolCall",
      arguments: {
        action: "state",
        workspaceID: null,
        drafts: null,
        focus: null,
      },
    });
    assert.deepEqual(args, { action: "state" } as const);
    await h.run(args);
    assert.equal(h.operations.at(-1)?.action, "state");
  } finally {
    await h.stop();
  }
});

test("Pi validator and management reject unsafe or action-incompatible normalized arguments", async () => {
  const { validateToolArguments } = await installedPiModule(
    "node_modules/@earendil-works/pi-ai/dist/utils/validation.js",
  );
  const h = harness();
  try {
    await h.start();
    const before = h.operations.length;
    const validate = (args: unknown) =>
      validateToolArguments(h.definition, {
        name: "review_workspace",
        id: "call",
        type: "toolCall",
        arguments: args,
      });
    for (const args of [
      { action: "present", sessionID: "spoof" },
      { action: "present", clientID: null },
      { action: "release", workspaceID: "workspace-1", epoch: "spoof" },
      { action: "present", focus: "not-a-boolean" },
      {
        action: "acknowledge",
        workspaceID: "workspace-1",
        changes: { id: "note-1" },
      },
      {
        action: "present",
        comparison: { scope: "uncommitted", sinceDivergence: "sometimes" },
      },
    ])
      assert.throws(() => validate(args), /Validation failed/);
    for (const args of [
      { action: "state", targetURL: "https://github.com/o/r/issues/1" },
      { action: "state", drafts: { path: "/tmp/body.md", role: "body" } },
      { action: "release", workspaceID: "workspace-1", focus: "false" },
      {
        action: "acknowledge",
        workspaceID: "workspace-1",
        changes: { id: "note-1", revision: "revision-1" },
        comparison: { scope: "uncommitted" },
      },
      { action: "present", changes: { id: "note-1", revision: "revision-1" } },
    ])
      await assert.rejects(
        h.run(validate(args)),
        /Unsupported review operation or fields/,
      );
    for (const targetURL of [
      "http://github.com/o/r/issues/3",
      "https://me@hub.example/o/r/issues/1",
      "https://github.com:443/o/r/issues/3",
      "https://github.com/o/r/discussions/3",
      "https://github.com/o/../issues/3",
      "https://github.com/o/r/issues/2147483648",
      "https://github.com/o/r/pull/0",
      "https://github.com/o/r/pull/3/files",
      "https://github.com/o/r/issues/3?all",
      "https://github.com/o/r/issues/3#comment",
    ]) {
      await assert.rejects(
        h.run(validate({ action: "present", targetURL })),
        /bare HTTPS/,
      );
    }
    for (const field of ["remove", "detach", "order"]) {
      const args = validate({
        action: "present",
        [field]: ["/tmp/a.md", "/tmp/a.md"],
      });
      await assert.rejects(h.run(args), {
        message: `Duplicate attachment paths in ${field}.`,
      });
    }
    assert.equal(h.viewerStarts, 0);
    await assert.rejects(
      h.run(validate({ action: "present", remove: "relative.md" })),
      /absolute Markdown paths/,
    );
    await assert.rejects(
      h.run(validate({ action: "release", workspaceID: null })),
      /workspaceID is required/,
    );
    await assert.rejects(
      h.run(
        validate({
          action: "acknowledge",
          workspaceID: "workspace-1",
          changes: null,
        }),
      ),
      /Exact changes are required/,
    );
    assert.equal(h.operations.length, before);
  } finally {
    await h.stop();
  }
});

test("singleton acknowledgment coercion cannot bypass exact revision, delivery, or ownership gates", async () => {
  const { validateToolArguments } = await installedPiModule(
    "node_modules/@earendil-works/pi-ai/dist/utils/validation.js",
  );
  const change = {
    id: "document",
    revision: "saved-revision",
    kind: "document" as const,
    saved: true,
  };
  let state = { ...workspace(), changes: [change] };
  const h = harness({
    review: async () => ({ workspaces: [state], batches: [] }),
  });
  const run = (changes: unknown) =>
    h.run(
      validateToolArguments(h.definition, {
        name: "review_workspace",
        id: "call",
        type: "toolCall",
        arguments: {
          action: "acknowledge",
          workspaceID: "workspace-1",
          changes,
        },
      }),
    );
  try {
    await h.start();
    await run({ id: change.id, revision: change.revision });
    const acknowledged = h.operations.filter(
      (operation) => operation.action === "acknowledge",
    );
    assert.equal(acknowledged.length, 1);
    assert.deepEqual(acknowledged[0].changes, [
      { id: change.id, revision: change.revision },
    ]);
    await assert.rejects(
      run({ id: change.id, revision: "old-revision" }),
      /exact saved revisions/,
    );
    state = { ...state, changes: [{ ...change, saved: false }] };
    await assert.rejects(
      run({ id: change.id, revision: change.revision }),
      /exact saved revisions/,
    );
    state = { ...state, changes: [change], ownerSessionID: "another-session" };
    await assert.rejects(
      run({ id: change.id, revision: change.revision }),
      /does not own/,
    );
    assert.equal(
      h.operations.filter((operation) => operation.action === "acknowledge")
        .length,
      1,
    );
  } finally {
    await h.stop();
  }
  const annotation = batch().changes[0];
  const undelivered = harness({
    review: async () => ({
      workspaces: [{ ...workspace(), changes: [annotation] }],
      batches: [],
    }),
  });
  try {
    await undelivered.start();
    const args = validateToolArguments(undelivered.definition, {
      name: "review_workspace",
      id: "call",
      type: "toolCall",
      arguments: {
        action: "acknowledge",
        workspaceID: "workspace-1",
        changes: { id: annotation.id, revision: annotation.revision },
      },
    });
    await assert.rejects(
      undelivered.run(args),
      /delivered on the active Pi branch/,
    );
    assert.ok(
      !undelivered.operations.some(
        (operation) => operation.action === "acknowledge",
      ),
    );
  } finally {
    await undelivered.stop();
  }
});

test("real Pi append failures roll back memory and feedback retries without losing receipts", async (t) => {
  const { SessionManager } = await installedPiModule(
    "dist/core/session-manager.js",
  );
  for (const failedType of [feedbackJournalType, feedbackReceiptType]) {
    await t.test(failedType, async () => {
      const directory = mkdtempSync(join(tmpdir(), "galley-pi-append-"));
      try {
        const manager = SessionManager.create(directory, directory);
        manager.appendMessage({
          role: "user",
          content: "Review my work",
          timestamp: 1,
        });
        const file = manager.getSessionFile();
        const submitted = batch("batch-append-failure", manager.getSessionId());
        const operations: ReviewOperation[] = [];
        const messages: string[] = [];
        let fail = true;
        let beforeFailure:
          | { entries: SessionEntry[]; leaf: string | null; bytes: string }
          | undefined;
        const host = {
          profile: "default",
          sessionID: manager.getSessionId(),
          context: {
            sessionManager: manager,
            isIdle: () => true,
            hasPendingMessages: () => false,
          } as ExtensionContext,
          pi: {
            appendEntry(customType: string, data: unknown) {
              if (!fail || customType !== failedType) {
                manager.appendCustomEntry(customType, data);
                return;
              }
              beforeFailure = {
                entries: structuredClone(manager.getEntries()),
                leaf: manager.getLeafId(),
                bytes: readFileSync(file, "utf8"),
              };
              // Fail the real append without patching Pi internals or global filesystem methods.
              const retained = `${file}.retained`;
              renameSync(file, retained);
              mkdirSync(file);
              try {
                manager.appendCustomEntry(customType, data);
              } finally {
                rmSync(file, { recursive: true });
                renameSync(retained, file);
              }
            },
            sendUserMessage(content: string) {
              messages.push(content);
              manager.appendMessage({ role: "user", content, timestamp: 2 });
            },
          },
          review: async (operation: ReviewOperation) => {
            if (operation.action === "receipt") {
              const journal = manager
                .getBranch()
                .find(
                  (entry: SessionEntry) =>
                    entry.type === "custom" &&
                    entry.customType === feedbackJournalType,
                );
              assert.ok(journal);
              verifyDurableEntry(file, journal);
            }
            operations.push(operation);
            // Once the viewer accepted a receipt, retries must use the retained Pi journal.
            return {
              workspaces: [],
              batches:
                operation.action === "receive" &&
                !operations.some((item) => item.action === "receipt")
                  ? [submitted]
                  : [],
            };
          },
          current: () => true,
          durable: verifyDurableEntry,
        };
        const feedback = new ReviewFeedback(host);
        await assert.rejects(feedback.receive(), { code: "EISDIR" });
        assert.ok(beforeFailure);
        assert.deepEqual(manager.getEntries(), beforeFailure.entries);
        assert.equal(manager.getLeafId(), beforeFailure.leaf);
        assert.equal(readFileSync(file, "utf8"), beforeFailure.bytes);
        assert.deepEqual(messages, []);
        const receiptsBeforeRetry = operations.filter(
          (operation) => operation.action === "receipt",
        ).length;
        assert.equal(
          receiptsBeforeRetry,
          failedType === feedbackReceiptType ? 1 : 0,
        );
        fail = false;
        await feedback.receive();
        feedback.deliver();
        assert.equal(messages.length, 1);
        const persisted = SessionManager.open(file);
        for (const type of [feedbackJournalType, feedbackReceiptType])
          assert.equal(
            persisted
              .getBranch()
              .filter(
                (entry: SessionEntry) =>
                  entry.type === "custom" && entry.customType === type,
              ).length,
            1,
          );
        const restored = new ReviewFeedback({
          ...host,
          context: { ...host.context, sessionManager: persisted },
        });
        const receiptsAfterRetry = operations.filter(
          (operation) => operation.action === "receipt",
        ).length;
        assert.equal(receiptsAfterRetry, receiptsBeforeRetry + 1);
        await restored.receive();
        restored.deliver();
        assert.equal(messages.length, 1);
        assert.equal(
          operations.filter((operation) => operation.action === "receipt")
            .length,
          receiptsAfterRetry,
        );
      } finally {
        rmSync(directory, { recursive: true, force: true });
      }
    });
  }
});

test("real Pi session persistence holds receipts until lazy session data reaches disk", async () => {
  const directory = mkdtempSync(join(tmpdir(), "galley-pi-session-"));
  try {
    const { SessionManager } = await installedPiModule(
      "dist/core/session-manager.js",
    );
    const manager = SessionManager.create(directory, directory);
    const submitted = batch("batch-persistent", manager.getSessionId());
    const operations: ReviewOperation[] = [];
    const messages: string[] = [];
    const host = {
      profile: "default",
      sessionID: manager.getSessionId(),
      context: {
        sessionManager: manager,
        isIdle: () => true,
        hasPendingMessages: () => false,
      } as ExtensionContext,
      pi: {
        appendEntry(customType: string, data: unknown) {
          manager.appendCustomEntry(customType, data);
        },
        sendUserMessage(content: string) {
          messages.push(content);
          manager.appendMessage({
            role: "user",
            content,
            timestamp: Date.now(),
          });
        },
      } as never,
      review: async (operation: ReviewOperation) => {
        operations.push(operation);
        return {
          workspaces: [],
          batches: operation.action === "receive" ? [submitted] : [],
        };
      },
      current: () => true,
      durable: verifyDurableEntry,
    };
    const feedback = new ReviewFeedback(host);
    assert.equal(existsSync(manager.getSessionFile()), false);
    await assert.rejects(feedback.receive(), { code: "ENOENT" });
    await assert.rejects(feedback.receive(), { code: "ENOENT" });
    assert.equal(existsSync(manager.getSessionFile()), false);
    assert.equal(
      manager
        .getBranch()
        .filter(
          (entry: SessionEntry) =>
            entry.type === "custom" && entry.customType === feedbackJournalType,
        ).length,
      1,
    );
    assert.deepEqual(messages, []);
    assert.ok(!operations.some((operation) => operation.action === "receipt"));
    manager.appendMessage({
      role: "user",
      content: "Review my work",
      timestamp: Date.now(),
    });
    await feedback.receive();
    feedback.deliver();
    assert.equal(messages.length, 1);
    const reopened = SessionManager.open(manager.getSessionFile());
    const restored = new ReviewFeedback({
      ...host,
      context: { ...host.context, sessionManager: reopened },
    });
    await restored.receive();
    restored.deliver();
    assert.equal(messages.length, 1);
    assert.equal(
      operations.filter((operation) => operation.action === "receipt").length,
      1,
    );
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("durable verification requires the exact disk entry, not merely a session path", () => {
  const directory = mkdtempSync(join(tmpdir(), "galley-journal-"));
  try {
    const file = join(directory, "session.jsonl");
    const entry = {
      type: "custom",
      id: "entry",
      parentId: null,
      timestamp: "now",
      customType: feedbackJournalType,
      data: { batch: batch() },
    } as SessionEntry;
    assert.throws(() => verifyDurableEntry(undefined, entry));
    writeFileSync(file, "");
    assert.throws(() => verifyDurableEntry(file, entry), /not reached/);
    writeFileSync(
      file,
      `${JSON.stringify(entry)}\n${JSON.stringify({ ...entry, id: "newer" })}\n{incomplete`,
    );
    verifyDurableEntry(file, entry);
    assert.throws(
      () => verifyDurableEntry(file, { ...entry, timestamp: "different" }),
      /not reached/,
    );
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("the standalone extension package loads in Pi and validates tool calls", async () => {
  const directory = mkdtempSync(join(tmpdir(), "galley-package-"));
  try {
    const source = new URL("./", import.meta.url);
    for (const name of readdirSync(source)) {
      if (
        name === "package.json" ||
        (name.endsWith(".ts") && !name.endsWith(".test.ts"))
      )
        copyFileSync(new URL(name, source), join(directory, name));
    }
    const manifest = JSON.parse(
      readFileSync(join(directory, "package.json"), "utf8"),
    );
    assert.deepEqual(manifest.pi.extensions, ["./galley.ts"]);
    const module = await import(
      pathToFileURL(join(directory, manifest.pi.extensions[0])).href
    );
    assert.equal(typeof module.default, "function");
    const loader = await installedPiModule("dist/core/extensions/loader.js");
    // Explicit temporary roots: do not discover global or checkout extensions, and do not
    // start a session, TUI, model, or application during the packaging check.
    const loaded = await loader.discoverAndLoadExtensions(
      [directory],
      directory,
      directory,
    );
    assert.deepEqual(loaded.errors, []);
    assert.equal(loaded.extensions.length, 1);
    const tools = loaded.extensions[0].tools;
    assert.deepEqual([...tools.keys()], ["review_workspace"]);
    const validation = await installedPiModule(
      "node_modules/@earendil-works/pi-ai/dist/utils/validation.js",
    );
    const definition = tools.get("review_workspace").definition;
    // Copilot's strict-schema compiler rejects this keyword even when the tool is unused.
    assert.doesNotMatch(
      JSON.stringify(definition.parameters),
      /"uniqueItems":/,
    );
    const validCall = {
      type: "toolCall",
      id: "call",
      name: "review_workspace",
      arguments: {
        action: "present",
        comparison: { scope: "uncommitted", includeUntracked: true },
      },
    };
    assert.deepEqual(
      validation.validateToolArguments(definition, validCall),
      validCall.arguments,
    );
    assert.throws(() =>
      validation.validateToolArguments(definition, {
        ...validCall,
        arguments: { action: "written" },
      }),
    );
    assert.throws(() =>
      validation.validateToolArguments(definition, {
        ...validCall,
        arguments: { action: "present", clientID: "spoof" },
      }),
    );
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});
