// The tokenizer structure is adapted from marked-footnote 1.4.0 (MIT), with
// local GitHub-compatible label normalization and output hardening.

import type {
  MarkedExtension,
  RendererThis,
  Token,
  TokenizerAndRendererExtension,
  TokenizerThis,
  Tokens,
  TokensList,
} from "marked";

interface FootnoteReference extends Tokens.Generic {
  type: "footnoteRef";
  raw: string;
  index: number;
  id: string;
  label: string;
}

interface FootnoteDefinition extends Tokens.Generic {
  type: "footnote";
  raw: string;
  label: string;
  refs: FootnoteReference[];
  content: Token[];
}

interface FootnotesToken extends Tokens.Generic {
  type: "footnotes";
  raw: string;
  rawItems: FootnoteDefinition[];
  items: FootnoteDefinition[];
}

interface FootnoteState {
  hasFootnotes: boolean;
  tokens: Token[] | TokensList;
}

export function githubFootnotes(): MarkedExtension {
  const state: FootnoteState = { hasFootnotes: false, tokens: [] };
  return {
    extensions: [
      definitionExtension(state),
      referenceExtension(),
      listExtension(),
    ],
    walkTokens(token) {
      if (token.type === "footnotes") {
        const footnotes = token as FootnotesToken;
        if (state.tokens.indexOf(token) === 0 && footnotes.items.length) {
          state.tokens[0] = { type: "space", raw: "" };
          state.tokens.push(token);
        }
      }
      if (state.hasFootnotes) state.hasFootnotes = false;
    },
  };
}

function definitionExtension(
  state: FootnoteState,
): TokenizerAndRendererExtension {
  const footnotes: FootnotesToken = {
    type: "footnotes",
    raw: "Footnotes",
    rawItems: [],
    items: [],
  };

  return {
    name: "footnote",
    level: "block",
    childTokens: ["content"],
    tokenizer(
      this: TokenizerThis,
      source: string,
    ): FootnoteDefinition | undefined {
      if (!state.hasFootnotes) {
        this.lexer.tokens.push(footnotes);
        state.tokens = this.lexer.tokens;
        state.hasFootnotes = true;
        footnotes.rawItems = [];
        footnotes.items = [];
      }

      const match =
        /^\[\^([^\]\n]+)\]:(?:[ \t]+|[\n]*?|$)([^\n]*?(?:\n|$)(?:\n*?[ ]{4,}[^\n]*)*)/.exec(
          source,
        );
      if (!match) return undefined;

      const [raw, originalLabel, text = ""] = match;
      let content = text
        .split("\n")
        .reduce(
          (result, line) =>
            `${result}\n${line.replace(/^(?:[ ]{4}|[\t])/, "")}`,
          "",
        );
      const lastLine = content.trimEnd().split("\n").pop();
      if (
        lastLine &&
        /^[ \t]*?[>\-*][ ]|[`]{3,}$|^[ \t]*?[|].+[|]$/.test(lastLine)
      ) {
        content += "\n\n";
      }

      const token: FootnoteDefinition = {
        type: "footnote",
        raw,
        label: normalizeLabel(originalLabel),
        refs: [],
        content: this.lexer.blockTokens(content),
      };
      footnotes.rawItems.push(token);
      return token;
    },
    renderer() {
      return "";
    },
  };
}

function referenceExtension(): TokenizerAndRendererExtension {
  let order = 0;
  return {
    name: "footnoteRef",
    level: "inline",
    tokenizer(
      this: TokenizerThis,
      source: string,
    ): FootnoteReference | undefined {
      const match = /^\[\^([^\]\n]+)\]/.exec(source);
      if (!match) return undefined;

      const [raw, originalLabel] = match;
      const label = normalizeLabel(originalLabel);
      const footnotes = this.lexer.tokens[0] as FootnotesToken;
      const definition = footnotes.rawItems.find(
        (item) => item.label === label,
      );
      if (!definition) return undefined;

      const existing = footnotes.items.find((item) => item.label === label);
      const reference: FootnoteReference = {
        type: "footnoteRef",
        raw,
        index: definition.refs.length,
        id: "",
        label,
      };
      if (existing) {
        reference.id = existing.refs[0].id;
        existing.refs.push(reference);
      } else {
        order += 1;
        reference.id = String(order);
        definition.refs.push(reference);
        footnotes.items.push(definition);
      }
      return reference;
    },
    renderer(token: Tokens.Generic) {
      const { index, id, label } = token as FootnoteReference;
      order = 0;
      const encodedLabel = encodeURIComponent(label);
      const suffix = index > 0 ? `-${index + 1}` : "";
      return `<sup><a id="footnote-ref-${encodedLabel}${suffix}" href="#footnote-${encodedLabel}" data-footnote-ref aria-describedby="footnote-label">${id}</a></sup>`;
    },
  };
}

function listExtension(): TokenizerAndRendererExtension {
  return {
    name: "footnotes",
    renderer(this: RendererThis, token: Tokens.Generic) {
      const { raw, items } = token as FootnotesToken;
      if (!items.length) return "";

      const list = items
        .map(({ label, content, refs }) => {
          const encodedLabel = encodeURIComponent(label);
          const parsed = this.parser.parse(content).trimEnd();
          const endsWithParagraph = parsed.endsWith("</p>");
          let item = `<li id="footnote-${encodedLabel}">\n`;
          item += endsWithParagraph ? parsed.replace(/<\/p>$/, "") : parsed;
          refs.forEach((_, index) => {
            const number = index + 1;
            const suffix = index ? `-${number}` : "";
            const marker = index ? `↩<sup>${number}</sup>` : "↩";
            item += ` <a href="#footnote-ref-${encodedLabel}${suffix}" data-footnote-backref aria-label="Back to reference ${escapeAttribute(label)}">${marker}</a>`;
          });
          item += endsWithParagraph ? "</p>\n" : "\n";
          return `${item}</li>\n`;
        })
        .join("");

      return `<section class="footnotes" data-footnotes>\n<h2 id="footnote-label" class="sr-only">${escapeText(raw.trimEnd())}</h2>\n<ol>\n${list}</ol>\n</section>\n`;
    },
  };
}

function normalizeLabel(label: string): string {
  return label.trim().replace(/\s+/g, " ").toLowerCase();
}

function escapeText(value: string): string {
  return value
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;");
}

function escapeAttribute(value: string): string {
  return escapeText(value).replaceAll('"', "&quot;");
}
