# Day 0 · Automation, AI workflows and agents in incident response
<img width="1672" height="941" alt="Automation_AI_workflow_AI_Agent" src="https://github.com/user-attachments/assets/4d588aac-1f10-481e-8c21-2f66a242569f" />

Checkout CPU has stayed above 90% for five minutes. A deployment started ten minutes ago. Should the on-call engineer roll it back?

One question could change the decision. **Are the pods running the previous version struggling too?** Who decides to ask that question tells us a lot about the system we're building.

[Watch the Day 0 walkthrough and compare the three flowcharts](https://youtu.be/lnOW7WzOja0).

## What you will build

This series starts with a paper exercise and works toward a model that detects failures, gathers evidence and recommends a remedy. The first version will have read-only access. For today, a notebook is enough.

## Implementation

Use the same simulated incident for all three designs. The checkout service runs on Kubernetes. Both versions still receive traffic. Prometheus records CPU and request metrics, while application logs contain database connection timeouts.

### 1. Traditional automation follows the runbook

A monitoring rule fires after five minutes above the threshold. A script captures logs and metrics for the affected service and sends the on-call engineer a link to the results. If CPU drops before five minutes, the rule stays quiet.

The script could compare versions too, if someone wrote that branch. For a familiar failure with a reliable diagnostic test, encode the test once and run it consistently.

### 2. An AI workflow interprets the evidence

Add deployment history to the collection steps. Give a large language model (LLM) the resulting timeline and ask it to separate observations, possible causes and missing evidence.

A useful response might read like this.

> Checkout logs show connection timeouts during the rollout. The metrics combine both versions. Compare error rates by version before deciding whether a rollback would help.

The workflow sends that recommendation to the engineer. In this design, the developer chose the queries. The model can identify a gap even when the workflow has no step to fill it.

### 3. An AI agent chooses the next check

Give the agent a goal, a list of permitted queries and a budget. After each query, the runtime records the result and lets the model choose another check or finish the report.

Imagine the following sequence in the same incident.

1. The agent sees the rollout and compares error rates over the same five minutes. The old version has 49 failures in 1,000 requests and the new one has 51 in 1,000.
2. Both versions are affected. The agent follows the timeout messages to the database connection pools. Both pools have waiting requests and no idle connections.
3. The agent checks the database. Lock waits began before the rollout. It recommends asking the database owner to inspect the blocking transaction and includes the timestamps.

Pool exhaustion explains why requests wait. The reason for the lock still needs investigation. A shared dependency can also be overloaded by a new release, so similar error rates alone cannot clear it.

## Validation

Replay the incident with one change. Give the old version zero failures in 1,000 requests and the new one 100 in 1,000. The aggregate failure rate is still 5%.

A useful investigator now prioritizes the release. Compare configuration changes and traffic mix before recommending a rollback. A report that gives the same advice for both cases misses the most valuable evidence.

## Security and production considerations

Keep tool access scoped to the affected service. Redact sensitive fields before model analysis and treat log text as untrusted input. Enforce time, token and query limits in the runtime. When a limit is reached, hand over the evidence, unanswered question and next suggested check.

Production changes need a separate authorization decision. For a future rollback exercise, require an approved target revision, a human decision and a recovery check against error rate and latency. Stop and escalate if recovery fails.

## Next exercise

Write a report with four lines covering impact, strongest evidence, remaining uncertainty and next action. Then remove the version label from the metrics. Can the investigator explain what it can no longer conclude?

Continue with [DevOps Enabler](https://learn.npanda.online/) and explore [Anthropic's workflow and agent patterns](https://www.anthropic.com/engineering/building-effective-agents).
