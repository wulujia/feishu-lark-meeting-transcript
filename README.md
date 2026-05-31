# feishu-lark-meeting-transcript

> 每天自动把飞书妙记会议录音转成结构化、好读的 HTML 笔记。

一个 cron 守护脚本：扫描你的飞书妙记 → 拉 transcript → Claude 整理成 semantic HTML（含案例 / 决议 / 行动项分块）→ 学术阅读风渲染 → 飞书 IM 推送结果到你的群。所有产物（transcript 原文 + HTML）落地本地，离线可读、可搜索、可归档。

适用人群：飞书重度用户 / 知识工作者 / 想把会议录音自动归档为可读资产的人。

![status](https://img.shields.io/badge/status-stable-green) ![platform](https://img.shields.io/badge/platform-macOS-blue) ![license](https://img.shields.io/badge/license-MIT-lightgrey)

---

## 核心特性

- **官方 lark-cli 集成**：OAuth + OS Keychain 存 token，无 cookie 脆弱性，合规
- **Semantic HTML 输出**：Claude 直出语义化 HTML body（章节、案例 card、决议/行动/警告 callout、参会人 chip），不走 markdown 中转——表格、分隔线、callout 都能正确渲染
- **学术阅读风设计**：Noto Serif SC 标题 + Noto Sans SC 正文 + JetBrains Mono 元信息标签，单栏 720px，章节有节奏感
- **断点续传**：state file 记录已处理 token，任何中断重启自动从未处理处续跑，不重复
- **批量回填模式**：首次全量处理历史时，按月切片回溯 24 个月，detach 后台跑不依赖 shell session
- **飞书 IM 通知**：处理完发到你指定的群（一人群亦可），消息含路径方便点开
- **失败自动重试**：单条失败不入 state，下次 cron 自动重试，并发飞书告警

## 架构

```
cron @ 9:00
   ↓
lark-cli minutes +search     ← 扫最近 7 天妙记（BACKFILL 模式扫 24 个月）
   ↓
比对 processed.txt           ← 去重已处理 token
   ↓
lark-cli vc +notes           ← 拉 transcript + 元信息（标题、create_time、AI summary/todos/keywords）
   ↓
meeting-render.sh
   ├─ claude -p             ← 整理成 semantic HTML body
   └─ 包装 学术阅读风 CSS    ← 最终 HTML
   ↓
lark-cli im +messages-send   ← 发飞书群通知
   ↓
追加 token 到 processed.txt  ← 成功才入 state
```

## 文件结构

```
feishu-lark-meeting-transcript/
├── feishu-miaoji-daily.sh       # cron 主脚本，扫 + 拉 + 渲染 + 通知
├── meeting-render.sh             # HTML 渲染器（Claude + CSS 模板）
├── feishu-miaoji-backfill.sh     # 批量回填外循环（detach 后台跑）
├── config.sh.example             # 配置模板，复制到 ~/.config/feishu-miaoji/config.sh 后填写
├── docs/
│   ├── deploy.md                 # 部署 cheatsheet（7 步）
│   └── design.md                 # 设计文档（设计过程记录）
└── README.md
```

运行时文件（在 `.gitignore` 里，不进仓库）：
- `~/.config/feishu-miaoji/config.sh` — 你的 NOTIFY_TARGET、OUTPUT_DIR 等
- `~/.config/feishu-miaoji/processed.txt` — 已处理 minute_token 列表
- `~/.config/feishu-miaoji/cron.log` / `backfill.log` — 日志
- `~/.config/feishu-miaoji/.lock.d/` — 互斥锁（mkdir 原子 + PID stale 检查）
- `$OUTPUT_DIR/YYYYMMDD-{标题}.{transcript.md,html}` — 两份产物

## 快速开始

详细 7 步部署见 [docs/deploy.md](docs/deploy.md)。摘要：

```bash
# 0. 依赖
brew install jq
npx @larksuite/cli@latest install

# 1. 飞书自建应用 + 8 个 scope（见 deploy.md 列表）

# 2. lark-cli 配置 + 登录
lark-cli config init --new
lark-cli auth login --scope "minutes:minutes.search:read ..."

# 3. 建飞书一人群"自言自语"，找它的 chat_id
lark-cli im +chat-list --as user --format json | jq '.data.chats[] | {chat_id, name}'

# 4. 配置文件
mkdir -p ~/.config/feishu-miaoji ~/Dropbox/meeting
cp config.sh.example ~/.config/feishu-miaoji/config.sh
nvim ~/.config/feishu-miaoji/config.sh   # 填 NOTIFY_TARGET = oc_xxx

# 5. 试跑
BACKFILL=false MAX_PER_RUN=1 bash feishu-miaoji-daily.sh

# 6. 首次回填历史
nohup ./feishu-miaoji-backfill.sh </dev/null >/dev/null 2>&1 & disown

# 7. 加 crontab
crontab -e
# 0 9 * * * /absolute/path/to/feishu-miaoji-daily.sh
```

## 三个脚本的分工

### `feishu-miaoji-daily.sh`

cron 主入口。一次执行：
- 读 `config.sh` + 拿 lock
- 用 lark-cli 扫候选妙记（BACKFILL=true 扫 24 个月，false 只扫最近 7 天）
- 跟 state file 去重
- 限 `MAX_PER_RUN` 条
- 逐条调 `vc +notes` 拉 transcript → 调 `meeting-render.sh` 生成 HTML → 发 IM 通知 → 入 state

环境变量覆盖 config（便于 debug）：
```bash
BACKFILL=false MAX_PER_RUN=1 bash feishu-miaoji-daily.sh
```

### `meeting-render.sh`

独立的 HTML 渲染器，daily 调用：
- 输入：transcript 文件 + 标题 + 创建时间
- 调 Claude 一次，让 LLM 直接输出带 `.intro-card / .section / .case / .callout-{decision,action,warn} / .quote-key` 等 semantic 类的 HTML body
- 模板层固定输出 `<h1 class="page-title">` + `<div class="page-subtitle">`，不靠 Claude（避免漏标题）
- 包装到固定的学术阅读风 CSS template
- 输出：单文件自包含 HTML（嵌入 CSS，不依赖外部资源除字体）

也可独立调用：
```bash
bash meeting-render.sh input.txt output.html "会议标题" "2026-05-27 11:05"
```

### `feishu-miaoji-backfill.sh`

批量回填外循环。首次部署或大量历史一次性消化用：
- 反复调用 daily 直到 "0 new minutes"
- 累计统计（共 N 条、X 批、耗时 Y 分钟）
- 完成后发飞书通知
- 设计上要 detach 启动（`nohup ... & disown`），让进程脱离启动 shell，session 重启也不被杀

## 设计决策

详见 [docs/design.md](docs/design.md)。几个值得提的：

- **为什么不用飞书开放平台 minutes API 直接拿 transcript**：开放平台 API 只返回妙记元数据，不返回 transcript 文本。能拿 transcript 的只有妙记网页/客户端的"导出"接口，这条路是 cookie-based 内部 API（脆弱、违 ToS）。lark-cli 的 `vc +notes --minute-tokens` 是飞书官方包装出来的合规通道，背后 4 个 scope 联合授权才能拿到 transcript。
- **为什么不用 Anthropic API 而用 Claude Code CLI**：复用 Luca 已有的 Claude Code 订阅。如果你想换成 Anthropic API，改 `meeting-render.sh` 里那一处 `claude -p` 调用即可。
- **为什么 IM 通知发群不发自己 P2P**：飞书默认对"自己 P2P"会话不弹通知（设计上认为是"备忘"），发到群（哪怕一人群）才会弹。
- **为什么用 `mkdir` 锁不用 `flock`**：macOS 没有 flock。mkdir 是原子操作，搭配 PID stale 检查（持有进程死了自动清锁）跨平台稳定。
- **为什么 backfill 必须 detach**：Claude Code 的 background task 绑定 session 生命周期，session 重启会被 SIGHUP 杀；`nohup ... & disown` 让进程 inherit 屏蔽 SIGHUP，能撑过 session 重启。

## 安全 & 隐私

- `config.sh` 含 `NOTIFY_TARGET`（飞书 chat_id），属于个人配置，**不要 commit**（已加 .gitignore）
- 妙记 transcript 和 HTML 含会议内容，**不要 commit**（`output/` / `meeting/` 在 .gitignore）
- lark-cli token 存在 macOS Keychain，不在文件系统里
- 飞书应用是企业内自建应用，作用域局限到你自己的妙记和 IM

## 已知限制

- **macOS only**：用到 `date -v`、Keychain 等 BSD/macOS 特有特性。Linux 移植要改时间窗生成函数和锁机制。
- **依赖 Claude Code 订阅**：每条妙记一次 Claude 调用，长文档单次可能要 1-3 分钟、几毛钱。100 条历史几十块。
- **lark-cli token 30 天过期**：到期需手动重登 `lark-cli auth login --scope ...`，脚本会失败但有 IM 告警提示。
- **批量回填进程隔离脆弱**：nohup 能挡 SIGHUP 但挡不住 SIGKILL；如果你的环境进程被强杀，剩余条目下次 cron 自然消化。

## License

MIT — 见 [LICENSE](LICENSE)。
