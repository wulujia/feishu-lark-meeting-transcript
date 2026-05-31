# 部署 Cheatsheet

一次性部署清单。完成后 cron 每天 9 点自动把新妙记拉下来 → Claude 整理 → 学术阅读风 HTML → 飞书 IM 通知。

## 0. 依赖

```bash
brew install jq                              # JSON 处理
npx @larksuite/cli@latest install            # 官方飞书 CLI
command -v claude                            # Claude Code CLI
```

## 1. 飞书自建应用

1. [open.feishu.cn](https://open.feishu.cn) → 开发者后台 → 创建企业自建应用
2. 应用名随意（如 `Miaoji-Daemon`），不需要发布给企业其他人
3. 应用详情 → 权限管理 → 开通以下 8 个 scope：

   ```
   minutes:minutes.search:read       # 列妙记
   minutes:minutes:readonly          # 元信息
   minutes:minutes.artifacts:read    # AI 产物
   minutes:minutes.transcript:export # 导出 transcript
   vc:note:read                      # 纪要文档
   im:message.send_as_user           # 以你身份发消息
   im:message                        # 通用消息权限
   im:chat:read                      # 列群（找通知群 chat_id 用）
   ```

4. 安全设置 → 重定向 URL 加 `http://localhost:3000/callback`

## 2. lark-cli 配置和登录

```bash
# 一键配置 + 绑定应用（会输出授权链接，浏览器扫码完成）
lark-cli config init --new

# OAuth 授权（再次扫码确认 scope）
lark-cli auth login --scope "minutes:minutes.search:read minutes:minutes:readonly minutes:minutes.artifacts:read minutes:minutes.transcript:export vc:note:read im:message.send_as_user im:message im:chat:read"

# 验证
lark-cli auth status
```

## 3. 建通知群 + 拿 chat_id

飞书新建一个一人群（如「自言自语」），目的是接收每日妙记处理通知（"我自己"P2P 不弹通知，群消息会弹）。

```bash
# 列群找新群的 chat_id
lark-cli im +chat-list --as user --format json | \
  jq -r '.data.chats[] | "\(.chat_id)  \(.name)"'
```

## 4. 写配置文件

```bash
mkdir -p ~/.config/feishu-miaoji ~/Dropbox/meeting
cp config.sh.example ~/.config/feishu-miaoji/config.sh
nvim ~/.config/feishu-miaoji/config.sh
# 把 NOTIFY_TARGET 改成步骤 3 拿到的 chat_id
```

## 5. 试跑

```bash
# 单条试跑（最近 7 天找 1 条处理）
BACKFILL=false MAX_PER_RUN=1 bash feishu-miaoji-daily.sh

# 验证产物
ls -la ~/Dropbox/meeting/                # 期望: YYYYMMDD-标题.{transcript.md, html}
cat ~/.config/feishu-miaoji/processed.txt   # 已处理 token
tail ~/.config/feishu-miaoji/cron.log       # 运行日志

# 检查飞书群是否收到「妙记已整理」通知
```

## 6. 批量回填历史

如果你有大量历史妙记，用 detach 后台脚本一次性跑完（脱离当前 shell session，不会被中断杀掉）：

```bash
# detach 启动，~1-2 小时跑完几十条
nohup ./feishu-miaoji-backfill.sh </dev/null >/dev/null 2>&1 & disown

# 监控进度
tail -f ~/.config/feishu-miaoji/backfill.log
ls ~/Dropbox/meeting/*.html | wc -l
```

跑完后会自动发飞书通知。

## 7. 关掉 BACKFILL + 加 cron

历史处理完毕后改成增量模式：

```bash
nvim ~/.config/feishu-miaoji/config.sh
# BACKFILL=false
```

加 crontab：

```bash
crontab -e
```

```cron
0 9 * * * /absolute/path/to/feishu-miaoji-daily.sh
```

> 脚本内部已写日志，crontab 不需要 `>> log` 重定向。

## 故障排查

| 症状 | 检查 |
|---|---|
| cron 没跑 | macOS 可能需要给 cron「完整磁盘访问」：系统设置 → 隐私 → 完整磁盘访问 → 加 `/usr/sbin/cron` |
| lark-cli 报未登录 | OAuth token 约 30 天过期，重新跑 `lark-cli auth login --scope "..."` |
| 收不到 IM 通知 | 确认 `NOTIFY_TARGET` 是 `oc_` 开头的群 chat_id 而不是 `ou_` 的 P2P；查 cron.log 看 lark-cli 错误 |
| transcript 拿不到 | 妙记可能还没生成完（飞书 AI 处理需要时间），下次 cron 会重试 |
| 重复处理同一条 | 检查 `processed.txt` 写权限 |
| 锁残留导致脚本不跑 | `rm -rf ~/.config/feishu-miaoji/.lock.d`，PID stale 检查也会自动清 |

## 文件位置一览

| 文件 | 位置 |
|---|---|
| 主脚本 | `feishu-miaoji-daily.sh`（仓库根） |
| HTML 渲染器 | `meeting-render.sh`（仓库根） |
| 批量回填器 | `feishu-miaoji-backfill.sh`（仓库根） |
| 配置 | `~/.config/feishu-miaoji/config.sh` |
| state | `~/.config/feishu-miaoji/processed.txt` |
| 日志 | `~/.config/feishu-miaoji/cron.log`、`backfill.log` |
| 互斥锁 | `~/.config/feishu-miaoji/.lock.d/` |
| 产物 | `$OUTPUT_DIR`（默认 `~/Dropbox/meeting/`） |
