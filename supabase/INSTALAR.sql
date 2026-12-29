-- Ejecutar una sola vez en el SQL Editor del nuevo proyecto Supabase vacío.
begin;

-- install/01_BASE.sql
-- SOLO para el proyecto NUEVO VACÍO de Dulzor. Ejecutar una sola vez.
create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;



SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;


CREATE SCHEMA IF NOT EXISTS "public";





COMMENT ON SCHEMA "public" IS 'standard public schema';



CREATE OR REPLACE FUNCTION "public"."acknowledge_service_requests"("auth_token" "text", "ids" "uuid"[], "acknowledged_at" timestamp with time zone DEFAULT "now"(), "message" "text" DEFAULT NULL::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare staff_user public.app_users;
begin
  staff_user := public.require_app_user(auth_token);
  if coalesce(array_length(ids, 1), 0) = 0 or array_length(ids, 1) > 50 then raise exception 'Solicitudes invalidas.'; end if;
  return (
    with changed as (
      update public.service_requests set
        status = 'acknowledged', acknowledged_by_user_id = staff_user.id,
        acknowledged_at = acknowledge_service_requests.acknowledged_at,
        message = case when acknowledge_service_requests.message is null then service_requests.message else left(acknowledge_service_requests.message, 1000) end
      where id = any(ids) returning *
    ) select coalesce(jsonb_agg(to_jsonb(changed)), '[]'::jsonb) from changed
  );
end;
$$;





CREATE OR REPLACE FUNCTION "public"."app_is_admin"() RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'extensions'
    AS $$
  select (public.app_user_for_token(public.request_header('x-app-token'))).role = 'admin';
$$;





CREATE OR REPLACE FUNCTION "public"."app_is_authenticated"() RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'extensions'
    AS $$
  select (public.app_user_for_token(public.request_header('x-app-token'))).id is not null;
$$;




SET default_tablespace = '';

SET default_table_access_method = "heap";


CREATE TABLE IF NOT EXISTS "public"."app_users" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "full_name" "text" NOT NULL,
    "username" "text" NOT NULL,
    "pin_hash" "text" NOT NULL,
    "role" "text" DEFAULT 'waiter'::"text" NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "last_login_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "app_users_role_check" CHECK (("role" = ANY (ARRAY['admin'::"text", 'waiter'::"text"]))),
    CONSTRAINT "app_users_username_check" CHECK (("username" ~ '^[a-z0-9._-]{3,40}$'::"text"))
);





CREATE OR REPLACE FUNCTION "public"."app_user_for_token"("token" "text") RETURNS "public"."app_users"
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'extensions'
    AS $$
  select u
  from public.auth_sessions s
  join public.app_users u on u.id = s.user_id
  where s.token_hash = encode(digest(token, 'sha256'), 'hex')
    and s.expires_at > now()
    and u.is_active
  limit 1;
$$;





CREATE OR REPLACE FUNCTION "public"."broadcast_table_refresh"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'realtime'
    AS $$
declare affected_table uuid;
begin
  affected_table := case when tg_op = 'DELETE' then old.table_id else new.table_id end;
  perform realtime.send(jsonb_build_object('table_id', affected_table), 'refresh', 'admin', false);
  if affected_table is not null then
    perform realtime.send(jsonb_build_object('table_id', affected_table), 'refresh', 'table:' || affected_table::text, false);
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;





CREATE OR REPLACE FUNCTION "public"."chat_client_can_access"("p_table_id" "uuid", "p_session_id" "uuid", "p_table_access_code" "text") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select public.valid_table_access(p_table_id, p_table_access_code) and exists (
    select 1
    from public.restaurant_tables rt
    join public.table_sessions ts on ts.table_id = rt.id
    where rt.id = p_table_id
      and ts.id = p_session_id
      and ts.status = 'open'
  );
$$;





CREATE OR REPLACE FUNCTION "public"."chat_staff_user"("p_auth_token" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  staff jsonb;
begin
  if coalesce(p_auth_token, '') = '' then return null; end if;
  select to_jsonb(public.get_current_user(p_auth_token)) into staff;
  if coalesce((staff->>'is_active')::boolean, false) is not true then return null; end if;
  return staff;
exception when others then
  return null;
end;
$$;





CREATE OR REPLACE FUNCTION "public"."cleanup_old_data"("auth_token" "text", "retention_days" integer DEFAULT 90) RETURNS integer
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare removed integer;
begin
  perform public.require_admin(auth_token);
  if retention_days < 7 then raise exception 'La retencion minima es de 7 dias.'; end if;
  delete from public.table_sessions where status in ('closed','cancelled') and closed_at < now() - make_interval(days => retention_days);
  get diagnostics removed = row_count;
  delete from public.auth_sessions where expires_at <= now();
  return removed;
end;
$$;





CREATE OR REPLACE FUNCTION "public"."close_chat_session"("p_session_id" "uuid", "p_auth_token" "text" DEFAULT ''::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  staff jsonb;
  deleted_count integer;
begin
  staff := public.chat_staff_user(p_auth_token);
  if staff is null then raise exception 'Usuario administrativo no autorizado'; end if;
  delete from public.chat_messages cm where cm.session_id = p_session_id;
  get diagnostics deleted_count = row_count;
  return jsonb_build_object('closed', true, 'deleted', deleted_count);
end;
$$;





CREATE OR REPLACE FUNCTION "public"."create_service_request"("request_id" "uuid", "table_id" "uuid", "table_access_code" "text", "request_type" "text", "message" "text" DEFAULT ''::"text", "session_id" "uuid" DEFAULT NULL::"uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare current_session public.table_sessions; saved public.service_requests; was_duplicate boolean := false;
begin
  if not public.valid_table_access(table_id, table_access_code) then raise exception 'QR de mesa invalido.'; end if;
  if request_type not in ('waiter','bill','other') then raise exception 'Tipo de solicitud no permitido.'; end if;
  select * into saved from public.service_requests r where r.id = request_id;
  if saved.id is not null then return jsonb_build_object('request', to_jsonb(saved), 'duplicate', true); end if;
  select * into current_session from public.table_sessions s
    where s.table_id = create_service_request.table_id and s.status = 'open' limit 1;
  if current_session.id is null then
    insert into public.table_sessions(table_id) values (create_service_request.table_id)
    on conflict (table_id) where status = 'open' do update set table_id = excluded.table_id
    returning * into current_session;
  end if;
  insert into public.service_requests(id, table_id, session_id, request_type, message)
  values (request_id, table_id, current_session.id, request_type, left(coalesce(message,''), 1000))
  returning * into saved;
  return jsonb_build_object('request', to_jsonb(saved), 'duplicate', was_duplicate);
end;
$$;





CREATE OR REPLACE FUNCTION "public"."create_service_requests_batch"("requests" "jsonb") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare event jsonb; result jsonb; results jsonb := '[]'::jsonb;
begin
  if jsonb_typeof(requests) <> 'array' or jsonb_array_length(requests) > 50 then raise exception 'Lote de solicitudes invalido.'; end if;
  for event in select value from jsonb_array_elements(requests) loop
    result := public.create_service_request(
      (event->>'request_id')::uuid, (event->>'table_id')::uuid, event->>'table_access_code',
      event->>'request_type', coalesce(event->>'message',''), nullif(event->>'session_id','')::uuid
    );
    results := results || jsonb_build_array(result);
  end loop;
  return jsonb_build_object('results', results);
end;
$$;





CREATE OR REPLACE FUNCTION "public"."delete_user"("auth_token" "text", "user_id" "uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'extensions'
    AS $$
declare
  actor public.app_users;
  target public.app_users;
begin
  actor := public.require_admin(auth_token);
  select * into target from public.app_users where id = user_id;
  if target.id is null then return jsonb_build_object('deleted', false, 'reason', 'not_found'); end if;
  if target.id = actor.id then raise exception 'No puedes eliminar tu propio usuario mientras tienes la sesion abierta.'; end if;
  if target.role = 'admin' and target.is_active
     and not exists(select 1 from public.app_users u where u.id <> target.id and u.role = 'admin' and u.is_active) then
    raise exception 'No puedes eliminar el ultimo administrador activo.';
  end if;
  delete from public.app_users where id = target.id;
  return jsonb_build_object('deleted', true, 'id', target.id, 'full_name', target.full_name);
end;
$$;





CREATE OR REPLACE FUNCTION "public"."get_admin_snapshot"("auth_token" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  perform public.require_app_user(auth_token);
  return jsonb_build_object(
    'requests', (
      select coalesce(jsonb_agg(
        to_jsonb(r) || jsonb_build_object(
          'restaurant_tables', jsonb_build_object('table_number', t.table_number, 'table_name', t.table_name),
          'acknowledged_by_user', case when u.id is null then null else public.public_user(u) end
        ) order by r.created_at desc), '[]'::jsonb)
      from public.service_requests r
      join public.restaurant_tables t on t.id = r.table_id
      left join public.app_users u on u.id = r.acknowledged_by_user_id
      where r.status in ('pending', 'acknowledged')
    ),
    'sessions', (
      select coalesce(jsonb_agg(
        to_jsonb(s) || jsonb_build_object(
          'restaurant_tables', case when t.id is null then null else jsonb_build_object('table_number', t.table_number, 'table_name', t.table_name) end,
          'assigned_waiter', case when u.id is null then null else public.public_user(u) end,
          'session_items', (
            select coalesce(jsonb_agg(
              to_jsonb(i) || jsonb_build_object('created_by_user', case when cu.id is null then null else public.public_user(cu) end)
              order by i.created_at
            ), '[]'::jsonb)
            from public.session_items i
            left join public.app_users cu on cu.id = i.created_by_user_id
            where i.session_id = s.id
          )
        ) order by s.opened_at desc), '[]'::jsonb)
      from public.table_sessions s
      left join public.restaurant_tables t on t.id = s.table_id
      left join public.app_users u on u.id = s.assigned_waiter_id
      where s.status = 'open'
    )
  );
end;
$$;





CREATE OR REPLACE FUNCTION "public"."get_bootstrap_data"("auth_token" "text" DEFAULT ''::"text", "table_access_code" "text" DEFAULT ''::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'extensions'
    AS $$
declare tables_json jsonb;
begin
  if (public.app_user_for_token(auth_token)).id is not null then
    select coalesce(jsonb_agg(to_jsonb(t) order by t.table_number), '[]'::jsonb) into tables_json
    from public.restaurant_tables t;
  elsif table_access_code <> '' then
    select coalesce(jsonb_agg(to_jsonb(t) order by t.table_number), '[]'::jsonb) into tables_json
    from public.restaurant_tables t where t.qr_code = table_access_code and t.is_active;
  else
    select coalesce(jsonb_agg(to_jsonb(t) order by t.table_number), '[]'::jsonb) into tables_json
    from public.restaurant_tables t where t.is_active;
  end if;
  return jsonb_build_object(
    'business', (select to_jsonb(b) from public.business_settings b where b.is_primary limit 1),
    'tables', tables_json,
    'categories', (select coalesce(jsonb_agg(to_jsonb(c) order by c.sort_order), '[]'::jsonb) from public.menu_categories c where c.is_active),
    'items', (select coalesce(jsonb_agg(to_jsonb(i) || jsonb_build_object('menu_categories', jsonb_build_object('name', c.name)) order by i.sort_order), '[]'::jsonb)
              from public.menu_items i left join public.menu_categories c on c.id = i.category_id where i.is_available)
  );
end;
$$;





CREATE OR REPLACE FUNCTION "public"."get_client_snapshot"("session_id" "uuid", "table_id" "uuid", "table_access_code" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if not public.valid_table_access(table_id, table_access_code) then raise exception 'QR de mesa invalido.'; end if;
  if not exists(select 1 from public.table_sessions s where s.id = session_id and s.table_id = get_client_snapshot.table_id) then
    return jsonb_build_object('sessionItems', '[]'::jsonb, 'requests', '[]'::jsonb);
  end if;
  return jsonb_build_object(
    'sessionItems', (select coalesce(jsonb_agg(to_jsonb(i) order by i.created_at desc), '[]'::jsonb) from public.session_items i where i.session_id = get_client_snapshot.session_id and i.status <> 'cancelled'),
    'requests', (select coalesce(jsonb_agg(to_jsonb(r) order by r.created_at desc), '[]'::jsonb) from public.service_requests r where r.session_id = get_client_snapshot.session_id)
  );
end;
$$;





CREATE OR REPLACE FUNCTION "public"."get_client_table_state"("table_id" "uuid", "table_access_code" "text", "ensure_session" boolean DEFAULT true) RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare current_session public.table_sessions; items_json jsonb; requests_json jsonb;
begin
  if not public.valid_table_access(table_id, table_access_code) then raise exception 'QR de mesa invalido.'; end if;
  select * into current_session from public.table_sessions s where s.table_id = get_client_table_state.table_id and s.status = 'open' limit 1;
  if current_session.id is null and ensure_session then
    insert into public.table_sessions(table_id) values (get_client_table_state.table_id)
    on conflict (table_id) where status = 'open' do update set table_id = excluded.table_id
    returning * into current_session;
  end if;
  if current_session.id is null then
    return jsonb_build_object('session', null, 'sessionItems', '[]'::jsonb, 'requests', '[]'::jsonb, 'hasAccount', false, 'subtotal', 0);
  end if;
  select coalesce(jsonb_agg(to_jsonb(i) order by i.created_at desc), '[]'::jsonb) into items_json
    from public.session_items i where i.session_id = current_session.id and i.status <> 'cancelled';
  select coalesce(jsonb_agg(to_jsonb(r) order by r.created_at desc), '[]'::jsonb) into requests_json
    from public.service_requests r where r.session_id = current_session.id;
  return jsonb_build_object(
    'session', to_jsonb(current_session), 'sessionItems', items_json, 'requests', requests_json,
    'hasAccount', jsonb_array_length(items_json) > 0,
    'subtotal', coalesce((select sum(i.quantity * i.unit_price) from public.session_items i where i.session_id = current_session.id and i.status <> 'cancelled'), 0)
  );
end;
$$;





CREATE OR REPLACE FUNCTION "public"."get_current_user"("auth_token" "text") RETURNS "jsonb"
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'extensions'
    AS $$
  select public.public_user(public.require_app_user(auth_token));
$$;





CREATE OR REPLACE FUNCTION "public"."list_chat_messages"("p_session_id" "uuid", "p_table_id" "uuid" DEFAULT NULL::"uuid", "p_table_access_code" "text" DEFAULT ''::"text", "p_auth_token" "text" DEFAULT ''::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  staff jsonb;
  result jsonb;
begin
  staff := public.chat_staff_user(p_auth_token);
  if staff is null and not public.chat_client_can_access(p_table_id, p_session_id, p_table_access_code) then
    raise exception 'Acceso al chat no autorizado';
  end if;
  select jsonb_build_object('messages', coalesce(jsonb_agg(to_jsonb(cm) order by cm.created_at), '[]'::jsonb))
    into result
  from public.chat_messages cm
  where cm.session_id = p_session_id;
  return result;
end;
$$;





CREATE OR REPLACE FUNCTION "public"."list_users"("auth_token" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'extensions'
    AS $$
begin
  perform public.require_admin(auth_token);
  return (select coalesce(jsonb_agg(public.public_user(u) order by u.full_name), '[]'::jsonb) from public.app_users u);
end;
$$;





CREATE OR REPLACE FUNCTION "public"."login"("username" "text", "pin" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'extensions'
    AS $_$
declare
  normalized text := lower(trim($1));
  found_user public.app_users;
  attempt public.login_attempts;
  raw_token text;
  expiry timestamptz := now() + interval '12 hours';
begin
  select a.* into attempt from public.login_attempts a where a.username = normalized;
  if attempt.blocked_until > now() then return null; end if;

  select u.* into found_user
  from public.app_users u
  where u.username = normalized and u.is_active
  limit 1;

  if found_user.id is null or crypt($2, found_user.pin_hash) <> found_user.pin_hash then
    insert into public.login_attempts(username, attempts, blocked_until)
    values (normalized, 1, null)
    on conflict on constraint login_attempts_pkey do update set
      attempts = case when login_attempts.blocked_until <= now() then 1 else login_attempts.attempts + 1 end,
      blocked_until = case when login_attempts.attempts + 1 >= 8 then now() + interval '5 minutes' else login_attempts.blocked_until end,
      updated_at = now();
    return null;
  end if;

  delete from public.login_attempts a where a.username = normalized;
  delete from public.auth_sessions s where s.expires_at <= now();
  raw_token := encode(gen_random_bytes(32), 'hex');
  insert into public.auth_sessions(user_id, token_hash, expires_at)
  values (found_user.id, encode(digest(raw_token, 'sha256'), 'hex'), expiry);
  update public.app_users u set last_login_at = now() where u.id = found_user.id returning u.* into found_user;
  return jsonb_build_object('token', raw_token, 'expires_at', expiry, 'user', public.public_user(found_user));
end;
$_$;





CREATE OR REPLACE FUNCTION "public"."logout"("auth_token" "text") RETURNS boolean
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'extensions'
    AS $$
begin
  delete from public.auth_sessions where token_hash = encode(digest(auth_token, 'sha256'), 'hex');
  return true;
end;
$$;





CREATE OR REPLACE FUNCTION "public"."normalize_client_item"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
declare catalog_item public.menu_items;
begin
  if not public.app_is_authenticated() then
    new.status := 'pending';
    new.created_by_user_id := null;
    new.updated_by_user_id := null;
    new.quantity := greatest(1, least(100, new.quantity));
    new.notes := left(coalesce(new.notes, ''), 500);
    if new.menu_item_id is not null then
      select * into catalog_item from public.menu_items i where i.id = new.menu_item_id and i.is_available;
      if catalog_item.id is null then raise exception 'Producto no disponible.'; end if;
      new.item_name := catalog_item.name;
      new.unit_price := catalog_item.price;
    else
      new.item_name := left(coalesce(new.item_name, 'Producto'), 160);
      new.unit_price := greatest(0, least(10000000, new.unit_price));
    end if;
  end if;
  return new;
end;
$$;





CREATE OR REPLACE FUNCTION "public"."normalize_client_session"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
begin
  if not public.app_is_authenticated() then
    new.status := 'open';
    new.payer_name := null;
    new.assigned_waiter_id := null;
    new.closed_at := null;
    new.subtotal := 0; new.discount := 0; new.tax := 0; new.service_fee := 0; new.total := 0;
    new.payment_method := null; new.notes := null;
  end if;
  return new;
end;
$$;





CREATE OR REPLACE FUNCTION "public"."public_user"("user_value" "public"."app_users") RETURNS "jsonb"
    LANGUAGE "sql" IMMUTABLE
    SET "search_path" TO 'public'
    AS $$
  select jsonb_build_object(
    'id', user_value.id, 'full_name', user_value.full_name, 'username', user_value.username,
    'role', user_value.role, 'is_active', user_value.is_active,
    'last_login_at', user_value.last_login_at, 'created_at', user_value.created_at,
    'updated_at', user_value.updated_at
  );
$$;





CREATE OR REPLACE FUNCTION "public"."request_header"("header_name" "text") RETURNS "text"
    LANGUAGE "sql" STABLE
    SET "search_path" TO 'public'
    AS $$
  select coalesce(nullif(current_setting('request.headers', true), '')::jsonb ->> lower(header_name), '');
$$;





CREATE OR REPLACE FUNCTION "public"."require_admin"("token" "text") RETURNS "public"."app_users"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'extensions'
    AS $$
declare result public.app_users;
begin
  result := public.require_app_user(token);
  if result.role <> 'admin' then raise exception 'Permiso exclusivo de administrador.'; end if;
  return result;
end;
$$;





CREATE OR REPLACE FUNCTION "public"."require_app_user"("token" "text") RETURNS "public"."app_users"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'extensions'
    AS $$
declare result public.app_users;
begin
  result := public.app_user_for_token(token);
  if result.id is null then raise exception 'Sesion vencida o autenticacion requerida.'; end if;
  return result;
end;
$$;





CREATE OR REPLACE FUNCTION "public"."resolve_bill"("request_id" "uuid", "table_id" "uuid", "table_access_code" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare saved public.service_requests;
begin
  if not public.valid_table_access(table_id, table_access_code) then raise exception 'QR de mesa invalido.'; end if;
  update public.service_requests set status = 'resolved', resolved_at = now()
  where id = request_id and service_requests.table_id = resolve_bill.table_id and request_type = 'bill'
  returning * into saved;
  if saved.id is null then raise exception 'Cuenta no encontrada para esta mesa.'; end if;
  return to_jsonb(saved);
end;
$$;





CREATE OR REPLACE FUNCTION "public"."save_user"("auth_token" "text", "id" "uuid", "full_name" "text", "username" "text", "pin" "text" DEFAULT ''::"text", "role" "text" DEFAULT 'waiter'::"text", "is_active" boolean DEFAULT true) RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'extensions'
    AS $_$
declare
  saved public.app_users;
  current_row public.app_users;
begin
  perform public.require_admin($1);

  if trim($3) = '' or lower(trim($4)) !~ '^[a-z0-9._-]{3,40}$' then
    raise exception 'Nombre o usuario invalido.';
  end if;
  if $5 <> '' and $5 !~ '^[0-9]{4,12}$' then
    raise exception 'El PIN debe tener entre 4 y 12 digitos.';
  end if;

  select u.* into current_row
  from public.app_users u
  where u.id = $2;

  if current_row.id is null and $5 = '' then
    raise exception 'El PIN es obligatorio para un usuario nuevo.';
  end if;
  if current_row.role = 'admin' and ($6 <> 'admin' or not $7)
     and not exists (
       select 1 from public.app_users u
       where u.id <> current_row.id and u.role = 'admin' and u.is_active
     ) then
    raise exception 'No puedes desactivar o cambiar el rol del ultimo administrador.';
  end if;

  insert into public.app_users(id, full_name, username, pin_hash, role, is_active)
  values (
    $2,
    trim($3),
    lower(trim($4)),
    crypt($5, gen_salt('bf', 10)),
    case when $6 = 'admin' then 'admin' else 'waiter' end,
    $7
  )
  on conflict on constraint app_users_pkey do update set
    full_name = excluded.full_name,
    username = excluded.username,
    role = excluded.role,
    is_active = excluded.is_active,
    pin_hash = case when $5 <> '' then crypt($5, gen_salt('bf', 10)) else app_users.pin_hash end
  returning * into saved;

  return public.public_user(saved);
exception
  when unique_violation then
    raise exception 'Ese nombre de usuario ya esta en uso.';
end;
$_$;





CREATE OR REPLACE FUNCTION "public"."send_chat_message"("p_message_id" "uuid", "p_session_id" "uuid", "p_table_id" "uuid" DEFAULT NULL::"uuid", "p_sender_type" "text" DEFAULT 'client'::"text", "p_body" "text" DEFAULT ''::"text", "p_table_access_code" "text" DEFAULT ''::"text", "p_auth_token" "text" DEFAULT ''::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  staff jsonb;
  saved public.chat_messages;
  effective_sender text;
begin
  staff := public.chat_staff_user(p_auth_token);
  effective_sender := lower(coalesce(p_sender_type, 'client'));
  if effective_sender in ('staff', 'system') then
    if staff is null then raise exception 'Usuario administrativo no autorizado'; end if;
  elsif effective_sender = 'client' then
    if not public.chat_client_can_access(p_table_id, p_session_id, p_table_access_code) then raise exception 'Mesa no autorizada'; end if;
  else
    raise exception 'Remitente invalido';
  end if;
  insert into public.chat_messages(id, session_id, table_id, sender_type, sender_user_id, sender_name, body)
  values (
    coalesce(p_message_id, gen_random_uuid()), p_session_id, p_table_id, effective_sender,
    case when staff is null then null else nullif(staff->>'id', '')::uuid end,
    case when effective_sender = 'client' then 'Cliente' when effective_sender = 'system' then 'Sistema' else coalesce(staff->>'full_name', staff->>'username', 'Equipo') end,
    left(trim(p_body), 600)
  )
  on conflict (id) do update set body = excluded.body
  returning * into saved;
  return jsonb_build_object('message', to_jsonb(saved));
end;
$$;





CREATE OR REPLACE FUNCTION "public"."set_updated_at"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
begin
  new.updated_at = now();
  return new;
end;
$$;





CREATE OR REPLACE FUNCTION "public"."valid_table_access"("table_value" "uuid", "code_value" "text") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select exists(
    select 1 from public.restaurant_tables t
    where t.id = table_value and t.qr_code = code_value and t.is_active
  );
$$;





CREATE OR REPLACE FUNCTION "public"."valid_table_header"("table_value" "uuid") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select table_value::text = public.request_header('x-table-id')
     and public.valid_table_access(table_value, public.request_header('x-table-code'));
$$;





CREATE TABLE IF NOT EXISTS "public"."auth_sessions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "token_hash" "text" NOT NULL,
    "expires_at" timestamp with time zone NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);





CREATE TABLE IF NOT EXISTS "public"."business_settings" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "is_primary" boolean DEFAULT true NOT NULL,
    "business_name" "text" DEFAULT 'Tu restaurante'::"text" NOT NULL,
    "subtitle" "text" DEFAULT 'Servicio a la mesa rapido y claro'::"text",
    "logo_url" "text",
    "cover_url" "text",
    "accent_color" "text" DEFAULT '#f05a28'::"text" NOT NULL,
    "currency" "text" DEFAULT 'COP'::"text" NOT NULL,
    "tax_rate" numeric(8,4) DEFAULT 0 NOT NULL,
    "service_fee" numeric(8,4) DEFAULT 0 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);





CREATE TABLE IF NOT EXISTS "public"."chat_messages" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "session_id" "uuid" NOT NULL,
    "table_id" "uuid",
    "sender_type" "text" NOT NULL,
    "sender_user_id" "uuid",
    "sender_name" "text" DEFAULT ''::"text" NOT NULL,
    "body" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "chat_messages_body_check" CHECK ((("char_length"("body") >= 1) AND ("char_length"("body") <= 600))),
    CONSTRAINT "chat_messages_sender_type_check" CHECK (("sender_type" = ANY (ARRAY['client'::"text", 'staff'::"text", 'system'::"text"])))
);





CREATE TABLE IF NOT EXISTS "public"."login_attempts" (
    "username" "text" NOT NULL,
    "attempts" integer DEFAULT 0 NOT NULL,
    "blocked_until" timestamp with time zone,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);





CREATE TABLE IF NOT EXISTS "public"."menu_categories" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "name" "text" NOT NULL,
    "sort_order" integer DEFAULT 0 NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);





CREATE TABLE IF NOT EXISTS "public"."menu_items" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "category_id" "uuid",
    "name" "text" NOT NULL,
    "description" "text",
    "price" numeric(12,2) DEFAULT 0 NOT NULL,
    "image_url" "text",
    "is_available" boolean DEFAULT true NOT NULL,
    "sort_order" integer DEFAULT 0 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "menu_items_price_check" CHECK (("price" >= (0)::numeric))
);





CREATE TABLE IF NOT EXISTS "public"."restaurant_tables" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "table_number" integer NOT NULL,
    "table_name" "text",
    "qr_code" "text" NOT NULL,
    "qr_image_url" "text",
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "restaurant_tables_table_number_check" CHECK (("table_number" > 0))
);





CREATE TABLE IF NOT EXISTS "public"."service_requests" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "table_id" "uuid" NOT NULL,
    "session_id" "uuid" NOT NULL,
    "request_type" "text" DEFAULT 'waiter'::"text" NOT NULL,
    "message" "text",
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "acknowledged_by_user_id" "uuid",
    "acknowledged_at" timestamp with time zone,
    "resolved_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "service_requests_message_check" CHECK (("char_length"(COALESCE("message", ''::"text")) <= 1000)),
    CONSTRAINT "service_requests_request_type_check" CHECK (("request_type" = ANY (ARRAY['waiter'::"text", 'bill'::"text", 'other'::"text"]))),
    CONSTRAINT "service_requests_status_check" CHECK (("status" = ANY (ARRAY['pending'::"text", 'acknowledged'::"text", 'resolved'::"text", 'cancelled'::"text"])))
);





CREATE TABLE IF NOT EXISTS "public"."session_items" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "session_id" "uuid" NOT NULL,
    "table_id" "uuid",
    "menu_item_id" "uuid",
    "item_name" "text" NOT NULL,
    "quantity" integer DEFAULT 1 NOT NULL,
    "unit_price" numeric(12,2) DEFAULT 0 NOT NULL,
    "notes" "text",
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "created_by_user_id" "uuid",
    "updated_by_user_id" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "session_items_item_name_check" CHECK (("char_length"("item_name") <= 160)),
    CONSTRAINT "session_items_notes_check" CHECK (("char_length"(COALESCE("notes", ''::"text")) <= 500)),
    CONSTRAINT "session_items_quantity_check" CHECK ((("quantity" >= 1) AND ("quantity" <= 100))),
    CONSTRAINT "session_items_status_check" CHECK (("status" = ANY (ARRAY['pending'::"text", 'served'::"text", 'cancelled'::"text"]))),
    CONSTRAINT "session_items_unit_price_check" CHECK ((("unit_price" >= (0)::numeric) AND ("unit_price" <= (10000000)::numeric)))
);





CREATE TABLE IF NOT EXISTS "public"."table_sessions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "table_id" "uuid",
    "status" "text" DEFAULT 'open'::"text" NOT NULL,
    "payer_name" "text",
    "assigned_waiter_id" "uuid",
    "opened_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "closed_at" timestamp with time zone,
    "subtotal" numeric(12,2) DEFAULT 0 NOT NULL,
    "discount" numeric(12,2) DEFAULT 0 NOT NULL,
    "tax" numeric(12,2) DEFAULT 0 NOT NULL,
    "service_fee" numeric(12,2) DEFAULT 0 NOT NULL,
    "total" numeric(12,2) DEFAULT 0 NOT NULL,
    "payment_method" "text",
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "sale_channel" "text" DEFAULT 'table'::"text" NOT NULL,
    CONSTRAINT "table_sessions_sale_channel_check" CHECK (("sale_channel" = ANY (ARRAY['table'::"text", 'walk_in'::"text"]))),
    CONSTRAINT "table_sessions_status_check" CHECK (("status" = ANY (ARRAY['open'::"text", 'closed'::"text", 'cancelled'::"text"])))
);





ALTER TABLE ONLY "public"."app_users"
    ADD CONSTRAINT "app_users_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."app_users"
    ADD CONSTRAINT "app_users_username_key" UNIQUE ("username");



ALTER TABLE ONLY "public"."auth_sessions"
    ADD CONSTRAINT "auth_sessions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."auth_sessions"
    ADD CONSTRAINT "auth_sessions_token_hash_key" UNIQUE ("token_hash");



ALTER TABLE ONLY "public"."business_settings"
    ADD CONSTRAINT "business_settings_is_primary_key" UNIQUE ("is_primary");



ALTER TABLE ONLY "public"."business_settings"
    ADD CONSTRAINT "business_settings_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."chat_messages"
    ADD CONSTRAINT "chat_messages_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."login_attempts"
    ADD CONSTRAINT "login_attempts_pkey" PRIMARY KEY ("username");



ALTER TABLE ONLY "public"."menu_categories"
    ADD CONSTRAINT "menu_categories_name_key" UNIQUE ("name");



ALTER TABLE ONLY "public"."menu_categories"
    ADD CONSTRAINT "menu_categories_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."menu_items"
    ADD CONSTRAINT "menu_items_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."restaurant_tables"
    ADD CONSTRAINT "restaurant_tables_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."restaurant_tables"
    ADD CONSTRAINT "restaurant_tables_qr_code_key" UNIQUE ("qr_code");



ALTER TABLE ONLY "public"."restaurant_tables"
    ADD CONSTRAINT "restaurant_tables_table_number_key" UNIQUE ("table_number");



ALTER TABLE ONLY "public"."service_requests"
    ADD CONSTRAINT "service_requests_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."session_items"
    ADD CONSTRAINT "session_items_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."table_sessions"
    ADD CONSTRAINT "table_sessions_pkey" PRIMARY KEY ("id");



CREATE INDEX "chat_messages_session_created_idx" ON "public"."chat_messages" USING "btree" ("session_id", "created_at");



CREATE INDEX "idx_auth_token" ON "public"."auth_sessions" USING "btree" ("token_hash", "expires_at");



CREATE INDEX "idx_items_session" ON "public"."session_items" USING "btree" ("session_id", "created_at" DESC);



CREATE INDEX "idx_requests_session" ON "public"."service_requests" USING "btree" ("session_id", "created_at" DESC);



CREATE INDEX "idx_requests_status" ON "public"."service_requests" USING "btree" ("status", "created_at" DESC);



CREATE INDEX "idx_sessions_table_status" ON "public"."table_sessions" USING "btree" ("table_id", "status");



CREATE UNIQUE INDEX "one_open_session_per_table" ON "public"."table_sessions" USING "btree" ("table_id") WHERE ("status" = 'open'::"text");



CREATE OR REPLACE TRIGGER "broadcast_items" AFTER INSERT OR DELETE OR UPDATE ON "public"."session_items" FOR EACH ROW EXECUTE FUNCTION "public"."broadcast_table_refresh"();



CREATE OR REPLACE TRIGGER "broadcast_requests" AFTER INSERT OR DELETE OR UPDATE ON "public"."service_requests" FOR EACH ROW EXECUTE FUNCTION "public"."broadcast_table_refresh"();



CREATE OR REPLACE TRIGGER "broadcast_sessions" AFTER INSERT OR DELETE OR UPDATE ON "public"."table_sessions" FOR EACH ROW EXECUTE FUNCTION "public"."broadcast_table_refresh"();



CREATE OR REPLACE TRIGGER "normalize_client_item" BEFORE INSERT ON "public"."session_items" FOR EACH ROW EXECUTE FUNCTION "public"."normalize_client_item"();



CREATE OR REPLACE TRIGGER "normalize_client_session" BEFORE INSERT ON "public"."table_sessions" FOR EACH ROW EXECUTE FUNCTION "public"."normalize_client_session"();



CREATE OR REPLACE TRIGGER "set_updated_at" BEFORE UPDATE ON "public"."app_users" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "set_updated_at" BEFORE UPDATE ON "public"."auth_sessions" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "set_updated_at" BEFORE UPDATE ON "public"."business_settings" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "set_updated_at" BEFORE UPDATE ON "public"."login_attempts" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "set_updated_at" BEFORE UPDATE ON "public"."menu_categories" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "set_updated_at" BEFORE UPDATE ON "public"."menu_items" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "set_updated_at" BEFORE UPDATE ON "public"."restaurant_tables" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "set_updated_at" BEFORE UPDATE ON "public"."service_requests" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "set_updated_at" BEFORE UPDATE ON "public"."session_items" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "set_updated_at" BEFORE UPDATE ON "public"."table_sessions" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



ALTER TABLE ONLY "public"."auth_sessions"
    ADD CONSTRAINT "auth_sessions_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."app_users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."chat_messages"
    ADD CONSTRAINT "chat_messages_session_id_fkey" FOREIGN KEY ("session_id") REFERENCES "public"."table_sessions"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."chat_messages"
    ADD CONSTRAINT "chat_messages_table_id_fkey" FOREIGN KEY ("table_id") REFERENCES "public"."restaurant_tables"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."menu_items"
    ADD CONSTRAINT "menu_items_category_id_fkey" FOREIGN KEY ("category_id") REFERENCES "public"."menu_categories"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."service_requests"
    ADD CONSTRAINT "service_requests_acknowledged_by_user_id_fkey" FOREIGN KEY ("acknowledged_by_user_id") REFERENCES "public"."app_users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."service_requests"
    ADD CONSTRAINT "service_requests_session_id_fkey" FOREIGN KEY ("session_id") REFERENCES "public"."table_sessions"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."service_requests"
    ADD CONSTRAINT "service_requests_table_id_fkey" FOREIGN KEY ("table_id") REFERENCES "public"."restaurant_tables"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."session_items"
    ADD CONSTRAINT "session_items_created_by_user_id_fkey" FOREIGN KEY ("created_by_user_id") REFERENCES "public"."app_users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."session_items"
    ADD CONSTRAINT "session_items_menu_item_id_fkey" FOREIGN KEY ("menu_item_id") REFERENCES "public"."menu_items"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."session_items"
    ADD CONSTRAINT "session_items_session_id_fkey" FOREIGN KEY ("session_id") REFERENCES "public"."table_sessions"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."session_items"
    ADD CONSTRAINT "session_items_table_id_fkey" FOREIGN KEY ("table_id") REFERENCES "public"."restaurant_tables"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."session_items"
    ADD CONSTRAINT "session_items_updated_by_user_id_fkey" FOREIGN KEY ("updated_by_user_id") REFERENCES "public"."app_users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."table_sessions"
    ADD CONSTRAINT "table_sessions_assigned_waiter_id_fkey" FOREIGN KEY ("assigned_waiter_id") REFERENCES "public"."app_users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."table_sessions"
    ADD CONSTRAINT "table_sessions_table_id_fkey" FOREIGN KEY ("table_id") REFERENCES "public"."restaurant_tables"("id") ON DELETE CASCADE;



CREATE POLICY "admin_business_all" ON "public"."business_settings" TO "anon" USING ("public"."app_is_admin"()) WITH CHECK ("public"."app_is_admin"());



CREATE POLICY "admin_categories_all" ON "public"."menu_categories" TO "anon" USING ("public"."app_is_admin"()) WITH CHECK ("public"."app_is_admin"());



CREATE POLICY "admin_items_all" ON "public"."menu_items" TO "anon" USING ("public"."app_is_admin"()) WITH CHECK ("public"."app_is_admin"());



CREATE POLICY "admin_tables_all" ON "public"."restaurant_tables" TO "anon" USING ("public"."app_is_admin"()) WITH CHECK ("public"."app_is_admin"());



ALTER TABLE "public"."app_users" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."auth_sessions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."business_settings" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."chat_messages" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."login_attempts" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."menu_categories" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."menu_items" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "public_business_read" ON "public"."business_settings" FOR SELECT TO "anon" USING (true);



CREATE POLICY "public_categories_read" ON "public"."menu_categories" FOR SELECT TO "anon" USING (("is_active" OR "public"."app_is_authenticated"()));



CREATE POLICY "public_items_read" ON "public"."menu_items" FOR SELECT TO "anon" USING (("is_available" OR "public"."app_is_authenticated"()));



ALTER TABLE "public"."restaurant_tables" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "scoped_items_insert" ON "public"."session_items" FOR INSERT TO "anon" WITH CHECK (("public"."app_is_authenticated"() OR ("public"."valid_table_header"("table_id") AND (EXISTS ( SELECT 1
   FROM "public"."table_sessions" "s"
  WHERE (("s"."id" = "session_items"."session_id") AND ("s"."table_id" = "session_items"."table_id") AND ("s"."status" = 'open'::"text")))))));



CREATE POLICY "scoped_items_read" ON "public"."session_items" FOR SELECT TO "anon" USING (("public"."app_is_authenticated"() OR "public"."valid_table_header"("table_id")));



CREATE POLICY "scoped_requests_read" ON "public"."service_requests" FOR SELECT TO "anon" USING (("public"."app_is_authenticated"() OR "public"."valid_table_header"("table_id")));



CREATE POLICY "scoped_sessions_insert" ON "public"."table_sessions" FOR INSERT TO "anon" WITH CHECK (("public"."app_is_authenticated"() OR ("public"."valid_table_header"("table_id") AND ("status" = 'open'::"text"))));



CREATE POLICY "scoped_sessions_read" ON "public"."table_sessions" FOR SELECT TO "anon" USING (("public"."app_is_authenticated"() OR ("public"."valid_table_header"("table_id") AND ("status" = 'open'::"text"))));



CREATE POLICY "scoped_tables_read" ON "public"."restaurant_tables" FOR SELECT TO "anon" USING (("public"."app_is_authenticated"() OR "public"."valid_table_header"("id")));



ALTER TABLE "public"."service_requests" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."session_items" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "staff_items_delete" ON "public"."session_items" FOR DELETE TO "anon" USING ("public"."app_is_authenticated"());



CREATE POLICY "staff_items_update" ON "public"."session_items" FOR UPDATE TO "anon" USING ("public"."app_is_authenticated"()) WITH CHECK ("public"."app_is_authenticated"());



CREATE POLICY "staff_requests_delete" ON "public"."service_requests" FOR DELETE TO "anon" USING ("public"."app_is_authenticated"());



CREATE POLICY "staff_requests_update" ON "public"."service_requests" FOR UPDATE TO "anon" USING ("public"."app_is_authenticated"()) WITH CHECK ("public"."app_is_authenticated"());



CREATE POLICY "staff_sessions_delete" ON "public"."table_sessions" FOR DELETE TO "anon" USING ("public"."app_is_authenticated"());



CREATE POLICY "staff_sessions_update" ON "public"."table_sessions" FOR UPDATE TO "anon" USING ("public"."app_is_authenticated"()) WITH CHECK ("public"."app_is_authenticated"());



ALTER TABLE "public"."table_sessions" ENABLE ROW LEVEL SECURITY;


GRANT USAGE ON SCHEMA "public" TO "postgres";
GRANT USAGE ON SCHEMA "public" TO "anon";
GRANT USAGE ON SCHEMA "public" TO "authenticated";
GRANT USAGE ON SCHEMA "public" TO "service_role";



GRANT ALL ON FUNCTION "public"."acknowledge_service_requests"("auth_token" "text", "ids" "uuid"[], "acknowledged_at" timestamp with time zone, "message" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."acknowledge_service_requests"("auth_token" "text", "ids" "uuid"[], "acknowledged_at" timestamp with time zone, "message" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."acknowledge_service_requests"("auth_token" "text", "ids" "uuid"[], "acknowledged_at" timestamp with time zone, "message" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."app_is_admin"() TO "anon";
GRANT ALL ON FUNCTION "public"."app_is_admin"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."app_is_admin"() TO "service_role";



GRANT ALL ON FUNCTION "public"."app_is_authenticated"() TO "anon";
GRANT ALL ON FUNCTION "public"."app_is_authenticated"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."app_is_authenticated"() TO "service_role";



GRANT ALL ON TABLE "public"."app_users" TO "service_role";



REVOKE ALL ON FUNCTION "public"."app_user_for_token"("token" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."app_user_for_token"("token" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."app_user_for_token"("token" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."app_user_for_token"("token" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."broadcast_table_refresh"() TO "anon";
GRANT ALL ON FUNCTION "public"."broadcast_table_refresh"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."broadcast_table_refresh"() TO "service_role";



GRANT ALL ON FUNCTION "public"."chat_client_can_access"("p_table_id" "uuid", "p_session_id" "uuid", "p_table_access_code" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."chat_client_can_access"("p_table_id" "uuid", "p_session_id" "uuid", "p_table_access_code" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."chat_client_can_access"("p_table_id" "uuid", "p_session_id" "uuid", "p_table_access_code" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."chat_staff_user"("p_auth_token" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."chat_staff_user"("p_auth_token" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."chat_staff_user"("p_auth_token" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."cleanup_old_data"("auth_token" "text", "retention_days" integer) TO "anon";
GRANT ALL ON FUNCTION "public"."cleanup_old_data"("auth_token" "text", "retention_days" integer) TO "authenticated";
GRANT ALL ON FUNCTION "public"."cleanup_old_data"("auth_token" "text", "retention_days" integer) TO "service_role";



GRANT ALL ON FUNCTION "public"."close_chat_session"("p_session_id" "uuid", "p_auth_token" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."close_chat_session"("p_session_id" "uuid", "p_auth_token" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."close_chat_session"("p_session_id" "uuid", "p_auth_token" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."create_service_request"("request_id" "uuid", "table_id" "uuid", "table_access_code" "text", "request_type" "text", "message" "text", "session_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."create_service_request"("request_id" "uuid", "table_id" "uuid", "table_access_code" "text", "request_type" "text", "message" "text", "session_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."create_service_request"("request_id" "uuid", "table_id" "uuid", "table_access_code" "text", "request_type" "text", "message" "text", "session_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."create_service_requests_batch"("requests" "jsonb") TO "anon";
GRANT ALL ON FUNCTION "public"."create_service_requests_batch"("requests" "jsonb") TO "authenticated";
GRANT ALL ON FUNCTION "public"."create_service_requests_batch"("requests" "jsonb") TO "service_role";



GRANT ALL ON FUNCTION "public"."delete_user"("auth_token" "text", "user_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."delete_user"("auth_token" "text", "user_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."delete_user"("auth_token" "text", "user_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_admin_snapshot"("auth_token" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."get_admin_snapshot"("auth_token" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_admin_snapshot"("auth_token" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_bootstrap_data"("auth_token" "text", "table_access_code" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."get_bootstrap_data"("auth_token" "text", "table_access_code" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_bootstrap_data"("auth_token" "text", "table_access_code" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_client_snapshot"("session_id" "uuid", "table_id" "uuid", "table_access_code" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."get_client_snapshot"("session_id" "uuid", "table_id" "uuid", "table_access_code" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_client_snapshot"("session_id" "uuid", "table_id" "uuid", "table_access_code" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_client_table_state"("table_id" "uuid", "table_access_code" "text", "ensure_session" boolean) TO "anon";
GRANT ALL ON FUNCTION "public"."get_client_table_state"("table_id" "uuid", "table_access_code" "text", "ensure_session" boolean) TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_client_table_state"("table_id" "uuid", "table_access_code" "text", "ensure_session" boolean) TO "service_role";



GRANT ALL ON FUNCTION "public"."get_current_user"("auth_token" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."get_current_user"("auth_token" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_current_user"("auth_token" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."list_chat_messages"("p_session_id" "uuid", "p_table_id" "uuid", "p_table_access_code" "text", "p_auth_token" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."list_chat_messages"("p_session_id" "uuid", "p_table_id" "uuid", "p_table_access_code" "text", "p_auth_token" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."list_chat_messages"("p_session_id" "uuid", "p_table_id" "uuid", "p_table_access_code" "text", "p_auth_token" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."list_users"("auth_token" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."list_users"("auth_token" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."list_users"("auth_token" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."login"("username" "text", "pin" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."login"("username" "text", "pin" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."login"("username" "text", "pin" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."logout"("auth_token" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."logout"("auth_token" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."logout"("auth_token" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."normalize_client_item"() TO "anon";
GRANT ALL ON FUNCTION "public"."normalize_client_item"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."normalize_client_item"() TO "service_role";



GRANT ALL ON FUNCTION "public"."normalize_client_session"() TO "anon";
GRANT ALL ON FUNCTION "public"."normalize_client_session"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."normalize_client_session"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."public_user"("user_value" "public"."app_users") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."public_user"("user_value" "public"."app_users") TO "anon";
GRANT ALL ON FUNCTION "public"."public_user"("user_value" "public"."app_users") TO "authenticated";
GRANT ALL ON FUNCTION "public"."public_user"("user_value" "public"."app_users") TO "service_role";



GRANT ALL ON FUNCTION "public"."request_header"("header_name" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."request_header"("header_name" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."request_header"("header_name" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."require_admin"("token" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."require_admin"("token" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."require_admin"("token" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."require_admin"("token" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."require_app_user"("token" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."require_app_user"("token" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."require_app_user"("token" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."require_app_user"("token" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."resolve_bill"("request_id" "uuid", "table_id" "uuid", "table_access_code" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."resolve_bill"("request_id" "uuid", "table_id" "uuid", "table_access_code" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."resolve_bill"("request_id" "uuid", "table_id" "uuid", "table_access_code" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."save_user"("auth_token" "text", "id" "uuid", "full_name" "text", "username" "text", "pin" "text", "role" "text", "is_active" boolean) TO "anon";
GRANT ALL ON FUNCTION "public"."save_user"("auth_token" "text", "id" "uuid", "full_name" "text", "username" "text", "pin" "text", "role" "text", "is_active" boolean) TO "authenticated";
GRANT ALL ON FUNCTION "public"."save_user"("auth_token" "text", "id" "uuid", "full_name" "text", "username" "text", "pin" "text", "role" "text", "is_active" boolean) TO "service_role";



GRANT ALL ON FUNCTION "public"."send_chat_message"("p_message_id" "uuid", "p_session_id" "uuid", "p_table_id" "uuid", "p_sender_type" "text", "p_body" "text", "p_table_access_code" "text", "p_auth_token" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."send_chat_message"("p_message_id" "uuid", "p_session_id" "uuid", "p_table_id" "uuid", "p_sender_type" "text", "p_body" "text", "p_table_access_code" "text", "p_auth_token" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."send_chat_message"("p_message_id" "uuid", "p_session_id" "uuid", "p_table_id" "uuid", "p_sender_type" "text", "p_body" "text", "p_table_access_code" "text", "p_auth_token" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."set_updated_at"() TO "anon";
GRANT ALL ON FUNCTION "public"."set_updated_at"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."set_updated_at"() TO "service_role";



GRANT ALL ON FUNCTION "public"."valid_table_access"("table_value" "uuid", "code_value" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."valid_table_access"("table_value" "uuid", "code_value" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."valid_table_access"("table_value" "uuid", "code_value" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."valid_table_header"("table_value" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."valid_table_header"("table_value" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."valid_table_header"("table_value" "uuid") TO "service_role";



GRANT ALL ON TABLE "public"."auth_sessions" TO "service_role";



GRANT ALL ON TABLE "public"."business_settings" TO "anon";
GRANT ALL ON TABLE "public"."business_settings" TO "authenticated";
GRANT ALL ON TABLE "public"."business_settings" TO "service_role";



GRANT ALL ON TABLE "public"."chat_messages" TO "service_role";



GRANT ALL ON TABLE "public"."login_attempts" TO "service_role";



GRANT ALL ON TABLE "public"."menu_categories" TO "anon";
GRANT ALL ON TABLE "public"."menu_categories" TO "authenticated";
GRANT ALL ON TABLE "public"."menu_categories" TO "service_role";



GRANT ALL ON TABLE "public"."menu_items" TO "anon";
GRANT ALL ON TABLE "public"."menu_items" TO "authenticated";
GRANT ALL ON TABLE "public"."menu_items" TO "service_role";



GRANT ALL ON TABLE "public"."restaurant_tables" TO "anon";
GRANT ALL ON TABLE "public"."restaurant_tables" TO "authenticated";
GRANT ALL ON TABLE "public"."restaurant_tables" TO "service_role";



GRANT ALL ON TABLE "public"."service_requests" TO "anon";
GRANT ALL ON TABLE "public"."service_requests" TO "authenticated";
GRANT ALL ON TABLE "public"."service_requests" TO "service_role";



GRANT ALL ON TABLE "public"."session_items" TO "anon";
GRANT ALL ON TABLE "public"."session_items" TO "authenticated";
GRANT ALL ON TABLE "public"."session_items" TO "service_role";



GRANT ALL ON TABLE "public"."table_sessions" TO "anon";
GRANT ALL ON TABLE "public"."table_sessions" TO "authenticated";
GRANT ALL ON TABLE "public"."table_sessions" TO "service_role";



































SET search_path = public, extensions;
SET check_function_bodies = true;
SET row_security = on;

-- install/02_ACTUALIZACIONES.sql
-- ARCHIVO: 20260903170000_operational_improvements.sql
-- Sistema de caja - migracion operativa 2026-09-03
-- Archivo aditivo e idempotente. Ejecutar en el SQL Editor del proyecto actual.


alter table public.table_sessions add column if not exists sale_channel text not null default 'table';
alter table public.table_sessions alter column table_id drop not null;
alter table public.session_items alter column table_id drop not null;
alter table public.session_items add column if not exists created_by_user_id uuid;
alter table public.session_items add column if not exists updated_by_user_id uuid;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'table_sessions_sale_channel_check') then
    alter table public.table_sessions add constraint table_sessions_sale_channel_check check (sale_channel in ('table', 'walk_in'));
  end if;
end $$;

create table if not exists public.chat_messages (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references public.table_sessions(id) on delete cascade,
  table_id uuid references public.restaurant_tables(id) on delete cascade,
  sender_type text not null check (sender_type in ('client', 'staff', 'system')),
  sender_user_id uuid,
  sender_name text not null default '',
  body text not null check (char_length(body) between 1 and 600),
  created_at timestamptz not null default now()
);

create index if not exists chat_messages_session_created_idx on public.chat_messages(session_id, created_at);
alter table public.chat_messages enable row level security;
revoke all on public.chat_messages from anon, authenticated;

create or replace function public.chat_staff_user(p_auth_token text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  staff jsonb;
begin
  if coalesce(p_auth_token, '') = '' then return null; end if;
  select to_jsonb(public.get_current_user(p_auth_token)) into staff;
  if coalesce((staff->>'is_active')::boolean, false) is not true then return null; end if;
  return staff;
exception when others then
  return null;
end;
$$;

create or replace function public.chat_client_can_access(p_table_id uuid, p_session_id uuid, p_table_access_code text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.valid_table_access(p_table_id, p_table_access_code) and exists (
    select 1
    from public.restaurant_tables rt
    join public.table_sessions ts on ts.table_id = rt.id
    where rt.id = p_table_id
      and ts.id = p_session_id
      and ts.status = 'open'
  );
$$;

create or replace function public.list_chat_messages(p_session_id uuid, p_table_id uuid default null, p_table_access_code text default '', p_auth_token text default '')
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  staff jsonb;
  result jsonb;
begin
  staff := public.chat_staff_user(p_auth_token);
  if staff is null and not public.chat_client_can_access(p_table_id, p_session_id, p_table_access_code) then
    raise exception 'Acceso al chat no autorizado';
  end if;
  select jsonb_build_object('messages', coalesce(jsonb_agg(to_jsonb(cm) order by cm.created_at), '[]'::jsonb))
    into result
  from public.chat_messages cm
  where cm.session_id = p_session_id;
  return result;
end;
$$;

create or replace function public.send_chat_message(p_message_id uuid, p_session_id uuid, p_table_id uuid default null, p_sender_type text default 'client', p_body text default '', p_table_access_code text default '', p_auth_token text default '')
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  staff jsonb;
  saved public.chat_messages;
  effective_sender text;
begin
  staff := public.chat_staff_user(p_auth_token);
  effective_sender := lower(coalesce(p_sender_type, 'client'));
  if effective_sender in ('staff', 'system') then
    if staff is null then raise exception 'Usuario administrativo no autorizado'; end if;
  elsif effective_sender = 'client' then
    if not public.chat_client_can_access(p_table_id, p_session_id, p_table_access_code) then raise exception 'Mesa no autorizada'; end if;
  else
    raise exception 'Remitente invalido';
  end if;
  insert into public.chat_messages(id, session_id, table_id, sender_type, sender_user_id, sender_name, body)
  values (
    coalesce(p_message_id, gen_random_uuid()), p_session_id, p_table_id, effective_sender,
    case when staff is null then null else nullif(staff->>'id', '')::uuid end,
    case when effective_sender = 'client' then 'Cliente' when effective_sender = 'system' then 'Sistema' else coalesce(staff->>'full_name', staff->>'username', 'Equipo') end,
    left(trim(p_body), 600)
  )
  on conflict (id) do update set body = excluded.body
  returning * into saved;
  return jsonb_build_object('message', to_jsonb(saved));
end;
$$;

create or replace function public.close_chat_session(p_session_id uuid, p_auth_token text default '')
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  staff jsonb;
  deleted_count integer;
begin
  staff := public.chat_staff_user(p_auth_token);
  if staff is null then raise exception 'Usuario administrativo no autorizado'; end if;
  delete from public.chat_messages cm where cm.session_id = p_session_id;
  get diagnostics deleted_count = row_count;
  return jsonb_build_object('closed', true, 'deleted', deleted_count);
end;
$$;

grant execute on function public.list_chat_messages(uuid, uuid, text, text) to anon, authenticated;
grant execute on function public.send_chat_message(uuid, uuid, uuid, text, text, text, text) to anon, authenticated;
grant execute on function public.close_chat_session(uuid, text) to anon, authenticated;

do $$
declare
  category_name text;
  category_order integer := 100;
begin
  foreach category_name in array array['Snack', 'Bebidas', 'Medicina', 'Otros'] loop
    if not exists (select 1 from public.menu_categories mc where lower(mc.name) = lower(category_name)) then
      insert into public.menu_categories(name, sort_order, is_active) values (category_name, category_order, true);
    end if;
    category_order := category_order + 1;
  end loop;
end $$;

do $$
begin
  begin alter publication supabase_realtime add table public.service_requests; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.table_sessions; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.session_items; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.chat_messages; exception when duplicate_object then null; end;
end $$;




-- ARCHIVO: 20260903173000_walk_in_snapshot.sql
create or replace function public.get_admin_snapshot(auth_token text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  perform public.require_app_user(auth_token);
  return jsonb_build_object(
    'requests', (
      select coalesce(jsonb_agg(
        to_jsonb(r) || jsonb_build_object(
          'restaurant_tables', jsonb_build_object('table_number', t.table_number, 'table_name', t.table_name),
          'acknowledged_by_user', case when u.id is null then null else public.public_user(u) end
        ) order by r.created_at desc), '[]'::jsonb)
      from public.service_requests r
      join public.restaurant_tables t on t.id = r.table_id
      left join public.app_users u on u.id = r.acknowledged_by_user_id
      where r.status in ('pending', 'acknowledged')
    ),
    'sessions', (
      select coalesce(jsonb_agg(
        to_jsonb(s) || jsonb_build_object(
          'restaurant_tables', case when t.id is null then null else jsonb_build_object('table_number', t.table_number, 'table_name', t.table_name) end,
          'assigned_waiter', case when u.id is null then null else public.public_user(u) end,
          'session_items', (
            select coalesce(jsonb_agg(
              to_jsonb(i) || jsonb_build_object('created_by_user', case when cu.id is null then null else public.public_user(cu) end)
              order by i.created_at
            ), '[]'::jsonb)
            from public.session_items i
            left join public.app_users cu on cu.id = i.created_by_user_id
            where i.session_id = s.id
          )
        ) order by s.opened_at desc), '[]'::jsonb)
      from public.table_sessions s
      left join public.restaurant_tables t on t.id = s.table_id
      left join public.app_users u on u.id = s.assigned_waiter_id
      where s.status = 'open'
    )
  );
end;
$$;

grant execute on function public.get_admin_snapshot(text) to anon, authenticated;


-- ARCHIVO: 20260903190000_user_deletion.sql


create or replace function public.delete_user(auth_token text, user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  actor public.app_users;
  target public.app_users;
begin
  actor := public.require_admin(auth_token);
  select * into target from public.app_users where id = user_id;
  if target.id is null then return jsonb_build_object('deleted', false, 'reason', 'not_found'); end if;
  if target.id = actor.id then raise exception 'No puedes eliminar tu propio usuario mientras tienes la sesion abierta.'; end if;
  if target.role = 'admin' and target.is_active
     and not exists(select 1 from public.app_users u where u.id <> target.id and u.role = 'admin' and u.is_active) then
    raise exception 'No puedes eliminar el ultimo administrador activo.';
  end if;
  delete from public.app_users where id = target.id;
  return jsonb_build_object('deleted', true, 'id', target.id, 'full_name', target.full_name);
end;
$$;

grant execute on function public.delete_user(text, uuid) to anon, authenticated;



-- ARCHIVO: 20260903210000_user_management_fix.sql


create or replace function public.save_user(
  auth_token text,
  id uuid,
  full_name text,
  username text,
  pin text default '',
  role text default 'waiter',
  is_active boolean default true
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  saved public.app_users;
  current_row public.app_users;
begin
  perform public.require_admin($1);

  if trim($3) = '' or lower(trim($4)) !~ '^[a-z0-9._-]{3,40}$' then
    raise exception 'Nombre o usuario invalido.';
  end if;
  if $5 <> '' and $5 !~ '^[0-9]{4,12}$' then
    raise exception 'El PIN debe tener entre 4 y 12 digitos.';
  end if;

  select u.* into current_row
  from public.app_users u
  where u.id = $2;

  if current_row.id is null and $5 = '' then
    raise exception 'El PIN es obligatorio para un usuario nuevo.';
  end if;
  if current_row.role = 'admin' and ($6 <> 'admin' or not $7)
     and not exists (
       select 1 from public.app_users u
       where u.id <> current_row.id and u.role = 'admin' and u.is_active
     ) then
    raise exception 'No puedes desactivar o cambiar el rol del ultimo administrador.';
  end if;

  insert into public.app_users(id, full_name, username, pin_hash, role, is_active)
  values (
    $2,
    trim($3),
    lower(trim($4)),
    crypt($5, gen_salt('bf', 10)),
    case when $6 = 'admin' then 'admin' else 'waiter' end,
    $7
  )
  on conflict on constraint app_users_pkey do update set
    full_name = excluded.full_name,
    username = excluded.username,
    role = excluded.role,
    is_active = excluded.is_active,
    pin_hash = case when $5 <> '' then crypt($5, gen_salt('bf', 10)) else app_users.pin_hash end
  returning * into saved;

  return public.public_user(saved);
exception
  when unique_violation then
    raise exception 'Ese nombre de usuario ya esta en uso.';
end;
$$;

grant execute on function public.save_user(text, uuid, text, text, text, text, boolean) to anon, authenticated;

create or replace function public.login(username text, pin text)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  normalized text := lower(trim($1));
  found_user public.app_users;
  attempt public.login_attempts;
  raw_token text;
  expiry timestamptz := now() + interval '12 hours';
begin
  select a.* into attempt from public.login_attempts a where a.username = normalized;
  if attempt.blocked_until > now() then return null; end if;

  select u.* into found_user
  from public.app_users u
  where u.username = normalized and u.is_active
  limit 1;

  if found_user.id is null or crypt($2, found_user.pin_hash) <> found_user.pin_hash then
    insert into public.login_attempts(username, attempts, blocked_until)
    values (normalized, 1, null)
    on conflict on constraint login_attempts_pkey do update set
      attempts = case when login_attempts.blocked_until <= now() then 1 else login_attempts.attempts + 1 end,
      blocked_until = case when login_attempts.attempts + 1 >= 8 then now() + interval '5 minutes' else login_attempts.blocked_until end,
      updated_at = now();
    return null;
  end if;

  delete from public.login_attempts a where a.username = normalized;
  delete from public.auth_sessions s where s.expires_at <= now();
  raw_token := encode(gen_random_bytes(32), 'hex');
  insert into public.auth_sessions(user_id, token_hash, expires_at)
  values (found_user.id, encode(digest(raw_token, 'sha256'), 'hex'), expiry);
  update public.app_users u set last_login_at = now() where u.id = found_user.id returning u.* into found_user;
  return jsonb_build_object('token', raw_token, 'expires_at', expiry, 'user', public.public_user(found_user));
end;
$$;

grant execute on function public.login(text, text) to anon, authenticated;



-- ARCHIVO: 20260923190000_roles_permissions.sql
-- Roles Jefe / Administrador / Mesero y permisos por sección.
-- Convierte los administradores existentes en Jefes para conservar el acceso total.


alter table public.app_users
  add column if not exists permissions jsonb not null default '[]'::jsonb;

alter table public.app_users drop constraint if exists app_users_role_check;
update public.app_users set role = 'boss' where role = 'admin';
alter table public.app_users
  add constraint app_users_role_check check (role in ('boss', 'admin', 'waiter'));

create or replace function public.public_user(user_value public.app_users)
returns jsonb
language sql
immutable
set search_path = public
as $$
  select jsonb_build_object(
    'id', user_value.id,
    'full_name', user_value.full_name,
    'username', user_value.username,
    'role', user_value.role,
    'permissions', coalesce(user_value.permissions, '[]'::jsonb),
    'is_active', user_value.is_active,
    'last_login_at', user_value.last_login_at,
    'created_at', user_value.created_at,
    'updated_at', user_value.updated_at
  );
$$;

create or replace function public.app_is_admin()
returns boolean
language sql
stable
security definer
set search_path = public, extensions
as $$
  select coalesce((public.app_user_for_token(public.request_header('x-app-token'))).role in ('boss', 'admin'), false);
$$;

create or replace function public.app_is_boss()
returns boolean
language sql
stable
security definer
set search_path = public, extensions
as $$
  select coalesce((public.app_user_for_token(public.request_header('x-app-token'))).role = 'boss', false);
$$;

create or replace function public.app_can_access_section(section_name text)
returns boolean
language sql
stable
security definer
set search_path = public, extensions
as $$
  select case
    when (staff).id is null then false
    when (staff).role = 'boss' then true
    when (staff).role <> 'admin' then section_name = 'service'
    else coalesce((staff).permissions, '[]'::jsonb) ? section_name
  end
  from (select public.app_user_for_token(public.request_header('x-app-token')) as staff) current_staff;
$$;

create or replace function public.require_boss(token text)
returns public.app_users
language plpgsql
stable
security definer
set search_path = public, extensions
as $$
declare result public.app_users;
begin
  result := public.require_app_user(token);
  if result.role <> 'boss' then raise exception 'Permiso exclusivo del Jefe.'; end if;
  return result;
end;
$$;

-- Las funciones administrativas históricas pasan a ser exclusivas del Jefe.
create or replace function public.require_admin(token text)
returns public.app_users
language plpgsql
stable
security definer
set search_path = public, extensions
as $$
begin
  return public.require_boss(token);
end;
$$;

create or replace function public.list_users(auth_token text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, extensions
as $$
begin
  perform public.require_boss(auth_token);
  return (select coalesce(jsonb_agg(public.public_user(u) order by u.full_name), '[]'::jsonb) from public.app_users u);
end;
$$;

drop function if exists public.save_user(text, uuid, text, text, text, text, boolean);

create function public.save_user(
  auth_token text,
  id uuid,
  full_name text,
  username text,
  pin text default '',
  role text default 'waiter',
  is_active boolean default true,
  permissions jsonb default '[]'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  saved public.app_users;
  current_row public.app_users;
  clean_role text := case when $6 in ('boss', 'admin', 'waiter') then $6 else 'waiter' end;
  clean_permissions jsonb := case when $6 = 'admin' and jsonb_typeof(coalesce($8, '[]'::jsonb)) = 'array' then coalesce($8, '[]'::jsonb) else '[]'::jsonb end;
begin
  perform public.require_boss($1);
  if trim($3) = '' or lower(trim($4)) !~ '^[a-z0-9._-]{3,40}$' then raise exception 'Nombre o usuario invalido.'; end if;
  if $5 <> '' and $5 !~ '^[0-9]{4,12}$' then raise exception 'El PIN debe tener entre 4 y 12 digitos.'; end if;
  if clean_role = 'admin' and jsonb_array_length(clean_permissions) = 0 then raise exception 'Selecciona al menos una seccion para el Administrador.'; end if;

  select u.* into current_row from public.app_users u where u.id = $2;
  if current_row.id is null and $5 = '' then raise exception 'El PIN es obligatorio para un usuario nuevo.'; end if;
  if current_row.role = 'boss' and (clean_role <> 'boss' or not $7)
     and not exists(select 1 from public.app_users u where u.id <> current_row.id and u.role = 'boss' and u.is_active) then
    raise exception 'No puedes desactivar o cambiar el rol del ultimo Jefe.';
  end if;

  insert into public.app_users(id, full_name, username, pin_hash, role, is_active, permissions)
  values ($2, trim($3), lower(trim($4)), crypt($5, gen_salt('bf', 10)), clean_role, $7, clean_permissions)
  on conflict on constraint app_users_pkey do update set
    full_name = excluded.full_name,
    username = excluded.username,
    role = excluded.role,
    is_active = excluded.is_active,
    permissions = excluded.permissions,
    pin_hash = case when $5 <> '' then crypt($5, gen_salt('bf', 10)) else app_users.pin_hash end
  returning * into saved;
  return public.public_user(saved);
exception when unique_violation then
  raise exception 'Ese nombre de usuario ya esta en uso.';
end;
$$;

create or replace function public.delete_user(auth_token text, user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare actor public.app_users; target public.app_users;
begin
  actor := public.require_boss(auth_token);
  select * into target from public.app_users where id = user_id;
  if target.id is null then return jsonb_build_object('deleted', false, 'reason', 'not_found'); end if;
  if target.id = actor.id then raise exception 'No puedes eliminar tu propio usuario mientras tienes la sesion abierta.'; end if;
  if target.role = 'boss' and target.is_active
     and not exists(select 1 from public.app_users u where u.id <> target.id and u.role = 'boss' and u.is_active) then
    raise exception 'No puedes eliminar el ultimo Jefe activo.';
  end if;
  delete from public.app_users where id = target.id;
  return jsonb_build_object('deleted', true, 'id', target.id, 'full_name', target.full_name);
end;
$$;

grant execute on function public.app_is_boss() to anon, authenticated;
grant execute on function public.app_can_access_section(text) to anon, authenticated;
revoke all on function public.require_boss(text) from public, anon, authenticated;
grant execute on function public.save_user(text, uuid, text, text, text, text, boolean, jsonb) to anon, authenticated;

-- Separa crear/editar de eliminar: Administrador puede operar sus secciones,
-- pero únicamente Jefe puede borrar datos.
drop policy if exists admin_business_all on public.business_settings;
drop policy if exists admin_categories_all on public.menu_categories;
drop policy if exists admin_items_all on public.menu_items;
drop policy if exists admin_tables_all on public.restaurant_tables;

create policy staff_business_insert on public.business_settings for insert to anon with check (public.app_can_access_section('brand'));
create policy staff_business_update on public.business_settings for update to anon using (public.app_can_access_section('brand')) with check (public.app_can_access_section('brand'));
create policy boss_business_delete on public.business_settings for delete to anon using (public.app_is_boss());

create policy staff_categories_insert on public.menu_categories for insert to anon with check (public.app_can_access_section('menu') or public.app_can_access_section('inventory'));
create policy staff_categories_update on public.menu_categories for update to anon using (public.app_can_access_section('menu') or public.app_can_access_section('inventory')) with check (public.app_can_access_section('menu') or public.app_can_access_section('inventory'));
create policy boss_categories_delete on public.menu_categories for delete to anon using (public.app_is_boss());

create policy staff_items_insert on public.menu_items for insert to anon with check (public.app_can_access_section('menu') or public.app_can_access_section('inventory'));
create policy staff_items_update on public.menu_items for update to anon using (public.app_can_access_section('menu') or public.app_can_access_section('inventory')) with check (public.app_can_access_section('menu') or public.app_can_access_section('inventory'));
create policy boss_menu_items_delete on public.menu_items for delete to anon using (public.app_is_boss());

create policy staff_tables_insert on public.restaurant_tables for insert to anon with check (public.app_can_access_section('menu'));
create policy staff_tables_update on public.restaurant_tables for update to anon using (public.app_can_access_section('menu')) with check (public.app_can_access_section('menu'));
create policy boss_tables_delete on public.restaurant_tables for delete to anon using (public.app_is_boss());

drop policy if exists staff_items_delete on public.session_items;
drop policy if exists staff_requests_delete on public.service_requests;
drop policy if exists staff_sessions_delete on public.table_sessions;
create policy boss_session_items_delete on public.session_items for delete to anon using (public.app_is_boss());
create policy boss_service_requests_delete on public.service_requests for delete to anon using (public.app_is_boss());
create policy boss_table_sessions_delete on public.table_sessions for delete to anon using (public.app_is_boss());

create or replace function public.enforce_staff_mutation_limits()
returns trigger
language plpgsql
set search_path = public, extensions
as $$
declare actor public.app_users;
begin
  actor := public.app_user_for_token(public.request_header('x-app-token'));
  if actor.id is null then return new; end if;
  if tg_table_name = 'session_items' and new.status = 'cancelled' and old.status is distinct from new.status and actor.role <> 'boss' then
    raise exception 'Solo el Jefe puede eliminar consumos.';
  end if;
  if tg_table_name = 'table_sessions' and actor.role = 'waiter' and new.status is distinct from old.status then
    raise exception 'El Mesero solo puede agregar o editar consumos.';
  end if;
  return new;
end;
$$;

drop trigger if exists enforce_session_item_role_limits on public.session_items;
create trigger enforce_session_item_role_limits before update on public.session_items
for each row execute function public.enforce_staff_mutation_limits();

drop trigger if exists enforce_table_session_role_limits on public.table_sessions;
create trigger enforce_table_session_role_limits before update on public.table_sessions
for each row execute function public.enforce_staff_mutation_limits();



-- ARCHIVO: 20260930100000_tip_settings_default_off.sql
alter table public.business_settings
  add column if not exists tips_enabled boolean not null default false,
  add column if not exists tip_percentage integer not null default 10;

alter table public.business_settings
  alter column tips_enabled set default false,
  alter column tip_percentage set default 10;

alter table public.business_settings
  drop constraint if exists business_settings_tip_percentage_check;

alter table public.business_settings
  add constraint business_settings_tip_percentage_check
  check (tip_percentage between 1 and 100);


-- ARCHIVO: 20261007190000_abonos_turnos_caja.sql
-- Ejecutar UNA vez en el SQL Editor del backend compartido por BCA y Offline.
-- Aditivo e idempotente. No borra cuentas, consumos, ventas ni colas existentes.


create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;

alter table public.restaurant_tables add column if not exists is_outdoor boolean not null default false;

create table if not exists public.session_payments (
  id uuid primary key,
  -- Conserva el registro cuando Apps Script archiva y retira la cuenta.
  session_id uuid not null,
  amount numeric(12,0) not null check (amount > 0),
  payment_method text not null check (payment_method in ('cash','transfer','breb')),
  reference text not null default '',
  created_by_user_id uuid not null,
  created_at timestamptz not null default now()
);
create index if not exists session_payments_session_idx on public.session_payments(session_id, created_at);
alter table public.session_payments drop constraint if exists session_payments_session_id_fkey;
alter table public.session_payments enable row level security;
revoke all on public.session_payments from anon, authenticated;

create or replace function public.record_session_payment(auth_token text, payment_id uuid, p_session_id uuid, p_amount numeric, p_method text, p_reference text default '', p_created_at timestamptz default now())
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare staff jsonb; account public.table_sessions; saved public.session_payments; consumed numeric; paid numeric;
begin
  staff := to_jsonb(public.require_app_user(auth_token));
  select * into account from public.table_sessions s where s.id = p_session_id for update;
  if not found then raise exception 'La cuenta no existe. El abono no fue registrado.'; end if;
  select * into saved from public.session_payments p where p.id = payment_id;
  if found then
    if saved.session_id <> p_session_id or saved.amount <> p_amount or saved.payment_method <> p_method or saved.reference <> left(coalesce(p_reference,''),100) then
      raise exception 'El identificador de abono ya pertenece a otro pago.';
    end if;
    return jsonb_build_object('payment',to_jsonb(saved),'duplicate',true);
  end if;
  if account.status <> 'open' then raise exception 'La cuenta ya está cerrada. El abono no fue registrado.'; end if;
  if p_amount is null or p_amount <= 0 or p_amount <> trunc(p_amount) or p_method not in ('cash','transfer','breb') then raise exception 'Abono no válido.'; end if;
  select coalesce(sum(i.quantity*round(i.unit_price)),0) into consumed from public.session_items i where i.session_id=p_session_id and i.status <> 'cancelled';
  select coalesce(sum(p.amount),0) into paid from public.session_payments p where p.session_id=p_session_id;
  if p_amount > consumed-paid then raise exception 'El abono supera el saldo pendiente. Actualiza la cuenta.'; end if;
  insert into public.session_payments(id,session_id,amount,payment_method,reference,created_by_user_id,created_at)
  values(payment_id,p_session_id,p_amount,p_method,left(coalesce(p_reference,''),100),(staff->>'id')::uuid,least(coalesce(p_created_at,now()),now())) returning * into saved;
  return jsonb_build_object('payment',to_jsonb(saved),'duplicate',false);
end;
$$;
revoke all on function public.record_session_payment(text,uuid,uuid,numeric,text,text,timestamptz) from public;
grant execute on function public.record_session_payment(text,uuid,uuid,numeric,text,text,timestamptz) to anon, authenticated;

create or replace function public.get_session_payments(p_session_id uuid, auth_token text default '', p_table_id uuid default null, p_table_access_code text default '')
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare result jsonb;
begin
  if coalesce(auth_token,'') <> '' then perform public.require_app_user(auth_token);
  elsif not public.valid_table_access(p_table_id,p_table_access_code) or not exists(select 1 from public.table_sessions s where s.id=p_session_id and s.table_id=p_table_id) then
    raise exception 'Acceso a la cuenta no autorizado.';
  end if;
  select coalesce(jsonb_agg(to_jsonb(p) order by p.created_at,p.id),'[]'::jsonb) into result from public.session_payments p where p.session_id=p_session_id;
  return jsonb_build_object('payments',result);
end;
$$;
revoke all on function public.get_session_payments(uuid,text,uuid,text) from public;
grant execute on function public.get_session_payments(uuid,text,uuid,text) to anon, authenticated;

-- Lectura autorizada de una cuenta: no interpreta cero filas de REST como
-- prueba de eliminación cuando una política impide verlas.
create or replace function public.get_table_session_for_sync(auth_token text,p_session_id uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare result jsonb;
begin
  perform public.require_app_user(auth_token);
  select to_jsonb(s) into result from public.table_sessions s where s.id=p_session_id;
  return jsonb_build_object('session',result,'exists',result is not null);
end;
$$;
create or replace function public.replay_table_session_change(auth_token text,p_session_id uuid,p_patch jsonb,p_expected_status text default '',p_expected_paid numeric default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare current_row public.table_sessions; next_row public.table_sessions; consumed numeric; paid numeric; field text;
begin
  perform public.require_app_user(auth_token);
  if jsonb_typeof(p_patch) <> 'object' then raise exception 'Cambio de cuenta no válido.'; end if;
  for field in select jsonb_object_keys(p_patch) loop
    if field not in ('payer_name','assigned_waiter_id','table_id','sale_channel','notes','payment_method','updated_at','status','closed_at','subtotal','discount','tax','service_fee','total') then raise exception 'Campo de cuenta no permitido: %',field; end if;
  end loop;
  select * into current_row from public.table_sessions s where s.id=p_session_id for update;
  if not found then raise exception 'La cuenta no existe. No se aplicó el cambio.'; end if;
  select coalesce(sum(p.amount),0) into paid from public.session_payments p where p.session_id=p_session_id;
  if p_expected_paid is not null and paid <> p_expected_paid then raise exception 'Los abonos cambiaron en otra sesión. Actualiza la cuenta antes de cobrar.'; end if;
  if current_row.status='closed' and p_patch->>'status'='closed' and current_row.closed_at=(p_patch->>'closed_at')::timestamptz then
    return jsonb_build_object('session',to_jsonb(current_row),'duplicate',true);
  end if;
  if current_row.status <> 'open' or (p_expected_status <> '' and current_row.status <> p_expected_status) then raise exception 'La cuenta cambió de estado. Actualiza antes de continuar.'; end if;
  next_row := jsonb_populate_record(current_row,p_patch);
  if p_patch ? 'status' then
    if next_row.status <> 'closed' then raise exception 'Estado de cuenta no permitido.'; end if;
    select coalesce(sum(i.quantity*round(i.unit_price)),0) into consumed from public.session_items i where i.session_id=p_session_id and i.status <> 'cancelled';
    if paid > consumed then raise exception 'Los abonos superan el consumo actual. Revisa la cuenta antes de cobrar.'; end if;
    if next_row.subtotal <> consumed or next_row.total <> consumed or next_row.discount <> 0 or next_row.tax <> 0 or next_row.service_fee <> 0 then raise exception 'El consumo cambió. Actualiza la cuenta antes de cobrar.'; end if;
  elsif p_patch ?| array['closed_at','subtotal','discount','tax','service_fee','total'] then
    raise exception 'No se pueden cambiar importes sin cerrar la cuenta.';
  end if;
  update public.table_sessions s set payer_name=next_row.payer_name,assigned_waiter_id=next_row.assigned_waiter_id,
    table_id=next_row.table_id,sale_channel=next_row.sale_channel,notes=next_row.notes,payment_method=next_row.payment_method,
    status=next_row.status,closed_at=next_row.closed_at,subtotal=next_row.subtotal,discount=next_row.discount,
    tax=next_row.tax,service_fee=next_row.service_fee,total=next_row.total,updated_at=now()
  where s.id=p_session_id returning s.* into current_row;
  return jsonb_build_object('session',to_jsonb(current_row),'duplicate',false);
end;
$$;
revoke all on function public.get_table_session_for_sync(text,uuid),public.replay_table_session_change(text,uuid,jsonb,text,numeric) from public;
grant execute on function public.get_table_session_for_sync(text,uuid),public.replay_table_session_change(text,uuid,jsonb,text,numeric) to anon,authenticated;

-- Copia la implementación administrativa actual, con sus permisos y campos,
-- antes de añadir abonos al resultado. No reemplaza la autenticación existente.
do $patch$
declare definition text;
begin
  if to_regprocedure('public.get_admin_snapshot_before_abonos(text)') is null then
    -- Conserva las mesas exteriores marcadas por el BCA anterior. Solo se
    -- convierte una vez; repetir la migración no revierte cambios posteriores.
    update public.restaurant_tables set is_outdoor=true
    where qr_image_url like 'tn-outdoor:v1:%' and is_outdoor is false;
    definition := pg_get_functiondef('public.get_admin_snapshot(text)'::regprocedure);
    definition := regexp_replace(definition,'FUNCTION public\.get_admin_snapshot\(', 'FUNCTION public.get_admin_snapshot_before_abonos(', 'i');
    execute definition;
  end if;
end;
$patch$;
revoke all on function public.get_admin_snapshot_before_abonos(text) from public, anon, authenticated;
create or replace function public.get_admin_snapshot(auth_token text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare snapshot jsonb; sessions jsonb;
begin
  snapshot := public.get_admin_snapshot_before_abonos(auth_token);
  select coalesce(jsonb_agg(account || jsonb_build_object('session_payments',(
    select coalesce(jsonb_agg(to_jsonb(p) order by p.created_at,p.id),'[]'::jsonb)
    from public.session_payments p where p.session_id=(account->>'id')::uuid
  ))),'[]'::jsonb) into sessions from jsonb_array_elements(coalesce(snapshot->'sessions','[]'::jsonb)) account;
  return snapshot || jsonb_build_object('sessions',sessions,'pos_features',jsonb_build_object('abonos',true,'turnos',true,'remote_drawer',true));
end;
$$;
grant execute on function public.get_admin_snapshot(text) to anon, authenticated;

-- Limita canciones dentro del mismo turno pendiente. El bloqueo por mesa
-- evita superar cinco enviando desde varios celulares simultáneamente.
create or replace function public.enforce_song_turn_limit()
returns trigger language plpgsql security definer set search_path = public as $$
declare queued integer;
begin
  if new.request_type <> 'other' or lower(new.message) not like '%solicita la canci%n:%' then return new; end if;
  perform pg_advisory_xact_lock(hashtextextended('song:'||new.table_id::text,0));
  if exists(select 1 from public.service_requests r where r.id=new.id) then return new; end if;
  select count(*) into queued from public.service_requests r where r.table_id=new.table_id
    and r.status='pending' and r.request_type='other' and lower(r.message) like '%solicita la canci%n:%';
  if queued >= 5 then raise exception 'Puedes pedir máximo 5 canciones por turno. Espera a que termine tu turno.'; end if;
  return new;
end;
$$;
drop trigger if exists service_requests_song_limit on public.service_requests;
create trigger service_requests_song_limit before insert on public.service_requests for each row execute function public.enforce_song_turn_limit();

create or replace function public.get_service_request_queue(p_table_id uuid, p_table_access_code text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare result jsonb;
begin
  if not public.valid_table_access(p_table_id,p_table_access_code) then raise exception 'Mesa no autorizada.'; end if;
  with waiting as (
    select r.*, case when r.request_type='other' and lower(r.message) like '%solicita la canci%n:%' then 'song' else 'service' end as queue_kind
    from public.service_requests r where r.status='pending'
  ), turns as (
    select queue_kind,table_id,min(created_at) first_at from waiting group by queue_kind,table_id
  ), ranked as (
    select *,row_number() over(partition by queue_kind order by first_at,table_id) position from turns
  )
  select coalesce(jsonb_agg(jsonb_build_object('id',w.id,'kind',w.queue_kind,'position',r.position,'status',w.status,'created_at',w.created_at) order by w.created_at),'[]'::jsonb)
  into result from waiting w join ranked r using(queue_kind,table_id) where w.table_id=p_table_id;
  return jsonb_build_object('requests',result);
end;
$$;
revoke all on function public.get_service_request_queue(uuid,text) from public;
grant execute on function public.get_service_request_queue(uuid,text) to anon, authenticated;

-- Una orden remota se entrega a UNA caja configurada y con señal reciente.
-- El secreto del controlador protege la recepción y la confirmación.
create table if not exists public.pos_drawer_devices (
  id uuid primary key, secret_hash text not null, label text not null,
  last_seen timestamptz not null default now(), user_id uuid not null
);
create table if not exists public.pos_drawer_commands (
  id uuid primary key, device_id uuid not null references public.pos_drawer_devices(id),
  requested_by uuid not null, created_at timestamptz not null default now(),
  status text not null default 'pending' check(status in ('pending','claimed','accepted','failed','expired')),
  claimed_at timestamptz, finished_at timestamptz, error text not null default ''
);
create index if not exists pos_drawer_commands_device_idx on public.pos_drawer_commands(device_id,status,created_at);
alter table public.pos_drawer_devices enable row level security;
alter table public.pos_drawer_commands enable row level security;
revoke all on public.pos_drawer_devices, public.pos_drawer_commands from anon, authenticated;

create or replace function public.register_pos_drawer(auth_token text,p_device_id uuid,p_secret text,p_label text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare staff jsonb; old public.pos_drawer_devices;
begin
  staff := to_jsonb(public.require_app_user(auth_token));
  if length(coalesce(p_secret,'')) < 32 then raise exception 'Controlador no válido.'; end if;
  select * into old from public.pos_drawer_devices d where d.id=p_device_id for update;
  if found and old.secret_hash <> encode(digest(p_secret,'sha256'),'hex') then raise exception 'Identidad de controlador no válida.'; end if;
  insert into public.pos_drawer_devices(id,secret_hash,label,last_seen,user_id)
  values(p_device_id,encode(digest(p_secret,'sha256'),'hex'),left(coalesce(p_label,'Caja POS'),100),now(),(staff->>'id')::uuid)
  on conflict(id) do update set last_seen=now(),label=excluded.label,user_id=excluded.user_id;
  return jsonb_build_object('ok',true);
end;
$$;
create or replace function public.request_pos_drawer(auth_token text,p_command_id uuid,p_device_id uuid default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare staff jsonb; target public.pos_drawer_devices; command public.pos_drawer_commands;
begin
  staff := to_jsonb(public.require_app_user(auth_token));
  select * into command from public.pos_drawer_commands c where c.id=p_command_id;
  if found then
    if command.requested_by <> (staff->>'id')::uuid then raise exception 'Orden no autorizada.'; end if;
    return jsonb_build_object('command',to_jsonb(command));
  end if;
  select * into target from public.pos_drawer_devices d where d.last_seen > now()-interval '12 seconds'
    and (p_device_id is null or d.id=p_device_id) order by d.last_seen desc,d.id limit 1;
  if not found then raise exception 'No hay una caja conectada. Abre la aplicación de caja en el PC de la caja y configura la impresora.'; end if;
  insert into public.pos_drawer_commands(id,device_id,requested_by) values(p_command_id,target.id,(staff->>'id')::uuid) returning * into command;
  return jsonb_build_object('command',to_jsonb(command),'device',target.label);
end;
$$;
create or replace function public.claim_pos_drawer(auth_token text,p_device_id uuid,p_secret text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare command public.pos_drawer_commands;
begin
  perform public.require_app_user(auth_token);
  if not exists(select 1 from public.pos_drawer_devices d where d.id=p_device_id and d.secret_hash=encode(digest(p_secret,'sha256'),'hex')) then raise exception 'Controlador no autorizado.'; end if;
  update public.pos_drawer_commands c set status='expired',finished_at=now() where c.device_id=p_device_id and c.status='pending' and c.created_at < now()-interval '15 seconds';
  select * into command from public.pos_drawer_commands c where c.device_id=p_device_id and c.status='pending' order by c.created_at,c.id for update skip locked limit 1;
  if not found then return jsonb_build_object('command',null); end if;
  update public.pos_drawer_commands c set status='claimed',claimed_at=now() where c.id=command.id;
  return jsonb_build_object('command',to_jsonb(command));
end;
$$;
create or replace function public.finish_pos_drawer(auth_token text,p_device_id uuid,p_secret text,p_command_id uuid,p_accepted boolean,p_error text default '')
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
begin
  perform public.require_app_user(auth_token);
  if not exists(select 1 from public.pos_drawer_devices d where d.id=p_device_id and d.secret_hash=encode(digest(p_secret,'sha256'),'hex')) then raise exception 'Controlador no autorizado.'; end if;
  update public.pos_drawer_commands c set status=case when p_accepted then 'accepted' else 'failed' end,finished_at=now(),error=left(coalesce(p_error,''),200)
  where c.id=p_command_id and c.device_id=p_device_id and c.status='claimed';
  return jsonb_build_object('ok',found);
end;
$$;
create or replace function public.get_pos_drawer_command(auth_token text,p_command_id uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare staff jsonb; result jsonb;
begin
  staff := to_jsonb(public.require_app_user(auth_token));
  select to_jsonb(c) into result from public.pos_drawer_commands c where c.id=p_command_id and c.requested_by=(staff->>'id')::uuid;
  return jsonb_build_object('command',result);
end;
$$;
revoke all on function public.register_pos_drawer(text,uuid,text,text),public.request_pos_drawer(text,uuid,uuid),public.claim_pos_drawer(text,uuid,text),public.finish_pos_drawer(text,uuid,text,uuid,boolean,text),public.get_pos_drawer_command(text,uuid) from public;
grant execute on function public.register_pos_drawer(text,uuid,text,text),public.request_pos_drawer(text,uuid,uuid),public.claim_pos_drawer(text,uuid,text),public.finish_pos_drawer(text,uuid,text,uuid,boolean,text),public.get_pos_drawer_command(text,uuid) to anon,authenticated;

notify pgrst, 'reload schema';



-- ARCHIVO: 20261007230000_abonos_consumos_coherentes.sql
-- Ejecutar UNA vez en el backend compartido, después de la migración de abonos.
-- Idempotente. Conserva los abonos archivados de cuentas cerradas.


-- Usa el mismo bloqueo de cuenta que record_session_payment. Un abono y una
-- modificación de consumo nunca validan el saldo simultáneamente.
create or replace function public.lock_session_consumption_account()
returns trigger language plpgsql security definer set search_path = public as $$
declare account_ids uuid[];
begin
  if tg_op = 'INSERT' then account_ids := array[new.session_id];
  elsif tg_op = 'DELETE' then account_ids := array[old.session_id];
  else account_ids := array[old.session_id,new.session_id];
  end if;
  perform 1 from public.table_sessions s where s.id = any(account_ids) order by s.id for update;
  if tg_op = 'DELETE' then return old; else return new; end if;
end;
$$;

-- Valida al terminar la sentencia para permitir retirar TODOS los productos
-- juntos, sin rechazar estados intermedios de una eliminación de varias filas.
create or replace function public.validate_session_consumption_payments()
returns trigger language plpgsql security definer set search_path = public as $$
declare account_ids uuid[]; account_id uuid; consumed numeric; paid numeric;
begin
  if tg_op = 'INSERT' then
    select array_agg(distinct session_id) into account_ids from new_consumption_rows;
  elsif tg_op = 'DELETE' then
    select array_agg(distinct session_id) into account_ids from old_consumption_rows;
  else
    select array_agg(distinct session_id) into account_ids from (
      select session_id from new_consumption_rows union select session_id from old_consumption_rows
    ) changed;
  end if;
  for account_id in select s.id from public.table_sessions s
    where s.id = any(account_ids) and s.status = 'open' order by s.id for update
  loop
    select coalesce(sum(i.quantity*round(i.unit_price)),0) into consumed
      from public.session_items i where i.session_id=account_id and i.status <> 'cancelled';
    select coalesce(sum(p.amount),0) into paid from public.session_payments p where p.session_id=account_id;
    if consumed > 0 and consumed < paid then
      raise exception 'No se puede reducir el consumo por debajo de los abonos. Conserva productos por el valor abonado o retira todo el consumo.';
    end if;
    if consumed = 0 and paid > 0 then
      delete from public.session_payments p where p.session_id=account_id;
    end if;
  end loop;
  return null;
end;
$$;

drop trigger if exists session_consumption_account_lock on public.session_items;
create trigger session_consumption_account_lock before insert or update or delete
  on public.session_items for each row execute function public.lock_session_consumption_account();
drop trigger if exists session_consumption_payments_insert on public.session_items;
create trigger session_consumption_payments_insert after insert on public.session_items
  referencing new table as new_consumption_rows for each statement execute function public.validate_session_consumption_payments();
drop trigger if exists session_consumption_payments_update on public.session_items;
create trigger session_consumption_payments_update after update on public.session_items
  referencing old table as old_consumption_rows new table as new_consumption_rows
  for each statement execute function public.validate_session_consumption_payments();
drop trigger if exists session_consumption_payments_delete on public.session_items;
create trigger session_consumption_payments_delete after delete on public.session_items
  referencing old table as old_consumption_rows for each statement execute function public.validate_session_consumption_payments();
revoke all on function public.lock_session_consumption_account(),public.validate_session_consumption_payments() from public,anon,authenticated;

-- Limpia únicamente cuentas abiertas que ya quedaron sin consumo antes de
-- instalar esta regla. No altera cuentas con consumo ni pagos archivados.
do $$
declare account_id uuid;
begin
  for account_id in select s.id from public.table_sessions s where s.status='open' order by s.id for update loop
    if not exists(select 1 from public.session_items i where i.session_id=account_id and i.status <> 'cancelled' and i.quantity*round(i.unit_price) > 0) then
      delete from public.session_payments p where p.session_id=account_id;
    end if;
  end loop;
end;
$$;
notify pgrst, 'reload schema';



-- ARCHIVO: 20261008120000_song_chat_turn_limit.sql
-- Tras cinco canciones pendientes de una mesa, cierra su chat de cliente
-- hasta que el equipo atienda el turno. Comparte el bloqueo con el limite
-- de canciones para cubrir solicitudes simultaneas desde varios dispositivos.
create or replace function public.enforce_song_chat_turn_limit()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.sender_type <> 'client' then return new; end if;
  perform pg_advisory_xact_lock(hashtextextended('song:' || new.table_id::text, 0));
  if exists(select 1 from public.chat_messages m where m.id = new.id) then return new; end if;
  if (select count(*) from public.service_requests r
      where r.table_id = new.table_id and r.status = 'pending'
        and r.request_type = 'other' and lower(r.message) like '%solicita la canci%n:%') >= 5 then
    raise exception 'Ya solicitaste 5 canciones en este turno. Espera a que termine tu turno.';
  end if;
  return new;
end;
$$;

drop trigger if exists chat_messages_song_turn_limit on public.chat_messages;
create trigger chat_messages_song_turn_limit before insert on public.chat_messages
for each row execute function public.enforce_song_chat_turn_limit();


-- ARCHIVO: 20261013160000_fast_reports_and_client_bill.sql


alter table public.business_settings
  add column if not exists client_bill_enabled boolean not null default true;

-- Realtime solo anuncia que hay cambios. Los importes se leen con el token del empleado.
create table if not exists public.pos_report_changes (
  sequence bigint generated always as identity primary key,
  operation_id text not null unique,
  action text not null,
  payload jsonb not null,
  created_at timestamptz not null default now()
);
alter table public.pos_report_changes enable row level security;
revoke all on public.pos_report_changes from public, anon, authenticated;

create or replace function public.publish_report_change(auth_token text, p_operation_id text, p_action text, p_payload jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare staff jsonb; saved public.pos_report_changes;
begin
  staff := to_jsonb(public.require_app_user(auth_token));
  if staff->>'role' not in ('boss','admin') then raise exception 'No autorizado'; end if;
  if p_action not in ('record_sale','edit_sale','delete_sale','clear_income','adjust_inventory','upsert_inventory','set_inventory_stock','delete_inventory','clear_inventory','update_inventory_movement_cost','clear_inventory_movements')
     or coalesce(length(p_operation_id),0) not between 1 and 200
     or jsonb_typeof(p_payload) <> 'object' or octet_length(p_payload::text) > 2000000 then
    raise exception 'Cambio no válido';
  end if;
  -- Orden de confirmación estable también cuando dos equipos escriben juntos.
  perform pg_advisory_xact_lock(1313102026);
  select * into saved from public.pos_report_changes c where c.operation_id=p_operation_id;
  if found then
    if saved.action <> p_action then raise exception 'Operación ya utilizada'; end if;
    return jsonb_build_object('ok',true,'sequence',saved.sequence,'duplicate',true);
  end if;
  insert into public.pos_report_changes(operation_id,action,payload)
    values(p_operation_id,p_action,p_payload) returning * into saved;
  perform realtime.send('{}'::jsonb,'reports-committed','admin',false);
  return jsonb_build_object('ok',true,'sequence',saved.sequence);
end;
$$;

create or replace function public.get_report_changes(auth_token text, p_after bigint default 0)
returns jsonb language plpgsql security definer set search_path = public as $$
declare staff jsonb; sales_allowed boolean; stock_allowed boolean; changes jsonb;
begin
  staff := to_jsonb(public.require_app_user(auth_token));
  sales_allowed := staff->>'role'='boss' or (staff->>'role'='admin' and (staff->'permissions' is null or staff->'permissions'='null'::jsonb or staff->'permissions' ? 'income'));
  stock_allowed := staff->>'role'='boss' or (staff->>'role'='admin' and (staff->'permissions' is null or staff->'permissions'='null'::jsonb or staff->'permissions' ?| array['inventory','movements']));
  if not sales_allowed and not stock_allowed then raise exception 'No autorizado'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('sequence',c.sequence,'action',c.action,'confirmedAt',c.created_at,'payload',
    (case when sales_allowed then c.payload else c.payload-'invoice'-'saleId' end)
    || case when stock_allowed then '{}'::jsonb else jsonb_build_object('movements','[]'::jsonb,'items','[]'::jsonb) end
  ) order by c.sequence),'[]'::jsonb) into changes
  from (select * from public.pos_report_changes where sequence > greatest(p_after,0) order by sequence limit 200) c;
  return jsonb_build_object('ok',true,'changes',changes,'hasMore',jsonb_array_length(changes)=200);
end;
$$;

revoke all on function public.publish_report_change(text,text,text,jsonb) from public;
revoke all on function public.get_report_changes(text,bigint) from public;
grant execute on function public.publish_report_change(text,text,text,jsonb) to anon, authenticated;
grant execute on function public.get_report_changes(text,bigint) to anon, authenticated;

notify pgrst, 'reload schema';



-- ARCHIVO: 20261019190000_pos_menu_cards.sql
-- Biblioteca de imágenes de Carta. No modifica ventas, solicitudes ni sus tablas.


create table if not exists public.pos_menu_cards (
  id uuid primary key,
  name text not null check (length(trim(name)) between 1 and 80),
  image_path text not null unique,
  all_tables boolean not null default true,
  sort_order integer not null default 0,
  version integer not null default 1,
  updated_at timestamptz not null default now()
);
create table if not exists public.pos_menu_card_tables (
  card_id uuid references public.pos_menu_cards(id) on delete cascade,
  table_id uuid references public.restaurant_tables(id) on delete cascade,
  primary key(card_id, table_id)
);
create index if not exists pos_menu_card_tables_table_idx on public.pos_menu_card_tables(table_id);
alter table public.pos_menu_cards enable row level security;
alter table public.pos_menu_card_tables enable row level security;
revoke all on public.pos_menu_cards, public.pos_menu_card_tables from public, anon, authenticated;

create or replace function public.pos_menu_can_manage(p_token text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(u->>'role' = 'boss' or (u->>'role' = 'admin' and
    (u->'permissions' is null or u->'permissions' = 'null'::jsonb or u->'permissions' ? 'brand')), false)
  from (select to_jsonb(public.app_user_for_token(p_token)) u) actor;
$$;

create or replace function public.pos_list_menu_cards(p_auth_token text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.pos_menu_can_manage(p_auth_token) then raise exception 'No tienes permiso para administrar la Carta.'; end if;
  return coalesce((select jsonb_agg(to_jsonb(c) || jsonb_build_object('table_ids',
    (select coalesce(jsonb_agg(t.table_id order by t.table_id), '[]'::jsonb) from public.pos_menu_card_tables t where t.card_id=c.id))
    order by c.sort_order, c.id) from public.pos_menu_cards c), '[]'::jsonb);
end; $$;

create or replace function public.pos_save_menu_card(p_id uuid, p_name text, p_image_path text,
  p_all_tables boolean, p_table_ids uuid[], p_expected_version integer, p_auth_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare old public.pos_menu_cards; saved public.pos_menu_cards;
begin
  if not public.pos_menu_can_manage(p_auth_token) then raise exception 'No tienes permiso para administrar la Carta.'; end if;
  perform pg_advisory_xact_lock(hashtext('pos_menu_cards'));
  select * into old from public.pos_menu_cards where id=p_id;
  -- Reintentar la misma alta/edición tras perder la respuesta no crea otra carta.
  if old.id is not null and old.name=trim(p_name) and old.image_path=p_image_path and old.all_tables=p_all_tables
    and array(select table_id from public.pos_menu_card_tables where card_id=p_id order by table_id)
      = array(select distinct unnest(coalesce(p_table_ids, array[]::uuid[])) order by 1) then
    return to_jsonb(old);
  end if;
  if p_expected_version is null or coalesce(old.version,0) <> p_expected_version then raise exception 'Otra persona cambió esta carta. Recarga la biblioteca antes de guardar.'; end if;
  if p_id is null or length(trim(coalesce(p_name,''))) not between 1 and 80 or p_all_tables is null then raise exception 'Nombre de carta inválido.'; end if;
  if old.id is null and (select count(*) from public.pos_menu_cards)>=2 then raise exception 'Máximo 2 imágenes. Elimina una antes de subir otra.'; end if;
  if p_image_path !~ ('^cards/' || p_id::text || '/[a-f0-9]{64}\.(jpg|png|webp)$')
    or not exists(select 1 from storage.objects where bucket_id='pos-menu-cards' and name=p_image_path) then
    raise exception 'Primero sube una imagen válida de esta carta.';
  end if;
  if exists(select 1 from unnest(coalesce(p_table_ids,array[]::uuid[])) t(id)
    where not exists(select 1 from public.restaurant_tables r where r.id=t.id and r.is_active)) then
    raise exception 'La selección contiene mesas inactivas. Recarga la biblioteca.';
  end if;
  insert into public.pos_menu_cards(id,name,image_path,all_tables,sort_order)
    values(p_id,trim(p_name),p_image_path,p_all_tables,coalesce((select max(sort_order)+1 from public.pos_menu_cards),0))
    on conflict(id) do update set name=excluded.name,image_path=excluded.image_path,all_tables=excluded.all_tables,
      version=pos_menu_cards.version+1,updated_at=clock_timestamp() returning * into saved;
  delete from public.pos_menu_card_tables where card_id=p_id;
  insert into public.pos_menu_card_tables select p_id, id from (select distinct unnest(coalesce(p_table_ids,array[]::uuid[])) id) t;
  return to_jsonb(saved);
end; $$;

create or replace function public.pos_delete_menu_card(p_id uuid, p_expected_version integer, p_auth_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public.pos_menu_can_manage(p_auth_token) then raise exception 'No tienes permiso para administrar la Carta.'; end if;
  perform pg_advisory_xact_lock(hashtext('pos_menu_cards'));
  if p_expected_version is null or exists(select 1 from public.pos_menu_cards where id=p_id and version<>p_expected_version) then
    raise exception 'Otra persona cambió esta carta. Recarga la biblioteca.';
  end if;
  delete from public.pos_menu_cards where id=p_id;
  return jsonb_build_object('ok',true);
end; $$;

create or replace function public.pos_reorder_menu_cards(p_ids uuid[], p_auth_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public.pos_menu_can_manage(p_auth_token) then raise exception 'No tienes permiso para administrar la Carta.'; end if;
  perform pg_advisory_xact_lock(hashtext('pos_menu_cards'));
  if coalesce(cardinality(p_ids),0)<>(select count(*) from public.pos_menu_cards)
    or (select count(distinct id) from unnest(p_ids) t(id))<>cardinality(p_ids)
    or exists(select 1 from unnest(p_ids) t(id) where not exists(select 1 from public.pos_menu_cards c where c.id=t.id)) then
    raise exception 'La biblioteca cambió. Recárgala antes de ordenar.';
  end if;
  update public.pos_menu_cards c set sort_order=t.position::integer,version=c.version+1,updated_at=clock_timestamp()
    from unnest(p_ids) with ordinality t(id,position) where c.id=t.id and c.sort_order<>t.position;
  return jsonb_build_object('ok',true);
end; $$;

create or replace function public.pos_get_menu_cards(p_table_id uuid, p_table_access_code text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.valid_table_access(p_table_id,p_table_access_code) then raise exception 'Selecciona una mesa con un QR válido para ver la Carta.'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,'image_path',c.image_path)
    order by c.sort_order,c.id) from public.pos_menu_cards c where c.all_tables
    or exists(select 1 from public.pos_menu_card_tables t where t.card_id=c.id and t.table_id=p_table_id)), '[]'::jsonb);
end; $$;

insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('pos-menu-cards','pos-menu-cards',false,15728640,array['image/jpeg','image/png','image/webp'])
on conflict(id) do update set public=false,file_size_limit=excluded.file_size_limit,allowed_mime_types=excluded.allowed_mime_types;

create or replace function public.pos_menu_image_readable(p_path text)
returns boolean language sql stable security definer set search_path = public as $$
  select public.pos_menu_can_manage(public.request_header('x-app-token')) or exists(
    select 1 from public.pos_menu_cards c where c.image_path=p_path and exists(
      select 1 from public.restaurant_tables r where r.is_active and public.valid_table_header(r.id)
      and (c.all_tables or exists(select 1 from public.pos_menu_card_tables t where t.card_id=c.id and t.table_id=r.id))));
$$;
drop policy if exists pos_menu_images_read on storage.objects;
create policy pos_menu_images_read on storage.objects for select to anon,authenticated
using(bucket_id='pos-menu-cards' and public.pos_menu_image_readable(name));
drop policy if exists pos_menu_images_insert on storage.objects;
create policy pos_menu_images_insert on storage.objects for insert to anon,authenticated
with check(bucket_id='pos-menu-cards' and public.pos_menu_can_manage(public.request_header('x-app-token'))
  and name ~ '^cards/[0-9a-f-]{36}/[a-f0-9]{64}\.(jpg|png|webp)$');
-- Objetos inmutables: reemplazar publica una ruta nueva antes de retirar la anterior.
drop policy if exists pos_menu_images_delete on storage.objects;
create or replace function public.pos_menu_image_deletable(p_path text)
returns boolean language sql stable security definer set search_path = public as $$
  select public.pos_menu_can_manage(public.request_header('x-app-token'))
    and not exists(select 1 from public.pos_menu_cards c where c.image_path=p_path);
$$;
create policy pos_menu_images_delete on storage.objects for delete to anon,authenticated
using(bucket_id='pos-menu-cards' and public.pos_menu_image_deletable(name));

revoke all on function public.pos_menu_can_manage(text),public.pos_menu_image_readable(text),public.pos_menu_image_deletable(text),
  public.pos_list_menu_cards(text),public.pos_save_menu_card(uuid,text,text,boolean,uuid[],integer,text),
  public.pos_delete_menu_card(uuid,integer,text),public.pos_reorder_menu_cards(uuid[],text),public.pos_get_menu_cards(uuid,text) from public;
grant execute on function public.pos_menu_can_manage(text),public.pos_menu_image_readable(text),public.pos_menu_image_deletable(text),
  public.pos_list_menu_cards(text),public.pos_save_menu_card(uuid,text,text,boolean,uuid[],integer,text),
  public.pos_delete_menu_card(uuid,integer,text),public.pos_reorder_menu_cards(uuid[],text),public.pos_get_menu_cards(uuid,text) to anon,authenticated;



-- ARCHIVO: 20261019220000_pos_menu_cards_limit_two.sql
-- Limita nuevas cartas a dos imágenes sin eliminar imágenes existentes.


create or replace function public.pos_save_menu_card(p_id uuid, p_name text, p_image_path text,
  p_all_tables boolean, p_table_ids uuid[], p_expected_version integer, p_auth_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare old public.pos_menu_cards; saved public.pos_menu_cards;
begin
  if not public.pos_menu_can_manage(p_auth_token) then raise exception 'No tienes permiso para administrar la Carta.'; end if;
  perform pg_advisory_xact_lock(hashtext('pos_menu_cards'));
  select * into old from public.pos_menu_cards where id=p_id;
  -- Reintentar la misma alta/edición tras perder la respuesta no crea otra carta.
  if old.id is not null and old.name=trim(p_name) and old.image_path=p_image_path and old.all_tables=p_all_tables
    and array(select table_id from public.pos_menu_card_tables where card_id=p_id order by table_id)
      = array(select distinct unnest(coalesce(p_table_ids, array[]::uuid[])) order by 1) then
    return to_jsonb(old);
  end if;
  if p_expected_version is null or coalesce(old.version,0) <> p_expected_version then raise exception 'Otra persona cambió esta carta. Recarga la biblioteca antes de guardar.'; end if;
  if p_id is null or length(trim(coalesce(p_name,''))) not between 1 and 80 or p_all_tables is null then raise exception 'Nombre de carta inválido.'; end if;
  if old.id is null and (select count(*) from public.pos_menu_cards)>=2 then raise exception 'Máximo 2 imágenes. Elimina una antes de subir otra.'; end if;
  if p_image_path !~ ('^cards/' || p_id::text || '/[a-f0-9]{64}\.(jpg|png|webp)$')
    or not exists(select 1 from storage.objects where bucket_id='pos-menu-cards' and name=p_image_path) then
    raise exception 'Primero sube una imagen válida de esta carta.';
  end if;
  if exists(select 1 from unnest(coalesce(p_table_ids,array[]::uuid[])) t(id)
    where not exists(select 1 from public.restaurant_tables r where r.id=t.id and r.is_active)) then
    raise exception 'La selección contiene mesas inactivas. Recarga la biblioteca.';
  end if;
  insert into public.pos_menu_cards(id,name,image_path,all_tables,sort_order)
    values(p_id,trim(p_name),p_image_path,p_all_tables,coalesce((select max(sort_order)+1 from public.pos_menu_cards),0))
    on conflict(id) do update set name=excluded.name,image_path=excluded.image_path,all_tables=excluded.all_tables,
      version=pos_menu_cards.version+1,updated_at=clock_timestamp() returning * into saved;
  delete from public.pos_menu_card_tables where card_id=p_id;
  insert into public.pos_menu_card_tables select p_id, id from (select distinct unnest(coalesce(p_table_ids,array[]::uuid[])) id) t;
  return to_jsonb(saved);
end; $$;



-- ARCHIVO: 20261019233000_report_change_batches.sql
-- Publica un conjunto completo de avisos confirmados en una transacción.
-- Conserva la bitácora, los IDs y los permisos de lectura existentes.


create or replace function public.publish_report_changes_batch(auth_token text, p_changes jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  staff jsonb;
  change jsonb;
  saved public.pos_report_changes;
  receipts jsonb := '[]'::jsonb;
  inserted boolean := false;
  duplicate boolean;
begin
  staff := to_jsonb(public.require_app_user(auth_token));
  if staff->>'role' not in ('boss','admin') then raise exception 'No autorizado'; end if;
  if p_changes is null or jsonb_typeof(p_changes) <> 'array' then raise exception 'Lote no válido'; end if;
  if jsonb_array_length(p_changes) not between 1 and 20 or octet_length(p_changes::text)>5000000 then
    raise exception 'Lote no válido';
  end if;
  perform pg_advisory_xact_lock(1313102026);
  for change in select value from jsonb_array_elements(p_changes) loop
    if coalesce(change->>'action','') not in ('record_sale','edit_sale','delete_sale','clear_income','adjust_inventory','upsert_inventory','set_inventory_stock','delete_inventory','clear_inventory','update_inventory_movement_cost','clear_inventory_movements')
      or coalesce(length(change->>'operationId'),0) not between 1 and 200
      or coalesce(jsonb_typeof(change->'payload'),'null') <> 'object'
      or octet_length((change->'payload')::text)>2000000 then
      raise exception 'Cambio no válido';
    end if;
    select * into saved from public.pos_report_changes c where c.operation_id=change->>'operationId';
    duplicate := found;
    if duplicate then
      if saved.action<>change->>'action' then raise exception 'Operación ya utilizada'; end if;
    else
      insert into public.pos_report_changes(operation_id,action,payload)
        values(change->>'operationId',change->>'action',change->'payload') returning * into saved;
      inserted := true;
    end if;
    receipts := receipts || jsonb_build_array(jsonb_build_object('operationId',saved.operation_id,'sequence',saved.sequence,'duplicate',duplicate));
  end loop;
  if inserted then perform realtime.send('{}'::jsonb,'reports-committed','admin',false); end if;
  return jsonb_build_object('ok',true,'results',receipts);
end;
$$;

revoke all on function public.publish_report_changes_batch(text,jsonb) from public;
grant execute on function public.publish_report_changes_batch(text,jsonb) to anon,authenticated;
notify pgrst,'reload schema';

-- install/03_NEGOCIO.sql
-- Dulzor: marca inicial, primer Jefe y almacenamiento de imágenes.
-- Ejecutar DESPUÉS de 01_BASE.sql y 02_ACTUALIZACIONES.sql.

set local search_path = public, extensions;

insert into public.business_settings(is_primary,business_name,subtitle,accent_color,currency,logo_url)
values(true,'Dulzor','Servicio a la mesa','#111111','COP','images/logo.svg')
on conflict(is_primary) do nothing;

create or replace function public.dp_setup_status()
returns boolean language sql stable security definer set search_path=public as $$
  select not exists(select 1 from public.app_users);
$$;

create or replace function public.dp_create_boss(p_name text,p_username text,p_pin text)
returns jsonb language plpgsql security definer set search_path=public,extensions as $$
begin
  perform pg_advisory_xact_lock(hashtext('dp-first-boss'));
  if exists(select 1 from public.app_users) then raise exception 'El primer Jefe ya fue creado.';end if;
  if length(trim(coalesce(p_name,''))) not between 2 and 80 or coalesce(p_username,'') !~ '^[a-z0-9._-]{3,40}$' or coalesce(p_pin,'') !~ '^[0-9]{4,12}$' then
    raise exception 'Nombre de 2 a 80 caracteres, usuario de 3 a 40 caracteres y PIN de 4 a 12 dígitos.';
  end if;
  insert into public.app_users(full_name,username,pin_hash,role,permissions,is_active)
  values(trim(p_name),p_username,crypt(p_pin,gen_salt('bf',10)),'boss','[]'::jsonb,true);
  return jsonb_build_object('ok',true);
end;$$;
revoke all on function public.dp_setup_status() from public;
revoke all on function public.dp_create_boss(text,text,text) from public;
grant execute on function public.dp_setup_status() to anon;
grant execute on function public.dp_create_boss(text,text,text) to anon;

insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('product-images','product-images',true,5242880,array['image/png','image/jpeg','image/webp']),
      ('brand-assets','brand-assets',true,10485760,array['image/png','image/jpeg','image/webp','image/svg+xml'])
on conflict(id) do nothing;

drop policy if exists dp_product_images_read on storage.objects;
create policy dp_product_images_read on storage.objects for select to anon using(bucket_id='product-images');
drop policy if exists dp_product_images_insert on storage.objects;
create policy dp_product_images_insert on storage.objects for insert to anon
with check(bucket_id='product-images' and public.app_can_access_section('inventory'));
drop policy if exists dp_product_images_update on storage.objects;
create policy dp_product_images_update on storage.objects for update to anon
using(bucket_id='product-images' and public.app_can_access_section('inventory'))
with check(bucket_id='product-images' and public.app_can_access_section('inventory'));
drop policy if exists dp_product_images_delete on storage.objects;
create policy dp_product_images_delete on storage.objects for delete to anon
using(bucket_id='product-images' and public.app_can_access_section('inventory'));
drop policy if exists dp_brand_read on storage.objects;
create policy dp_brand_read on storage.objects for select to anon using(bucket_id='brand-assets');
drop policy if exists dp_brand_manage on storage.objects;
create policy dp_brand_manage on storage.objects for all to anon
using(bucket_id='brand-assets' and public.app_can_access_section('brand'))
with check(bucket_id='brand-assets' and public.app_can_access_section('brand'));

-- Broadcast is already used by el sistema; enable table change subscriptions too.
do $$declare relation text; begin
  foreach relation in array array['business_settings','restaurant_tables','menu_categories','menu_items','service_requests','table_sessions','session_items','app_users'] loop
    if not exists(select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename=relation) then
      execute format('alter publication supabase_realtime add table public.%I',relation);
    end if;
  end loop;
end;$$;
notify pgrst,'reload schema';

-- install/04_PIN_4_A_12.sql
-- Actualización para instalaciones que ya ejecutaron 01, 02 y 03.
-- Permite PIN numéricos de 4 a 12 dígitos para el primer Jefe.
-- Los usuarios creados desde el panel ya admiten ese mismo rango.
-- No modifica usuarios ni contraseñas existentes. Se puede repetir.


create or replace function public.dp_create_boss(p_name text,p_username text,p_pin text)
returns jsonb language plpgsql security definer set search_path=public,extensions as $$
begin
  perform pg_advisory_xact_lock(hashtext('dp-first-boss'));
  if exists(select 1 from public.app_users) then raise exception 'El primer Jefe ya fue creado.';end if;
  if length(trim(coalesce(p_name,''))) not between 2 and 80 or coalesce(p_username,'') !~ '^[a-z0-9._-]{3,40}$' or coalesce(p_pin,'') !~ '^[0-9]{4,12}$' then
    raise exception 'Nombre de 2 a 80 caracteres, usuario de 3 a 40 caracteres y PIN de 4 a 12 dígitos.';
  end if;
  insert into public.app_users(full_name,username,pin_hash,role,permissions,is_active)
  values(trim(p_name),p_username,crypt(p_pin,gen_salt('bf',10)),'boss','[]'::jsonb,true);
  return jsonb_build_object('ok',true);
end;$$;

revoke all on function public.dp_create_boss(text,text,text) from public;
grant execute on function public.dp_create_boss(text,text,text) to anon;
notify pgrst,'reload schema';

-- install/05_PEDIDOS_MESERO.sql
-- Avisos de pedidos tomados por el mesero, sin volver a agregar consumos.
-- Ejecutar después de 01, 02 y 03. Se puede repetir.


alter table public.service_requests
  add column if not exists request_source text not null default 'client',
  add column if not exists requested_by_user_id uuid references public.app_users(id) on delete set null,
  add column if not exists requested_by_name text;

create or replace function public.dp_notify_waiter_order(p_request_id uuid,p_session_id uuid,p_item_ids uuid[])
returns jsonb language plpgsql security definer set search_path=public,extensions as $$
declare
  actor public.app_users;
  account public.table_sessions;
  saved public.service_requests;
  detail text;
  matched integer;
begin
  actor := public.require_app_user(public.request_header('x-app-token'));
  if actor.role <> 'waiter' then raise exception 'Esta solicitud corresponde a un mesero.'; end if;
  if p_request_id is null or coalesce(cardinality(p_item_ids),0) not between 1 and 100 then
    raise exception 'El pedido no contiene productos válidos.';
  end if;
  -- The same notice may be retried after a lost response, including after checkout.
  perform pg_advisory_xact_lock(hashtext('dp-waiter-order:' || p_request_id::text));
  select * into saved from public.service_requests where id=p_request_id;
  if saved.id is not null then
    if saved.session_id is distinct from p_session_id then raise exception 'La solicitud pertenece a otra cuenta.'; end if;
    return jsonb_build_object('request',to_jsonb(saved),'duplicate',true);
  end if;
  select * into account from public.table_sessions where id=p_session_id for update;
  if account.id is null or account.status <> 'open' then
    -- A delayed notice must not reopen a closed table or create another account.
    return jsonb_build_object('skipped',true,'request',jsonb_build_object('id',p_request_id,'status','resolved'));
  end if;
  select count(*),string_agg(i.quantity::text || ' × ' || i.item_name ||
    case when coalesce(i.notes,'')<>'' then ' (' || i.notes || ')' else '' end,'; ' order by i.created_at,i.id)
    into matched,detail from public.session_items i
    where i.id=any(p_item_ids) and i.session_id=account.id and i.table_id=account.table_id
      and i.status<>'cancelled' and i.created_by_user_id=actor.id;
  if matched <> cardinality(p_item_ids) then raise exception 'El pedido debe contener productos guardados por este mesero en esta mesa.'; end if;
  if not p_request_id=any(p_item_ids) then raise exception 'Identificador de pedido inválido.'; end if;
  insert into public.service_requests(id,table_id,session_id,request_type,message,request_source,requested_by_user_id,requested_by_name)
    values(p_request_id,account.table_id,account.id,'other',left(detail,1000),'waiter',actor.id,
      left(coalesce(nullif(actor.full_name,''),actor.username),80))
    returning * into saved;
  return jsonb_build_object('request',to_jsonb(saved),'duplicate',false);
end;$$;

revoke all on function public.dp_notify_waiter_order(uuid,uuid,uuid[]) from public;
grant execute on function public.dp_notify_waiter_order(uuid,uuid,uuid[]) to anon;
notify pgrst,'reload schema';

-- install/06_OPCIONES_QR.sql
-- Opciones visibles al escanear el QR de una mesa.
-- Se puede repetir. Conserva la configuración y los datos existentes.

alter table public.business_settings
  add column if not exists client_waiter_enabled boolean not null default true,
  add column if not exists client_menu_enabled boolean not null default true,
  add column if not exists client_chat_enabled boolean not null default true;
notify pgrst,'reload schema';

-- install/07_COMANDAS_MESERO.sql
-- Comandas de mesa: enviar, revisar, aceptar y corregir sin duplicar consumos.
-- Ejecutar después de 01 a 06. Se puede repetir sin borrar información.

create table if not exists public.waiter_comandas (
  id uuid primary key,table_id uuid not null references public.restaurant_tables(id) on delete cascade,
  session_id uuid not null references public.table_sessions(id) on delete cascade,
  created_by_user_id uuid references public.app_users(id) on delete set null,
  notes text not null default '' check(length(notes)<=500),version integer not null default 1,
  created_at timestamptz not null default now(),updated_at timestamptz not null default now()
);
alter table public.waiter_comandas
  add column if not exists items jsonb not null default '[]'::jsonb,
  add column if not exists accepted_at timestamptz,
  add column if not exists accepted_by_user_id uuid references public.app_users(id) on delete set null;
alter table public.session_items
  add column if not exists waiter_comanda_id uuid references public.waiter_comandas(id) on delete set null,
  add column if not exists web_product_id uuid,
  add column if not exists waiter_options jsonb not null default '{}'::jsonb,
  add column if not exists waiter_line_notes text not null default '';
create index if not exists session_items_waiter_comanda_idx on public.session_items(waiter_comanda_id);
create index if not exists waiter_comandas_session_idx on public.waiter_comandas(session_id);
create table if not exists public.waiter_comanda_operations (
  id uuid primary key,actor_id uuid not null references public.app_users(id) on delete cascade,
  signature text not null,result jsonb not null,created_at timestamptz not null default now()
);
-- Preserve any comanda saved by an earlier copy of this migration.
update public.waiter_comandas c set accepted_at=c.created_at,items=coalesce((
  select jsonb_agg(jsonb_build_object('id',i.id,'product_id',i.web_product_id,'name',i.item_name,
    'quantity',i.quantity,'unit_price',i.unit_price,'notes',i.waiter_line_notes,'options',i.waiter_options) order by i.created_at,i.id)
  from public.session_items i where i.waiter_comanda_id=c.id and i.status<>'cancelled'
),'[]'::jsonb) where c.accepted_at is null and c.items='[]'::jsonb
  and exists(select 1 from public.session_items i where i.waiter_comanda_id=c.id);
alter table public.waiter_comandas enable row level security;
-- Repair the attendant on still-open accounts created before this update.
update public.table_sessions s set assigned_waiter_id=(
  select c.created_by_user_id from public.waiter_comandas c join public.app_users u on u.id=c.created_by_user_id and u.role='waiter'
  where c.session_id=s.id order by c.created_at,c.id limit 1
) where s.status='open' and not exists(select 1 from public.app_users u where u.id=s.assigned_waiter_id and u.role='waiter')
  and exists(select 1 from public.waiter_comandas c join public.app_users u on u.id=c.created_by_user_id and u.role='waiter' where c.session_id=s.id);
alter table public.waiter_comanda_operations enable row level security;
revoke all on public.waiter_comandas,public.waiter_comanda_operations from anon,authenticated;

create or replace function public.enforce_staff_mutation_limits()
returns trigger language plpgsql set search_path=public,extensions as $$
declare actor public.app_users;
begin
  actor:=public.app_user_for_token(public.request_header('x-app-token'));
  if actor.id is null then return new;end if;
  if tg_table_name='session_items' and new.status='cancelled' and old.status is distinct from new.status and actor.role<>'boss' then
    if new.waiter_comanda_id is null or new.waiter_comanda_id is distinct from old.waiter_comanda_id
      or new.session_id is distinct from old.session_id or not exists(
        select 1 from public.waiter_comandas c join public.table_sessions s on s.id=c.session_id
        where c.id=old.waiter_comanda_id and s.status='open' and
        ((actor.role='waiter' and c.created_by_user_id=actor.id) or
         (actor.role='admin' and(public.app_can_access_section('dashboard') or public.app_can_access_section('service'))))
      ) then raise exception 'No puedes quitar productos de esta comanda.';end if;
  end if;
  if tg_table_name='table_sessions' and actor.role='waiter' and new.status is distinct from old.status then
    raise exception 'El Mesero solo puede agregar o editar consumos.';
  end if;
  return new;
end;$$;

create or replace function public.dp_waiter_comanda_result(p_id uuid)
returns jsonb language sql stable security definer set search_path=public,extensions as $$
  select jsonb_build_object('comanda',to_jsonb(c)||jsonb_build_object('waiter_name',(select coalesce(nullif(full_name,''),username) from public.app_users where id=c.created_by_user_id)),
    'session',to_jsonb(s)||jsonb_build_object('assigned_waiter',(select public.public_user(u) from public.app_users u where u.id=s.assigned_waiter_id),'session_items',
    coalesce((select jsonb_agg(to_jsonb(i) order by i.created_at,i.id) from public.session_items i where i.session_id=s.id),'[]'::jsonb)),
    'request',(select to_jsonb(r) from public.service_requests r where r.id=c.id))
  from public.waiter_comandas c join public.table_sessions s on s.id=c.session_id where c.id=p_id;
$$;

-- Private: accepting a new comanda or correcting an accepted one uses this
-- exact same set of line IDs. A retry cannot add another consumption.
create or replace function public.dp_apply_waiter_comanda(p_id uuid,p_actor uuid)
returns void language plpgsql security definer set search_path=public,extensions as $$
declare c public.waiter_comandas;account public.table_sessions;item jsonb;line_id uuid;product_id uuid;
  line_ids uuid[]:='{}';detail text;next_total numeric;other_total numeric;paid numeric;
begin
  select * into c from public.waiter_comandas where id=p_id;
  if c.id is null then raise exception 'La comanda ya no existe.';end if;
  select * into account from public.table_sessions where id=c.session_id for update;
  if account.id is null or account.status<>'open' then raise exception 'Esta cuenta ya se cerró. Vuelve a las mesas.';end if;
  select * into c from public.waiter_comandas where id=p_id for update;
  select coalesce(sum((value->>'quantity')::numeric*(value->>'unit_price')::numeric),0) into next_total from jsonb_array_elements(c.items);
  select coalesce(sum(quantity*round(unit_price)),0) into other_total from public.session_items
    where session_id=account.id and status<>'cancelled' and waiter_comanda_id is distinct from p_id;
  select coalesce(sum(amount),0) into paid from public.session_payments where session_id=account.id;
  if next_total+other_total<paid then raise exception 'El consumo no puede quedar por debajo de los abonos registrados.';end if;
  for item in select value from jsonb_array_elements(c.items) loop
    line_id:=(item->>'id')::uuid;product_id:=(item->>'product_id')::uuid;
    if exists(select 1 from public.session_items where id=line_id and waiter_comanda_id is distinct from p_id) then raise exception 'El producto pertenece a otro pedido.';end if;
    line_ids:=array_append(line_ids,line_id);
    select string_agg(value,' · ') into detail from jsonb_array_elements_text(coalesce(item->'options'->'labels','[]'::jsonb));
    detail:=concat_ws(' · ',nullif(detail,''),nullif(item->>'notes',''));
    insert into public.session_items(id,session_id,table_id,menu_item_id,item_name,quantity,unit_price,notes,status,
      created_by_user_id,updated_by_user_id,waiter_comanda_id,web_product_id,waiter_options,waiter_line_notes)
    -- The web menu and custom products are sales lines, independent of inventory.
    values(line_id,account.id,c.table_id,null,item->>'name',
      (item->>'quantity')::integer,(item->>'unit_price')::numeric,detail,'served',c.created_by_user_id,p_actor,p_id,product_id,item->'options',coalesce(item->>'notes',''))
    on conflict(id) do update set item_name=excluded.item_name,menu_item_id=excluded.menu_item_id,quantity=excluded.quantity,
      unit_price=excluded.unit_price,notes=excluded.notes,status='served',updated_by_user_id=p_actor,web_product_id=excluded.web_product_id,
      waiter_options=excluded.waiter_options,waiter_line_notes=excluded.waiter_line_notes,updated_at=now();
  end loop;
  update public.session_items set status='cancelled',updated_by_user_id=p_actor,updated_at=now()
    where waiter_comanda_id=p_id and not(id=any(line_ids)) and status<>'cancelled';
  update public.waiter_comandas set accepted_at=coalesce(accepted_at,now()),accepted_by_user_id=coalesce(accepted_by_user_id,p_actor),updated_at=now() where id=p_id;
end;$$;

-- Acknowledging a notice only marks it as reviewed. Applying the products is
-- explicit in dp_accept_waiter_comanda, after reviewing/printing the comanda.
create or replace function public.dp_accept_comanda_on_ack()
returns trigger language plpgsql security definer set search_path=public,extensions as $$
declare actor public.app_users;
begin
  if new.status='acknowledged' and exists(select 1 from public.waiter_comandas where id=new.id and accepted_at is null) then
    actor:=public.require_app_user(public.request_header('x-app-token'));
    if actor.role='waiter' or not(public.app_can_access_section('dashboard') or public.app_can_access_section('service')) then
      raise exception 'La comanda debe ser aceptada por administración.';
    end if;
  end if;
  return new;
end;$$;
drop trigger if exists dp_comanda_accept on public.service_requests;
create trigger dp_comanda_accept before update on public.service_requests for each row execute function public.dp_accept_comanda_on_ack();

create or replace function public.acknowledge_service_requests(
  auth_token text,ids uuid[],acknowledged_at timestamptz default now(),message text default null
) returns jsonb language plpgsql security definer set search_path=public,extensions as $$
declare staff_user public.app_users;result jsonb;
begin
  staff_user:=public.require_app_user(auth_token);
  if coalesce(array_length(ids,1),0) not between 1 and 50 then raise exception 'Solicitudes inválidas.';end if;
  perform 1 from public.service_requests where id=any(ids) order by id for update;
  with changed as (
    update public.service_requests r set status='acknowledged',acknowledged_by_user_id=staff_user.id,
      acknowledged_at=acknowledge_service_requests.acknowledged_at,
      message=case when acknowledge_service_requests.message is null then r.message else left(acknowledge_service_requests.message,1000) end
    where r.id=any(ids) returning r.*
  ) select coalesce(jsonb_agg(to_jsonb(changed)),'[]'::jsonb) into result from changed;
  return result;
end;$$;

create or replace function public.dp_list_waiter_comandas()
returns jsonb language plpgsql security definer set search_path=public,extensions as $$
declare actor public.app_users;result jsonb;
begin
  actor:=public.require_app_user(public.request_header('x-app-token'));
  if actor.role<>'waiter' and not(public.app_can_access_section('dashboard') or public.app_can_access_section('service')) then raise exception 'No tienes acceso a las comandas.';end if;
  select coalesce(jsonb_agg(entry order by changed desc),'[]'::jsonb) into result from (
    select c.updated_at as changed,to_jsonb(c)||jsonb_build_object(
      'table',jsonb_build_object('table_number',t.table_number,'table_name',t.table_name),
      'waiter_name',coalesce(nullif(u.full_name,''),u.username,'Mesero'),'request_status',coalesce(r.status,'resolved'),
      'items',coalesce((select jsonb_agg(jsonb_build_object('id',value->'id','web_product_id',value->'product_id',
        'item_name',value->'name','quantity',value->'quantity','unit_price',value->'unit_price',
        'waiter_options',value->'options','waiter_line_notes',value->'notes') order by position)
        from jsonb_array_elements(c.items) with ordinality a(value,position)),'[]'::jsonb)
    ) as entry from public.waiter_comandas c join public.table_sessions s on s.id=c.session_id and s.status='open'
    join public.restaurant_tables t on t.id=c.table_id left join public.app_users u on u.id=c.created_by_user_id
    left join public.service_requests r on r.id=c.id where actor.role<>'waiter' or c.created_by_user_id=actor.id
  ) q;
  return jsonb_build_object('orders',result);
end;$$;

create or replace function public.dp_accept_waiter_comanda(p_comanda_id uuid,p_expected_version integer)
returns jsonb language plpgsql security definer set search_path=public,extensions as $$
declare actor public.app_users;c public.waiter_comandas;
begin
  actor:=public.require_app_user(public.request_header('x-app-token'));
  if actor.role='waiter' or not(public.app_can_access_section('dashboard') or public.app_can_access_section('service')) then raise exception 'Esta operación requiere administración.';end if;
  select * into c from public.waiter_comandas where id=p_comanda_id;
  if c.id is null then raise exception 'La comanda ya no existe.';end if;
  perform 1 from public.service_requests where id=p_comanda_id for update;
  perform 1 from public.restaurant_tables where id=c.table_id for update;
  perform 1 from public.table_sessions where id=c.session_id and status='open' for update;
  if not found then raise exception 'Esta cuenta ya se cerró.';end if;
  select * into c from public.waiter_comandas where id=p_comanda_id for update;
  if c.accepted_at is not null then return public.dp_waiter_comanda_result(c.id)||jsonb_build_object('duplicate',true);end if;
  if c.version is distinct from p_expected_version then raise exception 'La comanda cambió en otro equipo. Revisa los cambios antes de aceptar.';end if;
  if jsonb_array_length(c.items)=0 then raise exception 'La comanda no contiene productos.';end if;
  perform public.dp_apply_waiter_comanda(c.id,actor.id);
  update public.service_requests set status='acknowledged',acknowledged_at=now(),acknowledged_by_user_id=actor.id where id=c.id;
  return public.dp_waiter_comanda_result(c.id)||jsonb_build_object('duplicate',false);
end;$$;

create or replace function public.dp_save_waiter_comanda(
  p_operation_id uuid,p_comanda_id uuid,p_table_id uuid,p_session_id uuid,p_expected_version integer,p_items jsonb,p_notes text default ''
) returns jsonb language plpgsql security definer set search_path=public,extensions as $$
declare actor public.app_users;account public.table_sessions;c public.waiter_comandas;receipt public.waiter_comanda_operations;
  item jsonb;line_id uuid;product_id uuid;unit_value numeric;units integer;options jsonb;line_notes text;detail text;
  line_ids uuid[]:='{}';clean_items jsonb:='[]'::jsonb;fingerprint text;result jsonb;is_new boolean;can_manage boolean;effective_table_id uuid;
begin
  actor:=public.require_app_user(public.request_header('x-app-token'));
  can_manage:=actor.role in ('boss','admin') and(public.app_can_access_section('dashboard') or public.app_can_access_section('service'));
  if actor.role<>'waiter' and not can_manage then raise exception 'No tienes permiso para editar comandas.';end if;
  if p_operation_id is null or p_comanda_id is null or p_table_id is null or jsonb_typeof(p_items) is distinct from 'array'
    or jsonb_array_length(p_items)>100 or length(coalesce(p_notes,''))>500 then raise exception 'Revisa los productos y las notas del pedido.';end if;
  fingerprint:=encode(digest(jsonb_build_array(actor.id,p_comanda_id,p_table_id,p_session_id,p_expected_version,p_items,p_notes)::text,'sha256'),'hex');
  perform pg_advisory_xact_lock(hashtext('dp-comanda-operation:'||p_operation_id::text));
  select * into receipt from public.waiter_comanda_operations where id=p_operation_id;
  if receipt.id is not null then
    if receipt.actor_id is distinct from actor.id or receipt.signature<>fingerprint then raise exception 'La operación ya existe con otro contenido.';end if;
    result:=public.dp_waiter_comanda_result((receipt.result->'comanda'->>'id')::uuid);
    return coalesce(result,receipt.result)||jsonb_build_object('duplicate',true,'closed',not exists(select 1 from public.table_sessions where id=(receipt.result->'session'->>'id')::uuid and status='open'));
  end if;
  perform 1 from public.service_requests where id=p_comanda_id for update;
  select * into c from public.waiter_comandas where id=p_comanda_id for update;is_new:=c.id is null;
  if not is_new then
    if p_session_id is not null and c.session_id<>p_session_id then raise exception 'La comanda ya no pertenece a esta cuenta.';end if;
    select * into account from public.table_sessions where id=c.session_id for update;
    if account.id is null or account.status<>'open' then raise exception 'Esta cuenta ya se cerró. Vuelve a las mesas.';end if;
    effective_table_id:=account.table_id;
  else
    effective_table_id:=p_table_id;
  end if;
  perform 1 from public.restaurant_tables where id=effective_table_id and is_active for update;
  if not found then raise exception 'La mesa ya no está disponible.';end if;
  -- The open account determines the current table; the comanda may still contain its previous table ID.
  if p_session_id is not null then
    select * into account from public.table_sessions where id=p_session_id for update;
    if account.id is not null and account.table_id<>effective_table_id then raise exception 'La cuenta cambió de mesa. Actualiza la comanda e intenta de nuevo.';end if;
    if account.id is null or account.status<>'open' then
      -- A new comanda can outlive the previous customer's account in a local
      -- draft. Resolve it under the table lock without reopening paid accounts.
      if not is_new or coalesce(p_expected_version,0)<>0 then raise exception 'Esta cuenta ya se cerró. Vuelve a las mesas.';end if;
      select * into account from public.table_sessions where table_id=effective_table_id and status='open' order by opened_at desc limit 1 for update;
      if account.id is not null then raise exception 'La mesa tiene otra cuenta abierta. Revisa el consumo actual antes de enviar.';end if;
      insert into public.table_sessions(table_id,status,assigned_waiter_id) values(effective_table_id,'open',actor.id) returning * into account;
    end if;
  elsif not is_new then
    -- Editing a historical comanda must never move it to the next customer.
    select * into account from public.table_sessions where id=c.session_id and table_id=effective_table_id for update;
    if account.id is null or account.status<>'open' then raise exception 'Esta cuenta ya se cerró. Vuelve a las mesas.';end if;
  else
    select * into account from public.table_sessions where table_id=effective_table_id and status='open' order by opened_at desc limit 1 for update;
    if account.id is null then insert into public.table_sessions(table_id,status,assigned_waiter_id) values(effective_table_id,'open',actor.id) returning * into account;end if;
  end if;
  if is_new then
    if actor.role='waiter' and not exists(select 1 from public.app_users where id=account.assigned_waiter_id and role='waiter') then
      update public.table_sessions set assigned_waiter_id=actor.id,updated_at=now() where id=account.id;
    end if;
    if exists(select 1 from public.service_requests where id=p_comanda_id) then raise exception 'El identificador pertenece a otra solicitud.';end if;
    if coalesce(p_expected_version,0)<>0 or jsonb_array_length(p_items)=0 then raise exception 'Agrega al menos un producto.';end if;
    insert into public.waiter_comandas(id,table_id,session_id,created_by_user_id,notes) values(p_comanda_id,effective_table_id,account.id,actor.id,coalesce(p_notes,'')) returning * into c;
  else
    if (not can_manage and c.created_by_user_id is distinct from actor.id) or c.session_id<>account.id then raise exception 'Solo puedes editar tus propias comandas de esta mesa.';end if;
    if c.version is distinct from p_expected_version then raise exception 'La comanda cambió en otro equipo. Actualiza antes de editar.';end if;
  end if;
  for item in select value from jsonb_array_elements(p_items) loop
    line_id:=(item->>'id')::uuid;product_id:=(item->>'product_id')::uuid;units:=(item->>'quantity')::integer;unit_value:=(item->>'unit_price')::numeric;
    options:=coalesce(item->'options','{}'::jsonb);line_notes:=coalesce(item->>'notes','');
    if line_id is null or product_id is null or line_id=any(line_ids) or coalesce(item->>'quantity','')!~'^[1-9][0-9]?$'
      or unit_value is null or unit_value::text in ('NaN','Infinity','-Infinity') or unit_value not between 0 and 10000000 or unit_value<>round(unit_value)
      or length(trim(coalesce(item->>'name',''))) not between 1 and 160 or length(line_notes)>500 or jsonb_typeof(options) is distinct from 'object'
      or pg_column_size(options)>12000 or jsonb_typeof(coalesce(options->'labels','[]'::jsonb)) is distinct from 'array' then raise exception 'Un producto tiene datos inválidos.';end if;
    if exists(select 1 from public.session_items where id=line_id and waiter_comanda_id is distinct from p_comanda_id) then raise exception 'El producto pertenece a otro pedido.';end if;
    line_ids:=array_append(line_ids,line_id);
    select string_agg(value,' · ') into detail from jsonb_array_elements_text(coalesce(options->'labels','[]'::jsonb));
    detail:=concat_ws(' · ',nullif(detail,''),nullif(line_notes,''));if length(detail)>500 then raise exception 'Acorta las opciones y notas de este producto.';end if;
    clean_items:=clean_items||jsonb_build_array(jsonb_build_object('id',line_id,'product_id',product_id,'name',trim(item->>'name'),
      'quantity',units,'unit_price',unit_value,'notes',line_notes,'options',options||jsonb_build_object('labels',coalesce(options->'labels','[]'::jsonb))));
  end loop;
  update public.waiter_comandas set table_id=effective_table_id,items=clean_items,notes=coalesce(p_notes,''),version=case when is_new then version else version+1 end,updated_at=now()
    where id=p_comanda_id returning * into c;
  -- Administration adds directly to the account. Waiter orders still require
  -- explicit acceptance. Both paths apply the same stable line IDs atomically.
  if c.accepted_at is not null or (is_new and can_manage) then
    perform public.dp_apply_waiter_comanda(c.id,actor.id);
    select * into c from public.waiter_comandas where id=p_comanda_id;
  end if;
  select string_agg((value->>'quantity')||' × '||(value->>'name')||case when coalesce(value->>'notes','')<>'' then ' ('||(value->>'notes')||')' else '' end,'; ')
    into detail from jsonb_array_elements(clean_items);
  detail:=coalesce(detail,'Comanda retirada.');if coalesce(p_notes,'')<>'' then detail:=detail||E'\nNotas: '||p_notes;end if;
  insert into public.service_requests(id,table_id,session_id,request_type,message,request_source,requested_by_user_id,requested_by_name)
    values(p_comanda_id,effective_table_id,account.id,'other',left(detail,1000),'waiter',c.created_by_user_id,
      left(coalesce((select coalesce(nullif(full_name,''),username) from public.app_users where id=c.created_by_user_id),'Mesero'),80))
    on conflict(id) do update set table_id=excluded.table_id,session_id=excluded.session_id,message=excluded.message,updated_at=now(),
      status=case when jsonb_array_length(clean_items)=0 then 'resolved' when c.accepted_at is not null then 'acknowledged' else 'pending' end;
  if jsonb_array_length(clean_items)=0 then update public.service_requests set status='resolved' where id=p_comanda_id;end if;
  if c.accepted_at is not null and jsonb_array_length(clean_items)>0 then
    update public.service_requests set status='acknowledged',acknowledged_at=coalesce(acknowledged_at,now()),
      acknowledged_by_user_id=coalesce(acknowledged_by_user_id,actor.id) where id=p_comanda_id;
  end if;
  result:=public.dp_waiter_comanda_result(c.id);
  insert into public.waiter_comanda_operations(id,actor_id,signature,result) values(p_operation_id,actor.id,fingerprint,result);
  return result||jsonb_build_object('duplicate',false);
end;$$;

revoke all on function public.dp_waiter_comanda_result(uuid) from public,anon,authenticated;
revoke all on function public.dp_apply_waiter_comanda(uuid,uuid) from public,anon,authenticated;
revoke all on function public.dp_accept_comanda_on_ack() from public,anon,authenticated;
revoke all on function public.dp_list_waiter_comandas() from public;
revoke all on function public.dp_accept_waiter_comanda(uuid,integer) from public;
revoke all on function public.dp_save_waiter_comanda(uuid,uuid,uuid,uuid,integer,jsonb,text) from public;
grant execute on function public.dp_list_waiter_comandas() to anon;
grant execute on function public.dp_accept_waiter_comanda(uuid,integer) to anon;
grant execute on function public.dp_save_waiter_comanda(uuid,uuid,uuid,uuid,integer,jsonb,text) to anon;
notify pgrst,'reload schema';

-- install/08_ACCESO_MANTENIMIENTO.sql
-- Ejecutar después de 01 a 07. No crea credenciales ni accesos por defecto.

create table if not exists public.dp_maintenance_users (
  user_id uuid primary key references public.app_users(id) on delete cascade,
  created_at timestamptz not null default now()
);
alter table public.dp_maintenance_users enable row level security;
revoke all on public.dp_maintenance_users from public,anon,authenticated;

-- Solo el propietario de la base puede aprovisionar este acceso desde SQL.
create or replace function public.dp_provision_maintenance(p_username text,p_pin text)
returns uuid language plpgsql security definer set search_path=public,extensions as $$
declare target uuid;
begin
  if lower(trim(p_username)) !~ '^[a-z0-9._-]{3,40}$' or p_pin !~ '^[0-9]{12}$' then
    raise exception 'Indica un usuario válido y un PIN de 12 dígitos.';
  end if;
  perform pg_advisory_xact_lock(hashtext('dp_provision_maintenance'));
  select id into target from public.app_users where username=lower(trim(p_username));
  if target is not null and not exists(select 1 from public.dp_maintenance_users where user_id=target) then
    raise exception 'Ese usuario ya pertenece al equipo. Elige otro nombre.';
  end if;
  if target is null then
    insert into public.app_users(full_name,username,pin_hash,role,is_active)
    values('Soporte de mantenimiento',lower(trim(p_username)),crypt(p_pin,gen_salt('bf',10)),'boss',true) returning id into target;
    insert into public.dp_maintenance_users(user_id) values(target);
  else
    update public.app_users set pin_hash=crypt(p_pin,gen_salt('bf',10)),role='boss',is_active=true where id=target;
    delete from public.auth_sessions where user_id=target;
  end if;
  return target;
end;$$;
revoke all on function public.dp_provision_maintenance(text,text) from public,anon,authenticated;

create or replace function public.get_current_user(auth_token text)
returns jsonb language sql stable security definer set search_path=public,extensions as $$
  select public.public_user(u)||jsonb_build_object('is_maintenance',exists(select 1 from public.dp_maintenance_users m where m.user_id=u.id))
  from public.require_app_user(auth_token) u;
$$;

create or replace function public.list_users(auth_token text)
returns jsonb language plpgsql stable security definer set search_path=public,extensions as $$
declare actor public.app_users;maintenance boolean;
begin
  actor:=public.require_boss(auth_token);
  maintenance:=exists(select 1 from public.dp_maintenance_users where user_id=actor.id);
  return (select coalesce(jsonb_agg(public.public_user(u) order by u.full_name),'[]'::jsonb)
    from public.app_users u where maintenance or not exists(select 1 from public.dp_maintenance_users m where m.user_id=u.id));
end;$$;

create or replace function public.save_user(auth_token text,id uuid,full_name text,username text,pin text default '',
  role text default 'waiter',is_active boolean default true,permissions jsonb default '[]'::jsonb)
returns jsonb language plpgsql security definer set search_path=public,extensions as $$
declare actor public.app_users;saved public.app_users;current_row public.app_users;
  clean_role text:=case when $6 in ('boss','admin','waiter') then $6 else 'waiter' end;
  clean_permissions jsonb:=case when $6='admin' and jsonb_typeof(coalesce($8,'[]'::jsonb))='array' then coalesce($8,'[]'::jsonb) else '[]'::jsonb end;
begin
  actor:=public.require_boss($1);
  if exists(select 1 from public.dp_maintenance_users where user_id=$2) then
    if actor.id<>$2 then raise exception 'No puedes modificar este usuario.';end if;
    if clean_role<>'boss' or not $7 then raise exception 'Para retirar este acceso utiliza Eliminar usuario.';end if;
  end if;
  if trim($3)='' or lower(trim($4)) !~ '^[a-z0-9._-]{3,40}$' then raise exception 'Nombre o usuario inválido.';end if;
  if $5<>'' and $5 !~ '^[0-9]{4,12}$' then raise exception 'El PIN debe tener entre 4 y 12 dígitos.';end if;
  if clean_role='admin' and jsonb_array_length(clean_permissions)=0 then raise exception 'Selecciona al menos una sección para el Administrador.';end if;
  select u.* into current_row from public.app_users u where u.id=$2 for update;
  if current_row.id is null and $5='' then raise exception 'El PIN es obligatorio para un usuario nuevo.';end if;
  if current_row.role='boss' and (clean_role<>'boss' or not $7) and not exists(
    select 1 from public.app_users u where u.id<>$2 and u.role='boss' and u.is_active
      and not exists(select 1 from public.dp_maintenance_users m where m.user_id=u.id)
  ) then raise exception 'No puedes desactivar o cambiar el rol del último Jefe.';end if;
  insert into public.app_users(id,full_name,username,pin_hash,role,is_active,permissions)
  values($2,trim($3),lower(trim($4)),crypt($5,gen_salt('bf',10)),clean_role,$7,clean_permissions)
  on conflict on constraint app_users_pkey do update set full_name=excluded.full_name,username=excluded.username,
    role=excluded.role,is_active=excluded.is_active,permissions=excluded.permissions,
    pin_hash=case when $5<>'' then crypt($5,gen_salt('bf',10)) else app_users.pin_hash end returning * into saved;
  return public.public_user(saved)||case when saved.id=actor.id then jsonb_build_object('is_maintenance',exists(select 1 from public.dp_maintenance_users m where m.user_id=actor.id)) else '{}'::jsonb end;
exception when unique_violation then raise exception 'Ese nombre de usuario ya está en uso.';
end;$$;

create or replace function public.delete_user(auth_token text,user_id uuid)
returns jsonb language plpgsql security definer set search_path=public,extensions as $$
declare actor public.app_users;target public.app_users;maintenance boolean;
begin
  actor:=public.require_boss(auth_token);
  select * into target from public.app_users where id=user_id for update;
  if target.id is null then return jsonb_build_object('deleted',false,'reason','not_found');end if;
  maintenance:=exists(select 1 from public.dp_maintenance_users m where m.user_id=target.id);
  if maintenance and actor.id<>target.id then raise exception 'No puedes eliminar este usuario.';end if;
  if target.id=actor.id and not maintenance then raise exception 'No puedes eliminar tu propio usuario mientras tienes la sesión abierta.';end if;
  if target.role='boss' and target.is_active and not exists(
    select 1 from public.app_users u where u.id<>target.id and u.role='boss' and u.is_active
      and not exists(select 1 from public.dp_maintenance_users m where m.user_id=u.id)
  ) then raise exception 'Debe quedar al menos un Jefe activo del negocio.';end if;
  delete from public.app_users where id=target.id;
  return jsonb_build_object('deleted',true,'id',target.id,'full_name',target.full_name);
end;$$;
create or replace function public.login(username text, pin text)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  normalized text := lower(trim($1));
  found_user public.app_users;
  attempt public.login_attempts;
  raw_token text;
  expiry timestamptz := now() + interval '12 hours';
begin
  select a.* into attempt from public.login_attempts a where a.username = normalized;
  if attempt.blocked_until > now() then return null; end if;

  select u.* into found_user
  from public.app_users u
  where u.username = normalized and u.is_active
  limit 1;

  if found_user.id is null or $2 is null or $2 !~ '^[0-9]{4,12}$'
     or crypt($2, found_user.pin_hash) is distinct from found_user.pin_hash then
    insert into public.login_attempts(username, attempts, blocked_until)
    values (normalized, 1, null)
    on conflict on constraint login_attempts_pkey do update set
      attempts = case when login_attempts.blocked_until <= now() then 1 else login_attempts.attempts + 1 end,
      blocked_until = case when login_attempts.attempts + 1 >= 8 then now() + interval '5 minutes' else login_attempts.blocked_until end,
      updated_at = now();
    return null;
  end if;

  delete from public.login_attempts a where a.username = normalized;
  delete from public.auth_sessions s where s.expires_at <= now();
  raw_token := encode(gen_random_bytes(32), 'hex');
  insert into public.auth_sessions(user_id, token_hash, expires_at)
  values (found_user.id, encode(digest(raw_token, 'sha256'), 'hex'), expiry);
  update public.app_users u set last_login_at = now() where u.id = found_user.id returning u.* into found_user;
  return jsonb_build_object('token', raw_token, 'expires_at', expiry, 'user', public.get_current_user(raw_token));
end;
$$;
notify pgrst,'reload schema';

-- migrations/20261109120000_staff_daily_session_security.sql
-- El servidor es la autoridad del corte, independientemente del reloj del celular.
create or replace function public.staff_session_deadline(at_time timestamptz default now())
returns timestamptz language sql stable set search_path = public
as $$
  select (date_trunc('day', at_time at time zone 'America/Bogota' - interval '2 hours')
    + interval '1 day 2 hours') at time zone 'America/Bogota';
$$;

create or replace function public.app_user_for_token(token text)
returns public.app_users language sql stable security definer
set search_path = public, extensions
as $$
  select u from public.auth_sessions s
  join public.app_users u on u.id = s.user_id
  where s.token_hash = encode(digest(token, 'sha256'), 'hex')
    and s.expires_at > now()
    and s.created_at >= public.staff_session_deadline(now()) - interval '1 day'
    and s.created_at <= now()
    and u.is_active and u.role in ('boss', 'admin', 'waiter')
  limit 1;
$$;

-- Acorta también las sesiones emitidas antes de instalar esta migración.
update public.auth_sessions
set expires_at = least(expires_at, public.staff_session_deadline(created_at))
where expires_at > public.staff_session_deadline(created_at);

create or replace function public.login(username text, pin text)
returns jsonb language plpgsql security definer
set search_path = public, extensions
as $$
declare
  normalized text := lower(trim($1));
  found_user public.app_users;
  attempt public.login_attempts;
  raw_token text;
  expiry timestamptz := least(now() + interval '12 hours', public.staff_session_deadline(now()));
begin
  if normalized is null or length(normalized) not between 1 and 80 then return null; end if;
  insert into public.login_attempts(username, attempts) values (normalized, 0)
  on conflict on constraint login_attempts_pkey do nothing;
  select a.* into attempt from public.login_attempts a where a.username = normalized for update;
  if attempt.blocked_until > now() then return null; end if;
  if attempt.blocked_until <= now() or attempt.updated_at < now() - interval '5 minutes' then
    attempt.attempts := 0;
  end if;
  select u.* into found_user from public.app_users u
  where u.username = normalized and u.is_active and u.role in ('boss', 'admin', 'waiter') limit 1;
  -- IS DISTINCT FROM rechaza también PIN nulo: SQL NULL nunca debe autenticar.
  if found_user.id is null or $2 is null or $2 !~ '^[0-9]{4,12}$'
    or crypt($2, found_user.pin_hash) is distinct from found_user.pin_hash then
    update public.login_attempts set attempts = attempt.attempts + 1,
      blocked_until = case when attempt.attempts + 1 >= 8 then now() + interval '5 minutes' else null end,
      updated_at = now() where login_attempts.username = normalized;
    return null;
  end if;
  delete from public.login_attempts a where a.username = normalized;
  delete from public.auth_sessions s where s.expires_at <= now();
  raw_token := encode(gen_random_bytes(32), 'hex');
  insert into public.auth_sessions(user_id, token_hash, expires_at)
  values (found_user.id, encode(digest(raw_token, 'sha256'), 'hex'), expiry);
  update public.app_users u set last_login_at = now() where u.id = found_user.id returning u.* into found_user;
  return jsonb_build_object('token', raw_token, 'expires_at', expiry, 'user', public.get_current_user(raw_token));
end;
$$;

create or replace function public.get_current_user(auth_token text)
returns jsonb language plpgsql stable security definer set search_path = public, extensions
as $$
declare actor public.app_users; result jsonb; maintenance boolean;
begin
  actor := public.require_app_user(auth_token);
  result := public.public_user(actor) || jsonb_build_object(
    'session_expires_at', (select least(s.expires_at, public.staff_session_deadline(s.created_at))
      from public.auth_sessions s where s.token_hash = encode(digest(auth_token, 'sha256'), 'hex') limit 1));
  if to_regclass('public.dp_maintenance_users') is not null then
    select exists(select 1 from public.dp_maintenance_users where user_id = actor.id) into maintenance;
    result := result || jsonb_build_object('is_maintenance', maintenance);
  end if;
  return result;
end;
$$;

revoke all on function public.staff_session_deadline(timestamptz) from public;
grant execute on function public.staff_session_deadline(timestamptz) to anon, authenticated, service_role;
grant execute on function public.login(text, text), public.get_current_user(text) to anon, authenticated;
notify pgrst, 'reload schema';

-- migrations/20261109150000_protect_accepted_comandas.sql
-- Impide que un retiro tardío borre consumos ya aceptados en una mesa abierta.
create or replace function public.dp_protect_accepted_comanda()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if old.accepted_at is not null
    and exists(select 1 from public.table_sessions where id=old.session_id and status='open') then
    if tg_op='DELETE' then
      raise exception 'Esta comanda ya fue agregada a la mesa y no se puede retirar mientras la cuenta esté abierta.';
    end if;
    if new.accepted_at is null or jsonb_array_length(new.items)=0 then
      raise exception 'Esta comanda ya fue agregada a la mesa y no se puede retirar mientras la cuenta esté abierta.';
    end if;
  end if;
  if tg_op='DELETE' then return old;end if;
  return new;
end;
$$;
drop trigger if exists dp_protect_accepted_comanda on public.waiter_comandas;
create trigger dp_protect_accepted_comanda before update or delete on public.waiter_comandas
for each row execute function public.dp_protect_accepted_comanda();
revoke all on function public.dp_protect_accepted_comanda() from public,anon,authenticated;
notify pgrst,'reload schema';

notify pgrst, 'reload schema';
commit;
