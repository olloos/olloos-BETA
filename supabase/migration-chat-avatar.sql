-- ============================================================================
-- OLLOOS · Migrazione: foto cliente visibile al salone + chat bidirezionale
-- ============================================================================
-- Eseguire questo file nell'SQL Editor di Supabase. È idempotente:
-- usa create or replace / grant, quindi può essere rilanciato senza problemi.
--
-- Cosa fa:
--  1) push_appointment_to_salon: include la foto del cliente.
--  2) sync_client_profile_to_salon: aggiorna nome/telefono/foto del cliente
--     nello stato del salone quando il cliente salva il proprio profilo.
--  3) push_chat_message: il cliente invia un messaggio al salone.
--  4) push_chat_reply: il salone risponde al cliente.
--  5) sync_chat_read: sincronizza le conferme di lettura in entrambe le direzioni.
--  6) save_client_state: salva lo stato cliente unendo i messaggi/notifiche
--     arrivati dal salone, così un salvataggio locale non li cancella.
--  7) save_salon_state: protegge anche i messaggi dei clienti.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Unione dei messaggi per id: preserva i flag di lettura già impostati.
-- ----------------------------------------------------------------------------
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
  -- messaggi già presenti sul server (o vecchi)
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

  -- messaggi nuovi non ancora presenti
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

-- ----------------------------------------------------------------------------
-- PRENOTAZIONE CLIENTE -> SALONE (include la foto del cliente)
-- ----------------------------------------------------------------------------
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

  if coalesce(v_state->'appointments', '[]'::jsonb) @> jsonb_build_array(jsonb_build_object('id', v_id)) then
    return jsonb_build_object('ok', true, 'duplicate', true);
  end if;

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
            ) then (
              select coalesce(jsonb_agg(
                       case when e->>'id' = v_client_id
                              then e || jsonb_build_object(
                                'name', left(coalesce(p_client->>'name', ''), 80),
                                'phone', left(coalesce(p_client->>'phone', ''), 40),
                                'email', left(coalesce(p_client->>'email', ''), 120)
                              )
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

-- ----------------------------------------------------------------------------
-- PROFILO CLIENTE -> SALONE (nome, telefono, email, foto)
-- ----------------------------------------------------------------------------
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
  v_phone := coalesce(nullif(p_profile->>'phone', ''), v_profile.phone, '');
  v_email := coalesce(nullif(p_profile->>'email', ''), v_profile.email, '');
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
    'email', left(v_email, 120)
  );
  if v_photo is not null then
    v_patch := v_patch || jsonb_build_object('photo', v_photo);
  end if;

  v_base := jsonb_build_object(
    'id', v_client_id,
    'name', left(v_name, 80),
    'phone', left(v_phone, 40),
    'email', left(v_email, 120),
    'vip', false
  ) || v_patch;

  -- aggiorna il cliente esistente (mantiene il flag VIP)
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

  -- inserisce il cliente se non esiste ancora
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

-- ----------------------------------------------------------------------------
-- CHAT: CLIENTE -> SALONE
-- ----------------------------------------------------------------------------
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
  v_ts := case
            when p_message->>'ts' ~ '^\d+$' then (p_message->>'ts')::bigint
            else (extract(epoch from now()) * 1000)::bigint
          end;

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

  -- aggiorna / inserisce il cliente nello stato del salone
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

  -- aggiunge il messaggio (idempotente) e la notifica al salone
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

  return jsonb_build_object('ok', true);
end;
$$;

-- ----------------------------------------------------------------------------
-- CHAT: SALONE -> CLIENTE
-- ----------------------------------------------------------------------------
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
  v_ts := case
            when p_message->>'ts' ~ '^\d+$' then (p_message->>'ts')::bigint
            else (extract(epoch from now()) * 1000)::bigint
          end;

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

  return jsonb_build_object('ok', true, 'client', true);
end;
$$;

-- ----------------------------------------------------------------------------
-- CHAT: CONFERME DI LETTURA
-- p_side = 'client' (il cliente legge i messaggi del salone)
-- p_side = 'salon'  (il salone legge i messaggi del cliente)
-- ----------------------------------------------------------------------------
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

  -- copia del salone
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

  -- copia del cliente (messaggi inviati)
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

-- ----------------------------------------------------------------------------
-- SALVATAGGIO STATO SALONE (protegge anche i messaggi dei clienti)
-- ----------------------------------------------------------------------------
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
  v_msgs jsonb;
  v_deleted jsonb;
begin
  if v_uid is null then
    return jsonb_build_object('error', 'auth_required');
  end if;
  if p_state is null or jsonb_typeof(p_state) <> 'object' then
    return jsonb_build_object('error', 'invalid_state');
  end if;

  select role into v_role from public.profiles where id = v_uid;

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

  select coalesce(jsonb_agg(e order by ord), '[]'::jsonb)
  into v_clients
  from jsonb_array_elements(coalesce(v_old->'clients', '[]'::jsonb)) with ordinality as t(e, ord)
  where coalesce(e->>'id', '') like 'cli-%'
    and not exists (
      select 1
      from jsonb_array_elements(coalesce(p_state->'clients', '[]'::jsonb)) x
      where x->>'id' = e->>'id'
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

  -- messaggi: unione, così i messaggi dei clienti non vengono cancellati
  v_msgs := public.merge_chat_messages(
    coalesce(v_old->'messages', '[]'::jsonb),
    coalesce(p_state->'messages', '[]'::jsonb)
  );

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
               v_msgs
             ),
             '{deletedAppointments}',
             v_deleted
           );

  insert into public.user_states (user_id, state, updated_at)
  values (v_uid, v_new, now())
  on conflict (user_id) do update
    set state = excluded.state, updated_at = now();

  return jsonb_build_object('ok', true, 'role', 'salon', 'restored_appointments', jsonb_array_length(v_appts));
end;
$$;

-- ----------------------------------------------------------------------------
-- SALVATAGGIO STATO CLIENTE (protegge messaggi e notifiche dal salone)
-- ----------------------------------------------------------------------------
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

-- ----------------------------------------------------------------------------
-- GRANT
-- ----------------------------------------------------------------------------
grant execute on function public.merge_chat_messages(jsonb, jsonb) to authenticated;
grant execute on function public.push_appointment_to_salon(text, jsonb, jsonb) to authenticated;
grant execute on function public.sync_client_profile_to_salon(text, jsonb) to authenticated;
grant execute on function public.push_chat_message(text, jsonb) to authenticated;
grant execute on function public.push_chat_reply(text, text, jsonb) to authenticated;
grant execute on function public.sync_chat_read(text, text, text) to authenticated;
grant execute on function public.save_salon_state(jsonb) to authenticated;
grant execute on function public.save_client_state(jsonb) to authenticated;
