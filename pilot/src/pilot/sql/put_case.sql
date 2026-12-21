-- Open a case, or replace what it holds.
INSERT INTO casedesk.cases (case_id, status, revision, due_ms) VALUES ($1, $2, $3, $4)
ON CONFLICT (case_id) DO UPDATE
SET status = excluded.status, revision = excluded.revision, due_ms = excluded.due_ms
