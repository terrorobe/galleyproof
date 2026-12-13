import assert from "node:assert/strict";
import {
  existsSync,
  mkdtempSync,
  realpathSync,
  renameSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { createServer } from "node:net";
import { homedir, tmpdir } from "node:os";
import { join, resolve } from "node:path";
import test from "node:test";
import {
  createGalleyProofExtension,
  isViewerOfflineConnectionError,
  type ViewerDirtyState,
  type ViewerRequest,
} from "./galley.ts";

import { createViewerTransport } from "./transport.ts";

const testTransport = (socketPath: string) =>
  createViewerTransport({
    profile: "default",
    socketPath,
    application: "/unused-test-viewer.app",
  });
const queryViewerDirtyState = (
  path: string,
  signal: AbortSignal | undefined,
  socketPath: string,
) => testTransport(socketPath).queryDirty(path, signal);
const queryViewerOpenTabsDirtyState = (
  signal: AbortSignal | undefined,
  socketPath: string,
) => testTransport(socketPath).queryOpenTabsDirty(signal);

test("a stale refused socket is offline but a live incompatible viewer is not", async () => {
  const directory = mkdtempSync(join(tmpdir(), "galley-stale-socket-"));
  const socketPath = join(directory, "running.sock");
  const stalePath = join(directory, "stale.sock");
  const server = createServer();
  try {
    await new Promise<void>((resolveListen, rejectListen) => {
      server.once("error", rejectListen);
      server.listen(socketPath, resolveListen);
    });
    renameSync(socketPath, stalePath);
    await new Promise<void>((resolveClose) =>
      server.close(() => resolveClose()),
    );
    assert.equal(
      await queryViewerDirtyState("/tmp/unrelated.md", undefined, stalePath),
      "offline",
    );
    assert.equal(
      isViewerOfflineConnectionError({ code: "ECONNREFUSED" }),
      true,
    );
    assert.equal(isViewerOfflineConnectionError({ code: "ENOENT" }), true);
    assert.equal(isViewerOfflineConnectionError({ code: "ETIMEDOUT" }), false);
    assert.equal(isViewerOfflineConnectionError({ code: "ECONNRESET" }), false);

    const livePath = join(directory, "incompatible.sock");
    const incompatible = createServer((connection) => {
      connection.once("data", () =>
        connection.end('{"protocolVersion":1,"ok":true,"tabs":[]}\n'),
      );
    });
    try {
      await new Promise<void>((resolveListen) =>
        incompatible.listen(livePath, resolveListen),
      );
      await assert.rejects(
        queryViewerDirtyState("/tmp/unrelated.md", undefined, livePath),
        /checkDirty: Galley Proof must use protocol/,
      );
    } finally {
      await new Promise<void>((resolveClose) =>
        incompatible.close(() => resolveClose()),
      );
    }
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test("nested-write preflight checks live state of every open tab", async () => {
  const directory = mkdtempSync(join(tmpdir(), "galley-nested-dirty-"));
  const socketPath = join(directory, "viewer.sock");
  let secondTabDirty: boolean | undefined = true;
  const checks: string[] = [];
  const server = createServer((connection) => {
    connection.once("data", (data) => {
      const request = JSON.parse(data.toString()) as {
        command: string;
        path?: string;
      };
      if (request.command === "checkDirty") checks.push(request.path ?? "");
      connection.end(
        `${JSON.stringify({
          ok: true,
          protocolVersion: 3,
          profile: "default",
          running: true,
          tabs:
            request.command === "list"
              ? [
                  { path: "/tmp/first.md", dirty: false },
                  { path: "/tmp/second.md", dirty: false },
                ]
              : [],
          dirty:
            request.command === "checkDirty"
              ? request.path === "/tmp/second.md"
                ? secondTabDirty
                : false
              : undefined,
        })}\n`,
      );
    });
  });
  try {
    await new Promise<void>((resolveListen) =>
      server.listen(socketPath, resolveListen),
    );
    assert.equal(
      await queryViewerOpenTabsDirtyState(undefined, socketPath),
      "dirty",
    );
    assert.deepEqual(checks, ["/tmp/first.md", "/tmp/second.md"]);
    secondTabDirty = false;
    assert.equal(
      await queryViewerOpenTabsDirtyState(undefined, socketPath),
      "clean",
    );
    secondTabDirty = undefined;
    assert.equal(
      await queryViewerOpenTabsDirtyState(undefined, socketPath),
      "unsupported",
    );
  } finally {
    await new Promise<void>((resolveClose) =>
      server.close(() => resolveClose()),
    );
    rmSync(directory, { recursive: true, force: true });
  }
});

test("checks only the canonical target across symlinked and case aliases", async () => {
  const directory = realpathSync.native(
    mkdtempSync(join(tmpdir(), "galley-dirty-path-")),
  );
  const socketPath = join(directory, "viewer.sock");
  const requests: ViewerRequest[] = [];
  const server = createServer((connection) => {
    connection.once("data", (data) => {
      requests.push(JSON.parse(data.toString()));
      connection.end(
        `${JSON.stringify({ protocolVersion: 3, profile: "default", ok: true, running: true, dirty: true })}\n`,
      );
    });
  });
  await new Promise<void>((done) => server.listen(socketPath, done));
  try {
    const path = join(directory, "draft.md");
    writeFileSync(path, "# Draft");
    symlinkSync(directory, join(directory, "alias"), "dir");
    const alias = join(directory, "alias", "draft.md");
    const check = async (target: string) => {
      assert.equal(
        await queryViewerDirtyState(target, undefined, socketPath),
        "dirty",
      );
      assert.deepEqual(requests.splice(0), [
        { command: "checkDirty", path, protocolVersion: 3 },
      ]);
    };
    await check(alias);
    const differentlyCasedPath = join(directory, "DRAFT.md");
    if (
      existsSync(differentlyCasedPath) &&
      statSync(differentlyCasedPath).ino === statSync(path).ino
    ) {
      await check(differentlyCasedPath);
    }
    rmSync(path);
    await check(alias);
  } finally {
    await new Promise<void>((done) => server.close(() => done()));
    rmSync(directory, { recursive: true, force: true });
  }
});

test("expands a home-relative direct tool path before the viewer check", async () => {
  const queried: string[] = [];
  const harness = extensionHarness({
    queryDirty: async (path) => {
      queried.push(path);
      return "clean";
    },
  });
  await harness.emit(
    "tool_call",
    {
      toolName: "functions.read",
      toolCallId: "home-read",
      input: { path: "~/.pi/agent/drafts/draft.md" },
    },
    harness.context,
  );
  assert.deepEqual(queried, [resolve(homedir(), ".pi/agent/drafts/draft.md")]);
});

test("preserves generation-aware activity without opening documents", async () => {
  const requests: ViewerRequest[] = [];
  const harness = extensionHarness({
    send: async (request) => {
      requests.push(request);
      return true;
    },
  });
  await harness.emit("session_start", {}, harness.context);
  await harness.emit("agent_start", {}, harness.context);
  await harness.emit("agent_settled", {}, harness.context);
  await harness.emit("agent_start", {}, harness.context);
  assert.deepEqual(
    requests
      .filter((request) => request.command !== "sessionRegister")
      .map((request) => [
        request.command,
        request.protocolVersion,
        request.clientID,
        request.activityGeneration,
      ]),
    [
      ["sessionActivityStart", 3, "id-1", 1],
      ["sessionActivitySettled", 3, "id-1", 1],
      ["sessionActivityStart", 3, "id-1", 2],
    ],
  );
});

test("waits for a dirty viewed file before a direct file tool runs", async () => {
  const path = "/tmp/project/draft.md";
  let dirty = true;
  let queryCount = 0;
  let releaseWait: (() => void) | undefined;
  const statuses: Array<string | undefined> = [];
  const notifications: string[] = [];
  const harness = extensionHarness({
    queryDirty: async (queriedPath) => {
      assert.equal(queriedPath, path);
      queryCount += 1;
      return dirty ? "dirty" : "clean";
    },
    delay: () =>
      new Promise((resolve) => {
        releaseWait = resolve;
      }),
  });
  await harness.emit("session_start", { reason: "startup" }, harness.context);
  const uiContext: Context = {
    ...harness.context,
    hasUI: true,
    mode: "tui",
    ui: {
      notify: (message) => notifications.push(message),
      setStatus: (_key, text) => statuses.push(text),
    },
  };
  for (const toolName of ["functions.read", "edit", "write"]) {
    dirty = true;
    releaseWait = undefined;
    await harness.emit(
      "message_end",
      {
        message: {
          role: "assistant",
          content: [
            {
              type: "toolCall",
              id: toolName,
              name: toolName,
              arguments: { path },
            },
          ],
        },
      },
      uiContext,
    );
    const pending = harness.emit(
      "tool_call",
      { toolName, toolCallId: toolName, input: { path } },
      uiContext,
    );
    await new Promise((resolve) => setTimeout(resolve, 0));
    assert.equal(typeof releaseWait, "function");
    assert.ok(queryCount > 0);
    dirty = false;
    (releaseWait as (() => void) | undefined)?.();
    assert.equal(await pending, undefined);
  }
  assert.equal(notifications.length, 3);
  assert.deepEqual(statuses, [
    "Waiting for Galley Proof: draft.md",
    undefined,
    "Waiting for Galley Proof: draft.md",
    undefined,
    "Waiting for Galley Proof: draft.md",
    undefined,
  ]);
});

test("blocks stale mutations after a human Save but allows a fresh read", async () => {
  for (const toolName of ["write", "edit", "read"]) {
    let dirty = true;
    let fingerprint = "before";
    let releaseWait: (() => void) | undefined;
    const harness = extensionHarness({
      queryDirty: async () => (dirty ? "dirty" : "clean"),
      fingerprintFile: async () => fingerprint,
      delay: () =>
        new Promise((resolve) => {
          releaseWait = resolve;
        }),
    });
    const pending = harness.emit(
      "tool_call",
      {
        toolName,
        toolCallId: toolName,
        input: { path: "/tmp/project/draft.md" },
      },
      harness.context,
    );
    await new Promise((resolve) => setTimeout(resolve, 0));
    assert.equal(typeof releaseWait, "function");
    fingerprint = "after";
    dirty = false;
    releaseWait?.();
    const result = await pending;
    if (toolName === "read") {
      assert.equal(result, undefined);
    } else {
      assert.equal((result as { block: boolean }).block, true);
      assert.match(
        (result as { reason: string }).reason,
        /file changed while Pi waited/,
      );
    }
  }
});

test("blocks a Save between dirty observation and the first follow-up check", async () => {
  let fingerprint = "before";
  let probes = 0;
  const harness = extensionHarness({
    fingerprintFile: async () => fingerprint,
    queryDirty: async () => {
      probes += 1;
      if (probes === 1) {
        fingerprint = "human save";
        return "dirty";
      }
      return "clean";
    },
  });
  const result = (await harness.emit(
    "tool_call",
    { toolName: "write", toolCallId: "write", input: { path: "draft.md" } },
    harness.context,
  )) as { block: boolean; reason: string };
  assert.equal(result.block, true);
  assert.match(result.reason, /file changed while Pi waited/);
});

test("a batch write remembers its own dirty preflight until dispatch", async () => {
  const write = { name: "write", path: "draft.md" };
  for (const [outcome, reason] of [
    ["save", /file changed while Pi waited/],
    ["discard", undefined],
    ["close", /Galley Proof closed/],
    ["cancel", /Canceled/],
  ] as const) {
    const controller = new AbortController();
    let preflight = true;
    let fingerprint = "before";
    const h = extensionHarness({
      fingerprintFile: async () => fingerprint,
      queryDirty: async (path) => {
        if (!path.endsWith("/draft.md")) return "clean";
        if (preflight) {
          // Save can complete while the dirty reply is still in flight.
          if (outcome === "save") fingerprint = "human save";
          return "dirty";
        }
        if (outcome === "cancel") controller.abort();
        return outcome === "close" ? "offline" : "clean";
      },
    });
    await h.preflight(write, { name: "read", path: "other.md" });
    preflight = false;
    const result = await h.dispatch(write, controller.signal);
    if (reason) {
      assert.equal(result?.block, true);
      assert.match(result.reason, reason);
    } else assert.equal(result, undefined);
  }
});

test("preflight dirtiness follows the path across call IDs, not unrelated edits", async () => {
  const read = { name: "read", path: "human.md" };
  const edit = { name: "edit", path: "human.md" };
  const other = { name: "edit", path: "other.md", id: "other" };
  let fingerprint = "before";
  const h = extensionHarness({
    fingerprintFile: async () => fingerprint,
    queryDirty: async (path) => {
      if (path.endsWith("/human.md") && fingerprint === "before") {
        fingerprint = "after";
        return "dirty";
      }
      return "clean";
    },
  });
  await h.preflight(read, edit, other, { name: "write", path: "output.md" });
  assert.match((await h.dispatch(edit))?.reason ?? "", /file changed/);
  assert.equal(await h.dispatch(other), undefined);
  assert.match(
    (await h.dispatch({ ...edit, path: "unexpected.md" }))?.reason ?? "",
    /cannot verify the original/,
  );
});

test("blocks only writes with a dirty sibling in a batch", async () => {
  const queries: string[] = [];
  const harness = extensionHarness({
    queryDirty: async (path) => {
      queries.push(path);
      return path.endsWith("human.md") ? "dirty" : "clean";
    },
  });
  await harness.emit(
    "message_end",
    {
      message: {
        role: "assistant",
        content: [
          {
            type: "toolCall",
            id: "stale",
            name: "write",
            arguments: { path: "other.md" },
          },
          {
            type: "toolCall",
            id: "human",
            name: "read",
            arguments: { path: "human.md" },
          },
        ],
      },
    },
    harness.context,
  );
  const result = (await harness.emit(
    "tool_call",
    {
      toolName: "write",
      toolCallId: "stale",
      input: { path: "other.md" },
    },
    harness.context,
  )) as { block: boolean; reason: string };
  assert.equal(result.block, true);
  assert.match(result.reason, /Another file tool/);
  assert.ok(queries.some((path) => path.endsWith("human.md")));

  await harness.emit(
    "message_end",
    {
      message: {
        role: "assistant",
        content: [
          {
            type: "toolCall",
            id: "lone",
            name: "write",
            arguments: { path: "other.md" },
          },
        ],
      },
    },
    harness.context,
  );
  assert.equal(
    await harness.emit(
      "tool_call",
      {
        toolName: "write",
        toolCallId: "lone",
        input: { path: "other.md" },
      },
      harness.context,
    ),
    undefined,
  );
});

test("nested writes fail closed when another viewer tab is dirty or unverifiable", async () => {
  for (const state of [
    "dirty",
    "unavailable",
    "unsupported",
    "clean",
    "offline",
  ] as const) {
    const harness = extensionHarness({
      queryOpenTabsDirty: async () => state,
    });
    // A parallel nested write can reach preflight before its dirty read sibling.
    const result = await harness.emit(
      "tool_call",
      {
        parentToolCallId: "codemode-call",
        toolName: "write",
        toolCallId: "codemode-call/1",
        input: { path: "other.md" },
      },
      harness.context,
    );
    if (state === "clean" || state === "offline") {
      assert.equal(result, undefined);
    } else {
      assert.equal((result as { block: boolean }).block, true);
      assert.match(
        (result as { reason: string }).reason,
        state === "dirty"
          ? /has unsaved edits/
          : /could not verify all open tabs/,
      );
    }
  }
});

test("an offline target check after a live nested inventory cannot excuse a missing snapshot", async () => {
  const h = extensionHarness({
    queryOpenTabsDirty: async () => "clean",
    fingerprintFile: async () => {
      throw new Error("unreadable");
    },
    queryDirty: async () => "offline",
  });
  const result = await h.emit(
    "tool_call",
    {
      parentToolCallId: "outer",
      toolCallId: "inner",
      toolName: "write",
      input: { path: "target.md" },
    },
    h.context,
  );
  assert.equal((result as { block: boolean }).block, true);
});

test("direct writes and nested edits keep their per-file checks", async () => {
  let openTabChecks = 0;
  const harness = extensionHarness({
    queryOpenTabsDirty: async () => {
      openTabChecks += 1;
      return "dirty";
    },
  });
  assert.equal(
    await harness.emit(
      "tool_call",
      {
        toolName: "write",
        toolCallId: "direct",
        input: { path: "other.md" },
      },
      harness.context,
    ),
    undefined,
  );
  assert.equal(
    await harness.emit(
      "tool_call",
      {
        parentToolCallId: "codemode-call",
        toolName: "edit",
        toolCallId: "codemode-call/2",
        input: { path: "other.md" },
      },
      harness.context,
    ),
    undefined,
  );
  assert.equal(openTabChecks, 0);
});

test("blocks a later mutation in a batch after another tool waited", async () => {
  let fingerprint = "before";
  let otherDirty = true;
  let releaseWait: (() => void) | undefined;
  const harness = extensionHarness({
    fingerprintFile: async (path) =>
      path.endsWith("target.md") ? fingerprint : "other",
    queryDirty: async (path) =>
      path.endsWith("other.md") && otherDirty ? "dirty" : "clean",
    delay: () =>
      new Promise((resolve) => {
        releaseWait = resolve;
      }),
  });
  await harness.emit(
    "message_end",
    {
      message: {
        role: "assistant",
        content: [
          {
            type: "toolCall",
            id: "first",
            name: "read",
            arguments: { path: "other.md" },
          },
          {
            type: "toolCall",
            id: "second",
            name: "write",
            arguments: { path: "target.md", content: "stale" },
          },
        ],
      },
    },
    harness.context,
  );
  const first = harness.emit(
    "tool_call",
    { toolName: "read", toolCallId: "first", input: { path: "other.md" } },
    harness.context,
  );
  await new Promise((resolve) => setTimeout(resolve, 0));
  assert.equal(typeof releaseWait, "function");
  fingerprint = "human save";
  otherDirty = false;
  releaseWait?.();
  assert.equal(await first, undefined);
  const second = (await harness.emit(
    "tool_call",
    {
      toolName: "write",
      toolCallId: "second",
      input: { path: "target.md", content: "stale" },
    },
    harness.context,
  )) as { block: boolean; reason: string };
  assert.equal(second.block, true);
  assert.match(second.reason, /Another file tool/);
});

test("fails closed on an unsnapshotted mutation after another call waited", async () => {
  let dirty = true;
  let releaseWait: (() => void) | undefined;
  const harness = extensionHarness({
    queryDirty: async (path) =>
      path.endsWith("read.md") && dirty ? "dirty" : "clean",
    delay: () =>
      new Promise((resolve) => {
        releaseWait = resolve;
      }),
  });
  const pending = harness.emit(
    "tool_call",
    { toolName: "read", toolCallId: "first", input: { path: "read.md" } },
    harness.context,
  );
  await new Promise((resolve) => setTimeout(resolve, 0));
  dirty = false;
  releaseWait?.();
  await pending;
  const result = (await harness.emit(
    "tool_call",
    { toolName: "write", toolCallId: "second", input: { path: "other.md" } },
    harness.context,
  )) as { block: boolean; reason: string };
  assert.equal(result.block, true);
  assert.match(result.reason, /cannot verify the original/);
});

test("a failed snapshot is excused only on first-contact offline without a dirty wait", async () => {
  const write = { name: "write", path: "unreadable.md" };
  for (const [preflight, dispatch, allowed] of [
    [undefined, "offline", true],
    ["offline", "offline", true],
    ["clean", "offline", false],
    ["unavailable", "offline", false],
    ["dirty", "offline", false],
    [undefined, "cancel", false],
    ["dirty", "clean", false],
    [undefined, "dirty", false],
    [undefined, "clean", false],
    [undefined, "unavailable", false],
  ] as const) {
    const controller = new AbortController();
    let dispatching = false;
    let checks = 0;
    let snapshots = 0;
    const h = extensionHarness({
      fingerprintFile: async () => {
        if (++snapshots > 1) return "too late for a baseline";
        throw new Error("cannot read target");
      },
      queryDirty: async (path) => {
        if (!dispatching)
          return path.endsWith("/unreadable.md") && preflight
            ? preflight
            : "offline";
        if (++checks > 1) return "clean";
        if (dispatch === "cancel") {
          controller.abort();
          return "offline";
        }
        return dispatch;
      },
    });
    if (preflight) await h.preflight(write, { name: "read", path: "other.md" });
    dispatching = true;
    const result = await h.dispatch(write, controller.signal);
    if (allowed) assert.equal(result, undefined);
    else assert.equal(result?.block, true);
    assert.equal(checks, 1);
    assert.equal(snapshots, 1);
  }
});

test("losing the viewer after a sibling waited does not excuse a failed batch snapshot", async () => {
  const read = { name: "read", path: "other.md" };
  const edit = { name: "edit", path: "target.md" };
  let dirty = true;
  const h = extensionHarness({
    fingerprintFile: async () => {
      throw new Error("unreadable at batch start");
    },
    queryDirty: async (path) =>
      path.endsWith("/other.md") ? (dirty ? "dirty" : "clean") : "offline",
    delay: async () => {
      dirty = false;
    },
  });
  await h.preflight(read, edit);
  assert.equal(await h.dispatch(read), undefined);
  assert.equal((await h.dispatch(edit))?.block, true);
});

test("allows a new file that remained absent through the batch", async () => {
  const harness = extensionHarness({
    fingerprintFile: async () => {
      throw Object.assign(new Error("missing"), { code: "ENOENT" });
    },
    queryDirty: async () => "clean",
  });
  await harness.emit(
    "message_end",
    {
      message: {
        role: "assistant",
        content: [
          {
            type: "toolCall",
            id: "create",
            name: "write",
            arguments: { path: "new.md", content: "new" },
          },
        ],
      },
    },
    harness.context,
  );
  const result = await harness.emit(
    "tool_call",
    {
      toolName: "write",
      toolCallId: "create",
      input: { path: "new.md", content: "new" },
    },
    harness.context,
  );
  assert.equal(result, undefined);
});

test("does not block a same-batch create then edit without a dirty wait", async () => {
  let created = false;
  const harness = extensionHarness({
    fingerprintFile: async () => {
      if (!created)
        throw Object.assign(new Error("missing"), { code: "ENOENT" });
      return "new file";
    },
    queryDirty: async () => "clean",
  });
  await harness.emit(
    "message_end",
    {
      message: {
        role: "assistant",
        content: [
          {
            type: "toolCall",
            id: "create",
            name: "write",
            arguments: { path: "new.md", content: "new" },
          },
          {
            type: "toolCall",
            id: "revise",
            name: "edit",
            arguments: { path: "new.md", oldText: "new", newText: "revised" },
          },
        ],
      },
    },
    harness.context,
  );
  assert.equal(
    await harness.emit(
      "tool_call",
      { toolName: "write", toolCallId: "create", input: { path: "new.md" } },
      harness.context,
    ),
    undefined,
  );
  created = true;
  assert.equal(
    await harness.emit(
      "tool_call",
      { toolName: "edit", toolCallId: "revise", input: { path: "new.md" } },
      harness.context,
    ),
    undefined,
  );
});

test("only guards direct file tools and allows work without a viewer", async () => {
  const queried: string[] = [];
  const harness = extensionHarness({
    queryDirty: async (path) => {
      queried.push(path);
      return "offline";
    },
  });
  await harness.emit("session_start", { reason: "startup" }, harness.context);
  assert.equal(
    await harness.emit(
      "tool_call",
      { toolName: "read", toolCallId: "read", input: { path: "@notes.md" } },
      harness.context,
    ),
    undefined,
  );
  await harness.emit(
    "tool_call",
    {
      toolName: "bash",
      toolCallId: "bash",
      input: { command: "cat notes.md" },
    },
    harness.context,
  );
  assert.deepEqual(queried, ["/tmp/project/notes.md"]);
});

test("cancels a dirty-file wait without running the tool", async () => {
  const controller = new AbortController();
  const harness = extensionHarness({
    queryDirty: async () => "dirty",
    delay: (_ms, signal) =>
      new Promise((_resolve, reject) => {
        signal?.addEventListener("abort", () => reject(new Error("canceled")), {
          once: true,
        });
      }),
  });
  await harness.emit("session_start", { reason: "startup" }, harness.context);
  const pending = harness.emit(
    "tool_call",
    { toolName: "read", toolCallId: "read", input: { path: "draft.md" } },
    { ...harness.context, signal: controller.signal },
  );
  await new Promise((resolve) => setTimeout(resolve, 0));
  controller.abort();
  const result = (await pending) as { block: boolean; reason: string };
  assert.equal(result.block, true);
  assert.match(result.reason, /Canceled while waiting/);
});

test("session shutdown cancels an outstanding dirty-file wait", async () => {
  const harness = extensionHarness({
    queryDirty: async () => "dirty",
    delay: (_ms, signal) =>
      new Promise((_resolve, reject) => {
        signal?.addEventListener("abort", () => reject(new Error("shutdown")), {
          once: true,
        });
      }),
  });
  await harness.emit("session_start", { reason: "startup" }, harness.context);
  const pending = harness.emit(
    "tool_call",
    { toolName: "edit", toolCallId: "pending", input: { path: "draft.md" } },
    harness.context,
  );
  await new Promise((resolve) => setTimeout(resolve, 0));
  await harness.emit("session_shutdown", { reason: "reload" }, harness.context);
  const result = (await pending) as { block: boolean; reason: string };
  assert.equal(result.block, true);
  assert.match(result.reason, /Canceled while waiting/);
});

test("does not silently resume when the viewer disappears or lacks dirty status", async () => {
  for (const afterDirty of ["offline", "unavailable", "unsupported"] as const) {
    let state: ViewerDirtyState = "dirty";
    let releaseWait: (() => void) | undefined;
    const harness = extensionHarness({
      queryDirty: async () => state,
      delay: () =>
        new Promise((resolve) => {
          releaseWait = resolve;
        }),
    });
    const pending = harness.emit(
      "tool_call",
      {
        toolName: "write",
        toolCallId: afterDirty,
        input: { path: "draft.md" },
      },
      harness.context,
    );
    await new Promise((resolve) => setTimeout(resolve, 0));
    assert.equal(typeof releaseWait, "function");
    state = afterDirty;
    releaseWait?.();
    const result = (await pending) as { block: boolean; reason: string };
    assert.equal(result.block, true);
    assert.match(result.reason, /Galley Proof/);
  }
});

test("a snapshot from a replaced session cannot poison the next tool batch", async () => {
  let finish: ((fingerprint: string) => void) | undefined;
  let reads = 0;
  let checks = 0;
  const harness = extensionHarness({
    queryDirty: async () => (++checks === 1 ? "dirty" : "clean"),
    fingerprintFile: async () => {
      if (++reads === 1)
        return new Promise((done) => {
          finish = done;
        });
      return "current";
    },
  });
  await harness.emit("session_start", {}, harness.context);
  const pending = harness.emit(
    "message_end",
    {
      message: {
        role: "assistant",
        content: [
          {
            type: "toolCall",
            id: "same-id",
            name: "write",
            arguments: { path: "draft.md" },
          },
        ],
      },
    },
    harness.context,
  );
  await new Promise((done) => setImmediate(done));
  await harness.emit("session_shutdown", {}, harness.context);
  await harness.emit("session_start", {}, harness.context);
  finish?.("old");
  await pending;
  assert.equal(
    await harness.emit(
      "tool_call",
      { toolName: "write", toolCallId: "same-id", input: { path: "draft.md" } },
      harness.context,
    ),
    undefined,
  );
});

interface FileCall {
  name: string;
  path: string;
  id?: string;
}

interface HarnessOverrides {
  send?(request: ViewerRequest, signal?: AbortSignal): Promise<boolean>;
  queryDirty?(path: string, signal?: AbortSignal): Promise<ViewerDirtyState>;
  queryOpenTabsDirty?(signal?: AbortSignal): Promise<ViewerDirtyState>;
  fingerprintFile?(path: string, signal?: AbortSignal): Promise<string>;
  delay?(milliseconds: number, signal?: AbortSignal): Promise<void>;
}

function extensionHarness(overrides: HarnessOverrides) {
  const handlers = new Map<
    string,
    Array<(event: unknown, context: Context) => unknown>
  >();
  let nextID = 0;
  const extension = createGalleyProofExtension({
    transport: createViewerTransport({
      profile: "default",
      socketPath: "/nonexistent/galley-test.sock",
      application: "/nonexistent.app",
    }),
    newID: () => `id-${++nextID}`,
    send: async () => true,
    queryDirty: async () => "clean",
    queryOpenTabsDirty: async () => "clean",
    fingerprintFile: async () => "unchanged",
    delay: async () => {},
    ...overrides,
  });
  extension({
    events: { on() {} },
    registerTool() {},
    on(name: string, handler: (event: unknown, context: Context) => unknown) {
      handlers.set(name, [...(handlers.get(name) ?? []), handler]);
    },
  } as never);

  const context: Context = {
    cwd: "/tmp/project",
    sessionManager: {
      getSessionId: () => "session-1",
      getSessionFile: () => "/tmp/session-1.jsonl",
    },
  };

  return {
    context,
    async preflight(...calls: FileCall[]) {
      await this.emit(
        "message_end",
        {
          message: {
            role: "assistant",
            content: calls.map(({ name, path, id = name }) => ({
              type: "toolCall",
              id,
              name,
              arguments: { path },
            })),
          },
        },
        context,
      );
    },
    async dispatch({ name, path, id = name }: FileCall, signal?: AbortSignal) {
      return (await this.emit(
        "tool_call",
        { toolName: name, toolCallId: id, input: { path } },
        { ...context, signal },
      )) as { block: true; reason: string } | undefined;
    },
    async emit(
      name: string,
      event: unknown,
      eventContext: Context,
    ): Promise<unknown> {
      for (const handler of handlers.get(name) ?? []) {
        const result = await handler(event, eventContext);
        if (result && typeof result === "object" && "block" in result) {
          return result;
        }
      }
    },
  };
}

interface Context {
  cwd: string;
  signal?: AbortSignal;
  hasUI?: boolean;
  mode?: string;
  ui?: {
    notify(message: string, type?: string): void;
    setStatus(key: string, text: string | undefined): void;
  };
  sessionManager: {
    getSessionId(): string;
    getSessionFile(): string;
  };
}
