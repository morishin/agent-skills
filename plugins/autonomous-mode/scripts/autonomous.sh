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

dir="${TMPDIR:-/tmp}/autonomous-mode"
flag="$dir/$sid.flag"
count="$dir/$sid.count"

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
    echo "report dir: $dir/reports (file name: $sid-<epoch>.md / .html)"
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
    latest=""
    for f in "$dir"/reports/"$sid"-*.md; do
      [ -f "$f" ] || continue
      if [ -z "$latest" ] || [ "$f" -nt "$latest" ]; then latest="$f"; fi
    done
    if [ -n "$latest" ]; then
      # 本文は出さない。全文は保存先のファイルにだけある
      html="${latest%.md}.html"
      echo "report (Markdown): $latest"
      if [ -f "$html" ]; then
        echo "report (HTML): $html"
        "$(dirname "${BASH_SOURCE[0]}")/open-report.sh" "$html" 2>/dev/null
      fi
    else
      echo "no report"
    fi
    ;;
esac
