#!/usr/bin/env bash
# 飞书妙记每日 cron 守护脚本
# 扫新妙记 → 拉 transcript → Claude 整理 → 美观 HTML → 飞书 IM 通知
# 用法（cron）: 0 9 * * * /path/to/feishu-miaoji-daily.sh >> ~/.config/feishu-miaoji/cron.log 2>&1

set -euo pipefail

# cron 环境下 PATH 极简，手动补齐 Homebrew、npm global、Claude CLI 常见路径
export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.npm-global/bin:$HOME/.local/bin:$PATH"

# === 路径常量 ===
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="$HOME/.config/feishu-miaoji"
CONFIG_FILE="$CONFIG_DIR/config.sh"
STATE_FILE="$CONFIG_DIR/processed.txt"
# Failed tokens: retried every run, so they do not drop out of the 7-day window
FAILED_FILE="$CONFIG_DIR/failed.txt"
LOG_FILE="$CONFIG_DIR/cron.log"
LOCK_DIR="$CONFIG_DIR/.lock.d"
MEETING_RENDER="$SCRIPT_DIR/meeting-render.sh"

# === 日志 ===
log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" | tee -a "$LOG_FILE" >&2
}
err() { log "ERROR: $1"; }

# === Sanity checks ===
sanity_check() {
    local missing=0
    for bin in lark-cli jq claude; do
        if ! command -v "$bin" >/dev/null 2>&1; then
            err "缺少依赖: $bin"
            missing=1
        fi
    done
    [[ -f "$MEETING_RENDER" ]] || { err "找不到 $MEETING_RENDER"; missing=1; }
    [[ $missing -eq 0 ]] || exit 1

    if ! lark-cli auth status >/dev/null 2>&1; then
        err "lark-cli 未登录。请运行: lark-cli auth login --recommend"
        notify_failure_raw "lark-cli 未登录" "请运行 lark-cli auth login --recommend 后重试"
        exit 1
    fi

    mkdir -p "$CONFIG_DIR"
    if [[ ! -f "$CONFIG_FILE" ]]; then
        err "缺少 ${CONFIG_FILE}，请参考 $SCRIPT_DIR/feishu-miaoji-config.sh.example 创建"
        exit 1
    fi
    # 环境变量优先于 config.sh，便于 debug：
    #   BACKFILL=false MAX_PER_RUN=1 ./feishu-miaoji-daily.sh
    local _env_backfill="${BACKFILL:-}" _env_max="${MAX_PER_RUN:-}"
    # shellcheck source=/dev/null
    source "$CONFIG_FILE"
    [[ -n "$_env_backfill" ]] && BACKFILL="$_env_backfill"
    [[ -n "$_env_max" ]] && MAX_PER_RUN="$_env_max"

    [[ -n "${OUTPUT_DIR:-}" ]] || { err "config.sh 缺少 OUTPUT_DIR"; exit 1; }
    [[ -n "${SELF_OPEN_ID:-}" ]] || { err "config.sh 缺少 SELF_OPEN_ID"; exit 1; }
    MAX_PER_RUN="${MAX_PER_RUN:-10}"
    BACKFILL="${BACKFILL:-false}"

    mkdir -p "$OUTPUT_DIR"
    touch "$STATE_FILE" "$FAILED_FILE"
}

# === 时间窗口生成（每行 "start end"，YYYY-MM-DD 格式） ===
# 飞书 minutes +search 单次最大 1 个月，BACKFILL 模式按月切片回溯 24 个月
gen_time_windows() {
    if [[ "$BACKFILL" == "true" ]]; then
        local i
        for i in $(seq 0 23); do
            local end start
            end=$(date -v-"${i}"m '+%Y-%m-%d')
            start=$(date -v-"$((i + 1))"m -v+1d '+%Y-%m-%d')
            printf '%s %s\n' "$start" "$end"
        done
    else
        local start end
        start=$(date -v-7d '+%Y-%m-%d')
        end=$(date '+%Y-%m-%d')
        printf '%s %s\n' "$start" "$end"
    fi
}

# === 拉所有候选妙记 token（一行一个，去重交给调用方） ===
# 实际响应结构：.data.items[].token，title/create_time 字段不在 search 里，要后面 minutes get 拿
fetch_candidates() {
    while IFS=' ' read -r start end; do
        log "扫描 $start ~ $end"
        local page_token=""
        while true; do
            local args=(--start "$start" --end "$end" --owner-ids me --format json --page-size 30)
            [[ -n "$page_token" ]] && args+=(--page-token "$page_token")

            local resp
            # Strip raw control chars: some titles contain them and jq rejects the JSON
            if ! resp=$(lark-cli minutes +search "${args[@]}" 2>>"$LOG_FILE" | tr -d '\000-\037'); then
                err "minutes +search 失败: $start ~ $end"
                break
            fi

            echo "$resp" | jq -r '.data.items[]?.token // empty' 2>/dev/null || true

            local has_more page
            has_more=$(echo "$resp" | jq -r '.data.has_more // false')
            page=$(echo "$resp" | jq -r '.data.page_token // ""')
            [[ "$has_more" != "true" || -z "$page" ]] && break
            page_token="$page"
            sleep 1
        done
        sleep 1
    done < <(gen_time_windows)
}

# === 文件命名：safe_title 清理特殊字符 ===
safe_title_of() {
    printf '%s' "$1" | sed 's/[\/\\:*?"<>|]/-/g; s/  */ /g; s/^ *//; s/ *$//'
}

# === created_at → YYYYMMDD（兼容毫秒戳和 "YYYY-MM-DD HH:MM" 字符串） ===
ymd_of() {
    local ts="$1"
    if [[ "$ts" =~ ^[0-9]+$ ]]; then
        [[ ${#ts} -gt 10 ]] && ts=$((ts / 1000))
        date -r "$ts" '+%Y%m%d'
    elif [[ "$ts" =~ ^([0-9]{4})-([0-9]{2})-([0-9]{2}) ]]; then
        echo "${BASH_REMATCH[1]}${BASH_REMATCH[2]}${BASH_REMATCH[3]}"
    else
        date '+%Y%m%d'
    fi
}

# === 处理单条妙记 ===
process_one() {
    local token="$1"

    # vc +notes 一次拿 metadata（title + create_time）+ 落地 transcript 到 ./minutes/<token>/transcript.txt
    # progress 行在 stderr，stdout 是纯 JSON
    local resp
    if ! resp=$(lark-cli vc +notes --minute-tokens "$token" --format json 2>>"$LOG_FILE"); then
        err "vc +notes 失败 $token"
        notify_failure_raw "妙记处理失败: $token" "vc +notes 失败"
        return 1
    fi

    local title created_at src
    title=$(jq -r '.data.notes[0].title // "untitled"' <<< "$resp")
    created_at=$(jq -r '.data.notes[0].create_time // ""' <<< "$resp")
    src=$(jq -r '.data.notes[0].artifacts.transcript_file // ""' <<< "$resp")

    log "处理 $token: $title"

    if [[ -z "$src" || ! -f "$src" ]]; then
        err "transcript 未生成: $src"
        notify_failure "$title" "transcript 文件未生成"
        return 1
    fi

    local ymd safe base transcript_md html
    ymd=$(ymd_of "$created_at")
    safe=$(safe_title_of "$title")
    base="$OUTPUT_DIR/${ymd}-${safe}"
    transcript_md="${base}.transcript.md"
    html="${base}.html"

    cp "$src" "$transcript_md"

    # 调 meeting-render.sh：Claude 直接输出 semantic HTML body + 学术阅读风 CSS
    # </dev/null: claude -p reads stdin and would eat the remaining tokens of the batch loop
    if ! bash "$MEETING_RENDER" "$transcript_md" "$html" "$title" "$created_at" </dev/null 2>>"$LOG_FILE"; then
        err "meeting-render.sh 失败 $token"
        notify_failure "$title" "Claude 处理或 HTML 渲染失败"
        return 1
    fi

    # 成功才入 state
    echo "$token" >> "$STATE_FILE"

    notify_success "$title" "$html"
    log "完成 $token"
    return 0
}

# === IM 通知：成功 ===
# 想换文案直接改 build_success_message 里的 printf。
# 可用变量: $title（妙记标题）、$html_path（纯绝对路径，不带 file://，便于长按复制）
build_success_message() {
    local title="$1"
    local html_path="$2"
    # 飞书 IM 不允许 file:// 链接，且把含空格的 URL 切断；用纯路径让 Luca 长按复制
    # 复制后可：粘贴到 Finder 的「前往文件夹」(cmd+shift+G)，或在终端 `open '<粘贴>'`
    printf '妙记已整理 · %s\n%s\n' "$title" "$html_path"
}

# 根据 NOTIFY_TARGET 前缀自动选 --user-id 或 --chat-id
# - ou_xxx → 用户 P2P（飞书"我自己"会话不弹通知，仅静默归档）
# - oc_xxx → 群消息（弹通知）
notify_send() {
    local text="$1"
    local target="${NOTIFY_TARGET:-$SELF_OPEN_ID}"  # 向后兼容旧 SELF_OPEN_ID
    local flag
    if [[ "$target" == oc_* ]]; then
        flag=--chat-id
    else
        flag=--user-id
    fi
    lark-cli im +messages-send --as user "$flag" "$target" --text "$text" \
        >/dev/null 2>>"$LOG_FILE"
}

notify_success() {
    local title="$1"
    local html_path="$2"
    local text
    text=$(build_success_message "$title" "$html_path")
    notify_send "$text" || err "IM 通知发送失败: $title"
}

# === IM 通知：失败（极简固定模板，不需要 Luca 写） ===
notify_failure() {
    local title="$1"
    local reason="$2"
    notify_failure_raw "妙记处理失败: $title" "原因: $reason"$'\n'"日志: $LOG_FILE"
}

notify_failure_raw() {
    local subject="$1"
    local detail="$2"
    # 用 ⚠️ 区分告警和成功（emoji 唯一例外：用户能一眼看出是告警）
    [[ -n "${SELF_OPEN_ID:-}${NOTIFY_TARGET:-}" ]] || return 0
    notify_send $'⚠️ '"$subject"$'\n'"$detail" 2>/dev/null || true
}

# === 主流程 ===
main() {
    sanity_check
    log "===== 开始 (BACKFILL=$BACKFILL, MAX_PER_RUN=$MAX_PER_RUN) ====="

    # 1. 拉所有候选 token（去重；search 顺序已是按时间倒序，跨时间窗保序）
    local all_tokens
    all_tokens=$( { fetch_candidates; cat "$FAILED_FILE"; } | awk '!seen[$0]++' || true)
    if [[ -z "$all_tokens" ]]; then
        log "时间窗内 0 条妙记"
        return
    fi

    # 2. 过滤已处理
    local new_tokens
    new_tokens=$(while IFS= read -r tok; do
        [[ -z "$tok" ]] && continue
        grep -Fxq "$tok" "$STATE_FILE" || printf '%s\n' "$tok"
    done <<< "$all_tokens")

    local total
    total=$(printf '%s' "$new_tokens" | grep -c '^' 2>/dev/null || true)
    total=${total:-0}

    if [[ "$total" -eq 0 ]]; then
        log "0 new minutes"
        return
    fi
    log "发现 $total 条新妙记（处理上限 ${MAX_PER_RUN}）"

    # 3. 截到 MAX_PER_RUN（保持时间倒序：最新优先）
    local batch
    batch=$(printf '%s\n' "$new_tokens" | head -n "$MAX_PER_RUN")

    # 4. 切到临时 cwd（vc +notes 落到 ./minutes/<token>/ 相对路径）
    # TMPDIR_RUN 设为全局，让 EXIT trap 能引用
    TMPDIR_RUN=$(mktemp -d)
    cd "$TMPDIR_RUN"

    local ok=0 fail=0
    while IFS= read -r tok; do
        [[ -z "$tok" ]] && continue
        if process_one "$tok"; then
            ok=$((ok + 1))
        else
            fail=$((fail + 1))
            grep -Fxq "$tok" "$FAILED_FILE" || echo "$tok" >> "$FAILED_FILE"
        fi
        sleep 1
    done <<< "$batch"

    log "完成 ok=$ok fail=$fail"
}

# === 互斥锁（macOS 没有 flock；用 mkdir 原子操作 + PID stale 检查） ===
acquire_lock() {
    mkdir -p "$CONFIG_DIR"
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        echo $$ > "$LOCK_DIR/pid"
        return 0
    fi
    # 锁存在：检查持有进程是否还活着
    local old_pid
    old_pid=$(cat "$LOCK_DIR/pid" 2>/dev/null || echo "")
    if [[ -n "$old_pid" ]] && kill -0 "$old_pid" 2>/dev/null; then
        echo "feishu-miaoji-daily.sh 已在运行（PID ${old_pid}）" >&2
        return 1
    fi
    # stale lock：上次跑挂了没清锁，强制清掉
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR" || return 1
    echo $$ > "$LOCK_DIR/pid"
    return 0
}

acquire_lock || exit 1
# 统一清理：锁 + 临时目录（用兜底参数避免 set -u 报未绑定）
trap 'rm -rf "${LOCK_DIR:-/dev/null/__nope__}" "${TMPDIR_RUN:-/dev/null/__nope__}"' EXIT

main "$@"
