# Ruang Tes (R_Tes_v.10)

Platform psikotes daring. Situs statis di Vercel, dengan login, data, dan foto kamera di Supabase.

## Keamanan singkat

- Login memakai Supabase Auth. Kata sandi disimpan sebagai hash.
- Peserta tidak bisa membaca tabel. Fungsi server mengirim soal **tanpa kunci jawaban**, dan skor dihitung di server.
- Server mencatat waktu tiap bagian. Jawaban yang masuk terlambat tetap diterima, tetapi ditandai untuk admin.
- Foto kamera ada di bucket privat. Admin membukanya lewat tautan sementara.
- Peran admin hanya bisa diberikan dari SQL Editor Supabase.
- Deteksi pindah tab berjalan di browser peserta, jadi bisa diakali orang yang paham teknis. Anggap sebagai petunjuk, bukan bukti.

`js/config.js` hanya berisi alamat dan kunci *publishable*, yang memang boleh terlihat. Jangan pernah menaruh *service_role* / *secret key* di repo ini.

## Mode demo

Situs ini sekarang berjalan dalam **mode demo**: akun `admin@ruangtes.id` dan `peserta@ruangtes.id` terbuka untuk umum. Karena itu tidak boleh ada data atau alat tes asli di dalamnya. Foto kamera tidak disimpan, kedua akun terkunci, dan isinya dikembalikan setiap pukul 02.10 WIB.

Untuk memasang mode demo: `1_skema.sql`, lalu `5_mode_demo.sql`. Cara keluar dari mode demo ada di awal berkas itu; setelah keluar, ikuti "Pindah dari versi lama" untuk memakai data asli.

## Memasang dari awal

1. Buat project di https://supabase.com, lalu jalankan `supabase/1_skema.sql` di **SQL Editor**.
2. **Authentication → Users → Add user**: buat akun Anda, centang *Auto Confirm User*.
3. Jadikan admin: `select private.make_admin('email@anda.id');`
4. Isi `js/config.js`, lalu deploy. Admin masuk lewat `/admin`.

Peserta bisa dibuatkan akun oleh admin, atau mendaftar sendiri. Untuk pendaftaran sendiri, atur **Authentication → Sign In / Providers → Email**:

- *Confirm email* aktif: lebih aman, tetapi butuh SMTP sendiri karena email bawaan Supabase sangat dibatasi.
- *Confirm email* mati: langsung bisa masuk, tetapi alamat email tidak terbukti milik pendaftar.
- *Allow new users to sign up* mati: hanya admin yang bisa membuat akun.

## Pindah dari versi lama (`app_state`)

Lakukan saat tidak ada tes berlangsung, berurutan:

1. `supabase/1_skema.sql`
2. `supabase/2_pindah_data.sql`: menutup akses lama, memindahkan data, dan menampilkan kata sandi baru peserta **sekali saja**
3. `supabase/3_periksa.sql`: semua baris harus cocok
4. Buat admin (langkah 2 dan 3 di atas), lalu deploy versi baru
5. Setelah yakin semuanya berjalan: `supabase/4_hapus_data_lama.sql` (permanen)

Project Supabase paket gratis berhenti otomatis bila lama tidak dipakai. Aktifkan lagi dari dasbor Supabase sebelum jadwal tes.
