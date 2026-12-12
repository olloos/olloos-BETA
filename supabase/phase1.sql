-- OLLOOS · Fase 1: validazione server-side delle prenotazioni
-- Esegui questo file nel Supabase SQL Editor (idempotente).
-- Include: colonna override operatori, scheda salone con override,
-- disponibilità anche per saloni normalizzati, validazione orari/ferie.

alter table public.operators add column if not exists overrides jsonb not null default '[]'::jsonb;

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
  v_photo := nullif(p_client->>'photo', '');
  if v_photo is not null then
    v_photo := left(v_photo, 400000);
  end if;
  v_client := jsonb_build_object(
    'id', v_client_id,
    'name', left(coalesce(p_client->>'name', ''), 80),
    'phone', left(coalesce(p_client->>'phone', ''), 40),
    'email', left(coalesce(p_client->>'email', ''), 120),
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
                                'phone', left(coalesce(p_client->>'phone', ''), 40),
                                'email', left(coalesce(p_client->>'email', ''), 120)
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
