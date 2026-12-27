"""Offline regression tests for Python Apple Support archive layouts."""
import importlib.util
import pathlib
import plistlib
import tempfile
import unittest
from unittest.mock import patch
import zipfile

spec = importlib.util.spec_from_file_location(
    "package_python_runtime", pathlib.Path(__file__).resolve().parents[1] / "scripts/package-python-runtime.py"
)
packager = importlib.util.module_from_spec(spec)
spec.loader.exec_module(packager)


class RuntimePackagingTests(unittest.TestCase):
    def fixture(self, root, split):
        xc = root / "support/Python.xcframework"
        device = xc / "ios-arm64"
        framework = device / "Python.framework"
        framework.mkdir(parents=True)
        (framework / "Python").write_bytes(b"device runtime fixture")
        common = (xc / "lib/python3.13") if split else (device / "lib/python3.13")
        encodings = common / "encodings"
        encodings.mkdir(parents=True)
        (encodings / "__init__.py").write_text("# fixture")
        overlay = (device / "lib-arm64/python3.13") if split else common
        extensions = overlay / "lib-dynload"
        extensions.mkdir(parents=True)
        module_names = packager.REQUIRED_MODULES | {"_struct", "_ctypes", "_decimal"}
        for module in module_names:
            (extensions / f"{module}.cpython-313-iphoneos.so").write_bytes(b"device extension fixture")
        (overlay / "_sysconfigdata__ios_arm64.py").write_text("# device configuration")
        (extensions / "_ssl.xcprivacy").write_text("test manifest")
        (device / "lib").mkdir(exist_ok=True)
        (device / "lib/libpython3.13.dylib").symlink_to("../Python.framework/Python")
        # There is a simulator slice, but not a source of device extensions.
        simulator = xc / "ios-arm64_x86_64-simulator/lib-arm64/python3.13/lib-dynload"
        simulator.mkdir(parents=True)
        (simulator / "simulator_only.so").write_bytes(b"wrong architecture platform")
        app = root / "FreeTube.app"
        app.mkdir()
        (app / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.leshko.freetube.experimental"}))
        wheel = root / "ejs.whl"
        with zipfile.ZipFile(wheel, "w") as archive:
            for asset in ("core.min.js", "lib.min.js"):
                archive.writestr(f"yt_dlp_ejs/yt/solver/{asset}", "/* fixture */")
        return root / "support", app, wheel, extensions

    def verify_layout(self, split):
        with tempfile.TemporaryDirectory() as temp:
            support, app, wheel, _ = self.fixture(pathlib.Path(temp), split)
            with patch.object(packager, "verify_device_binary") as verify:
                packager.package(support, app, wheel)
                self.assertEqual(verify.call_count, 8)
            stdlib = app / "python/lib/python3.13"
            self.assertTrue((stdlib / "encodings/__init__.py").is_file())
            self.assertTrue((stdlib / "_sysconfigdata__ios_arm64.py").is_file())
            self.assertFalse(list(stdlib.rglob("*.so")))
            self.assertFalse(list((app / "python").rglob("*.dylib")))
            self.assertFalse((app / "Frameworks/simulator_only.framework").exists())
            self.assertTrue((app / "Frameworks/_ssl.framework/PrivacyInfo.xcprivacy").is_file())
            for marker in (stdlib / "lib-dynload").glob("*.fwork"):
                binary = app / marker.read_text().strip()
                self.assertTrue(binary.is_file())
                self.assertEqual(app / binary.with_name(binary.name + ".origin").read_text().strip(), marker)

    def test_split_3_13_b20_layout(self):
        self.verify_layout(split=True)

    def test_legacy_slice_local_layout(self):
        self.verify_layout(split=False)

    def test_missing_required_extension_fails_early(self):
        with tempfile.TemporaryDirectory() as temp:
            support, app, wheel, extensions = self.fixture(pathlib.Path(temp), split=True)
            next(extensions.glob("_ssl*.so")).unlink()
            with self.assertRaisesRegex(RuntimeError, "Missing device extension modules.*_ssl"):
                packager.source_layout(support)

    def test_arm64_simulator_platform_is_rejected(self):
        with patch.object(packager.subprocess, "run"), patch.object(
            packager.subprocess, "check_output", return_value="      platform IOSSIMULATOR\n"
        ):
            with self.assertRaisesRegex(RuntimeError, "Expected iOS device binary"):
                packager.verify_device_binary(pathlib.Path("simulator"))


if __name__ == "__main__":
    unittest.main()
