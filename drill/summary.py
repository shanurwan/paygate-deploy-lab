"""One line per drill run: what the till saw and what the acquirer charged."""
import json
import sys

d = json.load(open(sys.argv[1]))
l = d["acquirer_ledger"]
print(
    f'{sys.argv[2]:28} started={d["purchases_started"]} approved={d["approved"]} '
    f'unknown_at_till={d["outcome_unknown_at_till"]} extra_charges={l.get("extra_charges")} '
    f'dup_purchases={l.get("purchases_charged_twice_or_more")} resumed={d["resumed_same_key"]} '
    f'retry={d["retry_from_draining_pod"]} p99={d["latency_p99"]} max={d["latency_max"]} '
    f'unfinished={d["unfinished"]}'
)
