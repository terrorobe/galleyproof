import assert from "node:assert/strict";
import {
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { createGalleyProofExtension } from "./galley.ts";
import type { ViewerRequest } from "./protocol.ts";
import { installedPiModule } from "./test/installed-pi.ts";
import { createViewerTransport, ViewerError } from "./transport.ts";

const valid = {
  ok: true,
  running: true,
  protocolVersion: 3,
  profile: "test",
  tabs: [],
};

async function fixture() {
  const directory = mkdtempSync(join(tmpdir(), "galley-transport-"));
  const socketPath = join(directory, "control.sock");
  const requests: ViewerRequest[] = [];
  // An undefined reply leaves the socket open until the client deadline.
  let response: (
    request: ViewerRequest,
  ) => string | undefined | Promise<string> = () =>
    `${JSON.stringify(valid)}\n`;
  const server = createServer((connection) => {
    connection.once("data", async (buffer) => {
      const request = JSON.parse(buffer.toString()) as ViewerRequest;
      requests.push(request);
      const payload = await response(request);
      if (payload !== undefined && !connection.destroyed)
        connection.end(payload);
    });
  });
  await new Promise<void>((done) => server.listen(socketPath, done));
  return {
    directory,
    requests,
    socketPath,
    set response(value: typeof response) {
      response = value;
    },
    transport: createViewerTransport({
      profile: "test",
      socketPath,
      application: "/unused-test-viewer.app",
    }),
    async close() {
      await new Promise<void>((done) => server.close(() => done()));
      rmSync(directory, { recursive: true, force: true });
    },
  };
}

function classified(kind: ViewerError["kind"]) {
  return (error: unknown) =>
    error instanceof ViewerError && error.kind === kind;
}

test("transport classifies actual viewer responses without collapsing failures into offline", async () => {
  const f = await fixture();
  try {
    assert.deepEqual(await f.transport.request({ command: "list" }), valid);
    for (const payload of [null, [], "wrong shape"]) {
      f.response = () => `${JSON.stringify(payload)}\n`;
      await assert.rejects(
        f.transport.request({ command: "list" }),
        classified("unavailable"),
      );
    }
    for (const response of ["not-json\n", "", '{"ok":true}']) {
      f.response = () => response;
      await assert.rejects(
        f.transport.request({ command: "list" }),
        classified("unavailable"),
      );
    }
    for (const payload of [
      {},
      { ok: true },
      { ...valid, protocolVersion: 2 },
      { ...valid, profile: "default" },
      { ...valid, protocolVersion: 2, ok: false },
    ]) {
      f.response = () => `${JSON.stringify(payload)}\n`;
      await assert.rejects(
        f.transport.request({ command: "list" }),
        classified("incompatible"),
      );
    }
    for (const payload of [
      { ...valid, ok: false },
      { ...valid, running: false },
      { ...valid, ok: undefined },
    ]) {
      f.response = () => `${JSON.stringify(payload)}\n`;
      await assert.rejects(
        f.transport.request({ command: "list" }),
        classified("rejected"),
      );
    }
    f.response = () =>
      `${JSON.stringify({ ...valid, ok: false, error: "Denied" })}\n`;
    await assert.rejects(f.transport.request({ command: "list" }), {
      kind: "rejected",
      message: "Denied",
    });
  } finally {
    await f.close();
  }
  await assert.rejects(
    f.transport.request({ command: "list" }),
    classified("offline"),
  );
});

test("file guards retry only the timed-out read and honor its live dirty result", async () => {
  const f = await fixture();
  const path = "/draft.md";
  try {
    f.response = async () => {
      const first = f.requests.length === 1;
      await new Promise((done) => setTimeout(done, first ? 1200 : 400));
      return `${JSON.stringify({ ...valid, dirty: !first })}\n`;
    };
    assert.equal(await f.transport.queryDirty(path), "dirty");
    assert.deepEqual(
      f.requests.map((r) => r.command),
      ["checkDirty", "checkDirty"],
    );
    f.requests.length = 0;
    f.response = () => "not-json\n";
    await assert.rejects(
      f.transport.queryDirty(path),
      /checkDirty: Invalid JSON response/,
    );
    assert.equal(f.requests.length, 1);
  } finally {
    await f.close();
  }
});

test("a second deadline or a missing viewer on retry never clears a guard", async () => {
  const f = await fixture();
  try {
    f.response = () => undefined;
    await assert.rejects(
      f.transport.queryDirty("/draft.md"),
      /checkDirty retry .*No response within 3000 ms/,
    );
    assert.equal(f.requests.length, 2);
    f.response = () => {
      rmSync(f.socketPath);
      return undefined;
    };
    await assert.rejects(
      f.transport.queryOpenTabsDirty(),
      /list retry .*not running/,
    );
  } finally {
    await f.close();
  }
});

test("scoped guards require a fresh live boolean, even from legacy full replies", async () => {
  const f = await fixture();
  const path = "/draft.md";
  try {
    for (const [dirty, expected] of [
      [false, "clean"],
      [true, "dirty"],
      [undefined, "unsupported"],
      [0, "unsupported"],
    ] as const) {
      f.response = () =>
        `${JSON.stringify({ ...valid, tabs: [{ path, dirty: !dirty }], dirty })}\n`;
      assert.equal(await f.transport.queryDirty(path), expected);
    }
    assert.ok(
      f.requests.every((r) => r.command === "checkDirty" && r.path === path),
    );
  } finally {
    await f.close();
  }
});

test("a path guard cannot clear an invalid target or mismatched responder", async () => {
  const f = await fixture();
  try {
    for (const path of ["", "draft.md", "/bad\u0000path"]) {
      await assert.rejects(f.transport.queryDirty(path), /absolute file path/);
    }
    assert.equal(f.requests.length, 0);
    f.response = () =>
      `${JSON.stringify({ ...valid, dirty: false, profile: "other" })}\n`;
    await assert.rejects(
      f.transport.queryDirty("/draft.md"),
      /checkDirty: .*profile test/,
    );
    assert.equal(f.requests.length, 1);
  } finally {
    await f.close();
  }
});

test("nested guards reject an incomplete inventory or loss after a successful listing", async () => {
  const f = await fixture();
  try {
    for (const tabs of [
      undefined,
      [{}],
      [{ path: "" }],
      [{ path: "relative" }],
    ]) {
      f.response = () => `${JSON.stringify({ ...valid, tabs })}\n`;
      await assert.rejects(
        f.transport.queryOpenTabsDirty(),
        /omitted open tabs/,
      );
    }
    f.response = (request) => {
      assert.equal(request.listDetail, "paths");
      rmSync(f.socketPath);
      return `${JSON.stringify({ ...valid, tabs: [{ path: "/draft.md" }] })}\n`;
    };
    await assert.rejects(
      f.transport.queryOpenTabsDirty(),
      /checkDirty: .*not running/,
    );
  } finally {
    await f.close();
  }
});

test("Pi blocks a codemode write for an unrelated dirty tab but allows a standalone write", {
  timeout: 30_000,
}, async (t) => {
  const f = await fixture();
  t.after(() => f.close());
  const cwd = realpathSync(f.directory);
  const target = join(cwd, "output.txt");
  const draft = join(cwd, "draft.md");
  writeFileSync(target, "original");
  writeFileSync(draft, "last saved draft");
  let draftDirty = true;
  f.response = ({ command, path }) =>
    `${JSON.stringify({
      ...valid,
      tabs: [{ path: draft }],
      dirty: command === "checkDirty" && path === draft && draftDirty,
    })}\n`;

  // Only the assistant messages and viewer replies are scripted. The codemode
  // worker calls Pi's built-in write through the session's tool dispatcher.
  const pi: typeof import("@earendil-works/pi-coding-agent") =
    await installedPiModule("dist/index.js");
  const { fauxProvider, fauxAssistantMessage, fauxToolCall } =
    await installedPiModule(
      "node_modules/@earendil-works/pi-ai/dist/providers/faux.js",
    );
  const faux = fauxProvider();
  const modelRuntime = await pi.ModelRuntime.create({
    authPath: join(cwd, "auth.json"),
    modelsPath: null,
    refreshOnCreate: false,
  });
  modelRuntime.registerNativeProvider(faux.provider);
  const settings = {
    cwd,
    agentDir: join(cwd, "agent"),
    settingsManager: pi.SettingsManager.inMemory({ retry: { enabled: false } }),
  };
  const resourceLoader = new pi.DefaultResourceLoader({
    ...settings,
    noExtensions: true,
    noSkills: true,
    noThemes: true,
    noPromptTemplates: true,
    noContextFiles: true,
    extensionFactories: [
      pi.createCodemodeExtension({ models: false }),
      createGalleyProofExtension({ transport: f.transport }),
    ],
  });
  await resourceLoader.reload();
  const { session } = await pi.createAgentSession({
    ...settings,
    resourceLoader,
    modelRuntime,
    model: faux.getModel(),
    sessionManager: pi.SessionManager.inMemory(cwd),
    tools: ["write", "codemode"],
  });
  t.after(() => session.dispose());
  await session.bindExtensions({ mode: "print" });

  async function write(via: "write" | "codemode", content: string) {
    const args = { path: "output.txt", content };
    const script = {
      code: `return await tools.write(${JSON.stringify(args)})`,
    };
    const call = fauxToolCall(via, via === "write" ? args : script);
    faux.setResponses([
      fauxAssistantMessage(call, { stopReason: "toolUse" }),
      fauxAssistantMessage("Done"),
    ]);
    await session.prompt("Write the output.");
    const result = session.messages.find(
      (m) => m.role === "toolResult" && m.toolCallId === call.id,
    );
    assert.ok(result?.role === "toolResult", `No Pi tool result for ${via}`);
    return result;
  }

  const blocked = await write("codemode", "nested");
  assert.equal(blocked.isError, true);
  assert.match(
    blocked.content
      .filter((block) => block.type === "text")
      .map((block) => block.text)
      .join("\n"),
    /nested write.*unsaved edits/,
  );
  assert.equal(readFileSync(target, "utf8"), "original");

  f.requests.length = 0;
  assert.equal((await write("write", "direct")).isError, false);
  assert.equal(readFileSync(target, "utf8"), "direct");
  assert.deepEqual(
    f.requests.filter((r) => r.command === "checkDirty").map((r) => r.path),
    [target],
  );

  draftDirty = false;
  assert.equal((await write("codemode", "nested")).isError, false);
  assert.equal(readFileSync(target, "utf8"), "nested");
});

test("canceling a guard interrupts an unanswered retry", async () => {
  const f = await fixture();
  const controller = new AbortController();
  try {
    f.response = () => {
      if (f.requests.length === 2)
        controller.abort(new Error("test cancellation"));
      return undefined;
    };
    await assert.rejects(
      f.transport.queryDirty("/draft.md", controller.signal),
      /test cancellation/,
    );
  } finally {
    await f.close();
  }
});

test("Git-bearing requests do not extend probe, document-only or background deadlines", async () => {
  const f = await fixture();
  const session = { id: "session", clientID: "client", cwd: "/checkout" };
  let slow = "list";
  try {
    f.response = async (request) => {
      if (request.command === slow)
        await new Promise((done) => setTimeout(done, 1200));
      return `${JSON.stringify({ ...valid, review: {} })}\n`;
    };
    await assert.rejects(
      f.transport.review(session, { action: "claim", checkout: session.cwd }),
      /No response within 1000 ms/,
    );
    assert.ok(f.requests.every((request) => request.command === "list"));
    slow = "review";
    const operations = [
      { action: "claim", title: "Docs" },
      {
        action: "stage",
        workspaceID: "docs",
        epoch: "e",
        checkpoint: { id: "c" },
      },
      { action: "heartbeat", interactive: true, cwd: session.cwd },
    ] as const;
    await Promise.all(
      operations.map((operation) =>
        assert.rejects(
          f.transport.review(session, operation),
          /No response within 1000 ms/,
        ),
      ),
    );
  } finally {
    await f.close();
  }
});

test("transport validates both mutation preflight and the mutation response", async () => {
  const f = await fixture();
  const registration: ViewerRequest = {
    command: "sessionRegister",
    sessionID: "session",
    clientID: "client",
    activityActive: false,
    activityGeneration: 4,
  };
  try {
    f.response = () => `${JSON.stringify({ ...valid, profile: "wrong" })}\n`;
    assert.equal(await f.transport.send(registration), false);
    assert.deepEqual(
      f.requests.map((request) => request.command),
      ["list"],
    );
    f.requests.length = 0;
    f.response = (request) =>
      `${JSON.stringify(request.command === "list" ? valid : { ...valid, protocolVersion: 2 })}\n`;
    await assert.rejects(
      f.transport.request(registration),
      classified("incompatible"),
    );
    assert.deepEqual(f.requests, [
      { command: "list", listDetail: "probe" },
      { ...registration, protocolVersion: 3 },
    ]);
    f.response = () => `${JSON.stringify(valid)}\n`;
    assert.equal(await f.transport.send(registration), true);
  } finally {
    await f.close();
  }
});
