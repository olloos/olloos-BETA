-- SINCRONIZZAZIONE PRENOTAZIONI CLIENTE -> SALONE
-- Il cliente prenota dal proprio account: l'appuntamento deve comparire
-- anche nella Control Room del salone. Scriviamo nel JSON del salone
-- (stessa struttura usata dall'app) con una UPDATE atomica sulla riga.
-- Ogni richiesta arriva SEMPRE come "pending": la conferma può arrivare
-- solo dal salone, mai dal cliente (neppure da una versione vecchia dell'app).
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

  -- un cliente stabile per questo account (nessun dato interno del cliente)
  v_client_id := 'cli-' || replace(v_uid::text, '-', '');
  v_client := jsonb_build_object(
    'id', v_client_id,
    'name', left(coalesce(p_client->>'name', ''), 80),
    'phone', left(coalesce(p_client->>'phone', ''), 40),
    'email', left(coalesce(p_client->>'email', ''), 120),
    'vip', false
  );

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
    'salonCode', left(coalesce(p_appointment->>'salonCode', ''), 40)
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
            ) then coalesce(state->'clients', '[]'::jsonb)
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
                  || ' con ' || coalesce(nullif(p_appointment->>'opName', ''), 'operatore'),
          'ts', (extract(epoch from now()) * 1000)::bigint,
          'read', false
        )) || coalesce(state->'notifications', '[]'::jsonb)
      ),
      updated_at = now()
  where user_id = v_owner;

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
