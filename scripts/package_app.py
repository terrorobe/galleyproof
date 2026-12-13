#!/usr/bin/env python3
"""Assemble and verify an app bundle; never install or launch a viewer."""
from __future__ import annotations

import argparse
from pathlib import Path
import plistlib
import shutil
import subprocess


LICENSES = {
    "review-licenses.txt": "Sources/GalleyProof/Resources/Web/review-licenses.txt",
    "marked-MIT.txt": "Web/node_modules/marked/LICENSE",
    "marked-footnote-MIT.txt": "Resources/Licenses/marked-footnote-MIT.txt",
    "primer-octicons-MIT.txt": "Resources/Licenses/primer-octicons-MIT.txt",
    "github-markdown-css-MIT.txt": "Web/node_modules/github-markdown-css/license",
    "github-slugger-ISC.txt": "Web/node_modules/github-slugger/LICENSE",
    "highlight.js-BSD-3-Clause.txt": "Web/node_modules/highlight.js/LICENSE",
    "DOMPurify-Apache-2.0.txt": "Web/node_modules/dompurify/LICENSE",
    "DOMPurify-MPL-2.0.txt": "Web/node_modules/dompurify/LICENSE-MPL",
}


def package_app(root: Path, bin_dir: Path, destination: Path) -> Path:
    if destination.exists() or destination.is_symlink():
        raise ValueError(f"Refusing to overwrite an existing bundle: {destination}")
    resource_bundle = bin_dir / "GalleyProof_GalleyProof.bundle"
    if not resource_bundle.is_dir():
        raise FileNotFoundError(f"Missing SwiftPM resource bundle: {resource_bundle}")
    info = plistlib.loads((root / "Resources/Info.plist").read_bytes())
    executable = info["CFBundleExecutable"]
    # The checked-in icon is required, independent of rasterizer availability.
    icon = (root / "Resources/AppIcon.icns").read_bytes()

    contents = destination / "Contents"
    resources = contents / "Resources"
    (contents / "MacOS").mkdir(parents=True)
    resources.mkdir()
    shutil.copyfile(bin_dir / "GalleyProof", contents / "MacOS" / executable)
    (contents / "MacOS" / executable).chmod(0o755)
    with (contents / "Info.plist").open("wb") as stream:
        plistlib.dump(info, stream)
    shutil.copyfile(root / "LICENSE", resources / "Galley-Proof-LICENSE")
    shutil.copyfile(root / "THIRD_PARTY_NOTICES.md", resources / "THIRD_PARTY_NOTICES.md")
    shutil.copytree(resource_bundle, resources / resource_bundle.name, symlinks=True)
    licenses = resources / "ThirdPartyLicenses"
    licenses.mkdir()
    for name, source in LICENSES.items():
        shutil.copyfile(root / source, licenses / name)

    (resources / "AppIcon.icns").write_bytes(icon)

    subprocess.run(["codesign", "--force", "--deep", "--sign", "-", str(destination)], check=True)
    subprocess.run([str(contents / "MacOS" / executable), "--verify-resources"], check=True)
    return destination


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bin_dir", type=Path)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    package_app(Path(__file__).resolve().parent.parent, args.bin_dir, args.destination)


if __name__ == "__main__":
    main()
