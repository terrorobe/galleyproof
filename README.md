# Galley Proof

Review code and prose before they ship. Galley Proof is a native macOS sidecar for coding agents. It puts the Git diff, the pull request draft, and your notes in one window. The [Pi extension](PiExtension/galley.ts) lives here alongside the app and ships with it.

Say an agent changes a departure board and drafts the release notes. You spot a case the code misses. Select the line, write a question, and check the description before sending anything back.

![A local Git diff with a line note about past departures](docs/images/review.png)

You can move through commits, switch between the index and working tree, or compare a specific pair of revisions. The viewer reads Git without modifying it. Your note text stays private until you choose **Send**. If the agent finishes another pass while you're editing, the new checkpoint waits.

![The corresponding Markdown draft with a timetable, note and checklist](docs/images/draft.png)

## Build and install

Galley Proof ships as source. The app targets macOS 14 or later. To build it, you need:

- Xcode 26 or later with Swift 6.2 or later. Xcode 26.0 requires macOS 15.6 or later. Check [Apple’s system requirements](https://developer.apple.com/support/xcode/) for your Xcode version.
- Node.js with npm. The [locked web dependencies](Web/package-lock.json) require `^22.22.2 || ^24.15.0 || >=26.0.0`. CI uses Node.js 24.
- Git and Python 3.10 or later.

[Pi](https://github.com/earendil-works/pi) is the reference coding agent. Install Pi first for the integrated workflow. The authenticated [GitHub CLI](https://cli.github.com/) enables GitHub metadata and posting status.

```sh
git clone https://github.com/terrorobe/galleyproof.git
cd galleyproof
make install
```

This builds and locally signs `~/Applications/Galley Proof.app`, installs `~/.local/bin/galley` and installs the Pi extension in `~/.pi/agent/extensions/galley/`. Put `~/.local/bin` on your `PATH`. Start Pi or use `/reload` in an existing session.

## Try it

In Pi, in a checkout with local changes:

> Show me the uncommitted changes in Galley Proof and attach the PR draft. Don't post anything.

Pi's `review_workspace` tool presents the review when the turn settles. Leave comments on changed lines, or select text in a draft and add a note. Inspect the recipient and the feedback list before sending. The agent gets your feedback in the originating conversation. It can then update the same workspace.

You can also open a checkout or Markdown files directly:

```sh
galley .
galley README.md docs/guide.md
galley --list
```

## Connect another agent

The [agent API](docs/review-control-protocol.md) uses newline-delimited JSON over a local Unix socket. It covers session identity, workspace ownership, staged updates, feedback delivery and acknowledgments. With the app running, try the [Python example](examples/probe.py) without claiming a workspace:

```sh
python3 examples/probe.py README.md
```

## What leaves your Mac?

- Rendering and local diffs work offline. The app stores review state, private notes and document history locally. Saving a Markdown edit writes the original file.
- Remote images are loaded directly. GitHub lookups and status checks use `gh` and its configured accounts. The app does not post drafts, comments or reviews to GitHub.
- Before you send a note, the agent can see change metadata such as the file path, note ID and revision hash. It cannot read unsent note text or unsaved editor contents through the API. The agent may already have access to files on disk.
- Submitted feedback enters the connected agent's conversation. Both workspace metadata and submitted feedback can reach its model provider.

## More

[User guide and shortcuts](docs/guide.md) · [Pi integration](docs/pi-session-integration.md) · [How reviews work](docs/code-review-design.md) · [Development](CONTRIBUTING.md) · [Security](SECURITY.md)

[MIT](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
