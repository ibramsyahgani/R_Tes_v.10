-- ================================================================
-- Ruang Tes: MODE DEMO. Jalankan setelah 1_skema.sql.
--
-- Akun admin contoh terbuka untuk umum, jadi:
--   • JANGAN jalankan 2_pindah_data.sql dan jangan isi data asli.
--   • Foto kamera tidak disimpan, dan foto lama tidak bisa dibuka.
--   • Isi situs dikembalikan ke keadaan awal setiap malam (02.10 WIB).
-- Data lama (app_state) ditutup dari publik, tetapi tidak dihapus.
--
-- Keluar dari mode demo:
--   update private.settings set demo = false;
--   select cron.unschedule('ruangtes_reset_demo');
--   delete from auth.users where email in ('admin@ruangtes.id', 'peserta@ruangtes.id');
--   delete from public.tests where code = 'DEMO01';
--   dan hapus bagian `demo` di js/config.js.
-- ================================================================

do $$ begin
  if to_regclass('public.app_state') is not null then
    drop policy if exists "app_state read"   on public.app_state;
    drop policy if exists "app_state update" on public.app_state;
    revoke all on public.app_state from anon, authenticated;
  end if;
  -- Data asli tidak boleh bercampur dengan demo.
  if not private.is_demo() and (exists (select 1 from public.tests) or exists (select 1 from public.attempts)
     or exists (select 1 from public.profiles where role = 'peserta')) then
    raise exception 'Sudah ada data di situs ini. Mode demo hanya untuk situs kosong.';
  end if;
end $$;

create or replace function private.reset_demo() returns void
language plpgsql security definer set search_path = '' as $$
declare u uuid; d jsonb; p record; day0 timestamptz := date_trunc('day', now() at time zone 'Asia/Jakarta') at time zone 'Asia/Jakarta';
begin
  if not private.is_demo() then raise exception 'not_demo'; end if;
  delete from public.tests where true;
  delete from auth.users x using public.profiles f where f.id = x.id and f.role = 'peserta' and not private.is_demo_account(f.email);

  if not exists (select 1 from public.profiles where email = 'admin@ruangtes.id') then
    u := private.create_account('admin@ruangtes.id', 'Admin Contoh', 'admin123');
    update public.profiles set role = 'admin' where id = u;
  end if;
  if not exists (select 1 from public.profiles where email = 'peserta@ruangtes.id') then
    perform private.create_account('peserta@ruangtes.id', 'Peserta Contoh', 'peserta123');
  end if;

  d := jsonb_build_object('title', 'Tes Potensi Dasar (contoh)', 'date', to_char(day0 at time zone 'Asia/Jakarta', 'YYYY-MM-DD'),
    'startAt', (extract(epoch from day0) * 1000)::bigint, 'endAt', (extract(epoch from day0 + interval '30 days') * 1000)::bigint,
    'snapshotSec', 120, 'maxViolations', 3, 'showScore', true, 'showTimer', true, 'useIqNorm', false, 'iqNormTable', '[]'::jsonb)
   || $json${"sections":[
    {"id":"s0","name":"Contoh Soal","kind":"example","untimed":true,"durationSec":600,"displayMode":"single",
     "description":"Bagian ini hanya latihan dan tidak dinilai. Pilih satu jawaban, lalu lihat pembahasannya.",
     "questions":[{"type":"single","q":"3, 6, 9, 12, … angka selanjutnya adalah?","opts":[{"text":"13","image":null},{"text":"15","image":null},{"text":"18","image":null},{"text":"24","image":null}],"correct":1,"image":null,"explanation":"Setiap angka bertambah 3, jadi 12 + 3 = 15."}]},
    {"id":"s1","name":"Logika Angka","kind":"test","untimed":false,"durationSec":180,"displayMode":"single","description":"",
     "questions":[
      {"type":"single","q":"2, 4, 8, 16, … angka selanjutnya adalah?","opts":[{"text":"20","image":null},{"text":"24","image":null},{"text":"32","image":null},{"text":"30","image":null}],"correct":2,"image":null},
      {"type":"single","q":"81, 27, 9, 3, … angka selanjutnya adalah?","opts":[{"text":"0","image":null},{"text":"1","image":null},{"text":"2","image":null},{"text":"6","image":null}],"correct":1,"image":null},
      {"type":"truefalse","q":"7 adalah bilangan prima.","correct":0,"image":null}]},
    {"id":"s2","name":"Pemahaman Verbal","kind":"test","untimed":false,"durationSec":300,"displayMode":"single","description":"",
     "questions":[
      {"type":"multi","q":"Manakah yang merupakan sinonim dari \"cermat\"? Pilih semua yang sesuai.","opts":[{"text":"Teliti","image":null},{"text":"Ceroboh","image":null},{"text":"Hati-hati","image":null},{"text":"Terburu-buru","image":null}],"correct":[0,2],"image":null},
      {"type":"scale","q":"Seberapa nyaman Anda bekerja dalam tekanan waktu?","min":1,"max":5,"minLabel":"Sangat tidak nyaman","maxLabel":"Sangat nyaman","image":null},
      {"type":"essay","q":"Ceritakan singkat pengalaman Anda menyelesaikan tugas dengan tenggat waktu ketat.","answerKey":"","image":null}]}
   ]}$json$::jsonb;
  insert into public.tests (code, data) values ('DEMO01', d);
  insert into public.invites (code, email, name) values ('DEMO01', 'peserta@ruangtes.id', 'Peserta Contoh');

  -- Hasil rekaan supaya halaman admin tidak kosong
  for p in select * from (values
      ('Ayu Contoh',   'ayu@contoh.invalid',   5, 0, false, '[[1],[2,1,0],[[0,2],4,"Saya membagi tugas menjadi bagian kecil dan mengerjakan yang tersulit lebih dulu."]]'::jsonb),
      ('Bima Contoh',  'bima@contoh.invalid',  3, 1, false, '[[1],[2,2,0],[[0],3,"Lembur dua hari bersama tim."]]'::jsonb),
      ('Citra Contoh', 'citra@contoh.invalid', 26, 3, true, '[[0],[2,null,1],[[],null,""]]'::jsonb)) v(name, email, hours, viol, closed, ans) loop
    insert into public.attempts (code, email, name, started_at, saved_at, submitted_at, section_index, answers, violations, auto_closed, score, max_score)
    select 'DEMO01', p.email, p.name, now() - make_interval(hours => p.hours, mins => 9), now() - make_interval(hours => p.hours),
           now() - make_interval(hours => p.hours), 2, p.ans, p.viol, p.closed, s.score, s.max_score from private.score(d, p.ans) s;
  end loop;
end $$;
revoke all on function private.reset_demo() from public, anon, authenticated;

update private.settings set demo = true;
select private.reset_demo();

create extension if not exists pg_cron;
select cron.schedule('ruangtes_reset_demo', '10 19 * * *', 'select private.reset_demo()');   -- 19.10 UTC = 02.10 WIB
