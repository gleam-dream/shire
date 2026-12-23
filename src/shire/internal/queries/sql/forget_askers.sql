-- Whoever asked the original hears from the original.
UPDATE shire_obligations SET asker = NULL, sent = NULL
WHERE turn IS NULL AND asker IS NOT NULL
