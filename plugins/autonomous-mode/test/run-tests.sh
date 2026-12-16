#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2012
# stop-guard.sh の自動テスト。状態ファイルは TMPDIR を一時ディレクトリに向けて隔離し、
# claude は PATH 先頭の偽スクリプトに差し替える (本物は呼ばない)。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GUARD="$HERE/../scripts/stop-guard.sh"

ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT
export TMPDIR="$ROOT/tmp"; mkdir -p "$TMPDIR"
unset STOP_GUARD_MAX AUTONOMOUS_JUDGE
SD="$TMPDIR/autonomous-mode"

# 偽 claude: FAKE_MODE で出力を切り替える。呼ばれたら CALLS に記録する
mkdir -p "$ROOT/bin"
cat >"$ROOT/bin/claude" <<'FAKE'
#!/usr/bin/env bash
echo "called AUTONOMOUS_JUDGE=${AUTONOMOUS_JUDGE:-} args=$*" >>"$FAKE_CALLS"
cat >/dev/null
case "${FAKE_MODE:-ok}" in
  ok)   echo '{"ok": true}' ;;
  rep)  echo '{"ok": true, "report": "## 結論\n完了しました"}' ;;
  repfence) printf '%s\n' '```json' '{"ok": true, "report": "## 結論\nfence OK"}' '```' ;;
  ngrep) echo '{"ok": false, "reason": "残り", "report": "## 結論\n途中"}' ;;
  ng)   echo '{"ok": false, "reason": "テストがまだ書かれていません"}' ;;
  junk) echo 'これは JSON ではありません' ;;
  fail) echo 'boom' >&2; exit 1 ;;
esac
FAKE
chmod +x "$ROOT/bin/claude"
export PATH="$ROOT/bin:$PATH"
export FAKE_CALLS="$ROOT/calls"

# 偽 transcript (content が文字列の user と、配列の user)
TR="$ROOT/transcript.jsonl"
cat >"$TR" <<'JSONL'
{"type":"user","isMeta":true,"message":{"role":"user","content":"<local-command-caveat>x</local-command-caveat>"}}
{"type":"user","message":{"role":"user","content":"機能 X を実装してください"}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"やります"}]}}
JSONL
TR2="$ROOT/transcript2.jsonl"
cat >"$TR2" <<'JSONL'
{"type":"user","message":{"role":"user","content":[{"type":"text","text":"配列形式の依頼"}]}}
JSONL

pass=0; fail=0
ok()  { pass=$((pass+1)); echo "PASS: $1"; }
bad() { fail=$((fail+1)); echo "FAIL: $1 ($2)"; }

flag() { mkdir -p "$SD"; echo "${2:-$(date +%s)}" >"$SD/$1.flag"; } # $1=session $2=epoch
run() { # $1=session $2=transcript -> OUT, RC
  : >"$FAKE_CALLS"
  OUT="$(printf '{"session_id":"%s","transcript_path":"%s","cwd":"/tmp","stop_hook_active":false,"last_assistant_message":"終わりました"}' "$1" "${2:-$TR}" | "$GUARD" 2>"$ROOT/stderr")"; RC=$?
}
calls() { wc -l <"$FAKE_CALLS" | tr -d ' '; }
cnt() { cat "$SD/$1.count" 2>/dev/null || echo none; }

# a: フラグ無し -> 判定せず許可
FAKE_MODE=ng run sa
[ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ "$(calls)" = 0 ] && ok "a: フラグ無し -> 判定せず許可" || bad "a" "rc=$RC out=$OUT calls=$(calls)"

# b: ok:true -> 許可、カウンタ無し (文字列 content / 配列 content の両方)
flag sb; FAKE_MODE=ok run sb
[ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ "$(cnt sb)" = none ] && [ "$(calls)" = 1 ] \
  && grep -q 'AUTONOMOUS_JUDGE=1' "$FAKE_CALLS" && grep -q -- '--model sonnet' "$FAKE_CALLS" \
  && ok "b: ok:true -> 許可" || bad "b" "rc=$RC out=$OUT"
FAKE_MODE=ok run sb "$TR2"
[ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ "$(calls)" = 1 ] && ok "b2: 配列 content の transcript でも判定に進む" || bad "b2" "rc=$RC out=$OUT"

# c: ok:false -> block (reason を含む)
flag sc; FAKE_MODE=ng run sc
if [ "$RC" -eq 0 ] && [ "$(printf '%s' "$OUT" | jq -r .decision 2>/dev/null)" = block ] \
   && printf '%s' "$OUT" | jq -r .reason | grep -q 'テストがまだ書かれていません' && [ "$(cnt sc)" = 1 ]; then
  ok "c: ok:false -> block"; else bad "c" "rc=$RC out=$OUT"; fi

# d: 上限超過 (MAX=2: 2回 block、3回目は許可)
flag sd; export STOP_GUARD_MAX=2
FAKE_MODE=ng run sd; r1="$OUT"; FAKE_MODE=ng run sd; r2="$OUT"; FAKE_MODE=ng run sd
if [ -n "$r1" ] && [ -n "$r2" ] && [ "$RC" -eq 0 ] && [ "$(printf '%s' "$OUT" | jq -r '.decision // "none"')" = none ] && grep -q 'allowing stop' "$ROOT/stderr" && [ "$(cnt sd)" = none ]; then
  ok "d: 上限超過 -> 許可"; else bad "d" "rc=$RC out=$OUT"; fi
unset STOP_GUARD_MAX

# e: フラグ期限切れ (25 時間前) -> 許可、フラグ削除
flag se "$(( $(date +%s) - 90000 ))"; FAKE_MODE=ng run se
[ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ ! -f "$SD/se.flag" ] && [ "$(calls)" = 0 ] && ok "e: フラグ期限切れ -> 許可" || bad "e" "rc=$RC out=$OUT"

# f: 不正 JSON の stdin -> exit 0
f_ok=1
for input in 'not json' '' '{"cwd":'; do
  OUT="$(printf '%s' "$input" | FAKE_MODE=ng "$GUARD" 2>/dev/null)"; RC=$?
  if [ "$RC" -ne 0 ] || [ -n "$OUT" ]; then bad "f" "input='$input' rc=$RC out=$OUT"; f_ok=0; fi
done
[ "$f_ok" -eq 1 ] && ok "f: 不正 JSON でも exit 0"

# g: AUTONOMOUS_JUDGE=1 -> 判定せず exit 0
flag sg; AUTONOMOUS_JUDGE=1 FAKE_MODE=ng run sg
[ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ "$(calls)" = 0 ] && ok "g: AUTONOMOUS_JUDGE=1 -> 判定せず許可" || bad "g" "rc=$RC out=$OUT"

# h: 判定出力が JSON でない -> 許可
flag sh; FAKE_MODE=junk run sh
[ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ "$(calls)" = 1 ] && [ "$(cnt sh)" = none ] && ok "h: 判定出力が不正 -> 許可" || bad "h" "rc=$RC out=$OUT"

# i: claude が非 0 で終了 -> 許可
flag si; FAKE_MODE=fail run si
[ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ "$(calls)" = 1 ] && [ "$(cnt si)" = none ] && ok "i: claude 失敗 -> 許可" || bad "i" "rc=$RC out=$OUT"

# 依頼文が取れない transcript -> 判定せず許可
flag sj; FAKE_MODE=ng run sj "$ROOT/missing.jsonl"
[ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ "$(calls)" = 0 ] && ok "j: transcript 不明 -> 判定せず許可" || bad "j" "rc=$RC out=$OUT"

# k: report 付き ok:true -> 報告ファイル作成 + systemMessage
flag sk; FAKE_MODE=rep run sk
rf="$(ls "$SD"/reports/sk-*.md 2>/dev/null | tail -n 1)"
if [ "$RC" -eq 0 ] && [ -n "$rf" ] && grep -q '完了しました' "$rf" \
   && printf '%s' "$OUT" | jq -r .systemMessage | grep -q '完了しました' && grep -q 'report saved' "$ROOT/stderr" \
   && grep -q -- '--allowedTools Read' "$FAKE_CALLS"; then ok "k: 報告ファイル作成 + systemMessage"; else bad "k" "rc=$RC out=$OUT rf=$rf"; fi

# l: コードフェンス付き出力から報告を取り出す
flag sl; FAKE_MODE=repfence run sl
rf="$(ls "$SD"/reports/sl-*.md 2>/dev/null | tail -n 1)"
[ -n "$rf" ] && grep -q 'fence OK' "$rf" && ok "l: コードフェンス付きでも報告を取り出せる" || bad "l" "out=$OUT"

# m: report 無しの ok:true は壊れず、報告も作らない
flag sm; FAKE_MODE=ok run sm
[ "$RC" -eq 0 ] && [ -z "$OUT" ] && ! ls "$SD"/reports/sm-*.md >/dev/null 2>&1 && ok "m: report 無しでも判定は壊れない" || bad "m" "out=$OUT"

# n: 上限到達時は report 無し(ng)でも定型報告を保存し、ok:false の途中ターンでは作らない
flag sn; export STOP_GUARD_MAX=1
FAKE_MODE=ngrep run sn; mid="$(ls "$SD"/reports/sn-*.md 2>/dev/null | wc -l | tr -d ' ')"
FAKE_MODE=ngrep run sn; rf="$(ls "$SD"/reports/sn-*.md 2>/dev/null | tail -n 1)"
unset STOP_GUARD_MAX
[ "$mid" = 0 ] && [ -n "$rf" ] && grep -q '途中' "$rf" && ok "n: 上限到達時のみ報告" || bad "n" "mid=$mid rf=$rf"

# o: /autonomous report 相当の読み出し (SKILL.md のコマンド) で最新が出る
sleep 1; flag so; FAKE_MODE=rep run so
sid=so; dir="$SD"
latest="$(ls -t "$dir"/reports/"$sid"-*.md 2>/dev/null | head -n 1)"
[ -n "$latest" ] && grep -q '完了しました' "$latest" && ok "o: 最新報告の読み出し" || bad "o" "latest=$latest"

# ShellCheck を実行する (インストールされていれば)
if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck "$GUARD" "${BASH_SOURCE[0]}"; then ok "shellcheck"; else bad "shellcheck" "see output"; fi
else
  echo "SKIP: shellcheck not installed"
fi

# JSON の検証
for j in "$HERE/../hooks/hooks.json" "$HERE"/../.*-plugin/plugin.json; do
  jq . "$j" >/dev/null 2>&1 && ok "jq: ${j##*/../}" || bad "jq" "$j"
done

echo "---- passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
