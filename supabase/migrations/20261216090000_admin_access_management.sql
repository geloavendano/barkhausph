-- Superadmin-managed admin access.
--
-- Adds admin_users.is_superadmin and three RPCs the admin SPA's "Admin Access"
-- page calls. All writes go through SECURITY DEFINER functions that check the
-- caller is a superadmin, so no new INSERT/UPDATE/DELETE policy is added to
-- admin_users itself (a policy on admin_users that queries admin_users would
-- recurse, and direct table writes would bypass the guard rules below).
--
-- Revoking access DELETES the admin_users row. That is intentional: every RLS
-- policy in this project is `EXISTS (SELECT 1 FROM admin_users WHERE email = ...)`,
-- so a soft-delete flag would leave revoked admins with full data access unless
-- every policy were rewritten. Audit columns (created_by_admin_email, etc.) are
-- snapshots with no FK, so history keeps rendering after a revoke.
--
-- Emails are stored lower-cased: some older policies compare `email = auth.email()`
-- case-sensitively.
--
-- BOOTSTRAP (run once after this migration, with the owner's real Google email):
--   UPDATE public.admin_users SET is_superadmin = true
--    WHERE lower(email) = lower('<owner-google-email>');

ALTER TABLE public.admin_users
  ADD COLUMN IF NOT EXISTS is_superadmin    boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS created_at       timestamptz DEFAULT now(),
  ADD COLUMN IF NOT EXISTS granted_by_email text;

COMMENT ON COLUMN public.admin_users.is_superadmin IS
  'Can grant/revoke admin access from the dashboard Admin Access page.';
COMMENT ON COLUMN public.admin_users.granted_by_email IS
  'Email of the superadmin who last granted or changed this access.';

-- ── Helper: is the caller a superadmin? ─────────────────────────────────────
CREATE OR REPLACE FUNCTION public.is_superadmin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.admin_users
     WHERE lower(email) = lower(auth.email())
       AND is_superadmin
  );
$$;

-- ── Guard rules shared by grant (demotion) and revoke ───────────────────────
-- p_action is 'revoke' (row will be deleted) or 'demote' (is_superadmin true -> false).
-- Raise an exception to block the change; return normally to allow it.
CREATE OR REPLACE FUNCTION public.assert_admin_access_change(p_target_email text, p_action text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_target    text := lower(trim(p_target_email));
  v_caller    text := lower(auth.email());
  v_target_su boolean;
  v_su_count  integer;
BEGIN
  SELECT is_superadmin INTO v_target_su
    FROM public.admin_users WHERE lower(email) = v_target;
  SELECT count(*) INTO v_su_count
    FROM public.admin_users WHERE is_superadmin;

  -- Revoking or demoting a regular admin is always allowed.
  IF NOT coalesce(v_target_su, false) THEN
    RETURN;
  END IF;

  -- Self-removal would drop the caller out of this page mid-session; another
  -- superadmin has to do it.
  IF v_target = v_caller THEN
    RAISE EXCEPTION 'You can''t remove your own superadmin access. Ask another superadmin to do it.';
  END IF;

  -- Never leave the dashboard with nobody who can manage access.
  IF v_su_count <= 1 THEN
    RAISE EXCEPTION 'This is the only superadmin. Make someone else a superadmin first.';
  END IF;
END;
$$;

-- ── List every admin (superadmin only) ──────────────────────────────────────
CREATE OR REPLACE FUNCTION public.admin_list_access()
RETURNS TABLE (
  id               uuid,
  email            text,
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
    SELECT au.id, au.email, au.branch_ids, au.is_superadmin, au.created_at, au.granted_by_email
      FROM public.admin_users au
     ORDER BY au.is_superadmin DESC, lower(au.email);
END;
$$;

-- ── Grant or update access (superadmin only) ────────────────────────────────
-- Upserts by email. p_branch_ids NULL/empty = all branches.
CREATE OR REPLACE FUNCTION public.admin_grant_access(
  p_email         text,
  p_branch_ids    uuid[]  DEFAULT NULL,
  p_is_superadmin boolean DEFAULT false
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_email   text := lower(trim(p_email));
  v_caller  text := lower(auth.email());
  v_current boolean;
  v_branches uuid[] := NULLIF(p_branch_ids, '{}'::uuid[]);
BEGIN
  IF NOT public.is_superadmin() THEN
    RAISE EXCEPTION 'Superadmin access required' USING ERRCODE = '42501';
  END IF;
  IF v_email IS NULL OR v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' THEN
    RAISE EXCEPTION 'Enter a valid email address';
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
           branch_ids       = v_branches,
           is_superadmin    = coalesce(p_is_superadmin, false),
           granted_by_email = v_caller
     WHERE lower(email) = v_email;
  ELSE
    INSERT INTO public.admin_users (email, branch_ids, is_superadmin, granted_by_email)
    VALUES (v_email, v_branches, coalesce(p_is_superadmin, false), v_caller);
  END IF;
END;
$$;

-- ── Revoke access (superadmin only) ─────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.admin_revoke_access(p_email text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_email text := lower(trim(p_email));
BEGIN
  IF NOT public.is_superadmin() THEN
    RAISE EXCEPTION 'Superadmin access required' USING ERRCODE = '42501';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.admin_users WHERE lower(email) = v_email) THEN
    RAISE EXCEPTION 'No admin access found for %', v_email;
  END IF;

  PERFORM public.assert_admin_access_change(v_email, 'revoke');
  DELETE FROM public.admin_users WHERE lower(email) = v_email;
END;
$$;

-- Callable only by signed-in users; each function re-checks superadmin itself.
REVOKE ALL ON FUNCTION public.is_superadmin()                              FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.assert_admin_access_change(text, text)       FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_list_access()                          FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_grant_access(text, uuid[], boolean)    FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_revoke_access(text)                    FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_superadmin()                           TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_list_access()                       TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_grant_access(text, uuid[], boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_revoke_access(text)                 TO authenticated;

NOTIFY pgrst, 'reload schema';
