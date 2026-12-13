from pathlib import Path
import os
import plistlib
import struct
import subprocess
import tempfile
import unittest
from unittest.mock import call, patch

import package_app


class PackagingTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        environment = patch.dict(os.environ, HOME=str(self.root))
        environment.start()
        self.addCleanup(environment.stop)
        self.source = self.root / "source"
        self.binaries = self.root / "bin"
        self.info = {"CFBundleExecutable": "GalleyProof", "CFBundleIdentifier": "io.github.terrorobe.GalleyProof",
                     "CFBundleName": "Galley Proof", "CFBundleDisplayName": "Galley Proof",
                     "CFBundleIconFile": "AppIcon",
                     "CFBundleDocumentTypes": [{"CFBundleTypeName": "Markdown"}]}
        (self.source / "Resources").mkdir(parents=True)
        (self.source / "Resources/Info.plist").write_bytes(plistlib.dumps(self.info))
        self.icon = b"checked-in icon"
        (self.source / "Resources/AppIcon.icns").write_bytes(self.icon)
        for relative in ["LICENSE", "THIRD_PARTY_NOTICES.md", *package_app.LICENSES.values()]:
            path = self.source / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(relative)
        self.bundle = self.binaries / "GalleyProof_GalleyProof.bundle"
        self.bundle.mkdir(parents=True)
        (self.bundle / "resource").write_text("offline assets")
        (self.bundle / "resource-link").symlink_to("resource")
        (self.binaries / "GalleyProof").write_text("executable")
        self.destination = self.root / "Applications/Galley Proof.app"

    def package(self):
        return package_app.package_app(self.source, self.binaries, self.destination)

    def test_committed_icon_contains_standard_and_retina_resolutions(self):
        source = Path(__file__).resolve().parent.parent / "Resources/AppIcon.icns"
        output = self.root / "AppIcon.iconset"
        subprocess.run(["/usr/bin/iconutil", "-c", "iconset", str(source), "-o", str(output)],
                       check=True, capture_output=True)
        for size in (16, 32, 128, 256, 512):
            for scale in (1, 2):
                suffix = "@2x" if scale == 2 else ""
                png = (output / f"icon_{size}x{size}{suffix}.png").read_bytes()
                self.assertEqual(png[:8], b"\x89PNG\r\n\x1a\n")
                self.assertEqual(struct.unpack(">II", png[16:24]), (size * scale, size * scale))

    def test_packaging_preserves_identity_handlers_resources_icon_and_licenses(self):
        with patch("package_app.subprocess.run") as run, patch.dict(os.environ, PATH=""):
            app = self.package()
        self.assertEqual(app, self.destination)
        contents = app / "Contents"
        self.assertEqual(plistlib.loads((contents / "Info.plist").read_bytes()), self.info)
        executable = contents / "MacOS/GalleyProof"
        self.assertEqual(executable.read_text(), "executable")
        self.assertEqual(executable.stat().st_mode & 0o777, 0o755)
        resources = contents / "Resources"
        self.assertEqual((resources / "AppIcon.icns").read_bytes(), self.icon)
        self.assertEqual((resources / "GalleyProof_GalleyProof.bundle/resource").read_text(), "offline assets")
        self.assertEqual(os.readlink(resources / "GalleyProof_GalleyProof.bundle/resource-link"), "resource")
        self.assertEqual((resources / "Galley-Proof-LICENSE").read_text(), "LICENSE")
        self.assertEqual((resources / "THIRD_PARTY_NOTICES.md").read_text(), "THIRD_PARTY_NOTICES.md")
        self.assertEqual({path.name for path in (resources / "ThirdPartyLicenses").iterdir()},
                         set(package_app.LICENSES))
        for name, source in package_app.LICENSES.items():
            self.assertEqual((resources / "ThirdPartyLicenses" / name).read_text(), source)
        self.assertEqual(run.call_args_list, [
            call(["codesign", "--force", "--deep", "--sign", "-", str(app)], check=True),
            call([str(executable), "--verify-resources"], check=True),
        ])
        with self.assertRaises(ValueError):
            self.package()

    def test_missing_icon_or_resource_bundle_fails_before_assembly_or_verification(self):
        icon = self.source / "Resources/AppIcon.icns"
        icon.unlink()
        with patch("package_app.subprocess.run") as run, self.assertRaises(FileNotFoundError):
            self.package()
        run.assert_not_called()
        self.assertFalse(self.destination.exists())
        icon.write_bytes(self.icon)
        self.bundle.rename(self.root / "missing-bundle")
        with patch("package_app.subprocess.run") as run, self.assertRaises(FileNotFoundError):
            self.package()
        run.assert_not_called()
        self.assertFalse(self.destination.exists())

    def test_existing_or_dangling_symlink_destination_is_not_overwritten(self):
        self.destination.parent.mkdir()
        for target in (self.bundle, self.root / "missing"):
            with self.subTest(target=target):
                self.destination.symlink_to(target, target_is_directory=True)
                with self.assertRaises(ValueError):
                    self.package()
                self.assertTrue(self.destination.is_symlink())
                self.destination.unlink()

    def test_signing_or_resource_verification_failure_is_not_ignored(self):
        for index in (0, 1):
            with self.subTest(index=index):
                self.destination = self.root / f"failure-{index}.app"
                results = [None] * index + [subprocess.CalledProcessError(1, "verification")]
                with patch("package_app.subprocess.run", side_effect=results), self.assertRaises(
                        subprocess.CalledProcessError):
                    self.package()


if __name__ == "__main__":
    unittest.main()
