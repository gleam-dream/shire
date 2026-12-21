-- A case, if it was opened.
SELECT status, revision, due_ms FROM casedesk.cases WHERE case_id = $1
