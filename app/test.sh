#!/bin/zsh
set -eu
cd "${0:A:h}"
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode-26.6.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode-26.6.app/Contents/Developer
fi
mkdir -p build
xcrun swiftc -target arm64-apple-macos15.0 -swift-version 5 -parse-as-library Sources/MediaEngine.swift Sources/LibraryCore.swift Sources/Segments.swift Sources/TagChanges.swift Sources/LibraryStore.swift Tests/StoreTests.swift -o build/store-tests
build/store-tests "${1:?请指定授权的测试视频路径}" build/test-report.json
