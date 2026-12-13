import { mkdir, readdir, readFile, writeFile } from "node:fs/promises";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { build } from "esbuild";

const root = dirname(fileURLToPath(import.meta.url));
const output = resolve(root, "../Sources/GalleyProof/Resources/Web");
await mkdir(output, { recursive: true });

await build({
  entryPoints: [resolve(root, "src/app.ts")],
  bundle: true,
  minify: true,
  legalComments: "none",
  sourcemap: false,
  target: ["safari17"],
  outfile: resolve(output, "app.js"),
  loader: { ".woff2": "dataurl" },
});

const workerBuild = await build({
  absWorkingDir: root,
  metafile: true,
  entryPoints: [
    fileURLToPath(
      import.meta.resolve("@pierre/diffs/worker/worker-portable.js"),
    ),
  ],
  bundle: true,
  minify: true,
  legalComments: "inline",
  target: ["safari17"],
  format: "iife",
  write: false,
  outfile: "review-worker.js",
});

const reviewBuild = await build({
  absWorkingDir: root,
  metafile: true,
  entryPoints: [resolve(root, "src/review.ts")],
  bundle: true,
  minify: true,
  legalComments: "linked",
  sourcemap: false,
  target: ["safari17"],
  outfile: resolve(output, "review.js"),
  define: {
    __REVIEW_WORKER_SOURCE__: JSON.stringify(workerBuild.outputFiles[0].text),
  },
});

// Retain licenses for the packages actually included in the offline review bundle.
const packageDirectories = new Set();
for (const input of [
  ...Object.keys(reviewBuild.metafile.inputs),
  ...Object.keys(workerBuild.metafile.inputs),
]) {
  // A package may also have a module-type-only package.json under dist/.
  // Its license lives at the package root, including for nested dependencies.
  const parts = input.split("/");
  const start = parts.lastIndexOf("node_modules") + 1;
  if (!start) continue;
  const end = start + (parts[start].startsWith("@") ? 2 : 1);
  packageDirectories.add(resolve(root, ...parts.slice(0, end)));
}
const licenses = [];
for (const directory of [...packageDirectories].sort()) {
  const manifest = JSON.parse(
    await readFile(resolve(directory, "package.json"), "utf8"),
  );
  const before = licenses.length;
  for (const file of (await readdir(directory)).sort()) {
    if (!/^(licen[cs]e|copying|notice)([.-]|$)/i.test(file)) continue;
    licenses.push(
      `${manifest.name}@${manifest.version} — ${file}\n\n${await readFile(resolve(directory, file), "utf8")}`,
    );
  }
  // lru_map distributes the full MIT notice only in its README.
  if (licenses.length === before && manifest.name === "lru_map") {
    const readme = await readFile(resolve(directory, "README.md"), "utf8");
    const notice = readme.split("# MIT license")[1]?.trim();
    if (notice)
      licenses.push(`lru_map@${manifest.version} — README.md\n\n${notice}`);
  }
  if (licenses.length === before)
    throw new Error(`Missing license for ${manifest.name}@${manifest.version}`);
}
await writeFile(
  resolve(output, "review-licenses.txt"),
  licenses.join("\n\n---\n\n"),
);

await writeFile(
  resolve(output, "review.html"),
  `<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline' 'wasm-unsafe-eval'; worker-src blob:; style-src 'unsafe-inline'; font-src data:; connect-src 'none'">
<style>/*__GALLEY_CSS__*/</style>
</head>
<body>
<div id="review-layout">
<aside id="review-tree-panel" aria-label="Repository files">
<header id="review-tree-header">
<input id="review-file-filter" type="search" aria-label="Filter file paths" placeholder="Filter paths" spellcheck="false" autocomplete="off">
</header>
<div id="review-type-changes" role="group" aria-label="File/directory changes" hidden>
<p>File/directory changes</p>
</div>
<div id="review-tree-body">
<div id="review-tree-mount"></div>
<p id="review-tree-empty" role="status">Loading files…</p>
</div>
</aside>
<div id="review-tree-divider" role="separator" tabindex="0" aria-label="File tree width" aria-orientation="vertical" aria-controls="review-tree-panel" aria-valuemin="160" aria-valuemax="420" aria-valuenow="240" title="Drag or use arrow keys to resize; double-click to reset"></div>
<section id="review-source">
<div id="review-notice" role="status">Select a comparison and file.</div>
<main id="review-code" aria-label="Code review"></main>
</section>
</div>
<script>/*__GALLEY_JS__*/</script>
</body>
</html>`,
  "utf8",
);

// Swift inserts these assets into a static shell. Keeping the shell native
// lets every web view use its document directory as the base URL.
await writeFile(
  resolve(output, "shell.html"),
  `<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>/*__GALLEY_CSS__*/</style>
</head>
<body>
<div id="render-error" class="render-error" role="alert" hidden></div>
<main id="preview-shell" class="preview-shell">
<article id="content" class="markdown-body"></article>
</main>
<main id="raw-shell" class="raw-shell" hidden>
<textarea id="raw-source" class="raw-source" aria-label="Raw Markdown source" readonly wrap="off" spellcheck="false"></textarea>
</main>
<main id="diff-shell" class="diff-shell" hidden>
<header class="diff-header">
<div id="diff-path" class="diff-path"></div>
<div id="diff-stats" class="diff-stats"></div>
</header>
<p id="diff-empty" class="diff-empty">Edit the file to capture another version.</p>
<table class="diff-table" aria-label="Source changes">
<tbody id="diff-body"></tbody>
</table>
</main>
<script>/*__GALLEY_JS__*/</script>
</body>
</html>
`,
  "utf8",
);
