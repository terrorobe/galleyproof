import createDOMPurify from "dompurify";
import { slug as githubSlug } from "github-slugger";
import { Marked } from "marked";
import { githubFootnotes } from "./footnotes.js";

type BrowserWindow = Window & typeof globalThis;

export interface GitHubRepositoryContext {
  host: string;
  owner: string;
  repository: string;
}

export interface GitHubReference extends GitHubRepositoryContext {
  number: number;
  resource?: "discussion";
}

export interface GitHubReferenceMetadata {
  reference: GitHubReference;
  title: string;
  url: string;
  kind: "Issue" | "Pull request" | "Discussion";
  state: "OPEN" | "CLOSED" | "MERGED";
  stateReason?: "COMPLETED" | "NOT_PLANNED";
  isDraft?: boolean;
}

interface FilterContext {
  window: BrowserWindow;
  repository?: GitHubRepositoryContext;
}

type FragmentFilter = (
  fragment: DocumentFragment,
  context: FilterContext,
) => void;

const alertTypes = new Set(["NOTE", "TIP", "IMPORTANT", "WARNING", "CAUTION"]);
const parser = new Marked().use(githubFootnotes());

export function createRenderer(
  window: BrowserWindow,
  additionalFilters: FragmentFilter[] = [],
) {
  const purifier = createDOMPurify(window);
  const filters = [...standardFragmentFilters, ...additionalFilters];

  function render(
    markdown: string,
    repository?: GitHubRepositoryContext,
  ): DocumentFragment {
    const parsed = parser.parse(markdown, {
      async: false,
      breaks: false,
      gfm: true,
    }) as string;

    const fragment = purifier.sanitize(parsed, {
      RETURN_DOM_FRAGMENT: true,
      USE_PROFILES: { html: true },
      FORBID_TAGS: ["script", "style", "iframe", "object", "embed", "form"],
      FORBID_ATTR: [
        "style",
        "srcdoc",
        "srcset",
        "data-github-reference-key",
        "data-github-reference-display",
      ],
    });

    for (const filter of filters) {
      filter(fragment, { window, repository });
    }
    return fragment;
  }

  return { render };
}

const standardFragmentFilters: FragmentFilter[] = [
  (fragment) => decorateHeadings(fragment),
  (fragment) => decorateTaskLists(fragment),
  (fragment, context) => decorateAlerts(fragment, context.window),
  (fragment, context) =>
    decorateMentions(fragment, context.window, context.repository?.host),
  (fragment, context) =>
    decorateGitHubReferences(fragment, context.window, context.repository),
  (fragment) => decorateLinks(fragment),
  (fragment) => decorateImages(fragment),
];

function decorateHeadings(fragment: DocumentFragment): void {
  const usedIDs = new Set(
    [...fragment.querySelectorAll<HTMLElement>("[id]")].map(
      (element) => element.id,
    ),
  );
  for (const heading of fragment.querySelectorAll<HTMLHeadingElement>(
    "h1, h2, h3, h4, h5, h6",
  )) {
    if (heading.id) continue;
    const baseID = githubSlug(heading.textContent || "");
    let id = baseID;
    let suffix = 0;
    while (usedIDs.has(id)) {
      suffix += 1;
      id = `${baseID}-${suffix}`;
    }
    usedIDs.add(id);
    heading.id = id;
    const anchor = heading.ownerDocument.createElement("a");
    anchor.className = "anchor";
    anchor.href = `#${id}`;
    anchor.setAttribute("aria-label", "Permalink");
    anchor.innerHTML = '<span class="octicon-link" aria-hidden="true"></span>';
    heading.prepend(anchor);
  }
}

function decorateTaskLists(fragment: DocumentFragment): void {
  for (const checkbox of fragment.querySelectorAll<HTMLInputElement>(
    'input[type="checkbox"]',
  )) {
    checkbox.disabled = true;
    checkbox.classList.add("task-list-item-checkbox");
    const item = checkbox.closest("li");
    if (!item) continue;
    item.classList.add("task-list-item");
    const list = item.parentElement;
    if (list && (list.tagName === "UL" || list.tagName === "OL")) {
      list.classList.add("contains-task-list");
    }
  }
}

function decorateAlerts(
  fragment: DocumentFragment,
  window: BrowserWindow,
): void {
  for (const blockquote of fragment.querySelectorAll<HTMLQuoteElement>(
    "blockquote",
  )) {
    const first = blockquote.firstElementChild;
    if (!first) continue;
    const match = (first.textContent || "").match(
      /^\s*\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\](?:\s|$)/i,
    );
    if (!match) continue;

    const type = match[1].toUpperCase();
    if (!alertTypes.has(type)) continue;
    stripAlertMarker(first, type, window);

    blockquote.classList.add(
      "markdown-alert",
      `markdown-alert-${type.toLowerCase()}`,
    );
    const title = blockquote.ownerDocument.createElement("p");
    title.className = "markdown-alert-title";
    title.textContent = type[0] + type.slice(1).toLowerCase();
    blockquote.prepend(title);

    if (!(first.textContent || "").trim() && first.children.length === 0) {
      first.remove();
    }
  }
}

function stripAlertMarker(
  element: Element,
  type: string,
  window: BrowserWindow,
): void {
  const walker = element.ownerDocument.createTreeWalker(
    element,
    window.NodeFilter.SHOW_TEXT,
  );
  let node = walker.nextNode();
  while (node) {
    const pattern = new RegExp(
      `^(\\s*)\\[!${type}\\](?:[ \\t]*\\n?|\\s+)`,
      "i",
    );
    if (pattern.test(node.nodeValue || "")) {
      node.nodeValue = (node.nodeValue || "").replace(pattern, "");
      return;
    }
    if ((node.nodeValue || "").trim()) return;
    node = walker.nextNode();
  }
}

function decorateMentions(
  fragment: DocumentFragment,
  window: BrowserWindow,
  host = "github.com",
): void {
  const textNodes: Text[] = [];
  const walker = fragment.ownerDocument.createTreeWalker(
    fragment,
    window.NodeFilter.SHOW_TEXT,
  );
  let node = walker.nextNode();
  while (node) {
    if (
      node instanceof window.Text &&
      !node.parentElement?.closest("a, code, pre, kbd, samp") &&
      /(^|[^\w@])@[A-Za-z0-9]/.test(node.nodeValue || "")
    ) {
      textNodes.push(node);
    }
    node = walker.nextNode();
  }

  for (const textNode of textNodes) {
    linkMentions(textNode, host);
  }
}

function linkMentions(textNode: Text, host: string): void {
  const text = textNode.nodeValue || "";
  const handle = "[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?";
  const pattern = new RegExp(
    `(^|[^\\w@])@(${handle})(?:/(${handle}))?(?![A-Za-z0-9-])`,
    "g",
  );
  const replacement = textNode.ownerDocument.createDocumentFragment();
  let cursor = 0;
  for (const match of text.matchAll(pattern)) {
    const mentionStart = match.index + match[1].length;
    replacement.append(text.slice(cursor, mentionStart));
    const link = textNode.ownerDocument.createElement("a");
    const organization = match[2];
    const team = match[3];
    link.className = team
      ? "team-mention notranslate"
      : "user-mention notranslate";
    link.href = team
      ? `https://${host}/orgs/${organization}/teams/${team}`
      : `https://${host}/${organization}`;
    link.textContent = team ? `@${organization}/${team}` : `@${organization}`;
    replacement.append(link);
    cursor = mentionStart + link.textContent.length;
  }
  replacement.append(text.slice(cursor));
  textNode.replaceWith(replacement);
}

function decorateGitHubReferences(
  fragment: DocumentFragment,
  window: BrowserWindow,
  repository?: GitHubRepositoryContext,
): void {
  for (const link of fragment.querySelectorAll<HTMLAnchorElement>("a[href]")) {
    const reference = parseGitHubReferenceURL(
      link.getAttribute("href") || "",
      repository,
    );
    if (!reference) continue;
    markGitHubReference(
      link,
      reference,
      link.textContent?.trim() === link.getAttribute("href")?.trim()
        ? "url"
        : "label",
    );
  }

  if (!repository) return;
  const textNodes: Text[] = [];
  const walker = fragment.ownerDocument.createTreeWalker(
    fragment,
    window.NodeFilter.SHOW_TEXT,
  );
  let node = walker.nextNode();
  while (node) {
    if (
      node instanceof window.Text &&
      !node.parentElement?.closest("a, code, pre, kbd, samp") &&
      /(^|[\s([{,:;])#[1-9]\d*\b/.test(node.nodeValue || "")
    ) {
      textNodes.push(node);
    }
    node = walker.nextNode();
  }

  for (const textNode of textNodes) {
    linkShorthandReferences(textNode, repository);
  }
}

function parseGitHubReferenceURL(
  href: string,
  repository?: GitHubRepositoryContext,
): GitHubReference | undefined {
  let url: URL;
  try {
    url = new URL(href);
  } catch {
    return undefined;
  }
  const host = url.hostname.toLowerCase();
  if (
    url.protocol !== "https:" ||
    (host !== "github.com" && host !== repository?.host.toLowerCase())
  ) {
    return undefined;
  }
  const components = url.pathname.split("/").filter(Boolean);
  if (
    components.length < 4 ||
    !["issues", "pull", "discussions"].includes(components[2]) ||
    !/^[1-9]\d*$/.test(components[3])
  ) {
    return undefined;
  }
  const number = Number(components[3]);
  if (!Number.isSafeInteger(number)) return undefined;
  return {
    host,
    owner: components[0].toLowerCase(),
    repository: components[1].toLowerCase(),
    number,
    ...(components[2] === "discussions"
      ? { resource: "discussion" as const }
      : {}),
  };
}

function linkShorthandReferences(
  textNode: Text,
  repository: GitHubRepositoryContext,
): void {
  const text = textNode.nodeValue || "";
  const pattern = /(^|[\s([{,:;])#([1-9]\d*)\b/g;
  const replacement = textNode.ownerDocument.createDocumentFragment();
  let cursor = 0;
  for (const match of text.matchAll(pattern)) {
    const number = Number(match[2]);
    if (!Number.isSafeInteger(number)) continue;
    const referenceStart = match.index + match[1].length;
    replacement.append(text.slice(cursor, referenceStart));
    const link = textNode.ownerDocument.createElement("a");
    link.href = `https://${repository.host}/${repository.owner}/${repository.repository}/issues/${number}`;
    link.textContent = `#${number}`;
    const display =
      textNode.parentElement?.textContent?.trim() === `#${number}`
        ? "shorthand"
        : "label";
    markGitHubReference(link, { ...repository, number }, display);
    replacement.append(link);
    cursor = referenceStart + match[2].length + 1;
  }
  replacement.append(text.slice(cursor));
  textNode.replaceWith(replacement);
}

function markGitHubReference(
  link: HTMLAnchorElement,
  reference: GitHubReference,
  display: "label" | "shorthand" | "url",
): void {
  link.dataset.githubReferenceKey = githubReferenceKey(reference);
  link.dataset.githubReferenceDisplay = display;
}

export function collectGitHubReferences(
  root: ParentNode,
  repository?: GitHubRepositoryContext,
): GitHubReference[] {
  const references = new Map<string, GitHubReference>();
  for (const link of root.querySelectorAll<HTMLAnchorElement>(
    "a[data-github-reference-key]",
  )) {
    const reference = parseGitHubReferenceURL(
      link.getAttribute("href") || "",
      repository,
    );
    if (reference) references.set(githubReferenceKey(reference), reference);
  }
  return [...references.values()];
}

export function applyGitHubReferenceMetadata(
  root: ParentNode,
  metadata: GitHubReferenceMetadata[],
  currentRepository?: GitHubRepositoryContext,
): void {
  const byKey = new Map(
    metadata.map((item) => [githubReferenceKey(item.reference), item]),
  );
  for (const link of root.querySelectorAll<HTMLAnchorElement>(
    "a[data-github-reference-key]",
  )) {
    const item = byKey.get(link.dataset.githubReferenceKey || "");
    if (!item) continue;
    const appearance = referenceAppearance(item);
    link.classList.add("issue-link");
    link.title = `${appearance.label} ${item.reference.owner}/${item.reference.repository}#${item.reference.number}: ${item.title}`;
    const display = link.dataset.githubReferenceDisplay;
    if (display !== "shorthand" && display !== "url") continue;

    if (display === "shorthand") link.href = item.url;
    const shorthand = link.ownerDocument.createElement("span");
    shorthand.className = "issue-shorthand";
    shorthand.textContent = `\u00a0${referenceShorthand(item.reference, currentRepository)}`;
    link.replaceChildren(item.title, shorthand);

    const wrapper = link.ownerDocument.createElement("span");
    wrapper.className = "reference";
    link.replaceWith(wrapper);
    wrapper.append(createReferenceIcon(link.ownerDocument, appearance), link);
  }
}

interface ReferenceAppearance {
  icon: keyof typeof octiconPaths;
  stateClass: "closed" | "done" | "muted" | "open";
  label: string;
}

function referenceAppearance(
  metadata: GitHubReferenceMetadata,
): ReferenceAppearance {
  if (metadata.kind === "Discussion") {
    return {
      icon: "comment-discussion",
      stateClass: metadata.state === "CLOSED" ? "closed" : "open",
      label:
        metadata.state === "CLOSED" ? "Closed discussion" : "Open discussion",
    };
  }

  if (metadata.kind === "Issue") {
    if (metadata.state === "OPEN") {
      return { icon: "issue-opened", stateClass: "open", label: "Open issue" };
    }
    if (metadata.stateReason === "NOT_PLANNED") {
      return {
        icon: "skip",
        stateClass: "muted",
        label: "Issue closed as not planned",
      };
    }
    return { icon: "issue-closed", stateClass: "done", label: "Closed issue" };
  }

  if (metadata.isDraft && metadata.state === "OPEN") {
    return {
      icon: "git-pull-request-draft",
      stateClass: "muted",
      label: "Draft pull request",
    };
  }
  if (metadata.state === "MERGED") {
    return {
      icon: "git-merge",
      stateClass: "done",
      label: "Merged pull request",
    };
  }
  if (metadata.state === "CLOSED") {
    return {
      icon: "git-pull-request-closed",
      stateClass: "closed",
      label: "Closed pull request",
    };
  }
  return {
    icon: "git-pull-request",
    stateClass: "open",
    label: "Open pull request",
  };
}

// Primer Octicons 16px paths, MIT licensed; see THIRD_PARTY_NOTICES.md.
const octiconPaths = {
  "comment-discussion": [
    "M1.75 1h8.5c.966 0 1.75.784 1.75 1.75v5.5A1.75 1.75 0 0 1 10.25 10H7.061l-2.574 2.573A1.458 1.458 0 0 1 2 11.543V10h-.25A1.75 1.75 0 0 1 0 8.25v-5.5C0 1.784.784 1 1.75 1ZM1.5 2.75v5.5c0 .138.112.25.25.25h1a.75.75 0 0 1 .75.75v2.19l2.72-2.72a.749.749 0 0 1 .53-.22h3.5a.25.25 0 0 0 .25-.25v-5.5a.25.25 0 0 0-.25-.25h-8.5a.25.25 0 0 0-.25.25Zm13 2a.25.25 0 0 0-.25-.25h-.5a.75.75 0 0 1 0-1.5h.5c.966 0 1.75.784 1.75 1.75v5.5A1.75 1.75 0 0 1 14.25 12H14v1.543a1.458 1.458 0 0 1-2.487 1.03L9.22 12.28a.749.749 0 0 1 .326-1.275.749.749 0 0 1 .734.215l2.22 2.22v-2.19a.75.75 0 0 1 .75-.75h1a.25.25 0 0 0 .25-.25Z",
  ],
  "issue-opened": [
    "M8 9.5a1.5 1.5 0 1 0 0-3 1.5 1.5 0 0 0 0 3Z",
    "M8 0a8 8 0 1 1 0 16A8 8 0 0 1 8 0ZM1.5 8a6.5 6.5 0 1 0 13 0 6.5 6.5 0 0 0-13 0Z",
  ],
  "issue-closed": [
    "M11.28 6.78a.75.75 0 0 0-1.06-1.06L7.25 8.69 5.78 7.22a.75.75 0 0 0-1.06 1.06l2 2a.75.75 0 0 0 1.06 0l3.5-3.5Z",
    "M16 8A8 8 0 1 1 0 8a8 8 0 0 1 16 0Zm-1.5 0a6.5 6.5 0 1 0-13 0 6.5 6.5 0 0 0 13 0Z",
  ],
  skip: [
    "M8 0a8 8 0 1 1 0 16A8 8 0 0 1 8 0ZM1.5 8a6.5 6.5 0 1 0 13 0 6.5 6.5 0 0 0-13 0Zm9.78-2.22-5.5 5.5a.749.749 0 0 1-1.275-.326.749.749 0 0 1 .215-.734l5.5-5.5a.751.751 0 0 1 1.042.018.751.751 0 0 1 .018 1.042Z",
  ],
  "git-pull-request": [
    "M1.5 3.25a2.25 2.25 0 1 1 3 2.122v5.256a2.251 2.251 0 1 1-1.5 0V5.372A2.25 2.25 0 0 1 1.5 3.25Zm5.677-.177L9.573.677A.25.25 0 0 1 10 .854V2.5h1A2.5 2.5 0 0 1 13.5 5v5.628a2.251 2.251 0 1 1-1.5 0V5a1 1 0 0 0-1-1h-1v1.646a.25.25 0 0 1-.427.177L7.177 3.427a.25.25 0 0 1 0-.354ZM3.75 2.5a.75.75 0 1 0 0 1.5.75.75 0 0 0 0-1.5Zm0 9.5a.75.75 0 1 0 0 1.5.75.75 0 0 0 0-1.5Zm8.25.75a.75.75 0 1 0 1.5 0 .75.75 0 0 0-1.5 0Z",
  ],
  "git-pull-request-closed": [
    "M3.25 1A2.25 2.25 0 0 1 4 5.372v5.256a2.251 2.251 0 1 1-1.5 0V5.372A2.251 2.251 0 0 1 3.25 1Zm9.5 5.5a.75.75 0 0 1 .75.75v3.378a2.251 2.251 0 1 1-1.5 0V7.25a.75.75 0 0 1 .75-.75Zm-2.03-5.273a.75.75 0 0 1 1.06 0l.97.97.97-.97a.748.748 0 0 1 1.265.332.75.75 0 0 1-.205.729l-.97.97.97.97a.751.751 0 0 1-.018 1.042.751.751 0 0 1-1.042.018l-.97-.97-.97.97a.749.749 0 0 1-1.275-.326.749.749 0 0 1 .215-.734l.97-.97-.97-.97a.75.75 0 0 1 0-1.06ZM2.5 3.25a.75.75 0 1 0 1.5 0 .75.75 0 0 0-1.5 0ZM3.25 12a.75.75 0 1 0 0 1.5.75.75 0 0 0 0-1.5Zm9.5 0a.75.75 0 1 0 0 1.5.75.75 0 0 0 0-1.5Z",
  ],
  "git-merge": [
    "M5.45 5.154A4.25 4.25 0 0 0 9.25 7.5h1.378a2.251 2.251 0 1 1 0 1.5H9.25A5.734 5.734 0 0 1 5 7.123v3.505a2.25 2.25 0 1 1-1.5 0V5.372a2.25 2.25 0 1 1 1.95-.218ZM4.25 13.5a.75.75 0 1 0 0-1.5.75.75 0 0 0 0 1.5Zm8.5-4.5a.75.75 0 1 0 0-1.5.75.75 0 0 0 0 1.5ZM5 3.25a.75.75 0 1 0 0 .005V3.25Z",
  ],
  "git-pull-request-draft": [
    "M3.25 1A2.25 2.25 0 0 1 4 5.372v5.256a2.251 2.251 0 1 1-1.5 0V5.372A2.251 2.251 0 0 1 3.25 1Zm9.5 14a2.25 2.25 0 1 1 0-4.5 2.25 2.25 0 0 1 0 4.5ZM2.5 3.25a.75.75 0 1 0 1.5 0 .75.75 0 0 0-1.5 0ZM3.25 12a.75.75 0 1 0 0 1.5.75.75 0 0 0 0-1.5Zm9.5 0a1.25 1.25 0 1 1-2.5 0 1.25 1.25 0 0 1 2.5 0Zm0-4.25a1.25 1.25 0 1 1-2.5 0 1.25 1.25 0 0 1 2.5 0Z",
  ],
} as const;

function createReferenceIcon(
  document: Document,
  appearance: ReferenceAppearance,
): SVGSVGElement {
  const namespace = "http://www.w3.org/2000/svg";
  const icon = document.createElementNS(namespace, "svg");
  icon.setAttribute("viewBox", "0 0 16 16");
  icon.setAttribute("width", "16");
  icon.setAttribute("height", "16");
  icon.setAttribute("aria-hidden", "true");
  icon.setAttribute("title", appearance.label);
  icon.classList.add("octicon", "reference-icon", appearance.stateClass);
  for (const pathData of octiconPaths[appearance.icon]) {
    const path = document.createElementNS(namespace, "path");
    path.setAttribute("d", pathData);
    icon.append(path);
  }
  return icon;
}

function referenceShorthand(
  reference: GitHubReference,
  currentRepository?: GitHubRepositoryContext,
): string {
  const sameRepository =
    currentRepository?.host.toLowerCase() === reference.host.toLowerCase() &&
    currentRepository.owner.toLowerCase() === reference.owner.toLowerCase() &&
    currentRepository.repository.toLowerCase() ===
      reference.repository.toLowerCase();
  return sameRepository
    ? `#${reference.number}`
    : `${reference.owner}/${reference.repository}#${reference.number}`;
}

function githubReferenceKey(reference: GitHubReference): string {
  return `${reference.host.toLowerCase()}/${reference.owner.toLowerCase()}/${reference.repository.toLowerCase()}${reference.resource === "discussion" ? "/discussions" : ""}#${reference.number}`;
}

function decorateLinks(fragment: DocumentFragment): void {
  for (const link of fragment.querySelectorAll<HTMLAnchorElement>("a[href]")) {
    link.rel = "nofollow noopener noreferrer";
    const href = link.getAttribute("href");
    if (link.closest("pre") && !link.hasAttribute("title") && href) {
      link.title = href;
    }
  }
}

function decorateImages(fragment: DocumentFragment): void {
  for (const image of fragment.querySelectorAll<HTMLImageElement>("img")) {
    image.loading = "eager";
    image.decoding = "async";
  }
}
