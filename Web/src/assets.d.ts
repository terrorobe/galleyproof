declare module "*.css";
declare const __REVIEW_WORKER_SOURCE__: string;

interface Window {
  renderDocument(payload: {
    markdown: string;
    sourcePath: string;
    localAssetVersion: number;
    repository?: import("./renderer.js").GitHubRepositoryContext;
  }): void;
  renderSource(payload: {
    source: string;
    sourcePath: string;
    editable: boolean;
    focus: boolean;
    editorGeneration: number;
  }): void;
  currentEditorSource(): {
    source: string;
    generation: number;
    revision: number;
  };
  captureEditorSource(): {
    source: string;
    generation: number;
    revision: number;
  };
  setEditorEditable(editable: boolean): void;
  retireEditor(): void;
  setSelectionCommentContext(context: number | null): void;
  renderDiff(payload: {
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
  }): void;
  applyGitHubReferenceMetadata(
    renderID: string,
    metadata: import("./renderer.js").GitHubReferenceMetadata[],
  ): void;
  reloadLocalAssets(localAssetVersion: number): void;
  showReadError(message: string): void;
  webkit?: {
    messageHandlers?: {
      reviewEvent?: {
        postMessage(payload: Record<string, unknown>): void;
      };
      selectionComment?: {
        postMessage(payload: {
          context: number | null;
          quote?: string;
          x?: number;
          bottom?: number;
        }): void;
      };
      openLink?: {
        postMessage(href: string): void;
      };
      resolveGitHubReferences?: {
        postMessage(payload: {
          renderID: string;
          references: import("./renderer.js").GitHubReference[];
        }): void;
      };
      observeLocalAssets?: {
        postMessage(urls: string[]): void;
      };
      editorChanged?: {
        postMessage(snapshot: {
          source: string;
          generation: number;
          revision: number;
        }): void;
      };
    };
  };
}
