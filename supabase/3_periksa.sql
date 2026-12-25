-- Bandingkan jumlah data lama dan baru. Kolom "cocok" harus true semua.
with o as (select data d from public.app_state where id = 'main'),
     t as (select upper(key) code, value v from o, jsonb_each(coalesce(d -> 'tests', '{}'::jsonb)))
select 'tes' as data, (select count(*) from t) as lama,
       (select count(*) from public.tests where code in (select code from t)) as baru,
       (select count(*) from t) = (select count(*) from public.tests where code in (select code from t)) as cocok
union all
select 'hasil', (select coalesce(sum(jsonb_array_length(coalesce(v -> 'results', '[]'::jsonb))), 0) from t),
       (select count(*) from public.attempts where submitted_at is not null and code in (select code from t)),
       (select coalesce(sum(jsonb_array_length(coalesce(v -> 'results', '[]'::jsonb))), 0) from t)
         = (select count(*) from public.attempts where submitted_at is not null and code in (select code from t))
union all
select 'akun peserta (tanpa akun contoh)', x.lama, x.baru, x.lama = x.baru from (
  select count(*) lama, count(p.id) baru from o, jsonb_each(coalesce(d -> 'users', '{}'::jsonb)) u(em, v)
    left join public.profiles p on p.email = lower(btrim(em))
    where v ->> 'role' = 'peserta' and lower(btrim(em)) <> 'peserta@ruangtes.id') x
union all
select 'akses publik ke data lama (harus 0)', 0, count(*), count(*) = 0 from pg_policies where schemaname = 'public' and tablename = 'app_state';
