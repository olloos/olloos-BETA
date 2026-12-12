-- ============================================================================
-- OLLOOS · Schema Postgres + RLS + Funzioni RPC per Supabase
-- ============================================================================

create extension if not exists pgcrypto;
create extension if not exists btree_gist;

-- 0. PROFILI UTENTE (cliente o salone, un solo ruolo per account)
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  role text not null default 'client' check (role in ('client', 'salon')),
  first_name text not null default '',
  last_name text not null default '',
  email text not null default '',
  phone text not null default '',
  business_name text not null default '',
  fixed_phone text not null default '',
  mobile_phone text not null default '',
  vat_number text not null default '',
  avatar_url text,
  -- Verifica del numero tramite OTP SMS (Supabase Auth). Il flag è derivato
  -- da auth.users.phone_confirmed_at: non può essere falsificato dal client.
  phone_verified boolean not null default false,
  phone_verified_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists idx_profiles_role on public.profiles(role);

-- Migrazione idempotente per database già creati.
alter table public.profiles add column if not exists phone_verified boolean not null default false;
alter table public.profiles add column if not exists phone_verified_at timestamptz;

-- 0b. STATO APPLICATIVO REALE PER UTENTE (sync con lo state JS)
create table if not exists public.user_states (
  user_id uuid primary key references auth.users(id) on delete cascade,
  state jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);

-- 1. SALONI
create table if not exists public.salons (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references auth.users(id) on delete cascade,
  code text not null unique,
  name text not null,
  legal_name text not null default '',
  description text not null default '',
  photo_url text,
  street text not null default '',
  city text not null default '',
  zip text not null default '',
  prov text not null default '',
  fixed_phone text not null default '',
  mobile_phone text not null default '',
  email text not null default '',
  website text not null default '',
  instagram text not null default '',
  vat_number text not null default '',
  sdi_pec text not null default '',
  hours_json jsonb not null default '{"morning":{"on":true,"start":"09:00","end":"13:00"},"afternoon":{"on":true,"start":"15:00","end":"19:00"}}'::jsonb,
  closed_weekdays smallint[] not null default '{1}'::smallint[],
  wa_template text not null default 'Ciao {cliente}, ti aspettiamo da {salone}! Il tuo {servizio} è previsto per {data} alle {ora}. Inquadra il QR in reception con la tua dashboard OLLOOS oppure apri: {link} — zero attese, zero commissioni.',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint salons_code_format check (char_length(trim(code)) >= 4)
);

create index if not exists idx_salons_owner on public.salons(owner_id);

-- 2. CHIUSURE SALONE / FERIE ANNUALI
create table if not exists public.salon_closures (
  id uuid primary key default gen_random_uuid(),
  salon_id uuid not null references public.salons(id) on delete cascade,
  label text not null default 'Chiusura',
  start_date date not null,
  end_date date not null,
  is_yearly boolean not null default false,
  created_at timestamptz not null default now(),
  constraint salon_closures_dates_check check (is_yearly or end_date >= start_date)
);

create index if not exists idx_salon_closures_salon on public.salon_closures(salon_id, start_date, end_date);

-- 3. OPERATORI / TEAM
create table if not exists public.operators (
  id uuid primary key default gen_random_uuid(),
  salon_id uuid not null references public.salons(id) on delete cascade,
  name text not null,
  role text not null default '',
  shift_start_min integer not null default 540,
  shift_end_min integer not null default 1080,
  is_active boolean not null default true,
  sort_order integer not null default 0,
  overrides jsonb not null default '[]'::jsonb,
  created_at timestamptz not null default now(),
  constraint operators_shift_check check (
    shift_start_min >= 0 and shift_end_min <= 1440 and shift_end_min > shift_start_min
  )
);

create index if not exists idx_operators_salon on public.operators(salon_id, is_active, sort_order);

-- Disponibilità per singolo giorno dell'operatore (override del turno).
-- Aggiunto in modo idempotente per i database già creati.
alter table public.operators add column if not exists overrides jsonb not null default '[]'::jsonb;

-- 4. FERIE OPERATORI
create table if not exists public.operator_vacations (
  id uuid primary key default gen_random_uuid(),
  operator_id uuid not null references public.operators(id) on delete cascade,
  label text not null default 'Ferie',
  start_date date not null,
  end_date date not null,
  is_yearly boolean not null default false,
  created_at timestamptz not null default now(),
  constraint operator_vacations_dates_check check (is_yearly or end_date >= start_date)
);

create index if not exists idx_operator_vacations_op on public.operator_vacations(operator_id, start_date, end_date);

-- 5. CATALOGO SERVIZI
create table if not exists public.services (
  id uuid primary key default gen_random_uuid(),
  salon_id uuid not null references public.salons(id) on delete cascade,
  name text not null,
  duration_min integer not null,
  price_cents integer not null,
  color_hex text not null default '#2FCB84',
  sort_order integer not null default 0,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  constraint services_dur_check check (duration_min >= 5 and duration_min <= 480),
  constraint services_price_check check (price_cents >= 0)
);

create index if not exists idx_services_salon on public.services(salon_id, is_active, sort_order);

-- 6. CLIENTI
create table if not exists public.clients (
  id uuid primary key default gen_random_uuid(),
  salon_id uuid not null references public.salons(id) on delete cascade,
  user_id uuid references auth.users(id) on delete set null,
  full_name text not null,
  phone text not null default '',
  email text not null default '',
  is_vip boolean not null default false,
  created_at timestamptz not null default now()
);

create index if not exists idx_clients_salon on public.clients(salon_id);
create index if not exists idx_clients_user on public.clients(user_id);
create unique index if not exists uq_clients_salon_user on public.clients(salon_id, user_id) where user_id is not null;

-- 7. COLLEGAMENTI CLIENTE <-> SALONE (SCAN QR / FOTO / CODICE + OTP)
create table if not exists public.salon_connections (
  id uuid primary key default gen_random_uuid(),
  salon_id uuid not null references public.salons(id) on delete cascade,
  client_id uuid not null references public.clients(id) on delete cascade,
  method text not null default 'qr',
  verified_at timestamptz not null default now(),
  constraint salon_connections_method_check check (method in ('qr', 'photo', 'code')),
  constraint uq_salon_client_conn unique (salon_id, client_id)
);

create index if not exists idx_salon_connections_client on public.salon_connections(client_id, salon_id);

-- 8. APPUNTAMENTI
create table if not exists public.appointments (
  id uuid primary key default gen_random_uuid(),
  salon_id uuid not null references public.salons(id) on delete cascade,
  client_id uuid not null references public.clients(id) on delete cascade,
  service_id uuid not null references public.services(id) on delete restrict,
  operator_id uuid not null references public.operators(id) on delete restrict,
  appt_date date not null,
  start_min integer not null,
  duration_min integer not null,
  price_cents integer not null,
  status text not null default 'pending',
  notes text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint appointments_time_check check (start_min >= 0 and duration_min > 0 and start_min + duration_min <= 1440),
  constraint appointments_price_check check (price_cents >= 0),
  constraint appointments_status_check check (
    status in ('pending', 'confirmed', 'inprogress', 'completed', 'archived', 'cancelled')
  ),
  constraint excl_appointments_no_overlap exclude using gist (
    operator_id with =,
    appt_date with =,
    int4range(start_min, start_min + duration_min, '[)') with &&
  ) where (status in ('pending', 'confirmed', 'inprogress'))
);

create index if not exists idx_appointments_salon_date on public.appointments(salon_id, appt_date, start_min);
create index if not exists idx_appointments_client on public.appointments(client_id, appt_date desc);
create index if not exists idx_appointments_operator_date on public.appointments(operator_id, appt_date);

-- 9. MESSAGGI CHAT
create table if not exists public.messages (
  id uuid primary key default gen_random_uuid(),
  salon_id uuid not null references public.salons(id) on delete cascade,
  client_id uuid not null references public.clients(id) on delete cascade,
  sender_role text not null,
  body text not null,
  read_by_salon boolean not null default false,
  read_by_client boolean not null default false,
  created_at timestamptz not null default now(),
  constraint messages_role_check check (sender_role in ('salon', 'client')),
  constraint messages_body_nonempty check (char_length(trim(body)) > 0 and char_length(body) <= 2000)
);

create index if not exists idx_messages_thread on public.messages(salon_id, client_id, created_at);

-- 10. NOTIFICHE
create table if not exists public.notifications (
  id uuid primary key default gen_random_uuid(),
  salon_id uuid not null references public.salons(id) on delete cascade,
  client_id uuid references public.clients(id) on delete cascade,
  icon text not null default '🔔',
  text text not null,
  is_read boolean not null default false,
  created_at timestamptz not null default now()
);

create index if not exists idx_notifications_salon on public.notifications(salon_id, created_at desc);
create index if not exists idx_notifications_client on public.notifications(client_id, created_at desc);

-- TRIGGER UPDATED_AT
create or replace function public.set_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists trg_salons_updated_at on public.salons;
create trigger trg_salons_updated_at before update on public.salons
for each row execute function public.set_updated_at();

drop trigger if exists trg_appointments_updated_at on public.appointments;
create trigger trg_appointments_updated_at before update on public.appointments
for each row execute function public.set_updated_at();

drop trigger if exists trg_profiles_updated_at on public.profiles;
create trigger trg_profiles_updated_at before update on public.profiles
for each row execute function public.set_updated_at();

drop trigger if exists trg_user_states_updated_at on public.user_states;
create trigger trg_user_states_updated_at before update on public.user_states
for each row execute function public.set_updated_at();

-- Crea automaticamente il profilo quando un utente si registra con Supabase Auth.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.profiles (
    id, role, first_name, last_name, email, phone,
    business_name, fixed_phone, mobile_phone, vat_number
  )
  values (
    new.id,
    case
      when coalesce(new.raw_user_meta_data->>'role', 'client') in ('client', 'salon')
        then new.raw_user_meta_data->>'role'
      else 'client'
    end,
    coalesce(new.raw_user_meta_data->>'first_name', ''),
    coalesce(new.raw_user_meta_data->>'last_name', ''),
    coalesce(new.email, ''),
    coalesce(new.raw_user_meta_data->>'phone', ''),
    coalesce(new.raw_user_meta_data->>'business_name', ''),
    coalesce(new.raw_user_meta_data->>'fixed_phone', ''),
    coalesce(new.raw_user_meta_data->>'mobile_phone', ''),
    coalesce(new.raw_user_meta_data->>'vat_number', '')
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
after insert on auth.users
for each row execute function public.handle_new_user();

-- ============================================================================
-- VERIFICA TELEFONO (OTP SMS)
-- phone_verified è sempre derivato da auth.users.phone_confirmed_at.
-- Il client non può attivarlo con un semplice update del profilo.
-- ============================================================================

create or replace function public.enforce_profile_phone_verification()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_phone text;
  v_confirmed timestamptz;
  v_match boolean;
begin
  select coalesce(u.phone, ''), u.phone_confirmed_at
    into v_phone, v_confirmed
  from auth.users u
  where u.id = new.id;

  v_match := v_confirmed is not null
             and v_phone <> ''
             and regexp_replace(v_phone, '\D', '', 'g')
                 = regexp_replace(coalesce(new.phone, ''), '\D', '', 'g');

  if tg_op = 'INSERT' then
    new.phone_verified := v_match;
    new.phone_verified_at := case when v_match then v_confirmed else null end;
  elsif new.phone is distinct from old.phone then
    new.phone_verified := v_match;
    new.phone_verified_at := case when v_match then v_confirmed else null end;
  elsif new.phone_verified is distinct from old.phone_verified then
    if new.phone_verified and not v_match then
      new.phone_verified := false;
      new.phone_verified_at := null;
    elsif new.phone_verified and new.phone_verified_at is null then
      new.phone_verified_at := v_confirmed;
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists trg_enforce_profile_phone_verification on public.profiles;
create trigger trg_enforce_profile_phone_verification
before insert or update on public.profiles
for each row execute function public.enforce_profile_phone_verification();

-- Quando Supabase conferma il numero (verifyOtp phone_change) aggiorna il
-- profilo: il salone vede subito il cliente come verificato con quel numero.
create or replace function public.handle_user_phone_confirmed()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.phone_confirmed_at is not null and coalesce(new.phone, '') <> '' then
    update public.profiles
       set phone = new.phone,
           phone_verified = true,
           phone_verified_at = new.phone_confirmed_at
     where id = new.id;
  elsif old.phone is distinct from new.phone
        or old.phone_confirmed_at is distinct from new.phone_confirmed_at then
    update public.profiles
       set phone_verified = false,
           phone_verified_at = null
     where id = new.id;
  end if;
  return new;
end;
$$;

drop trigger if exists on_auth_user_phone_confirmed on auth.users;
create trigger on_auth_user_phone_confirmed
after update of phone, phone_confirmed_at on auth.users
for each row execute function public.handle_user_phone_confirmed();

-- ============================================================================
-- FUNZIONI HELPER RLS
-- ============================================================================

create or replace function public.is_salon_owner(p_salon_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.salons s
    where s.id = p_salon_id
      and s.owner_id = auth.uid()
  );
$$;

create or replace function public.is_client_owner(p_client_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.clients c
    where c.id = p_client_id
      and c.user_id = auth.uid()
  );
$$;

create or replace function public.is_connected_to_salon(p_salon_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.salon_connections sc
    join public.clients c on c.id = sc.client_id
    where sc.salon_id = p_salon_id
      and c.user_id = auth.uid()
  );
$$;

-- ============================================================================
-- ROW LEVEL SECURITY (RLS)
-- ============================================================================

alter table public.salons enable row level security;
alter table public.salon_closures enable row level security;
alter table public.operators enable row level security;
alter table public.operator_vacations enable row level security;
alter table public.services enable row level security;
alter table public.clients enable row level security;
alter table public.salon_connections enable row level security;
alter table public.appointments enable row level security;
alter table public.messages enable row level security;
alter table public.notifications enable row level security;
alter table public.profiles enable row level security;
alter table public.user_states enable row level security;

-- PROFILES (solo la propria riga)
drop policy if exists profiles_select_own on public.profiles;
create policy profiles_select_own on public.profiles
  for select using (id = auth.uid());

drop policy if exists profiles_insert_own on public.profiles;
create policy profiles_insert_own on public.profiles
  for insert with check (id = auth.uid());

drop policy if exists profiles_update_own on public.profiles;
create policy profiles_update_own on public.profiles
  for update using (id = auth.uid()) with check (id = auth.uid());

-- Il ruolo scelto in registrazione non può essere cambiato dal client.
create or replace function public.prevent_profile_role_change()
returns trigger
language plpgsql
as $$
begin
  if new.role is distinct from old.role then
    raise exception 'Il ruolo del profilo non è modificabile';
  end if;
  return new;
end;
$$;

drop trigger if exists trg_profiles_role_immutable on public.profiles;
create trigger trg_profiles_role_immutable before update on public.profiles
for each row execute function public.prevent_profile_role_change();

-- USER_STATES (stato applicativo reale, solo il proprio utente)
drop policy if exists user_states_all_own on public.user_states;
create policy user_states_all_own on public.user_states
  for all using (user_id = auth.uid()) with check (user_id = auth.uid());

-- SALONS
drop policy if exists salons_select_policy on public.salons;
create policy salons_select_policy on public.salons
  for select using (owner_id = auth.uid() or public.is_connected_to_salon(id));

drop policy if exists salons_insert_policy on public.salons;
create policy salons_insert_policy on public.salons
  for insert with check (owner_id = auth.uid());

drop policy if exists salons_update_policy on public.salons;
create policy salons_update_policy on public.salons
  for update using (owner_id = auth.uid()) with check (owner_id = auth.uid());

drop policy if exists salons_delete_policy on public.salons;
create policy salons_delete_policy on public.salons
  for delete using (owner_id = auth.uid());

-- SALON_CLOSURES
drop policy if exists closures_owner_all on public.salon_closures;
create policy closures_owner_all on public.salon_closures
  for all using (public.is_salon_owner(salon_id)) with check (public.is_salon_owner(salon_id));

drop policy if exists closures_client_select on public.salon_closures;
create policy closures_client_select on public.salon_closures
  for select using (public.is_connected_to_salon(salon_id));

-- OPERATORS
drop policy if exists operators_owner_all on public.operators;
create policy operators_owner_all on public.operators
  for all using (public.is_salon_owner(salon_id)) with check (public.is_salon_owner(salon_id));

drop policy if exists operators_client_select on public.operators;
create policy operators_client_select on public.operators
  for select using (public.is_connected_to_salon(salon_id) and is_active = true);

-- OPERATOR_VACATIONS
drop policy if exists vacations_owner_all on public.operator_vacations;
create policy vacations_owner_all on public.operator_vacations
  for all using (
    exists (
      select 1 from public.operators o
      where o.id = operator_vacations.operator_id
        and public.is_salon_owner(o.salon_id)
    )
  )
  with check (
    exists (
      select 1 from public.operators o
      where o.id = operator_vacations.operator_id
        and public.is_salon_owner(o.salon_id)
    )
  );

drop policy if exists vacations_client_select on public.operator_vacations;
create policy vacations_client_select on public.operator_vacations
  for select using (
    exists (
      select 1 from public.operators o
      where o.id = operator_vacations.operator_id
        and public.is_connected_to_salon(o.salon_id)
    )
  );

-- SERVICES
drop policy if exists services_owner_all on public.services;
create policy services_owner_all on public.services
  for all using (public.is_salon_owner(salon_id)) with check (public.is_salon_owner(salon_id));

drop policy if exists services_client_select on public.services;
create policy services_client_select on public.services
  for select using (public.is_connected_to_salon(salon_id) and is_active = true);

-- CLIENTS
drop policy if exists clients_select_policy on public.clients;
create policy clients_select_policy on public.clients
  for select using (public.is_salon_owner(salon_id) or user_id = auth.uid());

drop policy if exists clients_insert_policy on public.clients;
create policy clients_insert_policy on public.clients
  for insert with check (public.is_salon_owner(salon_id) or user_id = auth.uid());

drop policy if exists clients_update_policy on public.clients;
create policy clients_update_policy on public.clients
  for update using (public.is_salon_owner(salon_id) or user_id = auth.uid())
  with check (public.is_salon_owner(salon_id) or user_id = auth.uid());

drop policy if exists clients_delete_policy on public.clients;
create policy clients_delete_policy on public.clients
  for delete using (public.is_salon_owner(salon_id));

-- SALON_CONNECTIONS
drop policy if exists connections_select_policy on public.salon_connections;
create policy connections_select_policy on public.salon_connections
  for select using (public.is_salon_owner(salon_id) or public.is_client_owner(client_id));

drop policy if exists connections_insert_policy on public.salon_connections;
create policy connections_insert_policy on public.salon_connections
  for insert with check (public.is_client_owner(client_id) or public.is_salon_owner(salon_id));

drop policy if exists connections_delete_policy on public.salon_connections;
create policy connections_delete_policy on public.salon_connections
  for delete using (public.is_client_owner(client_id) or public.is_salon_owner(salon_id));

-- APPOINTMENTS
drop policy if exists appointments_select_policy on public.appointments;
create policy appointments_select_policy on public.appointments
  for select using (public.is_salon_owner(salon_id) or public.is_client_owner(client_id));

drop policy if exists appointments_insert_policy on public.appointments;
create policy appointments_insert_policy on public.appointments
  for insert with check (
    public.is_salon_owner(salon_id)
    or (
      public.is_client_owner(client_id)
      and public.is_connected_to_salon(salon_id)
      and status in ('pending', 'confirmed')
    )
  );

drop policy if exists appointments_update_policy on public.appointments;
create policy appointments_update_policy on public.appointments
  for update using (public.is_salon_owner(salon_id) or public.is_client_owner(client_id))
  with check (public.is_salon_owner(salon_id) or public.is_client_owner(client_id));

drop policy if exists appointments_delete_policy on public.appointments;
create policy appointments_delete_policy on public.appointments
  for delete using (public.is_salon_owner(salon_id));

-- MESSAGES
drop policy if exists messages_select_policy on public.messages;
create policy messages_select_policy on public.messages
  for select using (public.is_salon_owner(salon_id) or public.is_client_owner(client_id));

drop policy if exists messages_insert_policy on public.messages;
create policy messages_insert_policy on public.messages
  for insert with check (
    (public.is_salon_owner(salon_id) and sender_role = 'salon')
    or (
      public.is_client_owner(client_id)
      and public.is_connected_to_salon(salon_id)
      and sender_role = 'client'
    )
  );

drop policy if exists messages_update_policy on public.messages;
create policy messages_update_policy on public.messages
  for update using (public.is_salon_owner(salon_id) or public.is_client_owner(client_id))
  with check (public.is_salon_owner(salon_id) or public.is_client_owner(client_id));

-- NOTIFICATIONS
drop policy if exists notifications_select_policy on public.notifications;
create policy notifications_select_policy on public.notifications
  for select using (
    (public.is_salon_owner(salon_id) and client_id is null)
    or public.is_client_owner(client_id)
  );

drop policy if exists notifications_insert_policy on public.notifications;
create policy notifications_insert_policy on public.notifications
  for insert with check (public.is_salon_owner(salon_id) or public.is_client_owner(client_id));

drop policy if exists notifications_update_policy on public.notifications;
create policy notifications_update_policy on public.notifications
  for update using (
    (public.is_salon_owner(salon_id) and client_id is null)
    or public.is_client_owner(client_id)
  )
  with check (
    (public.is_salon_owner(salon_id) and client_id is null)
    or public.is_client_owner(client_id)
  );

-- ============================================================================
-- FUNZIONI RPC PER PRENOTAZIONE ATOMICA E CODA LIVE
-- ============================================================================

-- Calcolo posizione in coda senza esporre dati sensibili degli altri clienti
create or replace function public.get_my_queue_position(p_appointment_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_appt public.appointments%rowtype;
  v_ahead integer;
begin
  select * into v_appt from public.appointments where id = p_appointment_id;
  if not found then
    return jsonb_build_object('error', 'not_found');
  end if;

  if not (public.is_client_owner(v_appt.client_id) or public.is_salon_owner(v_appt.salon_id)) then
    return jsonb_build_object('error', 'forbidden');
  end if;

  select count(*) into v_ahead
  from public.appointments a
  where a.id <> v_appt.id
    and a.operator_id = v_appt.operator_id
    and a.appt_date = v_appt.appt_date
    and a.start_min < v_appt.start_min
    and a.status in ('confirmed', 'inprogress');

  return jsonb_build_object(
    'ahead_count', v_ahead,
    'total_count', greatest(v_ahead + 1, 2)
  );
end;
$$;

-- ============================================================================
-- SCHEDA SALONE PUBBLICA VIA CODICE (QR / CODICE DIGITATO)
-- Restituisce solo i dati di presentazione: nessun owner_id, VAT o dato
-- interno del salone. Usata dal cliente per aprire la scheda senza OTP.
-- ============================================================================
create or replace function public.get_salon_by_code(p_code text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_salon public.salons%rowtype;
  v_state jsonb;
  v_code text := upper(trim(p_code));
begin
  if p_code is null or trim(p_code) = '' then
    return jsonb_build_object('error', 'missing_code');
  end if;

  -- 1) Salone normalizzato (se la tabella è stata popolata)
  select * into v_salon
  from public.salons
  where upper(trim(code)) = v_code;

  -- 2) Fallback: lo stato reale dell'app, che oggi salva il profilo qui
  --    Solo account con ruolo "salon" e scheda compilata: evita che il codice
  --    casuale generato per i clienti venga scambiato per un salone.
  if not found then
    select us.state into v_state
    from public.user_states us
    join public.profiles p on p.id = us.user_id and p.role = 'salon'
    where upper(trim(us.state->'salon'->>'code')) = v_code
      and coalesce(us.state->>'demo', '') <> 'true'
      and coalesce(us.state->'salon'->>'name', '') <> ''
    limit 1;
    if not found then
      return jsonb_build_object('error', 'not_found');
    end if;
  end if;

  return jsonb_build_object(
    'code', coalesce(v_salon.code, v_state->'salon'->>'code'),
    'name', coalesce(nullif(v_salon.name, ''), nullif(v_state->'salon'->>'name', ''), ''),
    'description', coalesce(nullif(v_salon.description, ''), nullif(v_state->'salon'->>'desc', ''), ''),
    'photo', coalesce(v_salon.photo_url, v_state->'salon'->>'photo'),
    'street', coalesce(nullif(v_salon.street, ''), nullif(v_state->'salon'->>'street', ''), ''),
    'city', coalesce(nullif(v_salon.city, ''), nullif(v_state->'salon'->>'city', ''), ''),
    'zip', coalesce(nullif(v_salon.zip, ''), nullif(v_state->'salon'->>'zip', ''), ''),
    'prov', coalesce(nullif(v_salon.prov, ''), nullif(v_state->'salon'->>'prov', ''), ''),
    'fixed', coalesce(nullif(v_salon.fixed_phone, ''), nullif(v_state->'salon'->>'fixed', ''), ''),
    'mobile', coalesce(nullif(v_salon.mobile_phone, ''), nullif(v_state->'salon'->>'mobile', ''), ''),
    'email', coalesce(nullif(v_salon.email, ''), nullif(v_state->'salon'->>'email', ''), ''),
    'web', coalesce(nullif(v_salon.website, ''), nullif(v_state->'salon'->>'web', ''), ''),
    'insta', coalesce(nullif(v_salon.instagram, ''), nullif(v_state->'salon'->>'insta', ''), ''),
    'socials', coalesce(v_state->'salon'->'socials', '[]'::jsonb),
    'hours', coalesce(
      v_salon.hours_json,
      v_state->'salon'->'hours',
      '{"morning":{"on":true,"start":"09:00","end":"13:00"},"afternoon":{"on":true,"start":"15:00","end":"19:00"}}'::jsonb
    ),
    'closedDays', case
      when v_salon.id is not null then to_jsonb(v_salon.closed_weekdays)
      else coalesce(v_state->'salon'->'closedDays', '[]'::jsonb)
    end,
    'closures', case
      when v_salon.id is not null then coalesce((
        select jsonb_agg(jsonb_build_object(
          'id', c.id::text,
          'label', c.label,
          'from', to_char(c.start_date, 'YYYY-MM-DD'),
          'to', to_char(c.end_date, 'YYYY-MM-DD'),
          'yearly', c.is_yearly
        ) order by c.start_date)
        from public.salon_closures c
        where c.salon_id = v_salon.id
      ), '[]'::jsonb)
      else coalesce(v_state->'salon'->'closures', '[]'::jsonb)
    end,
    'services', case
      when v_salon.id is not null then coalesce((
        select jsonb_agg(jsonb_build_object(
          'id', s.id::text,
          'name', s.name,
          'dur', s.duration_min,
          'price', round(s.price_cents / 100.0, 2),
          'color', s.color_hex
        ) order by s.sort_order, s.name)
        from public.services s
        where s.salon_id = v_salon.id and s.is_active
      ), '[]'::jsonb)
      else coalesce(v_state->'services', '[]'::jsonb)
    end,
    'operators', case
      when v_salon.id is not null then coalesce((
        select jsonb_agg(jsonb_build_object(
          'id', o.id::text,
          'name', o.name,
          'role', o.role,
          'start', round(o.shift_start_min / 60.0, 2),
          'end', round(o.shift_end_min / 60.0, 2),
          'active', o.is_active,
          'overrides', coalesce(o.overrides, '[]'::jsonb),
          'vacations', coalesce((
            select jsonb_agg(jsonb_build_object(
              'id', v.id::text,
              'label', v.label,
              'from', to_char(v.start_date, 'YYYY-MM-DD'),
              'to', to_char(v.end_date, 'YYYY-MM-DD'),
              'yearly', v.is_yearly
            ) order by v.start_date)
            from public.operator_vacations v
            where v.operator_id = o.id
          ), '[]'::jsonb)
        ) order by o.sort_order, o.name)
        from public.operators o
        where o.salon_id = v_salon.id and o.is_active
      ), '[]'::jsonb)
      else coalesce(v_state->'operators', '[]'::jsonb)
    end
  );
end;
$$;

-- ============================================================================
-- GRANT PER I RUOLI anon / authenticated
-- Necessari quando le tabelle vengono create da SQL Editor: le policy RLS
-- non sostituiscono i permessi di tabella a livello di ruolo.
-- ============================================================================

grant usage on schema public to anon, authenticated;

grant select, insert, update, delete on public.profiles to anon, authenticated;
grant select, insert, update, delete on public.user_states to anon, authenticated;
grant select, insert, update, delete on public.salons to anon, authenticated;
grant select, insert, update, delete on public.salon_closures to anon, authenticated;
grant select, insert, update, delete on public.operators to anon, authenticated;
grant select, insert, update, delete on public.operator_vacations to anon, authenticated;
grant select, insert, update, delete on public.services to anon, authenticated;
grant select, insert, update, delete on public.clients to anon, authenticated;
grant select, insert, update, delete on public.salon_connections to anon, authenticated;
grant select, insert, update, delete on public.appointments to anon, authenticated;
grant select, insert, update, delete on public.messages to anon, authenticated;
grant select, insert, update, delete on public.notifications to anon, authenticated;

grant usage, select on all sequences in schema public to anon, authenticated;
grant execute on function public.is_salon_owner(uuid) to anon, authenticated;
grant execute on function public.is_client_owner(uuid) to anon, authenticated;
grant execute on function public.is_connected_to_salon(uuid) to anon, authenticated;
grant execute on function public.get_my_queue_position(uuid) to anon, authenticated;
grant execute on function public.get_salon_by_code(text) to anon, authenticated;

-- ============================================================================
-- DISPONIBILITÀ / OCCUPAZIONE DEL SALONE (SOLO ORARI, NESSUN DATO PERSONALE)
-- Restituisce gli intervalli già occupati (data, ora, operatore, durata) così
-- il calendario del cliente può nascondere gli slot presi anche da ALTRI
-- clienti. Non espone nomi, contatti o note delle prenotazioni.
-- ============================================================================
create or replace function public.get_salon_availability(p_code text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_state jsonb;
  v_services jsonb;
  v_code text := upper(trim(p_code));
begin
  if p_code is null or trim(p_code) = '' then
    return jsonb_build_object('error', 'missing_code');
  end if;

  select us.state into v_state
  from public.user_states us
  join public.profiles p on p.id = us.user_id and p.role = 'salon'
  where upper(trim(us.state->'salon'->>'code')) = v_code
    and coalesce(us.state->>'demo', '') <> 'true'
  limit 1;

  if v_state is null then
    -- Fallback: salone nelle tabelle normalizzate. Gli appuntamenti vivono
    -- nella tabella public.appointments solo se il salone è stato migrato;
    -- in quel caso restituiamo comunque gli intervalli occupati.
    select jsonb_build_object(
      'code', s.code,
      'busy', coalesce((
        select jsonb_agg(jsonb_build_object(
          'id', a.id::text,
          'date', to_char(a.appt_date, 'YYYY-MM-DD'),
          'time', lpad((a.start_min / 60)::text, 2, '0') || ':' || lpad((a.start_min % 60)::text, 2, '0'),
          'operatorId', a.operator_id::text,
          'serviceId', a.service_id::text,
          'status', a.status,
          'dur', a.duration_min
        ))
        from public.appointments a
        where a.salon_id = s.id
          and a.status not in ('archived', 'cancelled')
          and a.appt_date >= (now() at time zone 'Europe/Rome')::date - 1
      ), '[]'::jsonb)
    )
    into v_state
    from public.salons s
    where upper(trim(s.code)) = v_code;

    if v_state is null then
      return jsonb_build_object('error', 'not_found');
    end if;
    return v_state;
  end if;

  v_services := coalesce(v_state->'services', '[]'::jsonb);

  return jsonb_build_object(
    'code', v_code,
    'busy', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', a->>'id',
        'date', a->>'date',
        'time', a->>'time',
        'operatorId', a->>'operatorId',
        'serviceId', a->>'serviceId',
        'status', coalesce(a->>'status', ''),
        'dur', coalesce((
          select greatest(5, coalesce((sv->>'dur')::int, 30))
          from jsonb_array_elements(v_services) sv
          where sv->>'id' = a->>'serviceId'
          limit 1
        ), 30)
      ))
      from jsonb_array_elements(coalesce(v_state->'appointments', '[]'::jsonb)) a
      where coalesce(a->>'status', '') not in ('archived', 'cancelled')
        and coalesce(a->>'date', '') >= to_char(
          (now() at time zone 'Europe/Rome')::date - 1, 'YYYY-MM-DD'
        )
    ), '[]'::jsonb)
  );
end;
$$;

grant execute on function public.get_salon_availability(text) to anon, authenticated;

-- ============================================================================
-- SINCRONIZZAZIONE PRENOTAZIONI CLIENTE <-> SALONE
-- ============================================================================

-- SINCRONIZZAZIONE PRENOTAZIONI CLIENTE -> SALONE
-- Il cliente prenota dal proprio account: l'appuntamento deve comparire
-- anche nella Control Room del salone. Scriviamo nel JSON del salone
-- (stessa struttura usata dall'app) con una UPDATE atomica sulla riga.
-- ============================================================================

create or replace function public.push_appointment_to_salon(
  p_salon_code text,
  p_appointment jsonb,
  p_client jsonb default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_owner uuid;
  v_state jsonb;
  v_id text;
  v_client_id text;
  v_client jsonb;
  v_appt jsonb;
  v_date text;
  v_time text;
  v_photo text;
  v_dur integer;
  v_start integer;
  v_rows integer;
  v_dow integer;
  v_today text;
  v_now_min integer;
  v_hours jsonb;
  v_day jsonb;
  v_salon_bands jsonb;
  v_op jsonb;
  v_ev jsonb;
  v_bands jsonb;
  v_fit boolean;
  v_profile public.profiles%rowtype;
begin
  if v_uid is null then
    return jsonb_build_object('error', 'auth_required');
  end if;
  if p_salon_code is null or trim(p_salon_code) = '' then
    return jsonb_build_object('error', 'missing_code');
  end if;
  if p_appointment is null then
    return jsonb_build_object('error', 'missing_appointment');
  end if;

  -- trova lo stato dell'account salone dal codice pubblico
  select us.user_id, us.state into v_owner, v_state
  from public.user_states us
  join public.profiles p on p.id = us.user_id and p.role = 'salon'
  where upper(trim(us.state->'salon'->>'code')) = upper(trim(p_salon_code))
    and coalesce(us.state->>'demo', '') <> 'true'
  limit 1;

  if v_owner is null then
    return jsonb_build_object('error', 'not_found');
  end if;
  if v_owner = v_uid then
    return jsonb_build_object('error', 'own_salon');
  end if;

  v_id := left(coalesce(p_appointment->>'id', ''), 64);
  v_date := left(coalesce(p_appointment->>'date', ''), 10);
  v_time := left(coalesce(p_appointment->>'time', ''), 5);
  if v_id = '' then
    return jsonb_build_object('error', 'missing_id');
  end if;
  if v_date !~ '^\d{4}-\d{2}-\d{2}$' or v_time !~ '^\d{2}:\d{2}$' then
    return jsonb_build_object('error', 'invalid_slot');
  end if;

  -- servizio e operatore devono esistere davvero nel salone
  if not exists (
    select 1 from jsonb_array_elements(coalesce(v_state->'services', '[]'::jsonb)) s
    where s->>'id' = p_appointment->>'serviceId'
  ) then
    return jsonb_build_object('error', 'invalid_service');
  end if;
  if not exists (
    select 1 from jsonb_array_elements(coalesce(v_state->'operators', '[]'::jsonb)) o
    where o->>'id' = p_appointment->>'operatorId'
  ) then
    return jsonb_build_object('error', 'invalid_operator');
  end if;

  -- idempotenza: stessa prenotazione inviata due volte
  if coalesce(v_state->'appointments', '[]'::jsonb) @> jsonb_build_array(jsonb_build_object('id', v_id)) then
    return jsonb_build_object('ok', true, 'duplicate', true);
  end if;

  -- durata richiesta e minuti di inizio (per il controllo sovrapposizioni)
  select greatest(5, coalesce(max((s->>'dur')::int), 30)) into v_dur
  from jsonb_array_elements(coalesce(v_state->'services', '[]'::jsonb)) s
  where s->>'id' = p_appointment->>'serviceId';
  v_dur := coalesce(v_dur, 30);
  v_start := split_part(v_time, ':', 1)::int * 60 + split_part(v_time, ':', 2)::int;

  -- ==========================================================================
  -- VALIDAZIONE LATO SERVER
  -- Il client genera solo slot validi, ma questa funzione è pubblica: senza
  -- questi controlli una chiamata diretta potrebbe prenotare fuori orario,
  -- in un giorno chiuso, durante le ferie o fuori dal turno dell'operatore.
  -- ==========================================================================
  begin
    perform v_date::date;
  exception when others then
    return jsonb_build_object('error', 'invalid_slot');
  end;

  if split_part(v_time, ':', 1)::int not between 0 and 23
     or split_part(v_time, ':', 2)::int not between 0 and 59
     or v_start + v_dur > 1440 then
    return jsonb_build_object('error', 'invalid_slot');
  end if;

  v_dow := extract(dow from v_date::date)::int;
  v_today := to_char((now() at time zone 'Europe/Rome')::date, 'YYYY-MM-DD');

  -- niente prenotazioni nel passato
  if v_date < v_today then
    return jsonb_build_object('error', 'date_past');
  end if;

  -- giorno di chiusura settimanale esplicito
  if exists (
    select 1
    from jsonb_array_elements_text(coalesce(v_state->'salon'->'closedDays', '[]'::jsonb)) cd
    where cd ~ '^\d{1,2}$' and cd::int = v_dow
  ) then
    return jsonb_build_object('error', 'closed_day');
  end if;

  -- orari del giorno: nuovo formato per giorno, fallback al vecchio formato
  v_hours := coalesce(v_state->'salon'->'hours', '{}'::jsonb);
  v_day := v_hours->'days'->(v_dow::text);
  if v_day is null or jsonb_typeof(v_day) <> 'object' then
    v_day := jsonb_build_object('morning', v_hours->'morning', 'afternoon', v_hours->'afternoon');
  end if;

  select coalesce(jsonb_agg(jsonb_build_array(z.s, z.e)), '[]'::jsonb)
  into v_salon_bands
  from (
    select
      split_part(x.b->>'start', ':', 1)::int * 60 + split_part(x.b->>'start', ':', 2)::int as s,
      split_part(x.b->>'end', ':', 1)::int * 60 + split_part(x.b->>'end', ':', 2)::int as e
    from (
      select v_day->'morning' as b
      union all
      select v_day->'afternoon' as b
    ) x
    where coalesce((x.b->>'on')::boolean, false)
      and coalesce(x.b->>'start', '') ~ '^\d{1,2}:\d{2}$'
      and coalesce(x.b->>'end', '') ~ '^\d{1,2}:\d{2}$'
  ) z
  where z.e > z.s;

  if jsonb_array_length(v_salon_bands) = 0 then
    return jsonb_build_object('error', 'closed_day');
  end if;

  -- chiusure del salone (singole o annuali, anche a cavallo d'anno)
  if exists (
    select 1
    from jsonb_array_elements(coalesce(v_state->'salon'->'closures', '[]'::jsonb)) c
    where coalesce(c->>'from', '') ~ '^\d{4}-\d{2}-\d{2}$'
      and coalesce(c->>'to', '') ~ '^\d{4}-\d{2}-\d{2}$'
      and case
        when coalesce((c->>'yearly')::boolean, false) then
          case
            when substr(c->>'from', 6) <= substr(c->>'to', 6)
              then substr(v_date, 6) between substr(c->>'from', 6) and substr(c->>'to', 6)
            else substr(v_date, 6) >= substr(c->>'from', 6) or substr(v_date, 6) <= substr(c->>'to', 6)
          end
        else v_date between (c->>'from') and (c->>'to')
      end
  ) then
    return jsonb_build_object('error', 'salon_closed');
  end if;

  -- operatore della prenotazione
  select o into v_op
  from jsonb_array_elements(coalesce(v_state->'operators', '[]'::jsonb)) o
  where o->>'id' = p_appointment->>'operatorId'
  limit 1;

  if v_op is null then
    return jsonb_build_object('error', 'invalid_operator');
  end if;
  if coalesce((v_op->>'active')::boolean, true) = false then
    return jsonb_build_object('error', 'operator_unavailable');
  end if;

  -- ferie dell'operatore
  if exists (
    select 1
    from jsonb_array_elements(coalesce(v_op->'vacations', '[]'::jsonb)) c
    where coalesce(c->>'from', '') ~ '^\d{4}-\d{2}-\d{2}$'
      and coalesce(c->>'to', '') ~ '^\d{4}-\d{2}-\d{2}$'
      and case
        when coalesce((c->>'yearly')::boolean, false) then
          case
            when substr(c->>'from', 6) <= substr(c->>'to', 6)
              then substr(v_date, 6) between substr(c->>'from', 6) and substr(c->>'to', 6)
            else substr(v_date, 6) >= substr(c->>'from', 6) or substr(v_date, 6) <= substr(c->>'to', 6)
          end
        else v_date between (c->>'from') and (c->>'to')
      end
  ) then
    return jsonb_build_object('error', 'operator_vacation');
  end if;

  -- override del giorno: se esiste sostituisce il turno abituale
  select x into v_ev
  from jsonb_array_elements(coalesce(v_op->'overrides', '[]'::jsonb)) x
  where x->>'date' = v_date
  limit 1;

  if v_ev is not null then
    if coalesce((v_ev->>'off')::boolean, false) then
      return jsonb_build_object('error', 'operator_day_off');
    end if;
    select coalesce(jsonb_agg(jsonb_build_array(z.s, z.e)), '[]'::jsonb)
    into v_bands
    from (
      select
        split_part(x.b->>'start', ':', 1)::int * 60 + split_part(x.b->>'start', ':', 2)::int as s,
        split_part(x.b->>'end', ':', 1)::int * 60 + split_part(x.b->>'end', ':', 2)::int as e
      from (
        select v_ev->'morning' as b
        union all
        select v_ev->'afternoon' as b
      ) x
      where coalesce((x.b->>'on')::boolean, false)
        and coalesce(x.b->>'start', '') ~ '^\d{1,2}:\d{2}$'
        and coalesce(x.b->>'end', '') ~ '^\d{1,2}:\d{2}$'
    ) z
    where z.e > z.s;

    if jsonb_array_length(v_bands) = 0 then
      return jsonb_build_object('error', 'operator_day_off');
    end if;
  else
    select coalesce(jsonb_agg(jsonb_build_array(z.s, z.e)), '[]'::jsonb)
    into v_bands
    from (
      select
        greatest(0, round(case
          when coalesce(v_op->>'start', '') ~ '^\d+(\.\d+)?$' then (v_op->>'start')::numeric
          else 9 end * 60)::int) as s,
        least(1440, round(case
          when coalesce(v_op->>'end', '') ~ '^\d+(\.\d+)?$' then (v_op->>'end')::numeric
          else 18 end * 60)::int) as e
    ) z
    where z.e > z.s;
  end if;

  -- lo slot deve stare interamente dentro una fascia effettiva
  -- (intersezione tra orari del salone e disponibilità dell'operatore)
  select exists (
    select 1
    from jsonb_array_elements(v_salon_bands) sb
    cross join jsonb_array_elements(v_bands) ob
    where v_start >= greatest((sb->>0)::int, (ob->>0)::int)
      and v_start + v_dur <= least((sb->>1)::int, (ob->>1)::int)
  ) into v_fit;

  if not coalesce(v_fit, false) then
    return jsonb_build_object('error', 'outside_hours');
  end if;

  -- per oggi: almeno 10 minuti di preavviso, come nell'interfaccia
  if v_date = v_today then
    v_now_min := extract(hour from (now() at time zone 'Europe/Rome'))::int * 60
                 + extract(minute from (now() at time zone 'Europe/Rome'))::int;
    if v_start <= v_now_min + 10 then
      return jsonb_build_object('error', 'too_late');
    end if;
  end if;

  -- Controllo rapido: lo slot è già occupato da un altro appuntamento attivo
  -- dello stesso operatore? (il controllo atomico è ripetuto nella UPDATE)
  if exists (
    select 1
    from jsonb_array_elements(coalesce(v_state->'appointments', '[]'::jsonb)) a
    left join lateral (
      select greatest(5, coalesce((sv->>'dur')::int, 30)) as dur
      from jsonb_array_elements(coalesce(v_state->'services', '[]'::jsonb)) sv
      where sv->>'id' = a->>'serviceId'
      limit 1
    ) d on true
    where a->>'operatorId' = p_appointment->>'operatorId'
      and a->>'date' = v_date
      and coalesce(a->>'status', '') not in ('archived', 'cancelled')
      and a->>'time' ~ '^\d{1,2}:\d{2}$'
      and v_start < (split_part(a->>'time', ':', 1)::int * 60 + split_part(a->>'time', ':', 2)::int) + coalesce(d.dur, 30)
      and (split_part(a->>'time', ':', 1)::int * 60 + split_part(a->>'time', ':', 2)::int) < v_start + v_dur
  ) then
    return jsonb_build_object('error', 'slot_taken');
  end if;

  -- un cliente stabile per questo account (nessun dato interno del cliente)
  v_client_id := 'cli-' || replace(v_uid::text, '-', '');
  select * into v_profile from public.profiles where id = v_uid;
  v_photo := nullif(p_client->>'photo', '');
  if v_photo is not null then
    v_photo := left(v_photo, 400000);
  end if;
  v_client := jsonb_build_object(
    'id', v_client_id,
    'name', left(coalesce(p_client->>'name', ''), 80),
    -- Il numero verificato è quello del profilo (confermato via OTP):
    -- un numero inserito dal client non può sovrascriverlo.
    'phone', left(coalesce(nullif(v_profile.phone, ''), p_client->>'phone', ''), 40),
    'email', left(coalesce(p_client->>'email', ''), 120),
    'verified', coalesce(v_profile.phone_verified, false),
    'vip', false
  );
  if v_photo is not null then
    v_client := jsonb_set(v_client, '{photo}', to_jsonb(v_photo));
  end if;

  v_appt := jsonb_build_object(
    'id', v_id,
    'clientId', v_client_id,
    'serviceId', left(coalesce(p_appointment->>'serviceId', ''), 80),
    'operatorId', left(coalesce(p_appointment->>'operatorId', ''), 80),
    'date', v_date,
    'time', v_time,
    -- solo il salone può confermare: qualsiasi stato inviato dal cliente viene ignorato
    'status', 'pending',
    'notes', left(coalesce(p_appointment->>'notes', ''), 500),
    'svName', left(coalesce(p_appointment->>'svName', ''), 80),
    'opName', left(coalesce(p_appointment->>'opName', ''), 80),
    'salonName', left(coalesce(p_appointment->>'salonName', ''), 120),
    'salonCode', left(coalesce(p_appointment->>'salonCode', ''), 40),
    -- codice prenotazione univoco generato dal client; fallback deterministico lato server
    'bookingCode', left(coalesce(
      nullif(p_appointment->>'bookingCode', ''),
      'OL-' || upper(substr(md5(v_id), 1, 6))
    ), 24)
  );

  update public.user_states
  set state = jsonb_set(
        jsonb_set(
          jsonb_set(
            state,
            '{appointments}',
            coalesce(state->'appointments', '[]'::jsonb) || jsonb_build_array(v_appt)
          ),
          '{clients}',
          case
            when exists (
              select 1 from jsonb_array_elements(coalesce(state->'clients', '[]'::jsonb)) e
              where e->>'id' = v_client_id
            ) then (
              select coalesce(jsonb_agg(
                       case when e->>'id' = v_client_id
                              then e || jsonb_build_object(
                                'name', left(coalesce(p_client->>'name', ''), 80),
                                'phone', left(coalesce(nullif(v_profile.phone, ''), p_client->>'phone', ''), 40),
                                'email', left(coalesce(p_client->>'email', ''), 120),
                                'verified', coalesce(v_profile.phone_verified, false)
                              ) || case when v_photo is not null then jsonb_build_object('photo', v_photo) else '{}'::jsonb end
                            else e end order by ord), '[]'::jsonb)
              from jsonb_array_elements(coalesce(state->'clients', '[]'::jsonb)) with ordinality as t(e, ord)
            )
            else coalesce(state->'clients', '[]'::jsonb) || jsonb_build_array(v_client)
          end
        ),
        '{notifications}',
        jsonb_build_array(jsonb_build_object(
          'id', 'n-' || v_id,
          'icon', '📅',
          'text', 'Nuova prenotazione: ' || coalesce(nullif(p_client->>'name', ''), 'Cliente')
                  || ' · ' || coalesce(nullif(p_appointment->>'svName', ''), 'servizio')
                  || ' il ' || v_date || ' alle ' || v_time
                  || ' con ' || coalesce(nullif(p_appointment->>'opName', ''), 'operatore')
                  || ' · ' || coalesce(nullif(p_appointment->>'bookingCode', ''), 'OL-' || upper(substr(md5(v_id), 1, 6))),
          'ts', (extract(epoch from now()) * 1000)::bigint,
          'read', false
        )) || coalesce(state->'notifications', '[]'::jsonb)
      ),
      updated_at = now()
  where user_id = v_owner
    -- Guardia atomica: se nel frattempo un altro cliente ha preso lo slot,
    -- questa UPDATE non tocca la riga e la prenotazione viene rifiutata.
    and not exists (
      select 1
      from jsonb_array_elements(coalesce(state->'appointments', '[]'::jsonb)) a
      left join lateral (
        select greatest(5, coalesce((sv->>'dur')::int, 30)) as dur
        from jsonb_array_elements(coalesce(state->'services', '[]'::jsonb)) sv
        where sv->>'id' = a->>'serviceId'
        limit 1
      ) d on true
      where a->>'operatorId' = v_appt->>'operatorId'
        and a->>'date' = v_date
        and coalesce(a->>'status', '') not in ('archived', 'cancelled')
        and a->>'time' ~ '^\d{1,2}:\d{2}$'
        and v_start < (split_part(a->>'time', ':', 1)::int * 60 + split_part(a->>'time', ':', 2)::int) + coalesce(d.dur, 30)
        and (split_part(a->>'time', ':', 1)::int * 60 + split_part(a->>'time', ':', 2)::int) < v_start + v_dur
    );

  get diagnostics v_rows = row_count;
  if v_rows = 0 then
    return jsonb_build_object('error', 'slot_taken');
  end if;

  return jsonb_build_object('ok', true);
end;
$$;

grant execute on function public.push_appointment_to_salon(text, jsonb, jsonb) to authenticated;

-- ============================================================================
-- DISDETTA: il cliente annulla la propria prenotazione anche per il salone
-- ============================================================================
create or replace function public.cancel_appointment_for_salon(
  p_salon_code text,
  p_appointment_id text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_owner uuid;
  v_state jsonb;
  v_client_id text;
  v_old jsonb;
  v_new jsonb;
begin
  if v_uid is null then
    return jsonb_build_object('error', 'auth_required');
  end if;
  if p_salon_code is null or trim(p_salon_code) = '' or p_appointment_id is null or trim(p_appointment_id) = '' then
    return jsonb_build_object('error', 'missing_params');
  end if;

  select us.user_id, us.state into v_owner, v_state
  from public.user_states us
  join public.profiles p on p.id = us.user_id and p.role = 'salon'
  where upper(trim(us.state->'salon'->>'code')) = upper(trim(p_salon_code))
    and coalesce(us.state->>'demo', '') <> 'true'
  limit 1;

  if v_owner is null then
    return jsonb_build_object('error', 'not_found');
  end if;

  v_client_id := 'cli-' || replace(v_uid::text, '-', '');
  v_old := coalesce(v_state->'appointments', '[]'::jsonb);

  select coalesce(jsonb_agg(
           case
             when e->>'id' = trim(p_appointment_id) and e->>'clientId' = v_client_id
               then jsonb_set(e, '{status}', to_jsonb('cancelled'::text))
             else e
           end order by ord
         ), '[]'::jsonb)
  into v_new
  from jsonb_array_elements(v_old) with ordinality as t(e, ord);

  if v_new = v_old then
    return jsonb_build_object('error', 'not_found');
  end if;

  update public.user_states
  set state = jsonb_set(state, '{appointments}', v_new),
      updated_at = now()
  where user_id = v_owner;

  return jsonb_build_object('ok', true);
end;
$$;

grant execute on function public.cancel_appointment_for_salon(text, text) to authenticated;

-- ============================================================================
-- UNIONE DEI MESSAGGI CHAT (preserva i flag di lettura)
-- ============================================================================
create or replace function public.merge_chat_messages(p_old jsonb, p_new jsonb)
returns jsonb
language plpgsql
immutable
as $$
declare
  v_result jsonb := '[]'::jsonb;
  v_seen jsonb := '{}'::jsonb;
  v_msg jsonb;
  v_other jsonb;
  v_id text;
  v_rs boolean;
  v_rc boolean;
begin
  for v_msg in select value from jsonb_array_elements(coalesce(p_old, '[]'::jsonb)) loop
    v_id := coalesce(v_msg->>'id', '');
    if v_id = '' or jsonb_exists(v_seen, v_id) then
      continue;
    end if;
    v_seen := v_seen || jsonb_build_object(v_id, true);

    select value into v_other
    from jsonb_array_elements(coalesce(p_new, '[]'::jsonb))
    where value->>'id' = v_id
    limit 1;

    if v_other is not null then
      v_rs := coalesce((v_msg->>'readBySalon')::boolean, false)
              or coalesce((v_other->>'readBySalon')::boolean, false);
      v_rc := coalesce((v_msg->>'readByClient')::boolean, false)
              or coalesce((v_other->>'readByClient')::boolean, false);
      v_msg := jsonb_set(jsonb_set(v_other, '{readBySalon}', to_jsonb(v_rs)), '{readByClient}', to_jsonb(v_rc));
    end if;

    v_result := v_result || jsonb_build_array(v_msg);
  end loop;

  for v_msg in select value from jsonb_array_elements(coalesce(p_new, '[]'::jsonb)) loop
    v_id := coalesce(v_msg->>'id', '');
    if v_id = '' or jsonb_exists(v_seen, v_id) then
      continue;
    end if;
    v_seen := v_seen || jsonb_build_object(v_id, true);
    v_result := v_result || jsonb_build_array(v_msg);
  end loop;

  return v_result;
end;
$$;

-- ============================================================================
-- SALVATAGGIO STATO SALONE CON PROTEZIONE DELLE PRENOTAZIONI CLIENTE
-- Il salone ha in memoria il proprio stato; se ha una copia vecchia (es. pagina
-- aperta da prima) e salva, non deve cancellare le prenotazioni arrivate dai
-- clienti nel frattempo. Questa funzione unisce lo stato locale con quello
-- remoto: gli appuntamenti con clientId "cli-*" (creati dai clienti) che mancano
-- nello stato locale vengono ripristinati. Per i clienti l'upsert è normale.
-- ============================================================================

create or replace function public.save_salon_state(p_state jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_role text;
  v_old jsonb;
  v_new jsonb;
  v_appts jsonb;
  v_clients jsonb;
  v_notifs jsonb;
  v_deleted jsonb;
  v_code text;
  v_incoming_code text;
  v_links jsonb;
begin
  if v_uid is null then
    return jsonb_build_object('error', 'auth_required');
  end if;
  if p_state is null or jsonb_typeof(p_state) <> 'object' then
    return jsonb_build_object('error', 'invalid_state');
  end if;

  select role into v_role from public.profiles where id = v_uid;

  -- cliente (o profilo assente): comportamento normale
  if v_role is distinct from 'salon' then
    insert into public.user_states (user_id, state, updated_at)
    values (v_uid, p_state, now())
    on conflict (user_id) do update
      set state = excluded.state, updated_at = now();
    return jsonb_build_object('ok', true, 'role', coalesce(v_role, 'unknown'));
  end if;

  select state into v_old from public.user_states where user_id = v_uid;
  v_old := coalesce(v_old, '{}'::jsonb);
  v_deleted := coalesce(p_state->'deletedAppointments', v_old->'deletedAppointments', '[]'::jsonb);

  -- Il codice QR del salone è immutabile: una volta assegnato non cambia MAI,
  -- né dopo un aggiornamento della piattaforma né salvando da un altro
  -- dispositivo/browser con uno stato locale nuovo. Si conserva sempre il
  -- codice già presente sul server; il codice inviato dal client è ignorato.
  v_code := upper(trim(coalesce(v_old->'salon'->>'code', '')));
  v_incoming_code := upper(trim(coalesce(p_state->'salon'->>'code', '')));
  if v_code = '' then
    v_code := v_incoming_code;
  end if;
  if v_code = '' then
    -- fallback deterministico e stabile per account nuovi
    v_code := 'OLLOOS-' || upper(substr(md5(v_uid::text), 1, 6));
  end if;

  -- appuntamenti creati dai clienti: non possono sparire se lo stato locale è vecchio
  -- (tranne quelli eliminati esplicitamente dal salone)
  select coalesce(jsonb_agg(e order by ord), '[]'::jsonb)
  into v_appts
  from jsonb_array_elements(coalesce(v_old->'appointments', '[]'::jsonb)) with ordinality as t(e, ord)
  where coalesce(e->>'clientId', '') like 'cli-%'
    and not exists (
      select 1
      from jsonb_array_elements(coalesce(p_state->'appointments', '[]'::jsonb)) x
      where x->>'id' = e->>'id'
    )
    and not exists (
      select 1
      from jsonb_array_elements(v_deleted) d
      where d #>> '{}' = e->>'id'
    );

  -- clienti collegati a quelle prenotazioni
  select coalesce(jsonb_agg(e order by ord), '[]'::jsonb)
  into v_clients
  from jsonb_array_elements(coalesce(v_old->'clients', '[]'::jsonb)) with ordinality as t(e, ord)
  where coalesce(e->>'id', '') like 'cli-%'
    and not exists (
      select 1
      from jsonb_array_elements(coalesce(p_state->'clients', '[]'::jsonb)) x
      where x->>'id' = e->>'id'
    );

  -- notifiche: unione senza duplicati, le più recenti per prime
  select coalesce(jsonb_agg(n order by (n->>'ts')::numeric desc), '[]'::jsonb)
  into v_notifs
  from (
    select distinct on (n->>'id') n
    from jsonb_array_elements(
      coalesce(p_state->'notifications', '[]'::jsonb) || coalesce(v_old->'notifications', '[]'::jsonb)
    ) as n
    order by n->>'id', (n->>'ts')::numeric desc
  ) s;

  v_new := jsonb_set(
             jsonb_set(
               jsonb_set(
                 jsonb_set(
                   jsonb_set(
                     p_state,
                     '{appointments}',
                     (
                       select coalesce(jsonb_agg(e order by ord), '[]'::jsonb)
                       from jsonb_array_elements(coalesce(p_state->'appointments', '[]'::jsonb) || v_appts) with ordinality as t(e, ord)
                       where not exists (
                         select 1 from jsonb_array_elements(v_deleted) d
                         where d #>> '{}' = e->>'id'
                       )
                     )
                   ),
                   '{clients}',
                   coalesce(p_state->'clients', '[]'::jsonb) || v_clients
                 ),
                 '{notifications}',
                 v_notifs
               ),
               '{messages}',
               public.merge_chat_messages(
                 coalesce(v_old->'messages', '[]'::jsonb),
                 coalesce(p_state->'messages', '[]'::jsonb)
               )
             ),
             '{deletedAppointments}',
             v_deleted
           );

  -- Forza il codice immutabile in tutti i punti che lo rappresentano.
  v_new := jsonb_set(v_new, '{salon,code}', to_jsonb(v_code));
  if jsonb_typeof(v_new->'link') = 'object' then
    v_new := jsonb_set(v_new, '{link,code}', to_jsonb(v_code));
  end if;
  v_new := jsonb_set(v_new, '{activeCode}', to_jsonb(v_code));

  -- Se lo stato locale conteneva un codice rigenerato per errore, sostituiscilo
  -- anche nei collegamenti e nei preferiti, così nulla punta a un codice vecchio.
  if v_incoming_code <> '' and v_incoming_code <> v_code then
    select coalesce(jsonb_agg(
             case when upper(coalesce(l->>'code', '')) = v_incoming_code
                  then jsonb_set(l, '{code}', to_jsonb(v_code))
                  else l end order by ord), '[]'::jsonb)
    into v_links
    from jsonb_array_elements(
      case when jsonb_typeof(v_new->'links') = 'array' then v_new->'links' else '[]'::jsonb end
    ) with ordinality as t(l, ord);
    v_new := jsonb_set(v_new, '{links}', v_links);
    if upper(coalesce(v_new->>'favorite', '')) = v_incoming_code then
      v_new := jsonb_set(v_new, '{favorite}', to_jsonb(v_code));
    end if;
  end if;

  insert into public.user_states (user_id, state, updated_at)
  values (v_uid, v_new, now())
  on conflict (user_id) do update
    set state = excluded.state, updated_at = now();

  return jsonb_build_object('ok', true, 'role', 'salon', 'restored_appointments', jsonb_array_length(v_appts), 'code', v_code);
end;
$$;

grant execute on function public.save_salon_state(jsonb) to authenticated;

-- ============================================================================
-- SINCRONIZZAZIONE STATO PRENOTAZIONE -> CLIENTE
-- ============================================================================
-- CONFERMA / CAMBIO STATO DI UNA PRENOTAZIONE, CON SINCRONIZZAZIONE AL CLIENTE
-- Quando il salone conferma (o annulla/completa) una prenotazione arrivata da un
-- cliente reale (clientId "cli-<uuid>"), lo stato viene aggiornato anche nello
-- stato del cliente e gli arriva una notifica.
-- ============================================================================

create or replace function public.sync_appointment_status(
  p_salon_code text,
  p_appointment_id text,
  p_status text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_owner uuid;
  v_state jsonb;
  v_appt jsonb;
  v_client_id text;
  v_hex text;
  v_client_uid uuid;
  v_client_state jsonb;
  v_client_new jsonb;
  v_local_client text := 'cl4';
  v_status text := lower(trim(coalesce(p_status, '')));
  v_icon text;
  v_text text;
begin
  if v_uid is null then
    return jsonb_build_object('error', 'auth_required');
  end if;
  if v_status not in ('pending', 'confirmed', 'inprogress', 'completed', 'archived', 'cancelled') then
    return jsonb_build_object('error', 'invalid_status');
  end if;
  if p_appointment_id is null or trim(p_appointment_id) = '' then
    return jsonb_build_object('error', 'missing_id');
  end if;

  select us.user_id, us.state into v_owner, v_state
  from public.user_states us
  join public.profiles p on p.id = us.user_id and p.role = 'salon'
  where upper(trim(us.state->'salon'->>'code')) = upper(trim(coalesce(p_salon_code, '')))
    and coalesce(us.state->>'demo', '') <> 'true'
  limit 1;

  if v_owner is null then
    return jsonb_build_object('error', 'not_found');
  end if;
  if v_owner <> v_uid then
    return jsonb_build_object('error', 'not_owner');
  end if;

  select e into v_appt
  from jsonb_array_elements(coalesce(v_state->'appointments', '[]'::jsonb)) e
  where e->>'id' = trim(p_appointment_id)
  limit 1;

  if v_appt is null then
    return jsonb_build_object('error', 'appointment_not_found');
  end if;

  v_client_id := coalesce(v_appt->>'clientId', '');

  -- stato del salone (se l'appuntamento è ancora presente)
  update public.user_states
  set state = jsonb_set(state, '{appointments}', (
        select coalesce(jsonb_agg(
                 case when e->>'id' = trim(p_appointment_id)
                        then jsonb_set(e, '{status}', to_jsonb(v_status))
                        else e end
                 order by ord), '[]'::jsonb)
        from jsonb_array_elements(coalesce(state->'appointments', '[]'::jsonb)) with ordinality as t(e, ord)
      )),
      updated_at = now()
  where user_id = v_owner;

  -- solo le prenotazioni arrivate da un cliente reale hanno cli-<32 hex>
  if v_client_id not like 'cli-%' then
    return jsonb_build_object('ok', true, 'client', false);
  end if;
  v_hex := substr(v_client_id, 5);
  if v_hex !~ '^[0-9a-fA-F]{32}$' then
    return jsonb_build_object('ok', true, 'client', false);
  end if;
  v_client_uid := (substr(v_hex, 1, 8) || '-' || substr(v_hex, 9, 4) || '-' || substr(v_hex, 13, 4)
                   || '-' || substr(v_hex, 17, 4) || '-' || substr(v_hex, 21, 12))::uuid;

  select state into v_client_state from public.user_states where user_id = v_client_uid;
  if v_client_state is null then
    return jsonb_build_object('ok', true, 'client', false);
  end if;

  -- il cliente usa un id locale nei propri appuntamenti: non il cli-<uuid> del salone
  select e->>'id' into v_local_client
  from jsonb_array_elements(coalesce(v_client_state->'clients', '[]'::jsonb)) e
  where coalesce(e->>'id', '') not like 'cli-%'
  limit 1;
  v_local_client := coalesce(nullif(v_local_client, ''), 'cl4');

  v_icon := case v_status
              when 'confirmed' then '✅'
              when 'cancelled' then '↩'
              when 'completed' then '🎉'
              else '📅'
            end;
  v_text := case v_status
              when 'confirmed' then 'Appuntamento confermato dal salone: '
                                    || coalesce(nullif(v_appt->>'svName', ''), 'servizio')
                                    || ' il ' || coalesce(v_appt->>'date', '')
                                    || ' alle ' || coalesce(v_appt->>'time', '')
              when 'cancelled' then 'Il salone ha annullato l''appuntamento del '
                                    || coalesce(v_appt->>'date', '')
                                    || ' alle ' || coalesce(v_appt->>'time', '')
              when 'completed' then 'Servizio completato: '
                                    || coalesce(nullif(v_appt->>'svName', ''), 'servizio')
              else 'Appuntamento aggiornato: '
                   || coalesce(nullif(v_appt->>'svName', ''), 'servizio')
            end;

  if exists (
    select 1 from jsonb_array_elements(coalesce(v_client_state->'appointments', '[]'::jsonb)) e
    where e->>'id' = trim(p_appointment_id)
  ) then
    v_client_new := jsonb_set(v_client_state, '{appointments}', (
      select coalesce(jsonb_agg(
               case when e->>'id' = trim(p_appointment_id)
                      then jsonb_set(e, '{status}', to_jsonb(v_status))
                      else e end
               order by ord), '[]'::jsonb)
      from jsonb_array_elements(coalesce(v_client_state->'appointments', '[]'::jsonb)) with ordinality as t(e, ord)
    ));
  else
    -- il cliente può non avere ancora la copia locale: la recupera dal salone
    v_client_new := jsonb_set(v_client_state, '{appointments}',
      coalesce(v_client_state->'appointments', '[]'::jsonb)
      || jsonb_build_array(jsonb_set(
           jsonb_set(v_appt, '{clientId}', to_jsonb(v_local_client)),
           '{status}', to_jsonb(v_status)
         ))
    );
  end if;
  v_client_new := jsonb_set(v_client_new, '{notifications}', jsonb_build_array(jsonb_build_object(
    'id', 'n-' || trim(p_appointment_id) || '-' || v_status || '-' || (extract(epoch from now())::bigint),
    'icon', v_icon,
    'text', v_text,
    'ts', (extract(epoch from now()) * 1000)::bigint,
    'read', false
  )) || coalesce(v_client_state->'notifications', '[]'::jsonb));

  update public.user_states
  set state = v_client_new, updated_at = now()
  where user_id = v_client_uid;

  return jsonb_build_object('ok', true, 'client', true);
end;
$$;

grant execute on function public.sync_appointment_status(text, text, text) to authenticated;

-- ============================================================================
-- FOTO CLIENTE VISIBILE AL SALONE
-- ============================================================================
create or replace function public.sync_client_profile_to_salon(
  p_salon_code text,
  p_profile jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_owner uuid;
  v_client_id text;
  v_name text;
  v_phone text;
  v_email text;
  v_photo text;
  v_verified boolean;
  v_patch jsonb;
  v_base jsonb;
  v_profile public.profiles%rowtype;
begin
  if v_uid is null then
    return jsonb_build_object('error', 'auth_required');
  end if;
  if p_salon_code is null or trim(p_salon_code) = '' then
    return jsonb_build_object('error', 'missing_code');
  end if;

  select us.user_id into v_owner
  from public.user_states us
  join public.profiles p on p.id = us.user_id and p.role = 'salon'
  where upper(trim(us.state->'salon'->>'code')) = upper(trim(p_salon_code))
    and coalesce(us.state->>'demo', '') <> 'true'
  limit 1;

  if v_owner is null then
    return jsonb_build_object('error', 'not_found');
  end if;
  if v_owner = v_uid then
    return jsonb_build_object('error', 'own_salon');
  end if;

  v_client_id := 'cli-' || replace(v_uid::text, '-', '');
  select * into v_profile from public.profiles where id = v_uid;

  v_name := nullif(trim(coalesce(p_profile->>'name', '')), '');
  if v_name is null then
    v_name := nullif(trim(coalesce(v_profile.first_name, '') || ' ' || coalesce(v_profile.last_name, '')), '');
  end if;
  v_name := coalesce(v_name, 'Cliente');
  -- Il numero verificato è autorevole: viene dal profilo confermato via OTP.
  v_phone := coalesce(nullif(v_profile.phone, ''), nullif(p_profile->>'phone', ''), '');
  v_email := coalesce(nullif(p_profile->>'email', ''), v_profile.email, '');
  v_verified := coalesce(v_profile.phone_verified, false);
  v_photo := nullif(p_profile->>'photo', '');
  if v_photo is null then
    v_photo := nullif(v_profile.avatar_url, '');
  end if;
  if v_photo is not null then
    v_photo := left(v_photo, 400000);
  end if;

  v_patch := jsonb_build_object(
    'name', left(v_name, 80),
    'phone', left(v_phone, 40),
    'email', left(v_email, 120),
    'verified', v_verified
  );
  if v_photo is not null then
    v_patch := v_patch || jsonb_build_object('photo', v_photo);
  end if;

  v_base := jsonb_build_object(
    'id', v_client_id,
    'name', left(v_name, 80),
    'phone', left(v_phone, 40),
    'email', left(v_email, 120),
    'verified', v_verified,
    'vip', false
  ) || v_patch;

  update public.user_states
  set state = jsonb_set(state, '{clients}', coalesce((
        select jsonb_agg(
                 case when e->>'id' = v_client_id then e || v_patch else e end
                 order by ord)
        from jsonb_array_elements(coalesce(state->'clients', '[]'::jsonb)) with ordinality as t(e, ord)
      ), '[]'::jsonb)),
      updated_at = now()
  where user_id = v_owner
    and exists (
      select 1 from jsonb_array_elements(coalesce(state->'clients', '[]'::jsonb)) e
      where e->>'id' = v_client_id
    );

  update public.user_states
  set state = jsonb_set(state, '{clients}',
        coalesce(state->'clients', '[]'::jsonb) || jsonb_build_array(v_base)),
      updated_at = now()
  where user_id = v_owner
    and not exists (
      select 1 from jsonb_array_elements(coalesce(state->'clients', '[]'::jsonb)) e
      where e->>'id' = v_client_id
    );

  return jsonb_build_object('ok', true);
end;
$$;

-- ============================================================================
-- CHAT CLIENTE <-> SALONE
-- ============================================================================
create or replace function public.push_chat_message(
  p_salon_code text,
  p_message jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_owner uuid;
  v_client_id text;
  v_msg_id text;
  v_text text;
  v_ts bigint;
  v_client jsonb;
  v_profile public.profiles%rowtype;
  v_name text;
  v_photo text;
begin
  if v_uid is null then
    return jsonb_build_object('error', 'auth_required');
  end if;
  if p_salon_code is null or trim(p_salon_code) = '' then
    return jsonb_build_object('error', 'missing_code');
  end if;
  if p_message is null then
    return jsonb_build_object('error', 'missing_message');
  end if;

  select us.user_id into v_owner
  from public.user_states us
  join public.profiles p on p.id = us.user_id and p.role = 'salon'
  where upper(trim(us.state->'salon'->>'code')) = upper(trim(p_salon_code))
    and coalesce(us.state->>'demo', '') <> 'true'
  limit 1;

  if v_owner is null then
    return jsonb_build_object('error', 'not_found');
  end if;
  if v_owner = v_uid then
    return jsonb_build_object('error', 'own_salon');
  end if;

  v_msg_id := left(coalesce(p_message->>'id', ''), 64);
  v_text := left(coalesce(p_message->>'text', ''), 2000);
  if v_msg_id = '' then
    return jsonb_build_object('error', 'missing_id');
  end if;
  if trim(v_text) = '' then
    return jsonb_build_object('error', 'empty_message');
  end if;
  /* L'orario ufficiale lo decide il server: i dispositivi possono avere
     l'orologio sfasato e far apparire i messaggi nel futuro o fuori ordine. */
  v_ts := (extract(epoch from now()) * 1000)::bigint;

  v_client_id := 'cli-' || replace(v_uid::text, '-', '');
  select * into v_profile from public.profiles where id = v_uid;
  v_name := coalesce(nullif(trim(coalesce(v_profile.first_name, '') || ' ' || coalesce(v_profile.last_name, '')), ''), 'Cliente');
  v_photo := nullif(v_profile.avatar_url, '');

  v_client := jsonb_build_object(
    'id', v_client_id,
    'name', left(v_name, 80),
    'phone', left(coalesce(v_profile.phone, ''), 40),
    'email', left(coalesce(v_profile.email, ''), 120)
  );
  if v_photo is not null then
    v_client := v_client || jsonb_build_object('photo', left(v_photo, 400000));
  end if;

  update public.user_states
  set state = jsonb_set(state, '{clients}', coalesce((
        select jsonb_agg(
                 case when e->>'id' = v_client_id then e || v_client else e end
                 order by ord)
        from jsonb_array_elements(coalesce(state->'clients', '[]'::jsonb)) with ordinality as t(e, ord)
      ), '[]'::jsonb)),
      updated_at = now()
  where user_id = v_owner
    and exists (
      select 1 from jsonb_array_elements(coalesce(state->'clients', '[]'::jsonb)) e
      where e->>'id' = v_client_id
    );

  update public.user_states
  set state = jsonb_set(state, '{clients}',
        coalesce(state->'clients', '[]'::jsonb) || jsonb_build_array(v_client)),
      updated_at = now()
  where user_id = v_owner
    and not exists (
      select 1 from jsonb_array_elements(coalesce(state->'clients', '[]'::jsonb)) e
      where e->>'id' = v_client_id
    );

  update public.user_states
  set state = jsonb_set(
        jsonb_set(
          state,
          '{messages}',
          coalesce(state->'messages', '[]'::jsonb) || jsonb_build_array(jsonb_build_object(
            'id', v_msg_id,
            'clientId', v_client_id,
            'from', 'client',
            'text', v_text,
            'ts', v_ts,
            'readBySalon', false,
            'readByClient', true
          ))
        ),
        '{notifications}',
        jsonb_build_array(jsonb_build_object(
          'id', 'n-chat-' || v_msg_id,
          'icon', '💬',
          'text', 'Nuovo messaggio da ' || left(v_name, 40) || ': ' || left(v_text, 120),
          'ts', v_ts,
          'read', false
        )) || coalesce(state->'notifications', '[]'::jsonb)
      ),
      updated_at = now()
  where user_id = v_owner
    and not exists (
      select 1 from jsonb_array_elements(coalesce(state->'messages', '[]'::jsonb)) e
      where e->>'id' = v_msg_id
    );

  return jsonb_build_object('ok', true, 'ts', v_ts);
end;
$$;

create or replace function public.push_chat_reply(
  p_salon_code text,
  p_client_id text,
  p_message jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_owner uuid;
  v_msg_id text;
  v_text text;
  v_ts bigint;
  v_hex text;
  v_client_uid uuid;
  v_client_state jsonb;
  v_local_client text := 'cl4';
begin
  if v_uid is null then
    return jsonb_build_object('error', 'auth_required');
  end if;
  if p_salon_code is null or trim(p_salon_code) = '' or p_client_id is null then
    return jsonb_build_object('error', 'missing_params');
  end if;
  if p_message is null then
    return jsonb_build_object('error', 'missing_message');
  end if;

  select us.user_id into v_owner
  from public.user_states us
  join public.profiles p on p.id = us.user_id and p.role = 'salon'
  where upper(trim(us.state->'salon'->>'code')) = upper(trim(p_salon_code))
    and coalesce(us.state->>'demo', '') <> 'true'
  limit 1;

  if v_owner is null then
    return jsonb_build_object('error', 'not_found');
  end if;
  if v_owner <> v_uid then
    return jsonb_build_object('error', 'not_owner');
  end if;

  if p_client_id not like 'cli-%' then
    return jsonb_build_object('ok', true, 'client', false);
  end if;
  v_hex := substr(p_client_id, 5);
  if v_hex !~ '^[0-9a-fA-F]{32}$' then
    return jsonb_build_object('ok', true, 'client', false);
  end if;
  v_client_uid := (substr(v_hex, 1, 8) || '-' || substr(v_hex, 9, 4) || '-' || substr(v_hex, 13, 4)
                   || '-' || substr(v_hex, 17, 4) || '-' || substr(v_hex, 21, 12))::uuid;

  v_msg_id := left(coalesce(p_message->>'id', ''), 64);
  v_text := left(coalesce(p_message->>'text', ''), 2000);
  if v_msg_id = '' then
    return jsonb_build_object('error', 'missing_id');
  end if;
  if trim(v_text) = '' then
    return jsonb_build_object('error', 'empty_message');
  end if;
  /* L'orario ufficiale lo decide il server: i dispositivi possono avere
     l'orologio sfasato e far apparire i messaggi nel futuro o fuori ordine. */
  v_ts := (extract(epoch from now()) * 1000)::bigint;

  select state into v_client_state from public.user_states where user_id = v_client_uid;
  if v_client_state is null then
    return jsonb_build_object('ok', true, 'client', false);
  end if;

  select e->>'id' into v_local_client
  from jsonb_array_elements(coalesce(v_client_state->'clients', '[]'::jsonb)) e
  where coalesce(e->>'id', '') not like 'cli-%'
  limit 1;
  v_local_client := coalesce(nullif(v_local_client, ''), 'cl4');

  update public.user_states
  set state = jsonb_set(
        jsonb_set(
          state,
          '{messages}',
          coalesce(state->'messages', '[]'::jsonb) || jsonb_build_array(jsonb_build_object(
            'id', v_msg_id,
            'clientId', v_local_client,
            'from', 'salon',
            'text', v_text,
            'ts', v_ts,
            'readBySalon', true,
            'readByClient', false
          ))
        ),
        '{notifications}',
        jsonb_build_array(jsonb_build_object(
          'id', 'n-chat-' || v_msg_id,
          'icon', '💬',
          'text', 'Il salone ti ha risposto in chat: ' || left(v_text, 120),
          'ts', v_ts,
          'read', false
        )) || coalesce(state->'notifications', '[]'::jsonb)
      ),
      updated_at = now()
  where user_id = v_client_uid
    and not exists (
      select 1 from jsonb_array_elements(coalesce(state->'messages', '[]'::jsonb)) e
      where e->>'id' = v_msg_id
    );

  return jsonb_build_object('ok', true, 'client', true, 'ts', v_ts);
end;
$$;

create or replace function public.sync_chat_read(
  p_salon_code text,
  p_client_id text,
  p_side text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_owner uuid;
  v_side text := lower(trim(coalesce(p_side, '')));
  v_client_id text;
  v_hex text;
  v_client_uid uuid;
begin
  if v_uid is null then
    return jsonb_build_object('error', 'auth_required');
  end if;
  if v_side not in ('client', 'salon') then
    return jsonb_build_object('error', 'invalid_side');
  end if;

  select us.user_id into v_owner
  from public.user_states us
  join public.profiles p on p.id = us.user_id and p.role = 'salon'
  where upper(trim(us.state->'salon'->>'code')) = upper(trim(coalesce(p_salon_code, '')))
    and coalesce(us.state->>'demo', '') <> 'true'
  limit 1;

  if v_owner is null then
    return jsonb_build_object('error', 'not_found');
  end if;

  if v_side = 'client' then
    v_client_id := 'cli-' || replace(v_uid::text, '-', '');
    update public.user_states
    set state = jsonb_set(state, '{messages}', (
          select coalesce(jsonb_agg(
                   case when e->>'clientId' = v_client_id and e->>'from' = 'salon'
                          then jsonb_set(e, '{readByClient}', to_jsonb(true))
                        else e end
                   order by ord), '[]'::jsonb)
          from jsonb_array_elements(coalesce(state->'messages', '[]'::jsonb)) with ordinality as t(e, ord)
        )),
        updated_at = now()
    where user_id = v_owner;
    return jsonb_build_object('ok', true);
  end if;

  if v_owner <> v_uid then
    return jsonb_build_object('error', 'not_owner');
  end if;
  if p_client_id is null or p_client_id not like 'cli-%' then
    return jsonb_build_object('ok', true, 'client', false);
  end if;
  v_hex := substr(p_client_id, 5);
  if v_hex !~ '^[0-9a-fA-F]{32}$' then
    return jsonb_build_object('ok', true, 'client', false);
  end if;
  v_client_uid := (substr(v_hex, 1, 8) || '-' || substr(v_hex, 9, 4) || '-' || substr(v_hex, 13, 4)
                   || '-' || substr(v_hex, 17, 4) || '-' || substr(v_hex, 21, 12))::uuid;

  update public.user_states
  set state = jsonb_set(state, '{messages}', (
        select coalesce(jsonb_agg(
                 case when e->>'clientId' = p_client_id and e->>'from' = 'client'
                        then jsonb_set(e, '{readBySalon}', to_jsonb(true))
                      else e end
                 order by ord), '[]'::jsonb)
        from jsonb_array_elements(coalesce(state->'messages', '[]'::jsonb)) with ordinality as t(e, ord)
      )),
      updated_at = now()
  where user_id = v_owner;

  update public.user_states
  set state = jsonb_set(state, '{messages}', (
        select coalesce(jsonb_agg(
                 case when e->>'from' = 'client'
                        then jsonb_set(e, '{readBySalon}', to_jsonb(true))
                      else e end
                 order by ord), '[]'::jsonb)
        from jsonb_array_elements(coalesce(state->'messages', '[]'::jsonb)) with ordinality as t(e, ord)
      )),
      updated_at = now()
  where user_id = v_client_uid;

  return jsonb_build_object('ok', true, 'client', true);
end;
$$;

-- ============================================================================
-- SALVATAGGIO STATO CLIENTE (protegge messaggi e notifiche dal salone)
-- ============================================================================
create or replace function public.save_client_state(p_state jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_old jsonb;
  v_new jsonb;
  v_msgs jsonb;
  v_notifs jsonb;
begin
  if v_uid is null then
    return jsonb_build_object('error', 'auth_required');
  end if;
  if p_state is null or jsonb_typeof(p_state) <> 'object' then
    return jsonb_build_object('error', 'invalid_state');
  end if;

  select state into v_old from public.user_states where user_id = v_uid;
  v_old := coalesce(v_old, '{}'::jsonb);

  v_msgs := public.merge_chat_messages(
    coalesce(v_old->'messages', '[]'::jsonb),
    coalesce(p_state->'messages', '[]'::jsonb)
  );

  select coalesce(jsonb_agg(n order by (n->>'ts')::numeric desc), '[]'::jsonb)
  into v_notifs
  from (
    select distinct on (n->>'id') n
    from jsonb_array_elements(
      coalesce(p_state->'notifications', '[]'::jsonb) || coalesce(v_old->'notifications', '[]'::jsonb)
    ) as n
    order by n->>'id', (n->>'ts')::numeric desc
  ) s;

  v_new := jsonb_set(
             jsonb_set(p_state, '{messages}', v_msgs),
             '{notifications}', v_notifs
           );

  insert into public.user_states (user_id, state, updated_at)
  values (v_uid, v_new, now())
  on conflict (user_id) do update
    set state = excluded.state, updated_at = now();

  return jsonb_build_object('ok', true, 'role', 'client');
end;
$$;

grant execute on function public.merge_chat_messages(jsonb, jsonb) to authenticated;
grant execute on function public.sync_client_profile_to_salon(text, jsonb) to authenticated;
grant execute on function public.push_chat_message(text, jsonb) to authenticated;
grant execute on function public.push_chat_reply(text, text, jsonb) to authenticated;
grant execute on function public.sync_chat_read(text, text, text) to authenticated;
grant execute on function public.save_client_state(jsonb) to authenticated;

-- ============================================================================
-- WEB PUSH · iscrizioni dei dispositivi + risoluzione proprietario salone
-- La tabella è gestita dal client autenticato (solo le proprie righe).
-- La edge function "notify" usa la service role per leggere tutte le
-- iscrizioni del destinatario e inviare push/email.
-- ============================================================================

create table if not exists public.push_subscriptions (
  endpoint text primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  p256dh text not null,
  auth text not null,
  user_agent text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists idx_push_subscriptions_user on public.push_subscriptions(user_id);

alter table public.push_subscriptions enable row level security;

drop policy if exists push_subscriptions_select on public.push_subscriptions;
create policy push_subscriptions_select on public.push_subscriptions
  for select using (auth.uid() = user_id);

drop policy if exists push_subscriptions_insert on public.push_subscriptions;
create policy push_subscriptions_insert on public.push_subscriptions
  for insert with check (auth.uid() = user_id);

drop policy if exists push_subscriptions_update on public.push_subscriptions;
create policy push_subscriptions_update on public.push_subscriptions
  for update using (auth.uid() = user_id) with check (auth.uid() = user_id);

drop policy if exists push_subscriptions_delete on public.push_subscriptions;
create policy push_subscriptions_delete on public.push_subscriptions
  for delete using (auth.uid() = user_id);

grant select, insert, update, delete on public.push_subscriptions to anon, authenticated;

-- Risolve il proprietario di un salone dal codice pubblico. Usata solo
-- dalla edge function con service role: il client non può chiamarla.
create or replace function public.get_salon_owner(p_code text)
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select us.user_id
  from public.user_states us
  join public.profiles p on p.id = us.user_id and p.role = 'salon'
  where upper(trim(us.state->'salon'->>'code')) = upper(trim(coalesce(p_code, '')))
    and coalesce(us.state->>'demo', '') <> 'true'
  limit 1;
$$;

revoke all on function public.get_salon_owner(text) from public, anon, authenticated;
grant execute on function public.get_salon_owner(text) to service_role;

-- Permessi minimi per le edge function (service role):
--  · "ai" legge profilo e stato SOLO del chiamante per costruire il contesto;
--  · "notify" legge profilo/preferenze del destinatario e gestisce le
--    iscrizioni push (rimuove quelle scadute).
grant select on public.profiles to service_role;
grant select on public.user_states to service_role;
grant select, delete on public.push_subscriptions to service_role;
