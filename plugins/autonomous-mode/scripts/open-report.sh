#!/usr/bin/env bash
# 報告の HTML を標準ブラウザで開く。引数: HTML の絶対パス。
# 標準出力に 1 行のメッセージ (開けたかどうかの要約。開けた場合も開けなかった場合も、必ず file:// の Markdown リンクを含める) を出す。常に exit 0。
# AUTONOMOUS_NO_OPEN=1 のときは開こうとせず、リンクだけを出す。
# 注意: Claude のブラウザタブへの表示は command 型の hook からはできないため、ここでは扱わない。
set -u

html="${1:-}"
[ -n "$html" ] || exit 0

# file:// URL (パスの各要素を URL エンコード)
url="file://$(printf '%s' "$html" | jq -Rr 'split("/") | map(@uri) | join("/")' 2>/dev/null || printf '%s' "$html")"

opened=0
if [ "${AUTONOMOUS_NO_OPEN:-}" != 1 ] && command -v open >/dev/null 2>&1; then
  open "$html" >/dev/null 2>&1 && opened=1
fi

if [ "$opened" -eq 1 ]; then
  printf '報告書を標準ブラウザで開きました: [%s](%s)\n' "$html" "$url"
else
  printf '報告書 (HTML) を開けませんでした。リンクから開いてください: [%s](%s)\n' "$html" "$url"
fi
exit 0
