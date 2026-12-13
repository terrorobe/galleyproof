import {
  FileTree,
  type GitStatus,
  type GitStatusEntry,
  prepareFileTreeInput,
} from "@pierre/trees";

export interface ReviewTreeFile {
  path: string;
  status: string;
  oldPath?: string;
}

export interface ReviewTreePayload {
  generation: number;
  files: ReviewTreeFile[];
  selectedPath?: string;
  loading: boolean;
  revealSelection?: boolean;
  /** Notes per path. */
  noteCounts?: Record<string, number>;
}

const noteColor = "#b25000";

function noteTitle(count: number): string {
  return `${count} ${count === 1 ? "note" : "notes"}`;
}

const gitStatuses: Record<string, GitStatus | undefined> = {
  A: "added",
  D: "deleted",
  M: "modified",
  R: "renamed",
  C: "added",
  T: "modified",
  "?": "untracked",
};

function directories(files: readonly ReviewTreeFile[]): Set<string> {
  const paths = new Set<string>();
  for (const file of files) {
    for (
      let index = file.path.indexOf("/");
      index >= 0;
      index = file.path.indexOf("/", index + 1)
    ) {
      paths.add(file.path.slice(0, index + 1));
    }
  }
  return paths;
}

/** A path-based adapter; Git and source contents stay outside the tree model. */
export class ReviewTree {
  private readonly tree: FileTree;
  private current?: ReviewTreePayload;
  private updating = false;
  private readonly expansion = new Map<string, boolean>();
  private files = new Map<string, ReviewTreeFile>();
  private directoryCollisions = new Set<string>();
  private readonly replacementButtons = new Map<string, HTMLButtonElement>();
  private noteCounts = new Map<string, number>();

  constructor(
    private readonly panel: HTMLElement,
    private readonly mount: HTMLElement,
    private readonly filter: HTMLInputElement,
    private readonly empty: HTMLElement,
    private readonly replacements: HTMLElement,
    private readonly onSelect: (path: string, generation: number) => void,
  ) {
    this.tree = new FileTree({
      id: "review-files",
      paths: [],
      // resetPaths adds explicit expanded paths to this baseline; it does not close others.
      initialExpansion: "closed",
      flattenEmptyDirectories: true,
      density: "compact",
      icons: "standard",
      // The persistent filter field uses the model's search, without the popup search UI.
      fileTreeSearchMode: "hide-non-matches",
      dragAndDrop: false,
      renaming: false,
      onSearchChange: (value) => {
        if (this.updating || !this.current) return;
        // Choosing a result closes Pierre's search; keep the external field in sync.
        if (value === null) this.filter.value = "";
        this.updateEmptyState();
      },
      onSelectionChange: (paths) => {
        if (this.updating || !this.current || this.current.loading) return;
        const focused = this.tree.getFocusedPath();
        const path =
          focused && paths.includes(focused) && this.files.has(focused)
            ? focused
            : paths.findLast((candidate) => this.files.has(candidate));
        if (path && path !== this.current.selectedPath)
          onSelect(path, this.current.generation);
      },
      renderRowDecoration: ({ item }) => {
        // Conflict is not one of Pierre's built-in Git statuses.
        const conflict = this.files.get(item.path)?.status === "U";
        const notes = this.noteCounts.get(item.path) ?? 0;
        if (!conflict && !notes) return null;
        const parts = [
          ...(conflict ? [{ text: notes ? "U " : "U" }] : []),
          ...(notes ? [{ text: `◆${notes}`, color: noteColor }] : []),
        ];
        return {
          text: parts.map((part) => part.text).join(""),
          parts,
          title: [
            conflict ? "Unmerged index entry" : "",
            notes ? noteTitle(notes) : "",
          ]
            .filter(Boolean)
            .join(" · "),
        };
      },
    });
    this.tree.render({ containerWrapper: mount });
    filter.addEventListener("input", () => {
      this.tree.setSearch(filter.value || null);
      this.updateEmptyState();
    });
    filter.addEventListener("keydown", (event) => {
      if (event.key === "Escape") {
        filter.value = "";
        this.tree.setSearch(null);
        this.updateEmptyState();
      }
    });
    // The pinned row attribute supplies path descriptions for virtualized rows; navigation
    // and folds continue to use the public model API, without rebuilding the tree.
    const shadow = this.tree.getFileTreeContainer()?.shadowRoot;
    if (shadow)
      new MutationObserver(() => this.describeRows()).observe(shadow, {
        childList: true,
        subtree: true,
        attributes: true,
        attributeFilter: ["data-item-path"],
      });
    // Keep full paths available on hover as well as to assistive technology.
    mount.addEventListener("pointerover", (event) => {
      const row = event
        .composedPath()
        .find(
          (target): target is HTMLElement =>
            target instanceof HTMLElement &&
            target.hasAttribute("data-item-path"),
        );
      if (row) {
        const path = row.getAttribute("data-item-path") ?? "";
        const oldPath = this.files.get(path)?.oldPath;
        row.title = oldPath ? `${oldPath} → ${path}` : path;
      }
    });
  }

  render(payload: ReviewTreePayload): void {
    const previous = this.current;
    const pathsChanged =
      previous?.files.length !== payload.files.length ||
      payload.files.some(
        (file, index) => file.path !== previous?.files[index]?.path,
      );
    const statusesChanged =
      pathsChanged ||
      payload.files.some(
        (file, index) => file.status !== previous?.files[index]?.status,
      );
    const selectionChanged = previous?.selectedPath !== payload.selectedPath;
    const notes = new Map(Object.entries(payload.noteCounts ?? {}));
    const notesChanged =
      notes.size !== this.noteCounts.size ||
      [...notes].some(([path, count]) => this.noteCounts.get(path) !== count);
    this.noteCounts = notes;
    this.files = new Map(payload.files.map((file) => [file.path, file]));
    this.updating = true;
    try {
      if (pathsChanged) {
        // Closing the model's search restores the user's pre-filter expansion state.
        this.tree.setSearch(null);
        for (const path of directories(previous?.files ?? [])) {
          const item = this.tree.getItem(path);
          if (item && "isExpanded" in item)
            this.expansion.set(path, item.isExpanded());
        }
        const directoryPaths = directories(payload.files);
        const expanded = [...directoryPaths].filter(
          (path) => this.expansion.get(path) ?? true,
        );
        // A Git diff can contain both deleted file `x` and added file `x/y`.
        // Pierre models one filesystem tree, so keep the colliding file entry
        // separately selectable instead of inventing paths or hiding a change.
        this.directoryCollisions = new Set(
          payload.files
            .filter((file) => directoryPaths.has(`${file.path}/`))
            .map((file) => file.path),
        );
        this.tree.resetPaths({
          preparedInput: prepareFileTreeInput(
            payload.files
              .filter((file) => !this.directoryCollisions.has(file.path))
              .map((file) => file.path),
            { flattenEmptyDirectories: true },
          ),
          initialExpandedPaths: expanded,
        });
      }
      this.current = payload;
      if (statusesChanged) {
        const statuses: GitStatusEntry[] = payload.files.flatMap(
          ({ path, status }) => {
            const value = gitStatuses[status];
            return value && !this.directoryCollisions.has(path)
              ? [{ path, status: value }]
              : [];
          },
        );
        this.tree.setGitStatus(statuses);
      }
      // Refresh decorations through the public renderer without resetting paths/folds/search.
      if (notesChanged) this.tree.setIcons("standard");
      if (pathsChanged) this.tree.setSearch(this.filter.value || null);
      if (selectionChanged || pathsChanged || payload.revealSelection) {
        for (const path of this.tree.getSelectedPaths())
          this.tree.getItem(path)?.deselect();
        if (payload.selectedPath && this.files.has(payload.selectedPath)) {
          // Explicit navigation reveals its target; refreshing the same file leaves folds alone.
          if (
            payload.revealSelection &&
            this.filter.value &&
            !this.tree.getSearchMatchingPaths().includes(payload.selectedPath)
          ) {
            this.filter.value = "";
            this.tree.setSearch(null);
          }
          if (!this.directoryCollisions.has(payload.selectedPath)) {
            if (payload.revealSelection) {
              for (const directory of directories([
                { path: payload.selectedPath, status: "=" },
              ])) {
                const item = this.tree.getItem(directory);
                if (item && "expand" in item) item.expand();
              }
            }
            this.tree.getItem(payload.selectedPath)?.select();
            if (payload.revealSelection)
              this.tree.scrollToPath(payload.selectedPath, {
                focus: false,
                offset: "nearest",
              });
          }
        }
      }
      this.panel.inert =
        payload.loading || this.panel.getAttribute("aria-hidden") === "true";
      this.panel.setAttribute("aria-busy", String(payload.loading));
      this.panel.dataset.generation = String(payload.generation);
      this.updateEmptyState();
      this.describeRows();
    } finally {
      this.updating = false;
    }
  }

  private describeRows(): void {
    const shadow = this.tree.getFileTreeContainer()?.shadowRoot;
    for (const row of shadow?.querySelectorAll<HTMLElement>(
      "[data-item-path]",
    ) ?? []) {
      const path = row.dataset.itemPath ?? "";
      const file = this.files.get(path);
      const identity = file?.oldPath ? `${file.oldPath} → ${path}` : path;
      row.setAttribute(
        "aria-description",
        file
          ? `${identity} · Git status ${file.status}${this.noteSummary(path)}`
          : identity,
      );
    }
  }

  private noteSummary(path: string): string {
    const count = this.noteCounts.get(path) ?? 0;
    return count ? ` · ${noteTitle(count)}` : "";
  }

  private updateReplacements(): number {
    for (const [path, button] of this.replacementButtons) {
      if (this.directoryCollisions.has(path)) continue;
      button.remove();
      this.replacementButtons.delete(path);
    }
    let visible = 0;
    const query = this.filter.value.trim().toLowerCase();
    for (const path of this.directoryCollisions) {
      const file = this.files.get(path);
      if (!file) continue;
      let button = this.replacementButtons.get(path);
      if (!button) {
        button = document.createElement("button");
        button.type = "button";
        button.className = "review-replacement-file";
        button.dataset.reviewFilePath = path;
        button.title = `${path} (file entry at a directory path)`;
        button.addEventListener("click", () => {
          if (!this.current || this.current.loading) return;
          this.filter.value = "";
          this.tree.setSearch(null);
          this.onSelect(path, this.current.generation);
        });
        this.replacementButtons.set(path, button);
        this.replacements.append(button);
      }
      const notes = this.noteCounts.get(path) ?? 0;
      button.textContent = `${file.status}  ${path} (file)${notes ? ` ◆${notes}` : ""}`;
      button.setAttribute(
        "aria-label",
        `${path}, file entry, Git status ${file.status}${this.noteSummary(path)}`,
      );
      button.dataset.status = file.status;
      button.setAttribute(
        "aria-pressed",
        String(path === this.current?.selectedPath),
      );
      button.hidden = !path.toLowerCase().includes(query);
      if (!button.hidden) visible++;
    }
    this.replacements.hidden = visible === 0;
    return visible;
  }

  private updateEmptyState(): void {
    const replacements = this.updateReplacements();
    const noFiles = !this.current?.files.length;
    const noMatches =
      !!this.filter.value && this.tree.getSearchMatchingPaths().length === 0;
    this.empty.hidden = !noFiles && !noMatches;
    this.empty.textContent = noFiles
      ? "No files in this comparison."
      : replacements
        ? "File entries are listed above."
        : "No matching files.";
    this.mount.style.visibility = noFiles || noMatches ? "hidden" : "visible";
  }
}

/** A retained tree: compact Files is a page, not a squeezed column or content overlay. */
export function installTreeDivider(
  layout: HTMLElement,
  divider: HTMLElement,
  onVisibilityChange: (visible: boolean) => void = () => {},
  onCompactChange: (compact: boolean) => void = () => {},
): { toggle(): void; revealCode(): void } {
  const panel = layout.querySelector("#review-tree-panel") as HTMLElement;
  const source = layout.querySelector("#review-source") as HTMLElement;
  const code = layout.querySelector("#review-code") as HTMLElement;
  code.tabIndex = 0;
  const focusCode = () => code.focus({ preventScroll: true });
  // Use the embedded reading width, not the outer window: the 240px sidebar and
  // divider leave about 755px for code at 1000px. Below that, Files is a chooser
  // page, including a 900pt window or the 800pt area beside docked Feedback.
  const compactWidth = 1000;
  let preferredWidth = 240;
  let desktopOpen = true;
  let compactOpen = false;
  let compact = layout.clientWidth < compactWidth;
  let visible: boolean | undefined;
  let reportedCompact: boolean | undefined;
  const maximumWidth = () =>
    Math.max(160, Math.min(420, layout.clientWidth - 485));
  const update = () => {
    const nextCompact = layout.clientWidth < compactWidth;
    if (nextCompact !== compact) compactOpen = false;
    compact = nextCompact;
    const open = compact ? compactOpen : desktopOpen;
    layout.classList.toggle("review-compact", compact);
    layout.classList.toggle("review-files-open", open);
    panel.inert = !open || panel.getAttribute("aria-busy") === "true";
    panel.setAttribute("aria-hidden", String(!open));
    source.inert = compact && open;
    source.setAttribute("aria-hidden", String(compact && open));
    const width = Math.round(Math.min(preferredWidth, maximumWidth()));
    layout.style.setProperty("--review-tree-width", `${width}px`);
    divider.setAttribute("aria-valuemax", String(Math.round(maximumWidth())));
    divider.setAttribute("aria-valuenow", String(width));
    divider.tabIndex = compact || !open ? -1 : 0;
    // Native Files owns desktop visibility; only the chooser needs a return action.
    close.hidden = !compact;
    close.tabIndex = compact && open ? 0 : -1;
    if (close.hidden && document.activeElement === close) focusCode();
    if (visible !== open) onVisibilityChange(open);
    visible = open;
    // Narrow reading also starts new views in Unified; native owns that display rule.
    if (reportedCompact !== compact) onCompactChange(compact);
    reportedCompact = compact;
  };
  const close = document.createElement("button");
  close.type = "button";
  close.className = "review-files-close";
  close.textContent = "Back to code";
  close.setAttribute("aria-controls", "review-source");
  close.addEventListener("click", () => {
    if (!compact) return;
    compactOpen = false;
    update();
    focusCode();
  });
  const heading = document.createElement("div");
  heading.className = "review-files-heading";
  const title = document.createElement("strong");
  title.textContent = "Files";
  heading.append(title, close);
  panel.querySelector("header")?.prepend(heading);
  const setWidth = (value: number) => {
    preferredWidth = Math.round(Math.max(160, Math.min(value, maximumWidth())));
    update();
  };
  const currentWidth = () => panel.getBoundingClientRect().width;
  new ResizeObserver(update).observe(layout);
  update();
  divider.addEventListener("pointerdown", (event) => {
    if (event.button !== 0 || compact || !desktopOpen) return;
    event.preventDefault();
    divider.focus({ preventScroll: true });
    divider.setPointerCapture(event.pointerId);
  });
  divider.addEventListener("pointermove", (event) => {
    if (divider.hasPointerCapture(event.pointerId))
      setWidth(event.clientX - layout.getBoundingClientRect().left);
  });
  const release = (event: PointerEvent) => {
    if (divider.hasPointerCapture(event.pointerId))
      divider.releasePointerCapture(event.pointerId);
  };
  divider.addEventListener("pointerup", release);
  divider.addEventListener("pointercancel", release);
  divider.addEventListener("dblclick", () => setWidth(240));
  divider.addEventListener("keydown", (event) => {
    if (
      compact ||
      !desktopOpen ||
      (event.key !== "ArrowLeft" && event.key !== "ArrowRight")
    )
      return;
    event.preventDefault();
    setWidth(currentWidth() + (event.key === "ArrowLeft" ? -16 : 16));
  });
  return {
    toggle() {
      if (compact) compactOpen = !compactOpen;
      else desktopOpen = !desktopOpen;
      update();
      if (visible) panel.querySelector<HTMLInputElement>("input")?.focus();
      else focusCode();
    },
    revealCode() {
      if (!compact) return;
      compactOpen = false;
      update();
      focusCode();
    },
  };
}
