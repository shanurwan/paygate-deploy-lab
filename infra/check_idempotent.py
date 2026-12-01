"""Fail unless a saved plan is empty, ignoring only attributes listed in
emulator-known-gaps.json (emulator storage gaps, not config drift)."""
import json, subprocess, sys

root, planfile = sys.argv[1], sys.argv[2]
gaps = json.load(open("emulator-known-gaps.json"))
plan = json.loads(subprocess.check_output(["terraform", f"-chdir={root}", "show", "-json", planfile]))
bad, tolerated = [], []
for rc in plan.get("resource_changes", []):
    actions = rc["change"]["actions"]
    if actions in (["no-op"], ["read"]):
        continue
    if actions != ["update"]:
        bad.append(f'{rc["address"]}: {actions}')
        continue
    before, after = rc["change"]["before"] or {}, rc["change"]["after"] or {}
    changed = sorted(k for k in set(before) | set(after) if before.get(k) != after.get(k))
    allowed = set(gaps.get(rc["type"], []))
    extra = [k for k in changed if k not in allowed]
    (bad if extra else tolerated).append(f'{rc["address"]}: {extra or changed}')
for t in tolerated:
    print(f"   tolerated emulator gap: {t}")
if bad:
    print("   NOT idempotent:")
    for b in bad:
        print(f"     {b}")
    sys.exit(1)
print("   idempotent: second plan has no changes" + (" beyond known emulator gaps" if tolerated else ""))
