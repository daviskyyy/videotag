# Videotag：给 Claude Code 的项目说明

macOS 原生素材库 App（SwiftUI/AppKit/AVFoundation/SQLite），用户是小红书视频博主，没有开发经验，用中文沟通，按"能体验到的效果"推进。

## 先读
1. **[接手实现计划.md](接手实现计划.md)**：当前目标、阶段（A0 → A1 片段 → B AI 建议 → C Agent）、schema=3 的表结构、每阶段的检查和验收。**与旧文档冲突时以它为准。**
2. [新对话交接.md](新对话交接.md)、[核心文件索引.md](核心文件索引.md)：现有代码结构和第 1–5 项的历史状态。
3. [产品定义.md](产品定义.md)：已确认的交互规则。其中"暂缓片段级标签 / AI / Agent"三条已由接手计划取代。

## 构建与检查
- 构建：`zsh app/build.sh`（Xcode 26.6，Apple Silicon，macOS 15+）。产物在 `~/Library/Caches/Videotag/Build/Videotag.app`，安装要更新 `/Applications/Videotag.app` 并核对签名、程序、Info.plist、图标的哈希。不强制退出正在运行的旧进程。
- Swift 检查：`app/Tools/test-*.sh`；新增的源文件要同时加进 `app/test.sh` 和对应测试脚本的编译列表。
- Agent 工具：`python3 agent/test_agent.py`（共 20 项，只用临时库）。改 schema 时，测试里的 `SCHEMA_V3_EXTRA` 和接手计划 3.1 的 SQL 要一起改。
- `.gitignore` 是白名单：新增需要提交的文件，记得加进白名单。

## 不能碰的规则
- 原素材保持原名原位：不复制、不移动、不改名。覆盖前先生成并验证，失败要保护原片。
- 不重置、不清空正式库（`~/Library/Application Support/Videotag/`）。改 schema 前先 `VACUUM INTO` 备份，迁移失败完整回滚。
- 测试只用临时库和自造视频（ffmpeg `testsrc2`）或用户授权的副本，不扫描个人素材。
- 不主动操作 App 界面、浏览器或截图；GUI 由用户验收，程序检查不能冒充 GUI 验收。
- 每个阶段检查通过后，提交并推送到私有仓库 `https://github.com/daviskyyy/videotag`。不公开，不上传媒体、数据库、缓存、凭据、构建产物或参考研究。
- API Key 只存钥匙串。云端 AI 默认关闭，只上传低分辨率截图。

## 工作方式
每个阶段内部连续推进（读代码 → 实现 → 检查 → 构建安装 → 提交），阶段结束时告诉用户"可以体验什么、怎么体验"，然后停下来收反馈。交接文档只更新"当前停点 + 下一步"。
