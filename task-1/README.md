# Placement portal on AWS

At 09:00 the portal needs to absorb ten times its usual traffic. **Accept each application durably before confirming receipt, then save it in PostgreSQL.** This keeps submissions open while the database promotes a standby. The trade-off is a short delay between “received” and “saved”.

| Requirement | Design and files |
| --- | --- |
| 1. Deployment | [Two-zone network diagram](diagrams/deployment.svg) and the sizing, access and failure decisions below |
| 2. Daily delivery | [GitHub Actions YAML](pipeline.yml) and [release and rollback diagram](diagrams/cicd.svg) |
| 3. Data integrity | [PostgreSQL schema, parameterised queries and restore drill](applications.sql) |
| 4. Operations | [Monitoring plan, first actions and a request trace](monitoring.md) |

**Scope.** Design exercise with no live infrastructure or application code. Times use the college’s local clock. The opening period is 09:00–09:30. I assume the product accepts an asynchronous receipt and the college issues a signed eligibility claim that can be checked locally. A 202 response means the queue accepted the request. Only a committed row means the application is saved.

## 1. Request path and failure handling

![Route 53 and HTTPS through a two-zone ALB to private Fargate tasks, SQS and Multi-AZ PostgreSQL](diagrams/deployment.svg)

1. **Resolve and connect.** Route 53 returns an A alias for one internet-facing Application Load Balancer (ALB). The browser connects over HTTPS. An AWS Certificate Manager certificate terminates TLS at the ALB. The ALB opens a new HTTPS connection to a healthy task in either zone. Use an IP target group for Fargate with cross-zone balancing.
2. **Accept.** The API verifies the signature, student identity, allowed job and application window against trusted claims and server time. Never trust a student ID supplied in the body. Preload verification keys and job rules before opening. Send the minimum necessary IDs and a random request ID to one encrypted, high-throughput SQS FIFO queue. Use a stable, opaque keyed digest of the student/job pair as both the group and deduplication ID. Separate pairs can progress concurrently.
3. **Acknowledge.** Return HTTP 202 and an opaque receipt only after SQS confirms the send. If the send result is unknown, return a retryable error with `Retry-After`. A slow client retries the same pair with exponential backoff and jitter. FIFO suppresses identical sends for five minutes. The database constraint protects every later retry.
4. **Persist.** Each task runs the API and a writer from the same image with separate startup commands and resource limits. The writer long-polls, converts the original SQS send time to UTC and executes the [insert](applications.sql). Commit first, then delete the message. A crash between those steps causes a harmless replay. Use a 60-second visibility timeout, extend it for long processing, and send repeated failures to an encrypted FIFO dead-letter queue after eight receives. Retain source messages for four days and dead letters for fourteen.
5. **Read.** Check authorisation on every lookup. Report “saved” only after reading a committed row. While the primary is unavailable, a verified receipt can show “received, confirmation pending”. Staff reports that require fresh SQL wait for the primary to recover. Acceptance does not guarantee a synchronous database write.

### Routes and allowed traffic

The IPv4 VPC is `10.0.0.0/16`. All six subnets have the VPC local route. Only the public pair has `0.0.0.0/0 → internet gateway`. Neither tasks nor RDS has a public IP. Both app route tables send the regional S3 prefix list to an S3 gateway endpoint for ECR image layers. The database route tables are local only.

| Source | Destination | Allowed protocol and purpose |
| --- | --- | --- |
| Internet `0.0.0.0/0` | `sg-alb` | TCP 443 for HTTPS only |
| `sg-alb` | `sg-app` | TCP 8443 for HTTPS requests and `GET /readyz` |
| `sg-app` | `sg-db` | TCP 5432 for PostgreSQL with TLS and certificate verification |
| `sg-app` | `sg-endpoints` | TCP 443 for SQS, ECR API, ECR Docker, Secrets Manager and CloudWatch Logs |
| `sg-app` | Regional S3 managed prefix list | TCP 443 for image layers through the gateway endpoint |

Allow the matching source egress and destination ingress, removing broad default egress. Security groups allow return traffic statefully. Use the VPC DNS resolver and private DNS on interface endpoints, with an endpoint network interface in each app subnet. Restrict endpoint policies to required services and resources. No SSH, public database port or NAT dependency is needed for these paths.

### Capacity at 09:00

**200 requests/s × 1,800 seconds = 360,000 attempts**, including retries. This is an upper bound on unique new rows. These are sizing hypotheses to verify in staging.

| Local time | ECS service setting | Why |
| --- | --- | --- |
| Normal traffic | Minimum 2 tasks, one per zone | At an assumed 40 requests/s per task, one survivor covers 20 requests/s. |
| 08:45 | Set scheduled minimum to 12, maximum 20 | Six healthy tasks per zone give one surviving zone 240 requests/s, 20% above peak. |
| 08:55 | Check at least six ready targets **in each zone** | Verify task, IP, database and queue quotas. Escalate if either side is short. |
| 09:00–09:30 | Keep the floor at 12. Target 55% average ECS CPU. | Scale out on sustained pressure. Do not rely on reactive scaling to cover opening minute. |
| After 09:45 | Restore minimum 2 after ten quiet minutes and an empty backlog | Scale in slowly. Maintain two-zone placement and restart the schedule for each opening. |

Use ECS Availability Zone rebalancing. If a benchmark gives a different safe rate, size each zone with `ceil(200 × 1.2 / safe requests per second per task)`. Test whether each writer can process 50 messages/s alongside the HTTP load. Six survivors could process 300/s if PostgreSQL sustains it. A two-minute pause at 200 submissions/s adds up to 24,000 messages. At 100/s net drain, recovery takes about four minutes. Batch receives/deletes and test the actual queue and database throughput. Limit each task to four pooled DB connections across both containers. At 20 tasks and a 200% rolling ceiling, budget for up to 160 application connections, plus admin and maintenance headroom.

**If a zone fails**, the ALB routes to surviving healthy tasks. In-flight requests can disconnect and retry. Probe `/readyz` every 10 seconds with a 5-second timeout and two consecutive successes or failures. Check the local API’s ability to serve requests. Do not fail every target just because the shared database is promoting. Alarm separately on queue and database health.

RDS PostgreSQL Multi-AZ runs a synchronous standby, unavailable for reads until promotion. If the writer zone fails, pause polling on connection failures, discard broken connections, re-resolve the RDS hostname and retry with bounded backoff and jitter. RDS failover often takes 60–120 seconds and can take longer. The queue absorbs this gap. Resume processing and verify drain rate, duplicate count and accepted-to-committed delay.

### IAM, access and cost

| Identity | Minimum responsibilities |
| --- | --- |
| ECS task execution role | Obtain the ECR login token, pull this repository’s image, and create and write streams in the designated log groups. |
| ECS task role | Send, receive, change visibility and delete on the application queue only. Read named Secrets Manager secrets. Both containers share this task role. Use a read-only API database user and a writer with INSERT and the SELECT rights needed for RETURNING and lookups. Neither may alter the schema. |
| Build role | GitHub OIDC on the protected main branch. Request an ECR login token, then push and describe images in one ECR repository. No production service access. |
| Staging and production roles | Separate OIDC subjects bound to each GitHub environment. Describe/register task definitions, update the designated service and pass only the approved task and execution roles to ECS. |
| Migration and recovery roles | Perform reviewed schema changes or isolated restores. No routine CI or API access to these permissions. |

Use short-lived credentials, restrict OIDC trust by repository, subject and audience, and keep secrets out of the image and workflow. Encrypt RDS, snapshots, queues and logs. Grant key access only to the roles that encrypt or decrypt the corresponding data.

**Cost choice.** Multi-AZ pays for a standby even when it serves no queries. I would keep it for failover and reduce the extra ten Fargate tasks after peak. The queue and private endpoints also cost money. They keep database recovery off the submission path and avoid a single shared NAT gateway.

## 2. Daily releases

![A tested immutable digest moves to staging and production with a failed-health rollback path](diagrams/cicd.svg)

The [workflow](pipeline.yml) is deliberately inactive in this folder. A real application repository would place a copy in `.github/workflows/release.yml`. The YAML uses a shared sequence of steps, so production runs the same checks against its own environment. Staging failure blocks production. Rollback reuses the previously healthy task-definition ARN and its exact image digest. It never rebuilds an old commit.

**Setup assumptions for the untested cloud steps**

- Provide a Dockerfile and the marked `make` targets. The smoke test uses a reserved synthetic account and a unique test job per run. It submits twice, waits for exactly one committed row through an authorised check and cleans up only test data.
- Set repository variables `AWS_REGION`, `BUILD_ROLE_ARN`, `ECR_REGISTRY` (host only) and `ECR_REPOSITORY`. Configure `DEPLOY_ROLE_ARN`, `ECS_CLUSTER`, `ECS_SERVICE` and `BASE_URL` (HTTPS, no trailing slash) separately for staging and production. Restrict both to main and require production review before release. Use a deployment protection mechanism supported by the repository plan.
- Use an existing rolling ECS service per environment with a healthy completed revision, digest-pinned `api` and `writer` containers, ALB health checks and immutable ECR tags. Retain active and rollback images and task revisions. A first deployment requires a separately verified baseline.
- Route workflow failures and ECS deployment failures to on-call. If the runner disappears, inspect the ECS circuit breaker, confirm the active revision and reapply the recorded old ARN if necessary. Block other releases until health and the smoke test recover.
- Use backwards-compatible migrations and queue messages. Add fields before code depends on them. Remove old fields only after the rollback window and queue retention period. An image rollback leaves database migrations in place.

## 3. Data integrity and restore

[applications.sql](applications.sql) creates the schema and prepares the insert, existing-row lookup and latest-20 query. In a fresh test database, run `psql -X -v ON_ERROR_STOP=1 -d portal_test -f applications.sql`. The commented examples can be run in the same session as the prepared statements.

A unique key on `(student_id, job_id)` resolves concurrent submissions. A retry leaves the original time and any later status intact. A separate index on `(job_id, submitted_at DESC, application_id DESC)` supports the ordered limit and deterministic ties. The SQL file includes an isolated RDS point-in-time recovery drill and explains how to check for data gaps.

## 4. Monitoring and validation

See the [monitoring plan](monitoring.md) for alarms, first actions, trace fields and a rehearsal of the 09:00 surge.

| Check | Evidence |
| --- | --- |
| PostgreSQL 16.2, local | 32 concurrent sessions produced one insert and 31 duplicate outcomes. All found the same receipt. Later retries preserved the updated status and original timestamp. |
| Query and local recovery | Verified ordered results with tied timestamps. The planner used `applications_job_latest_idx`. A logical dump restored 50,002 matching synthetic rows to a separate database. Rechecked top 20, retry and fresh identity insert. |
| Workflow, local | YAML, Bash syntax and actionlint checks passed. Simulated shell steps with stubbed AWS and HTTP responses covered success, failed readiness, automatic rollback, failed smoke test and an unhealthy starting revision. |
| Still to validate | Real GitHub Actions, OIDC, ECS deployment, SQS delivery, RDS point-in-time restore, AZ failure, load and latency targets. No AWS resources were created. |

### Technical references

- AWS documentation on [Route 53 aliases](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/routing-to-elb-load-balancer.html), [ALB security groups](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/load-balancer-update-security-groups.html), [private ECR access](https://docs.aws.amazon.com/AmazonECR/latest/userguide/vpc-endpoints.html) and [ECS zone rebalancing](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/service-rebalancing.html)
- AWS documentation on [SQS FIFO deduplication](https://docs.aws.amazon.com/AWSSimpleQueueService/latest/SQSDeveloperGuide/FIFO-queues-exactly-once-processing.html), [message visibility](https://docs.aws.amazon.com/AWSSimpleQueueService/latest/SQSDeveloperGuide/sqs-visibility-timeout.html), [RDS failover](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Concepts.MultiAZ.Failover.html) and [point-in-time restore](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_PIT.html)
- GitHub documentation on [workflow location](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax) and [OIDC for AWS](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-aws), plus the AWS [ECS circuit breaker](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/deployment-circuit-breaker.html)
- PostgreSQL documentation on [conflict handling](https://www.postgresql.org/docs/current/sql-insert.html), [transaction isolation](https://www.postgresql.org/docs/current/transaction-iso.html) and [index order](https://www.postgresql.org/docs/current/indexes-ordering.html)
