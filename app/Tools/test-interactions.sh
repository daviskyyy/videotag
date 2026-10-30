#!/bin/zsh
set -eu
cd "${0:A:h:h}"
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode-26.6.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode-26.6.app/Contents/Developer
fi
mkdir -p build
sources=(Sources/*.swift)
sources=(${sources:#Sources/App.swift})
xcrun swiftc -target arm64-apple-macos15.0 -swift-version 5 -parse-as-library $sources Tests/InteractionTests.swift -o build/interaction-tests
build/interaction-tests
