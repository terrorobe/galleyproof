# Working on Galley Proof

Install the [build prerequisites](README.md#build-and-install) and ShellCheck. The extension checks load Pi from the global npm installation. The reference version is `@earendil-works/pi-coding-agent@1.10.0`.

```sh
make test
```

This builds both web renderers, checks the Pi extension against the installed SDK, and runs the web, native, CLI and installer tests. AppKit and WebKit tests need a logged-in macOS user session.

GitHub Actions runs `make ci`, which omits only native test methods prefixed with `testLocalDesktop`. Reserve that prefix for checks that need the window manager to preserve exact frames or AppKit to deliver modified Tab events to the first responder. Keep workspace state, layout at explicit sizes and shortcut routing covered in CI.

Use `make native-test` for the full native suite. After `make web`, you can run just the desktop checks or a specific suite through the wrapper:

```sh
./scripts/test-native.sh --filter testLocalDesktop
./scripts/test-native.sh --filter ReviewWireIntegrationTests
```

Don't run bare `swift test`. The wrapper isolates both the process home and Foundation's home directory so tests can't use your real reviews. Generated renderer assets are build outputs. Edit `Web/src/` or `Web/build.mjs` and rebuild with `make web`. Keep dependency versions and integrity hashes in the lockfile; `Web/.npmrc` leaves registry selection to the build environment.

`make install` updates your installed app and Pi integration. It requests a normal quit and refuses to replace a busy viewer. See the [user guide](docs/guide.md#install) for details.

Keep changes focused. Describe the behavior you changed, include a regression test where practical, and use synthetic repositories, drafts and screenshots in examples. For changes to the [wire protocol](docs/review-control-protocol.md), update both the native and TypeScript definitions and exercise the cross-language test.
