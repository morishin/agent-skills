---
name: autonomous
description: Turns autonomous mode on or off for the current session (/autonomous on|off|status|report). While on, a Stop hook has an LLM judge whether the requested task is complete and blocks stopping until it is (up to a retry limit). Use only when the user explicitly asks with /autonomous; never enable it on your own.
disable-model-invocation: true
argument-hint: on|off|status|report
allowed-tools: Bash
---

Handle `/autonomous on|off|status`. Only act on an explicit user request. If the argument is missing or unknown, print the usage and do nothing.

The plugin's Stop hook (`scripts/stop-guard.sh`) is registered whenever the plugin is enabled, but it does nothing unless a flag file exists for the current session. The flag is per session, so other sessions are unaffected.

## Session ID

Claude Code exports `CLAUDE_CODE_SESSION_ID` to Bash tool commands (confirmed in a real environment). The Stop hook receives the same ID as `session_id` on stdin. If the variable is empty, do not guess: tell the user that autonomous mode cannot be enabled for this session, and stop. (Fallback idea: the newest `*.jsonl` file name under `~/.claude/projects/<project>/` is the session ID, but this is racy with concurrent sessions, so do not use it automatically.)

## Flag files

Directory: `${TMPDIR:-/tmp}/autonomous-mode/`

- `<session-id>.flag`: created time as epoch seconds (one line)
- `<session-id>.count`: number of blocks so far (managed by the hook)

A flag older than 24 hours is invalid; the hook deletes it and does nothing.

## Commands

Run these with Bash. Use the same shell prelude for all of them:

```bash
sid="${CLAUDE_CODE_SESSION_ID:-}"
[ -n "$sid" ] || { echo "CLAUDE_CODE_SESSION_ID is not set; cannot manage autonomous mode"; exit 1; }
safe="$(printf '%s' "$sid" | tr -c 'A-Za-z0-9_-' '_')"
dir="${TMPDIR:-/tmp}/autonomous-mode"
flag="$dir/$safe.flag"; count="$dir/$safe.count"
```

- **on**: `mkdir -p "$dir" && date +%s >"$flag"`. (Do not delete files here; the hook resets the count itself.) Then tell the user: autonomous mode is on for 24 hours; the Stop hook has an LLM judge whether the requested task is complete and blocks stopping until it is, up to `STOP_GUARD_MAX` times (default 5). The judgment needs the `claude` CLI; if the judgment fails, the hook allows stopping instead of blocking.
- **off**: `rm -f "$flag" "$count"`, then report it is off. Then, if there is no report yet for this session, summarize the work done in this session yourself as a human-facing report in the format below (do not call the stop hook), save it to `$dir/reports/$safe-$(date +%s).md`, and show it.
- **report**: show the latest report for this session: `latest="$(ls -t "$dir"/reports/"$safe"-*.md 2>/dev/null | head -n 1)"; [ -n "$latest" ] && cat "$latest" || echo "no report"`.
- **status**: if `$flag` exists, read the epoch, report on and the remaining time (24h minus elapsed), or report it as expired when over 24 hours. Otherwise report off.

## Report format

When the hook finishes (judged complete, or stopped at the retry limit), it saves a human-facing Markdown report to `$dir/reports/<session-id>-<epoch>.md` and shows it via the hook's `systemMessage` (the path is also printed to stderr). The report is produced by the same judge call (`report` field of the JSON). Structure, in order: 1. conclusion (1-2 sentences), 2. completed work (table: item | result), 3. changed files (table: file | content), 4. verification (bullets; test counts), 5. remaining issues (bullets, or "none"), 6. decisions needed (bullets, omit if none). Keep every item short.

## Notes

- The judge is `claude -p --model sonnet`, given the first user message (the request), the last assistant message, and the transcript path (it may read it with the Read tool). It runs with `AUTONOMOUS_JUDGE=1` so its own Stop hook does nothing.
- The hook always exits 0 itself, requires `jq`, and does nothing if `jq` is missing.
- When the retry limit is hit, the hook lets Claude stop and resets the counter.
