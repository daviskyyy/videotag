# Videotag Agent 工具

让你自己（命令行）和 AI agent（Claude、Codex 等，通过 MCP）直接查询 Videotag 素材库、导出片段。

- **只读**：以只读方式打开 `~/Library/Application Support/Videotag/library.sqlite`，不写数据库，也不改动、移动原始素材。App 开着时也能用。
- **零依赖**：只用 Python 标准库，macOS 自带的 `python3`（3.9 及以上）就能运行。
- **向前兼容**：当前 schema=2 只有整条素材和标签；App 升级到 schema=3（片段、AI 描述、口播）后，这些内容会自动进入搜索，不用改这里的代码。

## 命令行

```bash
cd ~/Documents/Codex/local-media-library
python3 agent/videotag.py tags                                   # 标签树和数量
python3 agent/videotag.py search 泡奶 手部 --orientation 竖屏      # 每个词都要命中
python3 agent/videotag.py search --tag 场景/厨房 --exclude 废片 --max-duration 30
python3 agent/videotag.py get <id>
python3 agent/videotag.py export <id> --start 3 --end 9.5 --handles 0.5 --out ~/Desktop/本期素材
```

导出默认放在 `~/Movies/Videotag导出/日期/`，有 ffmpeg 就用 ffmpeg，没有就用 macOS 自带的 `avconvert`。默认不重新编码（快、无损，入点会对齐到关键帧，所以建议加 `--handles 0.5`），需要精确到帧时加 `--reencode`。已有同名文件不会被覆盖。

## 接入 Claude Code

```bash
claude mcp add videotag -- python3 ~/Documents/Codex/local-media-library/agent/videotag_mcp.py
```

## 接入 Claude 桌面 App / 其他 MCP 客户端

在 MCP 配置里添加：

```json
{
  "mcpServers": {
    "videotag": {
      "command": "python3",
      "args": ["/Users/daiyingyi/Documents/Codex/local-media-library/agent/videotag_mcp.py"]
    }
  }
}
```

提供 4 个工具：`search_media`、`get_media`、`list_tags`、`export_clip`。可以直接对 agent 说："按这份脚本，每句话从 Videotag 里找一个竖屏镜头，导出到桌面的'本期素材'文件夹。"

## 搜索规则

- 关键词按空格分开，**每个词都要命中**。会搜标签（含多级路径）、文件名，以及 schema=3 以后的片段名、AI 描述、口播文字。命中标签末级名称的结果排在最前。
- `--tag` 父标签包含子标签；`--any` 至少命中一个；`--exclude` 排除。
- 片段：只有片段**自己**的标签、名称或文字命中了至少一个条件，才会单独列出；父素材的标签用来补足其余条件。比如搜"拍嗝 卧室"能找到卧室视频里标了拍嗝的片段，但只搜"卧室"不会把这条视频的所有片段都列出来。
- 标签数量 = 带该标签的素材数 + 自身带该标签的片段数，也就是筛选后会看到的卡片数。

## 检查

```bash
python3 agent/test_agent.py
```

检查在临时目录里进行，用的是和 App 完全一致的 schema=2 建表语句，加上规划中的 schema=3 表和自造视频，不碰正式素材库。共 20 项，Python 3.9 和 3.13 下均已通过。导出相关检查需要 ffmpeg，没有时自动跳过。
