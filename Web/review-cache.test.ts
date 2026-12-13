import assert from "node:assert/strict";
import test from "node:test";
import { parsePatchFiles } from "@pierre/diffs";
import { patchMatchesContents, ReviewCache } from "./src/review-cache.ts";

const patch = `diff --git a/src/a.ts b/src/a.ts
index 1111111..2222222 100644
--- a/src/a.ts
+++ b/src/a.ts
@@ -2,3 +2,3 @@
 stay
-old
+new
 keep
`;
const oldContent = "top\nstay\nold\nkeep\nbottom\n";
const newContent = "top\nstay\nnew\nkeep\nbottom\n";
const data = { id: "content-a", path: "src/a.ts", oldContent, newContent };
const pool = {
  isWorkingPool: () => false,
  primeDiffHighlightCache: async () => {},
};

test("cached hunks require unchanged omitted context as well as matching changed lines", () => {
  const diff = parsePatchFiles(patch, undefined, true)[0].files[0];
  assert.equal(patchMatchesContents(diff, oldContent, newContent), true);
  assert.equal(
    patchMatchesContents(diff, oldContent, newContent.replace("top", "TOP")),
    false,
  );
  assert.equal(
    patchMatchesContents(
      diff,
      oldContent,
      newContent.replace("bottom", "BOTTOM"),
    ),
    false,
  );
  assert.equal(
    patchMatchesContents(
      diff,
      oldContent,
      newContent.replace("new", "different"),
    ),
    false,
  );
});

test("a comparison parses the Git patch once and hydrates reusable full-file data", () => {
  const cache = new ReviewCache(pool);
  cache.begin({ generation: 1, identity: "comparison", patch });
  const first = cache.get(data);
  assert.ok(first.diff);
  assert.equal(first.diff.isPartial, false);
  assert.equal(first.diff.additionLines.join(""), newContent);
  assert.equal(first.diff.deletionLines.join(""), oldContent);
  assert.equal(cache.diagnostics().patchHits, 1);
  assert.strictEqual(cache.get(data), first);
  assert.equal(cache.diagnostics().diffPreparations, 1);
  assert.ok(first.diff.cacheKey?.includes("comparison"));
  const changed = cache.get({
    ...data,
    id: "content-b",
    newContent: newContent.replace("bottom", "changed outside hunk"),
  });
  assert.ok(
    changed.diff?.additionLines.join("").includes("changed outside hunk"),
  );
  assert.equal(cache.diagnostics().patchHits, 1);
  assert.equal(cache.diagnostics().diffPreparations, 2);
});

test("ignoring whitespace hides spacing edits without rewriting source lines or reusing the exact diff", () => {
  const cache = new ReviewCache(pool);
  cache.begin({ generation: 1, identity: "comparison", patch });
  const mixed = {
    ...data,
    newContent: newContent.replace("stay", "  s t\tay"),
  };
  const exact = cache.get(mixed);
  const filtered = cache.get(mixed, true);
  assert.ok(exact.diff && filtered.diff);
  assert.notEqual(filtered.diff.cacheKey, exact.diff.cacheKey);
  assert.equal(exact.diff.hunks[0].additionLines, 2);
  assert.equal(filtered.diff.hunks[0].additionLines, 1);
  assert.equal(filtered.diff.hunks[0].deletionLines, 1);
  assert.equal(filtered.diff.deletionLines.join(""), mixed.oldContent);
  assert.equal(filtered.diff.additionLines.join(""), mixed.newContent);
  assert.strictEqual(cache.get(mixed), exact);

  const whitespaceOnly = cache.get(
    {
      ...mixed,
      id: "spacing",
      newContent: mixed.newContent.replace("new", "old"),
    },
    true,
  );
  assert.equal(whitespaceOnly.diff?.hunks.length, 0);
  assert.match(whitespaceOnly.diffNotice ?? "", /Ignore Whitespace/);
  const extraLine = cache.get(
    { ...data, id: "extra-line", newContent: `${oldContent}  ` },
    true,
  );
  assert.equal(extraLine.diff?.hunks[0].additionLines, 1);
});

test("obsolete preparation cannot populate a new or invalidated comparison", () => {
  const cache = new ReviewCache(pool);
  cache.begin({ generation: 1, identity: "old", patch });
  cache.add(data, 1);
  cache.invalidate();
  cache.add({ ...data, id: "late" }, 1);
  assert.equal(cache.diagnostics().preparedFiles, 1);
  cache.begin({ generation: 2, identity: "new", patch });
  cache.add(data, 1);
  assert.equal(cache.diagnostics().preparedFiles, 0);
  cache.add(data, 2);
  assert.equal(cache.diagnostics().preparedFiles, 1);
});

test("untracked and empty-file diffs have a cached full-content fallback", () => {
  const cache = new ReviewCache(pool);
  cache.begin({ generation: 1, identity: "new-files", patch: "" });
  const added = cache.get({
    id: "added",
    path: "new.txt",
    newContent: "new\n",
  });
  const empty = cache.get({ id: "empty", path: "empty.txt", newContent: "" });
  assert.equal(added.oldFile, null);
  assert.equal(added.diff?.type, "new");
  assert.equal(empty.newFile?.contents, "");
  assert.equal(empty.diff?.type, "new");
});

test("large diffs keep full-file browsing without preparing an excessive diff", () => {
  const cache = new ReviewCache(pool);
  const newContent = "line\n".repeat(10001);
  const result = cache.get({ id: "large", path: "large.txt", newContent });
  assert.ok(result.diffNotice);
  assert.equal(result.diff, undefined);
  assert.equal(result.newFile?.contents, newContent);
  assert.equal(result.canLoadDiff, true);
  const data = { id: "large", path: "large.txt", newContent };
  assert.ok(cache.get(data, false, true).diff);
  assert.equal(cache.get(data).diff, undefined);
  const huge = cache.get(
    { ...data, id: "hard-limit", newContent: "x\n".repeat(50001) },
    false,
    true,
  );
  assert.equal(huge.diff, undefined);
  assert.ok(huge.diffNotice);
  assert.ok(!huge.canLoadDiff);
});
