INSERT INTO loans.loans (book, member, due, late) VALUES ($1, $2, $3, $4)
ON CONFLICT (book) DO UPDATE
SET member = excluded.member, due = excluded.due, late = excluded.late
