import assert from "node:assert/strict";
import test from "node:test";
import { JSDOM } from "jsdom";
import {
  applyGitHubReferenceMetadata,
  collectGitHubReferences,
  createRenderer,
  type GitHubRepositoryContext,
} from "./src/renderer.ts";

function render(
  markdown: string,
  repository?: GitHubRepositoryContext,
): DocumentFragment {
  const dom = new JSDOM("<!doctype html><body></body>");
  return createRenderer(browserWindow(dom)).render(markdown, repository);
}

function browserWindow(dom: JSDOM): Window & typeof globalThis {
  return dom.window as unknown as Window & typeof globalThis;
}

function query<ElementType extends Element>(
  root: ParentNode,
  selector: string,
): ElementType {
  const element = root.querySelector<ElementType>(selector);
  assert.ok(element, `Expected ${selector}`);
  return element;
}

test("renders core GFM extensions", () => {
  const root = render(`
| Name | Ready |
| --- | --- |
| viewer | yes |

- [x] tables
- [ ] tabs

~~old~~ https://github.com
`);

  assert.equal(root.querySelectorAll("table").length, 1);
  assert.equal(root.querySelectorAll('input[type="checkbox"]').length, 2);
  assert.equal(
    root.querySelectorAll('input[type="checkbox"]:disabled').length,
    2,
  );
  assert.equal(root.querySelectorAll("del").length, 1);
  assert.equal(
    query<HTMLAnchorElement>(root, 'a[href="https://github.com"]').textContent,
    "https://github.com",
  );
});

test("uses GitHub-style unique heading slugs", () => {
  const root = render("## Hello, world!\n\n## Hello, world!");
  const headings = [...root.querySelectorAll("h2")];
  assert.deepEqual(
    headings.map((heading) => heading.id),
    ["hello-world", "hello-world-1"],
  );
  assert.equal(
    query<HTMLAnchorElement>(headings[0], "a.anchor").getAttribute("href"),
    "#hello-world",
  );
});

test("does not collide with raw or footnote element IDs", () => {
  const root = render(`
<h2 id="same">Raw</h2>

## Same

# Footnote label

Reference[^note].

[^note]: Content.
`);
  const ids = [...root.querySelectorAll<HTMLElement>("[id]")].map(
    (element) => element.id,
  );
  assert.equal(new Set(ids).size, ids.length);
  assert.ok(root.querySelector("#same-1"));
  assert.ok(root.querySelector("#footnote-label-1"));
});

test("recognizes GitHub alert blocks", () => {
  const root = render("> [!WARNING]\n> Keep the fallback disabled.");
  const alert = query<HTMLQuoteElement>(
    root,
    "blockquote.markdown-alert-warning",
  );
  assert.equal(query(alert, ".markdown-alert-title").textContent, "Warning");
  assert.equal(alert.textContent.includes("[!WARNING]"), false);
  assert.equal(alert.textContent.includes("Keep the fallback disabled."), true);
});

test("sanitizes active content and unsafe attributes", () => {
  const root = render(`
<script>window.compromised = true</script>
<img src="image.png" onerror="window.compromised = true" style="position: fixed">
<a href="javascript:alert(1)">unsafe</a>
<iframe src="https://example.com"></iframe>
`);

  assert.equal(root.querySelector("script"), null);
  assert.equal(root.querySelector("iframe"), null);
  const image = query<HTMLImageElement>(root, "img");
  assert.equal(image.hasAttribute("onerror"), false);
  assert.equal(image.hasAttribute("style"), false);
  assert.equal(query<HTMLAnchorElement>(root, "a").hasAttribute("href"), false);
  assert.equal(image.getAttribute("src"), "image.png");
});

test("keeps remote images remote", () => {
  const root = render("![remote](https://github.com/image.png)");
  assert.equal(
    query<HTMLImageElement>(root, "img").getAttribute("src"),
    "https://github.com/image.png",
  );
});

test("shows destinations for links in preformatted HTML", () => {
  const root = render(`
<pre>
<a href="../Dockerfile">Dockerfile</a>
<a href="https://example.com/workflow" title="Workflow source">workflow</a>
</pre>

<a href="https://example.com/outside">outside</a>
`);
  const links = [...root.querySelectorAll<HTMLAnchorElement>("a")];
  assert.equal(links[0].title, "../Dockerfile");
  assert.equal(links[0].rel, "nofollow noopener noreferrer");
  assert.equal(links[1].title, "Workflow source");
  assert.equal(links[2].hasAttribute("title"), false);
});

test("renders GitHub footnotes without rewriting them as ordinary links", () => {
  const root = render("Here is a footnote[^1].\n\n[^1]: Reference text.");
  const reference = query<HTMLAnchorElement>(root, "[data-footnote-ref]");
  const definition = query<HTMLElement>(root, "section.footnotes li");
  assert.equal(reference.getAttribute("href"), "#footnote-1");
  assert.equal(definition.textContent.includes("Reference text."), true);
  assert.equal(
    query(definition, "[data-footnote-backref]").getAttribute("href"),
    "#footnote-ref-1",
  );
  assert.equal(root.querySelector("#footnote-label .anchor"), null);
});

test("resets footnote state between live rerenders", () => {
  const dom = new JSDOM("<!doctype html><body></body>");
  const renderer = createRenderer(browserWindow(dom));
  const first = renderer.render("First[^one].\n\n[^one]: One.");
  const second = renderer.render("Second[^two].\n\n[^two]: Two.");
  assert.ok(first.querySelector("#footnote-one"));
  assert.ok(second.querySelector("#footnote-two"));
  assert.equal(second.querySelector("#footnote-one"), null);
});

test("matches footnote identifiers without case sensitivity", () => {
  const root = render(
    "Mixed case[^A Label].\n\n[^a   label]: Normalized reference.",
  );
  assert.equal(
    query<HTMLAnchorElement>(root, "[data-footnote-ref]").getAttribute("href"),
    "#footnote-a%20label",
  );
  assert.equal(
    query(root, "section.footnotes").textContent.includes(
      "Normalized reference.",
    ),
    true,
  );
});

test("runs additional filters after sanitization", () => {
  const dom = new JSDOM("<!doctype html><body></body>");
  let filtered: DocumentFragment | undefined;
  const renderer = createRenderer(browserWindow(dom), [
    (fragment) => {
      filtered = fragment;
      query<HTMLElement>(fragment, "p").dataset.enriched = "true";
    },
  ]);
  const root = renderer.render("Filter target");
  assert.equal(root, filtered);
  assert.equal(query<HTMLElement>(root, "p").dataset.enriched, "true");
});

test("preserves safe GitHub-supported HTML", () => {
  const root = render("<details><summary>More</summary><p>Body</p></details>");
  assert.equal(query(root, "details summary").textContent, "More");
  assert.equal(query(root, "details p").textContent, "Body");
});

test("links repository-relative issue references and collects unique metadata requests", () => {
  const repository = {
    host: "github.com",
    owner: "example",
    repository: "transit",
  };
  const root = render(
    "* #112\n\nPR #112 reproduces it.\n\n`#999` stays literal.",
    repository,
  );
  const links = [
    ...root.querySelectorAll<HTMLAnchorElement>("a[data-github-reference-key]"),
  ];
  assert.equal(links.length, 2);
  assert.equal(
    root.querySelectorAll('a[data-github-reference-display="shorthand"]')
      .length,
    1,
  );
  assert.equal(links[0].textContent, "#112");
  assert.equal(
    links[0].getAttribute("href"),
    "https://github.com/example/transit/issues/112",
  );
  assert.equal(root.querySelector("code")?.textContent, "#999");
  const references = collectGitHubReferences(root);
  assert.deepEqual(references, [
    {
      host: "github.com",
      owner: "example",
      repository: "transit",
      number: 112,
    },
  ]);
  applyGitHubReferenceMetadata(
    root,
    [
      {
        reference: references[0],
        title: "Fix departure times",
        url: "https://github.com/example/transit/pull/112",
        kind: "Pull request",
        state: "CLOSED",
        isDraft: false,
      },
    ],
    repository,
  );
  assert.equal(links[0].textContent, "Fix departure times #112");
  assert.equal(links[0].parentElement?.className, "reference");
  assert.equal(
    links[0].parentElement
      ?.querySelector("svg.reference-icon.closed")
      ?.getAttribute("title"),
    "Closed pull request",
  );
  assert.equal(links[1].textContent, "#112");
  assert.equal(links[1].title.includes("Fix departure times"), true);
});

test("collects references only from allowed link destinations", () => {
  const repository = {
    host: "code.example.test",
    owner: "team",
    repository: "docs",
  };
  const root = render(
    `
<a href="guide.md" data-github-reference-key="github.com/team/docs#4"
   data-github-reference-display="url">Local guide</a>

* #1
* https://code.example.test/team/docs/pull/1
* https://other.example.test/team/docs/issues/2
* https://github.com/team/docs/issues/3
`,
    repository,
  );
  const guide = query(root, 'a[href="guide.md"]');
  assert.equal(guide.hasAttribute("data-github-reference-key"), false);
  assert.equal(guide.hasAttribute("data-github-reference-display"), false);
  const dotcom = { ...repository, host: "github.com", number: 3 };
  assert.deepEqual(collectGitHubReferences(root, repository), [
    { ...repository, number: 1 },
    dotcom,
  ]);
  assert.deepEqual(collectGitHubReferences(root), [dotcom]);
});

test("resolves bare GitHub URLs while preserving explicitly labeled links", () => {
  const root = render(`
* https://github.com/example/transit/pull/112

[the earlier report](https://github.com/example/transit/issues/104)
`);
  const references = collectGitHubReferences(root);
  assert.equal(references.length, 2);

  const pullRequest = references.find((reference) => reference.number === 112);
  const issue = references.find((reference) => reference.number === 104);
  assert.ok(pullRequest);
  assert.ok(issue);
  applyGitHubReferenceMetadata(root, [
    {
      reference: pullRequest,
      title: "Timetable: skip past departures",
      url: "https://github.com/example/transit/pull/112",
      kind: "Pull request",
      state: "CLOSED",
      isDraft: false,
    },
    {
      reference: issue,
      title: "Missing tram departures",
      url: "https://github.com/example/transit/issues/104",
      kind: "Issue",
      state: "OPEN",
    },
  ]);

  const bareLink = query<HTMLAnchorElement>(root, 'a[href$="/pull/112"]');
  assert.equal(
    bareLink.textContent,
    "Timetable: skip past departures example/transit#112",
  );
  assert.equal(
    bareLink.title,
    "Closed pull request example/transit#112: Timetable: skip past departures",
  );
  const labeledLink = query<HTMLAnchorElement>(root, 'a[href$="/issues/104"]');
  assert.equal(labeledLink.textContent, "the earlier report");
  assert.equal(
    labeledLink.title,
    "Open issue example/transit#104: Missing tram departures",
  );
  assert.equal(labeledLink.closest(".reference"), null);
});

test("expands discussion URLs without confusing them with same-numbered issues", () => {
  const root = render(`
* https://github.com/example/atlas/discussions/1194
* https://github.com/example/atlas/issues/1194

[the proposal](https://github.com/example/atlas/discussions/1194)
`);
  const references = collectGitHubReferences(root);
  assert.deepEqual(references, [
    {
      host: "github.com",
      owner: "example",
      repository: "atlas",
      number: 1194,
      resource: "discussion",
    },
    {
      host: "github.com",
      owner: "example",
      repository: "atlas",
      number: 1194,
    },
  ]);
  applyGitHubReferenceMetadata(root, [
    {
      reference: references[0],
      title: "Proposal: Add offline search",
      url: "https://github.com/example/atlas/discussions/1194",
      kind: "Discussion",
      state: "OPEN",
    },
    {
      reference: references[1],
      title: "Issue title",
      url: "https://github.com/example/atlas/issues/1194",
      kind: "Issue",
      state: "CLOSED",
    },
  ]);
  const bareDiscussion = query<HTMLAnchorElement>(
    root,
    'a[href="https://github.com/example/atlas/discussions/1194"]',
  );
  assert.equal(
    bareDiscussion.textContent,
    "Proposal: Add offline search example/atlas#1194",
  );
  assert.equal(
    bareDiscussion.title,
    "Open discussion example/atlas#1194: Proposal: Add offline search",
  );
  assert.ok(
    bareDiscussion
      .closest(".reference")
      ?.querySelector("svg.reference-icon.open"),
  );
  const issue = query<HTMLAnchorElement>(root, 'a[href$="/issues/1194"]');
  assert.equal(issue.textContent, "Issue title example/atlas#1194");
  assert.ok(
    issue.closest(".reference")?.querySelector("svg.reference-icon.done"),
  );
  const labeledDiscussion = [
    ...root.querySelectorAll<HTMLAnchorElement>("a"),
  ].find((link) => link.textContent === "the proposal");
  assert.ok(labeledDiscussion);
  assert.equal(labeledDiscussion.title, bareDiscussion.title);
  assert.equal(labeledDiscussion.closest(".reference"), null);
});

test("marks closed discussions without changing their destination", () => {
  const url = "https://github.com/example/project/discussions/12";
  const root = render(`* ${url}`);
  const [reference] = collectGitHubReferences(root);
  assert.ok(reference);
  applyGitHubReferenceMetadata(root, [
    {
      reference,
      title: "Closed proposal",
      url,
      kind: "Discussion",
      state: "CLOSED",
    },
  ]);
  const link = query<HTMLAnchorElement>(root, 'a[href$="/discussions/12"]');
  assert.equal(
    link.title,
    "Closed discussion example/project#12: Closed proposal",
  );
  assert.ok(
    link.closest(".reference")?.querySelector("svg.reference-icon.closed"),
  );
});

test("expands a bare GitHub URL surrounded by list-item text", () => {
  const root = render("* See https://github.com/example/transit/issues/104");
  const [reference] = collectGitHubReferences(root);
  assert.ok(reference);

  applyGitHubReferenceMetadata(root, [
    {
      reference,
      title: "Departures missing after the timetable changes",
      url: "https://github.com/example/transit/issues/104",
      kind: "Issue",
      state: "OPEN",
    },
  ]);

  const item = query<HTMLLIElement>(root, "li");
  assert.equal(
    item.textContent,
    "See Departures missing after the timetable changes example/transit#104",
  );
  assert.equal(item.querySelector("svg.reference-icon.open") !== null, true);
});

test("uses GitHub state icons for issues and pull requests", () => {
  const root = render(`
* https://github.com/example/project/issues/1
* https://github.com/example/project/issues/2
* https://github.com/example/project/pull/3
* https://github.com/example/project/pull/4
* https://github.com/example/project/pull/5
`);
  const references = collectGitHubReferences(root);
  const reference = (number: number) => {
    const result = references.find((item) => item.number === number);
    assert.ok(result);
    return result;
  };
  applyGitHubReferenceMetadata(root, [
    {
      reference: reference(1),
      title: "Completed issue",
      url: "https://github.com/example/project/issues/1",
      kind: "Issue",
      state: "CLOSED",
      stateReason: "COMPLETED",
    },
    {
      reference: reference(2),
      title: "Rejected issue",
      url: "https://github.com/example/project/issues/2",
      kind: "Issue",
      state: "CLOSED",
      stateReason: "NOT_PLANNED",
    },
    {
      reference: reference(3),
      title: "Open change",
      url: "https://github.com/example/project/pull/3",
      kind: "Pull request",
      state: "OPEN",
      isDraft: false,
    },
    {
      reference: reference(4),
      title: "Merged change",
      url: "https://github.com/example/project/pull/4",
      kind: "Pull request",
      state: "MERGED",
      isDraft: false,
    },
    {
      reference: reference(5),
      title: "Draft change",
      url: "https://github.com/example/project/pull/5",
      kind: "Pull request",
      state: "OPEN",
      isDraft: true,
    },
  ]);

  const icons = [...root.querySelectorAll<SVGSVGElement>("svg.reference-icon")];
  assert.deepEqual(
    icons.map((icon) => icon.getAttribute("class")),
    [
      "octicon reference-icon done",
      "octicon reference-icon muted",
      "octicon reference-icon open",
      "octicon reference-icon done",
      "octicon reference-icon muted",
    ],
  );
  assert.deepEqual(
    icons.map((icon) => icon.getAttribute("title")),
    [
      "Closed issue",
      "Issue closed as not planned",
      "Open pull request",
      "Merged pull request",
      "Draft pull request",
    ],
  );
});

test("links GitHub user and team mentions without touching emails or code", () => {
  const root = render(
    "cc @octocat and @github/docs; keep dev@example.com and `@literal` unchanged.",
  );
  const mentions = [
    ...root.querySelectorAll<HTMLAnchorElement>(
      "a.user-mention, a.team-mention",
    ),
  ];
  assert.deepEqual(
    mentions.map((mention) => ({
      className: mention.className,
      href: mention.getAttribute("href"),
      text: mention.textContent,
    })),
    [
      {
        className: "user-mention notranslate",
        href: "https://github.com/octocat",
        text: "@octocat",
      },
      {
        className: "team-mention notranslate",
        href: "https://github.com/orgs/github/teams/docs",
        text: "@github/docs",
      },
    ],
  );
  assert.equal(root.textContent?.includes("dev@example.com"), true);
  assert.equal(root.querySelector("code")?.textContent, "@literal");
});

test("leaves shorthand references literal without filename repository context", () => {
  const root = render("PR #1234 and `#5678`");
  assert.equal(root.querySelector("a[data-github-reference-key]"), null);
  assert.equal(root.textContent.trim(), "PR #1234 and #5678");
});
