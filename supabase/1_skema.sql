-- ================================================================
-- Ruang Tes: skema aman. Jalankan sekali di Supabase → SQL Editor.
-- Aman dijalankan ulang. Tidak menyentuh data lama (app_state).
--
-- Prinsip:
--   • Peserta tidak punya akses langsung ke tabel mana pun kecuali
--     profilnya sendiri. Semua lewat fungsi di bawah, yang membuang
--     kunci jawaban dan menghitung skor di server.
--   • Admin membaca dan menulis tabel langsung, dijaga RLS.
--   • Peran admin hanya bisa diberikan dari SQL Editor.
-- ================================================================

create schema if not exists private;
revoke all on schema private from public, anon;
grant usage on schema private to authenticated;

-- ── Tabel ────────────────────────────────────────────────────────
create table if not exists public.profiles (
  id         uuid primary key references auth.users (id) on delete cascade,
  email      text not null unique,
  name       text not null,
  role       text not null default 'peserta' check (role in ('admin', 'peserta')),
  created_at timestamptz not null default now()
);

create table if not exists public.tests (
  code       text primary key check (code ~ '^[A-Z0-9]{4,12}$'),
  data       jsonb not null check (jsonb_typeof(data -> 'sections') = 'array'),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.invites (
  code       text not null references public.tests (code) on delete cascade,
  email      text not null check (email = lower(email)),
  name       text not null,
  invited_at timestamptz not null default now(),
  primary key (code, email)
);
create index if not exists invites_email on public.invites (email);

create table if not exists public.attempts (
  id                 uuid primary key default gen_random_uuid(),
  code               text not null references public.tests (code) on delete cascade,
  user_id            uuid references auth.users (id) on delete set null,
  email              text not null,
  name               text not null,
  started_at         timestamptz not null default now(),
  saved_at           timestamptz not null default now(),
  section_index      int not null default 0,
  section_started_at timestamptz,          -- null = masih di halaman petunjuk
  answers            jsonb not null default '[]'::jsonb,
  violations         int not null default 0,
  late_sec           int not null default 0,  -- keterlambatan terbesar melewati batas waktu bagian
  submitted_at       timestamptz,          -- null = masih dikerjakan
  score              int,
  max_score          int,
  auto_closed        boolean not null default false,
  max_violations     int not null default 3,
  snapshots          jsonb not null default '[]'::jsonb  -- [{ t, path }]
);
create index if not exists attempts_code  on public.attempts (code);
create index if not exists attempts_email on public.attempts (email);
create unique index if not exists attempts_one_running
  on public.attempts (code, user_id) where submitted_at is null;

-- Mode demo (lihat 5_mode_demo.sql). Mati secara bawaan.
create table if not exists private.settings (one boolean primary key default true check (one), demo boolean not null default false);
insert into private.settings default values on conflict do nothing;

-- ── Fungsi internal ──────────────────────────────────────────────
create or replace function private.is_demo() returns boolean
language sql stable security definer set search_path = '' as $$ select coalesce((select demo from private.settings), false) $$;

create or replace function private.is_demo_account(p_email text) returns boolean
language sql stable security definer set search_path = '' as $$
  select private.is_demo() and lower(p_email) in ('admin@ruangtes.id', 'peserta@ruangtes.id') $$;

-- Akun contoh dipakai bersama, jadi email dan kata sandinya tidak boleh diganti pengunjung.
create or replace function private.lock_demo_account() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if private.is_demo_account(old.email) and (new.encrypted_password is distinct from old.encrypted_password or new.email is distinct from old.email
     or new.email_change is distinct from old.email_change) then
    raise exception 'demo_locked';
  end if;
  return new;
end $$;
drop trigger if exists ruangtes_lock_demo on auth.users;
create trigger ruangtes_lock_demo before update on auth.users for each row execute function private.lock_demo_account();

create or replace function private.is_admin() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.profiles where id = (select auth.uid()) and role = 'admin');
$$;

-- Akun baru selalu menjadi peserta, apa pun isi metadata pendaftarannya.
create or replace function private.on_new_user() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.profiles (id, email, name)
  values (new.id, lower(new.email),
          left(coalesce(nullif(btrim(new.raw_user_meta_data ->> 'name'), ''), split_part(new.email, '@', 1)), 120))
  on conflict (id) do nothing;
  return new;
end $$;
drop trigger if exists ruangtes_new_user on auth.users;
create trigger ruangtes_new_user after insert on auth.users
  for each row execute function private.on_new_user();

-- Setelan yang boleh dilihat peserta sebelum mulai (tanpa soal).
create or replace function private.test_info(p_code text, d jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select jsonb_build_object(
    'code', p_code, 'title', d -> 'title', 'date', d -> 'date', 'startAt', d -> 'startAt', 'endAt', d -> 'endAt',
    'snapshotSec', d -> 'snapshotSec', 'maxViolations', d -> 'maxViolations',
    'showScore', d -> 'showScore', 'showTimer', d -> 'showTimer',
    'sections', (select coalesce(jsonb_agg(jsonb_build_object(
        'name', s -> 'name', 'kind', s -> 'kind', 'untimed', s -> 'untimed', 'durationSec', s -> 'durationSec') order by i), '[]'::jsonb)
      from jsonb_array_elements(d -> 'sections') with ordinality x(s, i)));
$$;

-- Isi tes untuk peserta. Kunci dan pembahasan hanya ikut pada bagian contoh soal.
create or replace function private.test_for_taker(p_code text, d jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select private.test_info(p_code, d) || jsonb_build_object('sections',
    (select coalesce(jsonb_agg(
        jsonb_build_object('name', s -> 'name', 'kind', s -> 'kind', 'untimed', s -> 'untimed',
          'durationSec', s -> 'durationSec', 'displayMode', s -> 'displayMode', 'description', s -> 'description')
        || jsonb_build_object('questions', (
          select coalesce(jsonb_agg(
            case when s ->> 'kind' = 'example' then q
                 else q - 'correct' - 'answerKey' - 'explanation' end order by j), '[]'::jsonb)
          from jsonb_array_elements(s -> 'questions') with ordinality y(q, j)))
        order by i), '[]'::jsonb)
     from jsonb_array_elements(d -> 'sections') with ordinality x(s, i)));
$$;

create or replace function private.blank_answers(d jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select coalesce(jsonb_agg((
    select coalesce(jsonb_agg(case q ->> 'type' when 'multi' then '[]'::jsonb when 'essay' then '""'::jsonb else 'null'::jsonb end order by j), '[]'::jsonb)
    from jsonb_array_elements(s -> 'questions') with ordinality y(q, j)) order by i), '[]'::jsonb)
  from jsonb_array_elements(d -> 'sections') with ordinality x(s, i);
$$;

create or replace function private.sorted(a jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select coalesce(jsonb_agg(v order by v), '[]'::jsonb)
  from jsonb_array_elements(case when jsonb_typeof(a) = 'array' then a else '[]'::jsonb end) v;
$$;

create or replace function private.score(d jsonb, a jsonb, out score int, out max_score int)
language plpgsql immutable set search_path = '' as $$
declare s jsonb; q jsonb; g jsonb; si int := -1; qi int; k text; ws constant text := E' \t\n\r';
begin
  score := 0; max_score := 0;
  for s in select value from jsonb_array_elements(d -> 'sections') loop
    si := si + 1; qi := -1;
    if s ->> 'kind' = 'example' then continue; end if;
    for q in select value from jsonb_array_elements(s -> 'questions') loop
      qi := qi + 1; g := a -> si -> qi; k := btrim(coalesce(q ->> 'answerKey', ''), ws);
      if q ->> 'type' in ('single', 'truefalse') then
        max_score := max_score + 1;
        if jsonb_typeof(g) = 'number' and g = q -> 'correct' then score := score + 1; end if;
      elsif q ->> 'type' = 'multi' then
        max_score := max_score + 1;
        if private.sorted(q -> 'correct') <> '[]'::jsonb and private.sorted(g) = private.sorted(q -> 'correct') then score := score + 1; end if;
      elsif q ->> 'type' = 'essay' and k <> '' then
        max_score := max_score + 1;
        if lower(btrim(coalesce(g #>> '{}', ''), ws)) = lower(k) then score := score + 1; end if;
      end if;
    end loop;
  end loop;
end $$;

-- Interpolasi linear pada tabel norma; di luar rentang memakai nilai terdekat.
create or replace function private.iq(d jsonb, p_raw numeric) returns int
language plpgsql immutable set search_path = '' as $$
declare lo record; hi record;
begin
  if coalesce((d ->> 'useIqNorm')::boolean, false) is not true then return null; end if;
    select (r ->> 'raw')::numeric raw, (r ->> 'iq')::numeric iq into lo
      from jsonb_array_elements(coalesce(d -> 'iqNormTable', '[]'::jsonb)) r
      where jsonb_typeof(r -> 'raw') = 'number' and jsonb_typeof(r -> 'iq') = 'number' and (r ->> 'raw')::numeric <= p_raw
      order by 1 desc limit 1;
    select (r ->> 'raw')::numeric raw, (r ->> 'iq')::numeric iq into hi
      from jsonb_array_elements(coalesce(d -> 'iqNormTable', '[]'::jsonb)) r
      where jsonb_typeof(r -> 'raw') = 'number' and jsonb_typeof(r -> 'iq') = 'number' and (r ->> 'raw')::numeric >= p_raw
      order by 1 limit 1;
  if lo.raw is null then return round(hi.iq); end if;
  if hi.raw is null or hi.raw = lo.raw then return round(lo.iq); end if;
  return round(lo.iq + (p_raw - lo.raw) / (hi.raw - lo.raw) * (hi.iq - lo.iq));
end $$;

create or replace function private.now_ms() returns bigint
language sql stable set search_path = '' as $$ select (extract(epoch from clock_timestamp()) * 1000)::bigint $$;

-- Sisa detik bagian yang sedang berjalan; null = tanpa batas atau masih di petunjuk.
create or replace function private.remaining(d jsonb, a public.attempts) returns int
language sql stable set search_path = '' as $$
  select case
    when a.section_started_at is null or coalesce((d -> 'sections' -> a.section_index ->> 'untimed')::boolean, false) then null
    else (d -> 'sections' -> a.section_index ->> 'durationSec')::int
         - floor(extract(epoch from clock_timestamp() - a.section_started_at))::int end;
$$;

create or replace function private.attempt_state(d jsonb, a public.attempts) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object('id', a.id, 'code', a.code, 'sectionIndex', a.section_index, 'intro', a.section_started_at is null,
    'remaining', private.remaining(d, a), 'answers', a.answers, 'violations', a.violations,
    'photos', jsonb_array_length(a.snapshots), 'savedAgoSec', extract(epoch from clock_timestamp() - a.saved_at)::int);
$$;

-- Yang dilihat peserta setelah selesai. Skor mentah tidak pernah dikirim.
create or replace function private.outcome(d jsonb, a public.attempts) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object('violations', a.violations, 'autoClosed', a.auto_closed, 'maxViolations', a.max_violations,
      'photos', jsonb_array_length(a.snapshots), 'showScore', coalesce((d ->> 'showScore')::boolean, false))
    || case when coalesce((d ->> 'showScore')::boolean, false)
       then jsonb_build_object('iq', private.iq(d, a.score),
              'percent', case when a.max_score > 0 then round(a.score * 100.0 / a.max_score)::int end)
       else '{}'::jsonb end;
$$;

create or replace function private.me() returns public.profiles
language plpgsql stable security definer set search_path = '' as $$
declare p public.profiles;
begin
  select * into p from public.profiles where id = (select auth.uid());
  if p.id is null then raise exception 'not_signed_in' using errcode = '42501'; end if;
  return p;
end $$;

-- Simpan jawaban. Bagian yang sudah ditutup tidak bisa diubah lagi, dan bagian tidak bisa mundur.
create or replace function private.apply_save(a public.attempts, d jsonb, p_section int, p_intro boolean, p_answers jsonb, p_violations int)
returns public.attempts
language plpgsql set search_path = '' as $$
declare n int := jsonb_array_length(d -> 'sections'); merged jsonb := a.answers; i int; left_sec int; grace constant int := 20;
begin
  if p_section is null or p_section < 0 or p_section >= n then raise exception 'bad_section'; end if;
  if jsonb_typeof(p_answers) is distinct from 'array' or jsonb_array_length(p_answers) <> n then raise exception 'bad_answers'; end if;
  if pg_column_size(p_answers) > 1000000 then raise exception 'too_large'; end if;

  if p_section >= a.section_index then
    left_sec := private.remaining(d, a);
    for i in a.section_index .. p_section loop
      if jsonb_typeof(p_answers -> i) = 'array'
         and jsonb_array_length(p_answers -> i) = jsonb_array_length(d -> 'sections' -> i -> 'questions') then
        -- Koneksi lambat tidak membuang jawaban, tetapi keterlambatannya dicatat untuk admin.
        if i = a.section_index and left_sec is not null and left_sec < -grace and (p_answers -> i) is distinct from (merged -> i) then
          a.late_sec := greatest(a.late_sec, -left_sec);
        end if;
        merged := jsonb_set(merged, array[i::text], p_answers -> i);
      end if;
    end loop;
    if p_section > a.section_index then
      a.section_index := p_section;
      a.section_started_at := case when p_intro then null else clock_timestamp() end;
    elsif a.section_started_at is null and not coalesce(p_intro, false) then
      a.section_started_at := clock_timestamp();
    end if;
  end if;
  a.answers := merged;
  a.violations := greatest(a.violations, least(coalesce(p_violations, 0), 10000));
  a.saved_at := clock_timestamp();
  return a;
end $$;

-- ── Fungsi untuk peserta ─────────────────────────────────────────
create or replace function public.my_tests() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare me public.profiles := private.me();
begin
  return jsonb_build_object(
    'invited', (select coalesce(jsonb_agg(jsonb_build_object('code', t.code, 'title', t.data -> 'title', 'date', t.data -> 'date',
          'startAt', t.data -> 'startAt', 'endAt', t.data -> 'endAt',
          'done', not private.is_demo_account(me.email) and exists (select 1 from public.attempts a where a.code = t.code and a.email = me.email and a.submitted_at is not null))
          order by i.invited_at desc), '[]'::jsonb)
        from public.invites i join public.tests t using (code) where i.email = me.email),
    'running', (select coalesce(jsonb_agg(private.attempt_state(t.data, a) - 'answers' || jsonb_build_object(
          'title', t.data -> 'title', 'showTimer', t.data -> 'showTimer', 'sections', jsonb_array_length(t.data -> 'sections'))
          order by a.started_at desc), '[]'::jsonb)
        from public.attempts a join public.tests t using (code) where a.user_id = me.id and a.submitted_at is null
          and not (private.is_demo_account(me.email) and a.saved_at < now() - interval '10 minutes')));
end $$;

create or replace function public.open_test(p_code text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare me public.profiles := private.me(); t public.tests;
begin
  select * into t from public.tests where code = upper(btrim(p_code));
  if t.code is null then raise exception 'test_not_found'; end if;
  return private.test_info(t.code, t.data) || jsonb_build_object('now', private.now_ms());
end $$;

-- Mulai, atau lanjutkan pengerjaan yang belum selesai.
create or replace function public.start_attempt(p_code text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me public.profiles := private.me(); t public.tests; a public.attempts; resumed boolean := true;
begin
  select * into t from public.tests where code = upper(btrim(p_code));
  if t.code is null then raise exception 'test_not_found'; end if;
  -- Akun contoh: pengerjaan yang ditinggalkan pengunjung sebelumnya tidak diwariskan ke pengunjung berikutnya.
  if private.is_demo_account(me.email) then
    delete from public.attempts where user_id = me.id and submitted_at is null and saved_at < now() - interval '10 minutes';
  end if;
  select * into a from public.attempts where code = t.code and user_id = me.id and submitted_at is null;
  if a.id is null then
    if private.now_ms() < (t.data ->> 'startAt')::numeric then raise exception 'test_not_open'; end if;
    if private.now_ms() > (t.data ->> 'endAt')::numeric   then raise exception 'test_closed'; end if;
    resumed := false;
    insert into public.attempts (code, user_id, email, name, answers, max_violations, section_started_at)
    values (t.code, me.id, me.email, me.name, private.blank_answers(t.data),
            coalesce((t.data ->> 'maxViolations')::int, 3),
            case when coalesce(t.data -> 'sections' -> 0 ->> 'description', '') <> '' then null else clock_timestamp() end)
    on conflict (code, user_id) where submitted_at is null do nothing
    returning * into a;
    if a.id is null then   -- dua tab menekan Mulai bersamaan
      select * into a from public.attempts where code = t.code and user_id = me.id and submitted_at is null;
      resumed := true;
    end if;
  end if;
  return jsonb_build_object('test', private.test_for_taker(t.code, t.data), 'attempt', private.attempt_state(t.data, a), 'resumed', resumed);
end $$;

create or replace function public.save_attempt(p_id uuid, p_section int, p_intro boolean, p_answers jsonb, p_violations int) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me public.profiles := private.me(); a public.attempts; d jsonb;
begin
  select * into a from public.attempts where id = p_id and user_id = me.id for update;
  if a.id is null then raise exception 'attempt_not_found'; end if;
  if a.submitted_at is not null then return jsonb_build_object('submitted', true); end if;
  select data into d from public.tests where code = a.code;
  a := private.apply_save(a, d, p_section, p_intro, p_answers, p_violations);
  update public.attempts set answers = a.answers, section_index = a.section_index, section_started_at = a.section_started_at,
    violations = a.violations, late_sec = a.late_sec, saved_at = a.saved_at where id = a.id;
  return jsonb_build_object('submitted', false, 'sectionIndex', a.section_index, 'remaining', private.remaining(d, a));
end $$;

-- Aman dipanggil ulang: pengiriman kedua mengembalikan hasil yang sama.
create or replace function public.finish_attempt(p_id uuid, p_section int, p_answers jsonb, p_violations int, p_auto_closed boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me public.profiles := private.me(); a public.attempts; d jsonb; r record;
begin
  select * into a from public.attempts where id = p_id and user_id = me.id for update;
  if a.id is null then raise exception 'attempt_not_found'; end if;
  select data into d from public.tests where code = a.code;
  if a.submitted_at is null then
    a := private.apply_save(a, d, p_section, false, p_answers, p_violations);
    select * into r from private.score(d, a.answers);
    update public.attempts set answers = a.answers, section_index = a.section_index, section_started_at = a.section_started_at,
      violations = a.violations, late_sec = a.late_sec, saved_at = a.saved_at,
      score = r.score, max_score = r.max_score, auto_closed = coalesce(p_auto_closed, false), submitted_at = clock_timestamp()
      where id = a.id returning * into a;
  end if;
  return private.outcome(d, a);
end $$;

-- ── Foto kamera ──────────────────────────────────────────────────
-- Jalur file: {user_id}/{attempt_id}/{nama}.jpg
create or replace function private.may_upload(p_name text) returns boolean
language sql stable security definer set search_path = '' as $$
  -- Mode demo tidak menyimpan foto siapa pun: admin contoh bisa dibuka semua orang.
  select not private.is_demo() and exists (select 1 from public.attempts a
    where a.user_id = (select auth.uid())
      and p_name ~ ('^' || a.user_id || '/' || a.id || '/[0-9]{1,16}\.jpg$')
      and (a.submitted_at is null or a.submitted_at > now() - interval '30 minutes')
      and jsonb_array_length(a.snapshots) < 5000);
$$;

create or replace function public.add_photo(p_id uuid, p_path text, p_taken_ms bigint) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not private.may_upload(p_path) or split_part(p_path, '/', 2) <> p_id::text then raise exception 'photo_rejected'; end if;
  if not exists (select 1 from storage.objects where bucket_id = 'snapshots' and name = p_path) then raise exception 'photo_missing'; end if;
  update public.attempts set snapshots = snapshots || jsonb_build_object('t', p_taken_ms, 'path', p_path)
    where id = p_id and user_id = (select auth.uid()) and not snapshots @> jsonb_build_array(jsonb_build_object('path', p_path));
end $$;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('snapshots', 'snapshots', false, 2097152, array['image/jpeg'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "snapshots upload"       on storage.objects;
drop policy if exists "snapshots admin read"   on storage.objects;
drop policy if exists "snapshots admin delete" on storage.objects;
create policy "snapshots upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'snapshots' and private.may_upload(name));
create policy "snapshots admin read" on storage.objects for select to authenticated
  using (bucket_id = 'snapshots' and (select private.is_admin()) and not (select private.is_demo()));
create policy "snapshots admin delete" on storage.objects for delete to authenticated
  using (bucket_id = 'snapshots' and (select private.is_admin()) and not (select private.is_demo()));

-- ── Fungsi untuk admin ───────────────────────────────────────────
-- Akun siap pakai tanpa email konfirmasi. Kata sandi disimpan sebagai hash bcrypt.
create or replace function private.create_account(p_email text, p_name text, p_password text) returns uuid
language plpgsql security definer set search_path = '' as $$
declare uid uuid := gen_random_uuid();
begin
  insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data,
      created_at, updated_at, confirmation_token, recovery_token, email_change_token_new, email_change)
  values ('00000000-0000-0000-0000-000000000000', uid, 'authenticated', 'authenticated', p_email,
      extensions.crypt(p_password, extensions.gen_salt('bf', 10)), now(), '{"provider":"email","providers":["email"]}',
      jsonb_build_object('name', coalesce(p_name, '')), now(), now(), '', '', '', '');
  insert into auth.identities (id, provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
  values (gen_random_uuid(), uid::text, uid, jsonb_build_object('sub', uid::text, 'email', p_email, 'email_verified', true), 'email', now(), now(), now());
  return uid;
end $$;

create or replace function public.admin_create_user(p_email text, p_name text, p_password text) returns uuid
language plpgsql security definer set search_path = '' as $$
declare e text := lower(btrim(p_email));
begin
  if not private.is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  if e !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'email_address_invalid'; end if;
  if length(coalesce(p_password, '')) < 8 then raise exception 'weak_password'; end if;
  if exists (select 1 from auth.users where lower(email) = e) then raise exception 'email_exists'; end if;
  return private.create_account(e, left(btrim(p_name), 120), p_password);
end $$;

create or replace function public.admin_delete_user(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare p public.profiles;
begin
  if not private.is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  select * into p from public.profiles where id = p_id;
  if p.id is null then return; end if;
  if p.role = 'admin' then raise exception 'cannot_delete_admin'; end if;
  if private.is_demo_account(p.email) then raise exception 'demo_locked'; end if;
  delete from public.invites where email = p.email;
  delete from auth.users where id = p_id;
end $$;

create or replace function public.admin_set_password(p_id uuid, p_password text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  if length(coalesce(p_password, '')) < 8 then raise exception 'weak_password'; end if;
  if (select role from public.profiles where id = p_id) is distinct from 'peserta' then raise exception 'cannot_change_admin'; end if;
  update auth.users set encrypted_password = extensions.crypt(p_password, extensions.gen_salt('bf', 10)), updated_at = now() where id = p_id;
  delete from auth.sessions where user_id = p_id;   -- keluarkan dari semua perangkat
end $$;

-- Semua file foto milik pengerjaan ini, termasuk yang terunggah tetapi belum sempat tercatat.
create or replace function public.admin_photo_paths(p_ids uuid[]) returns text[]
language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  if private.is_demo() then return '{}'; end if;
  return (select coalesce(array_agg(p), '{}') from (
    select name p from storage.objects where bucket_id = 'snapshots' and split_part(name, '/', 2) = any (p_ids::text[])
    union
    select s ->> 'path' from public.attempts a, jsonb_array_elements(a.snapshots) s where a.id = any (p_ids)) x where p is not null);
end $$;

-- Hanya untuk SQL Editor:  select private.make_admin('email@anda.id');
create or replace function private.make_admin(p_email text) returns text
language plpgsql security definer set search_path = '' as $$
begin
  update public.profiles set role = 'admin' where email = lower(btrim(p_email));
  if not found then return 'Akun belum ada. Buat dulu di Authentication → Users → Add user.'; end if;
  return lower(btrim(p_email)) || ' sekarang admin.';
end $$;

-- ── Hak akses ────────────────────────────────────────────────────
alter table public.profiles enable row level security;
alter table public.tests    enable row level security;
alter table public.invites  enable row level security;
alter table public.attempts enable row level security;

revoke all on public.profiles, public.tests, public.invites, public.attempts from anon, authenticated;
grant select on public.profiles to authenticated;
grant select, insert, update, delete on public.tests to authenticated;
grant select, insert, delete on public.invites to authenticated;
grant select, delete on public.attempts to authenticated;

drop policy if exists "own or admin" on public.profiles;
drop policy if exists "admin" on public.tests;
drop policy if exists "admin" on public.invites;
drop policy if exists "admin" on public.attempts;
create policy "own or admin" on public.profiles for select to authenticated using (id = (select auth.uid()) or (select private.is_admin()));
create policy "admin" on public.tests    for all to authenticated using ((select private.is_admin())) with check ((select private.is_admin()));
create policy "admin" on public.invites  for all to authenticated using ((select private.is_admin())) with check ((select private.is_admin()));
create policy "admin" on public.attempts for all to authenticated using ((select private.is_admin())) with check ((select private.is_admin()));

revoke all on all functions in schema private from public, anon, authenticated;
revoke all on all tables in schema private from public, anon, authenticated;
grant execute on function private.is_admin(), private.is_demo(), private.may_upload(text) to authenticated;
revoke all on function public.my_tests(), public.open_test(text), public.start_attempt(text),
  public.save_attempt(uuid, int, boolean, jsonb, int), public.finish_attempt(uuid, int, jsonb, int, boolean),
  public.add_photo(uuid, text, bigint), public.admin_delete_user(uuid), public.admin_set_password(uuid, text), public.admin_photo_paths(uuid[]), public.admin_create_user(text, text, text) from public, anon;
grant execute on function public.my_tests(), public.open_test(text), public.start_attempt(text),
  public.save_attempt(uuid, int, boolean, jsonb, int), public.finish_attempt(uuid, int, jsonb, int, boolean),
  public.add_photo(uuid, text, bigint), public.admin_delete_user(uuid), public.admin_set_password(uuid, text), public.admin_photo_paths(uuid[]), public.admin_create_user(text, text, text) to authenticated;

notify pgrst, 'reload schema';
