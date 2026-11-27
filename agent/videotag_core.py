"""Videotag 素材库的只读查询核心，供命令行（videotag.py）和 MCP（videotag_mcp.py）共用。

约定：
- 只用 Python 标准库，兼容 macOS 自带的 Python 3.9+。
- 永远以只读方式打开 library.sqlite，不写数据库、不改动/移动原始素材。
- 兼容当前 schema=2；若存在阶段 A/B 规划的 segments / segment_tags / media_text 表，自动纳入搜索。
"""
from __future__ import annotations

import json
import os
import shutil
import sqlite3
import subprocess
import time
from pathlib import Path
from urllib.parse import quote

DEFAULT_DIR = Path.home() / "Library" / "Application Support" / "Videotag"
SUPPORTED_SCHEMA = (2, 3)


class VideotagError(Exception):
    pass


def default_db_path() -> Path:
    env = os.environ.get("VIDEOTAG_DB")
    return Path(env).expanduser() if env else DEFAULT_DIR / "library.sqlite"


def tag_includes(parent: str, actual: str) -> bool:
    return actual == parent or actual.startswith(parent + "/")


def orientation_of(width, height) -> str | None:
    if not width or not height:
        return None
    if abs(width - height) < 1:
        return "square"
    return "vertical" if height > width else "horizontal"


ORIENTATION_ALIASES = {
    "vertical": "vertical", "portrait": "vertical", "竖": "vertical", "竖屏": "vertical", "竖版": "vertical",
    "horizontal": "horizontal", "landscape": "horizontal", "横": "horizontal", "横屏": "horizontal", "横版": "horizontal",
    "square": "square", "方": "square", "方形": "square",
}


class Library:
    def __init__(self, db_path: str | Path | None = None):
        self.db_path = Path(db_path).expanduser() if db_path else default_db_path()
        if not self.db_path.exists():
            raise VideotagError(f"找不到素材库数据库：{self.db_path}（请先打开 Videotag 收录素材，或用 --db 指定）")
        uri = "file:" + quote(str(self.db_path)) + "?mode=ro"
        try:
            self.conn = sqlite3.connect(uri, uri=True, timeout=5)
        except sqlite3.Error as exc:
            raise VideotagError(f"无法以只读方式打开数据库：{exc}") from exc
        self.conn.row_factory = sqlite3.Row
        self.schema = self.conn.execute("PRAGMA user_version").fetchone()[0]
        if self.schema not in SUPPORTED_SCHEMA:
            raise VideotagError(f"不支持的素材库版本 schema={self.schema}（支持 {SUPPORTED_SCHEMA}）")
        names = {r[0] for r in self.conn.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        self.has_segments = {"segments", "segment_tags"} <= names
        self.has_text = "media_text" in names
        self.thumbnail_dir = self.db_path.parent / "Thumbnails"

    def close(self):
        self.conn.close()

    # ---------- 读取 ----------
    def _asset_tags(self) -> dict[str, list[str]]:
        tags: dict[str, list[str]] = {}
        for row in self.conn.execute("SELECT asset_id, tag_path FROM asset_tags ORDER BY tag_path"):
            tags.setdefault(row["asset_id"], []).append(row["tag_path"])
        return tags

    def _segments(self) -> dict[str, list[dict]]:
        if not self.has_segments:
            return {}
        seg_tags: dict[str, list[str]] = {}
        for row in self.conn.execute("SELECT segment_id, tag_path FROM segment_tags ORDER BY tag_path"):
            seg_tags.setdefault(row["segment_id"], []).append(row["tag_path"])
        result: dict[str, list[dict]] = {}
        for row in self.conn.execute("SELECT * FROM segments ORDER BY asset_id, start"):
            keys = row.keys()
            result.setdefault(row["asset_id"], []).append({
                "id": row["id"], "start": row["start"], "end": row["end"],
                "label": row["label"] if "label" in keys else None,
                "tags": seg_tags.get(row["id"], []),
            })
        return result

    def _texts(self) -> dict[str, list[dict]]:
        if not self.has_text:
            return {}
        result: dict[str, list[dict]] = {}
        for row in self.conn.execute("SELECT * FROM media_text"):
            result.setdefault(row["asset_id"], []).append({
                "segment_id": row["segment_id"], "start": row["start"], "end": row["end"],
                "kind": row["kind"], "text": row["text"],
            })
        return result

    def _record(self, row, tags) -> dict:
        path = row["path"]
        thumb = self.thumbnail_dir / (row["id"] + ".jpg")
        volume = row["volume_path"]
        if volume and volume.startswith("/Volumes/") and not os.path.exists(volume):
            availability = "offline"
        elif os.path.isfile(path) and os.access(path, os.R_OK):
            availability = "available"
        else:
            availability = "missing"
        return {
            "id": row["id"], "type": "asset", "path": path, "name": os.path.basename(path),
            "kind": "video" if row["is_video"] else "image",
            "duration": row["duration"], "width": row["width"], "height": row["height"],
            "orientation": orientation_of(row["width"], row["height"]),
            "collected_at": row["collected_at"], "tags": tags,
            "availability": availability,
            "thumbnail": str(thumb) if thumb.exists() else None,
        }

    def records(self) -> list[dict]:
        tags = self._asset_tags()
        return [self._record(r, tags.get(r["id"], [])) for r in self.conn.execute("SELECT * FROM assets")]

    def get(self, item_id: str) -> dict:
        row = self.conn.execute("SELECT * FROM assets WHERE id=?", (item_id,)).fetchone()
        segments = self._segments()
        if row is None and self.has_segments:
            seg = self.conn.execute("SELECT asset_id FROM segments WHERE id=?", (item_id,)).fetchone()
            if seg:
                parent = self.get(seg["asset_id"])
                for s in parent.get("segments", []):
                    if s["id"] == item_id:
                        return self._segment_result(parent, s)
        if row is None:
            raise VideotagError(f"找不到素材或片段：{item_id}")
        tags = [r[0] for r in self.conn.execute("SELECT tag_path FROM asset_tags WHERE asset_id=? ORDER BY tag_path", (item_id,))]
        record = self._record(row, tags)
        record["segments"] = segments.get(item_id, [])
        texts = self._texts().get(item_id, [])
        if texts:
            record["texts"] = texts
        return record

    def tag_tree(self) -> list[dict]:
        """所有标签及数量（父标签包含子标签）：count = 素材数 + 自身带该标签的片段数，即筛选后会看到的卡片数。"""
        tags = [r[0] for r in self.conn.execute("SELECT path FROM tags ORDER BY path")]
        links = self.conn.execute("SELECT asset_id, tag_path FROM asset_tags").fetchall()
        seg_links = []
        if self.has_segments:
            seg_links = self.conn.execute(
                "SELECT segment_id, tag_path FROM segment_tags").fetchall()
        out = []
        for tag in tags:
            assets = {a for a, t in links if tag_includes(tag, t)}
            segments = {sid for sid, t in seg_links if tag_includes(tag, t)}
            out.append({"tag": tag, "depth": tag.count("/"), "count": len(assets) + len(segments),
                        "assets": len(assets), "segments": len(segments)})
        return out

    # ---------- 搜索 ----------
    def _segment_result(self, asset: dict, seg: dict) -> dict:
        tags = sorted(set(asset["tags"]) | set(seg["tags"]))
        return {**{k: v for k, v in asset.items() if k not in ("segments", "texts")},
                "type": "segment", "id": seg["id"], "asset_id": asset["id"],
                "start": seg["start"], "end": seg["end"], "duration": round(seg["end"] - seg["start"], 3),
                "asset_duration": asset["duration"],
                "label": seg.get("label"), "segment_tags": seg["tags"], "tags": tags}

    def search(self, query: str = "", tags=None, exclude_tags=None, any_tags=None, kind=None,
               max_duration=None, min_duration=None, orientation=None, available_only=False,
               include_segments=True, limit=30) -> list[dict]:
        tags = list(tags or [])
        exclude_tags = list(exclude_tags or [])
        any_tags = list(any_tags or [])
        if orientation:
            o = ORIENTATION_ALIASES.get(str(orientation).strip().lower(), ORIENTATION_ALIASES.get(str(orientation).strip()))
            if not o:
                raise VideotagError("orientation 只支持 vertical/horizontal/square（竖屏/横屏/方形）")
            orientation = o
        tokens = [t for t in query.lower().split() if t]
        segments = self._segments() if include_segments else {}
        texts = self._texts()
        candidates: list[tuple[dict, list[dict]]] = []
        for record in self.records():
            items = [record] + [self._segment_result(record, s) for s in segments.get(record["id"], [])]
            candidates.append((record, items))

        results = []
        for record, items in candidates:
            record_texts = texts.get(record["id"], [])
            for item in items:
                if kind and item["kind"] != kind:
                    continue
                if available_only and item["availability"] != "available":
                    continue
                if orientation and item["orientation"] != orientation:
                    continue
                dur = item["duration"]
                if max_duration is not None and (item["kind"] != "video" or dur is None or dur > max_duration):
                    continue
                if min_duration is not None and (dur is None or dur < min_duration):
                    continue
                itags = item["tags"]
                if tags and not all(any(tag_includes(t, x) for x in itags) for t in tags):
                    continue
                if any_tags and not any(any(tag_includes(t, x) for x in itags) for t in any_tags):
                    continue
                if exclude_tags and any(any(tag_includes(t, x) for x in itags) for t in exclude_tags):
                    continue
                if item["type"] == "segment":
                    rel = [t for t in record_texts if t["segment_id"] == item["id"] or
                           (t["start"] is not None and t["start"] < item["end"] and (t["end"] or t["start"]) > item["start"])]
                else:
                    rel = record_texts
                score, matches = self._score(tokens, item, rel)
                if tokens and score <= 0:
                    continue
                if item["type"] == "segment" and not self._segment_owns_hit(item, tags + any_tags, tokens, rel):
                    continue
                hit = dict(item)
                if matches:
                    hit["matches"] = matches[:5]
                hit["score"] = score
                results.append(hit)
        results.sort(key=lambda h: (-h["score"], 0 if h["type"] == "segment" else 1, -(h["collected_at"] or 0)))
        return results[:limit] if limit else results

    @staticmethod
    def _segment_owns_hit(seg, tag_filters, tokens, texts) -> bool:
        """片段只在自身标签/名称/文字命中至少一个条件时单独列出；父素材标签只用于补足其余条件。"""
        own = seg["segment_tags"]
        if any(any(tag_includes(t, x) for x in own) for t in tag_filters):
            return True
        label = (seg.get("label") or "").lower()
        for token in tokens:
            if any(token in x.lower() for x in own) or (label and token in label):
                return True
            if any(token in (t["text"] or "").lower() for t in texts):
                return True
        return False

    @staticmethod
    def _score(tokens, item, texts):
        if not tokens:
            return 1, []
        score, matches = 0.0, []
        name = item["name"].lower()
        label = (item.get("label") or "").lower()
        for token in tokens:
            best, why = 0.0, None
            for tag in item["tags"]:
                low = tag.lower()
                leaf = low.rsplit("/", 1)[-1]
                if leaf == token:
                    best, why = max(best, 4), why or {"field": "tag", "value": tag}
                elif token in low:
                    if best < 3:
                        best, why = 3, {"field": "tag", "value": tag}
            if label and token in label and best < 3:
                best, why = 3, {"field": "label", "value": item.get("label")}
            if token in name and best < 2:
                best, why = 2, {"field": "name", "value": item["name"]}
            for t in texts:
                if token in (t["text"] or "").lower() and best < 1.5:
                    best, why = 1.5, {"field": t["kind"], "value": t["text"][:120], "start": t["start"], "end": t["end"]}
            if best == 0:
                return 0, []  # 每个词都必须命中
            score += best
            matches.append(why)
        return score, matches


# ---------- 导出片段 ----------
def _unique(path: Path) -> Path:
    if not path.exists():
        return path
    for i in range(2, 1000):
        cand = path.with_name(f"{path.stem}_{i}{path.suffix}")
        if not cand.exists():
            return cand
    raise VideotagError("导出目录中同名文件过多")


def _fmt(sec: float) -> str:
    m, s = divmod(sec, 60)
    return f"{int(m):02d}m{s:04.1f}s".replace(".", "_")


def export_clip(source: str, start: float, end: float, out_dir: str | Path | None = None,
                reencode: bool = False) -> dict:
    """把 [start, end] 秒导出成独立文件；不修改原文件。默认不重新编码（快、无损，入点对齐关键帧）。"""
    src = Path(source)
    if not src.is_file():
        raise VideotagError(f"原文件不可用：{source}")
    if not (end - start >= 0.1 and start >= 0):
        raise VideotagError("截取范围无效，至少 0.1 秒")
    out_dir = Path(out_dir).expanduser() if out_dir else Path.home() / "Movies" / "Videotag导出" / time.strftime("%Y-%m-%d")
    out_dir.mkdir(parents=True, exist_ok=True)
    dest = _unique(out_dir / f"{src.stem}_{_fmt(start)}-{_fmt(end)}{src.suffix.lower() or '.mov'}")
    if dest.resolve() == src.resolve():
        raise VideotagError("输出不能覆盖原文件")
    ffmpeg = shutil.which("ffmpeg")
    avconvert = shutil.which("avconvert")
    if ffmpeg:
        codec = ["-c:v", "libx264", "-preset", "veryfast", "-crf", "18", "-c:a", "aac"] if reencode else ["-c", "copy"]
        cmd = [ffmpeg, "-hide_banner", "-loglevel", "error", "-n", "-ss", f"{start:.3f}", "-i", str(src),
               "-t", f"{end - start:.3f}", "-map", "0:v?", "-map", "0:a?", *codec, "-avoid_negative_ts", "make_zero", str(dest)]
        tool = "ffmpeg"
    elif avconvert:  # macOS 自带
        preset = "PresetHighestQuality" if reencode else "PresetPassthrough"
        cmd = [avconvert, "--source", str(src), "--output", str(dest), "--preset", preset,
               "--start", f"{start:.3f}", "--duration", f"{end - start:.3f}"]
        tool = "avconvert"
    else:
        raise VideotagError("没有找到 ffmpeg 或 avconvert，无法导出")
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0 or not dest.exists() or dest.stat().st_size == 0:
        if dest.exists():
            try:
                dest.unlink()
            except OSError:
                pass
        raise VideotagError(f"{tool} 导出失败：{(proc.stderr or proc.stdout).strip()[:400]}")
    return {"output": str(dest), "start": start, "end": end, "tool": tool, "reencoded": reencode}


def export_item(lib: Library, item_id: str, start=None, end=None, out_dir=None, handles: float = 0.0,
                reencode: bool = False) -> dict:
    item = lib.get(item_id)
    if item["kind"] != "video":
        raise VideotagError("图片无需截取，可直接使用 path")
    if item["availability"] != "available":
        raise VideotagError(f"文件当前不可用（{item['availability']}）：{item['path']}")
    s = item.get("start", 0.0) if start is None else float(start)
    e = (item.get("end") if item["type"] == "segment" else item["duration"]) if end is None else float(end)
    if e is None:
        raise VideotagError("未知时长，请指定 end")
    total = item["duration"] if item["type"] == "asset" else item.get("asset_duration")
    s = max(0.0, s - handles)
    e = e + handles if total is None else min(total, e + handles)
    result = export_clip(item["path"], s, e, out_dir, reencode)
    result["source_id"] = item_id
    return result


def dumps(obj) -> str:
    return json.dumps(obj, ensure_ascii=False, indent=2)
