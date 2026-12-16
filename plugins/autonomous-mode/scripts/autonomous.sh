#!/usr/bin/env bash
# autonomous-mode の on / off / status / report を行う。
# エージェントが bash をその場で組み立てないよう、プラグインに同梱している。
# このスクリプトは rm / find -delete を使わない。off はフラグを "off" に書き換えるだけで、
# 数字でないフラグは stop-guard.sh が削除して無効扱いにする。
set -u

TTL=86400 # フラグの有効期間 (24 時間)

usage() { echo "usage: autonomous.sh on|off|status|report" >&2; }

cmd="${1:-}"
case "$cmd" in
  on|off|status|report) ;;
  *) usage; exit 2 ;;
esac

sid="${CLAUDE_CODE_SESSION_ID:-}"
if [ -z "$sid" ]; then
  echo "CLAUDE_CODE_SESSION_ID is not set; cannot manage autonomous mode" >&2
  exit 1
fi
# 英数字 _ - 以外を含む ID は拒否する (パス組み立ての前に検証)
case "$sid" in
  *[!A-Za-z0-9_-]*) echo "invalid CLAUDE_CODE_SESSION_ID; cannot manage autonomous mode" >&2; exit 1 ;;
esac

here="$(dirname "${BASH_SOURCE[0]}")"
REPORT_MIN="${STOP_GUARD_REPORT_MIN_SECONDS:-600}"
case "$REPORT_MIN" in ''|*[!0-9]*) REPORT_MIN=600 ;; esac

dir="${TMPDIR:-/tmp}/autonomous-mode"
flag="$dir/$sid.flag"
count="$dir/$sid.count"

# このセッションの最新の報告 (.md) を返す
latest_report() {
  local f latest=""
  for f in "$dir"/reports/"$sid"-*.md; do
    [ -f "$f" ] || continue
    if [ -z "$latest" ] || [ "$f" -nt "$latest" ]; then latest="$f"; fi
  done
  printf '%s' "$latest"
}

# 現在のターンの transcript。AUTONOMOUS_TRANSCRIPT があればそれを使い、無ければ projects 配下から探す
find_transcript() {
  local t
  if [ -n "${AUTONOMOUS_TRANSCRIPT:-}" ]; then printf '%s' "$AUTONOMOUS_TRANSCRIPT"; return; fi
  for t in "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"/projects/*/"$sid.jsonl"; do
    [ -f "$t" ] && { printf '%s' "$t"; return; }
  done
}

case "$cmd" in
  on)
    mkdir -p "$dir" || exit 1
    date +%s >"$flag" || exit 1
    echo 0 >"$count" || exit 1
    echo "autonomous mode: on (valid for 24 hours)"
    ;;
  off)
    mkdir -p "$dir" || exit 1
    echo off >"$flag" || exit 1
    echo 0 >"$count" || exit 1
    echo "autonomous mode: off"
    # 長いターン (閾値以上、または経過時間が不明) の場合だけ報告を扱う。短ければここまで
    elapsed="$("$here/turn-elapsed.sh" "$(find_transcript)" 2>/dev/null)"
    case "$elapsed" in
      ''|*[!0-9]*) long=1 ;;
      *) if [ "$elapsed" -ge "$REPORT_MIN" ]; then long=1; else long=0; fi ;;
    esac
    if [ "$long" -eq 1 ]; then
      latest="$(latest_report)"
      if [ -n "$latest" ] && [ -f "${latest%.md}.html" ]; then
        echo "report (HTML): ${latest%.md}.html"
        "$here/open-report.sh" "${latest%.md}.html" 2>/dev/null
      else
        echo "report needed: no report for this session yet"
        echo "report dir: $dir/reports (file name: $sid-<epoch>.md / .html)"
      fi
    fi
    ;;
  status)
    created=""
    [ -f "$flag" ] && created="$(head -n 1 "$flag" 2>/dev/null)"
    case "$created" in
      ''|*[!0-9]*) echo "autonomous mode: off"; exit 0 ;;
    esac
    now="$(date +%s)"
    elapsed=$((now - 10#$created))
    if [ "$elapsed" -gt "$TTL" ]; then
      echo "autonomous mode: off (expired)"
      exit 0
    fi
    remain=$((TTL - elapsed))
    printf 'autonomous mode: on (remaining %dh%02dm)\n' $((remain / 3600)) $((remain % 3600 / 60))
    ;;
  report)
    latest="$(latest_report)"
    if [ -n "$latest" ]; then
      # 本文は出さない。全文は保存先のファイルにだけある。閾値に関係なく常に最新の場所とリンクを出す
      html="${latest%.md}.html"
      echo "report (Markdown): $latest"
      if [ -f "$html" ]; then
        echo "report (HTML): $html"
        "$here/open-report.sh" "$html" 2>/dev/null
      else
        echo "報告書 (Markdown): [$latest](file://$latest)"
      fi
    else
      echo "no report"
    fi
    ;;
esac
