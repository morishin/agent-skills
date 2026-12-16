#!/usr/bin/env bash
# 現在のターンの経過秒数を標準出力に出す。引数: transcript (JSONL) のパス。
# 起点は最後の「実ユーザーメッセージ」(type:"user"、isMeta でない、sidechain でない、text を持つ、
# スラッシュコマンドの記録でない) の timestamp。transcript の timestamp は ISO 8601 (例: 2026-12-16T00:43:49.496Z)。
# 判定できない場合 (transcript や timestamp が無い、形式が不正) は何も出力しない。常に exit 0。
set -u
transcript="${1:-}"
command -v jq >/dev/null 2>&1 || exit 0
[ -n "$transcript" ] && [ -f "$transcript" ] || exit 0
start="$(jq -r '
  select(.type == "user" and (.isMeta != true) and (.isSidechain != true))
  | select((.message.content
      | if type == "string" then .
        elif type == "array" then ([.[] | select(.type == "text") | .text] | join("\n"))
        else "" end)
      | (length > 0) and (test("^\\s*<(local-command|command-name|command-message)") | not))
  | (.timestamp // "NONE")
' "$transcript" 2>/dev/null | tail -n 1)"
[ -n "$start" ] && [ "$start" != NONE ] || exit 0
start_epoch="$(printf '%s' "$start" | jq -Rr 'sub("\\.[0-9]+";"") | try fromdateiso8601 catch empty' 2>/dev/null)"
case "$start_epoch" in ''|*[!0-9]*) exit 0 ;; esac
now="$(date +%s)"
elapsed=$((now - start_epoch))
[ "$elapsed" -ge 0 ] || elapsed=0
echo "$elapsed"
exit 0
