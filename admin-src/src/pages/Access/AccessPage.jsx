import { useEffect, useState } from 'react'
import { sbGet, sbRpc } from '../../lib/supabase'
import styles from './AccessPage.module.css'

// Superadmin-only. Every write goes through SECURITY DEFINER RPCs
// (supabase/migrations/20261216090000_admin_access_management.sql), which
// re-check superadmin and enforce the revoke/demote guard rules server-side.

const EMPTY_FORM = { name: '', email: '', branchIds: [], isSuperadmin: false }

function errorText(err) {
  return err?.dbMessage || err?.message || 'Something went wrong.'
}

function formatDate(value) {
  if (!value) return '—'
  return new Date(value).toLocaleDateString('en-PH', { year: 'numeric', month: 'short', day: 'numeric' })
}

export default function AccessPage({ currentAdmin }) {
  const [admins,   setAdmins]   = useState([])
  const [branches, setBranches] = useState([])
  const [loading,  setLoading]  = useState(true)
  const [loadErr,  setLoadErr]  = useState('')
  const [form,     setForm]     = useState(EMPTY_FORM)
  const [editing,  setEditing]  = useState(null) // email being edited, or null when adding
  const [saving,   setSaving]   = useState(false)
  const [status,   setStatus]   = useState(null) // { ok: boolean, text }

  const myEmail = (currentAdmin?.email || '').toLowerCase()
  // Mirrors the server guard: a superadmin can't revoke or demote themselves.
  const editingSelf = !!editing && editing.toLowerCase() === myEmail

  // All branches (not just the caller's), so any branch can be granted.
  const fetchAll = () => Promise.all([
    sbRpc('admin_list_access'),
    sbGet('branches', 'select=id,name&order=created_at'),
  ])

  useEffect(() => {
    let cancelled = false
    fetchAll()
      .then(([rows, br]) => {
        if (cancelled) return
        setAdmins(rows ?? [])
        setBranches(br ?? [])
      })
      .catch(err => { if (!cancelled) setLoadErr(errorText(err)) })
      .finally(() => { if (!cancelled) setLoading(false) })
    return () => { cancelled = true }
  }, [])

  // Refresh after grant/revoke: swap the list in place, no "Loading…" flash.
  async function reload() {
    try {
      const [rows, br] = await fetchAll()
      setAdmins(rows ?? [])
      setBranches(br ?? [])
      setLoadErr('')
    } catch (err) {
      setLoadErr(errorText(err))
    }
  }

  function startEdit(admin) {
    setEditing(admin.email)
    setForm({
      name: admin.name ?? '',
      email: admin.email,
      branchIds: admin.branch_ids ?? [],
      isSuperadmin: !!admin.is_superadmin,
    })
    setStatus(null)
  }

  function resetForm() {
    setEditing(null)
    setForm(EMPTY_FORM)
  }

  function toggleBranch(id) {
    setForm(f => ({
      ...f,
      branchIds: f.branchIds.includes(id) ? f.branchIds.filter(b => b !== id) : [...f.branchIds, id],
    }))
  }

  async function save(e) {
    e.preventDefault()
    const email = form.email.trim().toLowerCase()
    const name  = form.name.trim().replace(/\s+/g, ' ')
    if (!email || !name) return
    setSaving(true)
    setStatus(null)
    try {
      await sbRpc('admin_grant_access', {
        p_email: email,
        p_name: name,
        // Every branch ticked is the same as "all branches" — store NULL so new
        // branches are included automatically.
        p_branch_ids: form.branchIds.length && form.branchIds.length < branches.length ? form.branchIds : null,
        p_is_superadmin: form.isSuperadmin,
      })
      setStatus({ ok: true, text: editing ? `Updated access for ${name}.` : `${name} (${email}) can now sign in to the admin dashboard.` })
      resetForm()
      await reload()
    } catch (err) {
      setStatus({ ok: false, text: errorText(err) })
    } finally {
      setSaving(false)
    }
  }

  async function revoke(admin) {
    const who = admin.name ? `${admin.name} (${admin.email})` : admin.email
    if (!window.confirm(`Revoke admin access for ${who}?\n\nTheir dashboard data stops loading right away; they're signed out the next time their session is checked (on reload, or within the hour).`)) return
    setStatus(null)
    try {
      await sbRpc('admin_revoke_access', { p_email: admin.email })
      setStatus({ ok: true, text: `Revoked access for ${who}.` })
      if (editing === admin.email) resetForm()
      await reload()
    } catch (err) {
      setStatus({ ok: false, text: errorText(err) })
    }
  }

  function branchLabel(ids) {
    if (!ids?.length) return 'All branches'
    return ids.map(id => branches.find(b => b.id === id)?.name ?? 'Unknown').join(', ')
  }

  return (
    <div className={styles.page}>
      <h2 className={styles.title}>Admin Access</h2>

      <div className={styles.grid}>
        <form className={styles.card} onSubmit={save}>
          <p className={styles.cardLabel}>{editing ? 'Edit Access' : 'Grant Access'}</p>

          <div className="fg">
            <label className="fl" htmlFor="access-name">Name</label>
            <input
              id="access-name"
              className="fi"
              type="text"
              autoComplete="off"
              maxLength={80}
              placeholder="Juan dela Cruz"
              value={form.name}
              onChange={e => setForm(f => ({ ...f, name: e.target.value }))}
            />
          </div>

          <div className="fg">
            <label className="fl" htmlFor="access-email">Google account email</label>
            <input
              id="access-email"
              className="fi"
              type="email"
              autoComplete="off"
              placeholder="staff@gmail.com"
              value={form.email}
              disabled={!!editing}
              onChange={e => setForm(f => ({ ...f, email: e.target.value }))}
            />
          </div>

          <div className="fg">
            <span className="fl">Branches</span>
            <div className={styles.branchList}>
              {branches.map(b => (
                <label key={b.id} className={styles.check}>
                  <input type="checkbox" checked={form.branchIds.includes(b.id)} onChange={() => toggleBranch(b.id)} />
                  {b.name}
                </label>
              ))}
            </div>
            <p className={styles.hint}>Leave all unticked for access to every branch.</p>
          </div>

          <label className={`${styles.check} ${styles.superCheck}`}>
            <input
              type="checkbox"
              checked={form.isSuperadmin}
              disabled={editingSelf}
              onChange={e => setForm(f => ({ ...f, isSuperadmin: e.target.checked }))}
            />
            Superadmin (can manage admin access)
          </label>
          {editingSelf && (
            <p className={styles.hint}>You can't remove your own superadmin access. Another superadmin can.</p>
          )}

          <div className={styles.actions}>
            <button className="btn-primary" type="submit" disabled={saving || !form.email.trim() || !form.name.trim()}>
              {saving ? 'Saving…' : editing ? 'Save changes' : 'Grant access'}
            </button>
            {editing && (
              <button type="button" className={styles.ghostBtn} onClick={resetForm}>Cancel</button>
            )}
          </div>

          {status && (
            <p className={status.ok ? styles.ok : styles.err} role="status">{status.text}</p>
          )}
        </form>

        <div className={`${styles.card} ${styles.listCard}`}>
          <p className={styles.cardLabel}>Current Admins {admins.length > 0 && `(${admins.length})`}</p>

          {loading && <p className={styles.hint}>Loading…</p>}
          {loadErr && <p className={styles.err}>{loadErr}</p>}

          {!loading && !loadErr && (
            <ul className={styles.list}>
              {admins.map(admin => {
                const isMe = admin.email.toLowerCase() === myEmail
                return (
                  <li key={admin.id ?? admin.email} className={`${styles.row} ${editing === admin.email ? styles.rowEditing : ''}`}>
                    <div className={styles.rowMain}>
                      <div className={styles.rowEmail}>
                        {admin.name || <span className={styles.noName}>No name yet</span>}
                        {admin.is_superadmin && <span className={styles.badge}>Superadmin</span>}
                        {isMe && <span className={styles.youBadge}>You</span>}
                      </div>
                      <div className={styles.rowMeta}>
                        {admin.email} · {branchLabel(admin.branch_ids)}
                        {admin.created_at && <> · added {formatDate(admin.created_at)}</>}
                        {admin.granted_by_email && <> · by {admin.granted_by_email}</>}
                      </div>
                    </div>
                    <div className={styles.rowActions}>
                      <button type="button" className={styles.ghostBtn} onClick={() => startEdit(admin)}>Edit</button>
                      {!isMe && (
                        <button type="button" className={styles.dangerBtn} onClick={() => revoke(admin)}>Revoke</button>
                      )}
                    </div>
                  </li>
                )
              })}
            </ul>
          )}
        </div>
      </div>
    </div>
  )
}
