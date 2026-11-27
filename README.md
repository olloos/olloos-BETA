# OLLOOS — Il tuo salone, i tuoi clienti, zero commissioni

Repository pronto per il deploy su **Vercel** con database e autenticazione su **Supabase**.

## Struttura dei file

- `index.html`: applicazione web OLLOOS (Landing Page, Control Room Salone, Portale Cliente).
- `config.js` / `config.example.js`: configurazione client-side per Supabase (`SUPABASE_URL` e `SUPABASE_ANON_KEY`).
- `build.js`: script eseguito da Vercel in fase di build per generare `config.js` dalle variabili d'ambiente.
- `vercel.json`: regole di build, rewrite per i link privati `/s/:code` e header di sicurezza.
- `supabase/schema.sql`: schema Postgres completo, vincolo anti-sovrapposizione appuntamenti, policy RLS e funzioni RPC.

## Setup rapido (passo dopo passo)

### 1. Carica su GitHub
1. Crea un nuovo repository su GitHub (es. `olloos`).
2. Estrai questo archivio ZIP e carica tutti i file nella root del repository.

### 2. Configura Supabase
1. Apri il tuo progetto su **Supabase** → **SQL Editor**.
2. Incolla ed esegui il contenuto di `supabase/schema.sql`.
3. Vai su **Project Settings → API** e copia:
   - `Project URL` (`SUPABASE_URL`)
   - `anon public` key (`SUPABASE_ANON_KEY`)

### 3. Collega e pubblica su Vercel
1. Su **Vercel**, importa il repository GitHub.
2. In **Settings → Environment Variables**, aggiungi:
   - `SUPABASE_URL` = il tuo Project URL
   - `SUPABASE_ANON_KEY` = la tua anon public key
3. Avvia il **Deploy**: Vercel eseguirà `npm run build` generando `config.js` e pubblicherà il sito.
