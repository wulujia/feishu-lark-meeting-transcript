#!/usr/bin/env bash
# 飞书妙记 transcript → 学术阅读风 HTML
# 用法: ./meeting-render.sh <transcript.txt> <output.html> [title] [created_at]
#
# 跟旧 feishu2html.sh 的关键区别：
# - Claude 直接输出语义化 HTML body（跳过 markdown 中转，表格/分隔线/callout 都能正确出）
# - 完整学术阅读风 CSS：单栏长形 + 衬线标题 + 章节节奏感 + 案例/决议/行动项各自有视觉容器

set -euo pipefail

INPUT_FILE="${1:-}"
OUTPUT_FILE="${2:-meeting.html}"
TITLE="${3:-会议纪要}"
CREATED_AT="${4:-}"

if [[ -z "$INPUT_FILE" || ! -f "$INPUT_FILE" ]]; then
    echo "用法: $0 <transcript.txt> <output.html> [title] [created_at]" >&2
    exit 1
fi

TRANSCRIPT=$(cat "$INPUT_FILE")

# === Claude 整理：直接输出语义化 HTML body ===
# 关键设计：限定可用的 class 集合，Claude 只能从这个集合选，不会发明野标签
# 输出**只是 body 内容**，不带 <html>/<head>/<body> 包装
# claude 调用失败时把真实错误写进 stderr（→ cron.log）。cron 环境常见：未登录，
# claude 凭据在 macOS Keychain 中，cron 独立 session 读不到 → "Not logged in"。
CLAUDE_ERR="$(mktemp)"
if ! BODY=$(claude -p "你是资深会议纪要编辑。把下面的飞书妙记 transcript 整理成结构清晰的 HTML body（**不要** <html>/<head>/<body>/<style> 包装，只输出 body 内的内容）。

## 输出要求

1. **不要输出 <h1> 大标题**——页面标题由模板自动加，你只输出正文
2. 顶部输出一个 .intro-card 卡片，**严格按以下结构**：
   <div class=\"intro-card\">
     <p class=\"lead\">一句话主题摘要（围绕什么展开、得出什么）</p>
     <div class=\"meta\">
       <span class=\"meta-tag\"><span class=\"k\">时间</span><span class=\"v\">2026-05-27 11:05</span></span>
       <span class=\"meta-tag\"><span class=\"k\">时长</span><span class=\"v\">1h 39m</span></span>
       <span class=\"meta-tag\"><span class=\"k\">主讲</span><span class=\"v\">XX</span></span>
       <span class=\"meta-tag\"><span class=\"k\">形式</span><span class=\"v\">现场授课</span></span>
     </div>
     <div class=\"attendees\">
       <h4>参会人</h4>
       <span class=\"attendee-tag\">名字1</span>
       <span class=\"attendee-tag\">名字2</span>
       ...
     </div>
   </div>
   注意 meta-tag 必须包两个内层 span：.k 是 label（时间/时长/主讲/形式），.v 是值。
   meta-tag 至少 3 个（时间、时长、主讲），可加可选项（形式、地点、组织者）。
3. 主体按议题分章节，每个章节用：
   <section class=\"section\">
     <h2 class=\"section-title\"><span class=\"section-num\">N</span>章节标题</h2>
     ...内容...
   </section>
3. 段落用 <p>，关键词用 <strong>，引用用 <blockquote class=\"quote-key\">
4. **案例**用 <div class=\"case\"><h3 class=\"case-title\">案例标题</h3><p>案例正文</p></div>
5. **决议/结论**用 <div class=\"callout callout-decision\"><strong>决议：</strong>...</div>
6. **行动项**用 <div class=\"callout callout-action\"><strong>行动：</strong>... <span class=\"owner\">@责任人</span></div>
7. **警告/注意**用 <div class=\"callout callout-warn\">...</div>
8. **表格**用真正的 <table><thead><tr><th>...</th></tr></thead><tbody>...</tbody></table>，不要用 markdown 表格语法
9. 列表用 <ul>/<ol>，不要给列表加冗余 class
10. **不要**输出 markdown 语法（无 #、**、- 项、--- 分隔线、| 表格语法），只输出纯 HTML
11. **不要**输出 \`\`\`html 或 \`\`\` 代码块包装

## 内容要求

- 提取会议主题作为整体标题（用在 intro-card 里）
- 列出参会人员（标签形式，每人一个 <span class=\"attendee-tag\">名字</span>）
- 关键讨论点按议题分章节
- 提取行动项和决议
- 保留重要的数据、时间节点、责任人
- 去除口语化重复、语气词、寒暄
- 中文内容用中文整理；如果原文主要是英文则用英文整理

## 妙记元信息（可参考）

- 标题：${TITLE}
- 创建时间：${CREATED_AT}

## Transcript

${TRANSCRIPT}

直接输出 HTML，不要解释。第一行从 <div class=\"intro-card\"> 开始。" 2>"$CLAUDE_ERR"); then
    echo "ERROR: claude -p 调用失败" >&2
    echo "  claude stdout: ${BODY}" >&2
    echo "  claude stderr: $(cat "$CLAUDE_ERR" 2>/dev/null)" >&2
    echo "  cron 常见原因：未登录（凭据在 keychain，cron 读不到）。" >&2
    echo "  解决：终端运行 'claude setup-token'，把 token 写入 config.sh 的 CLAUDE_CODE_OAUTH_TOKEN（需 export）。" >&2
    rm -f "$CLAUDE_ERR"
    exit 1
fi
rm -f "$CLAUDE_ERR"

# Validate model output before it can replace a page or trigger success.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
printf '%s' "$BODY" | python3 "$SCRIPT_DIR/20261117-validate-body.py"

# Write beside the destination so replacement is atomic.
FINAL_OUTPUT="$OUTPUT_FILE"
OUTPUT_FILE="$(mktemp "${FINAL_OUTPUT}.tmp.XXXXXX")"
trap 'rm -f "$OUTPUT_FILE"' EXIT

# === 组装完整 HTML：包装 head + style + body ===
cat > "$OUTPUT_FILE" <<HTMLHEAD
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>${TITLE}</title>
<link rel="preconnect" href="https://fonts.googleapis.com">
<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
<link href="https://fonts.googleapis.com/css2?family=Noto+Serif+SC:wght@400;600;700;900&family=Noto+Sans+SC:wght@300;400;500;700&family=JetBrains+Mono:wght@400;500&display=swap" rel="stylesheet">
<style>
:root {
    --bg: #fbfaf7;
    --bg-soft: #f4f1ea;
    --bg-card: #ffffff;
    --ink: #1a1a1f;
    --ink-soft: #4a4a55;
    --ink-mute: #8a8a98;
    --line: #e6e0d4;
    --accent: #b8442c;
    --accent-soft: #f5e6e0;
    --decision: #2a6f4d;
    --decision-soft: #e8f3ed;
    --action: #b8842c;
    --action-soft: #faf0d8;
    --warn: #a83232;
    --warn-soft: #fae6e6;
}
* { margin: 0; padding: 0; box-sizing: border-box; }
html { -webkit-text-size-adjust: 100%; }
body {
    font-family: 'Noto Sans SC', -apple-system, 'PingFang SC', sans-serif;
    background: var(--bg);
    color: var(--ink);
    line-height: 1.85;
    font-size: 16px;
    font-weight: 400;
}

/* 整体 */
.page {
    max-width: 720px;
    margin: 0 auto;
    padding: 80px 32px 120px;
}

/* 顶部装饰条 */
.top-rule {
    height: 3px;
    width: 56px;
    background: var(--accent);
    margin: 0 auto 40px;
}

/* 页面大标题（模板固定输出，不靠 Claude） */
.page-title {
    font-family: 'Noto Serif SC', serif;
    font-size: 2.4rem;
    font-weight: 900;
    line-height: 1.25;
    letter-spacing: -0.015em;
    text-align: center;
    color: var(--ink);
    margin: 0 auto 16px;
    max-width: 640px;
}
.page-subtitle {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.82rem;
    color: var(--ink-mute);
    text-align: center;
    letter-spacing: 0.05em;
    margin-bottom: 56px;
    text-transform: uppercase;
}

/* intro-card：会议元信息 */
.intro-card {
    background: var(--bg-card);
    border: 1px solid var(--line);
    border-radius: 6px;
    padding: 36px 40px;
    margin-bottom: 80px;
    box-shadow: 0 1px 3px rgba(0,0,0,0.02);
}
/* intro 内主题摘要——lead paragraph 风格，比正文大、衬线、深色 */
.intro-card .lead {
    font-family: 'Noto Serif SC', serif;
    font-size: 1.1rem;
    line-height: 1.7;
    color: var(--ink);
    font-weight: 400;
    margin-bottom: 28px;
    text-align: left;
}

/* 元信息 chip 网格 */
.intro-card .meta {
    display: flex;
    flex-wrap: wrap;
    gap: 10px;
    margin-bottom: 28px;
    padding-bottom: 28px;
    border-bottom: 1px solid var(--line);
}
.meta-tag {
    display: inline-flex;
    align-items: stretch;
    background: var(--bg-soft);
    border-radius: 5px;
    overflow: hidden;
    font-size: 0.9rem;
    line-height: 1.5;
    border: 1px solid var(--line);
}
.meta-tag .k {
    background: var(--ink);
    color: var(--bg);
    padding: 6px 12px;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.72rem;
    font-weight: 500;
    letter-spacing: 0.06em;
    text-transform: uppercase;
    display: flex;
    align-items: center;
}
.meta-tag .v {
    padding: 6px 14px;
    color: var(--ink);
    font-weight: 500;
    display: flex;
    align-items: center;
}

/* 参会人区块 */
.attendees h4 {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.72rem;
    font-weight: 500;
    letter-spacing: 0.08em;
    text-transform: uppercase;
    color: var(--ink-mute);
    margin-bottom: 10px;
}
.attendees {
    display: block;
    margin-top: 0;
}
.attendee-tag {
    display: inline-block;
    background: var(--bg-soft);
    color: var(--ink);
    padding: 4px 12px;
    border-radius: 12px;
    font-size: 0.85rem;
    font-weight: 500;
    line-height: 1.5;
    margin-right: 6px;
    margin-bottom: 6px;
    border: 1px solid var(--line);
}

/* 章节 */
.section {
    margin-bottom: 64px;
}
.section-title {
    font-family: 'Noto Serif SC', serif;
    font-size: 1.5rem;
    font-weight: 700;
    color: var(--ink);
    margin-bottom: 28px;
    display: flex;
    align-items: baseline;
    gap: 16px;
    line-height: 1.4;
}
.section-num {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.8rem;
    font-weight: 500;
    color: var(--accent);
    background: var(--accent-soft);
    padding: 3px 10px;
    border-radius: 3px;
    letter-spacing: 0.05em;
    flex-shrink: 0;
}
.section h3 {
    font-family: 'Noto Serif SC', serif;
    font-size: 1.1rem;
    font-weight: 600;
    color: var(--ink-soft);
    margin: 32px 0 14px;
    line-height: 1.5;
}
.section h4 {
    font-size: 0.95rem;
    font-weight: 700;
    color: var(--ink-soft);
    margin: 20px 0 10px;
}

/* 段落、强调、引用 */
p {
    margin-bottom: 16px;
    color: var(--ink-soft);
    text-align: justify;
    text-justify: inter-ideograph;
}
strong { color: var(--ink); font-weight: 600; }
em { font-style: italic; color: var(--ink-soft); }
code {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.88em;
    background: var(--bg-soft);
    padding: 2px 6px;
    border-radius: 3px;
    color: var(--accent);
}

/* 列表 */
ul, ol {
    margin: 14px 0 20px;
    padding-left: 24px;
}
li {
    margin-bottom: 8px;
    color: var(--ink-soft);
}
ul li::marker { color: var(--accent); }
ol li::marker { color: var(--accent); font-weight: 700; }

/* 引用块——金句 */
.quote-key, blockquote {
    border-left: 3px solid var(--accent);
    padding: 8px 0 8px 24px;
    margin: 24px 0;
    color: var(--ink);
    font-family: 'Noto Serif SC', serif;
    font-style: italic;
    font-size: 1.05rem;
    line-height: 1.7;
}
.quote-key p, blockquote p {
    margin-bottom: 8px;
    color: var(--ink);
}
.quote-key p:last-child, blockquote p:last-child { margin-bottom: 0; }

/* 案例卡片 */
.case {
    background: var(--bg-soft);
    border-radius: 4px;
    padding: 20px 24px;
    margin: 20px 0;
    border-left: 3px solid var(--ink-mute);
}
.case-title {
    font-family: 'Noto Serif SC', serif !important;
    font-size: 1.0rem !important;
    font-weight: 700;
    color: var(--ink);
    margin: 0 0 12px !important;
    line-height: 1.5;
    letter-spacing: 0.01em;
}
.case-title::before {
    content: "▸ 案例";
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.7rem;
    color: var(--ink-mute);
    margin-right: 10px;
    letter-spacing: 0.08em;
    font-weight: 500;
}
.case p {
    color: var(--ink-soft);
    margin-bottom: 8px;
}
.case p:last-child { margin-bottom: 0; }
.case ul, .case ol { margin: 8px 0; }

/* Callouts */
.callout {
    padding: 14px 18px;
    margin: 16px 0;
    border-radius: 4px;
    font-size: 0.95rem;
    line-height: 1.7;
}
.callout strong { font-weight: 700; margin-right: 6px; }
.callout-decision {
    background: var(--decision-soft);
    border-left: 3px solid var(--decision);
    color: var(--ink);
}
.callout-decision strong { color: var(--decision); }
.callout-action {
    background: var(--action-soft);
    border-left: 3px solid var(--action);
    color: var(--ink);
}
.callout-action strong { color: var(--action); }
.callout-warn {
    background: var(--warn-soft);
    border-left: 3px solid var(--warn);
    color: var(--ink);
}
.callout-warn strong { color: var(--warn); }
.owner {
    display: inline-block;
    background: var(--ink);
    color: white;
    padding: 1px 8px;
    border-radius: 10px;
    font-size: 0.75rem;
    font-weight: 600;
    margin-left: 6px;
}

/* 表格 */
table {
    width: 100%;
    border-collapse: collapse;
    margin: 20px 0;
    font-size: 0.92rem;
}
thead {
    border-bottom: 2px solid var(--ink);
}
th {
    text-align: left;
    padding: 10px 14px;
    font-weight: 700;
    color: var(--ink);
    font-size: 0.85rem;
    letter-spacing: 0.02em;
}
td {
    padding: 10px 14px;
    border-bottom: 1px solid var(--line);
    color: var(--ink-soft);
    vertical-align: top;
}
tbody tr:hover { background: var(--bg-soft); }

/* 底部 */
.footer {
    margin-top: 96px;
    padding-top: 32px;
    border-top: 1px solid var(--line);
    text-align: center;
    color: var(--ink-mute);
    font-size: 0.78rem;
    line-height: 1.6;
}
.footer .accent { color: var(--accent); }

/* 响应式 */
@media (max-width: 640px) {
    .page { padding: 48px 20px 80px; }
    .intro-card { padding: 24px 22px; margin-bottom: 56px; }
    .intro-card h1 { font-size: 1.5rem; }
    .section-title { font-size: 1.25rem; gap: 12px; }
    .section { margin-bottom: 48px; }
    .case { padding: 16px 18px; }
}

/* 打印 */
@media print {
    body { background: white; }
    .page { max-width: 100%; padding: 20px; }
    .intro-card, .case { box-shadow: none; }
    .callout, .case { -webkit-print-color-adjust: exact; print-color-adjust: exact; }
}
</style>
</head>
<body>
<div class="page">
<div class="top-rule"></div>
<h1 class="page-title">${TITLE}</h1>
<div class="page-subtitle">${CREATED_AT}</div>
HTMLHEAD

# Claude 返回的 body 直接追加
echo "$BODY" >> "$OUTPUT_FILE"

# 收尾
cat >> "$OUTPUT_FILE" <<HTMLFOOT
<div class="footer">
    <span class="accent">●</span> 整理自飞书妙记
</div>
</div>
</body>
</html>
HTMLFOOT

mv -f "$OUTPUT_FILE" "$FINAL_OUTPUT"
trap - EXIT
echo "✓ HTML 已生成: $FINAL_OUTPUT"
