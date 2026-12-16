-- Carga de gastos desde el atajo de iPhone.
-- Pegar completo en Supabase → SQL Editor → Run. Se puede correr más de una vez.

create table if not exists public.atajo_claves (
  user_id uuid primary key references auth.users(id) on delete cascade,
  clave_hash text not null unique,
  creada_en timestamptz not null default now()
);
create table if not exists public.gastos_rapidos (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  fecha date not null,
  monto numeric not null check (monto > 0),
  categoria text not null,
  medio text not null,
  cuotas int not null default 1 check (cuotas between 1 and 48),
  creado_en timestamptz not null default now()
);

alter table public.atajo_claves enable row level security;
alter table public.gastos_rapidos enable row level security;
revoke all on public.atajo_claves, public.gastos_rapidos from anon, authenticated;
grant select, insert, update, delete on public.atajo_claves to authenticated;
grant select, delete on public.gastos_rapidos to authenticated;

drop policy if exists "clave propia" on public.atajo_claves;
create policy "clave propia" on public.atajo_claves for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists "leer propios" on public.gastos_rapidos;
create policy "leer propios" on public.gastos_rapidos for select to authenticated
  using (user_id = auth.uid());
drop policy if exists "borrar propios" on public.gastos_rapidos;
create policy "borrar propios" on public.gastos_rapidos for delete to authenticated
  using (user_id = auth.uid());

-- Devuelve las categorías y medios de pago para los menús del atajo
create or replace function public.atajo_opciones(p_clave text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_user uuid; d jsonb; v_cats jsonb; v_medios jsonb;
begin
  select user_id into v_user from public.atajo_claves
    where clave_hash = encode(sha256(convert_to(trim(p_clave), 'UTF8')), 'hex');
  if v_user is null then
    return jsonb_build_object('categorias', jsonb_build_array('⚠️ Clave incorrecta'),
                              'medios', jsonb_build_array('⚠️ Clave incorrecta'));
  end if;
  select u.data::jsonb into d from public.user_data u where u.user_id::text = v_user::text limit 1;
  v_cats := coalesce(nullif(d->'catsGasto', '[]'::jsonb), '["Otros"]'::jsonb);
  select jsonb_agg(m.nombre order by m.orden, m.n) into v_medios from (
    select 'Efectivo' as nombre, 0 as orden, 0::bigint as n
    union all
    select c.v->>'nombre', 1, c.n
      from jsonb_array_elements(coalesce(d->'cuentas', '[]'::jsonb)) with ordinality c(v, n)
      where coalesce(c.v->>'activa', 'true') <> 'false'
        and upper(trim(coalesce(c.v->>'nombre', ''))) not in ('', 'EFECTIVO')
    union all
    select '💳 ' || (t.v->>'nombre'), 2, t.n
      from jsonb_array_elements(coalesce(d->'tarjetas', '[]'::jsonb)) with ordinality t(v, n)
      where coalesce(t.v->>'nombre', '') <> ''
  ) m;
  return jsonb_build_object('categorias', v_cats, 'medios', v_medios, 'iconos', coalesce(d->'catIconos', '{}'::jsonb));
end $$;

-- Guarda un gasto en la bandeja; la app lo incorpora al abrirse
create or replace function public.atajo_cargar_gasto(
  p_clave text, p_monto text, p_categoria text, p_medio text, p_cuotas text default '1'
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_user uuid; v_txt text; v_monto numeric; v_cuotas int;
begin
  select user_id into v_user from public.atajo_claves
    where clave_hash = encode(sha256(convert_to(trim(p_clave), 'UTF8')), 'hex');
  if v_user is null then
    return jsonb_build_object('mensaje', '⚠️ Clave incorrecta. No se guardó.');
  end if;
  v_txt := regexp_replace(coalesce(p_monto, ''), '[^0-9.,-]', '', 'g');
  if v_txt like '%,%' then v_txt := replace(replace(v_txt, '.', ''), ',', '.'); end if;
  if v_txt !~ '^[0-9]{1,12}(\.[0-9]+)?$' or v_txt::numeric <= 0 then
    return jsonb_build_object('mensaje', '⚠️ Monto inválido. No se guardó.');
  end if;
  v_monto := round(v_txt::numeric, 2);
  if coalesce(trim(p_cuotas), '') !~ '^[0-9]{1,2}$' or p_cuotas::int not between 1 and 48 then
    return jsonb_build_object('mensaje', '⚠️ Las cuotas van de 1 a 48. No se guardó.');
  end if;
  v_cuotas := case when p_medio like '💳%' then p_cuotas::int else 1 end;
  if coalesce(trim(p_categoria), '') = '' or coalesce(trim(p_medio), '') = ''
     or length(p_categoria) > 100 or length(p_medio) > 100 or v_monto <= 0 then
    return jsonb_build_object('mensaje', '⚠️ Faltan datos. No se guardó.');
  end if;
  insert into public.gastos_rapidos (user_id, fecha, monto, categoria, medio, cuotas)
  values (v_user, (now() at time zone 'America/Argentina/Buenos_Aires')::date,
          v_monto, trim(p_categoria), trim(p_medio), v_cuotas);
  return jsonb_build_object('mensaje', '✅ Guardado: $' || v_monto::text || ' en ' || trim(p_categoria));
end $$;

revoke all on function public.atajo_opciones(text) from public;
revoke all on function public.atajo_cargar_gasto(text, text, text, text, text) from public;
grant execute on function public.atajo_opciones(text) to anon, authenticated;
grant execute on function public.atajo_cargar_gasto(text, text, text, text, text) to anon, authenticated;
notify pgrst, 'reload schema';
