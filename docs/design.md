# 飞书妙记 Cron 守护脚本 — 设计文档

> **本文档是项目早期的设计稿，保留作为设计演化记录。**
> 实际实现中有若干调整（见 README 当前架构）：
> - IM 通知从「发自己 P2P」改为「发自建群」——飞书对自己 P2P 默认不弹通知
> - 中间产物从「三份（transcript + processed.md + html）」简化为「两份（transcript + html）」——HTML 由 Claude 直出 semantic 标签，不再走 markdown 中转
> - flock 改为 `mkdir` 原子锁 + PID stale 检查——macOS 没有 flock
> - `feishu2html.sh` 二阶段复用方案被 `meeting-render.sh` 替换——后者让 Claude 直接输出 semantic HTML body 配学术阅读风 CSS，视觉效果远好于 markdown→html 简易转换

---

## Context

需要写一个 cron 守护脚本，每天自动把新生成的飞书妙记 transcript 拉到本地、用 Claude 整理成结构化 markdown、渲染为美观 HTML，然后通过飞书 IM 通知用户。诉求来自手动维护 transcript 处理太麻烦——之前已有 `feishu2html.sh` 处理"transcript 文件 → HTML"管线（手动用法：`./feishu2html.sh input.txt output.html`），但前端"如何把 transcript 自动从飞书拉下来"和后端"处理完通知用户"两块是空的。本脚本补全这两块。

## 关键决策（已确认）

| 决策 | 选择 | 理由 |
|---|---|---|
| Transcript 来源 | 官方 `lark-cli` | OAuth + OS keychain，无 cookie 脆弱性，合规 |
| IM 通知 | `lark-cli im +messages-send` 发自己 P2P | 同一 CLI 一次 auth 既拉数据又发消息，少依赖 |
| Cron 频率 | 每天一次（9:00 AM） | 用户偏好"一天一次"批处理 |
| 首次启动 | 全部历史处理 | 用户明确选；脚本加 `MAX_PER_RUN` 限速防止首次跑爆 |
| 中间产物 | 三份都留（transcript + md + html） | 便于排查、重跑 Claude 阶段 |
| 输出位置 | `~/Dropbox/meeting/`（可配置） | 用户指定 |

## 命令骨架（已通过 lark-cli SKILL.md 核实）

```bash
# 1. 列妙记（时间范围 + 分页，时间窗最大 1 个月）
lark-cli minutes +search --start 2026-05-21 --end 2026-05-28 \
  --owner-ids me --format json --page-size 30
# → items[].token 即 minute_token；has_more + page_token 翻页

# 2. 拿妙记元信息（标题、时长、created_at —— 用于命名）
lark-cli minutes minutes get --params '{"minute_token":"<token>"}' --format json

# 3. 拉 transcript（CLI 自动落地到 ./minutes/<token>/transcript.txt）
lark-cli vc +notes --minute-tokens <token> --format json
# 顺便返回 artifacts.summary/todos/chapters/keywords（飞书 AI 产物，可选追加）

# 4. 发通知到自己 P2P
lark-cli im +messages-send --as user --user-id <self_open_id> \
  --text $'新妙记已处理\n标题：xxx\n本地：~/Dropbox/meeting/...html'
```

**关键架构简化**：vc +notes 直接给本地 transcript 文件，**不需要**额外调 `docs +fetch` 解 docx token。

## 所需 lark-cli scopes

登录时一次性勾选：

- `minutes:minutes.search:read` — 列妙记
- `minutes:minutes:readonly` — 元信息
- `minutes:minutes.artifacts:read` — AI 产物
- `minutes:minutes.transcript:export` — 导出 transcript
- `vc:note:read` — 纪要文档
- `im:message.send_as_user` + `im:message` — 用 user 身份发消息

## 文件清单

### 新建

| 路径 | 用途 |
|---|---|
| `feishu-miaoji-daily.sh` | 主脚本（bash） |
| `~/.config/feishu-miaoji/config.sh` | 用户配置（OUTPUT_DIR、SELF_OPEN_ID、MAX_PER_RUN） |
| `~/.config/feishu-miaoji/processed.txt` | state file：已处理 minute_token 列表（一行一个） |
| `~/.config/feishu-miaoji/cron.log` | 运行日志（含错误） |
| `~/.config/feishu-miaoji/.lock` | 防并发锁（flock） |

### 复用

| 路径 | 复用方式 |
|---|---|
| `script/feishu2html.sh` | 直接调用 `bash feishu2html.sh <md> <html>`，新脚本负责 cp `/tmp/processed_meeting.md` 到 `~/Dropbox/meeting/YYYYMMDD-标题.processed.md`（feishu2html.sh 写死了这个临时路径） |

### 不动

- 不修改既有的 `feishu2html.sh`、`feishu2md.sh`、`yt2html.sh`——只调用，不重构

## 主脚本数据流

```
[cron @ 9:00]
  ↓
[1] flock 防并发，trap 清理
  ↓
[2] source config.sh，读 OUTPUT_DIR / SELF_OPEN_ID / MAX_PER_RUN
  ↓
[3] 时间窗循环（首次全量按 1 个月切片倒序遍历；常规跑只查最近 7 天兜底）
    for window in 时间窗列表:
        lark-cli minutes +search --start <w_start> --end <w_end> --owner-ids me \
          --participant-ids me --format json [--page-token X]
        合并、去重、按 created_at 倒序累积 candidates
  ↓
[4] 过滤：candidates - 已处理（processed.txt）= new_tokens
    if len(new_tokens) > MAX_PER_RUN: 截断；剩余下次跑
  ↓
[5] for token in new_tokens:
      a) minutes minutes get → title, created_at
      b) vc +notes --minute-tokens $token → 自动落地 ./minutes/$token/transcript.txt
      c) 命名：YYYYMMDD = created_at 的本地日期；safe_title = title 清理特殊字符
      d) cp transcript → $OUTPUT_DIR/$YYYYMMDD-$safe_title.transcript.md
      e) bash feishu2html.sh transcript $OUTPUT_DIR/$YYYYMMDD-$safe_title.html
         （feishu2html.sh 内部跑 Claude 整理 + 渲染 HTML）
      f) cp /tmp/processed_meeting.md → $OUTPUT_DIR/$YYYYMMDD-$safe_title.processed.md
      g) echo $token >> processed.txt    # 成功才入 state
      h) lark-cli im +messages-send --as user --user-id $SELF_OPEN_ID \
           --text "新妙记已处理\n${title}\nfile://${OUTPUT_DIR}/${YYYYMMDD}-${safe_title}.html"

      任一步失败：写 cron.log，发 IM 告警，跳过该 token（不入 state，下次重试）
  ↓
[6] 退出
```

## 工程细节

**首次 baseline 全量策略**
- `minutes +search` 时间窗最大 1 个月。首次全量从今天往前按月切片：本月→上月→…直到某个月返回空。
- `MAX_PER_RUN` 默认 10。第一天最多处理 10 条，剩余下次 cron 继续。
- state file 初始为空文件触发"全量"语义。

**文件命名**
- `YYYYMMDD` 用妙记 `created_at` 的本地时区日期。
- `safe_title`：用 sed 把 `/\:*?"<>|` 替换为 `-`，多个空格压缩，trim。

**self_open_id 获取**
- 首次部署时跑：`lark-cli auth status --format json | jq -r '.user.open_id'`（或 schema 查询），写到 config.sh。

**lark-cli 工作目录控制**
- vc +notes 默认落到 `./minutes/{token}/transcript.txt`（cwd 相对）。
- 脚本开头 `cd "$(mktemp -d)"`，结束 trap 清理临时目录。最终 transcript 是 cp 到 `$OUTPUT_DIR` 的，临时目录不需要保留。

**config.sh 模板**

```bash
# ~/.config/feishu-miaoji/config.sh
OUTPUT_DIR="$HOME/Dropbox/meeting"
SELF_OPEN_ID="ou_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
MAX_PER_RUN=10
BACKFILL=true   # 首次全量；处理完所有历史后改为 false
```

**Crontab 行**

```cron
0 9 * * * /path/to/feishu-miaoji-daily.sh >> ~/.config/feishu-miaoji/cron.log 2>&1
```

## 一次性前置准备步骤

脚本里在 `main` 顶部加 sanity check，缺哪一步报清楚提示。手动准备清单：

1. 装 lark-cli：`npx @larksuite/cli@latest install`
2. 飞书开放平台 [open.feishu.cn](https://open.feishu.cn) → 创建自建应用 → 拿 app_id/app_secret → 后台勾选上面列的全部 scopes
3. `lark-cli config init`（输入 app_id/app_secret）
4. `lark-cli auth login --recommend`（OAuth 授权）
5. `lark-cli auth status` 确认登录
6. 取 self open_id 写入 config.sh
7. `mkdir -p ~/Dropbox/meeting ~/.config/feishu-miaoji`
8. 手动跑一次脚本 `bash feishu-miaoji-daily.sh`，确认产物 + IM 通知都正常
9. 加 crontab

## 验证

```bash
# 干跑：只列出会处理什么，不实际处理
DRY_RUN=1 bash feishu-miaoji-daily.sh

# 单条手动验证（绕过 cron）
bash feishu-miaoji-daily.sh

# 验证产物
ls -la ~/Dropbox/meeting/
# 应有三份：YYYYMMDD-xxx.transcript.md / .processed.md / .html

# 验证 IM 通知到达（看飞书手机端「与我」会话）

# 验证 state file 有更新
cat ~/.config/feishu-miaoji/processed.txt

# 重跑应跳过（确认去重生效）
bash feishu-miaoji-daily.sh
# 期望日志输出 "0 new minutes"
```

## 风险与已知限制

| 风险 | 缓解 |
|---|---|
| 首次全量处理会消耗大量 Claude credits | `MAX_PER_RUN=10` 每天上限，分多天消化 |
| lark-cli OAuth token 过期（一般 30 天） | 失败时 IM 告警提示用户跑 `lark-cli auth login` |
| 妙记标题含特殊字符破坏文件名 | safe_title 清洗 |
| 同时跑两次脚本竞争 state file | flock 互斥锁 |
| 飞书 API 限流 5 req/s | 串行处理 + 每条间 `sleep 1` 兜底 |
| feishu2html.sh 写死 `/tmp/processed_meeting.md` | 单条串行处理，不并发；调完立即 cp 出来 |

## 后续可选增强（不在本次范围）

- 利用 `vc +notes` 返回的 `artifacts.summary/todos/keywords` 在 HTML 里加"飞书 AI 原生总结"板块
- 把 HTML 上传到私有服务器方便手机看
- 按项目前缀自动归类到子目录
