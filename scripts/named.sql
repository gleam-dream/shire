-- What `scripts/check` looks for a person with after an erasure.
--
-- public.forms(text): the text as it is and as it stands inside base64, which
-- is how Shire writes keys and commands: base64 of parts that are base64 again.
-- Base64 of a text depends on where in the whole the text begins, at one of
-- three offsets. What its neighbours change at both ends is left out.
CREATE FUNCTION public.forms(person text) RETURNS SETOF text
LANGUAGE sql IMMUTABLE AS $$
  WITH RECURSIVE forms (level, form) AS (
    SELECT 0, person
    UNION ALL
    SELECT level + 1, substr(coded, skip + 1, length(coded) - skip - 2)
    FROM forms
    CROSS JOIN (VALUES ('', 0), ('x', 2), ('xx', 3)) AS offsets (pad, skip)
    CROSS JOIN LATERAL (SELECT rtrim(translate(
      encode(convert_to(pad || form, 'UTF8'), 'base64'), E'+/\n', '-_'), '=') AS coded) AS whole
    WHERE level < 4
  )
  SELECT form FROM forms
$$;
-- public.named(text): the tables of this database, Shire's and the
-- application's, that hold the text in a row, in any column, and in how many.
CREATE FUNCTION public.named(person text) RETURNS TABLE (name text, holding bigint)
LANGUAGE plpgsql AS $$
DECLARE
  one record;
BEGIN
  FOR one IN
    SELECT n.nspname, c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE c.relkind IN ('r', 'm') AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
    ORDER BY 1, 2
  LOOP
    name := one.nspname || '.' || one.relname;
    EXECUTE format('SELECT count(*) FROM %I.%I t WHERE EXISTS (
      SELECT FROM public.forms($1) form WHERE strpos(t::text, form) > 0)', one.nspname, one.relname)
      INTO holding USING person;
    IF holding > 0 THEN RETURN NEXT; END IF;
  END LOOP;
END $$;
