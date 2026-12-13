# Local repository review design

A review workspace groups a local checkout/worktree or a named document-only review task, an optional
primary body, and supporting Markdown drafts. Code changes occupy the first tab for a checkout;
document-only reviews have an Overview instead. Pi manages composition explicitly; the human retains
comparison selection, reading, editing, and feedback controls. The Markdown renderer, draft version
history, and posting monitor remain separate from the Git review model. The Git backend has no
fetching, network service, language server, or mutation capabilities.

## Workspace ownership and lifecycle

`WorkspaceController` owns both repository workspaces and the single registry of Markdown documents.
Attachments are explicit local file associations, not guesses from filenames, GitHub URLs, or the
focused document. A `DocumentController` owns one `DocumentTab` and its live hosting view; attaching
or detaching it moves that presentation without recreating the editor. A file already attached to
another workspace must be detached first. `ReviewWorkspaceState` retains attachment records and
selection independently of live tab views. Failed restoration creates an unavailable presentation;
its path, role, selection, and error remain saved until explicit retry or removal. Restoration never
lets an unavailable attachment take ownership from another workspace because of restore order.
Review workspaces use native AppKit window tabs, with one workspace per checkout/worktree or
named document-only review. New workspaces join the active or most recently used review group;
existing workspaces keep their group when updated. Native reorder, tear-off, merge, and selection
operate on retained windows, not new presentations. Standalone Markdown uses a distinct, profile-scoped
tabbing identifier so its tabs cannot merge into the outer review strip.

`WorkspacePresentationModel` projects the workspace header, document navigation, feedback, and recovery
state. It does not own persistence. Structured code annotations and their revision gates live together
in the agent review ledger; the repository model only projects them and reports explicit editor
mutations. Loading or refreshing a presentation is never an annotation deletion. Comparison preferences
retain legacy annotation decoding for one-time import, but do not store current annotation edits.

The rename watcher verifies the destination against the open file descriptor. Without that proof,
the tab retains its original path and editor. The document registry arbitrates verified same-directory
moves before changing the tab's identity or moving its history. A destination already owned by another document or attachment leaves the moving draft
at its original path with a visible conflict and its editor intact. Explicit retry rechecks ownership
and the destination's file identity; a missing or replaced destination is not followed.

Review windows use a unified toolbar: the title and `checkout · branch` as window title and
subtitle, with a centered status slot. Native review tabs and a permanent document tab row follow,
so code-backed and document-only reviews start their reading area at the same height. Details and
Feedback sit at the right of the comparison bar or, when it is hidden, in the document tab row. The status slot is hidden when idle and shows errors, a waiting Pi checkpoint, held updates,
Pi activity, or the latest send without changing reading or feedback bounds. Details holds the
checkout, branch, base and its source, exact endpoints and read time, the Pi session, and all
current recovery messages. Files and Feedback expose their shown/hidden state. Inner content
toolbars and each review's editor/feedback state remain independent.

Outer review tabs and inner document tabs keep their renderers and model state when deselected.
The inner tab strip projects document selection, roles, dirty/unavailable/new-content indicators,
and close actions from the
retained tab registry. The shared Feedback inspector uses the same content host at desktop width;
at compact widths it occupies the workspace body while the reading host remains mounted but hidden.
Dirty-editor checks, session activity, file watching, and posting checks address the same document
regardless of its host or selection. Posting status reports changes but never auto-closes a workspace attachment or submits
feedback. Standalone Markdown retains its independent lifecycle.

`CloseCoordinator` serializes document, workspace, and application closure. A transaction freezes
editors, captures live text, and collects every decision before saving. Discards apply only after
all saves and final host checks succeed. Durable workspace-close acceptance is part of the pre-discard
commit; closing multiple workspaces updates their ledger states atomically. Canceling a prompt or
failing a save or close commit leaves pending discard buffers intact; successful saves are not rolled back. Window close and application quit share the
same pending-close gate. Process shutdown uses the same teardown paths after saving the open-session
snapshot.

Closing a draft removes only that attachment. Drafts and code feedback have independent persistence;
Git remains the sole source-history store. Structural changes publish a session notification only
after the operation completes. Session saves coalesce short notification bursts and serialize the
latest state; application quit flushes any pending save before teardown. Native tab-group membership
and selection are observed for drag/reorder persistence. Standalone document label changes do not
write session state; workspace titles are retained.

The review ledger owns committed checkout identity, title, attachments/roles, resource identities,
open/closed state, and comparison. Claim-only and pending records are not committed presentations.
Viewer session rows carry the presentation revision and contribute only matching selection/layout;
legacy session composition is imported once. A missing or delayed session snapshot cannot overwrite
newer ledger composition, restore removed attachments, or reopen a human-closed/retired review.
Failed restoration retains its original session snapshot and exposes explicit retry without erasing
standalone document groups. Human comparison Apply persists before replacing the prepared view. Review-window records store ordered workspace IDs and the selected workspace;
member frame snapshots use their group's selected window geometry. Missing group records retain
legacy separate windows rather than implicitly merging them. Restart restores open groups and their
selection; closed workspace configurations remain available
for explicit reopening. Missing drafts retain their attachments and show read errors. Missing or
invalid checkouts retain their workspace and provide a retry view. Restoration and comparison refresh
verify the original repository root rather than falling back to a parent checkout. No association is
silently moved to another checkout.

## Comparisons

Users select comparisons directly in the GUI without involving an agent. The comparison bar applies
the Pi, Uncommitted, Commits, and vs-base views with one click. More holds staged and unstaged
changes, untracked inclusion, and Compare Revisions…, which exposes scope, revision expressions,
local revision choices, and pins with Apply/Cancel. Preparing a failed or canceled choice does not
replace the displayed comparison. The views map onto Git scopes:

| View | Left | Right |
| --- | --- | --- |
| Pi | Pi checkpoint's resolved left endpoint | Pi checkpoint's resolved right endpoint |
| Uncommitted | `HEAD` | Working tree |
| Commits | First parent of the oldest picked commit (empty tree for a root commit) | Newest picked commit |
| vs base | Merge base of the base and `HEAD` | Working tree |
| Staged (More) | `HEAD` | Index |
| Unstaged (More) | Index | Working tree |
| Compare Revisions (More) | Selected revision | Selected revision, `HEAD`, or working tree |

Commits follow first-parent history: ‹ › step one commit, and the commit list picks one commit or
an inclusive range. Commits remembers its pick until `HEAD` moves. The base is remembered per
workspace: a first use detects the local `origin/HEAD`, then a sole local `main` or `master`, and
otherwise asks. A Pi checkpoint whose branch-plus-local or committed comparison names a branch sets
the workspace base; a human choice replaces it. The selected segment names the base of the displayed
diff until an explicit refresh or reselection successfully prepares the new base. Detection never fetches
and never uses a topic branch's own upstream. Compare Revisions keeps common-ancestor and exact-tip
modes and arbitrary revisions, including `HEAD~N`. The review ledger stores the bar state (view,
commit pick, base, untracked inclusion) and Pi's latest comparison with the displayed comparison.
Staged, unstaged, and uncommitted scopes determine their endpoints. More and Compare Revisions
share the workspace preference for non-ignored untracked files.
Changing it in an unpinned working-tree view prepares the filtered comparison before committing
both choices. In other views it saves without replacing the diff; a failed write retains the old
setting. Pi and other pinned comparisons keep their own inclusion flag until the human explicitly
chooses a different comparison or releases the pins. Combined comparisons show the net result,
not the union of staged and unstaged patches. When an included untracked file replaces a staged
deletion at the same path, Git compares it against the base entry using a temporary copy of the
index. The checkout’s index stays untouched. An identical replacement produces no change.

Git owns source history, including tracked Markdown: the viewer captures versions only for Markdown
Git does not track. Standalone documents and attachments without a code view of the same checkout
diff against `HEAD` when tracked. Index and ref changes update membership and the baseline even
without a document write; an uncertain Git read is not permission to persist source. The agent creates
local WIP commits at meaningful review boundaries and reconciles them after review; unrelated human
changes must not enter those commits. The viewer does
not commit, stage, stash, create hidden refs, or persist copies of source contents. It stores only
review metadata. The active comparison keeps a disposable in-memory patch, source, and highlighting
cache. Refresh replaces mutable index/working-tree data. Views that follow the working tree, index,
or `HEAD` refresh automatically: an FSEvents watch on the checkout and its Git directories (`HEAD`,
index, refs) is debounced. A read-only fingerprint follows the displayed revision expressions and
merge base only for unpinned comparisons. Staged views check the index without scanning the working
tree. Working-tree views also check the index for tracked context, the metadata of modified files,
and non-ignored untracked files only when the displayed selection includes them. Commit-to-commit
comparisons do not scan local file changes.
Refresh checks its Pi, editing, selection and dialog gates both before preparation and before install;
if held at install, it discards the result and rechecks after the hold. An explicit Commits pick
checks the tip without a working-tree status scan.
Multi-command reads do not promise snapshot consistency. Committed endpoints resolve to object identities rather than moving branch names. GUI comparisons and
agent checkpoints share one metadata-only endpoint resolver. Only a verified missing symbolic HEAD
ref permits an empty base; failed or corrupt HEAD resolution remains an error. The bridge prepares
required Git metadata off the main actor and passes the results explicitly to the review domain;
a presentation-only update retaining its comparison does not resolve HEAD.

## Interaction

The agent stages a presentation and publishes it at settlement. A ready checkpoint can reopen/focus
its workspace when relevant work finishes; unrelated file writes and heartbeat traffic cannot. The
human can change comparisons without an agent turn. A view the human chooses persists across
checkpoints and restarts; a ready checkpoint updates Pi's comparison, marks the Pi segment, and
replaces the displayed comparison only while Pi is selected.
A focused review waits for one minute without meaningful interaction before automatic replacement;
an unfocused diff may update sooner. A checkpoint with `focus: false` preserves the selected outer
review tab. A focus request that would switch tabs also checks the selected workspace's editor and
inactivity gates, including after asynchronous preparation. Active editors, unfinished selection gestures, pending closes,
and unacknowledged human content changes override the timer. Background code updates do not switch
away from an actively used Markdown view or replace its pending content.

Actual feedback composition, confirmation forms, and comparison/annotation forms protect input;
merely opening the read-only Awaiting Pi list does not create a permanent update gate. Recovery is
outside the composer and names the next actor: human draft/editor actions, Pi processing or
re-presentation, or automatic interaction-idle application. A typed internal blocker determines that
actor; the wire-facing reason is display text, not a control signal. Retry update cannot hold its own gate.

Code preparation runs off the main actor while the current comparison remains intact. The coordinator
rechecks ownership and human gates after preparation, persists application once, and installs the
prepared result synchronously. Immutable endpoints do not follow moving symbolic refs. Deferred
mutable preparations are discarded when interaction intervenes so the index/working tree is read
again before application. Issue and PR posting drafts follow file changes without a checkpoint.
Other managed Markdown holds its displayed source and selection while untracked files continue
capturing history; adoption or explicit Show latest reveals the pending version without recreating
the editor.

Long lines wrap to the available width in split, unified, and full-file views. Wrapping is visual;
source line numbers, selection, and annotation anchors still refer to the original lines.

Navigation includes filtering, on-demand search, change navigation, full-file context, and
back/forward history. Files is collapsible and becomes a full-width chooser in narrow reading panes,
including beside docked Feedback. Selecting a file or Back to code leaves the chooser without changing
the remembered display mode. Unchanged files expose their effective New file view rather than an
inapplicable selected diff mode. Search results are scoped to query, content, and display mode.
One native file bar above the diff replaces the renderer's file header; the tree shows note counts
per file. Anchors record a SHA-256 digest per side. A note shows wherever its anchored side's content
and path are identical; a provisional anchor whose working-tree or index content changed is
outdated and listed above the diff with its original lines; any other note is not in the view,
and Show verifies the destination before switching files or opening the original pinned comparison.
Unchanged files and paths outside the preload budget must pass the same check. If the anchor cannot
be reproduced, the current selection stays in place. New digests cover exact UTF-8 bytes, including a
leading BOM. Older digests cannot prove mutable content: an older side anchor needs immutable Git
identity, and a whole-comparison anchor needs its original fixed or absent sides. Narrow reading panes show Split as Unified until Split is chosen explicitly. Native Review menu commands expose comparison, annotation, feedback, and navigation
without changing the existing save/find/tab shortcuts. Editor handoff and semantic definition/reference
navigation remain outside the implemented scope.

`@pierre/diffs` and `@pierre/trees` use their vanilla JavaScript APIs in one `WKWebView`, with native
comparison controls and a native Feedback list. Both libraries are pinned and bundled locally. The tree
uses Git paths as identities; selection events carry the comparison generation so stale or unlisted
paths cannot select a file. The viewer rejects byte-distinct names that its path keys would merge.
Directory folds and filters survive path-list replacement without
storing source history. File/directory collisions in the union of two Git versions have separately
selectable file entries because a filesystem tree cannot represent both at the same path.

Comparison preparation batches immutable Git object reads and preloads changed text files. Each
background read binds the content to its anchor. File selection and note navigation reuse that
pair; files outside the preload budget get their anchor when their contents are read. Cached
Git hunks are checked against full contents before use, including omitted context; mismatches use a
full-content diff. File selection has no artificial delay. Bundled highlighting workers use WASM and
bounded AST caches, with one speculative job at a time so navigation can use the other worker. No
worker or renderer fetches network resources. See the [user guide](guide.md#agent-managed-reviews)
for size and cache limits.

WebKit integration checks cover rendering, background workers, cache reuse, tree navigation, and
annotation anchoring. Their layout hosts are invisible and do not intercept user input. Physical
selection/copy, layout, and large-file interaction still need usability checks.

Notes carry no question/request intent. Code notes are written in an inline editor in the diff:
a gutter + on the hovered line or selection, the file bar's Comment action, or Shift-Command-C
(selected lines, else the file) opens it, and the web view keeps the editor's DOM node stable across
renders through identical annotation metadata. Done and Esc keep the draft; closing an empty editor
removes it. Send, file or editor replacement, close and Quit capture and persist the live textarea
before releasing the editor. Messages from a retired editor cannot change a reopened note. While
the editor is open, automatic comparison updates wait. Attached Markdown has a contextual
document-comment action. Explicit content navigation reveals its target from compact Feedback; Go to
editor resumes the retained editor through its normal guards. General feedback has an explicit
whole-review/document scope that navigation cannot silently retarget. A contextual comment action
explains an existing different scope instead of replacing it. The Feedback list shows the complete
eligible inventory and recipient, grouped by review, document, and file; sent batches appear as one
Awaiting Pi line and are pruned with their unchanged notes once Pi acknowledges every item. Comments remain
private drafts until explicitly sent; closing a window neither submits nor approves anything.
Nonempty draft and recovered-text removal requires confirmation against the unchanged text, scope,
and anchor; empty placeholders can be removed immediately. Removal confirmation protects the review
from automatic replacement. Clipboard export names its code-annotation-only scope and never clears
the clipboard for an empty export.

The native Send route opens the list if it is hidden; Send N items is the only submission control and
needs no extra unconditional confirmation. Awaiting acknowledgment and saved-only acknowledgment
status lead to the Awaiting Pi list or the saved-edit rows.
Submission carries the displayed or explicitly confirmed session ID through editor capture to the final
ledger check. A mismatch keeps the draft private. Submission pauses affected Markdown editors and
captures their live state before forming a batch.
Uncertain/dirty input or persistence failure retains the composer. Only durable local success retires
the submitted revisions and returns focus to reading; newer input remains intact. Revision-specific
batch acknowledgment is a local projection independent of receipts and the current revision gate.
Old batches retain their processing evidence when explicitly forwarded or resent. Annotation edits
and their current revision metadata commit in one ledger write. Ledger write failure retains live input
and blocks closing until recovery; a comparison-preference failure cannot discard ledger annotations.
Legacy matching copies are imported once. Unmatched ledger text remains visible as recovered feedback;
disagreeing unsubmitted metadata versions receive separate identities. Already submitted versions stay
in immutable history. Failed legacy metadata loading blocks import without clearing saved feedback. Legacy migration
uses positive, unambiguous evidence only; missing current revisions never imply acknowledgment. Commit-based anchors retain their commit,
path, side, and range. Mutable-file anchors are provisional and must be identified as outdated when
the relevant content changes. History rewriting does not silently reattach comments.

## Agent connection

`review_workspace` presents, inspects, acknowledges, releases, and closes workspaces through typed local IPC.
A healthy interactive Pi TUI holds an expiring ownership lease even while idle; another session may
claim only after release or expiry. Runtime/client epochs reject stale callbacks. Document-only
workspace IDs are independent of filesystem paths and persist across session changes.

`AgentReviewController` owns leases, durable presentation intent, revision-specific human-change
metadata, private non-document drafts, and immutable submitted batches. `WorkspaceReviewBridge`
connects that domain to retained windows and disposable preparation caches. SQLite transactions keep
feedback, delivery receipts, and replay records consistent across restarts. On launch the store
loads workspace summaries, active records, and delivery/replay state. It reads a closed review’s
remaining details by ID when needed. Human document buffers are never persisted by the bridge or
exposed over IPC. Meaningful requests are replay-protected;
heartbeats use bounded in-memory notification state rather than an ever-growing disk journal.
Repeated registration carries current run activity after heartbeats. Client/generation fencing and
terminal idle reports reconcile missed lifecycle edges; expiry or takeover releases stale activity
without acknowledging edits or publishing a checkpoint.

Completed history is retired only by an explicit, confirmed native action. Closed/inactive reviews
remain ineligible while private drafts, pending work, unresolved changes, undelivered batches, or
missing exact acknowledgments remain. One ledger mutation removes eligible composition/history and
retains compact replay fences before session rows are forgotten. Files and document version history
are unaffected. There is no lifetime workspace-count limit. Historical fences and legacy request
records remain subject to the finite persistence budget.

Explicitly submitted feedback is user input, not authorization for an autonomous review loop. The
extension journals receipt durably and delivers at an idle boundary. Delivery is not acknowledgment:
the model acknowledges exact saved revisions after processing them. Newer edits remain blocked.
Disconnected sessions leave feedback retained. An explicit human Send to current agent action creates
a new batch; it never changes an existing batch's recipient, anchors, or contents.

Development validates changes and uses `make install` to update the standard installed application,
CLI, and Pi extension. Pi uses this application with the `default` profile. The connection selects its
application and socket profile together and rejects mismatches. Installation preserves the normal
live-editor and Pi-work quit gates and holds destination/lifetime locks during replacement. There is
no separate development application workflow. Wire shapes and delivery contracts
are documented in [the control protocol](review-control-protocol.md).
