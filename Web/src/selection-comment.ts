// Report only completed selections to the native document view. The button and
// composer live outside WebKit, so neither changes the range or covers its text.
export function installSelectionComments(
  content: HTMLElement,
  raw: HTMLTextAreaElement,
) {
  let context: number | null = null;
  let dragging = false;
  let armed = false;
  let reported = false;
  let frame = 0;

  function clear() {
    armed = false;
    if (reported) {
      window.webkit?.messageHandlers?.selectionComment?.postMessage({
        context,
      });
      reported = false;
    }
  }

  function report() {
    if (context === null || dragging || !armed) return;
    let quote: string;
    let middle: number;
    let right: number;
    if (!raw.closest("main")?.hidden) {
      const end = raw.selectionEnd;
      quote = raw.value.slice(raw.selectionStart, end);
      if (!quote.trim()) return clear();
      const rect = raw.getBoundingClientRect();
      const style = getComputedStyle(raw);
      // Saved source uses wrap="off": each newline starts one visual row.
      const row = raw.value.slice(0, end - 1).split("\n").length - 1;
      middle =
        rect.top +
        raw.clientTop +
        Number.parseFloat(style.paddingTop) +
        (row + 0.5) * Number.parseFloat(style.lineHeight) -
        raw.scrollTop;
      if (middle < rect.top || middle > rect.bottom) middle = -1;
      right = rect.right;
    } else {
      const selection = window.getSelection();
      if (!selection?.rangeCount || selection.isCollapsed) return clear();
      const range = selection.getRangeAt(0);
      if (!content.contains(range.commonAncestorContainer)) return clear();
      quote = selection.toString();
      if (!quote.trim()) return clear();
      const rects = range.getClientRects();
      const rect = rects[rects.length - 1];
      if (!rect) return clear();
      middle = rect.top + rect.height / 2;
      right = Math.max(content.getBoundingClientRect().right, rect.right);
    }
    const width = document.documentElement.clientWidth;
    const height = window.innerHeight;
    const margin =
      width > 640 && width - right >= 22 && middle >= 0 && middle <= height;
    window.webkit?.messageHandlers?.selectionComment?.postMessage({
      context,
      quote,
      ...(margin
        ? {
            x: right + Math.min(6, width - right - 22),
            bottom: Math.max(0, height - middle - 11),
          }
        : {}),
    });
    reported = true;
  }

  function schedule() {
    if (!armed || dragging || frame) return;
    frame = requestAnimationFrame(() => {
      frame = 0;
      report();
    });
  }
  document.addEventListener("pointerdown", (event) => {
    clear();
    dragging =
      context !== null &&
      event.button === 0 &&
      (event.target === raw ||
        (event.target instanceof Node && content.contains(event.target)));
  });
  document.addEventListener("pointerup", () => {
    if (!dragging) return;
    dragging = false;
    armed = true;
    report();
  });
  document.addEventListener("pointercancel", () => {
    dragging = false;
    clear();
  });
  document.addEventListener("keyup", (event) => {
    if (context === null || dragging) return;
    if (event.key === "Escape") return clear();
    if (!event.shiftKey && !(event.metaKey && event.key.toLowerCase() === "a"))
      return;
    armed = true;
    report();
  });
  document.addEventListener("selectionchange", report);
  document.addEventListener("scroll", schedule, true);
  window.addEventListener("resize", schedule);
  return (next: number | null) => {
    context = next;
    dragging = false;
    armed = false;
    reported = false;
  };
}
