#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2012
# stop-guard.sh / autonomous.sh の自動テスト。状態ファイルは TMPDIR を一時ディレクトリに向けて隔離し、
# claude は PATH 先頭の偽スクリプトに差し替える (本物は呼ばない)。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GUARD="$HERE/../scripts/stop-guard.sh"
AUTO="$HERE/../scripts/autonomous.sh"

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
  rephtml) echo '{"ok": true, "report": "## 結論\nmd", "report_html": "<h2>結論</h2><p>HTML本文</p>"}' ;;
  replink) echo '{"ok": true, "report": "PR [web #51673](https://github.com/o/r/pull/51673) と https://example.com/x を作成"}' ;;
  rep)  echo '{"ok": true, "report": "## 結論\n完了しました"}' ;;
  repfence) printf '%s\n' '```json' '{"ok": true, "report": "## 結論\nfence OK"}' '```' ;;
  ngrep) echo '{"ok": false, "reason": "残り", "report": "## 結論\n途中"}' ;;
  ng)   echo '{"ok": false, "reason": "テストがまだ書かれていません"}' ;;
  junk) echo 'これは JSON ではありません' ;;
  fail) echo 'boom' >&2; exit 1 ;;
esac
FAKE
chmod +x "$ROOT/bin/claude"
# 偽 open: 実際のブラウザは開かない。FAKE_OPEN=fail で失敗させ、呼ばれた引数を OPEN_CALLS に記録する
cat >"$ROOT/bin/open" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >>"$OPEN_CALLS"
[ "${FAKE_OPEN:-ok}" = fail ] && exit 1
exit 0
FAKE
chmod +x "$ROOT/bin/open"
export OPEN_CALLS="$ROOT/open_calls"; : >"$OPEN_CALLS"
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
   && printf '%s' "$OUT" | jq -r .systemMessage | grep -q 'autonomous 完了' && ! printf '%s' "$OUT" | jq -r .systemMessage | grep -q '完了しました' && grep -q 'report saved' "$ROOT/stderr" \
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

# ---- autonomous.sh (状態は上の一時 TMPDIR のみ) ----
auto() { CLAUDE_CODE_SESSION_ID="$SID" "$AUTO" "$@" 2>"$ROOT/auto_err"; }
SID=sx1
OUT="$(auto on)"; RC=$?
case "$(cat "$SD/sx1.flag" 2>/dev/null)" in ''|*[!0-9]*) fl=bad ;; *) fl=num ;; esac
[ "$RC" -eq 0 ] && [ "$fl" = num ] && [ "$(cat "$SD/sx1.count")" = 0 ] && ok "A1: on -> 数字のフラグ + count 0" || bad "A1" "rc=$RC fl=$fl"
OUT="$(auto status)"; RC=$?
[ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -Eq 'on \(remaining 2[34]h' && ok "A2: on 後の status は on" || bad "A2" "out=$OUT"
echo 3 >"$SD/sx1.count"
OUT="$(auto off)"; RC=$?
[ "$RC" -eq 0 ] && [ "$(cat "$SD/sx1.flag")" = off ] && [ "$(cat "$SD/sx1.count")" = 0 ] && ok "A3: off -> フラグ off + count 0" || bad "A3" "rc=$RC"
OUT="$(auto status)"
[ "$OUT" = "autonomous mode: off" ] && ok "A4: off 後の status は off" || bad "A4" "out=$OUT"
SID=sx_none; OUT="$(auto status)"
[ "$OUT" = "autonomous mode: off" ] && ok "A5: フラグ無しの status は off" || bad "A5" "out=$OUT"
SID=sx1; auto bogus >/dev/null; rc1=$?; auto >/dev/null; rc2=$?
[ "$rc1" -eq 2 ] && [ "$rc2" -eq 2 ] && ok "A6: 不正な引数は exit 2" || bad "A6" "rc=$rc1,$rc2"
SID=""; auto on >/dev/null; rc1=$?
unset CLAUDE_CODE_SESSION_ID; "$AUTO" on >/dev/null 2>&1; rc2=$?
[ "$rc1" -eq 1 ] && [ "$rc2" -eq 1 ] && ok "A7: SESSION_ID が空/未設定は exit 1" || bad "A7" "rc=$rc1,$rc2"
for badid in 'a/b' '../x' 'a b' 'x.y'; do
  SID="$badid"; auto on >/dev/null; rc=$?
  [ "$rc" -eq 1 ] && ok "A8: 不正 ID '$badid' は exit 1" || bad "A8" "id=$badid rc=$rc"
done
[ ! -e "$TMPDIR/x.flag" ] && [ ! -e "$SD/a b.flag" ] || bad "A8b" "不正 ID でファイルが作られた"
SID=sx2; mkdir -p "$SD/reports"
echo old >"$SD/reports/sx2-100.md"; echo new >"$SD/reports/sx2-200.md"; touch -t 202001010000 "$SD/reports/sx2-100.md"
echo other >"$SD/reports/sx3-300.md"
OUT="$(auto report)"
[ "$(printf '%s\n' "$OUT" | head -n 1)" = "report (Markdown): $SD/reports/sx2-200.md" ] && printf '%s' "$OUT" | grep -q "(file://$SD/reports/sx2-200.md)" && ! printf '%s' "$OUT" | grep -q new && ok "A9: report は最新の場所とリンクだけ表示 (本文は出さない)" || bad "A9" "out=$OUT"
SID=sx4; OUT="$(auto report)"
[ "$OUT" = "no report" ] && ok "A10: report が無ければ no report" || bad "A10" "out=$OUT"
SID=sx5; echo "$(( $(date +%s) - 90000 ))" >"$SD/sx5.flag"; OUT="$(auto status)"
[ "$OUT" = "autonomous mode: off (expired)" ] && ok "A11: 期限切れの status は off" || bad "A11" "out=$OUT"
# off したフラグを hook が無効扱いにする (判定せず許可)
SID=sx6; auto on >/dev/null; auto off >/dev/null; FAKE_MODE=ng run sx6
[ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ "$(calls)" = 0 ] && ok "A12: off 後は hook が何もしない" || bad "A12" "out=$OUT"

# ---- HTML 報告と open ----
# p: report_html あり + open 成功 -> HTML 保存、open 呼び出し、systemMessage に開いた旨と file:// リンク
flag sp; : >"$OPEN_CALLS"; FAKE_MODE=rephtml FAKE_OPEN=ok run sp
hf="$(ls "$SD"/reports/sp-*.html 2>/dev/null | tail -n 1)"; msg="$(printf '%s' "$OUT" | jq -r .systemMessage 2>/dev/null)"
if [ "$RC" -eq 0 ] && [ -n "$hf" ] && grep -q 'HTML本文' "$hf" && ls "$SD"/reports/sp-*.md >/dev/null 2>&1 \
   && [ "$(cat "$OPEN_CALLS")" = "$hf" ] && printf '%s' "$msg" | grep -q '標準ブラウザで開きました' \
   && printf '%s' "$msg" | grep -q "(file://$hf)" && printf '%s' "$msg" | grep -q 'autonomous 完了' && ! printf '%s' "$msg" | grep -q 'HTML本文\|結論'; then ok "p: HTML 保存 + open 成功 + リンク"; else bad "p" "rc=$RC hf=$hf calls=$(cat "$OPEN_CALLS") msg=$msg"; fi

# q: open 失敗 -> hook は exit 0、systemMessage に file:// リンク
flag sq; : >"$OPEN_CALLS"; FAKE_MODE=rephtml FAKE_OPEN=fail run sq
hf="$(ls "$SD"/reports/sq-*.html 2>/dev/null | tail -n 1)"; msg="$(printf '%s' "$OUT" | jq -r .systemMessage 2>/dev/null)"
if [ "$RC" -eq 0 ] && [ -n "$hf" ] && [ -s "$OPEN_CALLS" ] && printf '%s' "$msg" | grep -q '開けませんでした' \
   && printf '%s' "$msg" | grep -q "file://$hf" && ! printf '%s' "$msg" | grep -q '標準ブラウザで開きました'; then ok "q: open 失敗 -> file:// リンク"; else bad "q" "rc=$RC msg=$msg"; fi

# r: open が無い環境 -> file:// リンク (PATH から偽 open を外し、open の無い最小 PATH を使う)
flag sr; mkdir -p "$ROOT/nobin"
for c in bash jq sed date mkdir cat head tr dirname mktemp rm sleep kill wc printf; do p="$(command -v "$c" 2>/dev/null)"; [ -n "$p" ] && [ -x "$p" ] && ln -sf "$p" "$ROOT/nobin/$c"; done
ln -sf "$ROOT/bin/claude" "$ROOT/nobin/claude"
: >"$FAKE_CALLS"
OUT="$(printf '{"session_id":"sr","transcript_path":"%s","last_assistant_message":"x"}' "$TR" | PATH="$ROOT/nobin" FAKE_MODE=rephtml "$GUARD" 2>/dev/null)"; RC=$?
msg="$(printf '%s' "$OUT" | jq -r .systemMessage 2>/dev/null)"
[ "$RC" -eq 0 ] && printf '%s' "$msg" | grep -q 'file://' && printf '%s' "$msg" | grep -q '開けませんでした' && ok "r: open 無し -> file:// リンク" || bad "r" "rc=$RC msg=$msg"

# s: report_html が無い場合は Markdown をエスケープして HTML 化 (< や & が壊れない)
flag ss; FAKE_MODE=rep FAKE_OPEN=ok run ss
hf="$(ls "$SD"/reports/ss-*.html 2>/dev/null | tail -n 1)"
[ -n "$hf" ] && grep -q '<pre' "$hf" && grep -q '完了しました' "$hf" && ok "s: report_html 無しでも HTML を保存" || bad "s" "hf=$hf"

# t: HTML に CSP (script 禁止) が入る
[ -n "$hf" ] && grep -q "Content-Security-Policy" "$hf" && ! grep -q "script-src" "$hf" && grep -q "default-src 'none'" "$hf" && ok "t: HTML に CSP" || bad "t" "hf=$hf"

# u: autonomous.sh report は最新 HTML の場所を表示し、open を呼ぶ。open 失敗でも exit 0
SID=sp; : >"$OPEN_CALLS"; OUT="$(FAKE_OPEN=ok auto report)"; RC=$?
hf="$(ls "$SD"/reports/sp-*.html | tail -n 1)"
[ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q "report (HTML): $hf" && ! printf '%s' "$OUT" | grep -q '結論' && [ "$(cat "$OPEN_CALLS")" = "$hf" ] && ok "u: report が HTML の場所を表示 + open" || bad "u" "rc=$RC out=$OUT"
OUT="$(FAKE_OPEN=fail auto report)"; RC=$?
[ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q "file://$hf" && ok "v: report の open 失敗 -> file:// リンク、exit 0" || bad "v" "rc=$RC out=$OUT"

# w: 空白を含むパスは URL エンコードされる
OUT="$("$HERE/../scripts/open-report.sh" "/tmp/a b/x.html")"
printf '%s' "$OUT" | grep -q 'file:///tmp/a%20b/x.html' && ok "w: file:// は URL エンコード" || bad "w" "out=$OUT"

# x: PR 番号の Markdown リンクと素の URL が HTML でリンクになる (二重リンクにならない)
flag sy; FAKE_MODE=replink FAKE_OPEN=ok run sy
hf="$(ls "$SD"/reports/sy-*.html 2>/dev/null | tail -n 1)"
if [ -n "$hf" ] && grep -q '<a href="https://github.com/o/r/pull/51673">web #51673</a>' "$hf" \
   && grep -q '<a href="https://example.com/x">https://example.com/x</a>' "$hf" && ! grep -q '<a href="<a' "$hf" \
   && [ "$(grep -o 'pull/51673' "$hf" | wc -l | tr -d ' ')" = 1 ]; then ok "x: PR 番号リンクと URL が HTML でリンク"; else bad "x" "$(cat "$hf")"; fi
grep -q 'owner/repo#51673' "$GUARD" && grep -q '素の #番号' "$GUARD" && ok "y: judge プロンプトに PR リンク指示" || bad "y" "prompt"

# ---- 長い作業だけ報告を作る (経過時間は transcript の timestamp から) ----
ago() { date -u -r "$(( $(date +%s) - $1 ))" +%Y-%m-%dT%H:%M:%S.123Z 2>/dev/null || date -u -d "@$(( $(date +%s) - $1 ))" +%Y-%m-%dT%H:%M:%S.123Z; }
mktr() { # $1=開始から何秒前か -> パス。最後の実ユーザーメッセージの後に tool_result だけの user がある
  local f="$ROOT/tr_$1.jsonl"
  {
    printf '{"type":"user","timestamp":"%s","message":{"role":"user","content":"古い依頼"}}\n' "$(ago $(( $1 + 5000 )))"
    printf '{"type":"user","timestamp":"%s","message":{"role":"user","content":[{"type":"text","text":"今回の依頼"}]}}\n' "$(ago "$1")"
    printf '{"type":"user","timestamp":"%s","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"x","content":"ok"}]}}\n' "$(ago 1)"
  } >"$f"; echo "$f"
}
SHORT="$(mktr 30)"; LONG="$(mktr 700)"
NOTS="$ROOT/nots.jsonl"; echo '{"type":"user","message":{"role":"user","content":"依頼"}}' >"$NOTS"
TE="$HERE/../scripts/turn-elapsed.sh"
e="$("$TE" "$LONG")"; [ "$e" -ge 700 ] && [ "$e" -lt 720 ] && ok "z1: turn-elapsed は最後の実ユーザーメッセージから計算" || bad "z1" "e=$e"
[ -z "$("$TE" "$NOTS")" ] && [ -z "$("$TE" "$ROOT/none.jsonl")" ] && ok "z2: timestamp / transcript 無しは空" || bad "z2" ""

flag t1; FAKE_MODE=rephtml run t1 "$SHORT"
[ "$RC" -eq 0 ] && [ -z "$OUT" ] && ! ls "$SD"/reports/t1-* >/dev/null 2>&1 && [ "$(cnt t1)" = none ] && ok "z3: 閾値未満 ok:true -> 報告なし・systemMessage なし・許可" || bad "z3" "rc=$RC out=$OUT"
: >"$OPEN_CALLS"; flag t2; FAKE_MODE=rephtml run t2 "$LONG"
hf="$(ls "$SD"/reports/t2-*.html 2>/dev/null | tail -n 1)"; msg="$(printf '%s' "$OUT" | jq -r .systemMessage 2>/dev/null)"
[ -n "$hf" ] && printf '%s' "$msg" | grep -q "(file://$hf)" && ok "z4: 閾値以上 ok:true -> 報告 + file:// リンク" || bad "z4" "msg=$msg"
flag t3; export STOP_GUARD_MAX=1; FAKE_MODE=ngrep run t3 "$SHORT"; FAKE_MODE=ngrep run t3 "$SHORT"; unset STOP_GUARD_MAX
ls "$SD"/reports/t3-*.html >/dev/null 2>&1 && ok "z5: 上限到達は短くても報告" || bad "z5" "out=$OUT"
flag t4; FAKE_MODE=rephtml run t4 "$NOTS"
ls "$SD"/reports/t4-*.html >/dev/null 2>&1 && ok "z6: timestamp 無しは報告 (安全側)" || bad "z6" "out=$OUT"
flag t5; STOP_GUARD_REPORT_MIN_SECONDS=0 FAKE_MODE=rephtml run t5 "$SHORT"
ls "$SD"/reports/t5-*.html >/dev/null 2>&1 && ok "z7: MIN_SECONDS=0 なら短くても報告" || bad "z7" "out=$OUT"
# 開けた場合 / 開けなかった場合の両方でリンクが systemMessage に入る
for mode in ok fail; do
  flag "t6$mode"; FAKE_MODE=rephtml FAKE_OPEN=$mode run "t6$mode" "$LONG"
  hf="$(ls "$SD"/reports/t6$mode-*.html 2>/dev/null | tail -n 1)"; msg="$(printf '%s' "$OUT" | jq -r .systemMessage 2>/dev/null)"
  printf '%s' "$msg" | grep -q "\[$hf\](file://$hf)" && ok "z8: open=$mode でも systemMessage に Markdown リンク" || bad "z8" "mode=$mode msg=$msg"
done
# autonomous.sh off: 短ければ off だけ、長ければ報告を促す / 既存報告のリンク
SID=t7; OUT="$(AUTONOMOUS_TRANSCRIPT="$SHORT" auto off)"
[ "$OUT" = "autonomous mode: off" ] && ok "z9: off (短い) は off だけ" || bad "z9" "out=$OUT"
OUT="$(AUTONOMOUS_TRANSCRIPT="$LONG" auto off)"
printf '%s' "$OUT" | grep -q 'report needed' && ok "z10: off (長く報告無し) は報告を促す" || bad "z10" "out=$OUT"
SID=t2; : >"$OPEN_CALLS"; OUT="$(AUTONOMOUS_TRANSCRIPT="$LONG" FAKE_OPEN=fail auto off)"
printf '%s' "$OUT" | grep -q '(file://' && ! printf '%s' "$OUT" | grep -q 'report needed' && ok "z11: off (長く報告あり) は既存報告のリンク" || bad "z11" "out=$OUT"
SID=t7; OUT="$(AUTONOMOUS_TRANSCRIPT="$NOTS" auto off)"
printf '%s' "$OUT" | grep -q 'report needed' && ok "z12: off (時間不明) は安全側で報告" || bad "z12" "out=$OUT"

# ShellCheck を実行する (インストールされていれば)
if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck "$GUARD" "$AUTO" "$HERE/../scripts/open-report.sh" "$TE" "${BASH_SOURCE[0]}"; then ok "shellcheck"; else bad "shellcheck" "see output"; fi
else
  echo "SKIP: shellcheck not installed"
fi

# JSON の検証
for j in "$HERE/../hooks/hooks.json" "$HERE"/../.*-plugin/plugin.json; do
  jq . "$j" >/dev/null 2>&1 && ok "jq: ${j##*/../}" || bad "jq" "$j"
done

echo "---- passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
