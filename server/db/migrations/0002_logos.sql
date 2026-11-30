-- Company logos move from the Supabase Storage bucket company-logos into
-- Postgres: 34 small WebP files (170 kB in all), saved with the database
-- every night and identical on Neon previews.
--
-- company_profiles.logo_url keeps the address the pages use, now relative:
-- /api/logos/<profile id>/<sha256>. The hash changes with the content, so the
-- server can cache each address forever.

CREATE TABLE public.company_logos (
  profile_id BIGINT PRIMARY KEY REFERENCES public.company_profiles (id) ON DELETE CASCADE,
  content BYTEA NOT NULL CHECK (octet_length(content) BETWEEN 1 AND 524288),
  content_type TEXT NOT NULL CHECK (content_type IN ('image/webp', 'image/png', 'image/jpeg')),
  sha256 TEXT NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

ALTER TABLE public.company_logos ENABLE ROW LEVEL SECURITY;
CREATE POLICY "logos are public" ON public.company_logos
  FOR SELECT TO anon, authenticated USING (true);

-- Writes go through these two functions (admins only): the logo and the
-- profile's logo_url change together.
CREATE FUNCTION public.set_company_logo(p_profile_id BIGINT, p_content BYTEA, p_content_type TEXT)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_sha TEXT := encode(extensions.digest(p_content, 'sha256'), 'hex');
  v_url TEXT := format('/api/logos/%s/%s', p_profile_id, v_sha);
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'gestion des logos réservée aux administrateurs' USING ERRCODE = '42501';
  END IF;
  PERFORM 1 FROM public.company_profiles WHERE id = p_profile_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'fiche inconnue' USING ERRCODE = 'P0002';
  END IF;
  INSERT INTO public.company_logos (profile_id, content, content_type, sha256)
  VALUES (p_profile_id, p_content, p_content_type, v_sha)
  ON CONFLICT (profile_id) DO UPDATE
    SET content = excluded.content,
        content_type = excluded.content_type,
        sha256 = excluded.sha256,
        updated_at = now();
  UPDATE public.company_profiles SET logo_url = v_url WHERE id = p_profile_id;
  RETURN v_url;
END
$$;

CREATE FUNCTION public.clear_company_logo(p_profile_id BIGINT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'gestion des logos réservée aux administrateurs' USING ERRCODE = '42501';
  END IF;
  DELETE FROM public.company_logos WHERE profile_id = p_profile_id;
  UPDATE public.company_profiles SET logo_url = NULL WHERE id = p_profile_id;
END
$$;

REVOKE ALL ON FUNCTION public.set_company_logo(BIGINT, BYTEA, TEXT) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.clear_company_logo(BIGINT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_company_logo(BIGINT, BYTEA, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.clear_company_logo(BIGINT) TO authenticated;
