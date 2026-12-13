# Agent API · protocol 3

Galley Proof is a local review surface for a coding agent. Pi is the reference client. Other agents can speak the same protocol without importing Pi or running a second copy of the app.

## Try it without Pi

Start Galley Proof, then run the [standard-library Python client](../examples/probe.py) from the checkout:

```sh
python3 examples/probe.py README.md
```

It negotiates the default profile, queries the review state for a new identity and checks for unsaved edits to the named file. It never claims a workspace or submits a change. For a full round trip, see the [executable client fixture](../scripts/test-native-review-bridge.mjs) and [native integration test](../Tests/GalleyProofTests/ReviewWireIntegrationTests.swift).

## Transport

- Use an `AF_UNIX` stream socket. The default endpoint is `~/Library/Application Support/Galley Proof/control.sock`. A named profile appends `-<name>` to the directory name. Never fall back to another profile after a failed request.
- Open one connection per request. Write one UTF-8 JSON object followed by LF, read one JSON line and close. Don't pipeline. Keep the request, including LF, within 1 MiB. Bound reads and set timeouts. The reference client allows 8 MiB per response and a longer deadline for Git resolution.
- Before a mutation send `{"command":"list","listDetail":"probe"}`. Require `ok: true`, `running: true`, `protocolVersion: 3` and the expected `profile` on the probe and the actual reply. On failure, surface `error`; don't treat a timeout as confirmation or a reason to create a second workspace.
- Before changing an open file, send `{"command":"checkDirty","protocolVersion":3,"path":"/absolute/file.md"}`. A missing or non-boolean `dirty` isn't a clean result. Wait for a human to resolve unsaved edits and re-read before writing. This advisory check doesn't lock the file.

## Present a draft

The host assigns a persistent `sessionID` to the conversation and a fresh `clientID` to each process. Keep those values out of model-generated tool arguments. For each step below, put the object in the `review` field of the [envelope](#envelope-and-identity). Use a unique `requestID` per operation; on an uncertain outcome retry only the same operation with the same ID and payload.

1. Send `{"action":"heartbeat","interactive":true,"cwd":"/absolute/project"}`. Continue renewing while the interactive client is alive.
2. Send `{"action":"claim","title":"Review the timetable"}`. For a Git review include an absolute `checkout` instead of creating a document-only workspace. Save the returned `review.workspaces[0].id` and `epoch`. To update the same review later, claim by `workspaceID`.
3. Stage a checkpoint using the returned values and a fresh checkpoint ID. The following objects illustrate successive operations, not a batch:

```json
{"action":"stage","workspaceID":"W","epoch":"E","checkpoint":{"id":"C","drafts":[{"path":"/absolute/project/plan.md","role":"body"}],"focus":true}}
```

```json
{"action":"publish","workspaceID":"W","epoch":"E","checkpointID":"C"}
```

4. Publish only when the agent finishes its edits. Check `{"action":"state","workspaceID":"W"}`. Only `displayedCheckpointID == "C"` confirms presentation. A pending checkpoint can have a `blockedReason`. Resolve the blocker in this workspace.
5. Poll `receive`. Persist each submitted batch in its recipient conversation before `receipt`. Deliver it once, read the referenced changes, and only then `acknowledge` their exact IDs and revisions. Receiving feedback doesn't authorize publishing, pushing or editing anything.
6. On shutdown, send `disconnect`. A future process for the same conversation gets a new client ID and must reclaim its workspace. Don't transfer feedback to another session.

Review control uses the viewer's user-only Unix socket. It never mutates the checkout, deletes source files, posts to GitHub, or submits human feedback on behalf of an agent. Document association uses explicit attachments and `written` receipts for already-open files; there is no session auto-open operation.

## Envelope and identity

```json
{"command":"review","protocolVersion":3,"profile":"default","sessionID":"conversation-id","clientID":"runtime-uuid","requestID":"operation-uuid","review":{"action":"state"}}
```

Responses include `protocolVersion`, `ok`, `running`, `profile` (`"default"` or the exact profile name), and optional `error`. Review responses carry `review: {workspaces: [...], batches: [...]}`. Missing arrays are empty. The bridge validates both profile and protocol before issuing mutations. It supplies session and client identity from Pi, never from model tool arguments.

A plain `list` returns the full tab and review inventory. Clients can request `listDetail: "probe"` to verify the endpoint or `listDetail: "paths"` to enumerate open documents without review state. A protocol-3 viewer that predates `listDetail` can return its full inventory instead. Dirty checks, registration, activity notifications, and review operations return their own results without a window snapshot.

A heartbeat identifies a healthy interactive runtime and renews its connection for 20 seconds. A successful heartbeat returns `review.supportsTargetURL` and `review.supportsReveal`; omit optional capabilities unless advertised. Heartbeats run every five seconds while its TUI is alive, independently of model activity. A live but idle TUI remains an active owner. Session shutdown sends `disconnect`. A reconnecting runtime must claim again; stale epochs cannot manage a workspace. Lease state is not inferred from a persisted session file. On viewer restart, saved owners receive a reconnect grace period before another session can claim their workspaces. Healthy renewals and empty feedback polls do not refresh unrelated review windows. The viewer reconciles lease expiry independently and rechecks interaction gates for published checkpoints.

## Session activity

To group edits to associated documents into one history version per agent run, send these top-level commands. Each request includes `protocolVersion: 3`, `sessionID` and `clientID`. Use the same IDs as the review connection. Do not wrap these commands in `review`.

```json
{"command":"sessionRegister","protocolVersion":3,"sessionID":"conversation-id","clientID":"runtime-uuid","activityGeneration":0,"activityActive":false}
```

| Command | Additional fields and timing |
| --- | --- |
| `sessionRegister` | Register at startup. `cwd` and `sessionFile` are optional strings. Supply `activityGeneration` (a nonnegative integer) and `activityActive` (a boolean) together or omit both. Repeat the current state after each successful heartbeat to recover missed notifications. |
| `sessionActivityStart` | Increment `activityGeneration` for each run, starting at `1`. Send that positive integer before editing. |
| `sessionActivitySettled` | Send the same `activityGeneration` when the run ends, including cancellation. |
| `sessionShutdown` | After `disconnect`, remove the current registration and settle any remaining activity. No extra fields required. |

Start and settle require a matching registration. The viewer ignores older generations. Explicit settlement ends that generation; a delayed start cannot reopen it. Lease expiry, disconnect or takeover settles active work. A healthy registration can resume a generation interrupted only by lease expiry. These commands neither acknowledge edits nor publish checkpoints. Use `publish` separately when the run succeeds.

## Operations

Every operation is the value of `review` and has the following wire shape. Optional fields may be omitted, not sent with unrelated values.

- `heartbeat`: `{action, interactive: true, sessionFile?: string, cwd: string}`. Registers/renews this runtime; does not start or focus a workspace.
- `claim`: `{action, workspaceID?: string, checkout?: string, title?: string}`. Returns the workspace and a fresh/current `epoch`. A checkout is canonicalized and has one workspace. Without a checkout, a new named document workspace is created; its ID is derived from the stable request ID. Claiming an existing healthy owner's workspace fails. The current owner can explicitly `release` to permit handoff. Reclaiming an inactive workspace does not retarget outstanding feedback.
- `state`: `{action, workspaceID?: string}`. Returns safe workspace metadata, not unsent annotation bodies or editor buffers. Without an ID, returns this session's workspaces.
- `reveal`: `{action, workspaceID}`. With an interactive connection, focus this exact open review in its existing window group. A recorded owner must be the calling session; an unowned review stays unowned. Reveal does not claim, so a reconnecting session can show the existing view without invalidating its pending checkpoint. It checks for a live window and safe focus before switching. Unknown and closed workspaces fail; replaying the same request ID does not refocus. Heartbeat advertises `supportsReveal` for this operation.
- `stage`: `{action, workspaceID, epoch, checkpoint: {id, title?: string, targetURL?: string, comparison?: Comparison, drafts?: Attachment[], remove?: string[], detach?: string[], order?: string[], selected?: string, focus?: boolean}}`. `selected` is `"code"` or an attached absolute document path. Missing attachment lists do not remove existing drafts. `remove` closes only listed attachments, never files. `detach` returns listed drafts to standalone windows. `order` orders listed attachments, retaining unlisted attachments. A stage replaces this owner's pending checkpoint but does not change the displayed review. An exact stage retry by the same live owner returns current state without reading Git again; moving or deleting a ref does not change the staged endpoints. Invalid operations and ownership collisions are rejected before application. `focus` defaults to false. An explicit `focus: true` selects the outer workspace tab and activates the viewer only after presentation and focus gates pass; `selected` remains an inner-view choice. With `focus: false`, a new workspace joins the review tab group in the background, and existing workspaces retain their outer selection and grouping.
- `publish`: `{action, workspaceID, epoch, checkpointID}`. Marks that exact staged checkpoint ready. The Pi bridge sends this from `agent_settled`, not merely after a write or low-level `agent_end`. Repeated publication of the same checkpoint cannot reopen/refocus it again. Superseded checkpoints cannot publish. Ready checkpoints remain pending while human changes are unacknowledged, editors are active, a close is pending, or the interaction policy blocks replacement.
- `acknowledge`: `{action, workspaceID, epoch, changes: [{id, revision}]}`. The model explicitly acknowledges these exact human revisions after reading/processing them. A newer revision remains blocked. Saved document edits can be acknowledged; unsaved edits and unsubmitted annotations cannot. Annotation/feedback revisions must first be delivered to this session. A resent batch can contain an exact saved reference no longer listed in `state`. Use the reference from the delivered batch, not the current revision of that resource. Delivery receipts alone are not acknowledgment.
- `written`: `{action, path, revision}`. Records the SHA-256 hex digest observed after a successful built-in Markdown file mutation by this runtime. It can classify a matching external file notification as an agent write, but never clears a viewer-originated human edit. It is not model-callable and does not acknowledge feedback.
- `receive`: `{action}`. Returns submitted feedback batches addressed to this session, including across reconnects. It never returns unsent feedback or another session's batches.
- `receipt`: `{action, batchID}`. Confirms durable receipt in Pi. Does not clear the human-change gate. The original recipient can retry a confirmed receipt after cleanup, including from a reconnected client with a new request ID. Unknown batch IDs and receipts from other sessions are rejected.
- `close`: `{action, workspaceID, epoch}`. Closes only the owner's named workspace, cancels pending publication, and releases the lease. The viewer checks the live presentation and human-change gates before committing the closed state. A blocked close does not prompt, discard, acknowledge, or retire the review. The success response identifies the closed workspace with no owner or pending checkpoint.
- `release`: `{action, workspaceID, epoch}`. Explicitly releases this owner's workspace without closing it or discarding anything.
- `disconnect`: `{action}`. Expires only this runtime's connection. Does not discard staged work or change any feedback recipient.

`Comparison` is `{scope, base, target, sinceDivergence, includeUntracked}` with scope `committed`, `staged`, `unstaged`, `uncommitted`, `branchAndLocal`, or `custom`. Defaults match the native comparison picker. Immutable endpoints are resolved before a checkpoint is offered; mutable comparisons remain explicitly provisional and read current index/working-tree contents when applied. Source snapshots are not persisted.

`targetURL` sets the workspace’s main issue or pull request when the checkpoint is applied. Omitting it leaves the existing link alone. A verified primary body can supply the [initial link](guide.md#workspace-issue-or-pr) unless the user has removed it.

`Attachment` is `{path, role}` with role `body` or `draft`. Use a local absolute path ending in `.md` or `.markdown` (case-insensitive). A workspace has at most one body; supporting drafts include issue drafts, comments, and replies without filename inference. Attachment management does not change file contents.

## State and feedback

A workspace state record exposes:

```json
{"id":"workspace-id","title":"Review task","root":null,"epoch":"lease-epoch","ownerSessionID":"pi-session-id","ownerActive":true,"isOpen":true,"drafts":[{"path":"/path/draft.md","role":"body"}],"displayedCheckpointID":null,"pendingCheckpointID":null,"pendingReady":false,"blockedReason":null,"changes":[{"id":"resource-id","revision":"exact-revision","kind":"document","path":"/path/draft.md","saved":true,"submitted":false,"acknowledged":false}]}
```

`epoch` is returned only to the owning runtime. A state response can include unavailable attachment reasons, resolved comparison endpoints and metadata for unsent annotations (file path, ID and revision hash). It does not include draft annotation text or unsaved Markdown text. A change's ID identifies its resource, while revision identifies the exact content/version; neither timing nor array order is an acknowledgment.

Human submission creates an immutable, durable batch:

```json
{"id":"batch-id","workspaceID":"workspace-id","recipientSessionID":"pi-session-id","checkpointID":null,"createdAt":"ISO-8601","changes":[{"id":"resource-id","revision":"exact-revision","kind":"annotation","path":"path/in/repo","saved":true}],"text":"Human-submitted notes with paths and exact anchors","delivered":false}
```

The extension journals received batches in the originating Pi session before sending `receipt`. It queues them as user feedback at a safe boundary, using stable batch IDs to deduplicate polling, reconnection, and restart. It reconstructs receipts and actual delivered messages from the active Pi branch, not abandoned branches. Session replacement cancels old polling, pending publications, and callbacks. User feedback requests a normal response; it is not authorization for an autonomous fix/review loop.

Unsubmitted annotations and unsaved editor buffers remain private. Private non-document feedback drafts persist locally; unsaved Markdown buffers do not. Explicit submission can send saved document-edit references alongside code notes and a general or document note. Notes carry no question/request intent; the stored `kind` field remains for compatibility. A submission targets the displayed session identity; an ownership change never silently rewrites an existing batch's recipient. The human-only **Send to current agent** action confirms the recipient before creating a new immutable batch with the original text and exact change references for the healthy current owner. The original batch remains intact. Forwarding an older revision cannot acknowledge a newer one. The same human-only operation can resend unacknowledged feedback to the current session after a branch change, without automatically replaying abandoned branches.

Structured code annotations and their revision metadata share one authoritative ledger transaction. The profile stores review records in a SQLite WAL database; the wire protocol is version 3. Version-1 repository annotations are imported once when metadata is readable. Matching ledger copies are replaced by the structured record; unmatched saved text stays available as recovered feedback with its original change reference. Disagreeing unsubmitted metadata versions get distinct identities, while immutable submitted batches and their acknowledgment evidence remain unchanged. A failed legacy load retains the ledger text and blocks import.

Committed title, attachments, open/closed state, resource identities, and comparison live in the ledger. A presentation revision distinguishes applied composition from claim-only or pending work; session rows contribute layout only at the matching revision. Legacy session composition is imported once, preserving intentional closes/removals. A failed migration retains the pending session snapshot for explicit retry rather than overwriting it with an empty session. GUI comparison Apply persists before installation, retaining the current comparison on failure. Durable close acceptance precedes buffer discards, and closing multiple reviews commits their close states atomically; application shutdown preserves their open state for restoration.

Once Pi has received a batch and acknowledged every item in it, the viewer prunes the batch automatically, together with each annotation still at the revision that was sent. Cleanup retains the receipt request digests and a compact proof binding the batch to its confirmed recipient. A receipt retry does not restore the batch, permit reuse of its submission ID, or acknowledge any changes. Legacy retirement fences without recipient evidence remain rejections. Undelivered or partly acknowledged batches, notes revised after sending, notes another retained batch still references, and document records stay. Pruning waits while a note editor is open, feedback is being sent, or a close is pending. A closed review need not reopen for cleanup; the ledger can also resume eligible cleanup after restart.

Retirement is a confirmed native human action, not an agent protocol operation. It removes only eligible closed/inactive reviews whose private work is resolved and retained batches are delivered and acknowledged. It reclaims storage, batch, and associated request capacity while retaining compact replay/session/submission fences. Stale confirmation or failed persistence removes nothing. Historical fences remain subject to the ledger byte limit; unassociated legacy requests are retained rather than guessed safe to delete. Source files and captured document versions are outside retirement.

If an unsaved Markdown buffer is unavailable after a crash, its revision remains a blocker. A human can explicitly discard that unavailable tracking record; this does not change files or submitted feedback, and any prior saved human edit still requires acknowledgment.

## Presentation policy

The viewer retains comparison selection in its GUI. A checkpoint's comparison becomes Pi's comparison, which the viewer displays while the human follows Pi, the default. Opening a checkout with no supplied comparison uses an unpinned Uncommitted fallback. This does not create a Pi comparison or count as a manual view choice. After the human chooses another view, a ready checkpoint updates Pi's comparison and marks it as new without replacing the displayed view. A `branchAndLocal` or `committed` comparison whose `base` names a branch (not a commit ID or revision expression) also sets the workspace base for the human's vs-base view, until the human or a later checkpoint chooses another. An already displayed manual vs-base comparison retains its own label and endpoints until the human refreshes or selects the base view again. A ready update may replace an unfocused diff, or a focused diff after one minute without keyboard, click, scroll, or selection interaction. Active feedback composition, comparison/annotation forms, confirmation, selection gestures, live Markdown editors, and unacknowledged human changes override the timer. A read-only Awaiting Pi list does not create a permanent composition gate. Background updates do not reset interaction time or switch away from an actively used Markdown view.

A ready checkpoint may reopen a closed review in the background when the agent finishes relevant requested changes. Bringing the viewer forward requires `focus: true`. Ordinary file writes, heartbeat traffic, polling, and unrelated settlement do not open windows. Attached drafts are not automatically removed by posting status; detection continues to report status. Window closure neither submits nor acknowledges feedback.

## Human presentation

The workspace has one Feedback list. The human sees all eligible notes and saved-document references plus the recipient before Send, and sent batches Pi has not fully acknowledged as one Awaiting Pi line. The native menu opens the list when it is hidden; it submits directly only while the list is visible. At compact widths the inspector becomes an in-window page without recreating the retained reading/editor host. General feedback has an explicit whole-review/document scope; normal navigation does not change it. Nonempty private-draft and recovered-text removal requires confirmation of the unchanged draft. Empty annotation placeholders can be removed immediately.

Before creating a batch, the viewer checks every affected Markdown editor and captures the active code note from its live textarea. Navigation, close and Quit also capture the code note before retiring its editor. Durable local success retires only the submitted private revisions and restores review focus; failed persistence and newer input remain visible. The send receipt and the Awaiting Pi list distinguish local submission, durable Pi receipt, and partial/exact acknowledgment. A viewer-local projection retains positive per-batch processing evidence, including across forwarding, without changing immutable wire batches or exposing private drafts. Historical state without sufficient attribution remains unknown rather than inferred from current-change absence.

Recovery actions remain outside composition. Messages name whether the human must submit/remove a private draft or save/discard an editor, Pi must process/re-present, or the viewer is waiting for interaction-idle time. Saved document revisions retain their direct-read acknowledgment path. No presentation control bypasses the hard gates or turns acknowledgment into approval.

## Pi tool

The `review_workspace` tool offers `present`, `state`, `reveal`, `acknowledge`, `release`, and `close`. Its per-workspace `status` summarizes the pending or applied checkpoint and any blocker for a pending update; the raw checkpoint IDs and change references remain available. An applied checkpoint does not imply the reader selected its comparison. `present` accepts the stage fields plus optional existing workspace ID or checkout/title for claiming. It returns the staged state and publishes only at settlement. The tool obtains epochs and session identity through the bridge; model arguments cannot spoof them. `acknowledge` accepts exact change references returned in state or submitted feedback. The tool never exposes receive, receipt, or written as model operations.

Pi connects to `~/Applications/Galley Proof.app` and the `default` profile without a configuration file. See [Pi connection configuration](guide.md#pi-connection-configuration) for paired application and profile overrides. Configuration errors fail closed without removing file-tool guards. Normal development validates changes and uses `make install` to update the installed application, CLI, and extension, with Pi on the `default` profile. Installation serializes updates for the destination and holds the default profile's lifetime lock across its final ownership check and bundle swap/rollback, retaining the live-editor and Pi-work quit gates. There is no separate development application workflow.
