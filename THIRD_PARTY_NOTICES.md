# Third-party notices

The bundled web renderer includes these packages and assets:

| Package | Version | License |
| --- | ---: | --- |
| [marked](https://github.com/markedjs/marked) | 18.0.11 | MIT |
| Footnote tokenizer adapted from [marked-footnote](https://github.com/bent10/marked-extensions/tree/main/packages/footnote) | 1.4.0 | MIT |
| [github-markdown-css](https://github.com/sindresorhus/github-markdown-css) | 5.9.0 | MIT |
| [github-slugger](https://github.com/Flet/github-slugger) | 2.0.0 | ISC |
| [highlight.js](https://github.com/highlightjs/highlight.js) | 11.12.0 | BSD-3-Clause |
| [DOMPurify](https://github.com/cure53/DOMPurify) | 3.4.14 | Apache-2.0 OR MPL-2.0 |
| [Primer Octicons](https://github.com/primer/octicons) | `9175c58` | MIT |
| [Pierre Diffs](https://diffs.com/) | 1.5.2 | Apache-2.0 |
| [Pierre Trees](https://trees.software/) | 1.0.0-beta.6 | Apache-2.0 |

The application bundle contains each package's license text under `Contents/Resources/ThirdPartyLicenses`.
`review-licenses.txt` includes Pierre Diffs, Pierre Trees, and the dependencies bundled into the offline review renderer,
including Shiki. The build extracts the MIT notice for `lru_map` from its distributed README. Resolved versions are recorded in `Web/package-lock.json`.
