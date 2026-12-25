-- PERMANEN. Jalankan hanya setelah 3_periksa.sql cocok semua dan situs baru
-- sudah dipakai tanpa masalah. Menghapus data lama, termasuk kata sandi terbuka.
drop table if exists public.app_state;
drop function if exists private.migrate_old_data();
