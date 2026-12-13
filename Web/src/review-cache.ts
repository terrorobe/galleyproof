import {
  type FileContents,
  type FileDiffMetadata,
  hydratePartialDiff,
  parseDiffFromFile,
  parsePatchFiles,
  SPLIT_WITH_NEWLINES,
} from "@pierre/diffs";
import type { WorkerPoolManager } from "@pierre/diffs/worker";

export interface ReviewFileData {
  id: string;
  path: string;
  oldPath?: string;
  oldContent?: string;
  newContent?: string;
  notice?: string;
}
export interface ComparisonData {
  generation: number;
  identity: string;
  patch: string;
}
export interface PreparedFile {
  oldFile: FileContents | null;
  newFile: FileContents | null;
  diff?: FileDiffMetadata;
  diffNotice?: string;
  canLoadDiff?: boolean;
}

const lines = (text: string | undefined): string[] =>
  text ? text.split(SPLIT_WITH_NEWLINES) : [];

const normalLineLimit = 10000;
const confirmedLineLimit = 50000;
// Pierre forwards patch options to jsdiff. Bound its edit search on a confirmed large render.
const largePatchOptions = { context: 4, timeout: 1500 };

function boundedLineCount(text = ""): number {
  let count = 0;
  for (let start = 0; start < text.length; ) {
    if (++count > confirmedLineLimit) break;
    const end = text.indexOf("\n", start);
    if (end < 0) break;
    start = end + 1;
  }
  return count;
}

/** Compare line keys, then render the original text at the same line numbers on each side. */
function diffIgnoringWhitespace(
  oldFile: FileContents,
  newFile: FileContents,
  oldLines: string[],
  newLines: string[],
  options?: typeof largePatchOptions,
): FileDiffMetadata {
  // Prefix each line so a whitespace-only final line without a newline cannot disappear.
  const keys = (rows: string[]) =>
    rows.map((row) => `:${row.replace(/[^\S\n]/g, "")}`).join("");
  const diff = parseDiffFromFile(
    { name: oldFile.name, contents: keys(oldLines) },
    { name: newFile.name, contents: keys(newLines) },
    options,
    true,
  );
  diff.deletionLines = oldLines;
  diff.additionLines = newLines;
  return diff;
}

/** Check full contents before applying cached hunks to mutable index/worktree inputs. */
export function patchMatchesContents(
  diff: FileDiffMetadata,
  oldText?: string,
  newText?: string,
): boolean {
  if (diff.hunks.length === 0) return oldText === newText;
  const oldLines = lines(oldText);
  const newLines = lines(newText);
  let oldEnd = 0;
  let newEnd = 0;
  const equal = (a: string[], b: string[]) =>
    a.length === b.length && a.every((line, index) => line === b[index]);
  for (const hunk of diff.hunks) {
    const oldStart = Math.max(0, hunk.deletionStart - 1);
    const newStart = Math.max(0, hunk.additionStart - 1);
    if (
      oldStart < oldEnd ||
      newStart < newEnd ||
      !equal(oldLines.slice(oldEnd, oldStart), newLines.slice(newEnd, newStart))
    )
      return false;
    for (const [full, partial, start, offset, count] of [
      [
        oldLines,
        diff.deletionLines,
        hunk.deletionStart,
        hunk.deletionLineIndex,
        hunk.deletionCount,
      ],
      [
        newLines,
        diff.additionLines,
        hunk.additionStart,
        hunk.additionLineIndex,
        hunk.additionCount,
      ],
    ] as const) {
      for (let index = 0; index < count; index++) {
        if (full[Math.max(0, start - 1) + index] !== partial[offset + index])
          return false;
      }
    }
    oldEnd = oldStart + hunk.deletionCount;
    newEnd = newStart + hunk.additionCount;
  }
  return equal(oldLines.slice(oldEnd), newLines.slice(newEnd));
}

/** Comparison-local derived data; worker AST caches are separately bounded by the pool. */
export class ReviewCache {
  private generation = -1;
  private identity = "";
  private patches = new Map<string, FileDiffMetadata>();
  private entries = new Map<string, PreparedFile & { bytes: number }>();
  private bytes = 0;
  private queue: FileDiffMetadata[] = [];
  private epoch = 0;
  private pumping = false;
  private warming = false;
  private primed = 0;
  private preparations = 0;
  private patchHits = 0;

  constructor(
    private readonly pool: Pick<
      WorkerPoolManager,
      "isWorkingPool" | "primeDiffHighlightCache"
    >,
  ) {}

  begin(comparison: ComparisonData): void {
    this.invalidate();
    this.generation = comparison.generation;
    this.warming = true;
    this.identity = comparison.identity;
    this.entries.clear();
    this.bytes = 0;
    this.patches.clear();
    this.preparations = 0;
    this.patchHits = 0;
    // Unsupported combined/quoted patch forms fall back to full contents, once per file.
    try {
      for (const patch of parsePatchFiles(
        comparison.patch,
        comparison.identity,
        true,
      )) {
        for (const file of patch.files) this.patches.set(file.name, file);
      }
    } catch {
      this.patches.clear();
    }
  }

  invalidate(): void {
    this.epoch++;
    this.warming = false;
    this.queue = [];
    this.primed = 0;
  }

  add(data: ReviewFileData, generation: number): void {
    if (this.warming && generation === this.generation && !data.notice)
      this.get(data);
  }

  get(
    data: ReviewFileData,
    ignoreWhitespace = false,
    allowLargeDiff = false,
  ): PreparedFile {
    const key = `${data.id}:${ignoreWhitespace ? "filtered" : "exact"}:${allowLargeDiff}`;
    const existing = this.entries.get(key);
    if (existing) {
      this.entries.delete(key);
      this.entries.set(key, existing);
      return existing;
    }
    this.preparations++;
    const encoder = new TextEncoder();
    const oldBytes =
      data.oldContent == null ? 0 : encoder.encode(data.oldContent).byteLength;
    const newBytes =
      data.newContent == null ? 0 : encoder.encode(data.newContent).byteLength;
    const oldFile: FileContents | null =
      data.oldContent == null
        ? null
        : {
            name: data.oldPath ?? data.path,
            contents: data.oldContent,
            cacheKey: oldBytes <= 256 * 1024 ? `${data.id}:old` : undefined,
          };
    const newFile: FileContents | null =
      data.newContent == null
        ? null
        : {
            name: data.path,
            contents: data.newContent,
            cacheKey: newBytes <= 256 * 1024 ? `${data.id}:new` : undefined,
          };
    const entry: PreparedFile & { bytes: number } = {
      oldFile,
      newFile,
      bytes:
        2 * ((data.oldContent?.length ?? 0) + (data.newContent?.length ?? 0)),
    };
    const count =
      boundedLineCount(data.oldContent) + boundedLineCount(data.newContent);
    if (count > confirmedLineLimit) {
      entry.diffNotice =
        "Diff exceeds the 50,000-line maximum. Use Old File or New File to browse it.";
    } else if (count > normalLineLimit && !allowLargeDiff) {
      entry.diffNotice =
        "Diff exceeds 10,000 combined lines. Loading it may be slow. You can also browse Old File or New File.";
      entry.canLoadDiff = true;
    } else if (oldFile || newFile) {
      const options = allowLargeDiff ? largePatchOptions : undefined;
      try {
        const patch = this.patches.get(data.path);
        if (
          ignoreWhitespace &&
          oldFile &&
          newFile &&
          data.oldContent !== data.newContent
        ) {
          entry.diff = diffIgnoringWhitespace(
            oldFile,
            newFile,
            lines(data.oldContent),
            lines(data.newContent),
            options,
          );
          if (entry.diff.hunks.length === 0) {
            entry.diffNotice = "No changes remain with Ignore Whitespace on.";
          }
        } else if (
          patch &&
          patchMatchesContents(patch, data.oldContent, data.newContent)
        ) {
          if (!patch.isPartial) entry.diff = patch;
          else if (
            (patch.type === "change" || patch.type === "rename-changed") &&
            oldFile &&
            newFile
          ) {
            entry.diff = hydratePartialDiff("clone", patch, {
              oldFile,
              newFile,
            });
          } else if (patch.type === "rename-pure" && newFile) {
            entry.diff = hydratePartialDiff("clone", patch, {
              oldFile: null,
              newFile,
            });
          }
          if (entry.diff) this.patchHits++;
        }
        entry.diff ??= parseDiffFromFile(oldFile, newFile, options, true);
        const size = oldBytes + newBytes;
        // Bound cached AST amplification for unusually large files without disabling their views.
        entry.diff.cacheKey =
          size <= 256 * 1024 ? `${this.identity}:${key}:diff` : undefined;
      } catch (error) {
        if (!allowLargeDiff) throw error;
        entry.diffNotice =
          "Could not compute this large diff. Use Old File or New File to browse it.";
      }
    }
    this.entries.set(key, entry);
    this.bytes += entry.bytes;
    while (this.bytes > 256 * 1024 * 1024 && this.entries.size > 1) {
      const oldest = this.entries.entries().next().value;
      if (!oldest) break;
      this.entries.delete(oldest[0]);
      this.bytes -= oldest[1].bytes;
    }
    if (this.warming && entry.diff?.cacheKey && this.primed < 128) {
      this.primed++;
      this.queue.push(entry.diff);
      setTimeout(() => {
        void this.pump();
      }, 0);
    }
    return entry;
  }

  private async pump(): Promise<void> {
    if (this.pumping) return;
    this.pumping = true;
    const epoch = this.epoch;
    try {
      // At most one speculative job: leave another worker available for navigation.
      while (
        this.queue.length &&
        epoch === this.epoch &&
        this.pool.isWorkingPool()
      ) {
        const diff = this.queue.shift();
        if (!diff) break;
        try {
          await this.pool.primeDiffHighlightCache(diff);
        } catch {
          /* Foreground rendering retains the library's fallback/error handling. */
        }
        await new Promise((resolve) => setTimeout(resolve, 0));
      }
    } finally {
      this.pumping = false;
      if (epoch !== this.epoch && this.queue.length) void this.pump();
    }
  }

  diagnostics(): Record<string, number> {
    return {
      generation: this.generation,
      preparedFiles: this.entries.size,
      diffPreparations: this.preparations,
      patchHits: this.patchHits,
      warmQueued: this.queue.length,
    };
  }
}
