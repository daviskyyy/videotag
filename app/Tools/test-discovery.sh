#!/bin/zsh
set -eu
cd "${0:A:h:h}"
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode-26.6.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode-26.6.app/Contents/Developer
fi
mkdir -p build
xcrun swiftc -target arm64-apple-macos15.0 -swift-version 5 -parse-as-library Sources/MediaEngine.swift Sources/LibraryCore.swift Sources/MediaDiscovery.swift Sources/LibraryStore.swift Sources/LibraryModel.swift Sources/DiscoveryModel.swift Tests/DiscoveryTests.swift -o build/discovery-tests
build/discovery-tests
