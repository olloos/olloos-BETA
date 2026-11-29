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
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists idx_profiles_role on public.profiles(role);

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
  created_at timestamptz not null default now(),
  constraint operators_shift_check check (
    shift_start_min >= 0 and shift_end_min <= 1440 and shift_end_min > shift_start_min
  )
);

create index if not exists idx_operators_salon on public.operators(salon_id, is_active, sort_order);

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
