-- ============================================================================
-- OLLOOS · Fase 2: verifica telefono (OTP SMS) e badge cliente verificato
-- Esegui questo file nel Supabase SQL Editor dopo phase1.sql (idempotente).
-- Richiede il provider Phone attivo in Supabase (Twilio/Vonage) per inviare SMS.
-- ============================================================================

alter table public.profiles add column if not exists phone_verified boolean not null default false;
alter table public.profiles add column if not exists phone_verified_at timestamptz;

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

grant execute on function public.push_appointment_to_salon(text, jsonb, jsonb) to authenticated;
grant execute on function public.sync_client_profile_to_salon(text, jsonb) to authenticated;
