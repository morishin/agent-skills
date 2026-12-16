#!/usr/bin/env bash
# Claude Code Stop hook for autonomous-mode.
# /autonomous on で有効化したセッションに限り、依頼されたタスクが完了するまで停止をブロックする。
# 完了の判定は claude -p (LLM) が行う。判定に失敗した場合は止めずに許可する。
# 常に exit 0 で終わる（hook の不具合で Claude を止めないため）。
set -u
set -o pipefail

MAX="${STOP_GUARD_MAX:-5}"
case "$MAX" in ''|*[!0-9]*) MAX=5 ;; esac
TTL=86400 # フラグの有効期間 (24 時間)
REPORT_MIN="${STOP_GUARD_REPORT_MIN_SECONDS:-600}" # この秒数未満のターンは報告を作らない
case "$REPORT_MIN" in ''|*[!0-9]*) REPORT_MIN=600 ;; esac
JUDGE_TIMEOUT="${STOP_GUARD_JUDGE_TIMEOUT:-120}"
case "$JUDGE_TIMEOUT" in ''|*[!0-9]*) JUDGE_TIMEOUT=120 ;; esac

command -v jq >/dev/null 2>&1 || exit 0

input="$(cat)"
session_id="$(printf '%s' "$input" | jq -r '.session_id // empty' 2>/dev/null)" || exit 0
transcript="$(printf '%s' "$input" | jq -r '.transcript_path // empty' 2>/dev/null)" || exit 0
last_msg="$(printf '%s' "$input" | jq -r '.last_assistant_message // empty' 2>/dev/null)" || exit 0
[ -n "$session_id" ] || exit 0

# 再帰防止: 判定用 claude -p の Stop では何もしない
[ "${AUTONOMOUS_JUDGE:-}" = 1 ] && exit 0

safe_id="$(printf '%s' "$session_id" | tr -c 'A-Za-z0-9_-' '_')"
state_dir="${TMPDIR:-/tmp}/autonomous-mode"
flag_file="$state_dir/$safe_id.flag"
count_file="$state_dir/$safe_id.count"

# フラグが無ければ何もしない
[ -f "$flag_file" ] || exit 0

# フラグ内の作成時刻 (epoch 秒) が 24 時間を超えていたら無効 (自動解除)
created="$(head -n 1 "$flag_file" 2>/dev/null)"
case "$created" in ''|*[!0-9]*) rm -f "$flag_file" "$count_file"; exit 0 ;; esac
now="$(date +%s)"
if [ $((now - created)) -gt "$TTL" ]; then
  rm -f "$flag_file" "$count_file"
  exit 0
fi

# 依頼文 (最初の実ユーザーメッセージ) を transcript から取り出す。
# content は文字列または配列 (text ブロック) のどちらもあり得る。meta / sidechain / tool_result / スラッシュコマンドの記録は除く。
[ -n "$transcript" ] && [ -f "$transcript" ] || exit 0
request="$(jq -r '
  select(.type == "user" and (.isMeta != true) and (.isSidechain != true))
  | .message.content
  | if type == "string" then .
    elif type == "array" then ([.[] | select(.type == "text") | .text] | join("\n"))
    else empty end
  | select(length > 0)
  | select(test("^\\s*<(local-command|command-name|command-message)") | not)
  | @json
' "$transcript" 2>/dev/null | head -n 1 | jq -r '.' 2>/dev/null)"
[ -n "$request" ] || exit 0
request="$(printf '%s' "$request" | head -c 20000)"

command -v claude >/dev/null 2>&1 || exit 0

prompt="$(printf '%s\n' \
  'あなたは AI エージェントの作業完了を判定する審査役です。ユーザーの依頼と、エージェントの直前の応答を読み、依頼されたタスクが完了しているかを判定してください。' \
  '質問への回答のみを求める依頼や、ユーザーの判断・入力が必須で先へ進めない場合は、完了(ok: true)として扱ってください。' \
  '未完了で、エージェントが自力で続行できる作業が残っている場合のみ ok: false とし、reason に残りの作業を具体的に書いてください。' \
  "作業内容の把握が必要なら、Read ツールで次の transcript (JSONL) を読んでよい: $transcript" \
  '完了(ok: true)の場合は、人間向けの簡潔な報告を report フィールド (Markdown 文字列) と report_html フィールド (同じ内容の HTML 本文) に入れてください。report_html は <body> の中身だけの断片で、<html>/<head>/<script>/外部リソースは含めないこと。構成は次の順で、表・箇条書き・短文を使い、長い説明は書かないこと。' \
  '1. 結論 (1〜2 文) / 2. 完了した作業 (表: 項目 | 結果) / 3. 変更ファイル (表: ファイル | 内容) / 4. 検証結果 (箇条書き。テストを実行したなら件数と結果) / 5. 残課題 (箇条書き。無ければ「なし」) / 6. 判断が必要な点 (箇条書き。無ければ省略)' \
  'PR や Issue に言及するときは、必ず完全な URL を付けた Markdown リンクにすること (例: [web #51673](https://github.com/<owner>/<repo>/pull/51673))。素の #番号 は使わない。URL は transcript を Read ツールで読んで確認できたもの (gh pr create の出力など) だけを使い、確認できない場合は番号と repo 名だけを書くこと (例: owner/repo#51673)。report_html でも同じ内容を <a href> のリンクにすること。' \
  '出力は JSON のみ。次のどちらかの形式で、他の文字は一切出力しないこと。' \
  '{"ok": true, "report": "Markdown 報告", "report_html": "<h2>結論</h2>..."}' \
  '{"ok": false, "reason": "残っている作業"}' \
  '' \
  '<request>' "$request" '</request>' \
  '' \
  '<last_assistant_message>' "$last_msg" '</last_assistant_message>')"

# claude -p を timeout 付きで実行する (timeout コマンドが無くても動くよう bash で代替)
judge_out="$(mktemp 2>/dev/null)" || exit 0
trap 'rm -f "$judge_out"' EXIT
printf '%s' "$prompt" | AUTONOMOUS_JUDGE=1 claude -p --model sonnet --output-format text --no-session-persistence --tools Read --allowedTools Read --add-dir "$(dirname "$transcript")" \
  >"$judge_out" 2>/dev/null &
pid=$!
( sleep "$JUDGE_TIMEOUT"; kill "$pid" 2>/dev/null ) >/dev/null 2>&1 &
watcher=$!
wait "$pid" 2>/dev/null
status=$?
kill "$watcher" 2>/dev/null
wait "$watcher" 2>/dev/null
[ "$status" -eq 0 ] || exit 0

# 出力から JSON を取り出す (コードフェンスが付いても対応)
raw="$(cat "$judge_out")"
raw="$(printf '%s\n' "$raw" | sed -e '/^```/d')"
verdict="$(printf '%s' "$raw" | jq -c 'select(type == "object" and (.ok | type) == "boolean")' 2>/dev/null | head -n 1)"
[ -n "$verdict" ] || exit 0

# 報告を保存し、systemMessage で表示する (stderr にも保存先を出す)
# HTML 断片の中の Markdown リンクと素の http(s) URL をリンクにする (既存の <a> はそのまま)。perl が無ければ何もしない
linkify() {
  if command -v perl >/dev/null 2>&1; then
    perl -pe 's{\[([^\]]+)\]\((https?://[^)\s]+)\)}{<a href="$2">$1</a>}g; s{(?<![">=\x27(/])(https?://[^\s<"\x27)]+)}{<a href="$1">$1</a>}g'
  else
    cat
  fi
}

emit_report() { # $1=Markdown $2=HTML 本文 (空なら Markdown をエスケープして <pre> に入れる) $3=1 行の要約
  # 会話には本文を出さず、要約とリンクだけを systemMessage に出す。全文はファイルにだけ残す。
  local dir="$state_dir/reports" base f h body note
  mkdir -p "$dir" 2>/dev/null || return 0
  base="$dir/$safe_id-$(date +%s)"
  f="$base.md"; h="$base.html"
  printf '%s\n' "$1" >"$f" 2>/dev/null || return 0
  body="$2"
  if [ -z "$body" ]; then
    body="<pre style=\"white-space:pre-wrap\">$(printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g')</pre>"
  fi
  body="$(printf '%s' "$body" | linkify)"

  printf '%s\n' '<!doctype html><html lang="ja"><head><meta charset="utf-8">' \
    '<meta http-equiv="Content-Security-Policy" content="default-src '"'none'"'; style-src '"'unsafe-inline'"'; img-src data:">' \
    '<title>autonomous-mode report</title>' \
    '<style>body{font:15px/1.6 -apple-system,system-ui,sans-serif;max-width:860px;margin:2em auto;padding:0 1em}table{border-collapse:collapse}td,th{border:1px solid #8885;padding:4px 10px}code,pre{background:#8881;padding:2px 4px;border-radius:4px}</style>' \
    '</head><body>' "$body" '</body></html>' >"$h" 2>/dev/null || h=""
  echo "autonomous-mode: report saved to $f${h:+ and $h}" >&2
  note="$3"
  if [ -n "$h" ]; then
    note="$(printf '%s\n%s' "$note" "$("$(dirname "${BASH_SOURCE[0]}")/open-report.sh" "$h" 2>/dev/null)")"
  else
    note="$(printf '%s\n報告書 (Markdown): [%s](file://%s)' "$note" "$f" "$f")"
  fi
  jq -n --arg m "$note" '{systemMessage: $m}' 2>/dev/null
}

if [ "$(printf '%s' "$verdict" | jq -r '.ok')" = true ]; then
  rm -f "$count_file"
  # 短いターンは報告を作らない。経過時間が判定できない場合は作る (安全側)
  elapsed="$("$(dirname "${BASH_SOURCE[0]}")/turn-elapsed.sh" "$transcript" 2>/dev/null)"
  case "$elapsed" in
    ''|*[!0-9]*) ;;
    *) [ "$elapsed" -lt "$REPORT_MIN" ] && exit 0 ;;
  esac
  report="$(printf '%s' "$verdict" | jq -r '.report // empty | select(type == "string")' 2>/dev/null)"
  report_html="$(printf '%s' "$verdict" | jq -r '.report_html // empty | select(type == "string")' 2>/dev/null)"
  [ -n "$report" ] && emit_report "$report" "$report_html" "autonomous 完了。"
  exit 0
fi

count=0
if [ -f "$count_file" ]; then
  count="$(cat "$count_file" 2>/dev/null || echo 0)"
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
fi
count=$((count + 1))

if [ "$count" -gt "$MAX" ]; then
  echo "autonomous-mode: task still judged incomplete after $MAX blocks (session $safe_id); allowing stop" >&2
  rm -f "$count_file" # 次のターンでは再び試行できるようリセット
  report="$(printf '%s' "$verdict" | jq -r '.report // empty | select(type == "string")' 2>/dev/null)"
  if [ -z "$report" ]; then
    report="$(printf '## 結論\n上限 (%s 回) に達したため停止を許可しました。タスクは未完了の可能性があります。\n\n## 残課題\n- %s' "$MAX" "$(printf '%s' "$verdict" | jq -r '.reason // "不明"')")"
  fi
  emit_report "$report" "$(printf '%s' "$verdict" | jq -r '.report_html // empty | select(type == "string")' 2>/dev/null)" "autonomous 停止 (試行上限に達しました。未完了の可能性があります)。"
  exit 0
fi
printf '%s' "$count" >"$count_file" 2>/dev/null || true

reason="$(printf '%s' "$verdict" | jq -r '.reason // "依頼されたタスクが未完了です"')"
reason="$(printf '依頼されたタスクが未完了と判定されました (試行 %s/%s)。作業を続けてください。\n\n%s' "$count" "$MAX" "$reason")"

jq -n --arg reason "$reason" '{decision: "block", reason: $reason}' 2>/dev/null
exit 0
