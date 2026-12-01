"""Fail the CI drill unless a deploy under load was invisible to the till:
no extra charges at the acquirer and no payment left with an unknown outcome."""
import json
import sys

d = json.load(open(sys.argv[1]))
ledger = d["acquirer_ledger"]
problems = []
if ledger.get("extra_charges", 0) != 0:
    problems.append(f'{ledger["extra_charges"]} extra charges at the acquirer')
if d["outcome_unknown_at_till"] != 0:
    problems.append(f'{d["outcome_unknown_at_till"]} payments with unknown outcome at the till')
if d["approved"] + d["declined"] < 0.95 * d["purchases_started"]:
    problems.append(f'only {d["approved"] + d["declined"]} of {d["purchases_started"]} purchases completed')
if problems:
    print("drill failed: " + "; ".join(problems))
    sys.exit(1)
print(f'drill passed: {d["purchases_started"]} purchases, 0 extra charges, 0 unknown outcomes, p99 {d["latency_p99"]}')
