import "github-markdown-css/github-markdown.css";
import hljs from "highlight.js/lib/common";
import {
  applyGitHubReferenceMetadata,
  collectGitHubReferences,
  createRenderer,
  type GitHubReferenceMetadata,
  type GitHubRepositoryContext,
} from "./renderer.js";
import { installSelectionComments } from "./selection-comment.js";
import "./style.css";

const renderer = createRenderer(window);
const content = requiredElement<HTMLElement>("content");
const previewShell = requiredElement<HTMLElement>("preview-shell");
const rawShell = requiredElement<HTMLElement>("raw-shell");
const rawSource = requiredElement<HTMLTextAreaElement>("raw-source");
const diffShell = requiredElement<HTMLElement>("diff-shell");
const diffPath = requiredElement<HTMLElement>("diff-path");
const diffStats = requiredElement<HTMLElement>("diff-stats");
const diffBody = requiredElement<HTMLTableSectionElement>("diff-body");
const diffEmpty = requiredElement<HTMLElement>("diff-empty");
const errorBanner = requiredElement<HTMLElement>("render-error");
window.setSelectionCommentContext = installSelectionComments(
  content,
  rawSource,
);
let currentRenderID = 0;
let currentRepository: GitHubRepositoryContext | undefined;
let editorGeneration = 0;
let editorRevision = 0;

window.renderDocument = (payload: {
  markdown: string;
  sourcePath: string;
  localAssetVersion: number;
  repository?: GitHubRepositoryContext;
}) => {
  const scrolling = document.scrollingElement ?? document.documentElement;
  const oldRange = Math.max(1, scrolling.scrollHeight - scrolling.clientHeight);
  const oldRatio = scrolling.scrollTop / oldRange;

  try {
    document.title = payload.sourcePath;
    document.body.classList.remove("diff-mode", "raw-mode");
    previewShell.hidden = false;
    rawShell.hidden = true;
    rawSource.readOnly = true;
    diffShell.hidden = true;
    currentRepository = payload.repository;
    const rendered = renderer.render(
      payload.markdown || "",
      payload.repository,
    );
    updateLocalAssetURLs(rendered, payload.localAssetVersion);
    content.replaceChildren(rendered);
    observeLocalAssets();
    errorBanner.hidden = true;
    currentRenderID += 1;
    const renderID = String(currentRenderID);

    for (const code of content.querySelectorAll<HTMLElement>("pre code")) {
      try {
        hljs.highlightElement(code);
      } catch {
        // An unknown language should not prevent the document from rendering.
      }
    }

    const references = collectGitHubReferences(content, payload.repository);
    if (references.length > 0) {
      window.webkit?.messageHandlers?.resolveGitHubReferences?.postMessage({
        renderID,
        references,
      });
    }

    requestAnimationFrame(() => {
      const newRange = Math.max(
        0,
        scrolling.scrollHeight - scrolling.clientHeight,
      );
      scrolling.scrollTop = oldRatio * newRange;
    });
  } catch (cause) {
    errorBanner.textContent = `Could not render Markdown: ${String(cause)}`;
    errorBanner.hidden = false;
  }
};

window.renderSource = (payload: {
  source: string;
  sourcePath: string;
  editable: boolean;
  focus: boolean;
  editorGeneration: number;
}) => {
  const selectionStart = rawSource.selectionStart;
  const selectionEnd = rawSource.selectionEnd;
  const scrollTop = rawSource.scrollTop;
  const scrollLeft = rawSource.scrollLeft;

  document.title = payload.sourcePath;
  document.body.classList.remove("diff-mode");
  document.body.classList.add("raw-mode");
  previewShell.hidden = true;
  rawShell.hidden = false;
  diffShell.hidden = true;
  errorBanner.hidden = true;
  currentRenderID += 1;
  currentRepository = undefined;
  window.webkit?.messageHandlers?.observeLocalAssets?.postMessage([]);
  rawSource.value = payload.source;
  rawSource.readOnly = !payload.editable;
  editorGeneration = payload.editorGeneration;
  editorRevision = 0;
  rawSource.setSelectionRange(
    Math.min(selectionStart, payload.source.length),
    Math.min(selectionEnd, payload.source.length),
  );
  rawSource.scrollTop = scrollTop;
  rawSource.scrollLeft = scrollLeft;
  if (payload.focus) rawSource.focus({ preventScroll: true });
};

window.currentEditorSource = () => ({
  source: rawSource.value,
  generation: editorGeneration,
  revision: editorRevision,
});

window.captureEditorSource = () => {
  rawSource.readOnly = true;
  return window.currentEditorSource();
};

window.setEditorEditable = (editable: boolean) => {
  rawSource.readOnly = !editable;
};

window.retireEditor = () => {
  rawSource.readOnly = true;
  rawShell.hidden = true;
  diffShell.hidden = true;
  previewShell.hidden = false;
  content.replaceChildren();
  currentRenderID += 1;
  currentRepository = undefined;
  window.webkit?.messageHandlers?.observeLocalAssets?.postMessage([]);
};

rawSource.addEventListener("input", () => {
  if (!rawSource.readOnly) {
    editorRevision += 1;
    window.webkit?.messageHandlers?.editorChanged?.postMessage(
      window.currentEditorSource(),
    );
  }
});

window.renderDiff = (payload: {
  sourcePath: string;
  fromVersion?: number;
  toVersion?: number;
  additions: number;
  deletions: number;
  lines: Array<{
    kind: "context" | "addition" | "deletion";
    oldLine?: number;
    newLine?: number;
    text: string;
    segments?: Array<{
      text: string;
      changed: boolean;
    }>;
  }>;
}) => {
  document.title = payload.sourcePath;
  document.body.classList.remove("raw-mode");
  document.body.classList.add("diff-mode");
  previewShell.hidden = true;
  rawShell.hidden = true;
  rawSource.readOnly = true;
  diffShell.hidden = false;
  errorBanner.hidden = true;
  currentRenderID += 1;
  currentRepository = undefined;
  window.webkit?.messageHandlers?.observeLocalAssets?.postMessage([]);
  diffPath.textContent = payload.sourcePath;
  diffStats.replaceChildren(
    stat(
      `${payload.additions} addition${payload.additions === 1 ? "" : "s"}`,
      "addition",
    ),
    stat(
      `${payload.deletions} deletion${payload.deletions === 1 ? "" : "s"}`,
      "deletion",
    ),
  );
  diffBody.replaceChildren();
  diffEmpty.hidden = payload.fromVersion !== undefined;

  for (const line of payload.lines) {
    const row = document.createElement("tr");
    row.className = `diff-line diff-line-${line.kind}`;
    row.append(
      lineNumber(line.oldLine),
      lineNumber(line.newLine),
      diffMarker(line.kind),
    );
    const source = document.createElement("td");
    source.className = "diff-source";
    if (line.segments && line.segments.length > 0) {
      for (const segment of line.segments) {
        if (segment.changed) {
          const highlight = document.createElement("span");
          highlight.className = "diff-inline-change";
          highlight.textContent = segment.text;
          source.append(highlight);
        } else {
          source.append(document.createTextNode(segment.text));
        }
      }
    } else {
      source.textContent = line.text;
    }
    if (!source.textContent) source.textContent = " ";
    row.append(source);
    diffBody.append(row);
  }
};

function lineNumber(value?: number): HTMLTableCellElement {
  const cell = document.createElement("td");
  cell.className = "diff-line-number";
  cell.textContent = value === undefined ? "" : String(value);
  return cell;
}

function diffMarker(
  kind: "context" | "addition" | "deletion",
): HTMLTableCellElement {
  const cell = document.createElement("td");
  cell.className = "diff-marker";
  cell.textContent =
    kind === "addition" ? "+" : kind === "deletion" ? "−" : " ";
  return cell;
}

function stat(text: string, kind: "addition" | "deletion"): HTMLSpanElement {
  const element = document.createElement("span");
  element.className = `diff-stat diff-stat-${kind}`;
  element.textContent = text;
  return element;
}

window.reloadLocalAssets = (localAssetVersion: number) => {
  updateLocalAssetURLs(content, localAssetVersion);
};

window.applyGitHubReferenceMetadata = (
  renderID: string,
  metadata: GitHubReferenceMetadata[],
) => {
  if (renderID !== String(currentRenderID)) return;
  const scrolling = document.scrollingElement ?? document.documentElement;
  const oldRange = Math.max(1, scrolling.scrollHeight - scrolling.clientHeight);
  const oldRatio = scrolling.scrollTop / oldRange;
  applyGitHubReferenceMetadata(content, metadata, currentRepository);
  requestAnimationFrame(() => {
    const newRange = Math.max(
      0,
      scrolling.scrollHeight - scrolling.clientHeight,
    );
    scrolling.scrollTop = oldRatio * newRange;
  });
};

function updateLocalAssetURLs(
  root: ParentNode,
  localAssetVersion: number,
): void {
  for (const image of root.querySelectorAll<HTMLImageElement>("img[src]")) {
    const url = localAssetURL(image);
    if (!url) continue;
    url.searchParams.set("galley-version", String(localAssetVersion));
    image.src = url.href;
  }
}

function observeLocalAssets(): void {
  const urls = new Set<string>();
  for (const image of content.querySelectorAll<HTMLImageElement>("img[src]")) {
    const url = localAssetURL(image);
    if (!url) continue;
    url.searchParams.delete("galley-version");
    urls.add(url.href);
  }
  window.webkit?.messageHandlers?.observeLocalAssets?.postMessage([...urls]);
}

function localAssetURL(image: HTMLImageElement): URL | undefined {
  try {
    const url = new URL(image.getAttribute("src") || "", window.location.href);
    if (url.protocol === "galley:" && url.hostname === "document") {
      return url;
    }
  } catch {
    // Invalid image URLs remain inert.
  }
  return undefined;
}

window.showReadError = (message: string) => {
  errorBanner.textContent = message;
  errorBanner.hidden = false;
};

document.addEventListener("click", (event) => {
  if (!(event.target instanceof Element)) return;
  const link = event.target.closest<HTMLAnchorElement>("a[href]");
  if (!link) return;

  const href = link.getAttribute("href");
  if (!href || href.startsWith("#")) return;

  event.preventDefault();
  window.webkit?.messageHandlers?.openLink?.postMessage(href);
});

function requiredElement<ElementType extends HTMLElement>(
  id: string,
): ElementType {
  const element = document.getElementById(id);
  if (!element) throw new Error(`Missing required element #${id}`);
  return element as ElementType;
}
