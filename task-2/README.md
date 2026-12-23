# Task 2 – Recover a delayed delivery queue

At 14:20 UTC, the oldest delivery notification had waited **8 minutes 50 seconds**. The target was under 2 minutes.

After Lambda concurrency rose from 20 to 100, the partner API started rejecting calls with HTTP 429 (too many requests). Lambda immediately queued a new copy after each rejection. These retries likely made the delay worse.

The proposed fix limits calls to 45 per second, waits before retrying the original message and checks for duplicates. The team should inspect the dead-letter queue before replaying any messages.

[Read the one-page runbook](runbook.pdf) · [Open the flow diagram](architecture.svg)

![Current retry loop and proposed recovery, including the dead-letter queue and on-call alerts](architecture.svg)
