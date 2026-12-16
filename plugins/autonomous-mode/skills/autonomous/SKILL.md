---
name: autonomous
description: Turns autonomous mode on or off for the current session (/autonomous on|off|status|report). While on, a Stop hook has an LLM judge whether the requested task is complete and blocks stopping until it is (up to a retry limit). Use only when the user explicitly asks with /autonomous; never enable it on your own.
disable-model-invocation: true
argument-hint: on|off|status|report
allowed-tools: Bash("${CLAUDE_PLUGIN_ROOT}/scripts/autonomous.sh" *)
---

Handle `/autonomous on|off|status`. Only act on an explicit user request. If the argument is missing or unknown, print the usage and do nothing.

The plugin's Stop hook (`scripts/stop-guard.sh`) is registered whenever the plugin is enabled, but it does nothing unless a flag file exists for the current session. The flag is per session, so other sessions are unaffected.

## Commands

Run the bundled script with Bash. Do not build your own shell commands, and do not delete files:

`"${CLAUDE_PLUGIN_ROOT}/scripts/autonomous.sh" on|off|status|report`

The script reads the session ID from `CLAUDE_CODE_SESSION_ID` (the Stop hook receives the same ID as `session_id`). If it fails because the ID is missing or invalid, tell the user that autonomous mode cannot be managed for this session, and stop. Do not guess an ID.

State lives in `${TMPDIR:-/tmp}/autonomous-mode/`: `<session-id>.flag` (epoch seconds, or `off`), `<session-id>.count` (managed by the hook and the script), and `reports/`. A flag that is not a number or is older than 24 hours is invalid; the hook deletes it and does nothing.

- **on**: run the script with `on`. Then tell the user: autonomous mode is on for 24 hours; the Stop hook has an LLM judge whether the requested task is complete and blocks stopping until it is, up to `STOP_GUARD_MAX` times (default 5). The judgment needs the `claude` CLI; if the judgment fails, the hook allows stopping instead of blocking.
- **off**: run the script with `off` and show its output. The script decides whether a report is warranted (the elapsed time of the current turn, computed from the transcript, is at least `STOP_GUARD_REPORT_MIN_SECONDS`, default 600; unknown counts as long). If the output is only `autonomous mode: off`, stop there: do not summarize anything. If it prints `report needed:`, summarize the work done in this session yourself as a human-facing report in the format below (do not call the stop hook), and save it with the Write tool to the report dir printed by the script as both `<session-id>-<epoch>.md` and `<session-id>-<epoch>.html` (a complete HTML document of the same content; no scripts or external resources). Then run `"${CLAUDE_PLUGIN_ROOT}/scripts/open-report.sh" <html absolute path>` (opens the default browser; it prints a one-line result plus a clickable file:// Markdown link, in both cases). If the script printed a `report (HTML)` link instead, a report already exists; just show the output. Do NOT print the report body in the conversation: show only a one-line summary and the file:// link of the HTML.
- **report**: run the script with `report` and show the output (it always prints the latest report's locations and a clickable file:// link, and opens the HTML; it does not print the body).
- **status**: run the script with `status` and show the output.

## Report format

When the hook finishes (judged complete and the turn took at least `STOP_GUARD_REPORT_MIN_SECONDS` seconds (default 600; short turns produce no report and no message; unknown elapsed time counts as long), or stopped at the retry limit regardless of length), it saves a human-facing report to `$dir/reports/<session-id>-<epoch>.md` and `.html`, opens the HTML in the default browser (`open`; if that is unavailable or fails, a file:// link is shown instead), and puts only a one-line summary and the clickable file:// Markdown link in the hook's `systemMessage` (whether or not the browser opened) (never the body). Showing the report in a Claude browser tab is not possible from a command hook. The report is produced by the same judge call (`report` and `report_html` fields of the JSON). Structure, in order: 1. conclusion (1-2 sentences), 2. completed work (table: item | result), 3. changed files (table: file | content), 4. verification (bullets; test counts), 5. remaining issues (bullets, or "none"), 6. decisions needed (bullets, omit if none). Keep every item short.

## Notes

- The judge is `claude -p --model sonnet`, given the first user message (the request), the last assistant message, and the transcript path (it may read it with the Read tool). It runs with `AUTONOMOUS_JUDGE=1` so its own Stop hook does nothing.
- The hook always exits 0 itself, requires `jq`, and does nothing if `jq` is missing.
- When the retry limit is hit, the hook lets Claude stop and resets the counter.
