#!/bin/bash
# Xcode build phase: puts Python's standard library and yt-dlp into the app.
# Python's own helper turns each compiled module into a framework, as iOS requires.
set -euo pipefail
XCFRAMEWORK=Engine/Frameworks/Python.xcframework
[ -f "$PROJECT_DIR/$XCFRAMEWORK/build/utils.sh" ] || { echo "error: Run Engine/scripts/bootstrap.sh first."; exit 1; }

# Unsigned builds (for sideloading) still need a placeholder signature on the frameworks.
export EXPANDED_CODE_SIGN_IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:--}"
export EXPANDED_CODE_SIGN_IDENTITY_NAME="${EXPANDED_CODE_SIGN_IDENTITY_NAME:-ad hoc}"

set +u  # the helper reads optional variables
source "$PROJECT_DIR/$XCFRAMEWORK/build/utils.sh"
install_python "$XCFRAMEWORK"
rsync -a --delete --exclude __pycache__ "$PROJECT_DIR/Engine/Frameworks/python-packages/" "$CODESIGNING_FOLDER_PATH/python-packages/"
