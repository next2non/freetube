#!/usr/bin/env python3
"""Package the upstream CPython iOS slice into an unsigned IPA staging app.

Follows CPython's documented iOS .fwork/.origin extension layout. None of the
runtime is downloaded on the phone, and the separate app can be sideloaded
alongside the stable installation.
"""
import pathlib
import plistlib
import shutil
import subprocess
import sys
import zipfile

support, app, wheel = map(pathlib.Path, sys.argv[1:])
xc = next(support.rglob("Python.xcframework"))
device = xc / "ios-arm64"
assert (device / "Python.framework" / "Python").is_file(), device
assert (device / "lib" / "python3.13" / "lib-dynload").is_dir(), device
frameworks = app / "Frameworks"
frameworks.mkdir(exist_ok=True)
shutil.copytree(device / "Python.framework", frameworks / "Python.framework", symlinks=True, dirs_exist_ok=True)
stdlib = app / "python" / "lib"
shutil.copytree(device / "lib", stdlib, dirs_exist_ok=True,
                ignore=shutil.ignore_patterns("*.a", "__pycache__", "*.o", "pkgconfig"))
extensions = stdlib / "python3.13" / "lib-dynload"
bundle_id = plistlib.loads((app / "Info.plist").read_bytes())["CFBundleIdentifier"]
count = 0
for binary in sorted(extensions.rglob("*.so")):
    stem = binary.name.split(".")[0]
    relative = binary.relative_to(extensions)
    name = ".".join((*relative.parts[:-1], stem))
    dest = frameworks / f"{name}.framework"
    dest.mkdir(exist_ok=True)
    target = dest / name
    shutil.move(binary, target)
    (dest / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": f"{bundle_id}.{name}".replace("_", "-"),
        "CFBundleExecutable": name, "CFBundleName": name,
        "CFBundlePackageType": "FMWK", "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleVersion": "1", "CFBundleShortVersionString": "1.0",
        "CFBundleSupportedPlatforms": ["iPhoneOS"],
        "MinimumOSVersion": "13.0",
    }))
    marker = binary.with_suffix(".fwork")
    marker.write_text(str(target.relative_to(app)) + "\n")
    (dest / f"{name}.origin").write_text(str(marker.relative_to(app)) + "\n")
    subprocess.run(["xcrun", "lipo", "-verify_arch", "arm64", str(target)], check=True)
    count += 1

packages = app / "python-packages"
packages.mkdir(exist_ok=True)
with zipfile.ZipFile(wheel) as archive:
    archive.extractall(packages)
assert list(packages.glob("yt_dlp_ejs/yt/solver/core.min.js")), "EJS core missing"
assert list(packages.glob("yt_dlp_ejs/yt/solver/lib.min.js")), "EJS library missing"
assert any(extensions.glob("_ssl*.fwork")), "SSL missing"
assert any(extensions.glob("_hashlib*.fwork")), "hashlib missing"
assert not list(stdlib.rglob("*.so")), "Unpackaged binary modules"
assert count > 5, "Missing CPython extensions"
subprocess.run(["xcrun", "lipo", "-verify_arch", "arm64", str(frameworks / "Python.framework" / "Python")], check=True)
print(f"Packaged Python 3.13, {count} extension frameworks and EJS 0.9.0")
