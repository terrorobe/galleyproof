import {
  CodeView,
  type CodeViewItem,
  cleanLastNewline,
  type DiffLineAnnotation,
  type FileDiffMetadata,
  type SelectedLineRange,
  SPLIT_WITH_NEWLINES,
} from "@pierre/diffs";
import { WorkerPoolManager } from "@pierre/diffs/worker";
import { type ComparisonData, ReviewCache } from "./review-cache.js";
import { ReviewMarkdownPreview } from "./review-markdown.js";
import {
  installTreeDivider,
  ReviewTree,
  type ReviewTreePayload,
} from "./review-tree.js";
import "./review.css";

export interface ReviewAnnotation {
  id: string;
  body: string;
  side: "additions" | "deletions";
  start: number;
  end: number;
  phase?: "draft" | "submitted" | "received" | "acknowledged";
  provisional?: boolean;
  /** The content under the anchor changed; shown above the diff with its original lines. */
  outdated?: boolean;
  /** Scroll to and highlight this note once rendered. */
  reveal?: boolean;
  /** Identifies this opening of the inline editor (including reopening the same note). */
  editorGeneration?: number;
}
type LineRange = Pick<ReviewAnnotation, "side" | "start" | "end">;
interface RenderedNote extends ReviewAnnotation {
  locationID: string;
  fileGeneration: number;
}
export interface ReviewPayload {
  id: string;
  fileGeneration: number;
  path: string;
  oldPath?: string;
  oldContent?: string;
  newContent?: string;
  notice?: string;
  mode: "split" | "unified" | "old" | "new" | "previewOld" | "previewNew";
  ignoreWhitespace?: boolean;
  loadOnRequest?: boolean;
  allowLargeDiff?: boolean;
  notes: ReviewAnnotation[];
  notePhases?: Record<string, ReviewAnnotation["phase"]>;
  provisional?: boolean;
  /** Keep the file's scroll position although its content or comparison changed. */
  keepScroll?: boolean;
}

declare global {
  interface Window {
    renderReview(payload: ReviewPayload): void;
    renderReviewTree(payload: ReviewTreePayload): void;
    prepareReviewComparison(payload: ComparisonData): void;
    cacheReviewFile(payload: ReviewPayload, generation: number): void;
    captureReviewNote(id: string, generation: number): string;
    resumeReviewNote(id: string, generation: number): void;
    closeReview(): void;
    reviewDiagnostics(): Record<string, unknown>;
    reviewFind(
      query: string,
      backwards: boolean,
      id?: string,
      mode?: ReviewPayload["mode"],
      request?: number,
    ): void;
    reviewNextChange(backwards: boolean): void;
    reviewToggleFiles(): void;
  }
}

const root = document.getElementById("review-code") as HTMLElement;
const notice = document.getElementById("review-notice") as HTMLElement;
const fileNotes = document.createElement("section");
fileNotes.className = "review-file-notes";
fileNotes.setAttribute("aria-label", "File annotations");
fileNotes.hidden = true;
const markdown = new ReviewMarkdownPreview();
root.before(fileNotes, markdown.host);
let current: ReviewPayload | undefined;
let diff: FileDiffMetadata | undefined;
let version = 0;
let changeIndex = -1;
let search:
  | { query: string; request?: number; index: number; matches: LineRange[] }
  | undefined;
let viewKey = "";
const positions = new Map<string, number>();
// The last scroll position per path, across content changes and comparisons.
const pathPositions = new Map<string, number>();

function post(payload: Record<string, unknown>): void {
  if (window.top !== window) return;
  window.webkit?.messageHandlers?.reviewEvent?.postMessage(payload);
}

// Only input events establish activity. Render callbacks, programmatic scrolling/selection,
// and pointer hover must not postpone a ready comparison indefinitely.
let selectingPointer: number | undefined;
const pressedKeys = new Set<string>();
function interaction(): void {
  post({ type: "interaction" });
}
function clearGesture(): void {
  pressedKeys.clear();
  if (selectingPointer === undefined) return;
  selectingPointer = undefined;
  post({ type: "gesture", selecting: false });
}
window.addEventListener(
  "keydown",
  (event) => {
    if (!event.isTrusted) return;
    pressedKeys.add(event.code);
    interaction();
  },
  true,
);
window.addEventListener(
  "keyup",
  (event) => {
    if (!event.isTrusted) return;
    pressedKeys.delete(event.code);
  },
  true,
);
window.addEventListener(
  "click",
  (event) => {
    if (event.isTrusted) interaction();
  },
  true,
);
window.addEventListener(
  "wheel",
  (event) => {
    if (event.isTrusted) interaction();
  },
  { capture: true, passive: true },
);
window.addEventListener(
  "pointerdown",
  (event) => {
    if (!event.isTrusted || event.button !== 0 || !event.isPrimary) return;
    selectingPointer = event.pointerId;
    post({ type: "gesture", selecting: true });
    interaction();
  },
  true,
);
window.addEventListener(
  "pointermove",
  (event) => {
    if (!event.isTrusted || event.pointerId !== selectingPointer) return;
    if ((event.buttons & 1) === 0) clearGesture();
    else interaction();
  },
  true,
);
window.addEventListener(
  "pointerup",
  (event) => {
    if (!event.isTrusted || event.pointerId !== selectingPointer) return;
    interaction();
    clearGesture();
  },
  true,
);
for (const type of ["pointercancel", "lostpointercapture"] as const) {
  window.addEventListener(
    type,
    (event) => {
      if (event.isTrusted && event.pointerId === selectingPointer)
        clearGesture();
    },
    true,
  );
}
window.addEventListener("blur", (event) => {
  // Moving focus between elements during pointerdown does not end a selection drag.
  if (event.isTrusted && event.target === window) clearGesture();
});
document.addEventListener("selectionchange", (event) => {
  // WebKit also marks programmatic selectionchange events trusted. Require an input gesture.
  if (
    event.isTrusted &&
    (selectingPointer !== undefined || pressedKeys.size > 0)
  )
    interaction();
});
document.addEventListener("visibilitychange", () => {
  if (document.hidden) clearGesture();
});

window.addEventListener("error", (event) => {
  post({ type: "error", message: event.message });
});
window.addEventListener("unhandledrejection", (event) => {
  post({ type: "error", message: String(event.reason) });
});

const fileTree = new ReviewTree(
  document.getElementById("review-tree-panel") as HTMLElement,
  document.getElementById("review-tree-mount") as HTMLElement,
  document.getElementById("review-file-filter") as HTMLInputElement,
  document.getElementById("review-tree-empty") as HTMLElement,
  document.getElementById("review-type-changes") as HTMLElement,
  (path, generation) => {
    post({ type: "file", path, generation });
    filesLayout.revealCode();
  },
);
window.renderReviewTree = (payload) => fileTree.render(payload);
const filesLayout = installTreeDivider(
  document.getElementById("review-layout") as HTMLElement,
  document.getElementById("review-tree-divider") as HTMLElement,
  (visible) => post({ type: "filesVisibility", visible }),
  (compact) => post({ type: "layout", compact }),
);
window.reviewToggleFiles = () => filesLayout.toggle();

const workerURL = URL.createObjectURL(
  new Blob([__REVIEW_WORKER_SOURCE__], { type: "text/javascript" }),
);
let workerErrorReported = false;
const pool = new WorkerPoolManager(
  {
    workerFactory: () => new Worker(workerURL),
    poolSize: 2,
    totalASTLRUCacheSize: 128,
    workerInitializationTimeout: 4000,
    onWorkerError(event) {
      event.preventDefault();
      if (!workerErrorReported)
        post({
          type: "error",
          message: "A background highlighting worker failed.",
        });
      workerErrorReported = true;
    },
  },
  { preferredHighlighter: "shiki-wasm" },
);
const cache = new ReviewCache(pool);
window.prepareReviewComparison = (payload) => cache.begin(payload);
window.cacheReviewFile = (payload, generation) =>
  cache.add(payload, generation);
window.reviewDiagnostics = () => ({
  ...cache.diagnostics(),
  ...pool.getStats(),
});
const phaseTitles = {
  draft: "Draft · not submitted",
  submitted: "Submitted locally · waiting for Pi",
  received: "Received in Pi · awaiting acknowledgment",
  acknowledged: "Acknowledged",
};

function rangeTitle(note: ReviewAnnotation): string {
  const side = note.side === "deletions" ? "Old" : "New";
  if (note.start === 0) return `${side} file`;
  return note.start === note.end
    ? `${side} line ${note.start}`
    : `${side} lines ${note.start}–${note.end}`;
}

function setRangeTitle(title: HTMLElement, note: ReviewAnnotation): void {
  title.textContent = `${note.outdated ? "Outdated · " : ""}${rangeTitle(note)}`;
  title.classList.toggle("review-range-outdated", !!note.outdated);
}

// Metadata objects stay identical while a note is unchanged, so Pierre keeps its annotation
// nodes; the open editor's text is owned by its textarea, not by native echoes.
const metadataCache = new Map<string, { sig: string; value: RenderedNote }>();
function stableNote(note: RenderedNote): RenderedNote {
  // Native JSON object key order is not stable. Compare values, not the encoding's order.
  const sig = JSON.stringify([
    note.locationID,
    note.fileGeneration,
    note.side,
    note.start,
    note.end,
    note.phase,
    note.provisional,
    note.outdated,
    note.reveal,
    note.editorGeneration,
    note.editorGeneration == null ? note.body : null,
  ]);
  const cached = metadataCache.get(note.id);
  if (cached && cached.sig === sig) return cached.value;
  metadataCache.set(note.id, { sig, value: note });
  return note;
}

const cards = new WeakMap<RenderedNote, HTMLElement>();
function annotationCard(note: RenderedNote): HTMLElement {
  const cached = cards.get(note);
  if (cached) return cached;
  const element = document.createElement("article");
  element.className = "review-annotation";
  element.dataset.noteId = note.id;
  const phase = note.phase ?? "draft";
  const range = rangeTitle(note);
  const title = document.createElement("strong");
  setRangeTitle(title, note);
  element.classList.toggle("review-annotation-outdated", !!note.outdated);
  const state = document.createElement("p");
  state.className = "review-annotation-state";
  state.dataset.phase = phase;
  state.textContent = `${phaseTitles[phase]}${note.provisional ? " · Provisional local anchor" : ""}`;
  const body = document.createElement("p");
  body.textContent = note.body || "Empty note";
  body.classList.toggle("review-note-empty", !note.body);
  // Bind the rendered anchor, not whichever file happens to be current when the click arrives.
  const edit = () =>
    post({
      type: "editNote",
      id: note.locationID,
      fileGeneration: note.fileGeneration,
      noteID: note.id,
    });
  element.tabIndex = 0;
  element.setAttribute("role", "button");
  element.setAttribute(
    "aria-label",
    `${note.outdated ? "Outdated note" : "Note"}, ${range.toLowerCase()}, ${phaseTitles[phase]}. Edit in place.`,
  );
  element.addEventListener("click", edit);
  element.addEventListener("keydown", (event) => {
    if (event.key === "Enter" || event.key === " ") {
      event.preventDefault();
      edit();
    }
  });
  element.append(title, state, body);
  cards.set(note, element);
  return element;
}

interface Composer {
  noteID: string;
  generation: number;
  element: HTMLElement;
  textarea: HTMLTextAreaElement;
  title: HTMLElement;
  focusPending: boolean;
  timer?: number;
}
let composer: Composer | undefined;

window.captureReviewNote = (id, generation) => {
  if (!composer || composer.noteID !== id || composer.generation !== generation)
    throw new Error("This note editor is no longer available.");
  composer.textarea.readOnly = true;
  window.clearTimeout(composer.timer);
  composer.timer = undefined;
  return composer.textarea.value;
};
window.resumeReviewNote = (id, generation) => {
  if (composer?.noteID === id && composer.generation === generation)
    composer.textarea.readOnly = false;
};

function closeComposer(editor: Composer, action: "done" | "remove"): void {
  if (composer !== editor || editor.textarea.readOnly) return;
  const { noteID, generation } = editor;
  const body = window.captureReviewNote(noteID, generation);
  post({ type: "composer", noteID, generation, action, body });
}

/** The inline note editor. Done (⌘↩) and Esc keep the draft; an empty note is removed. */
function composerElement(
  note: ReviewAnnotation,
  generation: number,
): HTMLElement {
  if (composer?.noteID === note.id && composer.generation === generation) {
    setRangeTitle(composer.title, note);
    return composer.element;
  }
  window.clearTimeout(composer?.timer);
  const element = document.createElement("article");
  element.className = "review-annotation review-composer";
  element.dataset.noteId = note.id;
  const title = document.createElement("strong");
  setRangeTitle(title, note);
  const textarea = document.createElement("textarea");
  textarea.rows = 3;
  textarea.value = note.body;
  textarea.placeholder = "Write a note. It stays private until you send it.";
  textarea.setAttribute(
    "aria-label",
    `Note, ${rangeTitle(note).toLowerCase()}`,
  );
  const footer = document.createElement("footer");
  const hint = document.createElement("span");
  hint.className = "review-annotation-state";
  hint.textContent = "⌘↩ or Esc closes and keeps the draft";
  const remove = document.createElement("button");
  remove.type = "button";
  remove.textContent = "Remove…";
  remove.hidden = (note.phase ?? "draft") !== "draft";
  const done = document.createElement("button");
  done.type = "button";
  done.className = "review-primary";
  done.textContent = "Done";
  const confirm = document.createElement("footer");
  confirm.hidden = true;
  const question = document.createElement("span");
  question.textContent = "Remove this note?";
  const confirmRemove = document.createElement("button");
  confirmRemove.type = "button";
  confirmRemove.textContent = "Remove";
  const keep = document.createElement("button");
  keep.type = "button";
  keep.textContent = "Keep";
  confirm.append(question, keep, confirmRemove);
  footer.append(remove, hint, done);
  element.append(title, textarea, footer, confirm);
  const next: Composer = {
    noteID: note.id,
    generation,
    element,
    textarea,
    title,
    focusPending: true,
  };
  let removalText: string | undefined;
  const cancelRemoval = () => {
    removalText = undefined;
    confirm.hidden = true;
    footer.hidden = false;
  };
  textarea.addEventListener("input", () => {
    if (removalText !== undefined) cancelRemoval();
    if (next.timer !== undefined) window.clearTimeout(next.timer);
    // Ordinary typing is coalesced. Actions that leave the editor synchronously capture its value.
    next.timer = window.setTimeout(() => {
      if (composer === next && !textarea.readOnly)
        post({
          type: "noteText",
          noteID: note.id,
          generation,
          body: textarea.value,
        });
    }, 150);
  });
  textarea.addEventListener("keydown", (event) => {
    if (
      (event.key === "Enter" && event.metaKey && !event.shiftKey) ||
      event.key === "Escape"
    ) {
      event.preventDefault();
      event.stopPropagation();
      closeComposer(next, "done");
    }
  });
  textarea.addEventListener("focus", () =>
    post({ type: "composer", noteID: note.id, generation, action: "focus" }),
  );
  textarea.addEventListener("blur", () =>
    post({ type: "composer", noteID: note.id, generation, action: "blur" }),
  );
  done.addEventListener("click", () => closeComposer(next, "done"));
  remove.addEventListener("click", () => {
    if (!textarea.value.trim()) {
      closeComposer(next, "remove");
      return;
    }
    removalText = textarea.value;
    footer.hidden = true;
    confirm.hidden = false;
    keep.focus();
  });
  keep.addEventListener("click", () => {
    cancelRemoval();
    textarea.focus();
  });
  confirmRemove.addEventListener("click", () => {
    if (removalText === textarea.value) closeComposer(next, "remove");
    else cancelRemoval();
  });
  composer = next;
  return element;
}

function noteElement(note: RenderedNote): HTMLElement {
  return note.editorGeneration == null
    ? annotationCard(note)
    : composerElement(note, note.editorGeneration);
}

function lineCounts(fileDiff: FileDiffMetadata): {
  additions: number;
  deletions: number;
} {
  let additions = 0;
  let deletions = 0;
  for (const hunk of fileDiff.hunks) {
    additions += hunk.additionLines;
    deletions += hunk.deletionLines;
  }
  return { additions, deletions };
}

const options = {
  preferredHighlighter: "shiki-wasm" as const,
  overflow: "wrap" as const,
  // The native file bar shows the path, status, and line counts.
  disableFileHeader: true,
  enableLineSelection: true,
  // A + on the hovered line, or on the selected range, starts a note there.
  enableGutterUtility: true,
  onGutterUtilityClick(range: SelectedLineRange) {
    post({
      type: "comment",
      id: current?.id,
      mode: current?.mode,
      range: {
        ...range,
        side:
          range.side ?? (current?.mode === "old" ? "deletions" : "additions"),
      },
    });
  },
  onSelectedLinesChange(
    selection: { id: string; range: SelectedLineRange } | null,
  ) {
    const range = selection?.range;
    post({
      type: "selection",
      id: selection?.id ?? current?.id,
      mode: current?.mode,
      range: range
        ? {
            ...range,
            side:
              range.side ??
              (current?.mode === "old" ? "deletions" : "additions"),
          }
        : null,
    });
  },
  renderAnnotation(annotation: { metadata: RenderedNote }) {
    return noteElement(annotation.metadata);
  },
};
let diffStyle: "split" | "unified" = "split";
const viewer = new CodeView<RenderedNote>({ ...options, diffStyle }, pool);
window.closeReview = () => {
  window.clearTimeout(composer?.timer);
  composer = undefined;
  metadataCache.clear();
  clearGesture();
  cache.invalidate();
  viewer.cleanUp();
  pool.terminate();
  URL.revokeObjectURL(workerURL);
};
window.addEventListener("beforeunload", () => window.closeReview());
viewer.setup(root);
viewer.subscribeToScroll((position) => {
  if (root.hidden) return;
  if (viewKey) positions.set(viewKey, position);
  if (current && !current.notice) pathPositions.set(current.path, position);
});

function offerLoadAnyway(payload: ReviewPayload) {
  const button = document.createElement("button");
  button.type = "button";
  button.textContent = "Load Anyway";
  button.onclick = () => {
    post({
      type: "loadAnyway",
      id: payload.id,
      fileGeneration: payload.fileGeneration,
    });
  };
  notice.append(document.createElement("br"), button);
}

window.renderReview = (payload) => {
  const previous = current;
  const nextKey = `${payload.id}:${payload.mode}:${!!payload.ignoreWhitespace}`;
  const switching = viewKey !== nextKey;
  current = payload;
  viewKey = nextKey;
  notice.hidden = !payload.notice;
  notice.textContent = payload.notice ?? "";
  const visibleIDs = new Set(payload.notes.map((note) => note.id));
  for (const id of metadataCache.keys())
    if (!visibleIDs.has(id)) metadataCache.delete(id);
  const notes = payload.notes.map((note) =>
    stableNote({
      ...note,
      locationID: payload.id,
      fileGeneration: payload.fileGeneration,
      phase: payload.notePhases?.[note.id] ?? ("draft" as const),
      provisional: payload.provisional,
    }),
  );
  const focused =
    document.activeElement instanceof HTMLElement &&
    composer?.element.contains(document.activeElement)
      ? document.activeElement
      : null;
  const editing = notes.find((note) => note.editorGeneration != null);
  if (editing?.editorGeneration != null) {
    // Own the textarea even when its line is virtualized: a capture must read the same element.
    composerElement(editing, editing.editorGeneration);
  } else {
    window.clearTimeout(composer?.timer);
    composer = undefined;
  }
  // Outdated notes keep their original lines; they are listed above the diff, not placed.
  const fileAnnotations = notes.filter(
    (note) => note.start === 0 || note.outdated,
  );
  fileNotes.hidden = !!payload.notice || fileAnnotations.length === 0;
  const fileNodes = fileAnnotations.map(noteElement);
  // Reinserting a focused editor would blur it; change the section only when its notes change.
  if (
    fileNodes.length !== fileNotes.children.length ||
    fileNodes.some((node, index) => fileNotes.children[index] !== node)
  ) {
    fileNotes.replaceChildren(...fileNodes);
  }
  const changed =
    previous?.id !== payload.id ||
    previous.oldContent !== payload.oldContent ||
    previous.newContent !== payload.newContent;
  if (changed || switching) {
    changeIndex = -1;
    search = undefined;
    diff = undefined;
  }
  const preview =
    !payload.notice &&
    (payload.mode === "previewOld" || payload.mode === "previewNew");
  root.hidden = preview;
  if (!preview) markdown.hide();
  if (payload.notice) {
    if (payload.loadOnRequest) offerLoadAnyway(payload);
    viewer.setItems([]);
    return;
  }
  try {
    const { mode } = payload;
    if (preview) {
      fileNotes.hidden = true;
      if (switching || changed || markdown.host.hidden) {
        viewer.setItems([]);
        const source =
          mode === "previewOld" ? payload.oldContent : payload.newContent;
        if (source == null) throw new Error("Missing Markdown snapshot.");
        markdown.show(source);
      }
      return;
    }
    const prepared = cache.get(
      payload,
      payload.ignoreWhitespace,
      payload.allowLargeDiff,
    );
    const { oldFile, newFile } = prepared;
    diff = prepared.diff;
    const annotations: DiffLineAnnotation<RenderedNote>[] = notes
      .filter((note) => note.start > 0 && !note.outdated)
      .map((note) => ({
        side: note.side,
        lineNumber: note.end,
        metadata: note,
      }));
    const items: CodeViewItem<RenderedNote>[] = [];
    if (mode === "old" || mode === "new") {
      const file = mode === "old" ? oldFile : newFile;
      const side = mode === "old" ? "deletions" : "additions";
      if (file) {
        items.push({
          id: payload.id,
          type: "file",
          file,
          annotations: annotations.filter((note) => note.side === side),
          version: ++version,
        });
      } else {
        notice.hidden = false;
        notice.textContent = "This file does not exist on the selected side.";
      }
    } else if (prepared.diffNotice) {
      notice.hidden = false;
      notice.textContent = prepared.diffNotice;
      if (prepared.canLoadDiff) offerLoadAnyway(payload);
    } else if (diff) {
      items.push({
        id: payload.id,
        type: "diff",
        fileDiff: diff,
        annotations,
        version: ++version,
      });
    }
    const nextStyle = mode === "unified" ? "unified" : "split";
    if (nextStyle !== diffStyle) {
      diffStyle = nextStyle;
      viewer.setOptions({ ...options, diffStyle });
    }
    viewer.setItems(items);
    if (switching) {
      viewer.clearSelectedLines();
      viewer.scrollTo({
        type: "position",
        position:
          (payload.keepScroll ? pathPositions.get(payload.path) : undefined) ??
          positions.get(nextKey) ??
          0,
      });
    }
    // Explicit content updates should not wait for a background WebKit animation frame.
    viewer.render(true);
    const target = composer?.focusPending
      ? editing
      : notes.find((note) => note.reveal);
    if (target) {
      filesLayout.revealCode();
      if (target.start > 0 && !target.outdated) goTo(target, !!target.reveal);
      noteElement(target).scrollIntoView({ block: "nearest" });
    }
    if (composer?.focusPending && composer.textarea.getClientRects().length) {
      composer.focusPending = false;
      composer.textarea.focus({ preventScroll: true });
    } else if (
      focused &&
      document.activeElement === document.body &&
      focused.isConnected &&
      composer?.element.contains(focused)
    ) {
      // A slotted line can be reinserted during layout. Restore only focus that this render lost.
      focused.focus({ preventScroll: true });
    }
    post({
      type: "rendered",
      id: payload.id,
      ignoreWhitespace: !!payload.ignoreWhitespace,
      ...(prepared.diff ? lineCounts(prepared.diff) : {}),
    });
  } catch (error) {
    markdown.hide();
    viewer.setItems([]);
    notice.hidden = false;
    notice.textContent = `Cannot render this comparison: ${String(error)}`;
    post({ type: "error", message: notice.textContent });
  }
};

// Pierre reveals context in new-file coordinates. Old lines inside a hunk are already
// renderable; in the gaps only the preceding hunks shift the line number.
function lineToReveal(
  file: FileDiffMetadata,
  side: LineRange["side"],
  line: number,
): number | undefined {
  if (side === "additions") return line;
  let addition = line;
  for (const hunk of file.hunks) {
    const first = hunk.deletionStart + (hunk.deletionCount === 0 ? 1 : 0);
    if (line < first) break;
    if (line < first + hunk.deletionCount) return;
    addition += hunk.additionCount - hunk.deletionCount;
  }
  return addition;
}

function goTo({ side, start, end }: LineRange, highlight = true): void {
  if (!current) return;
  const { id } = current;
  const item = viewer.getRenderedItems().find((item) => item.id === id);
  if (!item) return;
  if (item.type === "diff") {
    for (const endpoint of new Set([start, end])) {
      const line = lineToReveal(item.item.fileDiff, side, endpoint);
      if (line != null && item.instance.revealLine(line)) viewer.render(true);
    }
  }
  if (highlight) {
    // Navigation highlights without choosing the annotation target.
    viewer.setSelectedLines(
      { id, range: { side, start, end } },
      { notify: false, activeLineSide: side },
    );
  }
  // The card or editor is attached to the last line, even for ranges taller than the viewport.
  viewer.scrollTo({
    type: "line",
    id,
    side,
    lineNumber: end,
    align: highlight ? "center" : "nearest",
  });
  viewer.render(true);
}

window.reviewNextChange = (backwards) => {
  if (
    !diff?.hunks.length ||
    !current ||
    current.notice ||
    current.mode === "old" ||
    current.mode === "new"
  )
    return;
  changeIndex =
    changeIndex < 0
      ? backwards
        ? diff.hunks.length - 1
        : 0
      : (changeIndex + (backwards ? -1 : 1) + diff.hunks.length) %
        diff.hunks.length;
  const hunk = diff.hunks[changeIndex];
  const side = hunk.additionCount > 0 ? "additions" : "deletions";
  const line = Math.max(
    1,
    side === "additions" ? hunk.additionStart : hunk.deletionStart,
  );
  goTo({ start: line, end: line, side });
};

function matchingLines(
  lines: string[],
  query: string,
  side: LineRange["side"],
): LineRange[] {
  const matches: LineRange[] = [];
  lines.forEach((line, index) => {
    if (cleanLastNewline(line).toLocaleLowerCase().includes(query))
      matches.push({ side, start: index + 1, end: index + 1 });
  });
  return matches;
}

function searchLines(payload: ReviewPayload, query: string): LineRange[] {
  const item = viewer.getRenderedItems().find((item) => item.id === payload.id);
  if (!query || !item) return [];
  const needle = query.toLocaleLowerCase();
  if (item.type === "file") {
    return matchingLines(
      item.item.file.contents.split(SPLIT_WITH_NEWLINES),
      needle,
      payload.mode === "old" ? "deletions" : "additions",
    );
  }
  // Pierre maps a source line (including folded context) to both of its visual indices.
  // Context shares a unified row; distinct changes on one split row read left to right.
  const rows = new Map<number, { order: number; range: LineRange }>();
  const { additionLines, deletionLines } = item.item.fileDiff;
  for (const [lines, side] of [
    [additionLines, "additions"],
    [deletionLines, "deletions"],
  ] as const) {
    for (const range of matchingLines(lines, needle, side)) {
      const indices = item.instance.getLineIndex(range.start, side);
      if (!indices || rows.has(indices[0])) continue;
      const [unified, split] = indices;
      rows.set(unified, {
        order: payload.mode === "split" ? split : unified,
        range,
      });
    }
  }
  return [...rows]
    .sort(([a, x], [b, y]) => x.order - y.order || a - b)
    .map(([, match]) => match.range);
}

window.reviewFind = (
  query,
  backwards,
  id = current?.id,
  mode = current?.mode,
  request,
) => {
  if (!current || current.notice || current.id !== id || current.mode !== mode)
    return;
  if (!search || search.query !== query || search.request !== request) {
    search = {
      query,
      request,
      index: -1,
      matches: searchLines(current, query),
    };
  }
  const { index, matches } = search;
  if (matches.length) {
    search.index =
      index < 0
        ? backwards
          ? matches.length - 1
          : 0
        : (index + (backwards ? -1 : 1) + matches.length) % matches.length;
    goTo(matches[search.index]);
  }
  post({
    type: "search",
    id: current.id,
    mode: current.mode,
    query,
    request,
    matches: matches.length,
  });
};

void pool.initialize().then(
  () => post({ type: "ready" }),
  () => {
    post({
      type: "error",
      message:
        "Background highlighting is unavailable; using main-thread rendering.",
    });
    post({ type: "ready" });
  },
);
