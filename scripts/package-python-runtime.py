#!/usr/bin/env python3
"""Package the upstream CPython iOS device slice into an unsigned IPA.

Python-Apple-support 3.13-b20 stores the common standard library at
Python.xcframework/lib/python3.13 and device-specific extensions at
Python.xcframework/ios-arm64/lib-arm64/python3.13. Older archives used a
single slice-local lib directory. Support both, but never select simulator code.

Binary extensions use CPython's iOS .fwork/.origin framework layout.
"""
import argparse
import pathlib
import plistlib
import shutil
import subprocess
import zipfile

VERSION = "3.13"
REQUIRED_MODULES = {"_ssl", "_hashlib", "_socket", "zlib"}


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def has_encodings(lib):
    return any((lib / "encodings" / name).is_file() for name in ("__init__.py", "__init__.pyc"))


def source_layout(support):
    xc = support / "Python.xcframework"
    if not xc.is_dir():
        candidates = sorted(support.rglob("Python.xcframework"))
        xc = next((p for p in candidates if (p / "ios-arm64/Python.framework/Python").is_file()), xc)
    device = xc / "ios-arm64"
    python_framework = device / "Python.framework"
    require((python_framework / "Python").is_file(), f"Missing iOS device framework: {python_framework}")
    common = xc / "lib" / f"python{VERSION}"
    overlays = [
        device / "lib-arm64" / f"python{VERSION}",
        device / "lib" / f"python{VERSION}",
    ]
    overlay = next(
        (p for p in overlays if (p / "lib-dynload").is_dir() and any((p / "lib-dynload").rglob("*.so"))),
        None,
    )
    require(overlay is not None, f"No device extension modules found in: {overlays}")
    if not has_encodings(common):
        common = next((p for p in overlays if has_encodings(p)), common)
    require(has_encodings(common), f"Missing Python {VERSION} encodings in: {common}")
    modules = {p.name.split(".")[0] for p in (overlay / "lib-dynload").rglob("*.so")}
    require(REQUIRED_MODULES <= modules, f"Missing device extension modules: {sorted(REQUIRED_MODULES - modules)}")
    print(f"Python framework: {python_framework}")
    print(f"Common Python library: {common}")
    print(f"ARM64 library and extensions: {overlay} ({len(modules)} modules)")
    return python_framework, common, overlay


def validate_wheel(wheel):
    with zipfile.ZipFile(wheel) as archive:
        names = set(archive.namelist())
        for asset in ("core.min.js", "lib.min.js"):
            name = f"yt_dlp_ejs/yt/solver/{asset}"
            require(name in names and archive.getinfo(name).file_size > 0, f"Missing EJS asset: {name}")


def verify_device_binary(path):
    subprocess.run(["xcrun", "lipo", "-verify_arch", "arm64", str(path)], check=True)
    # A simulator can also be arm64. Verify the Mach-O platform, not just the CPU.
    build = subprocess.check_output(["xcrun", "vtool", "-show-build", str(path)], text=True)
    platforms = [line.split()[-1].upper() for line in build.splitlines() if line.strip().startswith("platform ")]
    require(platforms and all(p in {"IOS", "2"} for p in platforms),
            f"Expected iOS device binary, got platforms {platforms}: {path}")


def package(support, app, wheel):
    python_framework, common, overlay = source_layout(support)
    validate_wheel(wheel)
    frameworks = app / "Frameworks"
    frameworks.mkdir(exist_ok=True)
    shutil.copytree(python_framework, frameworks / "Python.framework", symlinks=True, dirs_exist_ok=True)

    # Copy only the Python version directory. Do not copy the slice's
    # libpython*.dylib symlink (its relative target would be broken inside the app)
    # or the compiler-only headers, libraries and configuration directories.
    stdlib = app / "python" / "lib" / f"python{VERSION}"
    ignore = shutil.ignore_patterns("*.a", "*.o", "*.dylib", "pkgconfig", "config-*")
    shutil.copytree(common, stdlib, dirs_exist_ok=True, ignore=ignore)
    if overlay != common:
        shutil.copytree(overlay, stdlib, dirs_exist_ok=True, ignore=ignore)

    extensions = stdlib / "lib-dynload"
    bundle_id = plistlib.loads((app / "Info.plist").read_bytes())["CFBundleIdentifier"]
    count = 0
    for binary in sorted(extensions.rglob("*.so")):
        stem = binary.name.split(".")[0]
        relative = binary.relative_to(extensions)
        name = ".".join((*relative.parts[:-1], stem))
        dest = frameworks / f"{name}.framework"
        dest.mkdir(exist_ok=True)
        target = dest / name
        require(not target.exists(), f"Duplicate extension framework: {name}")
        shutil.move(binary, target)
        (dest / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": f"{bundle_id}.{name}".replace("_", "-"),
            "CFBundleExecutable": name, "CFBundleName": name,
            "CFBundlePackageType": "FMWK", "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleVersion": "1", "CFBundleShortVersionString": "1.0",
            "CFBundleSupportedPlatforms": ["iPhoneOS"],
            "MinimumOSVersion": "17.0",
        }))
        privacy = binary.with_name(stem + ".xcprivacy")
        if privacy.is_file():
            shutil.copy2(privacy, dest / "PrivacyInfo.xcprivacy")

        marker = binary.with_suffix(".fwork")
        marker.write_text(str(target.relative_to(app)) + "\n")
        (dest / f"{name}.origin").write_text(str(marker.relative_to(app)) + "\n")
        verify_device_binary(target)
        count += 1

    packages = app / "python-packages"
    packages.mkdir(exist_ok=True)
    with zipfile.ZipFile(wheel) as archive:
        archive.extractall(packages)
    require(has_encodings(stdlib), "Python standard library was not copied")
    require(not list(stdlib.rglob("*.so")) and not list(stdlib.rglob("*.dylib")),
            "Unpackaged binary modules in Python resources")
    require(count > 5, "Missing CPython extension frameworks")
    for module in REQUIRED_MODULES:
        require(any(extensions.glob(f"{module}*.fwork")), f"Missing packaged extension: {module}")
    # Verify each mapping resolves in both directions after copying/moving.
    for marker in extensions.rglob("*.fwork"):
        target = app / marker.read_text().strip()
        origin = target.with_name(target.name + ".origin")
        require(target.is_file() and origin.is_file() and
                (app / origin.read_text().strip()) == marker,
                f"Invalid extension mapping: {marker}")
    verify_device_binary(frameworks / "Python.framework" / "Python")
    print(f"Packaged Python {VERSION}, {count} verified iOS extension frameworks and EJS 0.9.0")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check-source", action="store_true", help="Validate downloaded runtime layout before compiling")
    parser.add_argument("support", type=pathlib.Path)
    parser.add_argument("app", type=pathlib.Path)
    parser.add_argument("wheel", type=pathlib.Path)
    args = parser.parse_args()
    if args.check_source:
        source_layout(args.support)
        validate_wheel(args.wheel)
    else:
        package(args.support, args.app, args.wheel)


if __name__ == "__main__":
    main()
