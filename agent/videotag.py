#!/usr/bin/env python3
"""Videotag 命令行：给自己和 agent 用的素材查询/导出工具（只读素材库）。

示例：
  python3 agent/videotag.py search 泡奶 手部 --orientation 竖屏 --max-duration 30
  python3 agent/videotag.py search --tag 场景/厨房 --exclude 废片 --json
  python3 agent/videotag.py tags
  python3 agent/videotag.py get <素材或片段ID>
  python3 agent/videotag.py export <ID> [--start 3 --end 9.5] [--handles 0.5] [--out ~/Desktop/本期素材]
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from videotag_core import Library, VideotagError, dumps, export_item  # noqa: E402


def _fmt_dur(d):
    if d is None:
        return "  -  "
    m, s = divmod(d, 60)
    return f"{int(m)}:{s:04.1f}"


def _print_hits(hits):
    if not hits:
        print("没有找到匹配的素材。")
        return
    for h in hits:
        span = f" [{_fmt_dur(h['start'])}–{_fmt_dur(h['end'])}]" if h["type"] == "segment" else ""
        flag = "" if h["availability"] == "available" else f" ⚠{h['availability']}"
        print(f"{'片段' if h['type'] == 'segment' else ('视频' if h['kind'] == 'video' else '图片')} "
              f"{_fmt_dur(h['duration'])} {h['orientation'] or '':10} {h['name']}{span}{flag}")
        if h.get("label"):
            print(f"    名称：{h['label']}")
        if h["tags"]:
            print("    标签：" + "  ".join("#" + t for t in h["tags"]))
        for m in h.get("matches") or []:
            if m and m["field"] not in ("tag", "name"):
                at = f" @{_fmt_dur(m['start'])}" if m.get("start") is not None else ""
                print(f"    命中{m['field']}{at}：{m['value']}")
        print(f"    id={h['id']}  {h['path']}")


def main(argv=None):
    p = argparse.ArgumentParser(prog="videotag", description="Videotag 素材库查询（只读）")
    p.add_argument("--db", help="library.sqlite 路径，默认 ~/Library/Application Support/Videotag/library.sqlite")
    sub = p.add_subparsers(dest="cmd", required=True)

    s = sub.add_parser("search", help="按关键词/标签/条件搜索素材与片段")
    s.add_argument("query", nargs="*", help="关键词，空格分隔，每个词都需命中（标签、文件名、片段名、AI 描述、口播）")
    s.add_argument("--tag", action="append", default=[], help="必须包含的标签（含子标签），可重复")
    s.add_argument("--any", action="append", default=[], help="至少包含其一的标签，可重复")
    s.add_argument("--exclude", action="append", default=[], help="排除的标签，可重复")
    s.add_argument("--kind", choices=["video", "image"])
    s.add_argument("--max-duration", type=float)
    s.add_argument("--min-duration", type=float)
    s.add_argument("--orientation", help="vertical/horizontal/square 或 竖屏/横屏/方形")
    s.add_argument("--available", action="store_true", help="只要本机可用的文件")
    s.add_argument("--no-segments", action="store_true", help="不返回片段，只返回整条素材")
    s.add_argument("--limit", type=int, default=30)
    s.add_argument("--json", action="store_true")

    g = sub.add_parser("get", help="查看一条素材或片段的完整信息")
    g.add_argument("id")

    t = sub.add_parser("tags", help="列出标签树和数量")
    t.add_argument("--json", action="store_true")

    e = sub.add_parser("export", help="把素材或片段的一段导出成独立文件（不改原文件）")
    e.add_argument("id")
    e.add_argument("--start", type=float)
    e.add_argument("--end", type=float)
    e.add_argument("--handles", type=float, default=0.0, help="前后各多留几秒")
    e.add_argument("--out", help="导出目录，默认 ~/Movies/Videotag导出/日期/")
    e.add_argument("--reencode", action="store_true", help="重新编码以精确到帧（较慢）")

    args = p.parse_args(argv)
    try:
        lib = Library(args.db)
        if args.cmd == "search":
            hits = lib.search(" ".join(args.query), tags=args.tag, any_tags=args.any, exclude_tags=args.exclude,
                              kind=args.kind, max_duration=args.max_duration, min_duration=args.min_duration,
                              orientation=args.orientation, available_only=args.available,
                              include_segments=not args.no_segments, limit=args.limit)
            print(dumps(hits)) if args.json else _print_hits(hits)
        elif args.cmd == "get":
            print(dumps(lib.get(args.id)))
        elif args.cmd == "tags":
            tree = lib.tag_tree()
            if args.json:
                print(dumps(tree))
            else:
                for row in tree:
                    print("  " * row["depth"] + row["tag"].rsplit("/", 1)[-1] + f"  ({row['count']})")
                if not tree:
                    print("还没有标签。")
        elif args.cmd == "export":
            print(dumps(export_item(lib, args.id, args.start, args.end, args.out, args.handles, args.reencode)))
        return 0
    except VideotagError as exc:
        print(f"错误：{exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
