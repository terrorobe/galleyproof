import markdownCSS from "github-markdown-css/github-markdown.css" with {
  type: "text",
};
import { createRenderer } from "./renderer.js";

/** A snapshot has no live document directory, navigation target, or editable form controls. */
const renderer = createRenderer(window, [
  (fragment) => {
    for (const link of fragment.querySelectorAll("[href]"))
      link.removeAttribute("href");
    for (const image of fragment.querySelectorAll("img"))
      image.replaceWith(image.alt || "[Image]");
    for (const media of fragment.querySelectorAll(
      "audio, video, source, track",
    ))
      media.remove();
    for (const control of fragment.querySelectorAll(
      "button, input, select, textarea",
    ))
      control.setAttribute("disabled", "");
    for (const editable of fragment.querySelectorAll("[contenteditable]"))
      editable.removeAttribute("contenteditable");
  },
]);

export class ReviewMarkdownPreview {
  readonly host = document.createElement("main");
  private readonly content = document.createElement("article");

  constructor() {
    this.host.id = "review-markdown";
    this.host.setAttribute("aria-label", "Rendered Markdown");
    this.host.hidden = true;
    // Snapshot IDs, classes and labels must not address elements in the review UI.
    const shadow = this.host.attachShadow({ mode: "open" });
    const style = document.createElement("style");
    style.textContent = markdownCSS;
    this.content.className = "markdown-body";
    shadow.append(style, this.content);
  }

  show(markdown: string) {
    this.content.replaceChildren(renderer.render(markdown));
    this.host.hidden = false;
    this.host.scrollTop = 0;
  }

  hide() {
    if (this.host.hidden) return;
    this.host.hidden = true;
    this.content.replaceChildren();
  }
}
