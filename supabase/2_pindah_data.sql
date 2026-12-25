-- ================================================================
-- Ruang Tes: pindahkan data lama (app_state) ke skema baru.
-- Jalankan SETELAH 1_skema.sql, saat tidak ada tes berlangsung.
--
-- • Akses publik ke data lama langsung ditutup.
-- • Semua peserta mendapat kata sandi baru. Daftarnya muncul SEKALI
--   sebagai hasil query ini: unduh (Export → CSV) sebelum menutupnya.
-- • Akun admin lama dan akun contoh TIDAK dipindahkan, karena siapa
--   pun bisa membuatnya di sistem lama. Buat admin lewat make_admin.
-- • Data lama tidak dihapus. Aman dijalankan ulang: yang sudah
--   pindah dilewati.
-- ================================================================

drop policy if exists "app_state read"   on public.app_state;
drop policy if exists "app_state update" on public.app_state;
revoke all on public.app_state from anon, authenticated;

create or replace function private.migrate_old_data()
returns table (email text, nama text, kata_sandi_baru text)
language plpgsql security definer set search_path = '' as $$
declare
  src jsonb; u record; t record; r record; i record; pw text; d jsonb; ab constant text := 'abcdefghjkmnpqrstuvwxyz23456789';
  demo constant text[] := array['admin@ruangtes.id', 'peserta@ruangtes.id'];
begin
  select data into src from public.app_state where id = 'main';

  -- Akun peserta
  for u in select lower(btrim(key)) em, value v from jsonb_each(coalesce(src -> 'users', '{}'::jsonb)) loop
    if u.em = any (demo) or u.v ->> 'role' is distinct from 'peserta' or u.em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'
       or exists (select 1 from auth.users x where lower(x.email) = u.em) then continue; end if;
    select string_agg(substr(ab, 1 + get_byte(extensions.gen_random_bytes(1), 0) % length(ab), 1), '') into pw from generate_series(1, 12);
    perform private.create_account(u.em, u.v ->> 'name', pw);
    email := u.em; nama := u.v ->> 'name'; kata_sandi_baru := pw;
    return next;
  end loop;

  -- Tes, undangan, dan hasil
  for t in select upper(key) code, value v from jsonb_each(coalesce(src -> 'tests', '{}'::jsonb)) loop
    if exists (select 1 from public.tests x where x.code = t.code) then continue; end if;
    d := t.v - 'results' - 'invited' - 'entries' - 'code';
    if jsonb_typeof(d -> 'startAt') is distinct from 'number' or jsonb_typeof(d -> 'endAt') is distinct from 'number' then
      d := d || jsonb_build_object(
        'startAt', (extract(epoch from (coalesce(d ->> 'date', '2026-01-01') || ' 00:00:00')::timestamp at time zone 'Asia/Jakarta') * 1000)::bigint,
        'endAt',   (extract(epoch from (coalesce(d ->> 'date', '2026-01-01') || ' 23:59:59')::timestamp at time zone 'Asia/Jakarta') * 1000)::bigint);
    end if;
    insert into public.tests (code, data) values (t.code, d);

    for i in select value v from jsonb_array_elements(coalesce(t.v -> 'invited', '[]'::jsonb)) loop
      if coalesce(i.v ->> 'email', '') = '' or lower(i.v ->> 'email') = any (demo) then continue; end if;
      insert into public.invites (code, email, name, invited_at)
      values (t.code, lower(i.v ->> 'email'), coalesce(i.v ->> 'name', i.v ->> 'email'),
              to_timestamp(coalesce((i.v ->> 'invitedAt')::numeric, 0) / 1000))
      on conflict do nothing;
    end loop;

    for r in select value v from jsonb_array_elements(coalesce(t.v -> 'results', '[]'::jsonb)) loop
      insert into public.attempts (code, user_id, email, name, started_at, saved_at, submitted_at, section_index, answers,
          violations, score, max_score, auto_closed, max_violations, snapshots)
      values (t.code, (select p.id from public.profiles p where p.email = lower(r.v ->> 'email')),
        lower(coalesce(r.v ->> 'email', '')), coalesce(r.v ->> 'name', r.v ->> 'email', '(tanpa nama)'),
        to_timestamp((r.v ->> 'submittedAt')::numeric / 1000), to_timestamp((r.v ->> 'submittedAt')::numeric / 1000),
        to_timestamp((r.v ->> 'submittedAt')::numeric / 1000), greatest(jsonb_array_length(d -> 'sections') - 1, 0),
        coalesce(r.v -> 'answers', '[]'::jsonb), coalesce((r.v ->> 'violations')::int, 0),
        coalesce((r.v ->> 'score')::int, 0), coalesce((r.v ->> 'maxScore')::int, 0),
        coalesce((r.v ->> 'autoClosed')::boolean, false), coalesce((r.v ->> 'maxViolations')::int, 3),
        -- URL publik lama menjadi jalur file di bucket privat
        (select coalesce(jsonb_agg(jsonb_build_object('t', s -> 't', 'path', split_part(s ->> 'url', '/object/public/snapshots/', 2))), '[]'::jsonb)
           from jsonb_array_elements(coalesce(r.v -> 'snapshots', '[]'::jsonb)) s
           where s ->> 'url' like '%/object/public/snapshots/%'));
    end loop;
  end loop;
end $$;
revoke all on function private.migrate_old_data() from public, anon, authenticated;

select * from private.migrate_old_data();
