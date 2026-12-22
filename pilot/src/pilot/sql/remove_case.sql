-- Remove a resolved case. No later command changes one.
DELETE FROM casedesk.cases WHERE case_id = $1 AND status = 'resolved'
