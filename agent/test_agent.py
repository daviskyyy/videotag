#!/usr/bin/env python3
"""Agent 工具的隔离检查：临时目录 + 与 App 完全相同的 schema=2 建表语句 + 自造视频。
不读写正式素材库。运行：python3 agent/test_agent.py
"""
from __future__ import annotations

import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest
import uuid
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from videotag_core import Library, VideotagError, export_item  # noqa: E402

# 与 app/Sources/LibraryStore.swift 中 schema=2 建表语句保持一致
SCHEMA_V2 = [
    "CREATE TABLE IF NOT EXISTS assets(id TEXT PRIMARY KEY,path TEXT NOT NULL UNIQUE,is_video INTEGER NOT NULL,collected_at REAL NOT NULL,duration REAL,width REAL,height REAL,source_modified REAL,source_size INTEGER,bookmark BLOB,volume_path TEXT)",
    "CREATE TABLE IF NOT EXISTS tags(path TEXT PRIMARY KEY)",
    "CREATE TABLE IF NOT EXISTS asset_tags(asset_id TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,tag_path TEXT NOT NULL REFERENCES tags(path) ON DELETE CASCADE,PRIMARY KEY(asset_id,tag_path))",
    "CREATE INDEX IF NOT EXISTS asset_tags_tag ON asset_tags(tag_path,asset_id)",
    "CREATE TABLE IF NOT EXISTS auto_import_ignored(path TEXT PRIMARY KEY,ignored_at REAL NOT NULL)",
    "CREATE TABLE IF NOT EXISTS removed_records(id TEXT PRIMARY KEY,operation_id TEXT NOT NULL,record BLOB NOT NULL,removed_at REAL NOT NULL,was_ignored INTEGER NOT NULL)",
    "CREATE TABLE IF NOT EXISTS import_batches(id TEXT PRIMARY KEY,created_at REAL NOT NULL)",
    "CREATE TABLE IF NOT EXISTS import_batch_assets(batch_id TEXT NOT NULL REFERENCES import_batches(id) ON DELETE CASCADE,asset_id TEXT NOT NULL,PRIMARY KEY(batch_id,asset_id))",
]
# 阶段 A/B 规划的 schema=3 增量表，与 接手实现计划.md 3.1 的 SQL 一致
SCHEMA_V3_EXTRA = [
    "CREATE TABLE segments(id TEXT PRIMARY KEY, asset_id TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE, start REAL NOT NULL, end REAL NOT NULL, label TEXT, source TEXT NOT NULL DEFAULT 'manual', created_at REAL NOT NULL, CHECK(end > start))",
    'CREATE INDEX segments_asset ON segments(asset_id, start)',
    'CREATE TABLE segment_tags(segment_id TEXT NOT NULL REFERENCES segments(id) ON DELETE CASCADE, tag_path TEXT NOT NULL REFERENCES tags(path) ON DELETE CASCADE, PRIMARY KEY(segment_id, tag_path))',
    'CREATE INDEX segment_tags_tag ON segment_tags(tag_path, segment_id)',
    'CREATE TABLE media_text(id INTEGER PRIMARY KEY, asset_id TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE, segment_id TEXT REFERENCES segments(id) ON DELETE CASCADE, start REAL, end REAL, kind TEXT NOT NULL, text TEXT NOT NULL, source TEXT, created_at REAL NOT NULL)',
    'CREATE INDEX media_text_asset ON media_text(asset_id)',
    "CREATE TABLE suggestions(id TEXT PRIMARY KEY, asset_id TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE, start REAL, end REAL, tags TEXT NOT NULL, description TEXT, status TEXT NOT NULL DEFAULT 'pending', created_at REAL NOT NULL)",
    'CREATE TABLE visual_prints(owner_id TEXT PRIMARY KEY, asset_id TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE, at REAL NOT NULL, print BLOB NOT NULL, revision INTEGER NOT NULL)',
    'CREATE TABLE analysis_state(asset_id TEXT PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE, source_size INTEGER, source_modified REAL, scenes_done INTEGER NOT NULL DEFAULT 0, speech_done INTEGER NOT NULL DEFAULT 0, vision_done INTEGER NOT NULL DEFAULT 0, error TEXT, updated_at REAL NOT NULL)',
    'CREATE TABLE segment_exports(segment_id TEXT NOT NULL REFERENCES segments(id) ON DELETE CASCADE, start REAL NOT NULL, end REAL NOT NULL, path TEXT NOT NULL UNIQUE, created_at REAL NOT NULL)',
    'CREATE INDEX segment_exports_segment ON segment_exports(segment_id)',
]

HAS_FFMPEG = shutil.which("ffmpeg") is not None


def make_video(path: Path, seconds: float, w: int, h: int):
    subprocess.run(["ffmpeg", "-loglevel", "error", "-y", "-f", "lavfi", "-i", f"testsrc2=size={w}x{h}:rate=30",
                    "-f", "lavfi", "-i", "sine=frequency=440", "-t", str(seconds), "-c:v", "libx264",
                    "-g", "15", "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest", str(path)], check=True)


class Fixture:
    def __init__(self, v3: bool):
        self.root = Path(tempfile.mkdtemp(prefix="videotag-test-"))
        self.media = self.root / "素材"
        self.media.mkdir()
        self.db = self.root / "Videotag" / "library.sqlite"
        self.db.parent.mkdir()
        (self.db.parent / "Thumbnails").mkdir()
        conn = sqlite3.connect(self.db)
        conn.execute("PRAGMA journal_mode=WAL")
        for sql in SCHEMA_V2 + (SCHEMA_V3_EXTRA if v3 else []):
            conn.execute(sql)
        conn.execute(f"PRAGMA user_version={3 if v3 else 2}")
        self.ids = {}

        def add(name, is_video, dur, w, h, tags, exists=True, volume=None):
            p = self.media / name
            if exists:
                if is_video and HAS_FFMPEG:
                    make_video(p, dur, w, h)
                else:
                    p.write_bytes(b"x")
            aid = str(uuid.uuid4()).upper()
            conn.execute("INSERT INTO assets(id,path,is_video,collected_at,duration,width,height,volume_path) VALUES(?,?,?,?,?,?,?,?)",
                         (aid, str(p), int(is_video), 1000 + len(self.ids), dur, w, h, volume))
            for t in tags:
                parts = t.split("/")
                for i in range(1, len(parts) + 1):
                    conn.execute("INSERT OR IGNORE INTO tags(path) VALUES(?)", ("/".join(parts[:i]),))
                conn.execute("INSERT INTO asset_tags VALUES(?,?)", (aid, t))
            self.ids[name] = aid
            return aid

        a = add("喂奶全过程.mp4", True, 12, 360, 640, ["场景/卧室", "动作/喂奶", "人物/宝宝"])
        add("厨房泡奶.mov", True, 6, 640, 360, ["场景/厨房", "动作/泡奶"])
        add("奶瓶特写.jpg", False, None, 800, 800, ["产品/奶瓶"])
        add("外接盘素材.mp4", True, 5, 360, 640, ["场景/客厅"], exists=False, volume="/Volumes/不存在的盘")
        add("已删除.mp4", True, 5, 360, 640, ["场景/厨房"], exists=False)
        if v3:
            sid = str(uuid.uuid4()).upper()
            conn.execute("INSERT OR IGNORE INTO tags(path) VALUES('动作')")
            conn.execute("INSERT OR IGNORE INTO tags(path) VALUES('动作/拍嗝')")
            conn.execute("INSERT INTO segments(id,asset_id,start,end,label,created_at) VALUES(?,?,?,?,?,?)",
                         (sid, a, 6.0, 9.0, "竖抱拍嗝", 2000))
            conn.execute("INSERT INTO segment_tags VALUES(?,?)", (sid, "动作/拍嗝"))
            conn.execute("INSERT INTO media_text(asset_id,start,end,kind,text,created_at) VALUES(?,?,?,?,?,?)",
                         (a, 1.0, 3.0, "transcript", "夜里两点 先试一下奶温", 3000))
            conn.execute("INSERT INTO media_text(asset_id,segment_id,kind,text,created_at) VALUES(?,?,?,?,?)",
                         (a, sid, "description", "爸爸把宝宝竖抱在肩上轻拍后背，暗光", 3000))
            self.ids["segment"] = sid
        conn.commit()
        conn.close()

    def cleanup(self):
        shutil.rmtree(self.root, ignore_errors=True)


class V2Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.fx = Fixture(v3=False)
        cls.lib = Library(cls.fx.db)

    @classmethod
    def tearDownClass(cls):
        cls.lib.close()
        cls.fx.cleanup()

    def names(self, hits):
        return [h["name"] for h in hits]

    def test_readonly(self):
        with self.assertRaises(sqlite3.OperationalError):
            self.lib.conn.execute("INSERT INTO tags(path) VALUES('x')")

    def test_keyword_tag_leaf(self):
        self.assertEqual(self.names(self.lib.search("泡奶")), ["厨房泡奶.mov"])

    def test_every_token_must_match(self):
        self.assertEqual(self.lib.search("泡奶 卧室"), [])
        self.assertEqual(self.names(self.lib.search("喂奶 宝宝")), ["喂奶全过程.mp4"])

    def test_parent_tag_includes_children(self):
        self.assertEqual(sorted(self.names(self.lib.search(tags=["场景"], available_only=True))),
                         ["厨房泡奶.mov", "喂奶全过程.mp4"])

    def test_exclude_and_any(self):
        self.assertNotIn("厨房泡奶.mov", self.names(self.lib.search(exclude_tags=["场景/厨房"])))
        self.assertEqual(sorted(self.names(self.lib.search(any_tags=["产品", "动作/泡奶"]))),
                         ["厨房泡奶.mov", "奶瓶特写.jpg"])

    def test_filters(self):
        self.assertEqual(self.names(self.lib.search(orientation="竖屏", available_only=True)), ["喂奶全过程.mp4"])
        self.assertEqual(self.names(self.lib.search(kind="image")), ["奶瓶特写.jpg"])
        self.assertEqual(self.names(self.lib.search(max_duration=8, available_only=True)), ["厨房泡奶.mov"])
        self.assertEqual(self.lib.search(orientation="square")[0]["name"], "奶瓶特写.jpg")
        with self.assertRaises(VideotagError):
            self.lib.search(orientation="斜的")

    def test_availability(self):
        states = {r["name"]: r["availability"] for r in self.lib.records()}
        self.assertEqual(states["外接盘素材.mp4"], "offline")
        self.assertEqual(states["已删除.mp4"], "missing")
        self.assertEqual(states["厨房泡奶.mov"], "available")

    def test_tag_tree_counts_dedup(self):
        tree = {r["tag"]: r["count"] for r in self.lib.tag_tree()}
        self.assertEqual(tree["场景"], 4)
        self.assertEqual(tree["场景/厨房"], 2)
        self.assertEqual(tree["动作"], 2)

    def test_get_and_missing(self):
        rec = self.lib.get(self.fx.ids["厨房泡奶.mov"])
        self.assertEqual(rec["tags"], ["动作/泡奶", "场景/厨房"])
        self.assertEqual(rec["segments"], [])
        with self.assertRaises(VideotagError):
            self.lib.get("NOPE")

    def test_export_refuses_unavailable_and_image(self):
        with self.assertRaises(VideotagError):
            export_item(self.lib, self.fx.ids["已删除.mp4"], 0, 2, self.fx.root / "out")
        with self.assertRaises(VideotagError):
            export_item(self.lib, self.fx.ids["奶瓶特写.jpg"], 0, 2, self.fx.root / "out")

    @unittest.skipUnless(HAS_FFMPEG, "需要 ffmpeg")
    def test_export_range_keeps_source(self):
        src = Path(self.lib.get(self.fx.ids["厨房泡奶.mov"])["path"])
        before = src.stat().st_mtime, src.stat().st_size
        out = export_item(self.lib, self.fx.ids["厨房泡奶.mov"], 1.0, 3.0, self.fx.root / "out")
        dur = float(subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0",
                                    out["output"]], capture_output=True, text=True).stdout)
        self.assertAlmostEqual(dur, 2.0, delta=0.6)
        self.assertEqual((src.stat().st_mtime, src.stat().st_size), before)
        out2 = export_item(self.lib, self.fx.ids["厨房泡奶.mov"], 1.0, 3.0, self.fx.root / "out")
        self.assertNotEqual(out["output"], out2["output"])  # 不覆盖已有导出


class V3Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.fx = Fixture(v3=True)
        cls.lib = Library(cls.fx.db)

    @classmethod
    def tearDownClass(cls):
        cls.lib.close()
        cls.fx.cleanup()

    def test_segment_found_by_own_tag(self):
        hits = self.lib.search("拍嗝")
        self.assertEqual(hits[0]["type"], "segment")
        self.assertEqual((hits[0]["start"], hits[0]["end"], hits[0]["duration"]), (6.0, 9.0, 3.0))
        self.assertEqual(hits[0]["asset_id"], self.fx.ids["喂奶全过程.mp4"])

    def test_segment_inherits_asset_tags(self):
        hits = self.lib.search("拍嗝 卧室")
        self.assertEqual([h["type"] for h in hits], ["segment"])

    def test_description_and_transcript(self):
        hits = self.lib.search("肩上")
        self.assertEqual(hits[0]["type"], "segment")
        hits = self.lib.search("奶温")
        self.assertEqual(hits[0]["type"], "asset")
        self.assertEqual(hits[0]["matches"][0]["start"], 1.0)

    def test_segment_counts_in_tree(self):
        tree = {r["tag"]: r for r in self.lib.tag_tree()}
        self.assertEqual(tree["动作/拍嗝"]["count"], 1)
        self.assertEqual((tree["动作"]["assets"], tree["动作"]["segments"]), (2, 1))

    def test_segment_not_listed_by_inherited_tag_alone(self):
        types = [h["type"] for h in self.lib.search("卧室")]
        self.assertEqual(types, ["asset"])
        types = [h["type"] for h in self.lib.search(tags=["场景/卧室"])]
        self.assertEqual(types, ["asset"])
        hits = self.lib.search(tags=["场景/卧室", "动作/拍嗝"])
        self.assertEqual([h["type"] for h in hits], ["segment"])

    def test_get_segment(self):
        seg = self.lib.get(self.fx.ids["segment"])
        self.assertEqual(seg["label"], "竖抱拍嗝")

    @unittest.skipUnless(HAS_FFMPEG, "需要 ffmpeg")
    def test_export_segment_with_handles(self):
        out = export_item(self.lib, self.fx.ids["segment"], out_dir=self.fx.root / "out", handles=0.5)
        self.assertEqual((out["start"], out["end"]), (5.5, 9.5))
        self.assertTrue(Path(out["output"]).exists())


class InterfaceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.fx = Fixture(v3=True)
        cls.env = dict(os.environ, VIDEOTAG_DB=str(cls.fx.db))

    @classmethod
    def tearDownClass(cls):
        cls.fx.cleanup()

    def test_cli(self):
        out = subprocess.run([sys.executable, str(HERE / "videotag.py"), "search", "拍嗝", "--json"],
                             capture_output=True, text=True, env=self.env)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertEqual(json.loads(out.stdout)[0]["label"], "竖抱拍嗝")
        out = subprocess.run([sys.executable, str(HERE / "videotag.py"), "tags"], capture_output=True, text=True, env=self.env)
        self.assertIn("拍嗝  (1)", out.stdout)
        out = subprocess.run([sys.executable, str(HERE / "videotag.py"), "--db", "/nope.sqlite", "tags"],
                             capture_output=True, text=True)
        self.assertEqual(out.returncode, 2)

    def test_mcp_roundtrip(self):
        msgs = [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "t", "version": "1"}}},
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "search_media", "arguments": {"query": "拍嗝"}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "get_media", "arguments": {"id": "NOPE"}}},
            {"jsonrpc": "2.0", "id": 5, "method": "nope"},
        ]
        proc = subprocess.run([sys.executable, str(HERE / "videotag_mcp.py")], input="\n".join(json.dumps(m) for m in msgs) + "\n",
                              capture_output=True, text=True, env=self.env)
        replies = [json.loads(l) for l in proc.stdout.splitlines()]
        self.assertEqual([r["id"] for r in replies], [1, 2, 3, 4, 5])
        self.assertEqual(replies[0]["result"]["protocolVersion"], "2025-06-18")
        self.assertEqual({t["name"] for t in replies[1]["result"]["tools"]},
                         {"search_media", "get_media", "list_tags", "export_clip"})
        found = json.loads(replies[2]["result"]["content"][0]["text"])
        self.assertEqual(found["results"][0]["type"], "segment")
        self.assertTrue(replies[3]["result"]["isError"])
        self.assertEqual(replies[4]["error"]["code"], -32601)


if __name__ == "__main__":
    unittest.main(verbosity=2)
