#!/usr/bin/env bash
# 批量回填外循环 —— detach 后独立运行（不依赖启动 shell session）
# 跑直到 daily 报 "0 new minutes"，完成后发飞书通知
#
# 启动方式（detach，能撑过 shell 重启）：
#   nohup ./feishu-miaoji-backfill.sh </dev/null >/dev/null 2>&1 & disown

set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.npm-global/bin:$HOME/.local/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DAILY="$SCRIPT_DIR/feishu-miaoji-daily.sh"
CONFIG_FILE="$HOME/.config/feishu-miaoji/config.sh"
LOG="$HOME/.config/feishu-miaoji/backfill.log"

# 复用 daily 的 config（拿 NOTIFY_TARGET 发完成通知）
if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "ERROR: 缺少 ${CONFIG_FILE}，请先按 docs/deploy.md 部署" >&2
    exit 1
fi
# shellcheck source=/dev/null
source "$CONFIG_FILE"
NOTIFY_TARGET="${NOTIFY_TARGET:-${SELF_OPEN_ID:-}}"

# 发完成通知（自动判断 user/chat）
send_notification() {
    local text="$1"
    [[ -n "$NOTIFY_TARGET" ]] || return 0
    local flag
    if [[ "$NOTIFY_TARGET" == oc_* ]]; then
        flag=--chat-id
    else
        flag=--user-id
    fi
    lark-cli im +messages-send --as user "$flag" "$NOTIFY_TARGET" \
        --text "$text" >/dev/null 2>&1 || true
}

printf '\n========= Detached resume %s (PID %d) =========\n' \
    "$(date '+%Y-%m-%d %H:%M:%S')" "$$" >> "$LOG"

N=0
TOTAL_OK=0
TOTAL_FAIL=0
START=$(date +%s)
while true; do
    N=$((N+1))
    printf '\n=== batch #%d start %s ===\n' "$N" "$(date '+%H:%M:%S')" >> "$LOG"
    out=$(BACKFILL=true MAX_PER_RUN=10 bash "$DAILY" 2>&1)
    echo "$out" | tail -20 >> "$LOG"
    ok_n=$(echo "$out" | grep -oE 'ok=[0-9]+' | tail -1 | sed 's/ok=//')
    fail_n=$(echo "$out" | grep -oE 'fail=[0-9]+' | tail -1 | sed 's/fail=//')
    TOTAL_OK=$((TOTAL_OK + ${ok_n:-0}))
    TOTAL_FAIL=$((TOTAL_FAIL + ${fail_n:-0}))
    if echo "$out" | grep -qE "0 new minutes|时间窗内 0 条妙记"; then
        ELAPSED=$(($(date +%s) - START))
        MSG="全部历史妙记处理完毕
本轮新处理 $TOTAL_OK 条，失败 $TOTAL_FAIL 条
分 $N 批，耗时 $((ELAPSED / 60)) 分 $((ELAPSED % 60)) 秒"
        printf '\n===== ALL DONE =====\n%s\n' "$MSG" >> "$LOG"
        send_notification "$MSG"
        break
    fi
    sleep 3
done
