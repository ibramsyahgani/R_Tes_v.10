/* Alamat backend (Supabase). Kunci publishable memang boleh terlihat;
   datanya dijaga aturan akses di supabase/1_skema.sql.
   JANGAN pernah menaruh service_role / secret key di sini. */
window.RUANGTES_CONFIG = {
  supabaseUrl:     'https://pbedyiqbesigbhjszylq.supabase.co',
  supabaseAnonKey: 'sb_publishable_8CZaTQ-wIV32J_sXlY_H9A_liPNw0vN',

  /* MODE DEMO: akun contoh yang sengaja dibuka untuk umum. Hanya untuk situs tanpa data asli
     (lihat supabase/5_mode_demo.sql). Hapus bagian ini untuk pemakaian sungguhan. */
  demo: {
    admin:   { email: 'admin@ruangtes.id',   password: 'admin123' },
    peserta: { email: 'peserta@ruangtes.id', password: 'peserta123' },
  },
};
