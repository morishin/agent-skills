# agent-skills

morishin's [Agent Skills](https://agentskills.io) for development workflows.

## Skills

| Skill | Description |
|-------|-------------|
| [pr-review-loop](plugins/pr-review-loop/skills/pr-review-loop/SKILL.md) | Runs a review-and-fix loop with fresh, context-free reviewer subagents, tidies up commits, opens a Draft PR, and fixes CI until it passes. Marking the PR ready for review is left to a human. |

## Install

### Claude Code

Each skill is a separate plugin, so you can install only the ones you need.

```
/plugin install pr-review-loop --marketplace morishin/agent-skills
```

### Codex

```sh
codex plugin marketplace add morishin/agent-skills
```

Then install `pr-review-loop` from the `morishin` marketplace in the Plugins directory of the Codex app.

### Cursor

On a Teams or Enterprise plan, add `https://github.com/morishin/agent-skills` as a team marketplace and install `pr-review-loop`. Otherwise, clone this repository and copy `plugins/pr-review-loop` into `~/.cursor/plugins/local/`, then reload Cursor.

### npx skills

```sh
npx skills add morishin/agent-skills --skill pr-review-loop
```

### Manual

Copy `plugins/<plugin>/skills/<skill>/` into your agent's skill directory (e.g. `~/.claude/skills/`, `~/.codex/skills/`, `~/.cursor/skills/`).

## License

MIT
