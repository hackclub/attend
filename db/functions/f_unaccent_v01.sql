-- unaccent() is only STABLE (its dictionary could change), so Postgres won't
-- let it into an index expression. This wrapper pins the dictionary and is
-- declared IMMUTABLE so the trigram search indexes can be built on it. See
-- TrigramSearchable.
CREATE OR REPLACE FUNCTION f_unaccent(text)
  RETURNS text
  LANGUAGE sql
  IMMUTABLE PARALLEL SAFE STRICT
AS $$
  SELECT public.unaccent('public.unaccent'::regdictionary, $1)
$$;
