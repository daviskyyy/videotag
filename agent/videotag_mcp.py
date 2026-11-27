#!/usr/bin/env python3
"""Videotag MCP Server（stdio，JSON-RPC 2.0，按行分隔）。只用标准库，无需安装依赖。

在 Claude Code / Claude Desktop / Codex 中配置为 stdio 服务器：
  command: python3
  args: ["/Users/<你>/Documents/Codex/local-media-library/agent/videotag_mcp.py"]
可选环境变量 VIDEOTAG_DB 指定数据库路径。

素材库只读；export_clip 只在导出目录生成新文件，不修改原片。
"""
from __future__ import annotations

import json
import sys
import traceback
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from videotag_core import Library, VideotagError, export_item  # noqa: E402

SERVER_INFO = {"name": "videotag", "version": "0.1.0"}
DEFAULT_PROTOCOL = "2024-11-05"

TOOLS = [
    {
        "name": "search_media",
        "description": (
            "在用户的 Videotag 视频素材库中搜索素材和片段。关键词按空格分词，每个词都需在标签、文件名、片段名、"
            "AI 描述或口播文字中命中。标签是 / 分隔的多级路径（如 场景/厨房），父标签包含子标签。"
            "先用 list_tags 了解用户的标签体系，再用标签过滤更准。返回 path（可直接给剪辑软件）、"
            "片段的 start/end 秒数、时长、横竖屏和可用状态。"),
        "inputSchema": {
            "type": "object",
            "properties": {
                "query": {"type": "string", "description": "中文关键词，空格分隔，可为空"},
                "tags": {"type": "array", "items": {"type": "string"}, "description": "必须全部包含的标签"},
                "any_tags": {"type": "array", "items": {"type": "string"}, "description": "至少包含一个"},
                "exclude_tags": {"type": "array", "items": {"type": "string"}},
                "kind": {"type": "string", "enum": ["video", "image"]},
                "orientation": {"type": "string", "enum": ["vertical", "horizontal", "square"]},
                "max_duration": {"type": "number", "description": "秒"},
                "min_duration": {"type": "number", "description": "秒"},
                "available_only": {"type": "boolean", "default": True},
                "include_segments": {"type": "boolean", "default": True},
                "limit": {"type": "integer", "default": 20, "maximum": 200},
            },
        },
    },
    {
        "name": "get_media",
        "description": "按 id 获取一条素材或片段的完整信息（标签、时长、尺寸、片段列表、AI 描述/口播）。",
        "inputSchema": {"type": "object", "properties": {"id": {"type": "string"}}, "required": ["id"]},
    },
    {
        "name": "list_tags",
        "description": "列出用户素材库的全部标签（多级路径）和每个标签下的素材数（父标签含子标签，按素材去重）。",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "export_clip",
        "description": (
            "把素材或片段的一段时间导出为独立视频文件，返回新文件路径，可拖入剪映。不修改原文件。"
            "片段 id 默认导出整个片段；素材 id 需给 start/end。默认不重新编码（快、无损，入点对齐关键帧，"
            "建议 handles 0.5）；需要精确到帧时设 reencode=true。"),
        "inputSchema": {
            "type": "object",
            "properties": {
                "id": {"type": "string"},
                "start": {"type": "number"}, "end": {"type": "number"},
                "handles": {"type": "number", "default": 0.5, "description": "前后各多留的秒数"},
                "out_dir": {"type": "string", "description": "默认 ~/Movies/Videotag导出/日期/"},
                "reencode": {"type": "boolean", "default": False},
            },
            "required": ["id"],
        },
    },
]

SLIM_KEYS = ("id", "type", "asset_id", "name", "path", "kind", "start", "end", "duration", "orientation",
             "width", "height", "tags", "label", "availability", "thumbnail", "matches")


def call_tool(name: str, args: dict):
    lib = Library()
    try:
        if name == "search_media":
            hits = lib.search(
                args.get("query", ""), tags=args.get("tags"), any_tags=args.get("any_tags"),
                exclude_tags=args.get("exclude_tags"), kind=args.get("kind"),
                max_duration=args.get("max_duration"), min_duration=args.get("min_duration"),
                orientation=args.get("orientation"), available_only=args.get("available_only", True),
                include_segments=args.get("include_segments", True), limit=min(int(args.get("limit", 20)), 200))
            return {"count": len(hits), "results": [{k: h[k] for k in SLIM_KEYS if k in h} for h in hits]}
        if name == "get_media":
            return lib.get(args["id"])
        if name == "list_tags":
            return lib.tag_tree()
        if name == "export_clip":
            return export_item(lib, args["id"], args.get("start"), args.get("end"), args.get("out_dir"),
                               float(args.get("handles", 0.5)), bool(args.get("reencode", False)))
        raise VideotagError(f"未知工具：{name}")
    finally:
        lib.close()


def handle(msg: dict):
    method = msg.get("method")
    mid = msg.get("id")
    if method == "initialize":
        version = (msg.get("params") or {}).get("protocolVersion") or DEFAULT_PROTOCOL
        return {"jsonrpc": "2.0", "id": mid, "result": {
            "protocolVersion": version, "capabilities": {"tools": {}}, "serverInfo": SERVER_INFO}}
    if method in ("notifications/initialized", "initialized") or (method or "").startswith("notifications/"):
        return None
    if method == "ping":
        return {"jsonrpc": "2.0", "id": mid, "result": {}}
    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": mid, "result": {"tools": TOOLS}}
    if method == "tools/call":
        params = msg.get("params") or {}
        try:
            data = call_tool(params.get("name"), params.get("arguments") or {})
            text, is_error = json.dumps(data, ensure_ascii=False), False
        except VideotagError as exc:
            text, is_error = f"错误：{exc}", True
        except Exception as exc:  # 不让单次失败打断服务
            text, is_error = f"内部错误：{exc}\n{traceback.format_exc(limit=3)}", True
        return {"jsonrpc": "2.0", "id": mid, "result": {
            "content": [{"type": "text", "text": text}], "isError": is_error}}
    if mid is None:
        return None
    return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": f"Method not found: {method}"}}


def main():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError:
            reply = {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "Parse error"}}
        else:
            reply = handle(msg)
        if reply is not None:
            sys.stdout.write(json.dumps(reply, ensure_ascii=False) + "\n")
            sys.stdout.flush()


if __name__ == "__main__":
    main()
