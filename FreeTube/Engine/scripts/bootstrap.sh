#!/bin/bash
# Fetches and builds what is too large for git: Python, yt-dlp and FFmpeg.
# Run once on a Mac with Xcode before opening the project. Safe to run again.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Frameworks

PYTHON_BUILD=b19  # Python 3.13.18, OpenSSL 3.5.10
PYTHON_SHA256=f1d27dc103e12726381d23e564dca490ebd5ded1ef3d207dce8cdd2deff1dbb7
PYTHON_URL=https://github.com/beeware/Python-Apple-support/releases/download/3.13-$PYTHON_BUILD/Python-3.13-iOS-support.$PYTHON_BUILD.tar.gz

if [ ! -f Frameworks/Python.xcframework/.freetube-$PYTHON_BUILD ]; then
  echo "Python 3.13 ($PYTHON_BUILD)…"
  tmp=$(mktemp -d)
  curl -fL --retry 3 -sS -o "$tmp/python.tar.gz" "$PYTHON_URL"
  echo "$PYTHON_SHA256  $tmp/python.tar.gz" | shasum -a 256 -c -
  tar xzf "$tmp/python.tar.gz" -C "$tmp" Python.xcframework 2>/dev/null || tar xzf "$tmp/python.tar.gz" -C "$tmp"
  test -f "$tmp/Python.xcframework/build/utils.sh"
  # Leave out what the app never uses: tests, desktop tools, installers.
  lib="$tmp/Python.xcframework/lib/python3.13"
  rm -rf "$lib"/{test,idlelib,tkinter,turtledemo,turtle.py,ensurepip,venv,pydoc_data}
  find "$tmp/Python.xcframework" -path '*/lib-dynload/*' \( -name '_test*' -o -name '_ctypes_test*' -o -name 'xx*' \) -delete
  rm -rf Frameworks/Python.xcframework
  mv "$tmp/Python.xcframework" Frameworks/
  touch Frameworks/Python.xcframework/.freetube-$PYTHON_BUILD
  rm -rf "$tmp"
fi

echo "yt-dlp…"
rm -rf Frameworks/python-packages
python3 -m pip install --quiet --disable-pip-version-check --no-compile --no-deps --require-hashes \
  --only-binary :all: --python-version 3.13 --target Frameworks/python-packages -r python/requirements.txt
rm -rf Frameworks/python-packages/{bin,share}
cp python/freetube_engine.py Frameworks/python-packages/

stamp=Frameworks/FFmpeg.xcframework/.freetube-$(shasum -a 256 scripts/build-ffmpeg.sh | cut -c1-12)
if [ ! -f "$stamp" ]; then
  echo "FFmpeg (takes a while)…"
  bash scripts/build-ffmpeg.sh ios Frameworks
  touch "$stamp"
fi
echo "Ready. Open FreeTube.xcodeproj."
