-- Whoever asked the original hears from the original.
UPDATE folio_obligations SET asker = NULL, sent = NULL
WHERE turn IS NULL AND asker IS NOT NULL
