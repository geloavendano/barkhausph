-- Admin Access: store a display name with each admin.
--
-- Adds admin_users.name and threads it through the Admin Access RPCs from
-- 20261216090000_admin_access_management.sql. Existing rows keep name = NULL
-- until a superadmin edits them.
--
-- admin_grant_access gains a parameter and admin_list_access gains a column, so
-- both are DROPPED and recreated: CREATE OR REPLACE would leave the old grant
-- signature behind as an overload (PostgREST then can't pick one), and cannot
-- change a function's return columns at all.

ALTER TABLE public.admin_users
  ADD COLUMN IF NOT EXISTS name text;

COMMENT ON COLUMN public.admin_users.name IS
  'Display name entered by the superadmin who granted access.';

DROP FUNCTION IF EXISTS public.admin_list_access();
DROP FUNCTION IF EXISTS public.admin_grant_access(text, uuid[], boolean);

-- ── List every admin (superadmin only) ──────────────────────────────────────
CREATE FUNCTION public.admin_list_access()
RETURNS TABLE (
  id               uuid,
  email            text,
  name             text,
  branch_ids       uuid[],
  is_superadmin    boolean,
  created_at       timestamptz,
  granted_by_email text
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT public.is_superadmin() THEN
    RAISE EXCEPTION 'Superadmin access required' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
    SELECT au.id, au.email, au.name, au.branch_ids, au.is_superadmin, au.created_at, au.granted_by_email
      FROM public.admin_users au
     ORDER BY au.is_superadmin DESC, lower(coalesce(au.name, au.email));
END;
$$;

-- ── Grant or update access (superadmin only) ────────────────────────────────
-- Upserts by email. p_branch_ids NULL/empty = all branches.
CREATE FUNCTION public.admin_grant_access(
  p_email         text,
  p_name          text,
  p_branch_ids    uuid[]  DEFAULT NULL,
  p_is_superadmin boolean DEFAULT false
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_email    text := lower(trim(p_email));
  v_name     text := NULLIF(regexp_replace(trim(p_name), '\s+', ' ', 'g'), '');
  v_caller   text := lower(auth.email());
  v_current  boolean;
  v_branches uuid[] := NULLIF(p_branch_ids, '{}'::uuid[]);
BEGIN
  IF NOT public.is_superadmin() THEN
    RAISE EXCEPTION 'Superadmin access required' USING ERRCODE = '42501';
  END IF;
  IF v_email IS NULL OR v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' THEN
    RAISE EXCEPTION 'Enter a valid email address';
  END IF;
  IF v_name IS NULL THEN
    RAISE EXCEPTION 'Enter the admin''s name';
  END IF;
  IF length(v_name) > 80 THEN
    RAISE EXCEPTION 'Name must be 80 characters or fewer';
  END IF;
  IF v_branches IS NOT NULL AND EXISTS (
    SELECT 1 FROM unnest(v_branches) b(id)
     WHERE NOT EXISTS (SELECT 1 FROM public.branches br WHERE br.id = b.id)
  ) THEN
    RAISE EXCEPTION 'Unknown branch in branch list';
  END IF;

  SELECT is_superadmin INTO v_current
    FROM public.admin_users WHERE lower(email) = v_email;

  IF FOUND THEN
    IF v_current AND NOT coalesce(p_is_superadmin, false) THEN
      PERFORM public.assert_admin_access_change(v_email, 'demote');
    END IF;
    UPDATE public.admin_users
       SET email            = v_email,
           name             = v_name,
           branch_ids       = v_branches,
           is_superadmin    = coalesce(p_is_superadmin, false),
           granted_by_email = v_caller
     WHERE lower(email) = v_email;
  ELSE
    INSERT INTO public.admin_users (email, name, branch_ids, is_superadmin, granted_by_email)
    VALUES (v_email, v_name, v_branches, coalesce(p_is_superadmin, false), v_caller);
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_list_access()                                FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_grant_access(text, text, uuid[], boolean)    FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_list_access()                             TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_grant_access(text, text, uuid[], boolean) TO authenticated;

NOTIFY pgrst, 'reload schema';
