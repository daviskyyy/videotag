#!/bin/zsh
# A1 最小验证：自造 GOP 15 / GOP 60 视频，检查片段导出时长和首帧。
# 用法：zsh app/Tools/test-passthrough.sh [给剪映验证的输出目录]
set -eu
cd "${0:A:h:h}"
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode-26.6.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode-26.6.app/Contents/Developer
fi
mkdir -p build
work=$(mktemp -d -t videotag-passthrough)
trap 'rm -rf "$work"' EXIT
for gop in 15 60; do
    # testsrc 画面中央自带秒数计数器，方便在剪映里肉眼核对首帧是不是 3.3 秒。
    ffmpeg -loglevel error -f lavfi -i "testsrc=size=1280x720:rate=30:duration=12:decimals=1" \
        -f lavfi -i "sine=frequency=440:duration=12" \
        -c:v libx264 -g $gop -keyint_min $gop -sc_threshold 0 -bf 2 -pix_fmt yuv420p -c:a aac -shortest "$work/gop$gop.mov"
done
xcrun swiftc -target arm64-apple-macos15.0 -swift-version 5 -parse-as-library Sources/MediaEngine.swift Tests/PassthroughTests.swift -o build/passthrough-tests
build/passthrough-tests "$work" "${1:-}"
for f in "$work"/*reencode*.mov; do
    naive=$(ffprobe -v error -ignore_editlist 1 -show_entries format=duration -of csv=p=0 "$f")
    if (( naive > 5.15 || naive < 4.85 )); then echo "检查失败：${f:t} 重新编码后仍带预读画面（${naive}s）"; exit 1; fi
    echo "通过：${f:t} 重新编码不依赖编辑列表，任何播放器都是 ${naive}s"
done
for f in "$work"/*passthrough*.mov; do
    plain=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$f")
    naive=$(ffprobe -v error -ignore_editlist 1 -show_entries format=duration -of csv=p=0 "$f")
    echo "参考：${f:t} 按编辑列表 ${plain}s；忽略编辑列表的播放器会看到 ${naive}s"
done
