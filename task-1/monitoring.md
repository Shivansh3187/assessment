# Placement portal monitoring plan

[Back to deployment and delivery](README.md)

The on-call engineer watches the production dashboard from 08:45 until the queue drains. The two API targets are **p95 below 800 ms** and **fewer than 1% HTTP 5xx responses**. A separate panel measures whether accepted applications actually reach PostgreSQL.

## What counts

Use a dedicated production ALB for the API. Count each HTTP attempt, including retries. Exclude internal probes and marked synthetic checks from the final student traffic report. Use the same population for each ratio’s numerator and denominator. Show all routes together and the submission route separately. Split diagnostics by zone and release.

- **Latency.** Measure time at the service edge from receiving a request until response headers are sent. For each valid ALB log entry add `request_processing_time + target_processing_time + response_processing_time` in seconds, then multiply by 1,000. Exclude negative sentinel times from percentiles and count those entries separately as failed timings. Collect real client timing in synthetic checks to see DNS, TLS and internet delays.
- **5xx rate.** Compute `100 × count(500 ≤ elb_status_code ≤ 599) / count(all final HTTP responses)`. Use the final ALB status once, including errors made before a target was chosen. Track connection failures, invalid status 000 and timeouts separately. Never classify missing data or an empty window as a pass.
- **Window.** Compute p95 from individual observations and the error fraction from total counts in each rolling five-minute window, updated every minute. Also report the whole 09:00–09:30 period. Never average percentiles or minute percentages. At 360,000 responses, 3,600 errors is exactly 1% and fails. At most 3,599 pass.

ALB access logs are delayed and delivered on a best-effort basis. Use them to reconcile the live indicators below and identify gaps. For rehearsal, the load generator’s full request record is the acceptance evidence. Report missing log coverage explicitly.

## Alarms and first actions

CloudWatch evaluates the following live metrics. Emit queue acceptance, commit lag, processed counts and a heartbeat through CloudWatch Logs embedded metrics. Count inserts and confirmed duplicates in `ProcessedCount`. Use one-minute periods unless stated otherwise. Send warnings to the release channel and page the on-call engineer for critical alarms. Stop further releases during an incident.

| Signal | Trigger and window | First action |
| --- | --- | --- |
| API latency, `AWS/ApplicationELB TargetResponseTime` p95 | Warn at ≥0.65 s for 3 of 5 minutes. Page at ≥0.80 s for 2 of 3 minutes or a breached five-minute edge window. | Split by route and zone. Check healthy targets, CPU and SQS send time. Add tasks for CPU pressure, inspect DB waits for slow reads, or revert a correlated release. |
| API 5xx, live estimate below | Warn at ≥0.5% for 3 of 5 minutes. Page at ≥1% for 2 of 3 minutes or a breached five-minute response window. | Separate ALB failures from target failures. For ALB 503s check target health, ports and readiness. For target 5xx compare release, queue errors and DB timeouts. Roll back a bad revision. |
| Zone capacity, `HealthyHostCount` by AZ and target group | During the peak, minimum <6 in either zone for 2 minutes. Page immediately on zero in one 1-minute period. | Check ECS placement and subnet IP space. Confirm the surviving zone handles the peak and keep the scheduled minimum. |
| Queue progress, `ApproximateAgeOfOldestMessage` and `ApproximateNumberOfMessagesVisible` | Warn at age >30 s for 2 minutes. Page at age >120 s for 2 minutes or any visible dead letter in one minute. | Check writer logs and RDS failover events. Restore DB connectivity before adding consumers. Isolate poison messages and redrive after fixing the cause. |
| Completion, custom `CommitLagMs` p95 and `ProcessedCount` | Warn at p95 >10 s for 3 minutes. Page when the backlog persists for 2 minutes with neither a commit nor a duplicate confirmation. | Trace a synthetic receipt to the writer. Confirm the commit happened before SQS deletion. Compare incoming and drained rates while recovering. |
| DB pressure, `DatabaseConnections` and RDS events | Warn above 80% of the safe connection budget for 5 minutes. Page on failover event. | Close stale connections, refresh DNS and retry with jitter. Limit writer concurrency during recovery and watch queue age. |
| Blind spots, synthetic HTTPS check and telemetry heartbeat | Run every minute. Page on 2 consecutive failed probes, a missing heartbeat for 2 minutes or any ALB 5xx with no routed traffic. | Verify from a second network, inspect DNS and certificate expiry, then check telemetry delivery and ALB targets. |

**Live estimate.** Using one ALB dimension and `Sum` for each counter, calculate

```text
100 × (HTTPCode_ELB_5XX_Count + HTTPCode_Target_5XX_Count) / RequestCount
```

Treat omitted zero-only error counters as zero only when traffic telemetry is present. Guard the denominator and alert separately if it is zero. The two error counts come from different sources. `RequestCount` can omit requests rejected before target selection, so this is an alarm proxy. Likewise `TargetResponseTime` measures the target leg up to response headers. The edge report above checks the complete ALB timing and avoids counting a target error twice.

## Follow one request without exposing a student

Generate a fresh random request ID at API ingress, return it in `X-Request-ID` and pass it in a message attribute. A writer in either zone copies it into its commit and acknowledgement events. A retry has a new request ID. A FIFO-suppressed retry may have no separate writer event.

For example, these synthetic JSON lines would appear in the API and writer log groups. Times are UTC.

```jsonl
{"ts":"2026-12-23T03:30:01.000Z","rid":"8386d4ed-873a-4a49-a890-174dc2708a12","event":"accepted","route":"POST /applications","http":202,"ms":94,"az":"A","release":"r17"}
{"ts":"2026-12-23T03:30:01.231Z","rid":"8386d4ed-873a-4a49-a890-174dc2708a12","event":"db.commit","outcome":"inserted","ms":12,"az":"B","release":"r17"}
{"ts":"2026-12-23T03:30:01.254Z","rid":"8386d4ed-873a-4a49-a890-174dc2708a12","event":"queue.delete","outcome":"ok","az":"B","release":"r17"}
```

Select both log groups in CloudWatch Logs Insights and run the following example query.

```text
fields ts, rid, event, route, http, outcome, ms, az, release
| filter rid = "8386d4ed-873a-4a49-a890-174dc2708a12"
| sort ts asc
```

If the API accepted the request but no commit appears, check the queue age, redelivery count, dead-letter queue and writer connectivity. A commit without a delete may be redelivered. The unique key makes that safe.

**Data controls.** Allowlist the fields shown. Omit names, student and job IDs, bodies, SQL parameters, raw URLs, cookies, tokens, IPs and queue deduplication keys. Do not use request IDs as metric dimensions. Keep raw ALB logs, which may include IP addresses and URLs, in a separate encrypted, access-restricted S3 bucket. Publish only aggregate status and timing data to the dashboard. Avoid sensitive URL paths and query strings. Restrict log access by role and audit it. Proposed retention is seven days for raw access logs and 30 days for sanitised operational logs, subject to college policy.

## Rehearsal before opening

1. Generate synthetic traffic at 20 requests/s, then step to 200 requests/s for 30 minutes. Test a worst-case all-submit run and a mixed run with duplicate pairs, lost responses and slow connections. Count retries within the offered load.
2. At peak, remove one zone’s targets and exercise a controlled RDS failover in an isolated environment. Repeat with the other zone. Confirm that acknowledgements continue, old connections are discarded and the queue drains after recovery.
3. Verify p95 and 5xx targets over every five-minute window and the full surge. Separately fail the rehearsal for lost accepted pairs, duplicate rows, unexpected 4xx spikes, unhandled timeouts, unresolved dead letters or a backlog that does not drain. Compare synthetic unique accepted pairs to committed rows after drain.
4. Deploy a deliberately unhealthy staging revision. Verify the previous digest is serving again, three readiness checks return 200, the synthetic retry test succeeds on the recovered image and production remains unchanged. Practise the [database restore drill](applications.sql) separately.

These are planned tests. They require an isolated environment and have not been run against AWS.

### Metric definitions

AWS documents [ALB metrics](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/load-balancer-cloudwatch-metrics.html), [access log fields and limitations](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/load-balancer-access-logs.html) and [SQS queue metrics](https://docs.aws.amazon.com/AWSSimpleQueueService/latest/SQSDeveloperGuide/sqs-available-cloudwatch-metrics.html).
