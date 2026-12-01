# paygate-deploy-lab

What a routine deploy does to card payments in flight, measured on ECS Fargate behind a
Network Load Balancer, and which fix stops the duplicate charges.

## The problem

Payment terminals keep a WebSocket session open to a cloud payment gateway. A deploy replaces the
gateway's tasks. If a session drops while a payment is in flight, the terminal can't tell whether
the card was charged. The cashier presents the card again, the terminal sends it as a new payment,
and an acquirer that charges on receipt charges the card twice.

## Results on AWS

ECS Fargate (3 ARM64 tasks) behind a TLS Network Load Balancer in ap-southeast-2. 200 terminals
connected over the internet from Malaysia (about 240 ms round trip). Each run lasted 11 minutes,
covered about 45,500 purchases and two rolling deploys. A simulated acquirer counted every charge.

| Gateway drain | Terminals | Purchases | Charged twice | Outcome unknown at the till | Worst latency |
|---|---|---:|---:|---:|---:|
| off | legacy | 45,509 | **231** | 400 | 6.2 s |
| on | legacy | 45,595 | **0** | 248 | 8.1 s |
| off | resilient | 45,728 | **0** | 0 | 12.3 s |
| on | resilient | 45,317 | **0** | 0 | 8.8 s |

*Legacy* terminals can't be updated: when a session drops mid-payment they show "outcome unknown"
and the card is presented again under a new payment key. *Resilient* terminals reconnect and resend
the same key, and the gateway answers from its idempotency record. Raw numbers per run, with
timelines and the ECS service events, are in [`results/aws/`](results/aws).

What the numbers show:

1. **Two routine deploys without a drain charged 231 cards twice.**
2. **Draining the gateway stops the double charges, but not the "outcome unknown" screens.** A
   legacy terminal ignores the goaway, so a payment it sends just as the gateway closes the session
   is never processed. The ledger confirms none of those 248 payments was charged: charges equal
   approved purchases exactly (45,131). The cashier still sees "unknown" and presents the card
   again.
3. **Only the terminal resuming with the same key removes both.** With the drain on as well, only
   48 sessions had to resume instead of 400, and the worst latency fell from 12.3 s to 8.8 s.
4. **"Service stable" is not the end of a deploy.** ECS reported the service stable 80–140 s before
   the old tasks got SIGTERM. The NLB keeps existing connections on a deregistering target for the
   deregistration delay (150 s here), and ECS stops the task only after that. Anything that treats
   `aws ecs wait services-stable` as "sessions have moved" is early by that much.

## How it works

- `cmd/gateway`: Go WebSocket gateway. One record per payment key in DynamoDB, created with a
  conditional write, so a resent key never reaches the acquirer twice. A payment left pending (a
  task died mid-authorisation) is resolved with a status inquiry before any retry. On SIGTERM with
  `DRAIN=on`, it reports not ready, keeps serving for a delay, sends a goaway to every session,
  answers new payments with "retry", finishes payments in flight and then closes the sessions.
- `cmd/acquirer`: a simulated acquirer. It is deliberately not idempotent: it charges on receipt,
  takes 0.8–2.5 s, supports a status inquiry and keeps a ledger of every charge.
- `cmd/loadgen`: the terminal fleet (legacy or resilient). It prints one JSON summary including the
  acquirer ledger.

## Infrastructure

All in Terraform (`infra/`):

- `modules/ws-service`: the ECS service behind the NLB. The settings that matter for long-lived
  sessions are `stopTimeout` 120 s, a target group deregistration delay of 150 s with connection
  termination off (a precondition fails the plan if the delay is shorter than the stop timeout),
  TLS 1.2+ on the listener, and the deployment circuit breaker with rollback.
- `live/org`, `live/shared`, `live/workload`: a multi-account layout. It has AWS Organizations with
  OUs that split workloads by PCI DSS scope, SCPs, an organisation CloudTrail, an image registry in
  a shared account, uat and prod as workspaces, GitHub OIDC roles limited to one repository and
  environment, and a site-to-site IPsec VPN to the acquirer (BGP or static routes).
- `policy/`: PCI DSS 4.0 checks in Rego (conftest) run on every plan: encryption, key rotation,
  TLS policy, VPN crypto, no IAM users, OIDC scoping, log retention, flow logs, rollback and drain
  settings. Exceptions need an owner and an expiry date.
- `live/sandbox`: the single-account setup that produced the results above, using the same
  `ws-service` module.

## What is tested where

- **AWS** (`drill/aws-*.sh`): the deploy drill above.
- **CI, AWS emulator** ([Moto](https://github.com/getmoto/moto)): the whole multi-account stack is
  applied, a second plan must be empty, and the PCI DSS checks run on the plans. A free-plan AWS
  account can't create VPN connections, so the VPN is tested only here. Moto lacked the static
  VPN route APIs, so I added them in
  [getmoto/moto#10627](https://github.com/getmoto/moto/pull/10627); until that ships, CI runs the
  VPN with BGP.
- **CI, kind**: a short version of the drill on every change (drain on, resilient terminals), which
  must end with no duplicate charges and no unknown outcomes.
- **Go tests**: same key charged once, concurrent resends, a stale pending payment authorised once,
  a pending payment recovered by inquiry, drain finishing in-flight work.

## Run it

```sh
go test -race ./...                      # gateway tests
infra/emulator.sh                        # whole stack on Moto, idempotency check

drill/aws-up.sh                          # sandbox in ap-southeast-2 (needs AWS credentials)
drill/aws-run.sh my-run on legacy        # NAME DRAIN CLIENT [TERMINALS] [SECONDS]
drill/aws-down.sh                        # destroy everything
```

While it is up the sandbox costs roughly $0.20–0.25 an hour (Fargate tasks, the NLB and public
IPv4 addresses).

## Limits

- One run per cell, from one client location. The duplicate count will vary between runs; whether
  it is zero won't.
- The sandbox cuts cost: tasks in public subnets with public IPs (no NAT gateway), the acquirer as
  a container in the VPC instead of behind the VPN, and a self-signed certificate authority.
- The acquirer is simulated: fixed latency range and a deterministic decline rule.
