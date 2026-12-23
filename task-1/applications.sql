-- PostgreSQL 16+ | Run once in an empty database as the migration owner.
-- Example: psql -X -v ON_ERROR_STOP=1 -d portal_test -f applications.sql
-- The schema persists. PREPARE demonstrates parameter binding for this session.
-- Production connections can bind the statement bodies directly.

BEGIN;

CREATE TABLE public.applications (
    application_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    student_id     bigint      NOT NULL CHECK (student_id > 0),
    job_id         bigint      NOT NULL CHECK (job_id > 0),
    status         text        NOT NULL DEFAULT 'submitted'
                   CHECK (status IN ('submitted', 'shortlisted', 'rejected',
                                     'selected', 'withdrawn')),
    submitted_at   timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT applications_one_per_job UNIQUE (student_id, job_id)
);

-- The unique index starts with student_id, so it cannot provide this job's
-- ordered feed efficiently. Seek to one job, scan newest first and stop at 20.
-- The unique ID breaks timestamp ties. This index costs storage and insert I/O.
CREATE INDEX applications_job_latest_idx
    ON public.applications (job_id, submitted_at DESC, application_id DESC);

COMMIT;

-- 1. The API derives student_id from verified identity. Use a trusted job ID
-- and the queue's original SentTimestamp (UTC converted from milliseconds).
-- Preserve it on replay. A retry must never change the time or reset a decision.
-- The unique constraint arbitrates simultaneous inserts, including from
-- separate workers. No SELECT-before-INSERT race and no dummy UPDATE.
PREPARE submit_application (bigint, bigint, timestamptz) AS
    INSERT INTO public.applications (student_id, job_id, submitted_at)
    VALUES ($1, $2, $3)
    ON CONFLICT (student_id, job_id) DO NOTHING
    RETURNING application_id, status, submitted_at;

-- 2. Zero returned rows means a duplicate, which is a successful delivery.
-- If the caller needs the original receipt, execute this as a NEW statement
-- at READ COMMITTED. A same-statement fallback can miss a concurrent winner.
-- Keep withdrawn rows. Hard deletion would reopen the unique key.
PREPARE find_application (bigint, bigint) AS
    SELECT application_id, status, submitted_at
    FROM public.applications
    WHERE student_id = $1 AND job_id = $2;

-- 3. Run only after checking the staff member can view this job.
PREPARE latest_for_job (bigint) AS
    SELECT application_id, student_id, job_id, status, submitted_at
    FROM public.applications
    WHERE job_id = $1
    ORDER BY submitted_at DESC, application_id DESC
    LIMIT 20;

-- Worker transaction, illustrated with synthetic values. Delete the SQS
-- message ONLY after COMMIT succeeds. If the result of COMMIT is unknown,
-- allow redelivery. A sequence gap on conflict is normal.
-- BEGIN ISOLATION LEVEL READ COMMITTED;
-- EXECUTE submit_application(101, 42, '2026-12-23 09:00:01+05:30');
-- EXECUTE find_application(101, 42);
-- COMMIT;
-- EXECUTE latest_for_job(42);

-- Restore drill (quarterly and after major migrations)
-- 1. Enable encrypted RDS automated backups with 14-day retention. In a
--    controlled rehearsal, record two synthetic commits on either side of a
--    known UTC restore point. Check the latest restorable time covers it.
-- 2. Restore to a NEW isolated, non-public RDS instance. Only the test role
--    may connect. Disable live queue consumers, notifications and outbound
--    integrations. Never redirect production DNS during this drill.
-- 3. Confirm only the earlier sentinel exists. Compare counts by job/status
--    and a protected checksum with the baseline at that point. Check indexes,
--    grants, sequence, duplicate races, stable top 20 and a fresh test insert.
-- 4. Record observed data gap (RPO) and time until validation passes (RTO).
--    A real recovery must reconcile acknowledged events newer than the
--    restore point from a retained event archive or other independent record.
--    Processed SQS messages have been deleted. PITR alone cannot recreate them.
-- 5. Record pass/fail and gaps without exporting rows. Remove drill resources
--    according to retention policy. A real cutover requires separate approval.
