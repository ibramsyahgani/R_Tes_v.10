/* ================================================================
   CLOUD.JS — akses ke Supabase: login, data, dan foto kamera.

   Peserta hanya memanggil fungsi server (rpc), yang membuang kunci
   jawaban dan menghitung skor. Admin membaca/menulis tabel langsung;
   haknya diperiksa di database, bukan di sini.
   ================================================================ */

'use strict';

(function () {
  const cfg  = window.RUANGTES_CONFIG || {};
  const BASE = (cfg.supabaseUrl || '').replace(/\/$/, '');
  const KEY  = cfg.supabaseAnonKey || '';
  const BUCKET = 'snapshots';
  const AUTH_KEY = 'ruangtes_auth';     /* sessionStorage: berakhir saat tab ditutup */

  const MESSAGES = {
    offline:             'Tidak tersambung ke server. Periksa koneksi internet, lalu coba lagi.',
    signed_out:          'Sesi Anda berakhir. Masuk lagi untuk melanjutkan.',
    invalid_credentials: 'Email atau kata sandi tidak cocok.',
    email_not_confirmed: 'Email belum dikonfirmasi. Buka tautan yang dikirim ke email Anda.',
    confirm_email:       'Akun dibuat. Buka tautan konfirmasi yang dikirim ke email Anda, lalu masuk.',
    user_already_exists: 'Email ini sudah terdaftar.',
    email_exists:        'Email ini sudah terdaftar.',
    email_address_invalid: 'Alamat email tidak valid.',
    validation_failed:   'Periksa lagi email dan kata sandi.',
    weak_password:       'Pakai kata sandi minimal 8 karakter.',
    same_password:       'Kata sandi baru harus berbeda dari yang lama.',
    signup_disabled:     'Pendaftaran sedang ditutup. Hubungi penyelenggara.',
    over_request_rate_limit:    'Terlalu banyak percobaan. Tunggu sebentar, lalu coba lagi.',
    over_email_send_rate_limit: 'Terlalu banyak percobaan. Tunggu sebentar, lalu coba lagi.',
    test_not_found:      'Kode voucher tidak ditemukan. Periksa kembali kode yang diberikan.',
    test_not_open:       'Tes ini belum dibuka.',
    test_closed:         'Tes ini sudah ditutup.',
    attempt_not_found:   'Pengerjaan ini tidak ditemukan. Hubungi penyelenggara.',
    demo_locked:         'Akun contoh dipakai bersama, jadi tidak bisa diubah atau dihapus.',
    cannot_delete_admin: 'Akun admin tidak bisa dihapus dari sini.',
  };

  class CloudError extends Error {
    constructor(code, status, detail) { super(detail || code); this.code = code; this.status = status; }
  }
  const message = e => MESSAGES[e?.code] || 'Terjadi kendala di server. Coba lagi sebentar lagi.';

  /* ── Sesi ──────────────────────────────────────────────────── */
  let session = null;
  try { session = JSON.parse(sessionStorage.getItem(AUTH_KEY)); } catch (e) { /* */ }
  function setSession(s) {
    session = s && { access: s.access_token, refresh: s.refresh_token, exp: Date.now() + (s.expires_in || 3600) * 1000, uid: s.user.id };
    try { session ? sessionStorage.setItem(AUTH_KEY, JSON.stringify(session)) : sessionStorage.removeItem(AUTH_KEY); } catch (e) { /* */ }
  }

  async function send(method, path, { body, headers, token, keepalive } = {}) {
    const isBlob = body instanceof Blob;
    let res;
    try {
      res = await fetch(BASE + path, {
        method, keepalive,
        headers: {
          apikey: KEY, ...(token ? { Authorization: `Bearer ${token}` } : {}),
          ...(body && !isBlob ? { 'Content-Type': 'application/json' } : {}), ...headers,
        },
        body: body === undefined ? undefined : isBlob ? body : JSON.stringify(body),
      });
    } catch (e) { throw new CloudError('offline', 0, e.message); }
    const text = await res.text();
    let data = null;
    try { data = text ? JSON.parse(text) : null; } catch (e) { /* bukan JSON */ }
    if (res.ok) return data;
    /* Postgres `raise exception 'x'` datang sebagai { code: 'P0001', message: 'x' } */
    const code = data?.error_code || (data?.code === 'P0001' || MESSAGES[data?.message] ? data.message : data?.code) || data?.error;
    throw new CloudError(res.status >= 500 && !data ? 'offline' : String(code || res.status), res.status, data?.message || data?.msg || text.slice(0, 200));
  }

  let refreshing = null;
  function refresh() {
    return refreshing ??= send('POST', '/auth/v1/token?grant_type=refresh_token', { body: { refresh_token: session.refresh } })
      .then(setSession, e => {
        if (e.code === 'offline' || e.status === 429 || e.status >= 500) throw e;
        setSession(null);
        throw new CloudError('signed_out', 401);
      })
      .finally(() => { refreshing = null; });
  }

  /* Permintaan sebagai pengguna yang masuk. Tanpa await bila token masih berlaku, supaya bisa dipakai saat halaman ditutup. */
  async function authed(method, path, opts = {}) {
    if (!session) throw new CloudError('signed_out', 401);
    if (session.exp - Date.now() < 60000) await refresh();
    try { return await send(method, path, { ...opts, token: session.access }); }
    catch (e) {
      if (e.status !== 401 || opts.keepalive) throw e;
      await refresh();
      return send(method, path, { ...opts, token: session.access });
    }
  }

  const rpc = (name, args = {}, opts = {}) => authed('POST', `/rest/v1/rpc/${name}`, { body: args, ...opts });
  const eq = v => 'eq.' + encodeURIComponent(v);

  async function profile() {
    const rows = await authed('GET', `/rest/v1/profiles?id=${eq(session.uid)}&select=id,email,name,role`);
    if (!rows?.length) { setSession(null); throw new CloudError('signed_out', 401); }
    return rows[0];
  }
  async function signIn(email, password) {
    setSession(await send('POST', '/auth/v1/token?grant_type=password', { body: { email, password } }));
    return profile();
  }
  async function signUp(name, email, password) {
    const s = await send('POST', '/auth/v1/signup', { body: { email, password, data: { name } } });
    if (!s?.access_token) throw new CloudError('confirm_email', 200);
    setSession(s);
    return profile();
  }
  const createUser = (name, email, password) => rpc('admin_create_user', { p_name: name, p_email: email, p_password: password });
  function signOut() {
    const token = session?.access;
    setSession(null);
    if (token) send('POST', '/auth/v1/logout?scope=local', { token }).catch(() => {});
  }

  /* ── Data admin ────────────────────────────────────────────── */
  async function all(table, order) {
    const size = 500, out = [];
    for (let from = 0; ; from += size) {
      const rows = await authed('GET', `/rest/v1/${table}?select=*&order=${order}&limit=${size}&offset=${from}`);
      out.push(...rows);
      if (rows.length < size) return out;
    }
  }
  const ms = ts => ts ? new Date(ts).getTime() : null;

  /* Bentuk yang dipakai layar admin: tests[code] berisi results, invited, dan entries. */
  async function loadAdmin() {
    const [tests, invites, attempts, profiles] = await Promise.all([
      all('tests', 'created_at,code'), all('invites', 'code,email'), all('attempts', 'started_at,id'), all('profiles', 'created_at,id'),
    ]);
    const db = { tests: {}, users: {} };
    tests.forEach(t => { db.tests[t.code] = { ...t.data, code: t.code, results: [], invited: [], entries: [] }; });
    invites.forEach(i => db.tests[i.code]?.invited.push({ email: i.email, name: i.name, invitedAt: ms(i.invited_at) }));
    attempts.forEach(a => {
      const t = db.tests[a.code];
      if (!t) return;
      t.entries.push({ email: a.email, name: a.name, joinedAt: ms(a.started_at) });
      if (a.submitted_at) t.results.push({
        id: a.id, name: a.name, email: a.email, submittedAt: ms(a.submitted_at), score: a.score, maxScore: a.max_score,
        violations: a.violations, autoClosed: a.auto_closed, maxViolations: a.max_violations, lateSec: a.late_sec,
        answers: a.answers, snapshots: a.snapshots,
      });
    });
    Object.values(db.tests).forEach(t => t.results.sort((a, b) => a.submittedAt - b.submittedAt));
    profiles.forEach(p => { db.users[p.email] = { id: p.id, email: p.email, name: p.name, role: p.role }; });
    return db;
  }

  function saveTest(code, test, isNew) {
    const { code: _c, results: _r, invited: _i, entries: _e, ...data } = test;
    return isNew
      ? authed('POST', '/rest/v1/tests', { body: { code, data } })
      : authed('PATCH', `/rest/v1/tests?code=${eq(code)}`, { body: { data, updated_at: new Date().toISOString() } });
  }
  async function deleteTest(t) {
    const rows = await authed('GET', `/rest/v1/attempts?code=${eq(t.code)}&select=id`);   /* termasuk yang belum dikirim */
    await removePhotosOf(rows.map(r => r.id));
    await authed('DELETE', `/rest/v1/tests?code=${eq(t.code)}`);
  }
  async function deleteResults(results) {
    const ids = results.map(r => r.id);
    await removePhotosOf(ids);
    for (let i = 0; i < ids.length; i += 50)
      await authed('DELETE', `/rest/v1/attempts?id=in.(${ids.slice(i, i + 50).join(',')})`);
  }
  const invite   = (code, u) => authed('POST', '/rest/v1/invites?on_conflict=code,email', { body: { code, email: u.email, name: u.name }, headers: { Prefer: 'resolution=ignore-duplicates' } });
  const uninvite = (code, email) => authed('DELETE', `/rest/v1/invites?code=${eq(code)}&email=${eq(email)}`);

  /* ── Foto kamera (bucket privat) ───────────────────────────── */
  async function uploadPhoto(attemptId, blob, t) {
    const path = `${session.uid}/${attemptId}/${t}.jpg`;
    try { await authed('POST', `/storage/v1/object/${BUCKET}/${path}`, { body: blob, headers: { 'Content-Type': 'image/jpeg' } }); }
    catch (e) { if (!/exist|duplicate/i.test(e.message + e.code)) throw e; }   /* percobaan sebelumnya sudah sampai */
    await rpc('add_photo', { p_id: attemptId, p_path: path, p_taken_ms: t });
  }
  /* Tautan sementara, berlaku satu jam. Hanya admin yang bisa membuatnya. */
  async function photoUrls(snapshots) {
    const paths = snapshots.map(s => s.path).filter(Boolean);
    if (!paths.length) return {};
    const rows = await authed('POST', `/storage/v1/object/sign/${BUCKET}`, { body: { expiresIn: 3600, paths } });
    return Object.fromEntries(rows.filter(r => r.signedURL).map(r => [r.path, `${BASE}/storage/v1${r.signedURL}`]));
  }
  async function removePhotosOf(attemptIds) {
    if (!attemptIds.length) return;
    const paths = await rpc('admin_photo_paths', { p_ids: attemptIds });
    for (let i = 0; i < paths.length; i += 500)
      await authed('DELETE', `/storage/v1/object/${BUCKET}`, { body: { prefixes: paths.slice(i, i + 500) } });
  }

  window.Cloud = {
    configured: !!(BASE && KEY),
    demo: cfg.demo || null,
    get signedIn() { return !!session; },
    message, profile, signIn, signUp, signOut, createUser, rpc,
    changePassword: password => authed('PUT', '/auth/v1/user', { body: { password } }),
    loadAdmin, saveTest, deleteTest, deleteResults, invite, uninvite,
    deleteUser:  id => rpc('admin_delete_user', { p_id: id }),
    setPassword: (id, password) => rpc('admin_set_password', { p_id: id, p_password: password }),
    uploadPhoto, photoUrls,
  };
})();
