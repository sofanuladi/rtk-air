#!/usr/bin/env bash
# fix-hook-order.sh — Merge RTK + context-mode into a single Bash PreToolUse entry.
#
# Problem:  `rtk init -g` creates a SEPARATE PreToolUse entry for Bash.
#           When context-mode already has a Bash matcher in its own entry,
#           Claude Code's hook output merging breaks — context-mode's
#           response can short-circuit RTK's updatedInput, silently
#           dropping the rewrite (git diff → rtk git diff).
#
# Fix:      Put both hooks in ONE entry (RTK first, context-mode second).
#           Split context-mode's non-Bash matchers into their own entry.
#
# Usage:    Run after `rtk init -g` or whenever discover shows missed savings.
#             ./scripts/fix-hook-order.sh
#             ./scripts/fix-hook-order.sh --check   # dry-run, exit 0=ok 1=needs fix
#
# Requires: python3 (ships with macOS), jq (optional, for --check)

set -euo pipefail

SETTINGS="$HOME/.claude/settings.json"

if [[ ! -f "$SETTINGS" ]]; then
  echo "[fix-hook-order] ERROR: $SETTINGS not found." >&2
  exit 1
fi

# ── Check mode ──────────────────────────────────────────────
if [[ "${1:-}" == "--check" ]]; then
  python3 -c "
import json, sys

settings = json.load(open('$SETTINGS'))
hooks = settings.get('hooks', {}).get('PreToolUse', [])

# Find entries that match Bash
bash_entries = [e for e in hooks if 'Bash' in (e.get('matcher') or '')]

if len(bash_entries) == 0:
    print('[fix-hook-order] No Bash hook entries found.')
    sys.exit(1)

if len(bash_entries) == 1:
    entry = bash_entries[0]
    cmds = [h.get('command', '') for h in entry.get('hooks', [])]
    has_rtk = any('rtk' in c for c in cmds)
    has_cm  = any('context-mode' in c or 'pretooluse' in c for c in cmds)
    rtk_idx = next((i for i, c in enumerate(cmds) if 'rtk' in c), -1)
    cm_idx  = next((i for i, c in enumerate(cmds) if 'context-mode' in c or 'pretooluse' in c), -1)

    if has_rtk and has_cm and rtk_idx < cm_idx and entry.get('matcher') == 'Bash':
        print('[fix-hook-order] OK: RTK and context-mode merged in correct order.')
        sys.exit(0)
    elif has_rtk and not has_cm:
        print('[fix-hook-order] OK: RTK-only Bash entry (no context-mode conflict).')
        sys.exit(0)
    else:
        print('[fix-hook-order] NEEDS FIX: single entry but wrong order or matcher too broad.')
        sys.exit(1)

# Multiple Bash entries → definitely needs fix
print(f'[fix-hook-order] NEEDS FIX: {len(bash_entries)} separate Bash-matching entries.')
sys.exit(1)
"
  exit $?
fi

# ── Fix mode ────────────────────────────────────────────────
echo "[fix-hook-order] Fixing hook order in $SETTINGS ..."

# Back up
cp "$SETTINGS" "$SETTINGS.bak.$(date +%s)"

python3 -c "
import json, sys, os

settings = json.load(open('$SETTINGS'))
hooks = settings.get('hooks', {}).get('PreToolUse', [])

if not hooks:
    print('[fix-hook-order] No PreToolUse hooks found. Nothing to fix.')
    sys.exit(0)

# Collect all hook commands and their matchers
rtk_hook = None
cm_hook = None
non_bash_matchers = set()

for entry in hooks:
    matcher = entry.get('matcher', '')
    for h in entry.get('hooks', []):
        cmd = h.get('command', '')
        if 'rtk-rewrite' in cmd or ('rtk' in cmd and 'hook' in cmd.lower()):
            rtk_hook = h
        elif 'pretooluse.mjs' in cmd or 'context-mode' in cmd:
            cm_hook = h
            # Collect non-Bash matchers from context-mode's entry
            for m in matcher.split('|'):
                m = m.strip()
                if m and m != 'Bash':
                    non_bash_matchers.add(m)

if not rtk_hook:
    print('[fix-hook-order] No RTK hook found. Run rtk init -g first.')
    sys.exit(1)

# Build new PreToolUse array
new_hooks = []

# Entry 1: Bash — RTK first, then context-mode (if present)
bash_entry = {
    'matcher': 'Bash',
    'hooks': [rtk_hook]
}
if cm_hook:
    bash_entry['hooks'].append(cm_hook)
new_hooks.append(bash_entry)

# Entry 2: Non-Bash matchers for context-mode (if any)
if cm_hook and non_bash_matchers:
    new_hooks.append({
        'matcher': '|'.join(sorted(non_bash_matchers)),
        'hooks': [cm_hook]
    })

# Preserve any other entries (not RTK, not context-mode)
for entry in hooks:
    dominated = all(
        'rtk' in h.get('command', '') or
        'pretooluse' in h.get('command', '') or
        'context-mode' in h.get('command', '')
        for h in entry.get('hooks', [])
    )
    if not dominated:
        new_hooks.append(entry)

settings['hooks']['PreToolUse'] = new_hooks

with open('$SETTINGS', 'w') as f:
    json.dump(settings, f, indent=2)
    f.write('\n')

print('[fix-hook-order] Done. New hook structure:')
for i, e in enumerate(new_hooks):
    cmds = [os.path.basename(h.get('command','').split('/')[-1]) for h in e.get('hooks',[])]
    print(f'  [{i}] matcher=\"{e[\"matcher\"]}\"  hooks={cmds}')
print()
print('Restart Claude Code for changes to take effect.')
"
