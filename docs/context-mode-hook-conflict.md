# RTK + context-mode Hook Ordering Conflict

## Issue

[#969](https://github.com/rtk-ai/rtk/issues/969) — Claude Code ignores RTK rewrites even with global install.

`rtk discover` shows ~842K tokens/week of missed savings across 5,029 commands (`git diff`, `grep -n`, `find`, `head`, `ls -la`, etc.) that RTK already supports but never intercepts.

## Root Cause

`rtk init -g` and context-mode both register **separate** `PreToolUse` entries that match `Bash`:

```json
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "Bash|WebFetch|Read|Grep|Agent|Task|...",
        "hooks": [{ "command": "node .../context-mode/.../pretooluse.mjs" }]
      },
      {
        "matcher": "Bash",
        "hooks": [{ "command": "/Users/.../.claude/hooks/rtk-rewrite.sh" }]
      }
    ]
  }
}
```

Claude Code processes these as **separate entries**. When entry [0] (context-mode) returns a non-null response for Bash — even just `additionalContext` guidance on the first Bash call per session — it can short-circuit or improperly merge with entry [1]'s `updatedInput` from RTK. The result: RTK's command rewrite (`git diff` → `rtk git diff`) is silently dropped.

### How context-mode's Bash routing works

For a regular Bash command (e.g. `git diff`):

1. **First Bash call per session**: returns `{ additionalContext: "<tip>Use ctx_batch_execute...</tip>" }` — a non-null response
2. **Subsequent Bash calls**: returns `null` (guidance throttled to once per session)
3. **curl/wget/gradle/maven**: returns `{ action: "modify", updatedInput: { command: "echo 'blocked...'" } }` — completely replaces the command

When context-mode returns a non-null response in entry [0], Claude Code may treat that as the definitive hook response, preventing RTK's `updatedInput` + `permissionDecision: "allow"` from being applied in entry [1].

## Fix

Merge both hooks into a **single entry** for Bash, with RTK first. Split context-mode's non-Bash matchers into their own entry:

```json
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "Bash",
        "hooks": [
          { "command": "/Users/.../.claude/hooks/rtk-rewrite.sh" },
          { "command": "node .../context-mode/.../pretooluse.mjs" }
        ]
      },
      {
        "matcher": "WebFetch|Read|Grep|Agent|Task|...",
        "hooks": [{ "command": "node .../context-mode/.../pretooluse.mjs" }]
      }
    ]
  }
}
```

### Why this works

Within a single entry's `hooks` array, all hooks fire and their outputs **properly merge** (non-conflicting fields are additive, conflicting fields use last-writer-wins):

| Command | RTK output | context-mode output | Merged result |
|---|---|---|---|
| `git diff` | `updatedInput: "rtk git diff"`, `permissionDecision: "allow"` | `additionalContext: "..."` (first call) or `null` | Both apply — non-conflicting fields |
| `curl -s url` | `updatedInput: "rtk curl ..."` | `updatedInput: "echo 'blocked...'"` | context-mode wins (last writer) — correct, curl should go to sandbox |
| `git commit -m "msg"` | exit 1 (no RTK equivalent) → no output | `null` | Passthrough — correct |

### Why RTK must fire first

- RTK sets `permissionDecision: "allow"` + `updatedInput` for rewritable commands
- context-mode's Bash handler only provides guidance (`additionalContext`) for normal commands, or blocks specific commands (curl/wget/gradle)
- If context-mode fires first and blocks a command, RTK's rewrite of that command is wasted work but harmless (context-mode's output overwrites it)
- If RTK fires first and rewrites, context-mode sees the tool input as-is (unchanged from Claude's perspective) and returns its non-conflicting guidance

## Automation

Run `scripts/fix-hook-order.sh` after any `rtk init -g`:

```bash
rtk init -g && ./scripts/fix-hook-order.sh
```

Or check current state:

```bash
./scripts/fix-hook-order.sh --check
```

## Re-clobber risks

| Event | Reverts fix? | Mitigation |
|---|---|---|
| `rtk init -g` | **Yes** — recreates separate Bash entry | Run `fix-hook-order.sh` after |
| context-mode self-heal | No — only fixes `Task→Agent\|Task` matcher and updates `pretooluse.mjs` path | None needed |
| context-mode plugin update | Possibly — if it re-registers its hook | Run `fix-hook-order.sh` after |

## Upstream fix recommendation

`rtk init -g` should detect existing Bash-matching entries in `settings.json` and **append** its hook command into that entry's `hooks` array rather than creating a new entry. This would make RTK compatible with any other PreToolUse plugin out of the box.
