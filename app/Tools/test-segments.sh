#!/bin/zsh
# A1 片段（schema=3）隔离检查：临时库 + ffmpeg 自造视频；最后让 agent 读 App 真实创建的 v3 库。
set -eu
cd "${0:A:h:h}"
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode-26.6.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode-26.6.app/Contents/Developer
fi
mkdir -p build
work=$(mktemp -d -t videotag-segments)
trap 'rm -rf "$work"' EXIT
ffmpeg -loglevel error -f lavfi -i "testsrc2=size=640x360:rate=30:duration=12" -f lavfi -i "sine=frequency=440:duration=12" \
    -c:v libx264 -g 30 -pix_fmt yuv420p -c:a aac -shortest "$work/source.mov"
sources=(Sources/*.swift)
sources=(${sources:#Sources/App.swift})
xcrun swiftc -target arm64-apple-macos15.0 -swift-version 5 -parse-as-library $sources Tests/SegmentTests.swift -o build/segment-tests
build/segment-tests "$work/source.mov" "$work/agent"
python3 -I - "$work/agent" "${0:A:h:h:h}/agent" <<'PY'
import json, subprocess, sys
out, agent = sys.argv[1], sys.argv[2]
segment_id, asset_id = open(f"{out}/ids.txt").read().split()
def run(*args):
    flag = [] if args[0] == "get" else ["--json"]   # get always prints JSON
    return json.loads(subprocess.run([sys.executable, f"{agent}/videotag.py", "--db", f"{out}/library.sqlite", *args, *flag], check=True, capture_output=True, text=True).stdout)
hits = run("search", "--tag", "动作/拍嗝")
assert [h["id"] for h in hits] == [segment_id] and hits[0]["type"] == "segment", hits
print("通过：agent 读 App 创建的 v3 库，按片段标签只找到这个片段")
hits = run("search", "--tag", "场景/卧室")
assert [h["id"] for h in hits] == [asset_id], hits
print("通过：agent 按父标签只找到整条视频（与 App 规则一致）")
hits = run("search", "--tag", "场景/卧室", "--tag", "动作/拍嗝")
assert [h["id"] for h in hits] == [segment_id], hits
print("通过：agent 卧室 + 拍嗝 只出片段")
seg = run("get", segment_id)
assert abs(seg["start"] - 4) < 1e-6 and abs(seg["end"] - 7) < 1e-6 and seg["label"] == "拍嗝/特写", seg
print("通过：agent 读到的片段范围和名称与 App 一致")
tree = {t["tag"]: t for t in run("tags")}
assert tree["动作/拍嗝"]["segments"] == 1 and tree["场景/卧室"]["assets"] == 1, tree
print("通过：agent 标签计数与 App 一致")
PY
