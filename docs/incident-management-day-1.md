# Day 1 · Architecture of an AI Agent for Autonomous Incident Management

Published: 2026-12-23

I took one label off yesterday’s checkout metrics. The failure rate stayed at 5%. Suddenly I couldn’t answer the question I’d asked about the rollout.

In [Day 0](incident-management-day-0.md), I compared automation, an AI workflow and an agent. Today I’m opening up the agent box. If the model asks for errors by version and the monitoring system returns a single number, who notices the difference?

[Watch the Day 0 walkthrough](https://youtu.be/lnOW7WzOja0).

## What you will build

Trace one read-only investigation from a Kubernetes alert to an on-call handoff. The architecture is a proposal. The small Python exercise below tests one decision using simulated data. It makes no network calls and needs no cluster or model credentials.

## Architecture
<img width="1106" height="864" alt="Architecture_of_an_AI_Agent-Inside_AI_Agent" src="https://github.com/user-attachments/assets/c7a91769-c5d8-44ff-b639-9bcc11db8f06" />



I put the **orchestrator** in the middle because it owns the investigation from one model call to the next. Follow the arrows starting at the top.

1. **Trigger and goal.** The CPU alert tells me when to start. My goal is to determine whether checkout failures are concentrated on the new release. A CPU threshold alone can’t tell me that.
2. **Instructions, state and memory.** Instructions require a read-only investigation. State holds this incident’s time window, queries and results. Memory might supply a runbook from an earlier incident. I’d use it to suggest a check, never as evidence about today’s traffic.
3. **LLM.** Given that context and the available tools, the model can request failure counts and request totals grouped by version. The request describes an action. It carries no production credentials.
4. **Guardrails and policies.** The runtime checks the caller’s service scope, time range and remaining query budget. A rollback request stops here because this version of the agent has no write access.
5. **Tool executor and external environment.** A monitoring adapter queries Prometheus using a scoped identity. It returns the actual labels, counts and time window, including any warnings.
6. **Observation and final response.** The runtime records what came back. If the comparison is missing, the model can propose another permitted source or hand the unanswered question to the engineer.

## Implementation

### A successful query can still leave the question open

Here are two possible versions of the same five minutes from Day 0. Each release served 1,000 requests.

| Simulated case | Old release | New release | Combined |
| --- | ---: | ---: | ---: |
| Both affected | 49 failures | 51 failures | 100 / 2,000 |
| New release only | 0 failures | 100 failures | 100 / 2,000 |

In the first case I’d follow the connection timeouts and inspect database waits. In the second I’d check the release configuration and traffic mix. Both investigations start with the same aggregate.

Prometheus aggregation can remove labels. If a dashboard query summed across versions, the executor might recover the split from the underlying series. If the source never recorded a version, grouping by it cannot recover that information.

### Check the evidence before asking the model again

I’d put this small check in the monitoring adapter. It expects a mapping of release names to pairs of failed and total requests for the same window. The adapter must verify that window before calling it.

```python
def compare(rows, old, new):
    if old == new or old not in rows or new not in rows:
        return "Version comparison unavailable"
    rates = {}
    for version in (old, new):
        failed, total = rows[version]
        if total <= 0 or not 0 <= failed <= total:
            return "Check request counts"
        rates[version] = failed / total
    return rates

def checkout(rows):
    return compare(rows, "v1", "v2")

assert checkout({"all": (100, 2000)}) == "Version comparison unavailable"
assert checkout({"v1": (49, 1000), "v2": (51, 1000)}) == {"v1": .049, "v2": .051}
assert checkout({"v1": (0, 1000), "v2": (100, 1000)}) == {"v1": 0, "v2": .1}
assert checkout({"v1": (0, 0), "v2": (100, 1000)}) == "Check request counts"
```

## Validation

Save the block as `compare.py` and run `python3 compare.py`. A clean exit means all four assertions passed. The last one matters during a rollout. An old release receiving zero traffic gives us no baseline. Recording a 0% failure rate would make it look healthy.

Now trace the missing-label case through the diagram. The executor returns the aggregate. The runtime saves the missing comparison in state so the agent can avoid repeating the same query. If a request log records the release and covers comparable traffic, the agent can request that breakdown. Otherwise I’d want this handoff.

> **Impact** — 100 of 2,000 checkout requests failed in five minutes.<br>
> **Evidence** — Both releases were serving traffic during the rollout.<br>
> **Unknown** — The available metric combines both releases.<br>
> **Next action** — Ask the on-call engineer to check release-tagged request logs before considering rollback.

## Security and production considerations

Read-only access still exposes data. Limit the executor to approved queries, redact sensitive fields and treat log messages as untrusted input. Record the tool request, policy decision and evidence source. Set an investigation deadline so a missing label cannot trigger an endless search.

The example assumes complete counts and comparable traffic. Retries, sampling or a canary serving a different customer group can distort the comparison. Even a clear difference in rates doesn’t establish causality.

<img width="702" height="1121" alt="image" src="https://github.com/user-attachments/assets/3c793af4-a42d-4ad8-89a5-da625ee33298" />


## What I learned

I started by drawing the path from the LLM to the tool. The arrow I’d spend more time on now is the one from **Observation** back to **Agent Runtime**. That’s where I can capture what the query actually answered and what I still need to find out.

For Day 2 I’d like to explore how the agent chooses between another query and a human handoff when it has one check left.

## References

- [Prometheus aggregation operators](https://prometheus.io/docs/prometheus/latest/querying/operators/#aggregation-operators)
- [OpenAI function calling guide](https://platform.openai.com/docs/guides/function-calling)
- [Kubernetes recommended labels](https://kubernetes.io/docs/concepts/overview/working-with-objects/common-labels/)
