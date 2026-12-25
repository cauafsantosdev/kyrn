-- Asynchronous jobs. Delivery attempts and results are separate records:
-- a job may be delivered several times but has at most one result.
CREATE TABLE jobs (
    id               uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
    seq              bigint      GENERATED ALWAYS AS IDENTITY UNIQUE,
    idempotency_key  text        NOT NULL UNIQUE CHECK (length(idempotency_key) BETWEEN 1 AND 128),
    payload_hash     bytea       NOT NULL CHECK (length(payload_hash) = 32),
    observations     bigint[]    NOT NULL CHECK (cardinality(observations) BETWEEN 1 AND 1000),
    status           text        NOT NULL DEFAULT 'pending'
                                 CHECK (status IN ('pending', 'running', 'succeeded', 'failed')),
    attempts         integer     NOT NULL DEFAULT 0,
    max_attempts     integer     NOT NULL DEFAULT 5 CHECK (max_attempts > 0),
    available_at     timestamptz NOT NULL DEFAULT now(),
    lease_token      uuid,
    lease_expires_at timestamptz,
    last_error       text,
    accepted_by      text        NOT NULL,
    created_at       timestamptz NOT NULL DEFAULT now(),
    updated_at       timestamptz NOT NULL DEFAULT now(),
    CHECK ((status = 'running') = (lease_token IS NOT NULL)),
    CHECK ((lease_token IS NULL) = (lease_expires_at IS NULL)),
    CHECK (attempts <= max_attempts)
);
CREATE INDEX jobs_claimable ON jobs (seq) WHERE status IN ('pending', 'running');

CREATE TABLE job_attempts (
    job_id      uuid        NOT NULL REFERENCES jobs (id),
    attempt     integer     NOT NULL,
    worker      text        NOT NULL,
    version     text        NOT NULL,
    started_at  timestamptz NOT NULL DEFAULT now(),
    finished_at timestamptz,
    outcome     text        CHECK (outcome IN ('succeeded', 'failed', 'released', 'expired')),
    PRIMARY KEY (job_id, attempt)
);

CREATE TABLE job_results (
    job_id       uuid        PRIMARY KEY REFERENCES jobs (id),
    attempt      integer     NOT NULL,
    count        bigint      NOT NULL,
    min          bigint      NOT NULL,
    max          bigint      NOT NULL,
    sum          bigint      NOT NULL,
    computed_by  text        NOT NULL,
    completed_at timestamptz NOT NULL DEFAULT now()
);

-- Runtime roles are created during database initialization. Neither can alter
-- the schema, delete records or act for the other component.
GRANT SELECT, INSERT ON jobs TO kyrn_api;
GRANT SELECT ON job_attempts, job_results TO kyrn_api;
GRANT SELECT ON jobs TO kyrn_worker;
GRANT UPDATE (status, attempts, available_at, lease_token, lease_expires_at, last_error, updated_at) ON jobs TO kyrn_worker;
GRANT SELECT, INSERT ON job_attempts, job_results TO kyrn_worker;
GRANT UPDATE (finished_at, outcome) ON job_attempts TO kyrn_worker;
GRANT SELECT ON schema_migrations TO kyrn_api, kyrn_worker;
