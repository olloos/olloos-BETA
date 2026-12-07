// Esempio per sviluppo locale: copia in config.js.
// In produzione config.js viene generato da build.js con le Env Vars di Vercel.
window.OLLOOS_CONFIG = {
  SUPABASE_URL: "https://YOUR-PROJECT-REF.supabase.co",
  SUPABASE_ANON_KEY: "YOUR-SUPABASE-ANON-KEY",
  VAPID_PUBLIC_KEY: "YOUR-VAPID-PUBLIC-KEY"
};
