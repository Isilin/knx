-- Baseline: the schema of the Supabase era, on a plain Postgres.
--
-- 1. Auth shim: what the schema needs from Supabase (roles, auth.users,
--    auth.uid() / auth.jwt() / auth.role()).
-- 2. supabase/migrations/20261113000000 to 20261127000000, unchanged and in
--    order: the history of the production schema. Only the company-logos
--    Storage bucket and its policies are left out (logos move to Postgres in
--    a later migration).
--
-- Executed as a whole (simple query protocol) by server/db/migrate.ts.

-- =============================================================================
-- Auth shim
-- =============================================================================

-- The anon and authenticated roles, auth.users and auth.uid(), which reads
-- the claims set by the server for each transaction (server/db/client.ts), as
-- PostgREST does. Policies and SQL functions written for Supabase then run
-- unchanged.
--
-- Every statement is idempotent: the roles are cluster-wide and may already
-- exist (created by another app's database, or beforehand by the admin;
-- creating them needs CREATEROLE).

DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'anon') THEN
    CREATE ROLE anon NOLOGIN NOINHERIT;
  END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'authenticated') THEN
    CREATE ROLE authenticated NOLOGIN NOINHERIT;
  END IF;
END
$$;

-- The server connects as the owner of the schema and switches to one of these
-- roles in each transaction (SET LOCAL ROLE), which needs the SET option on
-- the membership. Since PostgreSQL 16 a role created by a non-superuser
-- (CREATEROLE, as on Neon) only makes its creator a member WITH ADMIN, without
-- SET: hence the explicit option. Skipped where the server's role can already
-- switch (granted by the admin, superusers).
DO $$
BEGIN
  IF NOT pg_has_role(current_user, 'anon', 'SET') THEN
    GRANT anon TO CURRENT_USER WITH SET TRUE;
  END IF;
  IF NOT pg_has_role(current_user, 'authenticated', 'SET') THEN
    GRANT authenticated TO CURRENT_USER WITH SET TRUE;
  END IF;
END
$$;

-- Supabase keeps its extensions in their own schema; the migrations create
-- pgcrypto and btree_gist there (both trusted: no superuser needed).
CREATE SCHEMA IF NOT EXISTS extensions;
GRANT USAGE ON SCHEMA extensions TO anon, authenticated;

-- Supabase grants everything in public to its API roles and lets row level
-- security decide: same defaults here.
GRANT USAGE ON SCHEMA public TO anon, authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public
  GRANT ALL ON TABLES TO anon, authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public
  GRANT ALL ON SEQUENCES TO anon, authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public
  GRANT EXECUTE ON FUNCTIONS TO anon, authenticated;

CREATE SCHEMA IF NOT EXISTS auth;
GRANT USAGE ON SCHEMA auth TO anon, authenticated;

-- What the schema references: the id (foreign keys, defaults to auth.uid()).
-- The columns of the dc-auth identity come in a later migration.
CREATE TABLE IF NOT EXISTS auth.users (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Same definitions as Supabase. A custom setting reads as '' (not NULL) once
-- a transaction that set it has ended, hence the nullif.
CREATE OR REPLACE FUNCTION auth.jwt()
RETURNS JSONB
LANGUAGE sql
STABLE
AS $$
  SELECT coalesce(
    nullif(current_setting('request.jwt.claim', true), ''),
    nullif(current_setting('request.jwt.claims', true), '')
  )::jsonb
$$;

CREATE OR REPLACE FUNCTION auth.uid()
RETURNS UUID
LANGUAGE sql
STABLE
AS $$
  SELECT coalesce(
    nullif(current_setting('request.jwt.claim.sub', true), ''),
    nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub'
  )::uuid
$$;

CREATE OR REPLACE FUNCTION auth.role()
RETURNS TEXT
LANGUAGE sql
STABLE
AS $$
  SELECT coalesce(
    nullif(current_setting('request.jwt.claim.role', true), ''),
    nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role'
  )::text
$$;

-- =============================================================================
-- 20261113000000_init.sql
-- =============================================================================

-- KNX — Kessler & Nomura Exchange : schéma initial.
-- Lecture publique des relevés publiés ; écriture réservée aux administrateurs (table admins).

create table public.companies (
  id bigint generated always as identity primary key,
  name text not null unique,
  aliases text[] not null default '{}',
  group_name text,
  sector text,
  creation_override date,
  created_at timestamptz not null default now()
);

create type public.snapshot_source as enum ('sheet', 'form', 'paste', 'userscript');
create type public.snapshot_status as enum ('pending', 'published');

create table public.snapshots (
  id bigint generated always as identity primary key,
  taken_on date not null unique,
  source public.snapshot_source not null,
  status public.snapshot_status not null default 'published',
  created_at timestamptz not null default now(),
  created_by uuid references auth.users (id) on delete set null
);

create table public.snapshot_rows (
  snapshot_id bigint not null references public.snapshots (id) on delete cascade,
  company_id bigint not null references public.companies (id) on delete restrict,
  rank integer check (rank is null or rank > 0),
  chiffre bigint not null check (chiffre >= 0),
  capital bigint,
  employees integer check (employees is null or employees >= 0),
  primary key (snapshot_id, company_id)
);

create index snapshot_rows_company_idx on public.snapshot_rows (company_id);

create table public.admins (
  user_id uuid primary key references auth.users (id) on delete cascade,
  created_at timestamptz not null default now()
);

create function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.admins where user_id = auth.uid());
$$;

alter table public.companies enable row level security;
alter table public.snapshots enable row level security;
alter table public.snapshot_rows enable row level security;
alter table public.admins enable row level security;

create policy "companies are public" on public.companies
  for select to anon, authenticated using (true);
create policy "admins manage companies" on public.companies
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

create policy "published snapshots are public" on public.snapshots
  for select to anon, authenticated using (status = 'published' or public.is_admin());
create policy "admins manage snapshots" on public.snapshots
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

create policy "rows of published snapshots are public" on public.snapshot_rows
  for select to anon, authenticated using (
    exists (
      select 1 from public.snapshots s
      where s.id = snapshot_id and (s.status = 'published' or public.is_admin())
    )
  );
create policy "admins manage rows" on public.snapshot_rows
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

create policy "admins see admins" on public.admins
  for select to authenticated using (public.is_admin());

-- Publication atomique d'un relevé : crée les entreprises inconnues, remplace le relevé du jour
-- si p_replace est vrai, et refuse tout appelant non administrateur.
-- p_rows : [{ "name": text, "rank": int|null, "chiffre": int, "capital": int|null, "employees": int|null }]
create function public.publish_snapshot(
  p_taken_on date,
  p_source public.snapshot_source,
  p_rows jsonb,
  p_replace boolean default false,
  p_status public.snapshot_status default 'published'
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_snapshot_id bigint;
begin
  if not public.is_admin() then
    raise exception 'publication réservée aux administrateurs' using errcode = '42501';
  end if;
  if jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) = 0 then
    raise exception 'relevé vide';
  end if;

  if p_replace then
    delete from public.snapshots where taken_on = p_taken_on;
  elsif exists (select 1 from public.snapshots where taken_on = p_taken_on) then
    raise exception 'un relevé existe déjà pour le %', p_taken_on using errcode = '23505';
  end if;

  insert into public.companies (name)
  select distinct r->>'name' from jsonb_array_elements(p_rows) r
  on conflict (name) do nothing;

  insert into public.snapshots (taken_on, source, status, created_by)
  values (p_taken_on, p_source, p_status, auth.uid())
  returning id into v_snapshot_id;

  insert into public.snapshot_rows (snapshot_id, company_id, rank, chiffre, capital, employees)
  select
    v_snapshot_id,
    c.id,
    nullif(r->>'rank', '')::integer,
    (r->>'chiffre')::bigint,
    nullif(r->>'capital', '')::bigint,
    nullif(r->>'employees', '')::integer
  from jsonb_array_elements(p_rows) r
  join public.companies c on c.name = r->>'name';

  return v_snapshot_id;
end;
$$;

revoke all on function public.publish_snapshot from public, anon;
grant execute on function public.publish_snapshot to authenticated;

-- Jeu de données complet en un appel (respecte la RLS : security invoker).
create function public.market_dataset() returns jsonb
language sql stable security invoker set search_path = public as $$
  select jsonb_build_object(
    'generatedAt', now(),
    'companies', coalesce((
      select jsonb_agg(jsonb_build_object(
        'name', c.name,
        'aliases', c.aliases,
        'group', c.group_name,
        'sector', c.sector,
        'creationOverride', c.creation_override
      ) order by c.name)
      from public.companies c
    ), '[]'::jsonb),
    'snapshots', coalesce((
      select jsonb_agg(jsonb_build_object(
        'date', s.taken_on,
        'source', s.source,
        'rows', coalesce((
          select jsonb_agg(jsonb_build_object(
            'name', c.name,
            'rank', r.rank,
            'chiffre', r.chiffre,
            'capital', r.capital,
            'employees', r.employees
          ))
          from public.snapshot_rows r
          join public.companies c on c.id = r.company_id
          where r.snapshot_id = s.id
        ), '[]'::jsonb)
      ) order by s.taken_on)
      from public.snapshots s
      where s.status = 'published'
    ), '[]'::jsonb)
  );
$$;

grant execute on function public.market_dataset to anon, authenticated;

-- =============================================================================
-- 20261113100000_userscript_api.sql
-- =============================================================================

-- KNX — clés d'accès du module de jeu (userscript) et envois en attente de validation.
--
-- Le module envoie le relevé du jour par l'API Vercel (/api/v1/releves), qui appelle
-- ingest_snapshot avec la clé anon publique. Toute la sécurité vit ici : la clé du module est
-- hachée (sha256) et comparée en base, jamais stockée en clair.
--
-- Un envoi du module reste « pending » : ses lignes attendent dans snapshots.pending_rows, sans
-- créer d'entreprise, jusqu'à ce qu'un administrateur le publie ou le rejette depuis /releves.

create extension if not exists pgcrypto with schema extensions;

create table public.api_keys (
  id bigint generated always as identity primary key,
  name text not null check (char_length(name) between 1 and 60),
  -- Début de la clé (« knx_3f9a1c2e »), pour la reconnaître sans la révéler.
  prefix text not null,
  key_hash bytea not null unique,
  created_at timestamptz not null default now(),
  created_by uuid references auth.users (id) on delete set null,
  last_used_at timestamptz,
  revoked_at timestamptz
);

-- Aucune policy : la table n'est lisible qu'à travers les fonctions ci-dessous.
alter table public.api_keys enable row level security;
revoke all on public.api_keys from anon, authenticated;

alter table public.snapshots
  add column api_key_id bigint references public.api_keys (id) on delete set null,
  add column pending_rows jsonb,
  add constraint snapshots_pending_rows_check check (pending_rows is null or status = 'pending');

-- ---------------------------------------------------------------------------------------------
-- Fonctions internes
-- ---------------------------------------------------------------------------------------------

-- Entier JSON dans [p_min, p_max] ; null accepté seulement si p_nullable.
create function public.jsonb_integer_ok(
  p_value jsonb,
  p_min numeric,
  p_max numeric,
  p_nullable boolean
) returns boolean
language plpgsql immutable set search_path = public as $$
declare
  v numeric;
begin
  if p_value is null or jsonb_typeof(p_value) = 'null' then
    return p_nullable;
  end if;
  if jsonb_typeof(p_value) <> 'number' then
    return false;
  end if;
  v := p_value::numeric;
  return v = trunc(v)
    and (p_min is null or v >= p_min)
    and (p_max is null or v <= p_max);
end;
$$;

-- Forme d'un relevé envoyé par le module, vérifiée dans l'ordre (aucun cast avant le type).
-- p_rows : [{ "name": text, "rank": int|null, "chiffre": int, "capital": int|null, "employees": int|null }]
create function public.snapshot_rows_valid(p_rows jsonb) returns boolean
language plpgsql immutable set search_path = public as $$
declare
  v_row jsonb;
  v_name text;
  v_names text[] := '{}';
begin
  if p_rows is null or jsonb_typeof(p_rows) <> 'array' then
    return false;
  end if;
  if jsonb_array_length(p_rows) not between 1 and 200 or octet_length(p_rows::text) > 65536 then
    return false;
  end if;

  for v_row in select value from jsonb_array_elements(p_rows) loop
    if jsonb_typeof(v_row) <> 'object' or jsonb_typeof(v_row -> 'name') is distinct from 'string' then
      return false;
    end if;
    v_name := v_row ->> 'name';
    if v_name <> btrim(v_name) or char_length(v_name) not between 1 and 100 or v_name = any (v_names) then
      return false;
    end if;
    v_names := v_names || v_name;

    if not (
      public.jsonb_integer_ok(v_row -> 'rank', 1, 2147483647, true)
      and public.jsonb_integer_ok(v_row -> 'chiffre', 0, 9007199254740991, false)
      and public.jsonb_integer_ok(v_row -> 'capital', -9007199254740991, 9007199254740991, true)
      and public.jsonb_integer_ok(v_row -> 'employees', 0, 2147483647, true)
    ) then
      return false;
    end if;
  end loop;

  return true;
end;
$$;

-- Identifie une clé active et note son usage ; null si la clé est inconnue ou révoquée.
create function public.api_key_touch(p_key text) returns bigint
language sql volatile security definer set search_path = public as $$
  update public.api_keys
     set last_used_at = now()
   where key_hash = extensions.digest(p_key, 'sha256')
     and revoked_at is null
  returning id;
$$;

create function public.api_key_json(p_key public.api_keys) returns jsonb
language sql immutable set search_path = public as $$
  select jsonb_build_object(
    'id', p_key.id,
    'name', p_key.name,
    'prefix', p_key.prefix,
    'createdAt', p_key.created_at,
    'lastUsedAt', p_key.last_used_at,
    'revokedAt', p_key.revoked_at
  );
$$;

revoke all on function public.jsonb_integer_ok from public, anon, authenticated;
revoke all on function public.snapshot_rows_valid from public, anon, authenticated;
revoke all on function public.api_key_touch from public, anon, authenticated;
revoke all on function public.api_key_json from public, anon, authenticated;

-- ---------------------------------------------------------------------------------------------
-- API du module (appelées par la fonction Vercel avec la clé anon)
-- ---------------------------------------------------------------------------------------------

-- Dépose le relevé du jour en attente de validation. Les cas attendus sont renvoyés, pas levés,
-- pour garder la trace d'usage de la clé :
--   unauthorized | invalid | published | unchanged | pending_other_key | busy | replaced | created
create function public.ingest_snapshot(p_key text, p_taken_on date, p_rows jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_key_id bigint;
  v_today date := (now() at time zone 'Europe/Paris')::date;
  v_existing public.snapshots%rowtype;
  v_id bigint;
begin
  v_key_id := public.api_key_touch(p_key);
  if v_key_id is null then
    return jsonb_build_object('outcome', 'unauthorized');
  end if;

  if p_taken_on is null
     or p_taken_on > v_today + 1
     or p_taken_on < v_today - 7
     or not public.snapshot_rows_valid(p_rows) then
    return jsonb_build_object('outcome', 'invalid');
  end if;

  select * into v_existing from public.snapshots where taken_on = p_taken_on for update;
  if found then
    if v_existing.status = 'published' then
      return jsonb_build_object('outcome', 'published', 'snapshotId', v_existing.id);
    end if;
    if v_existing.pending_rows = p_rows then
      return jsonb_build_object('outcome', 'unchanged', 'snapshotId', v_existing.id);
    end if;
    if v_existing.api_key_id is distinct from v_key_id then
      return jsonb_build_object('outcome', 'pending_other_key');
    end if;
    update public.snapshots
       set pending_rows = p_rows, created_at = now()
     where id = v_existing.id;
    return jsonb_build_object('outcome', 'replaced', 'snapshotId', v_existing.id);
  end if;

  begin
    insert into public.snapshots (taken_on, source, status, api_key_id, pending_rows)
    values (p_taken_on, 'userscript', 'pending', v_key_id, p_rows)
    returning id into v_id;
  exception when unique_violation then
    -- Un autre envoi pour la même date est arrivé entre-temps.
    return jsonb_build_object('outcome', 'busy');
  end;

  return jsonb_build_object('outcome', 'created', 'snapshotId', v_id);
end;
$$;

-- Vérifie une clé et dit où en est le relevé d'une date (aujourd'hui, heure de Paris, par défaut).
create function public.api_key_status(p_key text, p_date date default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_key_id bigint;
  v_date date := coalesce(p_date, (now() at time zone 'Europe/Paris')::date);
  v_state public.snapshot_status;
begin
  v_key_id := public.api_key_touch(p_key);
  if v_key_id is null then
    return jsonb_build_object('outcome', 'unauthorized');
  end if;

  select status into v_state from public.snapshots where taken_on = v_date;

  return jsonb_build_object(
    'outcome', 'ok',
    'keyName', (select name from public.api_keys where id = v_key_id),
    'date', v_date,
    'state', coalesce(v_state::text, 'absent'),
    'lastPublished', (select max(taken_on) from public.snapshots where status = 'published')
  );
end;
$$;

revoke all on function public.ingest_snapshot from public, anon, authenticated;
revoke all on function public.api_key_status from public, anon, authenticated;
grant execute on function public.ingest_snapshot to anon, authenticated;
grant execute on function public.api_key_status to anon, authenticated;

-- ---------------------------------------------------------------------------------------------
-- Administration (écran /releves)
-- ---------------------------------------------------------------------------------------------

-- Crée une clé et la renvoie en clair une seule fois : seule son empreinte est gardée.
create function public.create_api_key(p_name text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_secret text;
  v_key public.api_keys%rowtype;
begin
  if not public.is_admin() then
    raise exception 'gestion des clés réservée aux administrateurs' using errcode = '42501';
  end if;
  if p_name is null or char_length(btrim(p_name)) not between 1 and 60 then
    raise exception 'le nom de la clé doit compter de 1 à 60 caractères' using errcode = '22023';
  end if;

  v_secret := 'knx_' || encode(extensions.gen_random_bytes(32), 'hex');
  insert into public.api_keys (name, prefix, key_hash, created_by)
  values (btrim(p_name), left(v_secret, 12), extensions.digest(v_secret, 'sha256'), auth.uid())
  returning * into v_key;

  return jsonb_build_object('key', public.api_key_json(v_key), 'secret', v_secret);
end;
$$;

create function public.revoke_api_key(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then
    raise exception 'gestion des clés réservée aux administrateurs' using errcode = '42501';
  end if;
  update public.api_keys set revoked_at = now() where id = p_id and revoked_at is null;
  if not found then
    raise exception 'clé introuvable ou déjà révoquée' using errcode = 'P0002';
  end if;
end;
$$;

create function public.list_api_keys() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then
    raise exception 'gestion des clés réservée aux administrateurs' using errcode = '42501';
  end if;
  return coalesce((
    select jsonb_agg(public.api_key_json(k) order by k.revoked_at is not null, k.created_at desc)
    from public.api_keys k
  ), '[]'::jsonb);
end;
$$;

-- Envois en attente, du plus récent au plus ancien, avec la clé qui les a déposés.
create function public.pending_snapshots() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then
    raise exception 'validation réservée aux administrateurs' using errcode = '42501';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', s.id,
      'date', s.taken_on,
      'source', s.source,
      'receivedAt', s.created_at,
      'key', case when k.id is null then null else jsonb_build_object(
        'name', k.name,
        'prefix', k.prefix,
        'revoked', k.revoked_at is not null
      ) end,
      'rows', coalesce(s.pending_rows, (
        select coalesce(jsonb_agg(jsonb_build_object(
          'name', c.name,
          'rank', r.rank,
          'chiffre', r.chiffre,
          'capital', r.capital,
          'employees', r.employees
        )), '[]'::jsonb)
        from public.snapshot_rows r
        join public.companies c on c.id = r.company_id
        where r.snapshot_id = s.id
      ))
    ) order by s.taken_on desc)
    from public.snapshots s
    left join public.api_keys k on k.id = s.api_key_id
    where s.status = 'pending'
  ), '[]'::jsonb);
end;
$$;

-- Publie un envoi en attente : crée alors seulement les entreprises inconnues et les lignes.
create function public.publish_pending_snapshot(p_id bigint) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_snapshot public.snapshots%rowtype;
begin
  if not public.is_admin() then
    raise exception 'publication réservée aux administrateurs' using errcode = '42501';
  end if;

  select * into v_snapshot from public.snapshots where id = p_id and status = 'pending' for update;
  if not found then
    raise exception 'envoi en attente introuvable' using errcode = 'P0002';
  end if;

  if v_snapshot.pending_rows is not null then
    insert into public.companies (name)
    select distinct r ->> 'name' from jsonb_array_elements(v_snapshot.pending_rows) r
    on conflict (name) do nothing;

    insert into public.snapshot_rows (snapshot_id, company_id, rank, chiffre, capital, employees)
    select
      p_id,
      c.id,
      nullif(r ->> 'rank', '')::integer,
      (r ->> 'chiffre')::bigint,
      nullif(r ->> 'capital', '')::bigint,
      nullif(r ->> 'employees', '')::integer
    from jsonb_array_elements(v_snapshot.pending_rows) r
    join public.companies c on c.name = r ->> 'name';
  end if;

  update public.snapshots
     set status = 'published', pending_rows = null, created_by = auth.uid()
   where id = p_id;

  return p_id;
end;
$$;

create function public.reject_pending_snapshot(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then
    raise exception 'validation réservée aux administrateurs' using errcode = '42501';
  end if;
  delete from public.snapshots where id = p_id and status = 'pending';
  if not found then
    raise exception 'envoi en attente introuvable' using errcode = 'P0002';
  end if;
end;
$$;

revoke all on function public.create_api_key from public, anon, authenticated;
revoke all on function public.revoke_api_key from public, anon, authenticated;
revoke all on function public.list_api_keys from public, anon, authenticated;
revoke all on function public.pending_snapshots from public, anon, authenticated;
revoke all on function public.publish_pending_snapshot from public, anon, authenticated;
revoke all on function public.reject_pending_snapshot from public, anon, authenticated;
grant execute on function public.create_api_key to authenticated;
grant execute on function public.revoke_api_key to authenticated;
grant execute on function public.list_api_keys to authenticated;
grant execute on function public.pending_snapshots to authenticated;
grant execute on function public.publish_pending_snapshot to authenticated;
grant execute on function public.reject_pending_snapshot to authenticated;

-- =============================================================================
-- 20261114000000_fiche_identite_historique.sql
-- =============================================================================

-- KNX — identité des corporations, fiche éditable, historique d'évènements.
-- À exécuter après 20261113000000_init.sql, sur une base vide ou déjà remplie.
--
-- L'identité d'une corporation est son id, plus son nom : elle peut être renommée, et une
-- corporation fermée ne rouvre jamais (un homonyme plus tard est une nouvelle corporation).

-- 1. Consortiums : liste gérée par les opérateurs.
create table public.consortiums (
  id bigint generated always as identity primary key,
  name text not null unique check (btrim(name) <> ''),
  color text not null default 'bleu' check (color in ('cyan', 'magenta', 'ambre', 'bleu')),
  created_at timestamptz not null default now()
);

alter table public.consortiums enable row level security;
create policy "consortiums are public" on public.consortiums
  for select to anon, authenticated using (true);
create policy "admins manage consortiums" on public.consortiums
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- 2. Fiche : consortium, secteur (liste fixe), logo, fermeture.
alter table public.companies
  add column consortium_id bigint references public.consortiums (id) on delete set null,
  add column logo_url text,
  add column closed_on date;

update public.companies set sector = null
where sector not in (
  'agence-immobiliere', 'banque', 'bar-restaurant', 'boutique-armes', 'boutique-equipement',
  'boutique-specialisee', 'usine-production', 'technopole', 'atelier-personnalisation'
);
alter table public.companies add constraint companies_sector_check check (
  sector is null or sector in (
    'agence-immobiliere', 'banque', 'bar-restaurant', 'boutique-armes', 'boutique-equipement',
    'boutique-specialisee', 'usine-production', 'technopole', 'atelier-personnalisation'
  )
);

comment on column public.companies.aliases is 'Anciens noms, du plus ancien au plus récent.';
comment on column public.companies.closed_on is
  'Date du premier relevé dont la corporation est absente. Une fermeture est définitive.';

-- Groupes : ceux déjà saisis, plus les trois maisons repérées par le nom.
insert into public.consortiums (name, color)
values ('Armacham', 'cyan'), ('Sovereign', 'magenta'), ('Donnellys', 'ambre')
on conflict (name) do nothing;
insert into public.consortiums (name)
select distinct group_name from public.companies where group_name is not null
on conflict (name) do nothing;
update public.companies c set consortium_id = k.id
from public.consortiums k
where c.consortium_id is null and (c.group_name = k.name or c.name like k.name || ' %');
alter table public.companies drop column group_name;

-- Le nom n'est unique que parmi les corporations ouvertes.
alter table public.companies drop constraint companies_name_key;
create unique index companies_open_name_key on public.companies (name) where closed_on is null;

-- 3. Correction de données : Paradox a fermé, puis une nouvelle Paradox a ouvert, avant le relevé
-- du 11 novembre 2026 (CA 57 894 → 0, capital 785 352 → 3 340). Les deux étaient confondues.
do $$
declare
  v_old bigint;
  v_new bigint;
  v_split constant date := '2026-11-11';
begin
  select id into v_old from public.companies where name = 'Paradox' and closed_on is null;
  if v_old is null then return; end if;
  if not exists (
    select 1 from public.snapshot_rows r join public.snapshots s on s.id = r.snapshot_id
    where r.company_id = v_old and s.taken_on < v_split and r.chiffre > 0
  ) or not exists (
    select 1 from public.snapshot_rows r join public.snapshots s on s.id = r.snapshot_id
    where r.company_id = v_old and s.taken_on = v_split and r.chiffre = 0
  ) then
    return;
  end if;
  update public.companies set closed_on = v_split where id = v_old;
  insert into public.companies (name) values ('Paradox') returning id into v_new;
  update public.snapshot_rows r set company_id = v_new
  from public.snapshots s
  where s.id = r.snapshot_id and r.company_id = v_old and s.taken_on >= v_split;
end;
$$;

-- 4. Historique : évènements datés, enregistrés par KNX (renommages) ou saisis.
create table public.company_events (
  id bigint generated always as identity primary key,
  company_id bigint not null references public.companies (id) on delete cascade,
  occurred_on date not null,
  kind text not null check (kind in ('renamed', 'ceo_change', 'closed', 'other')),
  details jsonb not null default '{}'::jsonb,
  note text,
  origin text not null default 'manual' check (origin in ('manual', 'auto')),
  created_at timestamptz not null default now(),
  created_by uuid references auth.users (id) on delete set null
);

create index company_events_company_idx on public.company_events (company_id, occurred_on);

alter table public.company_events enable row level security;
create policy "events are public" on public.company_events
  for select to anon, authenticated using (true);
create policy "admins manage events" on public.company_events
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- 5. Logos : bucket Storage company-logos et ses policies, propres à Supabase. Les logos
-- passent dans Postgres (migration 0002_logos).

-- 6. Publication v2. L'aperçu a déjà décidé qui est qui ; la fonction applique.
-- p_rows : [{ "company_id": text|null, "name": text, "rank": int|null, "chiffre": int,
--             "capital": int|null, "employees": int|null }]
--   company_id null      → nouvelle corporation ;
--   company_id, autre nom → renommage (ancien nom gardé, évènement « renamed »).
-- p_closures : corporations fermées à cette date (absentes, ou remplacées par un homonyme).
drop function public.publish_snapshot(
  date, public.snapshot_source, jsonb, boolean, public.snapshot_status
);

create function public.publish_snapshot(
  p_taken_on date,
  p_source public.snapshot_source,
  p_rows jsonb,
  p_closures bigint[] default '{}',
  p_replace boolean default false,
  p_status public.snapshot_status default 'published'
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_snapshot_id bigint;
  v_count integer;
  r record;
begin
  if not public.is_admin() then
    raise exception 'publication réservée aux administrateurs' using errcode = '42501';
  end if;
  if jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) = 0 then
    raise exception 'relevé vide';
  end if;

  if p_replace then
    -- Défaire le relevé remplacé : ses lignes, les corporations qu'il a créées, ses fermetures.
    delete from public.snapshots where taken_on = p_taken_on;
    delete from public.companies c
    where not exists (select 1 from public.snapshot_rows sr where sr.company_id = c.id)
      and not exists (select 1 from public.company_events e where e.company_id = c.id);
    update public.companies set closed_on = null where closed_on = p_taken_on;
  elsif exists (select 1 from public.snapshots where taken_on = p_taken_on) then
    raise exception 'un relevé existe déjà pour le %', p_taken_on using errcode = '23505';
  end if;

  -- Chaque corporation désignée doit exister et être ouverte à cette date.
  select x->>'name' as name into r
  from jsonb_array_elements(p_rows) x
  left join public.companies c on c.id = nullif(x->>'company_id', '')::bigint
  where nullif(x->>'company_id', '') is not null
    and (c.id is null or (c.closed_on is not null and c.closed_on <= p_taken_on)
         or c.id = any(p_closures))
  limit 1;
  if found then
    raise exception 'corporation inconnue ou fermée pour « % »', r.name;
  end if;

  update public.companies set closed_on = p_taken_on
  where id = any(p_closures) and closed_on is null;

  for r in
    select c.id, c.name as old_name, x->>'name' as new_name
    from jsonb_array_elements(p_rows) x
    join public.companies c on c.id = nullif(x->>'company_id', '')::bigint
    where c.name <> x->>'name' and c.closed_on is null
  loop
    update public.companies
    set name = r.new_name, aliases = array_append(aliases, r.old_name)
    where id = r.id;
    insert into public.company_events (company_id, occurred_on, kind, details, origin, created_by)
    values (
      r.id, p_taken_on, 'renamed',
      jsonb_build_object('from', r.old_name, 'to', r.new_name), 'auto', auth.uid()
    );
  end loop;

  for r in
    select x->>'name' as name from jsonb_array_elements(p_rows) x
    where nullif(x->>'company_id', '') is null
  loop
    begin
      insert into public.companies (name) values (r.name);
    exception when unique_violation then
      raise exception 'une corporation ouverte porte déjà le nom « % »', r.name
        using errcode = '23505';
    end;
  end loop;

  insert into public.snapshots (taken_on, source, status, created_by)
  values (p_taken_on, p_source, p_status, auth.uid())
  returning id into v_snapshot_id;

  insert into public.snapshot_rows (snapshot_id, company_id, rank, chiffre, capital, employees)
  select
    v_snapshot_id,
    coalesce(nullif(x->>'company_id', '')::bigint, c.id),
    nullif(x->>'rank', '')::integer,
    (x->>'chiffre')::bigint,
    nullif(x->>'capital', '')::bigint,
    nullif(x->>'employees', '')::integer
  from jsonb_array_elements(p_rows) x
  left join public.companies c
    on nullif(x->>'company_id', '') is null and c.name = x->>'name' and c.closed_on is null;

  get diagnostics v_count = row_count;
  if v_count <> jsonb_array_length(p_rows) then
    raise exception 'relevé incohérent : % lignes enregistrées sur %', v_count, jsonb_array_length(p_rows);
  end if;

  return v_snapshot_id;
end;
$$;

revoke all on function public.publish_snapshot from public, anon;
grant execute on function public.publish_snapshot to authenticated;

-- 7. Jeu de données complet v2 : ids en texte, consortiums, évènements.
create or replace function public.market_dataset() returns jsonb
language sql stable security invoker set search_path = public as $$
  select jsonb_build_object(
    'generatedAt', now(),
    'companies', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', c.id::text,
        'name', c.name,
        'formerNames', c.aliases,
        'consortiumId', c.consortium_id::text,
        'sector', c.sector,
        'creationOverride', c.creation_override,
        'closedOn', c.closed_on,
        'logoUrl', c.logo_url
      ) order by c.name, c.id)
      from public.companies c
    ), '[]'::jsonb),
    'consortiums', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', k.id::text,
        'name', k.name,
        'color', k.color
      ) order by k.name)
      from public.consortiums k
    ), '[]'::jsonb),
    'events', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', e.id::text,
        'companyId', e.company_id::text,
        'date', e.occurred_on,
        'kind', e.kind,
        'details', e.details,
        'note', e.note,
        'origin', e.origin
      ) order by e.occurred_on, e.id)
      from public.company_events e
    ), '[]'::jsonb),
    'snapshots', coalesce((
      select jsonb_agg(jsonb_build_object(
        'date', s.taken_on,
        'source', s.source,
        'rows', coalesce((
          select jsonb_agg(jsonb_build_object(
            'companyId', r.company_id::text,
            'rank', r.rank,
            'chiffre', r.chiffre,
            'capital', r.capital,
            'employees', r.employees
          ))
          from public.snapshot_rows r
          where r.snapshot_id = s.id
        ), '[]'::jsonb)
      ) order by s.taken_on)
      from public.snapshots s
      where s.status = 'published'
    ), '[]'::jsonb)
  );
$$;

grant execute on function public.market_dataset to anon, authenticated;

-- =============================================================================
-- 20261114100000_publication_envois_identite.sql
-- =============================================================================

-- KNX — les envois du module de jeu suivent les mêmes règles d'identité que la saisie.
-- À exécuter après 20261113100000_userscript_api.sql et 20261114000000_fiche_identite_historique.sql.
--
-- Depuis la migration fiche-identité, le nom n'est plus unique : publish_pending_snapshot, qui
-- faisait « on conflict (name) », échouait. L'opérateur valide désormais un envoi comme une
-- saisie (renommages, refondations, fermetures) et une seule fonction applique ses décisions.

-- Applique un relevé résolu à un relevé existant : fermetures, renommages (ancien nom gardé,
-- évènement « renamed »), créations, lignes. Fonction interne, appelée par les deux publications.
-- p_rows : [{ "company_id": text|null, "name": text, "rank": int|null, "chiffre": int,
--             "capital": int|null, "employees": int|null }]
create function public.apply_report(
  p_snapshot_id bigint,
  p_taken_on date,
  p_rows jsonb,
  p_closures bigint[]
) returns void
language plpgsql set search_path = public as $$
declare
  v_count integer;
  r record;
begin
  if jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) = 0 then
    raise exception 'relevé vide';
  end if;

  -- Chaque corporation désignée doit exister et être ouverte à cette date.
  select x->>'name' as name into r
  from jsonb_array_elements(p_rows) x
  left join public.companies c on c.id = nullif(x->>'company_id', '')::bigint
  where nullif(x->>'company_id', '') is not null
    and (c.id is null or (c.closed_on is not null and c.closed_on <= p_taken_on)
         or c.id = any(p_closures))
  limit 1;
  if found then
    raise exception 'corporation inconnue ou fermée pour « % »', r.name;
  end if;

  update public.companies set closed_on = p_taken_on
  where id = any(p_closures) and closed_on is null;

  for r in
    select c.id, c.name as old_name, x->>'name' as new_name
    from jsonb_array_elements(p_rows) x
    join public.companies c on c.id = nullif(x->>'company_id', '')::bigint
    where c.name <> x->>'name' and c.closed_on is null
  loop
    update public.companies
    set name = r.new_name, aliases = array_append(aliases, r.old_name)
    where id = r.id;
    insert into public.company_events (company_id, occurred_on, kind, details, origin, created_by)
    values (
      r.id, p_taken_on, 'renamed',
      jsonb_build_object('from', r.old_name, 'to', r.new_name), 'auto', auth.uid()
    );
  end loop;

  for r in
    select x->>'name' as name from jsonb_array_elements(p_rows) x
    where nullif(x->>'company_id', '') is null
  loop
    begin
      insert into public.companies (name) values (r.name);
    exception when unique_violation then
      raise exception 'une corporation ouverte porte déjà le nom « % »', r.name
        using errcode = '23505';
    end;
  end loop;

  insert into public.snapshot_rows (snapshot_id, company_id, rank, chiffre, capital, employees)
  select
    p_snapshot_id,
    coalesce(nullif(x->>'company_id', '')::bigint, c.id),
    nullif(x->>'rank', '')::integer,
    (x->>'chiffre')::bigint,
    nullif(x->>'capital', '')::bigint,
    nullif(x->>'employees', '')::integer
  from jsonb_array_elements(p_rows) x
  left join public.companies c
    on nullif(x->>'company_id', '') is null and c.name = x->>'name' and c.closed_on is null;

  get diagnostics v_count = row_count;
  if v_count <> jsonb_array_length(p_rows) then
    raise exception 'relevé incohérent : % lignes enregistrées sur %', v_count, jsonb_array_length(p_rows);
  end if;
end;
$$;

revoke all on function public.apply_report from public, anon, authenticated;

-- Publication d'une saisie : même signature qu'avant, corps réduit à l'appel commun.
create or replace function public.publish_snapshot(
  p_taken_on date,
  p_source public.snapshot_source,
  p_rows jsonb,
  p_closures bigint[] default '{}',
  p_replace boolean default false,
  p_status public.snapshot_status default 'published'
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_snapshot_id bigint;
begin
  if not public.is_admin() then
    raise exception 'publication réservée aux administrateurs' using errcode = '42501';
  end if;

  if p_replace then
    -- Défaire le relevé remplacé (ou l'envoi en attente) : ses lignes, les corporations qu'il a
    -- créées, ses fermetures.
    delete from public.snapshots where taken_on = p_taken_on;
    delete from public.companies c
    where not exists (select 1 from public.snapshot_rows sr where sr.company_id = c.id)
      and not exists (select 1 from public.company_events e where e.company_id = c.id);
    update public.companies set closed_on = null where closed_on = p_taken_on;
  elsif exists (select 1 from public.snapshots where taken_on = p_taken_on) then
    raise exception 'un relevé existe déjà pour le %', p_taken_on using errcode = '23505';
  end if;

  insert into public.snapshots (taken_on, source, status, created_by)
  values (p_taken_on, p_source, p_status, auth.uid())
  returning id into v_snapshot_id;

  perform public.apply_report(v_snapshot_id, p_taken_on, p_rows, p_closures);
  return v_snapshot_id;
end;
$$;

-- Validation d'un envoi du module : les lignes reçues, résolues par l'opérateur dans l'aperçu.
drop function public.publish_pending_snapshot(bigint);

create function public.publish_pending_snapshot(
  p_id bigint,
  p_rows jsonb,
  p_closures bigint[] default '{}'
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_snapshot public.snapshots%rowtype;
begin
  if not public.is_admin() then
    raise exception 'publication réservée aux administrateurs' using errcode = '42501';
  end if;

  select * into v_snapshot from public.snapshots where id = p_id and status = 'pending' for update;
  if not found then
    raise exception 'envoi en attente introuvable' using errcode = 'P0002';
  end if;

  if v_snapshot.pending_rows is not null then
    -- Les décisions portent sur l'envoi tel que reçu : mêmes corporations, mêmes noms.
    if (select array_agg(x->>'name' order by x->>'name') from jsonb_array_elements(p_rows) x)
       is distinct from
       (select array_agg(x->>'name' order by x->>'name')
        from jsonb_array_elements(v_snapshot.pending_rows) x) then
      raise exception 'l''envoi a changé depuis son affichage : rechargez la page';
    end if;
    perform public.apply_report(p_id, v_snapshot.taken_on, p_rows, p_closures);
  end if;

  update public.snapshots
     set status = 'published', pending_rows = null, created_by = auth.uid()
   where id = p_id;

  return p_id;
end;
$$;

revoke all on function public.publish_pending_snapshot from public, anon, authenticated;
grant execute on function public.publish_pending_snapshot to authenticated;

-- =============================================================================
-- 20261114200000_retrait_releve.sql
-- =============================================================================

-- KNX — retirer un relevé publié depuis le journal.
-- À exécuter après 20261114100000_publication_envois_identite.sql.
--
-- La saisie manuelle a disparu : un relevé publié par erreur ne pouvait plus être corrigé, l'API
-- refusant tout envoi pour une date déjà publiée. L'opérateur retire le relevé, ce qui défait sa
-- publication, puis le module du jeu peut renvoyer le rapport du jour.
--
-- Seul le dernier relevé publié peut être retiré : aucun relevé n'a suivi ses fermetures et ses
-- renommages, on les annule donc sans réécrire l'histoire qui vient après. Mêmes règles que le
-- mode local (planWithdrawal dans src/domain/mutations.ts).

create function public.withdraw_snapshot(p_taken_on date) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_snapshot public.snapshots%rowtype;
  v_created bigint[];
  r record;
begin
  if not public.is_admin() then
    raise exception 'retrait réservé aux administrateurs' using errcode = '42501';
  end if;

  select * into v_snapshot from public.snapshots
  where taken_on = p_taken_on and status = 'published'
  for update;
  if not found then
    raise exception 'aucun relevé publié le %', p_taken_on using errcode = 'P0002';
  end if;
  if exists (
    select 1 from public.snapshots where status = 'published' and taken_on > p_taken_on
  ) then
    raise exception 'seul le dernier relevé publié peut être retiré';
  end if;

  -- Corporations apparues avec ce relevé : aucune autre ligne, aucun évènement.
  select coalesce(array_agg(sr.company_id), '{}') into v_created
  from public.snapshot_rows sr
  where sr.snapshot_id = v_snapshot.id
    and not exists (
      select 1 from public.snapshot_rows o
      where o.company_id = sr.company_id and o.snapshot_id <> v_snapshot.id
    )
    and not exists (select 1 from public.company_events e where e.company_id = sr.company_id);

  -- Le relevé et ses lignes (on delete cascade), puis les corporations qu'il a créées.
  delete from public.snapshots where id = v_snapshot.id;
  delete from public.companies where id = any(v_created);

  -- Renommages constatés par ce relevé : la corporation reprend son nom, retiré de ses alias.
  for r in
    select e.id, e.company_id, e.details->>'from' as old_name
    from public.company_events e
    where e.occurred_on = p_taken_on
      and e.kind = 'renamed'
      and e.origin = 'auto'
      and e.details->>'from' is not null
  loop
    begin
      update public.companies
         set name = r.old_name,
             aliases = case when aliases[cardinality(aliases)] = r.old_name
                            then aliases[1:cardinality(aliases) - 1]
                            else aliases end
       where id = r.company_id;
    exception when unique_violation then
      raise exception 'deux corporations ouvertes porteraient le nom « % »', r.old_name
        using errcode = '23505';
    end;
    delete from public.company_events where id = r.id;
  end loop;

  -- Fermetures constatées par ce relevé.
  begin
    update public.companies set closed_on = null where closed_on = p_taken_on;
  exception when unique_violation then
    raise exception 'une corporation rouverte porterait le nom d''une corporation ouverte'
      using errcode = '23505';
  end;
end;
$$;

revoke all on function public.withdraw_snapshot from public, anon;
grant execute on function public.withdraw_snapshot to authenticated;

-- =============================================================================
-- 20261115000000_evenements_marche.sql
-- =============================================================================

-- KNX — évènements de marché : un fait daté qui touche toute la cote (règle du jeu, faille),
-- affiché dans l'historique de chaque corporation cotée ce jour-là et sur les graphiques.
-- À exécuter après 20261114100000_publication_envois_identite.sql.
--
-- Le seed (supabase/seed.sql) ne vide pas cette table : la relancer garde les évènements.

create table public.market_events (
  id bigint generated always as identity primary key,
  occurred_on date not null,
  -- Étiquette courte des graphiques (« ZD-385 ») ; le titre quand elle est absente.
  label text check (label is null or length(btrim(label)) between 1 and 24),
  title text not null check (length(btrim(title)) > 0),
  description text,
  -- Jours, à partir de la date, sur lesquels on lit ses effets : un flux hors CA de cette
  -- fenêtre lui est rattaché.
  span_days integer not null default 1 check (span_days between 1 and 90),
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid() references auth.users (id) on delete set null
);

create index market_events_date_idx on public.market_events (occurred_on);

alter table public.market_events enable row level security;
create policy "market events are public" on public.market_events
  for select to anon, authenticated using (true);
create policy "admins manage market events" on public.market_events
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- La faille du 23 mars 2026 : au-delà de 30 M¢, une corporation peut être piratée.
insert into public.market_events (occurred_on, label, title, description, span_days)
values (
  '2026-03-23',
  'ZD-385',
  'Faille ZD-385',
  'Une vulnérabilité zero-day dans les terminaux de trésorerie des corporations expose tout capital supérieur à 30 M¢ au piratage. En une heptade, la plupart des directions générales ramènent leurs coffres sous le seuil : les sorties de capital de cette période sont des mises à l''abri, pas des pertes.',
  7
);

-- Jeu de données complet v3 : v2 plus les évènements de marché.
create or replace function public.market_dataset() returns jsonb
language sql stable security invoker set search_path = public as $$
  select jsonb_build_object(
    'generatedAt', now(),
    'companies', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', c.id::text,
        'name', c.name,
        'formerNames', c.aliases,
        'consortiumId', c.consortium_id::text,
        'sector', c.sector,
        'creationOverride', c.creation_override,
        'closedOn', c.closed_on,
        'logoUrl', c.logo_url
      ) order by c.name, c.id)
      from public.companies c
    ), '[]'::jsonb),
    'consortiums', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', k.id::text,
        'name', k.name,
        'color', k.color
      ) order by k.name)
      from public.consortiums k
    ), '[]'::jsonb),
    'events', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', e.id::text,
        'companyId', e.company_id::text,
        'date', e.occurred_on,
        'kind', e.kind,
        'details', e.details,
        'note', e.note,
        'origin', e.origin
      ) order by e.occurred_on, e.id)
      from public.company_events e
    ), '[]'::jsonb),
    'marketEvents', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', m.id::text,
        'date', m.occurred_on,
        'label', m.label,
        'title', m.title,
        'description', m.description,
        'span', m.span_days
      ) order by m.occurred_on, m.id)
      from public.market_events m
    ), '[]'::jsonb),
    'snapshots', coalesce((
      select jsonb_agg(jsonb_build_object(
        'date', s.taken_on,
        'source', s.source,
        'rows', coalesce((
          select jsonb_agg(jsonb_build_object(
            'companyId', r.company_id::text,
            'rank', r.rank,
            'chiffre', r.chiffre,
            'capital', r.capital,
            'employees', r.employees
          ))
          from public.snapshot_rows r
          where r.snapshot_id = s.id
        ), '[]'::jsonb)
      ) order by s.taken_on)
      from public.snapshots s
      where s.status = 'published'
    ), '[]'::jsonb)
  );
$$;

grant execute on function public.market_dataset to anon, authenticated;

-- =============================================================================
-- 20261116000000_corporations_masquees.sql
-- =============================================================================

-- KNX — corporations masquées : une corporation que le jeu cote mais que KNX n'affiche pas
-- (cote, graphiques, décomptes, parts de marché). MJ Immo est tenue par les MJ pour leurs
-- besoins de construction : ce n'est pas une entreprise de joueurs.
-- À exécuter après 20261115000000_evenements_marche.sql.
--
-- Ses lignes restent lues et publiées avec chaque relevé : le jeu l'imprime, le registre doit
-- continuer à la reconnaître pour ne pas la recréer à chaque publication.

alter table public.companies add column hidden boolean not null default false;

comment on column public.companies.hidden is
  'Masquée des affichages de KNX ; toujours présente dans les relevés.';

update public.companies set hidden = true where name = 'MJ Immo' and closed_on is null;

-- Jeu de données complet v4 : v3 plus le drapeau « masquée ».
create or replace function public.market_dataset() returns jsonb
language sql stable security invoker set search_path = public as $$
  select jsonb_build_object(
    'generatedAt', now(),
    'companies', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', c.id::text,
        'name', c.name,
        'formerNames', c.aliases,
        'consortiumId', c.consortium_id::text,
        'sector', c.sector,
        'creationOverride', c.creation_override,
        'closedOn', c.closed_on,
        'logoUrl', c.logo_url,
        'hidden', c.hidden
      ) order by c.name, c.id)
      from public.companies c
    ), '[]'::jsonb),
    'consortiums', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', k.id::text,
        'name', k.name,
        'color', k.color
      ) order by k.name)
      from public.consortiums k
    ), '[]'::jsonb),
    'events', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', e.id::text,
        'companyId', e.company_id::text,
        'date', e.occurred_on,
        'kind', e.kind,
        'details', e.details,
        'note', e.note,
        'origin', e.origin
      ) order by e.occurred_on, e.id)
      from public.company_events e
    ), '[]'::jsonb),
    'marketEvents', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', m.id::text,
        'date', m.occurred_on,
        'label', m.label,
        'title', m.title,
        'description', m.description,
        'span', m.span_days
      ) order by m.occurred_on, m.id)
      from public.market_events m
    ), '[]'::jsonb),
    'snapshots', coalesce((
      select jsonb_agg(jsonb_build_object(
        'date', s.taken_on,
        'source', s.source,
        'rows', coalesce((
          select jsonb_agg(jsonb_build_object(
            'companyId', r.company_id::text,
            'rank', r.rank,
            'chiffre', r.chiffre,
            'capital', r.capital,
            'employees', r.employees
          ))
          from public.snapshot_rows r
          where r.snapshot_id = s.id
        ), '[]'::jsonb)
      ) order by s.taken_on)
      from public.snapshots s
      where s.status = 'published'
    ), '[]'::jsonb)
  );
$$;

grant execute on function public.market_dataset to anon, authenticated;

-- =============================================================================
-- 20261117000000_notation_agence.sql
-- =============================================================================

-- KNX — notation de l'Agence impériale de notation des entreprises, et quartier des corporations.
-- À exécuter après 20261116000000_corporations_masquees.sql.
--
-- Une notation est un acte daté : la catégorie, le score, chaque critère (valeur, note, source)
-- et ce que l'opérateur a saisi sont figés à la publication, avec la version de la méthode suivie.
-- Le seed (supabase/seed.sql) vide cette table avec les corporations : ne pas le relancer après
-- avoir noté depuis le site.

-- 1. Quartier d'implantation : critère « Localisation » de la notation.
alter table public.companies
  add column district text check (district in ('cv', 'bv', 'hv'));

-- 2. Notations publiées.
create table public.company_ratings (
  id bigint generated always as identity primary key,
  company_id bigint not null references public.companies (id) on delete cascade,
  rated_on date not null,
  method text not null,
  category text not null
    check (category in ('omega', 'alpha', 'beta', 'gamma', 'delta', 'epsilon')),
  confidence text not null check (confidence in ('high', 'standard', 'low')),
  outlook text not null check (outlook in ('positive', 'stable', 'negative')),
  score numeric(4, 2) not null check (score between 0 and 5),
  axes jsonb not null,
  criteria jsonb not null,
  inputs jsonb not null,
  district text check (district in ('cv', 'bv', 'hv')),
  rationale text,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid() references auth.users (id) on delete set null,
  unique (company_id, rated_on)
);

create index company_ratings_company_idx on public.company_ratings (company_id, rated_on);

alter table public.company_ratings enable row level security;
create policy "ratings are public" on public.company_ratings
  for select to anon, authenticated using (true);
create policy "admins manage ratings" on public.company_ratings
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- 3. Jeu de données complet v5 : v4 (corporations masquées) plus le quartier et les notations.
create or replace function public.market_dataset() returns jsonb
language sql stable security invoker set search_path = public as $$
  select jsonb_build_object(
    'generatedAt', now(),
    'companies', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', c.id::text,
        'name', c.name,
        'formerNames', c.aliases,
        'consortiumId', c.consortium_id::text,
        'sector', c.sector,
        'district', c.district,
        'creationOverride', c.creation_override,
        'closedOn', c.closed_on,
        'logoUrl', c.logo_url,
        'hidden', c.hidden
      ) order by c.name, c.id)
      from public.companies c
    ), '[]'::jsonb),
    'consortiums', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', k.id::text,
        'name', k.name,
        'color', k.color
      ) order by k.name)
      from public.consortiums k
    ), '[]'::jsonb),
    'events', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', e.id::text,
        'companyId', e.company_id::text,
        'date', e.occurred_on,
        'kind', e.kind,
        'details', e.details,
        'note', e.note,
        'origin', e.origin
      ) order by e.occurred_on, e.id)
      from public.company_events e
    ), '[]'::jsonb),
    'marketEvents', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', m.id::text,
        'date', m.occurred_on,
        'label', m.label,
        'title', m.title,
        'description', m.description,
        'span', m.span_days
      ) order by m.occurred_on, m.id)
      from public.market_events m
    ), '[]'::jsonb),
    'ratings', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', r.id::text,
        'companyId', r.company_id::text,
        'date', r.rated_on,
        'method', r.method,
        'category', r.category,
        'confidence', r.confidence,
        'outlook', r.outlook,
        'score', r.score,
        'axes', r.axes,
        'criteria', r.criteria,
        'inputs', r.inputs,
        'district', r.district,
        'rationale', r.rationale
      ) order by r.rated_on, r.id)
      from public.company_ratings r
    ), '[]'::jsonb),
    'snapshots', coalesce((
      select jsonb_agg(jsonb_build_object(
        'date', s.taken_on,
        'source', s.source,
        'rows', coalesce((
          select jsonb_agg(jsonb_build_object(
            'companyId', r.company_id::text,
            'rank', r.rank,
            'chiffre', r.chiffre,
            'capital', r.capital,
            'employees', r.employees
          ))
          from public.snapshot_rows r
          where r.snapshot_id = s.id
        ), '[]'::jsonb)
      ) order by s.taken_on)
      from public.snapshots s
      where s.status = 'published'
    ), '[]'::jsonb)
  );
$$;

grant execute on function public.market_dataset to anon, authenticated;

-- =============================================================================
-- 20261118000000_fiches_vies.sql
-- =============================================================================

-- KNX — une fiche, plusieurs vies.
-- À exécuter après 20261117000000_notation_agence.sql.
--
-- Une corporation détruite puis refondée sous le même nom est, pour le jeu, une nouvelle
-- entreprise : son âge et son chiffre moyen repartent de zéro. Pour la cité, c'est la même maison.
-- `companies` reste une vie (tous les calculs restent par vie) ; une fiche (`company_profiles`)
-- regroupe les vies et porte ce qui ne change pas avec elles : logo, consortium, secteur,
-- quartier, masquage. Une fiche a au plus une vie ouverte. Les notations de l'Agence restent
-- attachées à la vie notée : elles reposent sur son âge et son chiffre.

-- 1. Les fiches.
create table public.company_profiles (
  id bigint generated always as identity primary key,
  consortium_id bigint references public.consortiums (id) on delete set null,
  sector text check (
    sector is null or sector in (
      'agence-immobiliere', 'banque', 'bar-restaurant', 'boutique-armes', 'boutique-equipement',
      'boutique-specialisee', 'usine-production', 'technopole', 'atelier-personnalisation'
    )
  ),
  district text check (district in ('cv', 'bv', 'hv')),
  logo_url text,
  hidden boolean not null default false,
  created_at timestamptz not null default now()
);

comment on table public.company_profiles is
  'Fiche d''une corporation : commune à toutes ses vies (refondations sous le même nom).';
comment on column public.company_profiles.hidden is
  'Masquée des affichages de KNX ; toujours présente dans les relevés.';

alter table public.company_profiles enable row level security;
create policy "profiles are public" on public.company_profiles
  for select to anon, authenticated using (true);
create policy "admins manage profiles" on public.company_profiles
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- 2. Chaque vie rejoint la fiche de son nom : les vies d'un même nom (Paradox, fermée puis
-- rouverte le 11 novembre 2026) partagent une fiche. Les champs de fiche viennent de la vie la
-- plus récente qui en a un.
alter table public.companies
  add column profile_id bigint references public.company_profiles (id) on delete restrict;

do $$
declare
  r record;
  v_profile bigint;
begin
  for r in select name from public.companies group by name loop
    insert into public.company_profiles (consortium_id, sector, district, logo_url, hidden)
    values (
      (select c.consortium_id from public.companies c
       where c.name = r.name and c.consortium_id is not null
       order by c.closed_on desc nulls first, c.id desc limit 1),
      (select c.sector from public.companies c
       where c.name = r.name and c.sector is not null
       order by c.closed_on desc nulls first, c.id desc limit 1),
      (select c.district from public.companies c
       where c.name = r.name and c.district is not null
       order by c.closed_on desc nulls first, c.id desc limit 1),
      (select c.logo_url from public.companies c
       where c.name = r.name and c.logo_url is not null
       order by c.closed_on desc nulls first, c.id desc limit 1),
      coalesce((select bool_or(c.hidden) from public.companies c where c.name = r.name), false)
    )
    returning id into v_profile;
    update public.companies set profile_id = v_profile where name = r.name;
  end loop;
end;
$$;

alter table public.companies alter column profile_id set not null;
create index companies_profile_idx on public.companies (profile_id);
create unique index companies_one_open_life on public.companies (profile_id)
  where closed_on is null;

comment on column public.companies.profile_id is
  'Fiche de cette vie. Une refondation ouvre une nouvelle vie sur la même fiche.';

-- 3. Les champs de fiche quittent les vies.
alter table public.companies
  drop column consortium_id,
  drop column sector,
  drop column district,
  drop column logo_url,
  drop column hidden;

-- 4. Jeu de données complet v6 : v5 (notations, quartier) plus les fiches, et la fiche de chaque
-- vie. Les champs de fiche restent aussi sur chaque vie pour un site pas encore redéployé.
create or replace function public.market_dataset() returns jsonb
language sql stable security invoker set search_path = public as $$
  select jsonb_build_object(
    'generatedAt', now(),
    'profiles', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', p.id::text,
        'consortiumId', p.consortium_id::text,
        'sector', p.sector,
        'district', p.district,
        'logoUrl', p.logo_url,
        'hidden', p.hidden
      ) order by p.id)
      from public.company_profiles p
    ), '[]'::jsonb),
    'companies', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', c.id::text,
        'profileId', c.profile_id::text,
        'name', c.name,
        'formerNames', c.aliases,
        'creationOverride', c.creation_override,
        'closedOn', c.closed_on,
        'consortiumId', p.consortium_id::text,
        'sector', p.sector,
        'district', p.district,
        'logoUrl', p.logo_url,
        'hidden', p.hidden
      ) order by c.name, c.id)
      from public.companies c
      join public.company_profiles p on p.id = c.profile_id
    ), '[]'::jsonb),
    'consortiums', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', k.id::text,
        'name', k.name,
        'color', k.color
      ) order by k.name)
      from public.consortiums k
    ), '[]'::jsonb),
    'events', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', e.id::text,
        'companyId', e.company_id::text,
        'date', e.occurred_on,
        'kind', e.kind,
        'details', e.details,
        'note', e.note,
        'origin', e.origin
      ) order by e.occurred_on, e.id)
      from public.company_events e
    ), '[]'::jsonb),
    'marketEvents', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', m.id::text,
        'date', m.occurred_on,
        'label', m.label,
        'title', m.title,
        'description', m.description,
        'span', m.span_days
      ) order by m.occurred_on, m.id)
      from public.market_events m
    ), '[]'::jsonb),
    'ratings', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', r.id::text,
        'companyId', r.company_id::text,
        'date', r.rated_on,
        'method', r.method,
        'category', r.category,
        'confidence', r.confidence,
        'outlook', r.outlook,
        'score', r.score,
        'axes', r.axes,
        'criteria', r.criteria,
        'inputs', r.inputs,
        'district', r.district,
        'rationale', r.rationale
      ) order by r.rated_on, r.id)
      from public.company_ratings r
    ), '[]'::jsonb),
    'snapshots', coalesce((
      select jsonb_agg(jsonb_build_object(
        'date', s.taken_on,
        'source', s.source,
        'rows', coalesce((
          select jsonb_agg(jsonb_build_object(
            'companyId', r.company_id::text,
            'rank', r.rank,
            'chiffre', r.chiffre,
            'capital', r.capital,
            'employees', r.employees
          ))
          from public.snapshot_rows r
          where r.snapshot_id = s.id
        ), '[]'::jsonb)
      ) order by s.taken_on)
      from public.snapshots s
      where s.status = 'published'
    ), '[]'::jsonb)
  );
$$;

grant execute on function public.market_dataset to anon, authenticated;

-- 5. Publication v3 : une ligne sans corporation ouvre une vie sur la fiche `profile_id`
-- (refondation, homonyme rattaché), ou sur une nouvelle fiche quand elle est nulle.
-- p_rows : [{ "company_id": text|null, "profile_id": text|null, "name": text, "rank": int|null,
--             "chiffre": int, "capital": int|null, "employees": int|null }]
create or replace function public.apply_report(
  p_snapshot_id bigint,
  p_taken_on date,
  p_rows jsonb,
  p_closures bigint[]
) returns void
language plpgsql set search_path = public as $$
declare
  v_count integer;
  v_profile bigint;
  v_constraint text;
  r record;
begin
  if jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) = 0 then
    raise exception 'relevé vide';
  end if;

  -- Chaque corporation désignée doit exister et être ouverte à cette date.
  select x->>'name' as name into r
  from jsonb_array_elements(p_rows) x
  left join public.companies c on c.id = nullif(x->>'company_id', '')::bigint
  where nullif(x->>'company_id', '') is not null
    and (c.id is null or (c.closed_on is not null and c.closed_on <= p_taken_on)
         or c.id = any(p_closures))
  limit 1;
  if found then
    raise exception 'corporation inconnue ou fermée pour « % »', r.name;
  end if;

  update public.companies set closed_on = p_taken_on
  where id = any(p_closures) and closed_on is null;

  for r in
    select c.id, c.name as old_name, x->>'name' as new_name
    from jsonb_array_elements(p_rows) x
    join public.companies c on c.id = nullif(x->>'company_id', '')::bigint
    where c.name <> x->>'name' and c.closed_on is null
  loop
    update public.companies
    set name = r.new_name, aliases = array_append(aliases, r.old_name)
    where id = r.id;
    insert into public.company_events (company_id, occurred_on, kind, details, origin, created_by)
    values (
      r.id, p_taken_on, 'renamed',
      jsonb_build_object('from', r.old_name, 'to', r.new_name), 'auto', auth.uid()
    );
  end loop;

  for r in
    select x->>'name' as name, nullif(x->>'profile_id', '')::bigint as profile_id
    from jsonb_array_elements(p_rows) x
    where nullif(x->>'company_id', '') is null
  loop
    v_profile := r.profile_id;
    if v_profile is null then
      insert into public.company_profiles default values returning id into v_profile;
    elsif not exists (select 1 from public.company_profiles where id = v_profile) then
      raise exception 'fiche introuvable pour « % »', r.name;
    end if;
    begin
      insert into public.companies (name, profile_id) values (r.name, v_profile);
    exception when unique_violation then
      get stacked diagnostics v_constraint = constraint_name;
      if v_constraint = 'companies_one_open_life' then
        raise exception 'la fiche de « % » a déjà une vie ouverte', r.name using errcode = '23505';
      end if;
      raise exception 'une corporation ouverte porte déjà le nom « % »', r.name
        using errcode = '23505';
    end;
  end loop;

  insert into public.snapshot_rows (snapshot_id, company_id, rank, chiffre, capital, employees)
  select
    p_snapshot_id,
    coalesce(nullif(x->>'company_id', '')::bigint, c.id),
    nullif(x->>'rank', '')::integer,
    (x->>'chiffre')::bigint,
    nullif(x->>'capital', '')::bigint,
    nullif(x->>'employees', '')::integer
  from jsonb_array_elements(p_rows) x
  left join public.companies c
    on nullif(x->>'company_id', '') is null and c.name = x->>'name' and c.closed_on is null;

  get diagnostics v_count = row_count;
  if v_count <> jsonb_array_length(p_rows) then
    raise exception 'relevé incohérent : % lignes enregistrées sur %', v_count, jsonb_array_length(p_rows);
  end if;
end;
$$;

revoke all on function public.apply_report from public, anon, authenticated;

-- Publication d'une saisie : le remplacement supprime aussi les fiches restées sans vie.
create or replace function public.publish_snapshot(
  p_taken_on date,
  p_source public.snapshot_source,
  p_rows jsonb,
  p_closures bigint[] default '{}',
  p_replace boolean default false,
  p_status public.snapshot_status default 'published'
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_snapshot_id bigint;
begin
  if not public.is_admin() then
    raise exception 'publication réservée aux administrateurs' using errcode = '42501';
  end if;

  if p_replace then
    -- Défaire le relevé remplacé (ou l'envoi en attente) : ses lignes, les corporations qu'il a
    -- créées (et leurs fiches restées vides), ses fermetures.
    delete from public.snapshots where taken_on = p_taken_on;
    delete from public.companies c
    where not exists (select 1 from public.snapshot_rows sr where sr.company_id = c.id)
      and not exists (select 1 from public.company_events e where e.company_id = c.id);
    delete from public.company_profiles p
    where not exists (select 1 from public.companies c where c.profile_id = p.id);
    begin
      update public.companies set closed_on = null where closed_on = p_taken_on;
    exception when unique_violation then
      raise exception 'une vie rouverte croiserait une vie ouverte (même nom ou même fiche)'
        using errcode = '23505';
    end;
  elsif exists (select 1 from public.snapshots where taken_on = p_taken_on) then
    raise exception 'un relevé existe déjà pour le %', p_taken_on using errcode = '23505';
  end if;

  insert into public.snapshots (taken_on, source, status, created_by)
  values (p_taken_on, p_source, p_status, auth.uid())
  returning id into v_snapshot_id;

  perform public.apply_report(v_snapshot_id, p_taken_on, p_rows, p_closures);
  return v_snapshot_id;
end;
$$;

-- Retrait du dernier relevé : supprime aussi les fiches restées sans vie.
create or replace function public.withdraw_snapshot(p_taken_on date) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_snapshot public.snapshots%rowtype;
  v_created bigint[];
  r record;
begin
  if not public.is_admin() then
    raise exception 'retrait réservé aux administrateurs' using errcode = '42501';
  end if;

  select * into v_snapshot from public.snapshots
  where taken_on = p_taken_on and status = 'published'
  for update;
  if not found then
    raise exception 'aucun relevé publié le %', p_taken_on using errcode = 'P0002';
  end if;
  if exists (
    select 1 from public.snapshots where status = 'published' and taken_on > p_taken_on
  ) then
    raise exception 'seul le dernier relevé publié peut être retiré';
  end if;

  -- Corporations apparues avec ce relevé : aucune autre ligne, aucun évènement.
  select coalesce(array_agg(sr.company_id), '{}') into v_created
  from public.snapshot_rows sr
  where sr.snapshot_id = v_snapshot.id
    and not exists (
      select 1 from public.snapshot_rows o
      where o.company_id = sr.company_id and o.snapshot_id <> v_snapshot.id
    )
    and not exists (select 1 from public.company_events e where e.company_id = sr.company_id);

  -- Le relevé et ses lignes (on delete cascade), puis les corporations qu'il a créées et les
  -- fiches qu'elles laissent vides.
  delete from public.snapshots where id = v_snapshot.id;
  delete from public.companies where id = any(v_created);
  delete from public.company_profiles p
  where not exists (select 1 from public.companies c where c.profile_id = p.id);

  -- Renommages constatés par ce relevé : la corporation reprend son nom, retiré de ses alias.
  for r in
    select e.id, e.company_id, e.details->>'from' as old_name
    from public.company_events e
    where e.occurred_on = p_taken_on
      and e.kind = 'renamed'
      and e.origin = 'auto'
      and e.details->>'from' is not null
  loop
    begin
      update public.companies
         set name = r.old_name,
             aliases = case when aliases[cardinality(aliases)] = r.old_name
                            then aliases[1:cardinality(aliases) - 1]
                            else aliases end
       where id = r.company_id;
    exception when unique_violation then
      raise exception 'deux corporations ouvertes porteraient le nom « % »', r.old_name
        using errcode = '23505';
    end;
    delete from public.company_events where id = r.id;
  end loop;

  -- Fermetures constatées par ce relevé.
  begin
    update public.companies set closed_on = null where closed_on = p_taken_on;
  exception when unique_violation then
    raise exception 'une vie rouverte croiserait une vie ouverte (même nom ou même fiche)'
      using errcode = '23505';
  end;
end;
$$;

revoke all on function public.withdraw_snapshot from public, anon;
grant execute on function public.withdraw_snapshot to authenticated;

-- =============================================================================
-- 20261119000000_adhesions_consortiums.sql
-- =============================================================================

-- KNX — adhésions datées aux consortiums.
-- À exécuter après 20261118000000_fiches_vies.sql.
--
-- Une corporation peut quitter son consortium et en rejoindre un autre : l'appartenance devient
-- une suite de périodes datées, portées par la fiche. Tout chiffre lu par consortium dans le temps
-- prend l'appartenance du jour du relevé, jamais l'appartenance actuelle. Une fiche n'appartient
-- qu'à un consortium à la fois : deux périodes peuvent se toucher (départ et adhésion le même
-- jour), jamais se chevaucher.

-- Contrainte d'exclusion sur (fiche, période) : l'égalité d'un bigint dans un index GiST.
create extension if not exists btree_gist with schema extensions;

-- 1. Les périodes. `joined_on` vide : membre depuis avant le premier relevé ; `left_on` vide :
-- toujours membre. Le jour du départ n'est plus couvert.
create table public.consortium_memberships (
  id bigint generated always as identity primary key,
  profile_id bigint not null references public.company_profiles (id) on delete cascade,
  consortium_id bigint not null references public.consortiums (id) on delete cascade,
  joined_on date,
  left_on date,
  created_at timestamptz not null default now(),
  constraint consortium_memberships_dates
    check (joined_on is null or left_on is null or joined_on < left_on),
  constraint consortium_memberships_no_overlap
    exclude using gist (profile_id with =, daterange(joined_on, left_on, '[)') with &&)
);

create index consortium_memberships_consortium_idx
  on public.consortium_memberships (consortium_id);

comment on table public.consortium_memberships is
  'Périodes d''appartenance d''une fiche à un consortium ; une seule à la fois.';
comment on column public.consortium_memberships.joined_on is
  'Premier jour dans le consortium ; vide : membre depuis avant le premier relevé.';
comment on column public.consortium_memberships.left_on is
  'Premier jour hors du consortium ; vide : toujours membre.';

alter table public.consortium_memberships enable row level security;
create policy "memberships are public" on public.consortium_memberships
  for select to anon, authenticated using (true);
create policy "admins manage memberships" on public.consortium_memberships
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- 2. Chaque consortium actuel devient une période ouverte des deux côtés : l'opérateur date
-- ensuite les mouvements qu'il connaît.
insert into public.consortium_memberships (profile_id, consortium_id)
select id, consortium_id from public.company_profiles where consortium_id is not null;

-- 3. Jeu de données complet v7 : v6 plus les adhésions. Pour un site pas encore redéployé, le
-- consortium en cours reste aussi sur chaque fiche et chaque vie.
create or replace function public.market_dataset() returns jsonb
language sql stable security invoker set search_path = public as $$
  with current_membership as (
    select distinct on (m.profile_id) m.profile_id, m.consortium_id
    from public.consortium_memberships m
    where m.left_on is null
    order by m.profile_id, m.joined_on desc nulls last
  )
  select jsonb_build_object(
    'generatedAt', now(),
    'profiles', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', p.id::text,
        'consortiumId', cm.consortium_id::text,
        'sector', p.sector,
        'district', p.district,
        'logoUrl', p.logo_url,
        'hidden', p.hidden
      ) order by p.id)
      from public.company_profiles p
      left join current_membership cm on cm.profile_id = p.id
    ), '[]'::jsonb),
    'memberships', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', m.id::text,
        'profileId', m.profile_id::text,
        'consortiumId', m.consortium_id::text,
        'joinedOn', m.joined_on,
        'leftOn', m.left_on
      ) order by m.profile_id, m.joined_on nulls first, m.id)
      from public.consortium_memberships m
    ), '[]'::jsonb),
    'companies', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', c.id::text,
        'profileId', c.profile_id::text,
        'name', c.name,
        'formerNames', c.aliases,
        'creationOverride', c.creation_override,
        'closedOn', c.closed_on,
        'consortiumId', cm.consortium_id::text,
        'sector', p.sector,
        'district', p.district,
        'logoUrl', p.logo_url,
        'hidden', p.hidden
      ) order by c.name, c.id)
      from public.companies c
      join public.company_profiles p on p.id = c.profile_id
      left join current_membership cm on cm.profile_id = p.id
    ), '[]'::jsonb),
    'consortiums', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', k.id::text,
        'name', k.name,
        'color', k.color
      ) order by k.name)
      from public.consortiums k
    ), '[]'::jsonb),
    'events', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', e.id::text,
        'companyId', e.company_id::text,
        'date', e.occurred_on,
        'kind', e.kind,
        'details', e.details,
        'note', e.note,
        'origin', e.origin
      ) order by e.occurred_on, e.id)
      from public.company_events e
    ), '[]'::jsonb),
    'marketEvents', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', m.id::text,
        'date', m.occurred_on,
        'label', m.label,
        'title', m.title,
        'description', m.description,
        'span', m.span_days
      ) order by m.occurred_on, m.id)
      from public.market_events m
    ), '[]'::jsonb),
    'ratings', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', r.id::text,
        'companyId', r.company_id::text,
        'date', r.rated_on,
        'method', r.method,
        'category', r.category,
        'confidence', r.confidence,
        'outlook', r.outlook,
        'score', r.score,
        'axes', r.axes,
        'criteria', r.criteria,
        'inputs', r.inputs,
        'district', r.district,
        'rationale', r.rationale
      ) order by r.rated_on, r.id)
      from public.company_ratings r
    ), '[]'::jsonb),
    'snapshots', coalesce((
      select jsonb_agg(jsonb_build_object(
        'date', s.taken_on,
        'source', s.source,
        'rows', coalesce((
          select jsonb_agg(jsonb_build_object(
            'companyId', r.company_id::text,
            'rank', r.rank,
            'chiffre', r.chiffre,
            'capital', r.capital,
            'employees', r.employees
          ))
          from public.snapshot_rows r
          where r.snapshot_id = s.id
        ), '[]'::jsonb)
      ) order by s.taken_on)
      from public.snapshots s
      where s.status = 'published'
    ), '[]'::jsonb)
  );
$$;

grant execute on function public.market_dataset to anon, authenticated;

-- 4. Le consortium quitte la fiche : les périodes le remplacent.
alter table public.company_profiles drop column consortium_id;

-- 5. Remplacement de toutes les périodes d'une fiche, d'un seul tenant : la contrainte
-- d'exclusion refuse un chevauchement (23P01), et rien n'est modifié dans ce cas.
-- p_periods : [{ "consortium_id": int, "joined_on": "YYYY-MM-DD"|null, "left_on": "YYYY-MM-DD"|null }]
create or replace function public.set_memberships(p_profile_id bigint, p_periods jsonb)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then
    raise exception 'modification réservée aux opérateurs' using errcode = '42501';
  end if;
  if not exists (select 1 from public.company_profiles where id = p_profile_id) then
    raise exception 'fiche introuvable' using errcode = 'P0002';
  end if;
  if jsonb_typeof(p_periods) <> 'array' then
    raise exception 'périodes attendues sous forme de liste';
  end if;

  delete from public.consortium_memberships where profile_id = p_profile_id;
  insert into public.consortium_memberships (profile_id, consortium_id, joined_on, left_on)
  select
    p_profile_id,
    (x->>'consortium_id')::bigint,
    nullif(x->>'joined_on', '')::date,
    nullif(x->>'left_on', '')::date
  from jsonb_array_elements(p_periods) x;
end;
$$;

revoke all on function public.set_memberships from public, anon;
grant execute on function public.set_memberships to authenticated;

-- =============================================================================
-- 20261120000000_cours_theorique.sql
-- =============================================================================

-- KNX — cours théorique : réglages de la valeur KNX, opérations sur titres et bilans.
-- À exécuter après 20261119000000_adhesions_consortiums.sql.
--
-- La valeur KNX d'une corporation est calculée par le site à partir des relevés, des notations
-- et des réglages en vigueur. Ces tables ne gardent que ce que l'opérateur décide ou recueille :
--   - les versions publiées des réglages (la dernière est en vigueur, les autres font
--     l'historique public de la méthode) ;
--   - les opérations sur titres d'une vie de corporation : introduction, division,
--     regroupement, suspension, reprise, sortie de cote ;
--   - les bilans : local (terrain, bâtiment, aménagement) et stock, déclarés ou audités.
-- Le site lit ces tables à côté de market_dataset() : avant cette migration, il tourne avec les
-- réglages par défaut, sans corporation introduite ni bilan.
-- Le seed (supabase/seed.sql) vide les corporations : opérations et bilans partent avec elles.

-- 1. Versions des réglages. Une version publiée ne se modifie pas : on en publie une autre.
create table public.valuation_settings (
  id bigint generated always as identity primary key,
  published_on date not null default current_date,
  method text not null default 'v1',
  params jsonb not null check (jsonb_typeof(params) = 'object'),
  note text,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid() references auth.users (id) on delete set null
);

create index valuation_settings_date_idx on public.valuation_settings (published_on, id);

alter table public.valuation_settings enable row level security;
create policy "valuation settings are public" on public.valuation_settings
  for select to anon, authenticated using (true);
create policy "admins publish valuation settings" on public.valuation_settings
  for insert to authenticated with check (public.is_admin());
create policy "admins withdraw valuation settings" on public.valuation_settings
  for delete to authenticated using (public.is_admin());

-- 2. Opérations sur titres, par vie : une corporation refondée doit être réintroduite.
-- Le site vérifie l'enchaînement (pas de division avant l'introduction, regroupement qui
-- tombe juste…) avant d'écrire ; la base garde les formes.
create table public.security_operations (
  id bigint generated always as identity primary key,
  company_id bigint not null references public.companies (id) on delete cascade,
  occurred_on date not null,
  kind text not null check (
    kind in ('introduction', 'split', 'reverse_split', 'suspension', 'resumption', 'withdrawal')
  ),
  -- Introduction : nombre de titres émis.
  shares bigint check (shares is null or shares between 1 and 1000000000000),
  -- Division : chaque titre en devient `ratio` ; regroupement : `ratio` titres n'en font qu'un.
  ratio integer check (ratio is null or ratio between 2 and 1000),
  note text,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid() references auth.users (id) on delete set null,
  check ((kind = 'introduction') = (shares is not null)),
  check ((kind in ('split', 'reverse_split')) = (ratio is not null))
);

create index security_operations_company_idx
  on public.security_operations (company_id, occurred_on, id);

alter table public.security_operations enable row level security;
create policy "security operations are public" on public.security_operations
  for select to anon, authenticated using (true);
create policy "admins manage security operations" on public.security_operations
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- 3. Bilans : ce que la corporation possède hors de sa caisse, par vie. Le local en trois
-- couches, comme il se revend (le terrain seul, le bâtiment avec son terrain, la boutique
-- aménagée), et le stock au prix d'achat. Le jeu n'en publie rien : un montant est déclaré par
-- la direction ou audité par l'Agence. Un poste laissé vide garde le dernier montant connu.
create table public.company_balance_sheets (
  id bigint generated always as identity primary key,
  company_id bigint not null references public.companies (id) on delete cascade,
  stated_on date not null,
  land bigint check (land is null or land between 0 and 1000000000000),
  building bigint check (building is null or building between 0 and 1000000000000),
  fittings bigint check (fittings is null or fittings between 0 and 1000000000000),
  stock bigint check (stock is null or stock between 0 and 1000000000000),
  source text not null check (source in ('declared', 'audited')),
  note text,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid() references auth.users (id) on delete set null,
  check (coalesce(land, building, fittings, stock) is not null)
);

create index company_balance_sheets_company_idx
  on public.company_balance_sheets (company_id, stated_on, id);

alter table public.company_balance_sheets enable row level security;
create policy "balance sheets are public" on public.company_balance_sheets
  for select to anon, authenticated using (true);
create policy "admins manage balance sheets" on public.company_balance_sheets
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- =============================================================================
-- 20261121000000_comptes_investisseurs.sql
-- =============================================================================

-- KNX — comptes investisseurs (marché B, phase 1) : comptes des joueurs et mouvements d'argent.
-- À exécuter après 20261120000000_cours_theorique.sql.
--
-- Un joueur investit de vrais crédits de Dreadcast : il les verse en jeu à l'opérateur, qui les
-- inscrit sur son compte KNX ; pour un retrait, le joueur le demande sur le site, l'opérateur le
-- paie en jeu puis le valide. Le compte d'un joueur est un utilisateur Supabase Auth à identifiant
-- de cinq chiffres, créé par l'opérateur via la fonction serveur /api/v1/comptes (clé de service),
-- avec un mot de passe temporaire que le joueur change à sa première connexion.
--
-- Toute écriture passe par les fonctions ci-dessous : aucun joueur n'écrit directement dans ces
-- tables, et un joueur ne lit que son propre compte.

-- 1. Comptes.
create table public.investor_accounts (
  user_id uuid primary key references auth.users (id) on delete cascade,
  login text not null unique check (login ~ '^[0-9]{5}$'),
  display_name text not null check (length(btrim(display_name)) between 1 and 60),
  must_change_password boolean not null default true,
  note text,
  closed_at timestamptz,
  created_at timestamptz not null default now(),
  created_by uuid references auth.users (id) on delete set null
);

alter table public.investor_accounts enable row level security;
create policy "an investor reads their own account" on public.investor_accounts
  for select to authenticated using (user_id = auth.uid() or public.is_admin());
create policy "admins edit investor accounts" on public.investor_accounts
  for update to authenticated using (public.is_admin()) with check (public.is_admin());

-- 2. Mouvements d'argent. Un dépôt est inscrit réglé ; un retrait est demandé, puis réglé (payé
-- en jeu) ou annulé.
create table public.cash_movements (
  id bigint generated always as identity primary key,
  account_id uuid not null references public.investor_accounts (user_id) on delete restrict,
  kind text not null check (kind in ('deposit', 'withdrawal')),
  amount bigint not null check (amount between 1 and 1000000000000),
  status text not null check (status in ('requested', 'done', 'cancelled')),
  note text,
  requested_at timestamptz not null default now(),
  settled_at timestamptz,
  settled_by uuid references auth.users (id) on delete set null,
  check (kind = 'withdrawal' or status = 'done')
);

create index cash_movements_account_idx on public.cash_movements (account_id, requested_at);

alter table public.cash_movements enable row level security;
create policy "an investor reads their own movements" on public.cash_movements
  for select to authenticated using (account_id = auth.uid() or public.is_admin());

-- 3. Solde d'un compte : réglé (dépôts moins retraits payés) et disponible (moins les retraits
-- en attente). La phase des ordres y ajoutera les achats, les ventes et les montants réservés.
create function public.account_cash(p_account uuid)
returns table (balance bigint, pending bigint, available bigint)
language sql stable security definer set search_path = public as $$
  with m as (
    select
      coalesce(sum(case when kind = 'deposit' and status = 'done' then amount end), 0)
        - coalesce(sum(case when kind = 'withdrawal' and status = 'done' then amount end), 0)
        as balance,
      coalesce(sum(case when kind = 'withdrawal' and status = 'requested' then amount end), 0)
        as pending
    from public.cash_movements
    where account_id = p_account
  )
  select balance::bigint, pending::bigint, (balance - pending)::bigint from m;
$$;

-- 4. Dépôt inscrit par l'opérateur, une fois les crédits reçus en jeu.
create function public.record_deposit(p_account uuid, p_amount bigint, p_note text default null)
returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_id bigint;
begin
  if not public.is_admin() then
    raise exception 'réservé aux opérateurs' using errcode = '42501';
  end if;
  perform 1 from public.investor_accounts where user_id = p_account and closed_at is null;
  if not found then
    raise exception 'compte introuvable ou fermé';
  end if;
  insert into public.cash_movements (account_id, kind, amount, status, note, settled_at, settled_by)
  values (p_account, 'deposit', p_amount, 'done', nullif(btrim(p_note), ''), now(), auth.uid())
  returning id into v_id;
  return v_id;
end;
$$;

-- 5. Demande de retrait par le joueur, dans la limite de son disponible. Le compte est verrouillé
-- le temps du calcul : deux demandes simultanées ne dépassent pas le solde.
create function public.request_withdrawal(p_amount bigint, p_note text default null)
returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_account public.investor_accounts;
  v_available bigint;
  v_id bigint;
begin
  select * into v_account from public.investor_accounts
  where user_id = auth.uid() and closed_at is null
  for update;
  if not found then
    raise exception 'compte investisseur introuvable ou fermé';
  end if;
  if v_account.must_change_password then
    raise exception 'changez d''abord votre mot de passe temporaire';
  end if;
  if p_amount is null or p_amount < 1 then
    raise exception 'montant invalide';
  end if;
  select available into v_available from public.account_cash(v_account.user_id);
  if p_amount > v_available then
    raise exception 'solde disponible insuffisant';
  end if;
  insert into public.cash_movements (account_id, kind, amount, status, note)
  values (v_account.user_id, 'withdrawal', p_amount, 'requested', nullif(btrim(p_note), ''))
  returning id into v_id;
  return v_id;
end;
$$;

-- 6. Retrait payé en jeu : l'opérateur le règle.
create function public.settle_withdrawal(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then
    raise exception 'réservé aux opérateurs' using errcode = '42501';
  end if;
  update public.cash_movements
  set status = 'done', settled_at = now(), settled_by = auth.uid()
  where id = p_id and kind = 'withdrawal' and status = 'requested';
  if not found then
    raise exception 'demande de retrait introuvable ou déjà traitée';
  end if;
end;
$$;

-- 7. Retrait annulé : par le joueur qui l'a demandé, ou refusé par l'opérateur.
create function public.cancel_withdrawal(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  update public.cash_movements
  set status = 'cancelled', settled_at = now(), settled_by = auth.uid()
  where id = p_id and kind = 'withdrawal' and status = 'requested'
    and (account_id = auth.uid() or public.is_admin());
  if not found then
    raise exception 'demande de retrait introuvable ou déjà traitée';
  end if;
end;
$$;

-- 8. Le joueur a remplacé son mot de passe temporaire.
create function public.mark_password_changed() returns void
language sql volatile security definer set search_path = public as $$
  update public.investor_accounts set must_change_password = false where user_id = auth.uid();
$$;

revoke all on function public.account_cash from public, anon, authenticated;
revoke all on function public.record_deposit from public, anon;
revoke all on function public.request_withdrawal from public, anon;
revoke all on function public.settle_withdrawal from public, anon;
revoke all on function public.cancel_withdrawal from public, anon;
revoke all on function public.mark_password_changed from public, anon;
grant execute on function public.record_deposit to authenticated;
grant execute on function public.request_withdrawal to authenticated;
grant execute on function public.settle_withdrawal to authenticated;
grant execute on function public.cancel_withdrawal to authenticated;
grant execute on function public.mark_password_changed to authenticated;

-- =============================================================================
-- 20261122000000_seances_marche.sql
-- =============================================================================

-- KNX — marché B, phase 2 : séances, ordres, exécutions, initiés.
-- À exécuter après 20261121000000_comptes_investisseurs.sql.
--
-- Une séance dure une heptade. Les joueurs y passent des ordres à cours limité ; à la clôture,
-- l'opérateur fait fixer par KNX un prix par corporation cotée (le site le calcule à partir de la
-- valeur KNX et des ordres, et le transmet), et la Banque impériale, teneur de marché, sert chaque
-- ordre compatible dans la limite des plafonds de détention. Tout s'exécute dans une seule
-- transaction : un ordre est servi en entier, en partie, ou pas du tout, jamais deux fois.
--
-- Aucun joueur n'écrit dans ces tables : ordres et annulations passent par des fonctions qui
-- vérifient le compte, la cotation, les initiés, les crédits et les titres disponibles.

-- 1. Initiés : un compte déclaré lié à une corporation (DG, employé) ne trade pas ses titres.
-- Fiches (company_profiles) plutôt que vies : le lien survit à une refondation.
alter table public.investor_accounts
  add column insider_of bigint[] not null default '{}';

-- 2. Séances. Une seule ouverte à la fois.
create table public.market_sessions (
  id bigint generated always as identity primary key,
  opened_on date not null,
  closed_on date,
  report_date date,
  status text not null default 'open' check (status in ('open', 'closed')),
  -- Prix fixés à la clôture : [{ company_id, shares, reference, premium, price, buy, sell,
  -- demand, supply }].
  prices jsonb not null default '[]'::jsonb check (jsonb_typeof(prices) = 'array'),
  -- Leviers en vigueur à la clôture (commission, plafonds…), figés pour l'historique.
  params jsonb,
  opened_at timestamptz not null default now(),
  closed_at timestamptz,
  closed_by uuid references auth.users (id) on delete set null,
  check ((status = 'closed') = (closed_on is not null))
);

create unique index market_sessions_one_open on public.market_sessions ((true))
  where status = 'open';

alter table public.market_sessions enable row level security;
create policy "market sessions are public" on public.market_sessions
  for select to anon, authenticated using (true);

-- 3. Ordres.
create table public.market_orders (
  id bigint generated always as identity primary key,
  session_id bigint not null references public.market_sessions (id) on delete restrict,
  account_id uuid not null references public.investor_accounts (user_id) on delete restrict,
  company_id bigint not null references public.companies (id) on delete restrict,
  side text not null check (side in ('buy', 'sell')),
  quantity integer not null check (quantity between 1 and 1000000000),
  limit_price numeric(14, 2) not null check (limit_price > 0),
  -- Crédits retenus par un ordre d'achat tant que la séance n'est pas close.
  reserved bigint not null default 0 check (reserved >= 0),
  status text not null default 'open'
    check (status in ('open', 'filled', 'partial', 'cancelled', 'expired', 'rejected')),
  filled_quantity integer not null default 0,
  fill_price numeric(14, 2),
  reason text,
  created_at timestamptz not null default now(),
  closed_at timestamptz,
  check (filled_quantity between 0 and quantity)
);

create index market_orders_session_idx on public.market_orders (session_id, status, created_at, id);
create index market_orders_account_idx on public.market_orders (account_id, created_at);

alter table public.market_orders enable row level security;
create policy "an investor reads their own orders" on public.market_orders
  for select to authenticated using (account_id = auth.uid() or public.is_admin());

-- 4. Exécutions : la contrepartie est toujours la Banque impériale.
create table public.market_trades (
  id bigint generated always as identity primary key,
  session_id bigint not null references public.market_sessions (id) on delete restrict,
  order_id bigint not null references public.market_orders (id) on delete restrict,
  account_id uuid not null references public.investor_accounts (user_id) on delete restrict,
  company_id bigint not null references public.companies (id) on delete restrict,
  side text not null check (side in ('buy', 'sell')),
  quantity integer not null check (quantity > 0),
  price numeric(14, 2) not null check (price > 0),
  amount bigint not null check (amount >= 0),
  commission bigint not null check (commission >= 0),
  created_at timestamptz not null default now()
);

create index market_trades_account_idx on public.market_trades (account_id, company_id);
create index market_trades_company_idx on public.market_trades (company_id);

alter table public.market_trades enable row level security;
create policy "an investor reads their own trades" on public.market_trades
  for select to authenticated using (account_id = auth.uid() or public.is_admin());

-- 5. Solde d'un compte, ordres compris : dépôts et retraits réglés, achats et ventes exécutés,
-- retraits en attente et crédits retenus par les ordres d'achat ouverts.
drop function public.account_cash(uuid);
create function public.account_cash(p_account uuid)
returns table (balance bigint, pending bigint, reserved bigint, available bigint)
language sql stable security definer set search_path = public as $$
  with m as (
    select
      coalesce(sum(case when kind = 'deposit' and status = 'done' then amount end), 0)
        - coalesce(sum(case when kind = 'withdrawal' and status = 'done' then amount end), 0)
        as balance,
      coalesce(sum(case when kind = 'withdrawal' and status = 'requested' then amount end), 0)
        as pending
    from public.cash_movements
    where account_id = p_account
  ), t as (
    select coalesce(sum(
      case side when 'buy' then -(amount + commission) else amount - commission end
    ), 0) as flow
    from public.market_trades
    where account_id = p_account
  ), o as (
    select coalesce(sum(reserved), 0) as reserved
    from public.market_orders
    where account_id = p_account and status = 'open' and side = 'buy'
  )
  select
    (m.balance + t.flow)::bigint,
    m.pending::bigint,
    o.reserved::bigint,
    (m.balance + t.flow - m.pending - o.reserved)::bigint
  from m, t, o;
$$;

-- 6. Titres d'un compte : détenus (exécutions) et retenus par ses ordres de vente ouverts.
create function public.account_shares(p_account uuid, p_company bigint)
returns table (held bigint, reserved bigint)
language sql stable security definer set search_path = public as $$
  select
    coalesce((
      select sum(case side when 'buy' then quantity else -quantity end)
      from public.market_trades
      where account_id = p_account and company_id = p_company
    ), 0)::bigint,
    coalesce((
      select sum(quantity)
      from public.market_orders
      where account_id = p_account and company_id = p_company
        and status = 'open' and side = 'sell'
    ), 0)::bigint;
$$;

-- 7. Où en sont les titres d'une vie : la même relecture que le site (securities.ts).
create function public.listing_state(p_company bigint) returns text
language plpgsql stable security definer set search_path = public as $$
declare
  v_state text := null;
  r record;
begin
  if exists (select 1 from public.companies where id = p_company and closed_on is not null) then
    return 'closed';
  end if;
  for r in
    select kind from public.security_operations
    where company_id = p_company
    order by occurred_on, id
  loop
    if r.kind = 'introduction' and (v_state is null or v_state = 'withdrawn') then
      v_state := 'listed';
    elsif r.kind = 'suspension' and v_state = 'listed' then
      v_state := 'suspended';
    elsif r.kind = 'resumption' and v_state = 'suspended' then
      v_state := 'listed';
    elsif r.kind = 'withdrawal' and v_state in ('listed', 'suspended') then
      v_state := 'withdrawn';
    end if;
  end loop;
  return v_state;
end;
$$;

-- 8. Un levier des réglages en vigueur (dernière version publiée), ou sa valeur par défaut.
create function public.market_param(p_key text, p_default numeric) returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce((
    select (params ->> p_key)::numeric
    from public.valuation_settings
    order by published_on desc, id desc
    limit 1
  ), p_default);
$$;

-- 9. Ordre d'un joueur dans la séance ouverte.
create function public.place_order(
  p_company bigint, p_side text, p_quantity integer, p_limit numeric
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_account public.investor_accounts;
  v_session bigint;
  v_profile bigint;
  v_amount bigint;
  v_reserved bigint := 0;
  v_available bigint;
  v_held bigint;
  v_held_reserved bigint;
  v_id bigint;
begin
  select * into v_account from public.investor_accounts
  where user_id = auth.uid() and closed_at is null
  for update;
  if not found then
    raise exception 'compte investisseur introuvable ou fermé';
  end if;
  if v_account.must_change_password then
    raise exception 'changez d''abord votre mot de passe temporaire';
  end if;
  if p_side not in ('buy', 'sell') then
    raise exception 'sens d''ordre inconnu';
  end if;
  if p_quantity is null or p_quantity < 1 then
    raise exception 'nombre de titres invalide';
  end if;
  if p_limit is null or p_limit <= 0 or p_limit <> round(p_limit, 2) then
    raise exception 'prix limite positif, au centième près';
  end if;
  select id into v_session from public.market_sessions where status = 'open';
  if v_session is null then
    raise exception 'aucune séance ouverte';
  end if;
  if coalesce(public.listing_state(p_company), '') <> 'listed' then
    raise exception 'ce titre n''est pas coté, ou sa cotation est suspendue';
  end if;
  select profile_id into v_profile from public.companies where id = p_company;
  if v_profile = any (v_account.insider_of) then
    raise exception 'ordre refusé : vous êtes déclaré initié de cette corporation';
  end if;

  if p_side = 'buy' then
    v_amount := round(p_quantity * p_limit)::bigint;
    v_reserved := v_amount + ceil(v_amount * public.market_param('commission', 0.01))::bigint;
    select available into v_available from public.account_cash(v_account.user_id);
    if v_reserved > v_available then
      raise exception 'crédits disponibles insuffisants pour cet ordre';
    end if;
  else
    select held, reserved into v_held, v_held_reserved
    from public.account_shares(v_account.user_id, p_company);
    if p_quantity > v_held - v_held_reserved then
      raise exception 'vous ne détenez pas assez de titres libres';
    end if;
  end if;

  insert into public.market_orders (session_id, account_id, company_id, side, quantity, limit_price, reserved)
  values (v_session, v_account.user_id, p_company, p_side, p_quantity, p_limit, v_reserved)
  returning id into v_id;
  return v_id;
end;
$$;

-- 10. Annulation par le joueur, tant que la séance n'est pas close.
create function public.cancel_order(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  update public.market_orders o
  set status = 'cancelled', closed_at = now(), reason = 'annulé par l''investisseur'
  where o.id = p_id and o.account_id = auth.uid() and o.status = 'open'
    and exists (select 1 from public.market_sessions s where s.id = o.session_id and s.status = 'open');
  if not found then
    raise exception 'ordre introuvable ou déjà traité';
  end if;
end;
$$;

-- 11. Première séance (ensuite, chaque clôture ouvre la suivante).
create function public.open_session(p_date date) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_id bigint;
begin
  if not public.is_admin() then
    raise exception 'réservé aux opérateurs' using errcode = '42501';
  end if;
  if exists (select 1 from public.market_sessions where status = 'open') then
    raise exception 'une séance est déjà ouverte';
  end if;
  insert into public.market_sessions (opened_on) values (p_date) returning id into v_id;
  return v_id;
end;
$$;

-- 12. Clôture : sert les ordres de la séance aux prix fixés, puis ouvre la séance suivante.
-- p_prices : [{ company_id, shares, reference, premium, price, buy, sell, demand, supply }]
-- p_params : { commission, hold_cap, player_cap, … } en vigueur.
create function public.close_session(
  p_session bigint, p_report date, p_prices jsonb, p_params jsonb
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_session public.market_sessions;
  v_commission numeric := coalesce((p_params ->> 'commission')::numeric, 0.01);
  v_hold_cap numeric := coalesce((p_params ->> 'hold_cap')::numeric, 0.2);
  v_player_cap numeric := coalesce((p_params ->> 'player_cap')::numeric, 0.05);
  r public.market_orders;
  v_price jsonb;
  v_shares bigint;
  v_buy numeric;
  v_sell numeric;
  v_total bigint;
  v_held bigint;
  v_quantity bigint;
  v_amount bigint;
  v_fee bigint;
  v_free bigint;
  v_next bigint;
begin
  if not public.is_admin() then
    raise exception 'réservé aux opérateurs' using errcode = '42501';
  end if;
  select * into v_session from public.market_sessions where id = p_session for update;
  if not found or v_session.status <> 'open' then
    raise exception 'séance introuvable ou déjà close';
  end if;
  if p_report < v_session.opened_on then
    raise exception 'relevé de clôture antérieur à l''ouverture de la séance';
  end if;
  if jsonb_typeof(p_prices) <> 'array' then
    raise exception 'prix de clôture mal formés';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_prices) e
    where coalesce((e ->> 'shares')::numeric, 0) < 1
       or coalesce((e ->> 'buy')::numeric, 0) <= 0
       or coalesce((e ->> 'sell')::numeric, 0) <= 0
  ) then
    raise exception 'prix de clôture invalides (titres, achat, vente)';
  end if;

  for r in
    select * from public.market_orders
    where session_id = p_session and status = 'open'
    order by created_at, id
    for update
  loop
    select e into v_price from jsonb_array_elements(p_prices) e
    where (e ->> 'company_id')::bigint = r.company_id
    limit 1;
    if v_price is null or coalesce(public.listing_state(r.company_id), '') <> 'listed' then
      update public.market_orders
      set status = 'expired', closed_at = now(), reason = 'titre non coté ou cotation suspendue'
      where id = r.id;
      continue;
    end if;
    v_shares := (v_price ->> 'shares')::bigint;
    v_buy := round((v_price ->> 'buy')::numeric, 2);
    v_sell := round((v_price ->> 'sell')::numeric, 2);

    if r.side = 'buy' then
      if r.limit_price < v_buy then
        update public.market_orders
        set status = 'expired', closed_at = now(),
            reason = format('limite sous le prix d''achat de la séance (%s ¢)', v_buy)
        where id = r.id;
        continue;
      end if;
      select coalesce(sum(case side when 'buy' then quantity else -quantity end), 0)
      into v_total from public.market_trades where company_id = r.company_id;
      select coalesce(sum(case side when 'buy' then quantity else -quantity end), 0)
      into v_held from public.market_trades
      where company_id = r.company_id and account_id = r.account_id;
      v_quantity := least(
        r.quantity::bigint,
        floor(v_hold_cap * v_shares)::bigint - v_total,
        floor(v_player_cap * v_shares)::bigint - v_held
      );
      if v_quantity <= 0 then
        update public.market_orders
        set status = 'rejected', closed_at = now(), reason = 'plafond de détention atteint'
        where id = r.id;
        continue;
      end if;
      v_amount := round(v_quantity * v_buy)::bigint;
      v_fee := ceil(v_amount * v_commission)::bigint;
      -- This order's own reservation is still counted as held: free it for itself.
      select available + r.reserved into v_free from public.account_cash(r.account_id);
      if v_amount + v_fee > v_free then
        update public.market_orders
        set status = 'rejected', closed_at = now(), reason = 'crédits insuffisants à la clôture'
        where id = r.id;
        continue;
      end if;
      insert into public.market_trades
        (session_id, order_id, account_id, company_id, side, quantity, price, amount, commission)
      values (p_session, r.id, r.account_id, r.company_id, 'buy', v_quantity, v_buy, v_amount, v_fee);
      update public.market_orders
      set status = case when v_quantity = r.quantity then 'filled' else 'partial' end,
          filled_quantity = v_quantity, fill_price = v_buy, closed_at = now(),
          reason = case when v_quantity = r.quantity then null else 'plafond de détention atteint' end
      where id = r.id;
    else
      if r.limit_price > v_sell then
        update public.market_orders
        set status = 'expired', closed_at = now(),
            reason = format('limite au-dessus du prix de vente de la séance (%s ¢)', v_sell)
        where id = r.id;
        continue;
      end if;
      select coalesce(sum(case side when 'buy' then quantity else -quantity end), 0)
      into v_held from public.market_trades
      where company_id = r.company_id and account_id = r.account_id;
      if v_held < r.quantity then
        update public.market_orders
        set status = 'rejected', closed_at = now(), reason = 'titres insuffisants à la clôture'
        where id = r.id;
        continue;
      end if;
      v_amount := round(r.quantity * v_sell)::bigint;
      v_fee := ceil(v_amount * v_commission)::bigint;
      insert into public.market_trades
        (session_id, order_id, account_id, company_id, side, quantity, price, amount, commission)
      values (p_session, r.id, r.account_id, r.company_id, 'sell', r.quantity, v_sell, v_amount, v_fee);
      update public.market_orders
      set status = 'filled', filled_quantity = r.quantity, fill_price = v_sell, closed_at = now()
      where id = r.id;
    end if;
  end loop;

  update public.market_sessions
  set status = 'closed', closed_on = p_report, report_date = p_report, prices = p_prices,
      params = p_params, closed_at = now(), closed_by = auth.uid()
  where id = p_session;
  insert into public.market_sessions (opened_on) values (p_report) returning id into v_next;
  return v_next;
end;
$$;

revoke all on function public.account_cash from public, anon, authenticated;
revoke all on function public.account_shares from public, anon, authenticated;
revoke all on function public.listing_state from public, anon, authenticated;
revoke all on function public.market_param from public, anon, authenticated;
revoke all on function public.place_order from public, anon;
revoke all on function public.cancel_order from public, anon;
revoke all on function public.open_session from public, anon;
revoke all on function public.close_session from public, anon;
grant execute on function public.place_order to authenticated;
grant execute on function public.cancel_order to authenticated;
grant execute on function public.open_session to authenticated;
grant execute on function public.close_session to authenticated;

-- =============================================================================
-- 20261123000000_report_ordres_classement.sql
-- =============================================================================

-- KNX — marché B, phase 3 : report des ordres et classement des investisseurs.
-- À exécuter après 20261122000000_seances_marche.sql.
--
-- 1. Un ordre peut vivre jusqu'à quatre séances. Non servi faute d'atteindre sa limite, il passe
--    à la séance suivante tant qu'il lui en reste, contre des frais de maintien prélevés sur les
--    crédits disponibles ; sans eux, il expire. Un ordre refusé (plafond, crédits, titres) ou dont
--    le titre n'est plus coté expire toujours.
-- 2. Un investisseur peut choisir d'apparaître au classement public : son personnage, ses
--    crédits investis, son solde et ses titres deviennent lisibles par tous ; la page n'en
--    affiche que la performance.

-- 1. Durée de vie et frais des ordres.
alter table public.market_orders
  add column sessions_left integer not null default 1 check (sessions_left between 1 and 4),
  add column fees_paid bigint not null default 0 check (fees_paid >= 0);

alter table public.investor_accounts
  add column public_ranking boolean not null default false;

-- 2. Solde : les frais de maintien sont dépensés.
drop function public.account_cash(uuid);
create function public.account_cash(p_account uuid)
returns table (balance bigint, pending bigint, reserved bigint, available bigint)
language sql stable security definer set search_path = public as $$
  with m as (
    select
      coalesce(sum(case when kind = 'deposit' and status = 'done' then amount end), 0)
        - coalesce(sum(case when kind = 'withdrawal' and status = 'done' then amount end), 0)
        as balance,
      coalesce(sum(case when kind = 'withdrawal' and status = 'requested' then amount end), 0)
        as pending
    from public.cash_movements
    where account_id = p_account
  ), t as (
    select coalesce(sum(
      case side when 'buy' then -(amount + commission) else amount - commission end
    ), 0) as flow
    from public.market_trades
    where account_id = p_account
  ), o as (
    select
      coalesce(sum(case when status = 'open' and side = 'buy' then reserved end), 0) as reserved,
      coalesce(sum(fees_paid), 0) as fees
    from public.market_orders
    where account_id = p_account
  )
  select
    (m.balance + t.flow - o.fees)::bigint,
    m.pending::bigint,
    o.reserved::bigint,
    (m.balance + t.flow - o.fees - m.pending - o.reserved)::bigint
  from m, t, o;
$$;

-- 3. Ordre : avec sa durée de vie, en séances.
drop function public.place_order(bigint, text, integer, numeric);
create function public.place_order(
  p_company bigint, p_side text, p_quantity integer, p_limit numeric, p_sessions integer default 1
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_account public.investor_accounts;
  v_session bigint;
  v_profile bigint;
  v_amount bigint;
  v_reserved bigint := 0;
  v_available bigint;
  v_held bigint;
  v_held_reserved bigint;
  v_id bigint;
begin
  select * into v_account from public.investor_accounts
  where user_id = auth.uid() and closed_at is null
  for update;
  if not found then
    raise exception 'compte investisseur introuvable ou fermé';
  end if;
  if v_account.must_change_password then
    raise exception 'changez d''abord votre mot de passe temporaire';
  end if;
  if p_side not in ('buy', 'sell') then
    raise exception 'sens d''ordre inconnu';
  end if;
  if p_quantity is null or p_quantity < 1 then
    raise exception 'nombre de titres invalide';
  end if;
  if p_limit is null or p_limit <= 0 or p_limit <> round(p_limit, 2) then
    raise exception 'prix limite positif, au centième près';
  end if;
  if p_sessions is null or p_sessions not between 1 and 4 then
    raise exception 'durée de vie d''un ordre : de 1 à 4 séances';
  end if;
  select id into v_session from public.market_sessions where status = 'open';
  if v_session is null then
    raise exception 'aucune séance ouverte';
  end if;
  if coalesce(public.listing_state(p_company), '') <> 'listed' then
    raise exception 'ce titre n''est pas coté, ou sa cotation est suspendue';
  end if;
  select profile_id into v_profile from public.companies where id = p_company;
  if v_profile = any (v_account.insider_of) then
    raise exception 'ordre refusé : vous êtes déclaré initié de cette corporation';
  end if;

  if p_side = 'buy' then
    v_amount := round(p_quantity * p_limit)::bigint;
    v_reserved := v_amount + ceil(v_amount * public.market_param('commission', 0.01))::bigint;
    select available into v_available from public.account_cash(v_account.user_id);
    if v_reserved > v_available then
      raise exception 'crédits disponibles insuffisants pour cet ordre';
    end if;
  else
    select held, reserved into v_held, v_held_reserved
    from public.account_shares(v_account.user_id, p_company);
    if p_quantity > v_held - v_held_reserved then
      raise exception 'vous ne détenez pas assez de titres libres';
    end if;
  end if;

  insert into public.market_orders
    (session_id, account_id, company_id, side, quantity, limit_price, reserved, sessions_left)
  values (v_session, v_account.user_id, p_company, p_side, p_quantity, p_limit, v_reserved, p_sessions)
  returning id into v_id;
  return v_id;
end;
$$;

-- 4. Clôture : comme en phase 2, plus le report des ordres dont la limite n'est pas atteinte.
-- p_params ajoute carry_fee (part du montant de l'ordre prélevée à chaque report).
create or replace function public.close_session(
  p_session bigint, p_report date, p_prices jsonb, p_params jsonb
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_session public.market_sessions;
  v_commission numeric := coalesce((p_params ->> 'commission')::numeric, 0.01);
  v_hold_cap numeric := coalesce((p_params ->> 'hold_cap')::numeric, 0.2);
  v_player_cap numeric := coalesce((p_params ->> 'player_cap')::numeric, 0.05);
  v_carry_fee numeric := coalesce((p_params ->> 'carry_fee')::numeric, 0.002);
  r public.market_orders;
  v_price jsonb;
  v_shares bigint;
  v_buy numeric;
  v_sell numeric;
  v_total bigint;
  v_held bigint;
  v_quantity bigint;
  v_amount bigint;
  v_fee bigint;
  v_free bigint;
  v_reason text;
  v_carried bigint[] := '{}';
  v_next bigint;
begin
  if not public.is_admin() then
    raise exception 'réservé aux opérateurs' using errcode = '42501';
  end if;
  select * into v_session from public.market_sessions where id = p_session for update;
  if not found or v_session.status <> 'open' then
    raise exception 'séance introuvable ou déjà close';
  end if;
  if p_report < v_session.opened_on then
    raise exception 'relevé de clôture antérieur à l''ouverture de la séance';
  end if;
  if jsonb_typeof(p_prices) <> 'array' then
    raise exception 'prix de clôture mal formés';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_prices) e
    where coalesce((e ->> 'shares')::numeric, 0) < 1
       or coalesce((e ->> 'buy')::numeric, 0) <= 0
       or coalesce((e ->> 'sell')::numeric, 0) <= 0
  ) then
    raise exception 'prix de clôture invalides (titres, achat, vente)';
  end if;

  for r in
    select * from public.market_orders
    where session_id = p_session and status = 'open'
    order by created_at, id
    for update
  loop
    select e into v_price from jsonb_array_elements(p_prices) e
    where (e ->> 'company_id')::bigint = r.company_id
    limit 1;
    if v_price is null or coalesce(public.listing_state(r.company_id), '') <> 'listed' then
      update public.market_orders
      set status = 'expired', closed_at = now(), reason = 'titre non coté ou cotation suspendue'
      where id = r.id;
      continue;
    end if;
    v_shares := (v_price ->> 'shares')::bigint;
    v_buy := round((v_price ->> 'buy')::numeric, 2);
    v_sell := round((v_price ->> 'sell')::numeric, 2);

    -- Limit not reached: carried to the next session while it has some left and the fee is free.
    v_reason := null;
    if r.side = 'buy' and r.limit_price < v_buy then
      v_reason := format('limite sous le prix d''achat de la séance (%s ¢)', v_buy);
    elsif r.side = 'sell' and r.limit_price > v_sell then
      v_reason := format('limite au-dessus du prix de vente de la séance (%s ¢)', v_sell);
    end if;
    if v_reason is not null then
      if r.sessions_left > 1 then
        v_fee := greatest(1, ceil(r.quantity * r.limit_price * v_carry_fee))::bigint;
        select available into v_free from public.account_cash(r.account_id);
        if v_fee <= v_free then
          update public.market_orders
          set sessions_left = sessions_left - 1, fees_paid = fees_paid + v_fee,
              reason = 'reporté : ' || v_reason
          where id = r.id;
          v_carried := v_carried || r.id;
          continue;
        end if;
        v_reason := v_reason || ' ; frais de report non couverts';
      end if;
      update public.market_orders
      set status = 'expired', closed_at = now(), reason = v_reason
      where id = r.id;
      continue;
    end if;

    if r.side = 'buy' then
      select coalesce(sum(case side when 'buy' then quantity else -quantity end), 0)
      into v_total from public.market_trades where company_id = r.company_id;
      select coalesce(sum(case side when 'buy' then quantity else -quantity end), 0)
      into v_held from public.market_trades
      where company_id = r.company_id and account_id = r.account_id;
      v_quantity := least(
        r.quantity::bigint,
        floor(v_hold_cap * v_shares)::bigint - v_total,
        floor(v_player_cap * v_shares)::bigint - v_held
      );
      if v_quantity <= 0 then
        update public.market_orders
        set status = 'rejected', closed_at = now(), reason = 'plafond de détention atteint'
        where id = r.id;
        continue;
      end if;
      v_amount := round(v_quantity * v_buy)::bigint;
      v_fee := ceil(v_amount * v_commission)::bigint;
      select available + r.reserved into v_free from public.account_cash(r.account_id);
      if v_amount + v_fee > v_free then
        update public.market_orders
        set status = 'rejected', closed_at = now(), reason = 'crédits insuffisants à la clôture'
        where id = r.id;
        continue;
      end if;
      insert into public.market_trades
        (session_id, order_id, account_id, company_id, side, quantity, price, amount, commission)
      values (p_session, r.id, r.account_id, r.company_id, 'buy', v_quantity, v_buy, v_amount, v_fee);
      update public.market_orders
      set status = case when v_quantity = r.quantity then 'filled' else 'partial' end,
          filled_quantity = v_quantity, fill_price = v_buy, closed_at = now(),
          reason = case when v_quantity = r.quantity then null else 'plafond de détention atteint' end
      where id = r.id;
    else
      select coalesce(sum(case side when 'buy' then quantity else -quantity end), 0)
      into v_held from public.market_trades
      where company_id = r.company_id and account_id = r.account_id;
      if v_held < r.quantity then
        update public.market_orders
        set status = 'rejected', closed_at = now(), reason = 'titres insuffisants à la clôture'
        where id = r.id;
        continue;
      end if;
      v_amount := round(r.quantity * v_sell)::bigint;
      v_fee := ceil(v_amount * v_commission)::bigint;
      insert into public.market_trades
        (session_id, order_id, account_id, company_id, side, quantity, price, amount, commission)
      values (p_session, r.id, r.account_id, r.company_id, 'sell', r.quantity, v_sell, v_amount, v_fee);
      update public.market_orders
      set status = 'filled', filled_quantity = r.quantity, fill_price = v_sell, closed_at = now()
      where id = r.id;
    end if;
  end loop;

  update public.market_sessions
  set status = 'closed', closed_on = p_report, report_date = p_report, prices = p_prices,
      params = p_params, closed_at = now(), closed_by = auth.uid()
  where id = p_session;
  insert into public.market_sessions (opened_on) values (p_report) returning id into v_next;
  update public.market_orders set session_id = v_next where id = any (v_carried);
  return v_next;
end;
$$;

-- 5. Classement : le joueur choisit d'y figurer.
create function public.set_public_ranking(p_value boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  update public.investor_accounts set public_ranking = coalesce(p_value, false)
  where user_id = auth.uid() and closed_at is null;
  if not found then
    raise exception 'compte investisseur introuvable ou fermé';
  end if;
end;
$$;

-- Ce que le classement publie des comptes volontaires : le site en tire la performance.
create function public.public_ranking()
returns table (rank_key text, display_name text, invested bigint, cash bigint, positions jsonb)
language sql stable security definer set search_path = public as $$
  select
    md5(a.user_id::text),
    a.display_name,
    (
      coalesce((select sum(amount) from public.cash_movements
                where account_id = a.user_id and kind = 'deposit' and status = 'done'), 0)
      - coalesce((select sum(amount) from public.cash_movements
                  where account_id = a.user_id and kind = 'withdrawal' and status = 'done'), 0)
    )::bigint,
    (select balance from public.account_cash(a.user_id)),
    coalesce((
      select jsonb_agg(jsonb_build_object('company_id', p.company_id, 'quantity', p.quantity))
      from (
        select company_id, sum(case side when 'buy' then quantity else -quantity end) as quantity
        from public.market_trades
        where account_id = a.user_id
        group by company_id
        having sum(case side when 'buy' then quantity else -quantity end) > 0
      ) p
    ), '[]'::jsonb)
  from public.investor_accounts a
  where a.public_ranking and a.closed_at is null;
$$;

revoke all on function public.account_cash from public, anon, authenticated;
revoke all on function public.place_order from public, anon;
revoke all on function public.set_public_ranking from public, anon;
revoke all on function public.public_ranking from public;
grant execute on function public.place_order to authenticated;
grant execute on function public.set_public_ranking to authenticated;
grant execute on function public.public_ranking to anon, authenticated;

-- =============================================================================
-- 20261124000000_modele_c_introduction.sql
-- =============================================================================

-- KNX — modèle C, phase 1 : la corporation dans la boucle.
-- À exécuter après 20261123000000_report_ordres_classement.sql.
--
-- 1. Comptes de corporation : un compte investisseur rattaché à une fiche, tenu par son DG.
-- 2. Titres réels : chaque titre appartient à un compte. À sa première offre, la corporation
--    reçoit tous ses titres (share_issues) ; une division ou un regroupement ajuste ensuite chaque
--    détenteur.
-- 3. Offres : la corporation met en vente une partie de ses titres à un prix fixé ; les
--    investisseurs souscrivent pendant la séance ; à la clôture, chacun est servi, au prorata si
--    l'offre est dépassée, et le produit (moins la commission) va au compte de la corporation.
-- 4. Marché secondaire entre joueurs : à chaque clôture, une enchère par titre fixe le prix qui
--    fait se rencontrer le plus de titres ; la Banque impériale n'est plus contrepartie de rien.
--    Le calcul se fait ici, en base ; le site ne transmet que le cours KNX de chaque titre, qui
--    départage deux prix également bons.

-- 1. Comptes de corporation.
alter table public.investor_accounts
  add column company_profile_id bigint unique
    references public.company_profiles (id) on delete restrict;

-- 2. Offres de titres par une corporation.
create table public.market_offers (
  id bigint generated always as identity primary key,
  company_id bigint not null references public.companies (id) on delete restrict,
  account_id uuid not null references public.investor_accounts (user_id) on delete restrict,
  session_id bigint not null references public.market_sessions (id) on delete restrict,
  shares_offered bigint not null check (shares_offered > 0),
  price numeric(14, 2) not null check (price > 0),
  status text not null default 'open' check (status in ('open', 'closed', 'cancelled')),
  allocated bigint not null default 0 check (allocated >= 0),
  proceeds bigint not null default 0,
  note text,
  created_at timestamptz not null default now(),
  closed_at timestamptz
);

create index market_offers_session_idx on public.market_offers (session_id, status);

alter table public.market_offers enable row level security;
create policy "offers are public" on public.market_offers
  for select to anon, authenticated using (true);

-- 3. Titres émis à un compte : la dotation de la corporation, puis les ajustements de division.
create table public.share_issues (
  id bigint generated always as identity primary key,
  company_id bigint not null references public.companies (id) on delete restrict,
  account_id uuid not null references public.investor_accounts (user_id) on delete restrict,
  quantity bigint not null check (quantity <> 0),
  reason text not null check (reason in ('endowment', 'split', 'reverse_split')),
  -- Une division retirée retire ses ajustements.
  operation_id bigint references public.security_operations (id) on delete cascade,
  created_at timestamptz not null default now()
);

create index share_issues_holding_idx on public.share_issues (company_id, account_id);

alter table public.share_issues enable row level security;
create policy "an investor reads their own issues" on public.share_issues
  for select to authenticated using (account_id = auth.uid() or public.is_admin());

-- 4. Souscriptions : des ordres d'achat rattachés à une offre. Côté corporation, une exécution
-- d'offre n'a pas d'ordre : elle porte l'offre.
alter table public.market_orders
  add column offer_id bigint references public.market_offers (id) on delete restrict;
alter table public.market_trades
  alter column order_id drop not null,
  add column offer_id bigint references public.market_offers (id) on delete restrict;

-- 5. Titres d'un compte : émis plus échangés, et retenus par ses ventes ouvertes.
create or replace function public.account_shares(p_account uuid, p_company bigint)
returns table (held bigint, reserved bigint)
language sql stable security definer set search_path = public as $$
  select
    (
      coalesce((select sum(quantity) from public.share_issues
                where account_id = p_account and company_id = p_company), 0)
      + coalesce((select sum(case side when 'buy' then quantity else -quantity end)
                  from public.market_trades
                  where account_id = p_account and company_id = p_company), 0)
    )::bigint,
    coalesce((
      select sum(quantity)
      from public.market_orders
      where account_id = p_account and company_id = p_company
        and status = 'open' and side = 'sell'
    ), 0)::bigint;
$$;

-- 6. Nombre de titres d'une vie aujourd'hui : introduction, divisions, regroupements.
create function public.listing_shares(p_company bigint) returns bigint
language plpgsql stable security definer set search_path = public as $$
declare
  v_shares bigint := null;
  r record;
begin
  for r in
    select kind, shares, ratio from public.security_operations
    where company_id = p_company
    order by occurred_on, id
  loop
    if r.kind = 'introduction' then
      v_shares := r.shares;
    elsif r.kind = 'split' and v_shares is not null then
      v_shares := v_shares * r.ratio;
    elsif r.kind = 'reverse_split' and v_shares is not null then
      v_shares := v_shares / r.ratio;
    end if;
  end loop;
  return v_shares;
end;
$$;

-- 7. Une division ou un regroupement ajuste chaque détenteur. Refusé tant que des ordres ou une
-- offre attendent la séance : ils sont exprimés dans l'ancien nombre de titres.
create function public.apply_share_operation() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  r record;
begin
  if new.kind not in ('split', 'reverse_split') then
    return new;
  end if;
  if exists (select 1 from public.market_orders where company_id = new.company_id and status = 'open')
     or exists (select 1 from public.market_offers where company_id = new.company_id and status = 'open') then
    raise exception 'des ordres ou une offre attendent la séance sur ce titre : divisez ou regroupez après la clôture';
  end if;
  for r in
    select account_id, sum(quantity) as held from (
      select account_id, quantity from public.share_issues where company_id = new.company_id
      union all
      select account_id, case side when 'buy' then quantity else -quantity end
      from public.market_trades where company_id = new.company_id
    ) h
    group by account_id
    having sum(quantity) <> 0
  loop
    if new.kind = 'split' then
      insert into public.share_issues (company_id, account_id, quantity, reason, operation_id)
      values (new.company_id, r.account_id, r.held * (new.ratio - 1), 'split', new.id);
    else
      if r.held % new.ratio <> 0 then
        raise exception 'regroupement impossible : un détenteur a % titres, non divisibles par %', r.held, new.ratio;
      end if;
      insert into public.share_issues (company_id, account_id, quantity, reason, operation_id)
      values (new.company_id, r.account_id, r.held / new.ratio - r.held, 'reverse_split', new.id);
    end if;
  end loop;
  return new;
end;
$$;

create trigger security_operations_apply_shares
  after insert on public.security_operations
  for each row execute function public.apply_share_operation();

-- 8. Ordre sur le marché secondaire : un compte de corporation ne trade pas (ses titres passent
-- par des offres).
create or replace function public.place_order(
  p_company bigint, p_side text, p_quantity integer, p_limit numeric, p_sessions integer default 1
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_account public.investor_accounts;
  v_session bigint;
  v_profile bigint;
  v_amount bigint;
  v_reserved bigint := 0;
  v_available bigint;
  v_held bigint;
  v_held_reserved bigint;
  v_id bigint;
begin
  select * into v_account from public.investor_accounts
  where user_id = auth.uid() and closed_at is null
  for update;
  if not found then
    raise exception 'compte investisseur introuvable ou fermé';
  end if;
  if v_account.company_profile_id is not null then
    raise exception 'un compte de corporation vend ses titres par des offres, pas par des ordres';
  end if;
  if v_account.must_change_password then
    raise exception 'changez d''abord votre mot de passe temporaire';
  end if;
  if p_side not in ('buy', 'sell') then
    raise exception 'sens d''ordre inconnu';
  end if;
  if p_quantity is null or p_quantity < 1 then
    raise exception 'nombre de titres invalide';
  end if;
  if p_limit is null or p_limit <= 0 or p_limit <> round(p_limit, 2) then
    raise exception 'prix limite positif, au centième près';
  end if;
  if p_sessions is null or p_sessions not between 1 and 4 then
    raise exception 'durée de vie d''un ordre : de 1 à 4 séances';
  end if;
  select id into v_session from public.market_sessions where status = 'open';
  if v_session is null then
    raise exception 'aucune séance ouverte';
  end if;
  if coalesce(public.listing_state(p_company), '') <> 'listed' then
    raise exception 'ce titre n''est pas coté, ou sa cotation est suspendue';
  end if;
  select profile_id into v_profile from public.companies where id = p_company;
  if v_profile = any (v_account.insider_of) then
    raise exception 'ordre refusé : vous êtes déclaré initié de cette corporation';
  end if;

  if p_side = 'buy' then
    v_amount := round(p_quantity * p_limit)::bigint;
    v_reserved := v_amount + ceil(v_amount * public.market_param('commission', 0.01))::bigint;
    select available into v_available from public.account_cash(v_account.user_id);
    if v_reserved > v_available then
      raise exception 'crédits disponibles insuffisants pour cet ordre';
    end if;
  else
    select held, reserved into v_held, v_held_reserved
    from public.account_shares(v_account.user_id, p_company);
    if p_quantity > v_held - v_held_reserved then
      raise exception 'vous ne détenez pas assez de titres libres';
    end if;
  end if;

  insert into public.market_orders
    (session_id, account_id, company_id, side, quantity, limit_price, reserved, sessions_left)
  values (v_session, v_account.user_id, p_company, p_side, p_quantity, p_limit, v_reserved, p_sessions)
  returning id into v_id;
  return v_id;
end;
$$;

-- 9. Offre d'une corporation, ouverte dans la séance en cours. À la première offre, la
-- corporation reçoit tous ses titres.
create function public.create_offer(
  p_company bigint, p_shares bigint, p_price numeric, p_note text default null
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_account uuid;
  v_session bigint;
  v_total bigint;
  v_held bigint;
  v_offered bigint;
  v_id bigint;
begin
  if not public.is_admin() then
    raise exception 'réservé aux opérateurs' using errcode = '42501';
  end if;
  select a.user_id into v_account
  from public.investor_accounts a
  join public.companies c on c.profile_id = a.company_profile_id
  where c.id = p_company and a.closed_at is null;
  if v_account is null then
    raise exception 'aucun compte de corporation pour ce titre : créez-le d''abord';
  end if;
  select id into v_session from public.market_sessions where status = 'open';
  if v_session is null then
    raise exception 'aucune séance ouverte';
  end if;
  if coalesce(public.listing_state(p_company), '') <> 'listed' then
    raise exception 'ce titre n''est pas coté, ou sa cotation est suspendue';
  end if;
  if p_price is null or p_price <= 0 or p_price <> round(p_price, 2) then
    raise exception 'prix d''offre positif, au centième près';
  end if;
  v_total := public.listing_shares(p_company);
  if not exists (select 1 from public.share_issues where company_id = p_company) then
    insert into public.share_issues (company_id, account_id, quantity, reason)
    values (p_company, v_account, v_total, 'endowment');
  end if;
  if p_shares is null or p_shares < 1
     or p_shares > floor(public.market_param('maxOffer', 0.49) * v_total) then
    raise exception 'offre de 1 titre au plus % (part maximale d''une offre)',
      floor(public.market_param('maxOffer', 0.49) * v_total);
  end if;
  select held into v_held from public.account_shares(v_account, p_company);
  select coalesce(sum(shares_offered), 0) into v_offered
  from public.market_offers where company_id = p_company and status = 'open';
  if p_shares > v_held - v_offered then
    raise exception 'la corporation ne détient que % titres libres', v_held - v_offered;
  end if;
  insert into public.market_offers (company_id, account_id, session_id, shares_offered, price, note)
  values (p_company, v_account, v_session, p_shares, p_price, nullif(btrim(p_note), ''))
  returning id into v_id;
  return v_id;
end;
$$;

-- 10. Retrait d'une offre avant la clôture : ses souscriptions sont annulées.
create function public.cancel_offer(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then
    raise exception 'réservé aux opérateurs' using errcode = '42501';
  end if;
  update public.market_offers set status = 'cancelled', closed_at = now()
  where id = p_id and status = 'open';
  if not found then
    raise exception 'offre introuvable ou déjà close';
  end if;
  update public.market_orders
  set status = 'cancelled', closed_at = now(), reason = 'offre retirée par la corporation'
  where offer_id = p_id and status = 'open';
end;
$$;

-- 11. Souscription d'un investisseur à une offre ouverte, au prix de l'offre.
create function public.subscribe(p_offer bigint, p_quantity integer) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_account public.investor_accounts;
  v_offer public.market_offers;
  v_profile bigint;
  v_amount bigint;
  v_reserved bigint;
  v_available bigint;
  v_id bigint;
begin
  select * into v_account from public.investor_accounts
  where user_id = auth.uid() and closed_at is null
  for update;
  if not found then
    raise exception 'compte investisseur introuvable ou fermé';
  end if;
  if v_account.company_profile_id is not null then
    raise exception 'un compte de corporation ne souscrit pas';
  end if;
  if v_account.must_change_password then
    raise exception 'changez d''abord votre mot de passe temporaire';
  end if;
  select * into v_offer from public.market_offers where id = p_offer and status = 'open';
  if not found then
    raise exception 'offre introuvable ou close';
  end if;
  if p_quantity is null or p_quantity < 1 or p_quantity > v_offer.shares_offered then
    raise exception 'de 1 à % titres', v_offer.shares_offered;
  end if;
  select profile_id into v_profile from public.companies where id = v_offer.company_id;
  if v_profile = any (v_account.insider_of) then
    raise exception 'souscription refusée : vous êtes déclaré initié de cette corporation';
  end if;
  v_amount := round(p_quantity * v_offer.price)::bigint;
  v_reserved := v_amount + ceil(v_amount * public.market_param('commission', 0.01))::bigint;
  select available into v_available from public.account_cash(v_account.user_id);
  if v_reserved > v_available then
    raise exception 'crédits disponibles insuffisants pour cette souscription';
  end if;
  insert into public.market_orders
    (session_id, account_id, company_id, side, quantity, limit_price, reserved, offer_id)
  values (v_offer.session_id, v_account.user_id, v_offer.company_id, 'buy', p_quantity,
          v_offer.price, v_reserved, v_offer.id)
  returning id into v_id;
  return v_id;
end;
$$;

-- 12. Clôture : offres au prorata, puis enchère entre joueurs titre par titre, puis report.
-- p_prices : [{ company_id, shares, reference }] (cours KNX par titre, pour départager).
-- p_params : { commission, carry_fee, … } en vigueur.
create or replace function public.close_session(
  p_session bigint, p_report date, p_prices jsonb, p_params jsonb
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_session public.market_sessions;
  v_commission numeric := coalesce((p_params ->> 'commission')::numeric, 0.01);
  v_carry_fee numeric := coalesce((p_params ->> 'carry_fee')::numeric, 0.002);
  o public.market_offers;
  r public.market_orders;
  v_company bigint;
  v_total bigint;
  v_left bigint;
  v_quantity bigint;
  v_amount bigint;
  v_fee bigint;
  v_sum bigint;
  v_free bigint;
  v_corp_fee bigint;
  v_reference numeric;
  v_candidate numeric;
  v_price numeric;
  v_best_volume bigint;
  v_best_gap bigint;
  v_best_demand bigint;
  v_best_supply bigint;
  v_demand bigint;
  v_supply bigint;
  v_volume bigint;
  v_buy_left bigint;
  v_sell_left bigint;
  v_reason text;
  v_carried bigint[] := '{}';
  v_prices jsonb := '[]'::jsonb;
  v_next bigint;
  c record;
begin
  if not public.is_admin() then
    raise exception 'réservé aux opérateurs' using errcode = '42501';
  end if;
  select * into v_session from public.market_sessions where id = p_session for update;
  if not found or v_session.status <> 'open' then
    raise exception 'séance introuvable ou déjà close';
  end if;
  if p_report < v_session.opened_on then
    raise exception 'relevé de clôture antérieur à l''ouverture de la séance';
  end if;
  if jsonb_typeof(p_prices) <> 'array' then
    raise exception 'cours de référence mal formés';
  end if;

  -- A. Offers: every subscriber served, pro rata when the offer is exceeded.
  for o in
    select * from public.market_offers where session_id = p_session and status = 'open'
    order by id for update
  loop
    select coalesce(sum(quantity), 0) into v_total
    from public.market_orders where offer_id = o.id and status = 'open';
    v_left := least(v_total, o.shares_offered);
    v_sum := 0;
    for r in
      select * from public.market_orders where offer_id = o.id and status = 'open'
      order by created_at, id for update
    loop
      if v_total <= o.shares_offered then
        v_quantity := r.quantity;
      else
        v_quantity := floor(r.quantity::numeric * o.shares_offered / v_total);
      end if;
      v_quantity := least(v_quantity, v_left);
      if v_quantity > 0 then
        v_amount := round(v_quantity * o.price)::bigint;
        v_fee := ceil(v_amount * v_commission)::bigint;
        insert into public.market_trades
          (session_id, order_id, offer_id, account_id, company_id, side, quantity, price, amount, commission)
        values (p_session, r.id, o.id, r.account_id, r.company_id, 'buy', v_quantity, o.price, v_amount, v_fee);
        v_sum := v_sum + v_amount;
        v_left := v_left - v_quantity;
      end if;
      update public.market_orders
      set status = case when v_quantity = r.quantity then 'filled' when v_quantity > 0 then 'partial' else 'expired' end,
          filled_quantity = v_quantity, fill_price = case when v_quantity > 0 then o.price end,
          closed_at = now(),
          reason = case when v_quantity < r.quantity then 'offre dépassée : servi au prorata' end
      where id = r.id;
    end loop;
    -- Shares left by the rounding down go to the earliest subscriptions, one each.
    for r in
      select * from public.market_orders
      where offer_id = o.id and status in ('partial', 'expired') and filled_quantity < quantity
      order by created_at, id
    loop
      exit when v_left <= 0;
      v_amount := round(o.price)::bigint;
      v_fee := ceil(v_amount * v_commission)::bigint;
      insert into public.market_trades
        (session_id, order_id, offer_id, account_id, company_id, side, quantity, price, amount, commission)
      values (p_session, r.id, o.id, r.account_id, r.company_id, 'buy', 1, o.price, v_amount, v_fee);
      update public.market_orders
      set filled_quantity = filled_quantity + 1, fill_price = o.price,
          status = case when filled_quantity + 1 = quantity then 'filled' else 'partial' end
      where id = r.id;
      v_sum := v_sum + v_amount;
      v_left := v_left - 1;
    end loop;
    -- The corporation's side: one sale for the whole offer, commission on the proceeds.
    v_quantity := least(v_total, o.shares_offered);
    v_corp_fee := 0;
    if v_quantity > 0 then
      v_corp_fee := ceil(v_sum * v_commission)::bigint;
      insert into public.market_trades
        (session_id, order_id, offer_id, account_id, company_id, side, quantity, price, amount, commission)
      values (p_session, null, o.id, o.account_id, o.company_id, 'sell', v_quantity, o.price, v_sum, v_corp_fee);
    end if;
    update public.market_offers
    set status = 'closed', closed_at = now(), allocated = v_quantity, proceeds = v_sum - v_corp_fee
    where id = o.id;
  end loop;

  -- B. Secondary market: one auction per corporation with open orders.
  for c in
    select distinct company_id from public.market_orders
    where session_id = p_session and status = 'open' and offer_id is null
  loop
    v_company := c.company_id;
    select (e ->> 'reference')::numeric into v_reference
    from jsonb_array_elements(p_prices) e
    where (e ->> 'company_id')::bigint = v_company
    limit 1;

    if coalesce(public.listing_state(v_company), '') <> 'listed' then
      update public.market_orders
      set status = 'expired', closed_at = now(), reason = 'titre non coté ou cotation suspendue'
      where session_id = p_session and company_id = v_company and status = 'open' and offer_id is null;
      continue;
    end if;

    -- The price that meets the most shares; then the least imbalance; then the nearest to the
    -- KNX price; then the lower.
    v_price := null;
    v_best_volume := 0;
    v_best_gap := null;
    for v_candidate in
      select distinct limit_price from public.market_orders
      where session_id = p_session and company_id = v_company and status = 'open' and offer_id is null
    loop
      select
        coalesce(sum(case when side = 'buy' and limit_price >= v_candidate then quantity end), 0),
        coalesce(sum(case when side = 'sell' and limit_price <= v_candidate then quantity end), 0)
      into v_demand, v_supply
      from public.market_orders
      where session_id = p_session and company_id = v_company and status = 'open' and offer_id is null;
      v_volume := least(v_demand, v_supply);
      if v_volume > v_best_volume
         or (v_volume = v_best_volume and v_volume > 0 and (
              abs(v_demand - v_supply) < v_best_gap
              or (abs(v_demand - v_supply) = v_best_gap and (
                   abs(v_candidate - coalesce(v_reference, v_candidate))
                     < abs(v_price - coalesce(v_reference, v_price))
                   or (abs(v_candidate - coalesce(v_reference, v_candidate))
                         = abs(v_price - coalesce(v_reference, v_price))
                       and v_candidate < v_price)))))
      then
        v_price := v_candidate;
        v_best_volume := v_volume;
        v_best_gap := abs(v_demand - v_supply);
        v_best_demand := v_demand;
        v_best_supply := v_supply;
      end if;
    end loop;

    if v_best_volume > 0 then
      v_buy_left := v_best_volume;
      v_sell_left := v_best_volume;
      for r in
        select * from public.market_orders
        where session_id = p_session and company_id = v_company and status = 'open' and offer_id is null
          and ((side = 'buy' and limit_price >= v_price) or (side = 'sell' and limit_price <= v_price))
        order by side,
                 case when side = 'buy' then -limit_price else limit_price end,
                 created_at, id
        for update
      loop
        if r.side = 'buy' then
          v_quantity := least(r.quantity, v_buy_left);
          v_buy_left := v_buy_left - v_quantity;
        else
          v_quantity := least(r.quantity, v_sell_left);
          v_sell_left := v_sell_left - v_quantity;
        end if;
        if v_quantity <= 0 then
          continue;
        end if;
        v_amount := round(v_quantity * v_price)::bigint;
        v_fee := ceil(v_amount * v_commission)::bigint;
        if r.side = 'buy' then
          select available + r.reserved into v_free from public.account_cash(r.account_id);
          if v_amount + v_fee > v_free then
            raise exception 'clôture interrompue : l''ordre % ne couvre plus son achat', r.id;
          end if;
        else
          select held into v_free from public.account_shares(r.account_id, v_company);
          if v_free < v_quantity then
            raise exception 'clôture interrompue : l''ordre % ne couvre plus sa vente', r.id;
          end if;
        end if;
        insert into public.market_trades
          (session_id, order_id, account_id, company_id, side, quantity, price, amount, commission)
        values (p_session, r.id, r.account_id, v_company, r.side, v_quantity, v_price, v_amount, v_fee);
        update public.market_orders
        set status = case when v_quantity = r.quantity then 'filled' else 'partial' end,
            filled_quantity = v_quantity, fill_price = v_price, closed_at = now(),
            reason = case when v_quantity < r.quantity then 'contrepartie insuffisante à ce prix' end
        where id = r.id;
      end loop;
      v_prices := v_prices || jsonb_build_object(
        'company_id', v_company,
        'shares', coalesce(public.listing_shares(v_company), 0),
        'reference', v_reference,
        'premium', case when coalesce(v_reference, 0) > 0 then v_price / v_reference - 1 else 0 end,
        'price', v_price,
        'buy', v_price,
        'sell', v_price,
        'demand', v_best_demand,
        'supply', v_best_supply,
        'volume', v_best_volume
      );
    end if;

    -- Orders left open: carried while they have sessions and the fee is covered, else expired.
    for r in
      select * from public.market_orders
      where session_id = p_session and company_id = v_company and status = 'open' and offer_id is null
      order by created_at, id for update
    loop
      v_reason := case when v_best_volume > 0 then 'aucune contrepartie à votre limite au prix de la séance'
                       else 'aucune contrepartie à votre limite' end;
      if r.sessions_left > 1 then
        v_fee := greatest(1, ceil(r.quantity * r.limit_price * v_carry_fee))::bigint;
        select available into v_free from public.account_cash(r.account_id);
        if v_fee <= v_free then
          update public.market_orders
          set sessions_left = sessions_left - 1, fees_paid = fees_paid + v_fee,
              reason = 'reporté : ' || v_reason
          where id = r.id;
          v_carried := v_carried || r.id;
          continue;
        end if;
        v_reason := v_reason || ' ; frais de report non couverts';
      end if;
      update public.market_orders
      set status = 'expired', closed_at = now(), reason = v_reason
      where id = r.id;
    end loop;
  end loop;

  update public.market_sessions
  set status = 'closed', closed_on = p_report, report_date = p_report, prices = v_prices,
      params = p_params, closed_at = now(), closed_by = auth.uid()
  where id = p_session;
  insert into public.market_sessions (opened_on) values (p_report) returning id into v_next;
  update public.market_orders set session_id = v_next where id = any (v_carried);
  return v_next;
end;
$$;

-- 13. Classement : titres émis compris (divisions), comptes de corporation exclus.
create or replace function public.public_ranking()
returns table (rank_key text, display_name text, invested bigint, cash bigint, positions jsonb)
language sql stable security definer set search_path = public as $$
  select
    md5(a.user_id::text),
    a.display_name,
    (
      coalesce((select sum(amount) from public.cash_movements
                where account_id = a.user_id and kind = 'deposit' and status = 'done'), 0)
      - coalesce((select sum(amount) from public.cash_movements
                  where account_id = a.user_id and kind = 'withdrawal' and status = 'done'), 0)
    )::bigint,
    (select balance from public.account_cash(a.user_id)),
    coalesce((
      select jsonb_agg(jsonb_build_object('company_id', p.company_id, 'quantity', p.quantity))
      from (
        select company_id, sum(quantity) as quantity from (
          select company_id, quantity from public.share_issues where account_id = a.user_id
          union all
          select company_id, case side when 'buy' then quantity else -quantity end
          from public.market_trades where account_id = a.user_id
        ) h
        group by company_id
        having sum(quantity) > 0
      ) p
    ), '[]'::jsonb)
  from public.investor_accounts a
  where a.public_ranking and a.closed_at is null and a.company_profile_id is null;
$$;

revoke all on function public.listing_shares from public, anon, authenticated;
revoke all on function public.apply_share_operation from public, anon, authenticated;
revoke all on function public.account_shares from public, anon, authenticated;
revoke all on function public.create_offer from public, anon;
revoke all on function public.cancel_offer from public, anon;
revoke all on function public.subscribe from public, anon;
grant execute on function public.create_offer to authenticated;
grant execute on function public.cancel_offer to authenticated;
grant execute on function public.subscribe to authenticated;

-- =============================================================================
-- 20261125000000_modele_c_dividendes_capital.sql
-- =============================================================================

-- KNX — modèle C, phase 2 : dividendes et augmentations de capital.
-- À exécuter après 20261124000000_modele_c_introduction.sql.
--
-- 1. Politique de distribution : chaque corporation cotée annonce ce qu'elle fait de ses
--    bénéfices (accumulation, distribution, autre, rien du tout). L'historique est gardé : un
--    changement de politique est une information pour les investisseurs.
-- 2. Dividendes : pendant une séance, une corporation qui distribue annonce un montant par
--    titre ; ses crédits sont retenus sur son compte KNX. À la clôture, avant l'enchère, chaque
--    investisseur qui détient des titres reçoit sa part (arrondie au crédit inférieur) ; qui
--    achète pendant cette séance achète donc sans le dividende.
-- 3. Augmentation de capital : une offre d'émission met en vente des titres nouveaux. À la
--    clôture, les titres souscrits sont créés (opération sur titres « capital_increase ») et le
--    produit va au compte de la corporation ; les autres détenteurs sont dilués.

-- 1. Politiques de distribution, datées.
create table public.dividend_policies (
  id bigint generated always as identity primary key,
  company_id bigint not null references public.companies (id) on delete cascade,
  decided_on date not null,
  policy text not null check (policy in ('accumulating', 'distributing', 'other', 'none')),
  note text,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid() references auth.users (id) on delete set null,
  -- « Autre » se décrit.
  check (policy <> 'other' or nullif(btrim(note), '') is not null)
);

create index dividend_policies_company_idx
  on public.dividend_policies (company_id, decided_on, id);

alter table public.dividend_policies enable row level security;
create policy "dividend policies are public" on public.dividend_policies
  for select to anon, authenticated using (true);
create policy "admins manage dividend policies" on public.dividend_policies
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- 2. Dividendes annoncés pendant une séance, versés à sa clôture.
create table public.dividends (
  id bigint generated always as identity primary key,
  company_id bigint not null references public.companies (id) on delete restrict,
  -- Le compte de la corporation, qui paie.
  account_id uuid not null references public.investor_accounts (user_id) on delete restrict,
  session_id bigint not null references public.market_sessions (id) on delete restrict,
  per_share numeric(14, 2) not null check (per_share > 0),
  status text not null default 'declared' check (status in ('declared', 'paid', 'cancelled')),
  -- Titres servis, et crédits : retenus à l'annonce, versés à la clôture.
  shares bigint not null default 0 check (shares >= 0),
  total bigint not null default 0 check (total >= 0),
  note text,
  -- Pourquoi un dividende annoncé n'a pas été versé.
  reason text,
  paid_on date,
  created_at timestamptz not null default now(),
  closed_at timestamptz,
  check ((status = 'paid') = (paid_on is not null))
);

create index dividends_session_idx on public.dividends (session_id, status);
create index dividends_company_idx on public.dividends (company_id, created_at);

alter table public.dividends enable row level security;
create policy "dividends are public" on public.dividends
  for select to anon, authenticated using (true);

create table public.dividend_payments (
  id bigint generated always as identity primary key,
  dividend_id bigint not null references public.dividends (id) on delete restrict,
  account_id uuid not null references public.investor_accounts (user_id) on delete restrict,
  shares bigint not null check (shares > 0),
  amount bigint not null check (amount > 0),
  created_at timestamptz not null default now(),
  unique (dividend_id, account_id)
);

create index dividend_payments_account_idx on public.dividend_payments (account_id);

alter table public.dividend_payments enable row level security;
create policy "an investor reads their own dividends" on public.dividend_payments
  for select to authenticated using (account_id = auth.uid() or public.is_admin());

-- 3. Offres d'émission ; titres créés par une augmentation de capital.
alter table public.market_offers
  add column kind text not null default 'sale' check (kind in ('sale', 'issue'));

alter table public.security_operations drop constraint security_operations_kind_check;
alter table public.security_operations add constraint security_operations_kind_check check (
  kind in ('introduction', 'split', 'reverse_split', 'suspension', 'resumption', 'withdrawal',
           'capital_increase')
);
alter table public.security_operations drop constraint security_operations_check;
alter table public.security_operations add constraint security_operations_check
  check ((kind in ('introduction', 'capital_increase')) = (shares is not null));

alter table public.share_issues drop constraint share_issues_reason_check;
alter table public.share_issues add constraint share_issues_reason_check
  check (reason in ('endowment', 'split', 'reverse_split', 'capital_increase'));

-- 4. Politique en vigueur : la dernière décidée ; « rien du tout » sans décision.
create function public.dividend_policy(p_company bigint) returns text
language sql stable security definer set search_path = public as $$
  select coalesce((
    select policy from public.dividend_policies
    where company_id = p_company
    order by decided_on desc, id desc
    limit 1
  ), 'none');
$$;

-- 5. Qui reçoit un dividende : les investisseurs qui détiennent des titres (la corporation ne
-- se paie pas elle-même ses titres non vendus).
create function public.dividend_holders(p_company bigint)
returns table (account_id uuid, held bigint)
language sql stable security definer set search_path = public as $$
  select h.account_id, sum(h.quantity)::bigint
  from (
    select account_id, quantity from public.share_issues where company_id = p_company
    union all
    select account_id, case side when 'buy' then quantity else -quantity end
    from public.market_trades where company_id = p_company
  ) h
  join public.investor_accounts a on a.user_id = h.account_id
  where a.company_profile_id is null
  group by h.account_id
  having sum(h.quantity) > 0;
$$;

-- 6. Solde : dividendes reçus ; versés et annoncés pour une corporation.
create or replace function public.account_cash(p_account uuid)
returns table (balance bigint, pending bigint, reserved bigint, available bigint)
language sql stable security definer set search_path = public as $$
  with m as (
    select
      coalesce(sum(case when kind = 'deposit' and status = 'done' then amount end), 0)
        - coalesce(sum(case when kind = 'withdrawal' and status = 'done' then amount end), 0)
        as balance,
      coalesce(sum(case when kind = 'withdrawal' and status = 'requested' then amount end), 0)
        as pending
    from public.cash_movements
    where account_id = p_account
  ), t as (
    select coalesce(sum(
      case side when 'buy' then -(amount + commission) else amount - commission end
    ), 0) as flow
    from public.market_trades
    where account_id = p_account
  ), o as (
    select
      coalesce(sum(case when status = 'open' and side = 'buy' then reserved end), 0) as reserved,
      coalesce(sum(fees_paid), 0) as fees
    from public.market_orders
    where account_id = p_account
  ), d as (
    select
      coalesce((select sum(amount) from public.dividend_payments
                where account_id = p_account), 0) as received,
      coalesce((select sum(total) from public.dividends
                where account_id = p_account and status = 'paid'), 0) as paid,
      coalesce((select sum(total) from public.dividends
                where account_id = p_account and status = 'declared'), 0) as declared
  )
  select
    (m.balance + t.flow - o.fees + d.received - d.paid)::bigint,
    m.pending::bigint,
    (o.reserved + d.declared)::bigint,
    (m.balance + t.flow - o.fees + d.received - d.paid - m.pending - o.reserved - d.declared)::bigint
  from m, t, o, d;
$$;

-- 7. Nombre de titres d'une vie : les augmentations de capital s'ajoutent.
create or replace function public.listing_shares(p_company bigint) returns bigint
language plpgsql stable security definer set search_path = public as $$
declare
  v_shares bigint := null;
  r record;
begin
  for r in
    select kind, shares, ratio from public.security_operations
    where company_id = p_company
    order by occurred_on, id
  loop
    if r.kind = 'introduction' then
      v_shares := r.shares;
    elsif r.kind = 'split' and v_shares is not null then
      v_shares := v_shares * r.ratio;
    elsif r.kind = 'reverse_split' and v_shares is not null then
      v_shares := v_shares / r.ratio;
    elsif r.kind = 'capital_increase' and v_shares is not null then
      v_shares := v_shares + r.shares;
    end if;
  end loop;
  return v_shares;
end;
$$;

-- 8. Opérations sur titres : une augmentation de capital ne s'inscrit qu'à la clôture d'une
-- offre d'émission (elle crée des titres détenus) ; une division attend aussi qu'un dividende
-- annoncé soit versé.
create or replace function public.apply_share_operation() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  r record;
begin
  if new.kind = 'capital_increase' then
    if coalesce(current_setting('knx.closing', true), '') <> 'on' then
      raise exception 'une augmentation de capital s''inscrit à la clôture d''une offre d''émission, depuis la page Séance';
    end if;
    return new;
  end if;
  if new.kind not in ('split', 'reverse_split') then
    return new;
  end if;
  if exists (select 1 from public.market_orders where company_id = new.company_id and status = 'open')
     or exists (select 1 from public.market_offers where company_id = new.company_id and status = 'open')
     or exists (select 1 from public.dividends where company_id = new.company_id and status = 'declared') then
    raise exception 'des ordres, une offre ou un dividende attendent la séance sur ce titre : divisez ou regroupez après la clôture';
  end if;
  for r in
    select account_id, sum(quantity) as held from (
      select account_id, quantity from public.share_issues where company_id = new.company_id
      union all
      select account_id, case side when 'buy' then quantity else -quantity end
      from public.market_trades where company_id = new.company_id
    ) h
    group by account_id
    having sum(quantity) <> 0
  loop
    if new.kind = 'split' then
      insert into public.share_issues (company_id, account_id, quantity, reason, operation_id)
      values (new.company_id, r.account_id, r.held * (new.ratio - 1), 'split', new.id);
    else
      if r.held % new.ratio <> 0 then
        raise exception 'regroupement impossible : un détenteur a % titres, non divisibles par %', r.held, new.ratio;
      end if;
      insert into public.share_issues (company_id, account_id, quantity, reason, operation_id)
      values (new.company_id, r.account_id, r.held / new.ratio - r.held, 'reverse_split', new.id);
    end if;
  end loop;
  return new;
end;
$$;

-- Les titres d'une augmentation de capital ont été vendus : elle ne se retire ni ne se modifie
-- (sa note exceptée), et aucune opération ne le devient après coup.
create function public.keep_capital_increase() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' and new.kind = 'capital_increase' and old.kind <> 'capital_increase' then
    raise exception 'une augmentation de capital s''inscrit à la clôture d''une offre d''émission, depuis la page Séance';
  end if;
  if old.kind = 'capital_increase' then
    if tg_op = 'DELETE' then
      raise exception 'une augmentation de capital ne se retire pas : ses titres sont détenus par des investisseurs';
    end if;
    if new.kind is distinct from old.kind or new.shares is distinct from old.shares
       or new.company_id <> old.company_id or new.occurred_on <> old.occurred_on then
      raise exception 'une augmentation de capital ne se modifie pas : seule sa note peut changer';
    end if;
  end if;
  if tg_op = 'DELETE' then
    return old;
  end if;
  return new;
end;
$$;

create trigger security_operations_keep_capital_increase
  before update or delete on public.security_operations
  for each row execute function public.keep_capital_increase();

-- 9. Offre d'une corporation : vente de titres qu'elle détient, ou émission de titres nouveaux.
drop function public.create_offer(bigint, bigint, numeric, text);
create function public.create_offer(
  p_company bigint, p_shares bigint, p_price numeric, p_note text default null,
  p_kind text default 'sale'
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_account uuid;
  v_session bigint;
  v_total bigint;
  v_most bigint;
  v_held bigint;
  v_offered bigint;
  v_id bigint;
begin
  if not public.is_admin() then
    raise exception 'réservé aux opérateurs' using errcode = '42501';
  end if;
  if p_kind not in ('sale', 'issue') then
    raise exception 'offre de vente ou d''émission';
  end if;
  select a.user_id into v_account
  from public.investor_accounts a
  join public.companies c on c.profile_id = a.company_profile_id
  where c.id = p_company and a.closed_at is null;
  if v_account is null then
    raise exception 'aucun compte de corporation pour ce titre : créez-le d''abord';
  end if;
  select id into v_session from public.market_sessions where status = 'open';
  if v_session is null then
    raise exception 'aucune séance ouverte';
  end if;
  if coalesce(public.listing_state(p_company), '') <> 'listed' then
    raise exception 'ce titre n''est pas coté, ou sa cotation est suspendue';
  end if;
  if p_price is null or p_price <= 0 or p_price <> round(p_price, 2) then
    raise exception 'prix d''offre positif, au centième près';
  end if;
  v_total := public.listing_shares(p_company);
  if not exists (select 1 from public.share_issues where company_id = p_company) then
    insert into public.share_issues (company_id, account_id, quantity, reason)
    values (p_company, v_account, v_total, 'endowment');
  end if;
  v_most := floor(public.market_param('maxOffer', 0.49) * v_total);
  if p_shares is null or p_shares < 1 or p_shares > v_most then
    raise exception 'offre de 1 titre au plus % (part maximale d''une offre)', v_most;
  end if;
  if p_kind = 'sale' then
    select held into v_held from public.account_shares(v_account, p_company);
    select coalesce(sum(shares_offered), 0) into v_offered
    from public.market_offers where company_id = p_company and status = 'open' and kind = 'sale';
    if p_shares > v_held - v_offered then
      raise exception 'la corporation ne détient que % titres libres', v_held - v_offered;
    end if;
  else
    if exists (select 1 from public.market_offers
               where company_id = p_company and status = 'open' and kind = 'issue') then
      raise exception 'une offre d''émission est déjà ouverte sur ce titre';
    end if;
    if v_total + p_shares > 1000000000000 then
      raise exception 'trop de titres après l''émission';
    end if;
  end if;
  insert into public.market_offers (company_id, account_id, session_id, shares_offered, price, note, kind)
  values (p_company, v_account, v_session, p_shares, p_price, nullif(btrim(p_note), ''), p_kind)
  returning id into v_id;
  return v_id;
end;
$$;

-- 10. Annonce d'un dividende dans la séance ouverte : un par titre et par séance, pour une
-- corporation qui distribue, couvert par ses crédits disponibles.
create function public.declare_dividend(
  p_company bigint, p_per_share numeric, p_note text default null
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_account uuid;
  v_session bigint;
  v_policy text;
  v_shares bigint;
  v_total bigint;
  v_available bigint;
  v_id bigint;
begin
  if not public.is_admin() then
    raise exception 'réservé aux opérateurs' using errcode = '42501';
  end if;
  select a.user_id into v_account
  from public.investor_accounts a
  join public.companies c on c.profile_id = a.company_profile_id
  where c.id = p_company and a.closed_at is null;
  if v_account is null then
    raise exception 'aucun compte de corporation pour ce titre : créez-le d''abord';
  end if;
  perform 1 from public.investor_accounts where user_id = v_account for update;
  select id into v_session from public.market_sessions where status = 'open';
  if v_session is null then
    raise exception 'aucune séance ouverte';
  end if;
  if coalesce(public.listing_state(p_company), '') not in ('listed', 'suspended') then
    raise exception 'ce titre n''est pas coté';
  end if;
  v_policy := public.dividend_policy(p_company);
  if v_policy not in ('distributing', 'other') then
    raise exception 'la politique de la corporation ne prévoit pas de dividende : changez-la d''abord';
  end if;
  if p_per_share is null or p_per_share <= 0 or p_per_share <> round(p_per_share, 2) then
    raise exception 'dividende par titre positif, au centième près';
  end if;
  if exists (select 1 from public.dividends
             where company_id = p_company and session_id = v_session and status = 'declared') then
    raise exception 'un dividende est déjà annoncé sur ce titre pour cette séance';
  end if;
  select coalesce(sum(held), 0), coalesce(sum(floor(held * p_per_share)), 0)
  into v_shares, v_total
  from public.dividend_holders(p_company);
  if v_shares = 0 then
    raise exception 'aucun investisseur ne détient de titres de cette corporation';
  end if;
  if v_total = 0 then
    raise exception 'dividende trop faible : aucun détenteur ne recevrait un crédit';
  end if;
  select available into v_available from public.account_cash(v_account);
  if v_total > v_available then
    raise exception 'ce dividende coûte % crédits ; la corporation n''en a que % de disponibles',
      v_total, v_available;
  end if;
  insert into public.dividends (company_id, account_id, session_id, per_share, shares, total, note)
  values (p_company, v_account, v_session, p_per_share, v_shares, v_total, nullif(btrim(p_note), ''))
  returning id into v_id;
  return v_id;
end;
$$;

-- 11. Retrait d'un dividende annoncé, avant la clôture : ses crédits sont libérés.
create function public.cancel_dividend(p_id bigint, p_reason text default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then
    raise exception 'réservé aux opérateurs' using errcode = '42501';
  end if;
  update public.dividends
  set status = 'cancelled', closed_at = now(),
      reason = coalesce(nullif(btrim(p_reason), ''), 'retiré par la corporation')
  where id = p_id and status = 'declared';
  if not found then
    raise exception 'dividende introuvable ou déjà versé';
  end if;
end;
$$;

-- 12. Clôture : dividendes, puis offres (les émissions créent leurs titres), puis enchère entre
-- joueurs titre par titre, puis report.
-- p_prices : [{ company_id, shares, reference }] (cours KNX par titre, pour départager).
-- p_params : { commission, carry_fee, … } en vigueur.
create or replace function public.close_session(
  p_session bigint, p_report date, p_prices jsonb, p_params jsonb
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_session public.market_sessions;
  v_commission numeric := coalesce((p_params ->> 'commission')::numeric, 0.01);
  v_carry_fee numeric := coalesce((p_params ->> 'carry_fee')::numeric, 0.002);
  d public.dividends;
  o public.market_offers;
  r public.market_orders;
  v_company bigint;
  v_total bigint;
  v_left bigint;
  v_quantity bigint;
  v_amount bigint;
  v_fee bigint;
  v_sum bigint;
  v_free bigint;
  v_corp_fee bigint;
  v_shares bigint;
  v_op bigint;
  v_reference numeric;
  v_candidate numeric;
  v_price numeric;
  v_best_volume bigint;
  v_best_gap bigint;
  v_best_demand bigint;
  v_best_supply bigint;
  v_demand bigint;
  v_supply bigint;
  v_volume bigint;
  v_buy_left bigint;
  v_sell_left bigint;
  v_reason text;
  v_carried bigint[] := '{}';
  v_prices jsonb := '[]'::jsonb;
  v_next bigint;
  c record;
begin
  if not public.is_admin() then
    raise exception 'réservé aux opérateurs' using errcode = '42501';
  end if;
  select * into v_session from public.market_sessions where id = p_session for update;
  if not found or v_session.status <> 'open' then
    raise exception 'séance introuvable ou déjà close';
  end if;
  if p_report < v_session.opened_on then
    raise exception 'relevé de clôture antérieur à l''ouverture de la séance';
  end if;
  if jsonb_typeof(p_prices) <> 'array' then
    raise exception 'cours de référence mal formés';
  end if;
  -- Lets this close record the capital increases of its issue offers.
  perform set_config('knx.closing', 'on', true);

  -- 0. Dividends: paid to the holders before any share changes hands.
  for d in
    select * from public.dividends where session_id = p_session and status = 'declared'
    order by id for update
  loop
    select coalesce(sum(held), 0), coalesce(sum(floor(held * d.per_share)), 0)
    into v_shares, v_total
    from public.dividend_holders(d.company_id);
    -- The dividend's own reservation counts as available to pay it.
    select available + d.total into v_free from public.account_cash(d.account_id);
    if v_total = 0 then
      update public.dividends
      set status = 'cancelled', closed_at = now(), reason = 'plus aucun détenteur à la clôture'
      where id = d.id;
      continue;
    end if;
    if v_total > v_free then
      update public.dividends
      set status = 'cancelled', closed_at = now(),
          reason = 'crédits de la corporation insuffisants à la clôture'
      where id = d.id;
      continue;
    end if;
    insert into public.dividend_payments (dividend_id, account_id, shares, amount)
    select d.id, h.account_id, h.held, floor(h.held * d.per_share)::bigint
    from public.dividend_holders(d.company_id) h
    where floor(h.held * d.per_share) > 0;
    update public.dividends
    set status = 'paid', shares = v_shares, total = v_total, paid_on = p_report, closed_at = now()
    where id = d.id;
  end loop;

  -- A. Offers: every subscriber served, pro rata when the offer is exceeded.
  for o in
    select * from public.market_offers where session_id = p_session and status = 'open'
    order by id for update
  loop
    select coalesce(sum(quantity), 0) into v_total
    from public.market_orders where offer_id = o.id and status = 'open';
    v_left := least(v_total, o.shares_offered);
    v_sum := 0;
    for r in
      select * from public.market_orders where offer_id = o.id and status = 'open'
      order by created_at, id for update
    loop
      if v_total <= o.shares_offered then
        v_quantity := r.quantity;
      else
        v_quantity := floor(r.quantity::numeric * o.shares_offered / v_total);
      end if;
      v_quantity := least(v_quantity, v_left);
      if v_quantity > 0 then
        v_amount := round(v_quantity * o.price)::bigint;
        v_fee := ceil(v_amount * v_commission)::bigint;
        insert into public.market_trades
          (session_id, order_id, offer_id, account_id, company_id, side, quantity, price, amount, commission)
        values (p_session, r.id, o.id, r.account_id, r.company_id, 'buy', v_quantity, o.price, v_amount, v_fee);
        v_sum := v_sum + v_amount;
        v_left := v_left - v_quantity;
      end if;
      update public.market_orders
      set status = case when v_quantity = r.quantity then 'filled' when v_quantity > 0 then 'partial' else 'expired' end,
          filled_quantity = v_quantity, fill_price = case when v_quantity > 0 then o.price end,
          closed_at = now(),
          reason = case when v_quantity < r.quantity then 'offre dépassée : servi au prorata' end
      where id = r.id;
    end loop;
    -- Shares left by the rounding down go to the earliest subscriptions, one each.
    for r in
      select * from public.market_orders
      where offer_id = o.id and status in ('partial', 'expired') and filled_quantity < quantity
      order by created_at, id
    loop
      exit when v_left <= 0;
      v_amount := round(o.price)::bigint;
      v_fee := ceil(v_amount * v_commission)::bigint;
      insert into public.market_trades
        (session_id, order_id, offer_id, account_id, company_id, side, quantity, price, amount, commission)
      values (p_session, r.id, o.id, r.account_id, r.company_id, 'buy', 1, o.price, v_amount, v_fee);
      update public.market_orders
      set filled_quantity = filled_quantity + 1, fill_price = o.price,
          status = case when filled_quantity + 1 = quantity then 'filled' else 'partial' end
      where id = r.id;
      v_sum := v_sum + v_amount;
      v_left := v_left - 1;
    end loop;
    v_quantity := least(v_total, o.shares_offered);
    -- An issue creates the shares it sold, to the corporation, which then sells them.
    if v_quantity > 0 and o.kind = 'issue' then
      insert into public.security_operations (company_id, occurred_on, kind, shares, note)
      values (o.company_id, p_report, 'capital_increase', v_quantity,
              'Offre d''émission n° ' || o.id || coalesce(' — ' || o.note, ''))
      returning id into v_op;
      insert into public.share_issues (company_id, account_id, quantity, reason, operation_id)
      values (o.company_id, o.account_id, v_quantity, 'capital_increase', v_op);
    end if;
    -- The corporation's side: one sale for the whole offer, commission on the proceeds.
    v_corp_fee := 0;
    if v_quantity > 0 then
      v_corp_fee := ceil(v_sum * v_commission)::bigint;
      insert into public.market_trades
        (session_id, order_id, offer_id, account_id, company_id, side, quantity, price, amount, commission)
      values (p_session, null, o.id, o.account_id, o.company_id, 'sell', v_quantity, o.price, v_sum, v_corp_fee);
    end if;
    update public.market_offers
    set status = 'closed', closed_at = now(), allocated = v_quantity, proceeds = v_sum - v_corp_fee
    where id = o.id;
  end loop;

  -- B. Secondary market: one auction per corporation with open orders.
  for c in
    select distinct company_id from public.market_orders
    where session_id = p_session and status = 'open' and offer_id is null
  loop
    v_company := c.company_id;
    select (e ->> 'reference')::numeric into v_reference
    from jsonb_array_elements(p_prices) e
    where (e ->> 'company_id')::bigint = v_company
    limit 1;

    if coalesce(public.listing_state(v_company), '') <> 'listed' then
      update public.market_orders
      set status = 'expired', closed_at = now(), reason = 'titre non coté ou cotation suspendue'
      where session_id = p_session and company_id = v_company and status = 'open' and offer_id is null;
      continue;
    end if;

    -- The price that meets the most shares; then the least imbalance; then the nearest to the
    -- KNX price; then the lower.
    v_price := null;
    v_best_volume := 0;
    v_best_gap := null;
    for v_candidate in
      select distinct limit_price from public.market_orders
      where session_id = p_session and company_id = v_company and status = 'open' and offer_id is null
    loop
      select
        coalesce(sum(case when side = 'buy' and limit_price >= v_candidate then quantity end), 0),
        coalesce(sum(case when side = 'sell' and limit_price <= v_candidate then quantity end), 0)
      into v_demand, v_supply
      from public.market_orders
      where session_id = p_session and company_id = v_company and status = 'open' and offer_id is null;
      v_volume := least(v_demand, v_supply);
      if v_volume > v_best_volume
         or (v_volume = v_best_volume and v_volume > 0 and (
              abs(v_demand - v_supply) < v_best_gap
              or (abs(v_demand - v_supply) = v_best_gap and (
                   abs(v_candidate - coalesce(v_reference, v_candidate))
                     < abs(v_price - coalesce(v_reference, v_price))
                   or (abs(v_candidate - coalesce(v_reference, v_candidate))
                         = abs(v_price - coalesce(v_reference, v_price))
                       and v_candidate < v_price)))))
      then
        v_price := v_candidate;
        v_best_volume := v_volume;
        v_best_gap := abs(v_demand - v_supply);
        v_best_demand := v_demand;
        v_best_supply := v_supply;
      end if;
    end loop;

    if v_best_volume > 0 then
      v_buy_left := v_best_volume;
      v_sell_left := v_best_volume;
      for r in
        select * from public.market_orders
        where session_id = p_session and company_id = v_company and status = 'open' and offer_id is null
          and ((side = 'buy' and limit_price >= v_price) or (side = 'sell' and limit_price <= v_price))
        order by side,
                 case when side = 'buy' then -limit_price else limit_price end,
                 created_at, id
        for update
      loop
        if r.side = 'buy' then
          v_quantity := least(r.quantity, v_buy_left);
          v_buy_left := v_buy_left - v_quantity;
        else
          v_quantity := least(r.quantity, v_sell_left);
          v_sell_left := v_sell_left - v_quantity;
        end if;
        if v_quantity <= 0 then
          continue;
        end if;
        v_amount := round(v_quantity * v_price)::bigint;
        v_fee := ceil(v_amount * v_commission)::bigint;
        if r.side = 'buy' then
          select available + r.reserved into v_free from public.account_cash(r.account_id);
          if v_amount + v_fee > v_free then
            raise exception 'clôture interrompue : l''ordre % ne couvre plus son achat', r.id;
          end if;
        else
          select held into v_free from public.account_shares(r.account_id, v_company);
          if v_free < v_quantity then
            raise exception 'clôture interrompue : l''ordre % ne couvre plus sa vente', r.id;
          end if;
        end if;
        insert into public.market_trades
          (session_id, order_id, account_id, company_id, side, quantity, price, amount, commission)
        values (p_session, r.id, r.account_id, v_company, r.side, v_quantity, v_price, v_amount, v_fee);
        update public.market_orders
        set status = case when v_quantity = r.quantity then 'filled' else 'partial' end,
            filled_quantity = v_quantity, fill_price = v_price, closed_at = now(),
            reason = case when v_quantity < r.quantity then 'contrepartie insuffisante à ce prix' end
        where id = r.id;
      end loop;
      v_prices := v_prices || jsonb_build_object(
        'company_id', v_company,
        'shares', coalesce(public.listing_shares(v_company), 0),
        'reference', v_reference,
        'premium', case when coalesce(v_reference, 0) > 0 then v_price / v_reference - 1 else 0 end,
        'price', v_price,
        'buy', v_price,
        'sell', v_price,
        'demand', v_best_demand,
        'supply', v_best_supply,
        'volume', v_best_volume
      );
    end if;

    -- Orders left open: carried while they have sessions and the fee is covered, else expired.
    for r in
      select * from public.market_orders
      where session_id = p_session and company_id = v_company and status = 'open' and offer_id is null
      order by created_at, id for update
    loop
      v_reason := case when v_best_volume > 0 then 'aucune contrepartie à votre limite au prix de la séance'
                       else 'aucune contrepartie à votre limite' end;
      if r.sessions_left > 1 then
        v_fee := greatest(1, ceil(r.quantity * r.limit_price * v_carry_fee))::bigint;
        select available into v_free from public.account_cash(r.account_id);
        if v_fee <= v_free then
          update public.market_orders
          set sessions_left = sessions_left - 1, fees_paid = fees_paid + v_fee,
              reason = 'reporté : ' || v_reason
          where id = r.id;
          v_carried := v_carried || r.id;
          continue;
        end if;
        v_reason := v_reason || ' ; frais de report non couverts';
      end if;
      update public.market_orders
      set status = 'expired', closed_at = now(), reason = v_reason
      where id = r.id;
    end loop;
  end loop;

  update public.market_sessions
  set status = 'closed', closed_on = p_report, report_date = p_report, prices = v_prices,
      params = p_params, closed_at = now(), closed_by = auth.uid()
  where id = p_session;
  insert into public.market_sessions (opened_on) values (p_report) returning id into v_next;
  update public.market_orders set session_id = v_next where id = any (v_carried);
  return v_next;
end;
$$;

revoke all on function public.dividend_policy from public, anon, authenticated;
revoke all on function public.dividend_holders from public, anon, authenticated;
revoke all on function public.keep_capital_increase from public, anon, authenticated;
revoke all on function public.create_offer from public, anon;
revoke all on function public.declare_dividend from public, anon;
revoke all on function public.cancel_dividend from public, anon;
grant execute on function public.create_offer to authenticated;
grant execute on function public.declare_dividend to authenticated;
grant execute on function public.cancel_dividend to authenticated;

-- =============================================================================
-- 20261126000000_modele_c_successions.sql
-- =============================================================================

-- KNX — modèle C, phase 3 : gel des comptes, successions et saisies.
-- À exécuter après 20261125000000_modele_c_dividendes_capital.sql.
--
-- 1. Gel : à la mort d'un personnage (succession) ou sur saisie de la DAI, l'opérateur gèle le
--    compte. Tout est figé : ses ordres, souscriptions et demandes de retrait sont annulés, plus
--    rien ne s'y passe à l'initiative du titulaire ; une corporation gelée n'ouvre plus d'offre et
--    ses dividendes annoncés sont retirés. Les dividendes continuent d'arriver au compte gelé.
-- 2. Dénouement, au cas par cas, selon la décision RP :
--    · transmission de titres et de crédits à un ou plusieurs comptes (héritiers, ou l'Empire en
--      cas de confiscation), autant de fois que nécessaire ;
--    · vente au marché : KNX place des ordres de vente pour le compte gelé ;
--    · rachat par la corporation de ses propres titres, payé depuis son compte KNX ;
--    · levée du gel (enquête close, titulaire revenu) ou clôture du compte une fois vide.

-- 1. État du compte : gelé ou non, pourquoi.
alter table public.investor_accounts
  add column frozen_at timestamptz,
  add column freeze_reason text check (freeze_reason in ('succession', 'seizure')),
  add column freeze_note text,
  add constraint investor_accounts_freeze_check check ((frozen_at is null) = (freeze_reason is null));

-- Historique des gels, lisible par le titulaire.
create table public.account_freezes (
  id bigint generated always as identity primary key,
  account_id uuid not null references public.investor_accounts (user_id) on delete restrict,
  reason text not null check (reason in ('succession', 'seizure')),
  note text,
  frozen_at timestamptz not null default now(),
  frozen_by uuid default auth.uid() references auth.users (id) on delete set null,
  lifted_at timestamptz,
  lifted_by uuid references auth.users (id) on delete set null,
  -- Comment le gel s'est dénoué : levé, compte clôturé…
  outcome text
);

create index account_freezes_account_idx on public.account_freezes (account_id, frozen_at);

alter table public.account_freezes enable row level security;
create policy "an investor reads their own freezes" on public.account_freezes
  for select to authenticated using (account_id = auth.uid() or public.is_admin());

-- 2. Transmissions d'un compte gelé : des titres d'une corporation, des crédits, ou les deux.
create table public.account_transfers (
  id bigint generated always as identity primary key,
  from_account uuid not null references public.investor_accounts (user_id) on delete restrict,
  to_account uuid not null references public.investor_accounts (user_id) on delete restrict,
  company_id bigint references public.companies (id) on delete restrict,
  quantity bigint check (quantity is null or quantity > 0),
  amount bigint check (amount is null or amount > 0),
  reason text not null check (reason in ('succession', 'confiscation', 'other')),
  note text,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid() references auth.users (id) on delete set null,
  check (from_account <> to_account),
  check ((company_id is null) = (quantity is null)),
  check (quantity is not null or amount is not null)
);

create index account_transfers_from_idx on public.account_transfers (from_account);
create index account_transfers_to_idx on public.account_transfers (to_account);

alter table public.account_transfers enable row level security;
create policy "an investor reads their own transfers" on public.account_transfers
  for select to authenticated
  using (from_account = auth.uid() or to_account = auth.uid() or public.is_admin());

-- Les titres transmis passent par share_issues, les crédits par cash_movements : soldes, titres,
-- dividendes et classement les lisent sans changement.
alter table public.share_issues drop constraint share_issues_reason_check;
alter table public.share_issues add constraint share_issues_reason_check
  check (reason in ('endowment', 'split', 'reverse_split', 'capital_increase', 'transfer'));
alter table public.share_issues
  add column transfer_id bigint references public.account_transfers (id) on delete restrict;
alter table public.cash_movements
  add column transfer_id bigint references public.account_transfers (id) on delete restrict;

-- 3. Rachat par la corporation : une exécution hors séance d'enchère, sans ordre ni offre.
alter table public.market_trades
  add column buyback boolean not null default false;

-- 4. Un compte est-il gelé ?
create function public.account_frozen(p_account uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.investor_accounts where user_id = p_account and frozen_at is not null
  );
$$;

-- 5. Garde-fous : rien ne s'inscrit sur un compte gelé à l'initiative de son titulaire.
--    · ordres et souscriptions : seul l'opérateur en place (ventes au marché d'un compte gelé) ;
--    · annulation d'un ordre : réservée à l'opérateur ;
--    · mouvements de crédits : seules les transmissions ;
--    · offres et dividendes d'une corporation gelée : refusés.
create function public.guard_frozen_order() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if public.account_frozen(new.account_id) and not public.is_admin() then
    if tg_op = 'INSERT' then
      raise exception 'compte gelé : aucun ordre ni souscription jusqu''à la levée du gel';
    end if;
    if new.status = 'cancelled' and old.status = 'open' then
      raise exception 'compte gelé : seul KNX gère ses ordres';
    end if;
  end if;
  return new;
end;
$$;

create trigger market_orders_guard_frozen
  before insert or update on public.market_orders
  for each row execute function public.guard_frozen_order();

create function public.guard_frozen_movement() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.transfer_id is null and public.account_frozen(new.account_id) then
    raise exception 'compte gelé : ni dépôt ni retrait jusqu''à la levée du gel';
  end if;
  return new;
end;
$$;

create trigger cash_movements_guard_frozen
  before insert on public.cash_movements
  for each row execute function public.guard_frozen_movement();

create function public.guard_frozen_corporation() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if public.account_frozen(new.account_id) then
    raise exception 'le compte de cette corporation est gelé';
  end if;
  return new;
end;
$$;

create trigger market_offers_guard_frozen
  before insert on public.market_offers
  for each row execute function public.guard_frozen_corporation();
create trigger dividends_guard_frozen
  before insert on public.dividends
  for each row execute function public.guard_frozen_corporation();

-- 6. Gel d'un compte : tout ce qui attendait est annulé.
create function public.freeze_account(p_account uuid, p_reason text, p_note text default null)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_account public.investor_accounts;
  v_offer bigint;
begin
  if not public.is_admin() then
    raise exception 'réservé aux opérateurs' using errcode = '42501';
  end if;
  if p_reason not in ('succession', 'seizure') then
    raise exception 'motif de gel : succession ou saisie';
  end if;
  select * into v_account from public.investor_accounts where user_id = p_account for update;
  if not found or v_account.closed_at is not null then
    raise exception 'compte introuvable ou clôturé';
  end if;
  if v_account.frozen_at is not null then
    raise exception 'ce compte est déjà gelé';
  end if;
  update public.investor_accounts
  set frozen_at = now(), freeze_reason = p_reason, freeze_note = nullif(btrim(p_note), '')
  where user_id = p_account;
  insert into public.account_freezes (account_id, reason, note)
  values (p_account, p_reason, nullif(btrim(p_note), ''));

  update public.market_orders
  set status = 'cancelled', closed_at = now(), reason = 'compte gelé'
  where account_id = p_account and status = 'open';
  update public.cash_movements
  set status = 'cancelled', settled_at = now(), settled_by = auth.uid()
  where account_id = p_account and kind = 'withdrawal' and status = 'requested';
  -- A corporation's account: its open offers and announced dividends go too.
  for v_offer in
    select id from public.market_offers where account_id = p_account and status = 'open'
  loop
    update public.market_offers set status = 'cancelled', closed_at = now() where id = v_offer;
    update public.market_orders
    set status = 'cancelled', closed_at = now(), reason = 'offre retirée : compte de la corporation gelé'
    where offer_id = v_offer and status = 'open';
  end loop;
  update public.dividends
  set status = 'cancelled', closed_at = now(), reason = 'compte de la corporation gelé'
  where account_id = p_account and status = 'declared';
end;
$$;

-- 7. Levée du gel : le titulaire retrouve la main.
create function public.unfreeze_account(p_account uuid, p_outcome text default null)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then
    raise exception 'réservé aux opérateurs' using errcode = '42501';
  end if;
  update public.investor_accounts
  set frozen_at = null, freeze_reason = null, freeze_note = null
  where user_id = p_account and frozen_at is not null;
  if not found then
    raise exception 'ce compte n''est pas gelé';
  end if;
  update public.account_freezes
  set lifted_at = now(), lifted_by = auth.uid(),
      outcome = coalesce(nullif(btrim(p_outcome), ''), 'gel levé')
  where account_id = p_account and lifted_at is null;
end;
$$;

-- 8. Transmission depuis un compte gelé, vers un compte d'investisseur ouvert et non gelé : des
-- titres libres d'une corporation, des crédits disponibles, ou les deux.
create function public.transfer_holdings(
  p_from uuid, p_to uuid, p_company bigint, p_quantity bigint, p_amount bigint,
  p_reason text, p_note text default null
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_to public.investor_accounts;
  v_held bigint;
  v_reserved bigint;
  v_available bigint;
  v_note text := nullif(btrim(p_note), '');
  v_label text;
  v_id bigint;
begin
  if not public.is_admin() then
    raise exception 'réservé aux opérateurs' using errcode = '42501';
  end if;
  if p_reason not in ('succession', 'confiscation', 'other') then
    raise exception 'motif de transmission inconnu';
  end if;
  perform 1 from public.investor_accounts where user_id = p_from for update;
  if not public.account_frozen(p_from) then
    raise exception 'seul un compte gelé se transmet';
  end if;
  select * into v_to from public.investor_accounts where user_id = p_to for update;
  if not found or v_to.closed_at is not null or v_to.frozen_at is not null then
    raise exception 'compte destinataire introuvable, clôturé ou gelé';
  end if;
  if v_to.company_profile_id is not null then
    raise exception 'un compte de corporation ne reçoit pas de transmission : passez par un rachat';
  end if;
  if p_from = p_to then
    raise exception 'le compte destinataire est le compte gelé';
  end if;
  if (p_company is null) <> (p_quantity is null) then
    raise exception 'des titres se transmettent avec leur corporation et leur nombre';
  end if;
  if p_quantity is null and p_amount is null then
    raise exception 'rien à transmettre';
  end if;
  if p_quantity is not null then
    if p_quantity < 1 then
      raise exception 'nombre de titres invalide';
    end if;
    select held, reserved into v_held, v_reserved from public.account_shares(p_from, p_company);
    if p_quantity > v_held - v_reserved then
      raise exception 'le compte gelé n''a que % titres libres de cette corporation', v_held - v_reserved;
    end if;
  end if;
  if p_amount is not null then
    if p_amount < 1 then
      raise exception 'montant invalide';
    end if;
    select available into v_available from public.account_cash(p_from);
    if p_amount > v_available then
      raise exception 'le compte gelé n''a que % crédits disponibles', v_available;
    end if;
  end if;

  insert into public.account_transfers
    (from_account, to_account, company_id, quantity, amount, reason, note)
  values (p_from, p_to, p_company, p_quantity, p_amount, p_reason, v_note)
  returning id into v_id;
  if p_quantity is not null then
    insert into public.share_issues (company_id, account_id, quantity, reason, transfer_id) values
      (p_company, p_from, -p_quantity, 'transfer', v_id),
      (p_company, p_to, p_quantity, 'transfer', v_id);
  end if;
  if p_amount is not null then
    v_label := case p_reason when 'succession' then 'Succession' when 'confiscation' then 'Confiscation'
                             else 'Transmission' end || coalesce(' — ' || v_note, '');
    insert into public.cash_movements
      (account_id, kind, amount, status, note, settled_at, settled_by, transfer_id) values
      (p_from, 'withdrawal', p_amount, 'done', v_label, now(), auth.uid(), v_id),
      (p_to, 'deposit', p_amount, 'done', v_label, now(), auth.uid(), v_id);
  end if;
  return v_id;
end;
$$;

-- 9. Vente au marché pour un compte gelé : un ordre de vente ordinaire, placé par KNX, servi à
-- la clôture comme les autres.
create function public.sell_for_account(
  p_account uuid, p_company bigint, p_quantity integer, p_limit numeric, p_sessions integer default 1
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_session bigint;
  v_held bigint;
  v_reserved bigint;
  v_id bigint;
begin
  if not public.is_admin() then
    raise exception 'réservé aux opérateurs' using errcode = '42501';
  end if;
  perform 1 from public.investor_accounts where user_id = p_account for update;
  if not public.account_frozen(p_account) then
    raise exception 'KNX ne vend que pour un compte gelé';
  end if;
  if p_quantity is null or p_quantity < 1 then
    raise exception 'nombre de titres invalide';
  end if;
  if p_limit is null or p_limit <= 0 or p_limit <> round(p_limit, 2) then
    raise exception 'prix limite positif, au centième près';
  end if;
  if p_sessions is null or p_sessions not between 1 and 4 then
    raise exception 'durée de vie d''un ordre : de 1 à 4 séances';
  end if;
  select id into v_session from public.market_sessions where status = 'open';
  if v_session is null then
    raise exception 'aucune séance ouverte';
  end if;
  if coalesce(public.listing_state(p_company), '') <> 'listed' then
    raise exception 'ce titre n''est pas coté, ou sa cotation est suspendue';
  end if;
  select held, reserved into v_held, v_reserved from public.account_shares(p_account, p_company);
  if p_quantity > v_held - v_reserved then
    raise exception 'le compte gelé n''a que % titres libres de cette corporation', v_held - v_reserved;
  end if;
  insert into public.market_orders
    (session_id, account_id, company_id, side, quantity, limit_price, reserved, sessions_left, reason)
  values (v_session, p_account, p_company, 'sell', p_quantity, p_limit, 0, p_sessions,
          'vente par KNX pour le compte gelé')
  returning id into v_id;
  return v_id;
end;
$$;

-- 10. Rachat par la corporation de ses titres détenus par un compte gelé, à un prix décidé au cas
-- par cas, payé depuis son compte KNX ; commission en vigueur des deux côtés, comme toute exécution.
create function public.buyback_shares(
  p_account uuid, p_company bigint, p_quantity integer, p_price numeric
) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_corp public.investor_accounts;
  v_session bigint;
  v_held bigint;
  v_reserved bigint;
  v_amount bigint;
  v_fee bigint;
  v_available bigint;
begin
  if not public.is_admin() then
    raise exception 'réservé aux opérateurs' using errcode = '42501';
  end if;
  perform 1 from public.investor_accounts where user_id = p_account for update;
  if not public.account_frozen(p_account) then
    raise exception 'un rachat dénoue le gel d''un compte : ce compte n''est pas gelé';
  end if;
  select a.* into v_corp
  from public.investor_accounts a
  join public.companies c on c.profile_id = a.company_profile_id
  where c.id = p_company and a.closed_at is null
  for update of a;
  if not found then
    raise exception 'aucun compte de corporation pour ce titre';
  end if;
  if v_corp.frozen_at is not null then
    raise exception 'le compte de cette corporation est gelé';
  end if;
  if v_corp.user_id = p_account then
    raise exception 'la corporation ne se rachète pas à elle-même';
  end if;
  select id into v_session from public.market_sessions where status = 'open';
  if v_session is null then
    raise exception 'aucune séance ouverte';
  end if;
  if p_quantity is null or p_quantity < 1 then
    raise exception 'nombre de titres invalide';
  end if;
  if p_price is null or p_price <= 0 or p_price <> round(p_price, 2) then
    raise exception 'prix positif, au centième près';
  end if;
  select held, reserved into v_held, v_reserved from public.account_shares(p_account, p_company);
  if p_quantity > v_held - v_reserved then
    raise exception 'le compte gelé n''a que % titres libres de cette corporation', v_held - v_reserved;
  end if;
  v_amount := round(p_quantity * p_price)::bigint;
  v_fee := ceil(v_amount * public.market_param('commission', 0.01))::bigint;
  select available into v_available from public.account_cash(v_corp.user_id);
  if v_amount + v_fee > v_available then
    raise exception 'ce rachat coûte % crédits ; la corporation n''en a que % de disponibles',
      v_amount + v_fee, v_available;
  end if;
  insert into public.market_trades
    (session_id, order_id, account_id, company_id, side, quantity, price, amount, commission, buyback)
  values
    (v_session, null, v_corp.user_id, p_company, 'buy', p_quantity, p_price, v_amount, v_fee, true),
    (v_session, null, p_account, p_company, 'sell', p_quantity, p_price, v_amount, v_fee, true);
end;
$$;

-- 11. Clôture d'un compte vide : ni titre, ni crédit, ni ordre, ni retrait en attente.
create function public.close_account(p_account uuid, p_outcome text default null) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_account public.investor_accounts;
  v_balance bigint;
  v_pending bigint;
begin
  if not public.is_admin() then
    raise exception 'réservé aux opérateurs' using errcode = '42501';
  end if;
  select * into v_account from public.investor_accounts where user_id = p_account for update;
  if not found or v_account.closed_at is not null then
    raise exception 'compte introuvable ou déjà clôturé';
  end if;
  if exists (
    select 1 from (
      select company_id, quantity from public.share_issues where account_id = p_account
      union all
      select company_id, case side when 'buy' then quantity else -quantity end
      from public.market_trades where account_id = p_account
    ) h
    group by company_id
    having sum(quantity) <> 0
  ) then
    raise exception 'le compte détient encore des titres : transmettez-les ou vendez-les d''abord';
  end if;
  if exists (select 1 from public.market_orders where account_id = p_account and status = 'open') then
    raise exception 'des ordres du compte attendent la séance';
  end if;
  select balance, pending into v_balance, v_pending from public.account_cash(p_account);
  if v_pending <> 0 then
    raise exception 'une demande de retrait attend d''être réglée';
  end if;
  if v_balance <> 0 then
    raise exception 'le compte a encore % crédits : transmettez-les ou versez-les d''abord', v_balance;
  end if;
  update public.investor_accounts
  set closed_at = now(), frozen_at = null, freeze_reason = null, freeze_note = null,
      public_ranking = false
  where user_id = p_account;
  update public.account_freezes
  set lifted_at = now(), lifted_by = auth.uid(),
      outcome = coalesce(nullif(btrim(p_outcome), ''), 'compte clôturé')
  where account_id = p_account and lifted_at is null;
end;
$$;

-- 12. Classement : un compte gelé n'y figure plus.
create or replace function public.public_ranking()
returns table (rank_key text, display_name text, invested bigint, cash bigint, positions jsonb)
language sql stable security definer set search_path = public as $$
  select
    md5(a.user_id::text),
    a.display_name,
    (
      coalesce((select sum(amount) from public.cash_movements
                where account_id = a.user_id and kind = 'deposit' and status = 'done'), 0)
      - coalesce((select sum(amount) from public.cash_movements
                  where account_id = a.user_id and kind = 'withdrawal' and status = 'done'), 0)
    )::bigint,
    (select balance from public.account_cash(a.user_id)),
    coalesce((
      select jsonb_agg(jsonb_build_object('company_id', p.company_id, 'quantity', p.quantity))
      from (
        select company_id, sum(quantity) as quantity from (
          select company_id, quantity from public.share_issues where account_id = a.user_id
          union all
          select company_id, case side when 'buy' then quantity else -quantity end
          from public.market_trades where account_id = a.user_id
        ) h
        group by company_id
        having sum(quantity) > 0
      ) p
    ), '[]'::jsonb)
  from public.investor_accounts a
  where a.public_ranking and a.closed_at is null and a.company_profile_id is null
    and a.frozen_at is null;
$$;

revoke all on function public.account_frozen from public, anon, authenticated;
revoke all on function public.guard_frozen_order from public, anon, authenticated;
revoke all on function public.guard_frozen_movement from public, anon, authenticated;
revoke all on function public.guard_frozen_corporation from public, anon, authenticated;
revoke all on function public.freeze_account from public, anon;
revoke all on function public.unfreeze_account from public, anon;
revoke all on function public.transfer_holdings from public, anon;
revoke all on function public.sell_for_account from public, anon;
revoke all on function public.buyback_shares from public, anon;
revoke all on function public.close_account from public, anon;
grant execute on function public.freeze_account to authenticated;
grant execute on function public.unfreeze_account to authenticated;
grant execute on function public.transfer_holdings to authenticated;
grant execute on function public.sell_for_account to authenticated;
grant execute on function public.buyback_shares to authenticated;
grant execute on function public.close_account to authenticated;

-- =============================================================================
-- 20261127000000_salaires.sql
-- =============================================================================

-- KNX — salaires : chiffres audités ou déclarés du salaire moyen d'une corporation.
-- À exécuter après 20261126000000_modele_c_successions.sql.
--
-- Le jeu prélève les salaires dans la trésorerie chaque jour à minuit ; le DG n'est pas payé.
-- Lire un salaire demande une commande de deck par employé : KNX suppose donc le salaire de
-- référence du secteur (réglages de la valeur KNX), sauf pour une corporation dont l'Agence a
-- audité le salaire, ou dont la direction l'a déclaré. Un chiffre est le salaire moyen d'un
-- salarié payé, en crédits par jour, pour une vie ; il vaut depuis sa date jusqu'au suivant, et
-- le premier couvre aussi les jours d'avant.

create table public.company_wage_figures (
  id bigint generated always as identity primary key,
  company_id bigint not null references public.companies (id) on delete cascade,
  stated_on date not null,
  wage bigint not null check (wage between 0 and 1000000),
  source text not null check (source in ('declared', 'audited')),
  note text,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid() references auth.users (id) on delete set null
);

create index company_wage_figures_company_idx
  on public.company_wage_figures (company_id, stated_on, id);

alter table public.company_wage_figures enable row level security;
create policy "wage figures are public" on public.company_wage_figures
  for select to anon, authenticated using (true);
create policy "admins manage wage figures" on public.company_wage_figures
  for all to authenticated using (public.is_admin()) with check (public.is_admin());
