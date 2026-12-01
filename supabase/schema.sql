-- =====================================================================
-- schema.sql — ARCHIVO GENERADO con `npm run db:schema`. No editar a mano.
-- Fuente: supabase/migrations/*.sql (en orden). Ejecutar en un proyecto
-- Supabase vacío desde el SQL Editor; luego, opcionalmente, seed.sql.
-- =====================================================================

-- >>> 0001_core.sql
-- =====================================================================
-- 0001_core.sql
-- Núcleo: organizaciones (base multiempresa), perfiles, configuración,
-- funciones de seguridad y numeración correlativa segura.
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------
-- Utilidades genéricas
-- ---------------------------------------------------------------------
create or replace function public.set_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

-- ---------------------------------------------------------------------
-- Organizaciones (tenant). El MVP usa una sola, pero todas las tablas
-- de negocio llevan org_id para evolucionar a SaaS multiempresa.
-- ---------------------------------------------------------------------
create table public.organizations (
  id          uuid primary key default gen_random_uuid(),
  name        text not null check (length(trim(name)) > 0),
  created_at  timestamptz not null default now()
);

-- ---------------------------------------------------------------------
-- Perfiles de usuario (1:1 con auth.users)
-- ---------------------------------------------------------------------
create table public.profiles (
  id          uuid primary key references auth.users (id) on delete cascade,
  org_id      uuid not null references public.organizations (id),
  full_name   text not null,
  email       text not null,
  phone       text,
  role        text not null default 'VENDEDOR'
              check (role in ('ADMIN', 'GERENTE', 'VENDEDOR', 'ORFEBRE', 'SUPERVISOR')),
  active      boolean not null default false,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index profiles_org_idx on public.profiles (org_id);

create trigger profiles_updated_at before update on public.profiles
  for each row execute function public.set_updated_at();

-- ---------------------------------------------------------------------
-- Configuración por organización (datos de empresa, IGV, vigencias)
-- ---------------------------------------------------------------------
create table public.settings (
  org_id               uuid primary key references public.organizations (id) on delete cascade,
  company_name         text not null default 'Mi Orfebrería',
  tax_id               text,
  address              text,
  phone                text,
  email                text,
  currency             text not null default 'PEN',
  tax_rate             numeric(5, 2) not null default 18 check (tax_rate >= 0 and tax_rate <= 100),
  quote_validity_days  integer not null default 15 check (quote_validity_days > 0),
  default_terms        text default 'Adelanto mínimo del 50% para iniciar el trabajo. Saldo contra entrega.',
  updated_at           timestamptz not null default now()
);

create trigger settings_updated_at before update on public.settings
  for each row execute function public.set_updated_at();

-- ---------------------------------------------------------------------
-- Funciones de seguridad (SECURITY DEFINER para evitar recursión RLS)
-- ---------------------------------------------------------------------
create or replace function public.current_org_id()
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select org_id from public.profiles where id = auth.uid() and active;
$$;

create or replace function public.current_app_role()
returns text
language sql
stable
security definer
set search_path = public
as $$
  select role from public.profiles where id = auth.uid() and active;
$$;

create or replace function public.has_role(variadic roles text[])
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(
    (select role = any (roles) from public.profiles where id = auth.uid() and active),
    false
  );
$$;

create or replace function public.current_user_name()
returns text
language sql
stable
security definer
set search_path = public
as $$
  select coalesce((select full_name from public.profiles where id = auth.uid()), 'Sistema');
$$;

-- ---------------------------------------------------------------------
-- Numeración correlativa: COT-2026-000001, PED-2026-000001, ENT-2026-000001
-- INSERT ... ON CONFLICT DO UPDATE bloquea la fila del contador, por lo
-- que dos transacciones concurrentes nunca obtienen el mismo número.
-- ---------------------------------------------------------------------
create table public.document_sequences (
  org_id      uuid not null references public.organizations (id) on delete cascade,
  doc_type    text not null check (doc_type in ('COT', 'PED', 'ENT')),
  year        integer not null,
  last_value  integer not null default 0,
  primary key (org_id, doc_type, year)
);

create or replace function public.next_document_number(p_org_id uuid, p_doc_type text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_year  integer := extract(year from now())::integer;
  v_value integer;
begin
  insert into public.document_sequences as s (org_id, doc_type, year, last_value)
  values (p_org_id, p_doc_type, v_year, 1)
  on conflict (org_id, doc_type, year)
  do update set last_value = s.last_value + 1
  returning last_value into v_value;

  return p_doc_type || '-' || v_year || '-' || lpad(v_value::text, 6, '0');
end;
$$;
revoke execute on function public.next_document_number(uuid, text) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- Alta automática de perfil al registrarse un usuario.
--   * Si no existe ningún ADMIN activo: el usuario queda como ADMIN activo
--     (crea la organización si no existe).
--   * En otro caso queda inactivo (rol VENDEDOR) hasta que un ADMIN lo
--     active y le asigne rol. El rol NUNCA se toma de metadata del cliente.
-- ---------------------------------------------------------------------
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org_id   uuid;
  v_is_first boolean;
begin
  select id into v_org_id from public.organizations order by created_at limit 1;
  if v_org_id is null then
    insert into public.organizations (name) values ('Mi Orfebrería') returning id into v_org_id;
    insert into public.settings (org_id) values (v_org_id);
  end if;

  v_is_first := not exists (
    select 1 from public.profiles where org_id = v_org_id and role = 'ADMIN' and active
  );

  insert into public.profiles (id, org_id, full_name, email, role, active)
  values (
    new.id,
    v_org_id,
    coalesce(nullif(trim(new.raw_user_meta_data ->> 'full_name'), ''), split_part(new.email, '@', 1)),
    new.email,
    case when v_is_first then 'ADMIN' else 'VENDEDOR' end,
    v_is_first
  );
  return new;
end;
$$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Un usuario no-ADMIN solo puede modificar su nombre/teléfono.
create or replace function public.protect_profile_fields()
returns trigger
language plpgsql
as $$
begin
  if auth.uid() is not null and not public.has_role('ADMIN') then
    if new.role <> old.role or new.active <> old.active or new.org_id <> old.org_id or new.email <> old.email then
      raise exception 'No tiene permisos para modificar rol, estado u organización del usuario.';
    end if;
  end if;
  if auth.uid() = old.id and old.role = 'ADMIN' and (new.role <> 'ADMIN' or not new.active) then
    raise exception 'No puede quitarse a sí mismo el rol de administrador.';
  end if;
  return new;
end;
$$;

create trigger profiles_protect before update on public.profiles
  for each row execute function public.protect_profile_fields();

-- ADMIN, o ejecución de servidor sin usuario (SQL Editor, seed, service_role).
-- El rol anon no tiene políticas RLS, así que no puede aprovechar este caso.
create or replace function public.is_admin_or_system()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select auth.uid() is null or public.has_role('ADMIN');
$$;

-- >>> 0002_catalogs_customers.sql
-- =====================================================================
-- 0002_catalogs_customers.sql
-- Catálogos (tipos de servicio, plantilla de etapas) y clientes.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Tipos de servicio
-- ---------------------------------------------------------------------
create table public.service_types (
  id          uuid primary key default gen_random_uuid(),
  org_id      uuid not null default public.current_org_id() references public.organizations (id),
  code        text not null,
  name        text not null,
  position    integer not null default 0,
  active      boolean not null default true,
  created_at  timestamptz not null default now(),
  unique (org_id, code)
);

-- ---------------------------------------------------------------------
-- Plantilla de etapas de producción (se copian a cada pedido)
-- ---------------------------------------------------------------------
create table public.production_stages (
  id                 uuid primary key default gen_random_uuid(),
  org_id             uuid not null default public.current_org_id() references public.organizations (id),
  name               text not null,
  position           integer not null,
  is_quality_check   boolean not null default false,
  active             boolean not null default true,
  created_at         timestamptz not null default now()
);
create index production_stages_org_idx on public.production_stages (org_id, position);

-- Catálogos iniciales para cada organización nueva
create or replace function public.seed_org_catalogs()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.service_types (org_id, code, name, position) values
    (new.id, 'VENTA',        'Venta de joya',             1),
    (new.id, 'FABRICACION',  'Fabricación personalizada', 2),
    (new.id, 'REPARACION',   'Reparación',                3),
    (new.id, 'MODIFICACION', 'Modificación',              4),
    (new.id, 'OTRO',         'Otro',                      5);

  insert into public.production_stages (org_id, name, position, is_quality_check) values
    (new.id, 'Diseño',              1, false),
    (new.id, 'Fundición',           2, false),
    (new.id, 'Tallado',             3, false),
    (new.id, 'Engaste',             4, false),
    (new.id, 'Pulido',              5, false),
    (new.id, 'Acabado',             6, false),
    (new.id, 'Control de calidad',  7, true);
  return new;
end;
$$;

create trigger organizations_seed_catalogs
  after insert on public.organizations
  for each row execute function public.seed_org_catalogs();

-- ---------------------------------------------------------------------
-- Clientes
-- ---------------------------------------------------------------------
create table public.customers (
  id               uuid primary key default gen_random_uuid(),
  org_id           uuid not null default public.current_org_id() references public.organizations (id),
  person_type      text not null default 'NATURAL' check (person_type in ('NATURAL', 'EMPRESA')),
  first_name       text,
  last_name        text,
  business_name    text,
  document_type    text not null default 'DNI' check (document_type in ('DNI', 'RUC', 'CE', 'PASAPORTE', 'OTRO')),
  document_number  text,
  phone            text,
  whatsapp         text,
  email            text,
  address          text,
  city             text,
  notes            text,
  active           boolean not null default true,
  full_name        text generated always as (
                     case when person_type = 'EMPRESA' then coalesce(business_name, '')
                          else trim(coalesce(first_name, '') || ' ' || coalesce(last_name, ''))
                     end
                   ) stored,
  created_by       uuid default auth.uid() references public.profiles (id),
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now(),
  constraint customers_name_required check (
    (person_type = 'NATURAL' and length(trim(coalesce(first_name, ''))) > 0)
    or (person_type = 'EMPRESA' and length(trim(coalesce(business_name, ''))) > 0)
  ),
  constraint customers_email_format check (email is null or email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$')
);
create unique index customers_document_uidx on public.customers (org_id, document_type, document_number)
  where document_number is not null and document_number <> '';
create index customers_org_name_idx on public.customers (org_id, full_name);

create trigger customers_updated_at before update on public.customers
  for each row execute function public.set_updated_at();

-- Contactos adicionales del cliente (útil para empresas)
create table public.customer_contacts (
  id           uuid primary key default gen_random_uuid(),
  org_id       uuid not null default public.current_org_id() references public.organizations (id),
  customer_id  uuid not null references public.customers (id) on delete cascade,
  name         text not null,
  position     text,
  phone        text,
  email        text,
  notes        text,
  created_at   timestamptz not null default now()
);
create index customer_contacts_customer_idx on public.customer_contacts (customer_id);

-- >>> 0003_materials.sql
-- =====================================================================
-- 0003_materials.sql
-- Catálogo de materiales. Los movimientos (que dependen de pedidos)
-- se crean en 0006.
-- =====================================================================

create table public.materials (
  id               uuid primary key default gen_random_uuid(),
  org_id           uuid not null default public.current_org_id() references public.organizations (id),
  name             text not null check (length(trim(name)) > 0),
  type             text not null check (type in ('ORO', 'PLATA', 'PLATINO', 'PIEDRA_PRECIOSA', 'PIEDRA_SEMIPRECIOSA', 'OTRO')),
  purity           text,                              -- ley: 18K, 14K, 925, 950...
  unit             text not null default 'g' check (unit in ('g', 'ct', 'und')),
  stock            numeric(14, 3) not null default 0 check (stock >= 0),
  min_stock        numeric(14, 3) not null default 0 check (min_stock >= 0),
  reference_cost   numeric(12, 2) not null default 0 check (reference_cost >= 0),
  active           boolean not null default true,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now(),
  unique (org_id, name)
);
create index materials_org_idx on public.materials (org_id, type);

create trigger materials_updated_at before update on public.materials
  for each row execute function public.set_updated_at();

-- El stock solo cambia mediante movimientos (ver 0006). Este trigger
-- impide editarlo directamente desde el cliente.
create or replace function public.protect_material_stock()
returns trigger
language plpgsql
as $$
begin
  if new.stock <> old.stock and current_setting('app.stock_update', true) is distinct from 'on' then
    raise exception 'El stock solo puede modificarse mediante movimientos de material.';
  end if;
  return new;
end;
$$;

create trigger materials_protect_stock before update on public.materials
  for each row execute function public.protect_material_stock();

-- >>> 0004_quotations.sql
-- =====================================================================
-- 0004_quotations.sql
-- Cotizaciones y su detalle. Los totales se calculan en la base de datos.
-- =====================================================================

create table public.quotations (
  id                uuid primary key default gen_random_uuid(),
  org_id            uuid not null default public.current_org_id() references public.organizations (id),
  number            text,
  customer_id       uuid not null references public.customers (id),
  service_type_id   uuid not null references public.service_types (id),
  status            text not null default 'BORRADOR'
                    check (status in ('BORRADOR', 'ENVIADA', 'APROBADA', 'RECHAZADA', 'VENCIDA', 'CANCELADA')),
  issue_date        date not null default current_date,
  expiry_date       date not null default (current_date + 15),
  title             text not null check (length(trim(title)) > 0),   -- producto principal
  main_material     text,
  estimated_weight  numeric(10, 2) check (estimated_weight is null or estimated_weight > 0),
  stone             text,
  size              text,                                            -- talla / medida
  notes             text,
  terms             text,
  subtotal          numeric(12, 2) not null default 0,
  discount_total    numeric(12, 2) not null default 0,
  tax_rate          numeric(5, 2) not null default 18 check (tax_rate >= 0 and tax_rate <= 100),
  tax_amount        numeric(12, 2) not null default 0,
  total             numeric(12, 2) not null default 0,
  approved_at       timestamptz,
  approved_by       uuid references public.profiles (id),
  order_id          uuid,                                            -- FK añadida en 0005
  created_by        uuid default auth.uid() references public.profiles (id),
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now(),
  unique (org_id, number),
  constraint quotations_dates check (expiry_date >= issue_date)
);
create index quotations_org_status_idx on public.quotations (org_id, status);
create index quotations_customer_idx on public.quotations (customer_id);

create table public.quotation_items (
  id             uuid primary key default gen_random_uuid(),
  org_id         uuid not null default public.current_org_id() references public.organizations (id),
  quotation_id   uuid not null references public.quotations (id) on delete cascade,
  position       integer not null default 0,
  description    text not null check (length(trim(description)) > 0),
  detail         text,
  material_id    uuid references public.materials (id),
  material_name  text,
  quantity       numeric(12, 3) not null check (quantity > 0),
  unit           text not null default 'und',
  unit_price     numeric(12, 2) not null check (unit_price >= 0),
  discount       numeric(12, 2) not null default 0 check (discount >= 0),
  subtotal       numeric(12, 2) generated always as (round(quantity * unit_price - discount, 2)) stored,
  constraint quotation_items_discount check (discount <= round(quantity * unit_price, 2))
);
create index quotation_items_quotation_idx on public.quotation_items (quotation_id, position);

-- ---------------------------------------------------------------------
-- Numeración, impuestos y reglas de estado
-- ---------------------------------------------------------------------
create or replace function public.quotations_before_write()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_allowed text[];
begin
  if tg_op = 'INSERT' then
    new.number := public.next_document_number(new.org_id, 'COT');
  else
    new.number := old.number;            -- el número es inmutable
    if new.status <> old.status then
      v_allowed := case old.status
        when 'BORRADOR'  then array['ENVIADA', 'APROBADA', 'RECHAZADA', 'CANCELADA']
        when 'ENVIADA'   then array['BORRADOR', 'APROBADA', 'RECHAZADA', 'VENCIDA', 'CANCELADA']
        when 'VENCIDA'   then array['BORRADOR', 'ENVIADA', 'CANCELADA']
        when 'RECHAZADA' then array['BORRADOR']
        when 'APROBADA'  then case when old.order_id is null then array['CANCELADA'] else array[]::text[] end
        else array[]::text[]
      end;
      if not (new.status = any (v_allowed)) then
        raise exception 'No se puede cambiar la cotización de % a %.', old.status, new.status;
      end if;
      if new.status = 'APROBADA' then
        new.approved_at := now();
        new.approved_by := auth.uid();
      end if;
    elsif old.status not in ('BORRADOR', 'ENVIADA')
          and (new.order_id is not distinct from old.order_id)
          and (new.customer_id, new.title, new.tax_rate, new.expiry_date, new.notes, new.terms)
              is distinct from (old.customer_id, old.title, old.tax_rate, old.expiry_date, old.notes, old.terms) then
      raise exception 'Solo se pueden editar cotizaciones en estado Borrador o Enviada.';
    end if;
    if old.order_id is not null and new.order_id is distinct from old.order_id then
      raise exception 'La cotización ya fue convertida en pedido.';
    end if;
  end if;

  new.tax_amount := round((new.subtotal - new.discount_total) * new.tax_rate / 100, 2);
  new.total := new.subtotal - new.discount_total + new.tax_amount;
  return new;
end;
$$;

create trigger quotations_before_write before insert or update on public.quotations
  for each row execute function public.quotations_before_write();

create trigger quotations_updated_at before update on public.quotations
  for each row execute function public.set_updated_at();

create or replace function public.recalc_quotation_totals(p_quotation_id uuid)
returns void
language sql
security definer
set search_path = public
as $$
  update public.quotations q
     set subtotal       = coalesce(t.gross, 0),
         discount_total = coalesce(t.disc, 0)
    from (select round(sum(quantity * unit_price), 2) as gross, sum(discount) as disc
            from public.quotation_items where quotation_id = p_quotation_id) t
   where q.id = p_quotation_id
     and (q.subtotal, q.discount_total) is distinct from (coalesce(t.gross, 0), coalesce(t.disc, 0));
$$;
revoke execute on function public.recalc_quotation_totals(uuid) from public, anon, authenticated;

create or replace function public.quotation_items_after_write()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.recalc_quotation_totals(coalesce(new.quotation_id, old.quotation_id));
  return null;
end;
$$;

create trigger quotation_items_after_write after insert or update or delete on public.quotation_items
  for each row execute function public.quotation_items_after_write();

-- Los ítems solo se editan mientras la cotización es editable.
create or replace function public.quotation_items_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_status text;
begin
  select status into v_status from public.quotations
   where id = coalesce(new.quotation_id, old.quotation_id);
  if v_status is not null and v_status not in ('BORRADOR', 'ENVIADA') then
    raise exception 'Solo se pueden editar los ítems de cotizaciones en estado Borrador o Enviada.';
  end if;
  return coalesce(new, old);
end;
$$;

create trigger quotation_items_guard before insert or update or delete on public.quotation_items
  for each row execute function public.quotation_items_guard();

-- >>> 0005_orders_production.sql
-- =====================================================================
-- 0005_orders_production.sql
-- Pedidos / órdenes de trabajo, ítems, etapas de producción e historial.
-- =====================================================================

create table public.orders (
  id                   uuid primary key default gen_random_uuid(),
  org_id               uuid not null default public.current_org_id() references public.organizations (id),
  number               text,
  customer_id          uuid not null references public.customers (id),
  quotation_id         uuid references public.quotations (id),
  service_type_id      uuid not null references public.service_types (id),
  status               text not null default 'SOLICITUD'
                       check (status in ('SOLICITUD', 'COTIZADO', 'APROBADO', 'DISENO', 'PRODUCCION',
                                         'CONTROL_CALIDAD', 'LISTO_ENTREGA', 'ENTREGADO', 'CERRADO',
                                         'PAUSADO', 'CANCELADO')),
  priority             text not null default 'MEDIA' check (priority in ('BAJA', 'MEDIA', 'ALTA', 'URGENTE')),
  title                text not null check (length(trim(title)) > 0),
  description          text,
  main_material        text,
  estimated_weight     numeric(10, 2) check (estimated_weight is null or estimated_weight > 0),
  stone                text,
  size                 text,
  notes                text,
  assigned_to          uuid references public.profiles (id),
  start_date           date not null default current_date,
  due_date             date,
  delivered_at         timestamptz,
  closed_at            timestamptz,
  subtotal             numeric(12, 2) not null default 0,
  discount_total       numeric(12, 2) not null default 0,
  tax_rate             numeric(5, 2) not null default 18 check (tax_rate >= 0 and tax_rate <= 100),
  tax_amount           numeric(12, 2) not null default 0,
  total                numeric(12, 2) not null default 0,
  amount_paid          numeric(12, 2) not null default 0,
  balance              numeric(12, 2) generated always as (total - amount_paid) stored,
  payment_status       text generated always as (
                         case when amount_paid <= 0 then 'PENDIENTE'
                              when amount_paid >= total then 'PAGADO'
                              else 'PARCIAL' end
                       ) stored,
  progress             integer not null default 0 check (progress between 0 and 100),
  current_stage_name   text,
  qc_approved          boolean not null default false,
  qc_approved_at       timestamptz,
  qc_approved_by       uuid references public.profiles (id),
  created_by           uuid default auth.uid() references public.profiles (id),
  created_at           timestamptz not null default now(),
  updated_at           timestamptz not null default now(),
  unique (org_id, number),
  constraint orders_dates check (due_date is null or due_date >= start_date)
);
create index orders_org_status_idx on public.orders (org_id, status);
create index orders_customer_idx on public.orders (customer_id);
create index orders_assigned_idx on public.orders (assigned_to);
create index orders_due_idx on public.orders (org_id, due_date);
create unique index orders_quotation_uidx on public.orders (quotation_id) where quotation_id is not null;

alter table public.quotations
  add constraint quotations_order_fk foreign key (order_id) references public.orders (id);

create table public.order_items (
  id             uuid primary key default gen_random_uuid(),
  org_id         uuid not null default public.current_org_id() references public.organizations (id),
  order_id       uuid not null references public.orders (id) on delete cascade,
  position       integer not null default 0,
  description    text not null check (length(trim(description)) > 0),
  detail         text,
  material_id    uuid references public.materials (id),
  material_name  text,
  quantity       numeric(12, 3) not null check (quantity > 0),
  unit           text not null default 'und',
  unit_price     numeric(12, 2) not null check (unit_price >= 0),
  discount       numeric(12, 2) not null default 0 check (discount >= 0),
  subtotal       numeric(12, 2) generated always as (round(quantity * unit_price - discount, 2)) stored,
  constraint order_items_discount check (discount <= round(quantity * unit_price, 2))
);
create index order_items_order_idx on public.order_items (order_id, position);

create table public.order_production_stages (
  id                 uuid primary key default gen_random_uuid(),
  org_id             uuid not null default public.current_org_id() references public.organizations (id),
  order_id           uuid not null references public.orders (id) on delete cascade,
  stage_id           uuid references public.production_stages (id),
  name               text not null,
  position           integer not null,
  is_quality_check   boolean not null default false,
  assigned_to        uuid references public.profiles (id),
  status             text not null default 'PENDIENTE'
                     check (status in ('PENDIENTE', 'EN_PROCESO', 'COMPLETADO', 'BLOQUEADO')),
  is_current         boolean not null default false,
  started_at         timestamptz,
  completed_at       timestamptz,
  notes              text,
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now()
);
create index ops_order_idx on public.order_production_stages (order_id, position);
create index ops_assigned_idx on public.order_production_stages (assigned_to);
-- Regla: solo una etapa actual por pedido
create unique index ops_one_current_uidx on public.order_production_stages (order_id) where is_current;

create table public.order_history (
  id           uuid primary key default gen_random_uuid(),
  org_id       uuid not null references public.organizations (id),
  order_id     uuid not null references public.orders (id) on delete cascade,
  event_type   text not null check (event_type in ('CREACION', 'MODIFICACION', 'ESTADO', 'RESPONSABLE', 'PRODUCCION',
                                                    'PAGO', 'MATERIAL', 'ARCHIVO', 'ENTREGA', 'CIERRE')),
  description  text not null,
  old_value    text,
  new_value    text,
  actor_id     uuid,
  actor_name   text not null,
  created_at   timestamptz not null default now()
);
create index order_history_order_idx on public.order_history (order_id, created_at desc);

-- ---------------------------------------------------------------------
-- Etiquetas en español (para mensajes de auditoría)
-- ---------------------------------------------------------------------
create or replace function public.order_status_label(p_status text)
returns text
language sql
immutable
as $$
  select case p_status
    when 'SOLICITUD' then 'Solicitud'
    when 'COTIZADO' then 'Cotizado'
    when 'APROBADO' then 'Aprobado'
    when 'DISENO' then 'Diseño'
    when 'PRODUCCION' then 'Producción'
    when 'CONTROL_CALIDAD' then 'Control de calidad'
    when 'LISTO_ENTREGA' then 'Listo para entregar'
    when 'ENTREGADO' then 'Entregado'
    when 'CERRADO' then 'Cerrado'
    when 'PAUSADO' then 'Pausado'
    when 'CANCELADO' then 'Cancelado'
    else p_status end;
$$;

create or replace function public.stage_status_label(p_status text)
returns text
language sql
immutable
as $$
  select case p_status
    when 'PENDIENTE' then 'Pendiente'
    when 'EN_PROCESO' then 'En proceso'
    when 'COMPLETADO' then 'Completado'
    when 'BLOQUEADO' then 'Bloqueado'
    else p_status end;
$$;

create or replace function public.format_money(p_amount numeric)
returns text
language sql
immutable
as $$
  select 'S/ ' || to_char(p_amount, 'FM999G999G990D00');
$$;

-- ---------------------------------------------------------------------
-- Auditoría: solo los triggers (SECURITY DEFINER) escriben el historial
-- ---------------------------------------------------------------------
create or replace function public.log_order_event(
  p_order_id uuid, p_event_type text, p_description text,
  p_old_value text default null, p_new_value text default null)
returns void
language sql
security definer
set search_path = public
as $$
  insert into public.order_history (org_id, order_id, event_type, description, old_value, new_value, actor_id, actor_name)
  select o.org_id, o.id, p_event_type, p_description, p_old_value, p_new_value, auth.uid(), public.current_user_name()
    from public.orders o where o.id = p_order_id;
$$;
revoke execute on function public.log_order_event(uuid, text, text, text, text) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- Reglas del pedido (antes de escribir)
-- ---------------------------------------------------------------------
create or replace function public.orders_before_write()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_pending_stages integer;
begin
  if tg_op = 'INSERT' then
    new.number := public.next_document_number(new.org_id, 'PED');
  else
    new.number := old.number;

    -- Regla 12: pedido cerrado/cancelado no se modifica sin permisos especiales
    if old.status in ('CERRADO', 'CANCELADO') and not public.is_admin_or_system() then
      raise exception 'El pedido % está %; solo un administrador puede modificarlo.',
        old.number, lower(public.order_status_label(old.status));
    end if;

    if new.status <> old.status then
      select count(*) into v_pending_stages
        from public.order_production_stages
       where order_id = new.id and status <> 'COMPLETADO';

      if new.status = 'LISTO_ENTREGA' then
        if v_pending_stages > 0 then
          raise exception 'No se puede pasar a "Listo para entregar": hay % etapa(s) de producción sin completar.', v_pending_stages;
        end if;
        new.qc_approved := true;
        new.qc_approved_at := coalesce(new.qc_approved_at, now());
        new.qc_approved_by := coalesce(new.qc_approved_by, auth.uid());
      end if;

      if new.status = 'ENTREGADO' then
        if not exists (select 1 from public.deliveries where order_id = new.id and status = 'ENTREGADA') then
          raise exception 'Para marcar el pedido como entregado registre primero la entrega.';
        end if;
        new.delivered_at := coalesce(new.delivered_at, now());
      end if;

      if new.status = 'CERRADO' then
        if v_pending_stages > 0 then
          raise exception 'No se puede cerrar: la producción no está completada.';
        end if;
        if not new.qc_approved then
          raise exception 'No se puede cerrar: el control de calidad no está aprobado.';
        end if;
        if not exists (select 1 from public.deliveries where order_id = new.id and status = 'ENTREGADA') then
          raise exception 'No se puede cerrar: no hay una entrega registrada.';
        end if;
        new.closed_at := now();
      elsif old.status = 'CERRADO' then
        new.closed_at := null;
      end if;
    end if;
  end if;

  new.tax_amount := round((new.subtotal - new.discount_total) * new.tax_rate / 100, 2);
  new.total := new.subtotal - new.discount_total + new.tax_amount;
  return new;
end;
$$;

create trigger orders_before_write before insert or update on public.orders
  for each row execute function public.orders_before_write();

create trigger orders_updated_at before update on public.orders
  for each row execute function public.set_updated_at();

-- ---------------------------------------------------------------------
-- Auditoría del pedido (después de escribir)
-- ---------------------------------------------------------------------
create or replace function public.orders_after_write()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_actor   text := public.current_user_name();
  v_changes text[] := array[]::text[];
  v_old_name text;
  v_new_name text;
begin
  if tg_op = 'INSERT' then
    perform public.log_order_event(new.id, 'CREACION',
      v_actor || ' creó el pedido ' || new.number ||
      coalesce(' a partir de la cotización ' || (select number from public.quotations where id = new.quotation_id), '') || '.');
    return null;
  end if;

  if new.status <> old.status then
    perform public.log_order_event(new.id,
      case when new.status = 'CERRADO' then 'CIERRE' else 'ESTADO' end,
      v_actor || ' cambió el pedido ' || new.number || ' de ' || public.order_status_label(old.status) ||
      ' a ' || public.order_status_label(new.status) || '.',
      old.status, new.status);
  end if;

  if new.assigned_to is distinct from old.assigned_to then
    select full_name into v_old_name from public.profiles where id = old.assigned_to;
    select full_name into v_new_name from public.profiles where id = new.assigned_to;
    perform public.log_order_event(new.id, 'RESPONSABLE',
      v_actor || ' asignó como responsable a ' || coalesce(v_new_name, '(sin responsable)') ||
      coalesce(' (antes: ' || v_old_name || ')', '') || '.',
      v_old_name, v_new_name);
  end if;

  if new.title is distinct from old.title then v_changes := array_append(v_changes, 'producto'::text); end if;
  if new.description is distinct from old.description then v_changes := array_append(v_changes, 'descripción'::text); end if;
  if new.customer_id is distinct from old.customer_id then v_changes := array_append(v_changes, 'cliente'::text); end if;
  if new.service_type_id is distinct from old.service_type_id then v_changes := array_append(v_changes, 'tipo de servicio'::text); end if;
  if new.priority is distinct from old.priority then v_changes := array_append(v_changes, 'prioridad'::text); end if;
  if new.start_date is distinct from old.start_date then v_changes := array_append(v_changes, 'fecha de inicio'::text); end if;
  if new.due_date is distinct from old.due_date then v_changes := array_append(v_changes, 'fecha de entrega'::text); end if;
  if (new.main_material, new.estimated_weight, new.stone, new.size)
     is distinct from (old.main_material, old.estimated_weight, old.stone, old.size) then
    v_changes := array_append(v_changes, 'especificaciones'::text);
  end if;
  if new.notes is distinct from old.notes then v_changes := array_append(v_changes, 'observaciones'::text); end if;
  if new.total is distinct from old.total and old.total <> 0 then
    v_changes := array_append(v_changes, ('total (' || public.format_money(old.total) || ' → ' || public.format_money(new.total) || ')')::text);
  end if;

  if array_length(v_changes, 1) > 0 then
    perform public.log_order_event(new.id, 'MODIFICACION',
      v_actor || ' modificó ' || array_to_string(v_changes, ', ') || ' del pedido ' || new.number || '.');
  end if;
  return null;
end;
$$;

create trigger orders_after_write after insert or update on public.orders
  for each row execute function public.orders_after_write();

-- ---------------------------------------------------------------------
-- Totales del pedido a partir de sus ítems
-- ---------------------------------------------------------------------
create or replace function public.recalc_order_totals(p_order_id uuid)
returns void
language sql
security definer
set search_path = public
as $$
  update public.orders o
     set subtotal       = coalesce(t.gross, 0),
         discount_total = coalesce(t.disc, 0)
    from (select round(sum(quantity * unit_price), 2) as gross, sum(discount) as disc
            from public.order_items where order_id = p_order_id) t
   where o.id = p_order_id
     and (o.subtotal, o.discount_total) is distinct from (coalesce(t.gross, 0), coalesce(t.disc, 0));
$$;
revoke execute on function public.recalc_order_totals(uuid) from public, anon, authenticated;

create or replace function public.order_items_after_write()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.recalc_order_totals(coalesce(new.order_id, old.order_id));
  return null;
end;
$$;

create trigger order_items_after_write after insert or update or delete on public.order_items
  for each row execute function public.order_items_after_write();

-- Bloquea cambios en tablas hijas si el pedido está cerrado/cancelado
create or replace function public.assert_order_editable(p_order_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_status text;
  v_number text;
begin
  select status, number into v_status, v_number from public.orders where id = p_order_id;
  if v_status in ('CERRADO', 'CANCELADO') and not public.is_admin_or_system() then
    raise exception 'El pedido % está %; solo un administrador puede modificarlo.',
      v_number, lower(public.order_status_label(v_status));
  end if;
end;
$$;

create or replace function public.order_child_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.assert_order_editable(coalesce(new.order_id, old.order_id));
  return coalesce(new, old);
end;
$$;

create trigger order_items_guard before insert or update or delete on public.order_items
  for each row execute function public.order_child_guard();

-- ---------------------------------------------------------------------
-- Producción: fechas por estado, etapa actual, avance y estado del pedido
-- ---------------------------------------------------------------------
create or replace function public.ops_before_write()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.assert_order_editable(new.order_id);
  if tg_op = 'INSERT' or new.status is distinct from old.status then
    if new.status = 'EN_PROCESO' then
      new.started_at := coalesce(new.started_at, now());
      new.completed_at := null;
    elsif new.status = 'COMPLETADO' then
      new.started_at := coalesce(new.started_at, now());
      new.completed_at := coalesce(new.completed_at, now());
    elsif new.status = 'PENDIENTE' then
      new.started_at := null;
      new.completed_at := null;
    else
      new.completed_at := null;
    end if;
  end if;
  return new;
end;
$$;

create trigger ops_before_write before insert or update on public.order_production_stages
  for each row execute function public.ops_before_write();

create trigger ops_updated_at before update on public.order_production_stages
  for each row execute function public.set_updated_at();

create or replace function public.sync_order_production(p_order_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_total        integer;
  v_done         integer;
  v_started      integer;
  v_work_pending integer;
  v_current      public.order_production_stages%rowtype;
  v_order        public.orders%rowtype;
  v_new_status   text;
begin
  select * into v_order from public.orders where id = p_order_id;
  if not found then return; end if;

  select count(*),
         count(*) filter (where status = 'COMPLETADO'),
         count(*) filter (where status in ('EN_PROCESO', 'COMPLETADO')),
         count(*) filter (where status <> 'COMPLETADO' and not is_quality_check)
    into v_total, v_done, v_started, v_work_pending
    from public.order_production_stages where order_id = p_order_id;

  select * into v_current from public.order_production_stages
   where order_id = p_order_id and status <> 'COMPLETADO'
   order by position, created_at limit 1;

  -- Regla 9: solo una etapa actual
  update public.order_production_stages
     set is_current = false
   where order_id = p_order_id and is_current and id is distinct from v_current.id;
  if v_current.id is not null then
    update public.order_production_stages set is_current = true
     where id = v_current.id and not is_current;
  end if;

  -- Estado del pedido derivado de la producción
  v_new_status := v_order.status;
  if v_order.status in ('APROBADO', 'DISENO', 'PRODUCCION', 'CONTROL_CALIDAD', 'LISTO_ENTREGA') and v_total > 0 then
    if v_done = v_total then
      v_new_status := 'LISTO_ENTREGA';                     -- todo completado (incluye control de calidad)
    elsif v_work_pending = 0 then
      v_new_status := 'CONTROL_CALIDAD';                   -- regla 10
    elsif v_started > 0 then
      v_new_status := case when v_current.position = (select min(position) from public.order_production_stages where order_id = p_order_id)
                                and v_current.name ilike 'dise%'
                           then 'DISENO' else 'PRODUCCION' end;
    end if;
  end if;

  update public.orders
     set progress = case when v_total = 0 then 0 else round(v_done * 100.0 / v_total)::integer end,
         current_stage_name = v_current.name,
         status = v_new_status,
         qc_approved = case when v_new_status = 'LISTO_ENTREGA' then true
                            when v_total > 0 and v_done < v_total then false
                            else qc_approved end,
         qc_approved_at = case when v_total > 0 and v_done < v_total then null else qc_approved_at end,
         qc_approved_by = case when v_total > 0 and v_done < v_total then null else qc_approved_by end
   where id = p_order_id
     and (progress, current_stage_name, status, qc_approved) is distinct from
         (case when v_total = 0 then 0 else round(v_done * 100.0 / v_total)::integer end,
          v_current.name, v_new_status,
          case when v_new_status = 'LISTO_ENTREGA' then true
               when v_total > 0 and v_done < v_total then false
               else v_order.qc_approved end);
end;
$$;
revoke execute on function public.sync_order_production(uuid) from public, anon, authenticated;

create or replace function public.ops_after_write()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_number text;
  v_assignee text;
begin
  if tg_op = 'UPDATE' then
    select number into v_number from public.orders where id = new.order_id;
    if new.status <> old.status then
      perform public.log_order_event(new.order_id, 'PRODUCCION',
        public.current_user_name() || ' marcó la etapa "' || new.name || '" de ' || v_number ||
        ' como ' || public.stage_status_label(new.status) || '.',
        old.status, new.status);
    end if;
    if new.assigned_to is distinct from old.assigned_to then
      select full_name into v_assignee from public.profiles where id = new.assigned_to;
      perform public.log_order_event(new.order_id, 'PRODUCCION',
        public.current_user_name() || ' asignó la etapa "' || new.name || '" a ' || coalesce(v_assignee, '(nadie)') || '.');
    end if;
  elsif tg_op = 'DELETE' then
    perform public.log_order_event(old.order_id, 'PRODUCCION',
      public.current_user_name() || ' eliminó la etapa "' || old.name || '".');
  end if;

  perform public.sync_order_production(coalesce(new.order_id, old.order_id));
  return null;
end;
$$;

-- Se excluye is_current/updated_at para no re-disparar al sincronizar
create trigger ops_after_insert_delete after insert or delete on public.order_production_stages
  for each row execute function public.ops_after_write();
create trigger ops_after_update after update of status, position, assigned_to on public.order_production_stages
  for each row execute function public.ops_after_write();

create or replace function public.ops_delete_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.assert_order_editable(old.order_id);
  return old;
end;
$$;

create trigger ops_delete_guard before delete on public.order_production_stages
  for each row execute function public.ops_delete_guard();

-- >>> 0006_movements_payments_deliveries.sql
-- =====================================================================
-- 0006_movements_payments_deliveries.sql
-- Movimientos de material, pagos, entregas y archivos adjuntos.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Movimientos de material (inmutables: las correcciones se hacen con AJUSTE)
--   ownership = EMPRESA  -> afecta el stock de la empresa
--   ownership = CLIENTE  -> material entregado por el cliente para un pedido;
--                          no afecta stock, se controla su saldo por pedido
-- ---------------------------------------------------------------------
create table public.material_movements (
  id              uuid primary key default gen_random_uuid(),
  org_id          uuid not null default public.current_org_id() references public.organizations (id),
  material_id     uuid not null references public.materials (id),
  order_id        uuid references public.orders (id),
  movement_type   text not null check (movement_type in ('ENTRADA', 'SALIDA', 'AJUSTE', 'CONSUMO', 'DEVOLUCION')),
  ownership       text not null default 'EMPRESA' check (ownership in ('EMPRESA', 'CLIENTE')),
  quantity        numeric(14, 3) not null check (quantity <> 0),
  unit_cost       numeric(12, 2) check (unit_cost is null or unit_cost >= 0),
  movement_date   date not null default current_date,
  notes           text,
  stock_after     numeric(14, 3),
  created_by      uuid default auth.uid() references public.profiles (id),
  created_at      timestamptz not null default now(),
  constraint mm_positive_qty check (movement_type = 'AJUSTE' or quantity > 0),
  constraint mm_consumption_needs_order check (movement_type <> 'CONSUMO' or order_id is not null),
  constraint mm_client_needs_order check (ownership <> 'CLIENTE' or order_id is not null),
  constraint mm_client_types check (ownership <> 'CLIENTE' or movement_type in ('ENTRADA', 'CONSUMO', 'DEVOLUCION'))
);
create index mm_material_idx on public.material_movements (material_id, movement_date desc);
create index mm_order_idx on public.material_movements (order_id);

-- Saldo de material del cliente por pedido
create or replace view public.order_client_materials
with (security_invoker = true) as
select mm.order_id,
       mm.material_id,
       m.name  as material_name,
       m.purity,
       m.unit,
       sum(mm.quantity) filter (where mm.movement_type = 'ENTRADA')    as received,
       coalesce(sum(mm.quantity) filter (where mm.movement_type = 'CONSUMO'), 0)    as used,
       coalesce(sum(mm.quantity) filter (where mm.movement_type = 'DEVOLUCION'), 0) as returned,
       coalesce(sum(mm.quantity) filter (where mm.movement_type = 'ENTRADA'), 0)
         - coalesce(sum(mm.quantity) filter (where mm.movement_type in ('CONSUMO', 'DEVOLUCION')), 0) as balance
  from public.material_movements mm
  join public.materials m on m.id = mm.material_id
 where mm.ownership = 'CLIENTE'
 group by mm.order_id, mm.material_id, m.name, m.purity, m.unit;

create or replace function public.material_movements_before_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_delta    numeric;
  v_stock    numeric;
  v_name     text;
  v_unit     text;
  v_client_balance numeric;
begin
  if new.order_id is not null then
    perform public.assert_order_editable(new.order_id);
  end if;

  select stock, name, unit into v_stock, v_name, v_unit
    from public.materials where id = new.material_id for update;

  if new.ownership = 'EMPRESA' then
    v_delta := case new.movement_type
      when 'ENTRADA' then new.quantity
      when 'DEVOLUCION' then new.quantity
      when 'AJUSTE' then new.quantity
      else -new.quantity end;
    if v_stock + v_delta < 0 then
      raise exception 'Stock insuficiente de %: disponible % %, requerido % %.',
        v_name, trim(to_char(v_stock, 'FM999G990D000')), v_unit,
        trim(to_char(abs(v_delta), 'FM999G990D000')), v_unit;
    end if;
    perform set_config('app.stock_update', 'on', true);
    update public.materials set stock = v_stock + v_delta where id = new.material_id;
    perform set_config('app.stock_update', 'off', true);
    new.stock_after := v_stock + v_delta;
  else
    if new.movement_type in ('CONSUMO', 'DEVOLUCION') then
      select coalesce(balance, 0) into v_client_balance
        from public.order_client_materials
       where order_id = new.order_id and material_id = new.material_id;
      if coalesce(v_client_balance, 0) < new.quantity then
        raise exception 'El saldo de % entregado por el cliente es % %; no alcanza para %.',
          v_name, trim(to_char(coalesce(v_client_balance, 0), 'FM999G990D000')), v_unit,
          trim(to_char(new.quantity, 'FM999G990D000'));
      end if;
    end if;
  end if;
  return new;
end;
$$;

create trigger material_movements_before_insert before insert on public.material_movements
  for each row execute function public.material_movements_before_insert();

create or replace function public.material_movements_after_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_name text;
  v_unit text;
begin
  if new.order_id is not null then
    select name, unit into v_name, v_unit from public.materials where id = new.material_id;
    perform public.log_order_event(new.order_id, 'MATERIAL',
      public.current_user_name() || ' registró ' ||
      case new.movement_type
        when 'ENTRADA' then 'la recepción'
        when 'CONSUMO' then 'el consumo'
        when 'DEVOLUCION' then 'la devolución'
        when 'SALIDA' then 'la salida'
        else 'un ajuste' end ||
      ' de ' || trim(to_char(new.quantity, 'FM999G990D00')) || ' ' || v_unit || ' de ' || v_name ||
      case when new.ownership = 'CLIENTE' then ' (material del cliente)' else '' end || '.');
  end if;
  return null;
end;
$$;

create trigger material_movements_after_insert after insert on public.material_movements
  for each row execute function public.material_movements_after_insert();

-- Stock inicial al crear un material: se registra como movimiento de entrada
create or replace function public.materials_initial_stock_before()
returns trigger
language plpgsql
as $$
begin
  if new.stock > 0 then
    perform set_config('app.initial_stock', new.stock::text, true);
    new.stock := 0;
  else
    perform set_config('app.initial_stock', '', true);
  end if;
  return new;
end;
$$;

create or replace function public.materials_initial_stock_after()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_initial text := current_setting('app.initial_stock', true);
begin
  if coalesce(v_initial, '') <> '' then
    perform set_config('app.initial_stock', '', true);
    insert into public.material_movements (org_id, material_id, movement_type, ownership, quantity, notes)
    values (new.org_id, new.id, 'ENTRADA', 'EMPRESA', v_initial::numeric, 'Stock inicial');
  end if;
  return null;
end;
$$;

create trigger materials_initial_stock_before before insert on public.materials
  for each row execute function public.materials_initial_stock_before();
create trigger materials_initial_stock_after after insert on public.materials
  for each row execute function public.materials_initial_stock_after();

-- ---------------------------------------------------------------------
-- Pagos (no se eliminan: se anulan)
-- ---------------------------------------------------------------------
create table public.payments (
  id                      uuid primary key default gen_random_uuid(),
  org_id                  uuid not null default public.current_org_id() references public.organizations (id),
  order_id                uuid not null references public.orders (id),
  payment_date            date not null default current_date,
  amount                  numeric(12, 2) not null check (amount > 0),
  method                  text not null check (method in ('EFECTIVO', 'YAPE', 'PLIN', 'TRANSFERENCIA', 'TARJETA', 'OTRO')),
  reference               text,
  notes                   text,
  is_advance              boolean not null default false,
  overpayment_confirmed   boolean not null default false,
  voided                  boolean not null default false,
  voided_at               timestamptz,
  voided_by               uuid references public.profiles (id),
  void_reason             text,
  created_by              uuid default auth.uid() references public.profiles (id),
  created_at              timestamptz not null default now()
);
create index payments_order_idx on public.payments (order_id);
create index payments_org_date_idx on public.payments (org_id, payment_date);

create or replace function public.payments_before_write()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_balance numeric;
  v_status  text;
begin
  perform public.assert_order_editable(new.order_id);

  if tg_op = 'INSERT' then
    select balance, status into v_balance, v_status from public.orders where id = new.order_id for update;
    if new.amount > v_balance and not new.overpayment_confirmed then
      raise exception 'El monto (%) supera el saldo pendiente (%). Confirme explícitamente el pago.',
        public.format_money(new.amount), public.format_money(v_balance);
    end if;
    new.voided := false;
  else
    if (new.order_id, new.amount, new.method, new.payment_date) is distinct from
       (old.order_id, old.amount, old.method, old.payment_date) then
      raise exception 'Un pago registrado no se puede modificar; anúlelo y registre uno nuevo.';
    end if;
    if old.voided and not new.voided then
      raise exception 'Un pago anulado no se puede reactivar.';
    end if;
    if new.voided and not old.voided then
      if length(trim(coalesce(new.void_reason, ''))) = 0 then
        raise exception 'Indique el motivo de la anulación.';
      end if;
      new.voided_at := now();
      new.voided_by := auth.uid();
    end if;
  end if;
  return new;
end;
$$;

create trigger payments_before_write before insert or update on public.payments
  for each row execute function public.payments_before_write();

create or replace function public.payments_after_write()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_number text;
begin
  update public.orders o
     set amount_paid = coalesce((select sum(amount) from public.payments
                                  where order_id = new.order_id and not voided), 0)
   where o.id = new.order_id;

  select number into v_number from public.orders where id = new.order_id;
  if tg_op = 'INSERT' then
    perform public.log_order_event(new.order_id, 'PAGO',
      public.current_user_name() || ' registró ' ||
      case when new.is_advance then 'un adelanto' else 'un pago' end || ' de ' || public.format_money(new.amount) ||
      ' (' || initcap(lower(new.method)) || ') en ' || v_number || '.',
      null, new.amount::text);
  elsif new.voided and not old.voided then
    perform public.log_order_event(new.order_id, 'PAGO',
      public.current_user_name() || ' anuló un pago de ' || public.format_money(new.amount) ||
      ' en ' || v_number || '. Motivo: ' || new.void_reason || '.',
      new.amount::text, null);
  end if;
  return null;
end;
$$;

create trigger payments_after_write after insert or update on public.payments
  for each row execute function public.payments_after_write();

-- ---------------------------------------------------------------------
-- Entregas
-- ---------------------------------------------------------------------
create table public.deliveries (
  id                 uuid primary key default gen_random_uuid(),
  org_id             uuid not null default public.current_org_id() references public.organizations (id),
  number             text,
  order_id           uuid not null references public.orders (id),
  customer_id        uuid not null references public.customers (id),
  status             text not null default 'PENDIENTE' check (status in ('PENDIENTE', 'LISTA', 'ENTREGADA', 'NO_ENTREGADA')),
  scheduled_date     date not null default current_date,
  delivered_at       timestamptz,
  responsible_id     uuid references public.profiles (id),
  received_by        text,
  conformity         boolean,
  conformity_notes   text,
  signature_path     text,
  notes              text,
  created_by         uuid default auth.uid() references public.profiles (id),
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now(),
  unique (org_id, number)
);
create index deliveries_order_idx on public.deliveries (order_id);
create index deliveries_org_status_idx on public.deliveries (org_id, status, scheduled_date);

create or replace function public.deliveries_before_write()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
begin
  select * into v_order from public.orders where id = new.order_id;
  if v_order.status in ('CERRADO', 'CANCELADO') and not public.is_admin_or_system() then
    raise exception 'El pedido % está %; no admite entregas.', v_order.number, lower(public.order_status_label(v_order.status));
  end if;

  new.customer_id := v_order.customer_id;
  if tg_op = 'INSERT' then
    new.number := public.next_document_number(new.org_id, 'ENT');
  else
    new.number := old.number;
    if old.status = 'ENTREGADA' and new.status <> 'ENTREGADA' and not public.is_admin_or_system() then
      raise exception 'Una entrega realizada solo puede revertirla un administrador.';
    end if;
  end if;

  if new.status = 'ENTREGADA' then
    if not v_order.qc_approved then
      raise exception 'No se puede entregar: el control de calidad del pedido % no está aprobado.', v_order.number;
    end if;
    if new.conformity is null then
      raise exception 'Indique si el cliente dio su conformidad.';
    end if;
    new.delivered_at := coalesce(new.delivered_at, now());     -- regla 11: fecha real de entrega
  elsif new.status <> 'ENTREGADA' then
    new.delivered_at := null;
  end if;
  return new;
end;
$$;

create trigger deliveries_before_write before insert or update on public.deliveries
  for each row execute function public.deliveries_before_write();

create trigger deliveries_updated_at before update on public.deliveries
  for each row execute function public.set_updated_at();

create or replace function public.deliveries_after_write()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
begin
  select * into v_order from public.orders where id = new.order_id;

  if tg_op = 'INSERT' then
    perform public.log_order_event(new.order_id, 'ENTREGA',
      public.current_user_name() || ' programó la entrega ' || new.number || ' para el ' ||
      to_char(new.scheduled_date, 'DD/MM/YYYY') || '.');
  end if;

  if new.status = 'ENTREGADA' and (tg_op = 'INSERT' or old.status <> 'ENTREGADA') then
    perform public.log_order_event(new.order_id, 'ENTREGA',
      public.current_user_name() || ' registró la entrega ' || new.number || ' del pedido ' || v_order.number ||
      case when new.conformity then ' con conformidad del cliente' else ' SIN conformidad del cliente' end ||
      case when v_order.balance > 0 then '. Saldo pendiente: ' || public.format_money(v_order.balance) else '' end || '.');
    if v_order.status not in ('ENTREGADO', 'CERRADO') then
      update public.orders set status = 'ENTREGADO', delivered_at = new.delivered_at where id = new.order_id;
    end if;
  elsif tg_op = 'UPDATE' and new.status <> old.status then
    perform public.log_order_event(new.order_id, 'ENTREGA',
      public.current_user_name() || ' cambió la entrega ' || new.number || ' a ' ||
      case new.status when 'PENDIENTE' then 'Pendiente' when 'LISTA' then 'Lista'
                      when 'NO_ENTREGADA' then 'No entregada' else new.status end || '.');
    if old.status = 'ENTREGADA' and v_order.status = 'ENTREGADO' then
      update public.orders set status = 'LISTO_ENTREGA', delivered_at = null where id = new.order_id;
    end if;
  end if;
  return null;
end;
$$;

create trigger deliveries_after_write after insert or update on public.deliveries
  for each row execute function public.deliveries_after_write();

-- ---------------------------------------------------------------------
-- Archivos adjuntos (metadata; el archivo vive en Storage bucket "orders")
-- ---------------------------------------------------------------------
create table public.attachments (
  id             uuid primary key default gen_random_uuid(),
  org_id         uuid not null default public.current_org_id() references public.organizations (id),
  order_id       uuid not null references public.orders (id),
  category       text not null default 'FOTO' check (category in ('FOTO', 'DISENO', 'BOCETO', 'DOCUMENTO', 'EVIDENCIA')),
  file_name      text not null,
  storage_path   text not null unique,
  mime_type      text,
  size_bytes     bigint,
  description    text,
  uploaded_by    uuid default auth.uid() references public.profiles (id),
  created_at     timestamptz not null default now(),
  deleted_at     timestamptz,
  deleted_by     uuid references public.profiles (id)
);
create index attachments_order_idx on public.attachments (order_id) where deleted_at is null;

create or replace function public.attachments_after_write()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op = 'INSERT' then
    perform public.log_order_event(new.order_id, 'ARCHIVO',
      public.current_user_name() || ' subió el archivo "' || new.file_name || '".');
  elsif new.deleted_at is not null and old.deleted_at is null then
    perform public.log_order_event(new.order_id, 'ARCHIVO',
      public.current_user_name() || ' eliminó el archivo "' || new.file_name || '".');
  end if;
  return null;
end;
$$;

create trigger attachments_after_write after insert or update on public.attachments
  for each row execute function public.attachments_after_write();

create or replace function public.attachments_before_write()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.assert_order_editable(new.order_id);
  if tg_op = 'UPDATE' and new.deleted_at is not null and old.deleted_at is null then
    new.deleted_by := auth.uid();
  end if;
  return new;
end;
$$;

create trigger attachments_before_write before insert or update on public.attachments
  for each row execute function public.attachments_before_write();

-- >>> 0007_business_functions.sql
-- =====================================================================
-- 0007_business_functions.sql
-- Funciones RPC de negocio y vistas de lectura.
-- Todas son SECURITY INVOKER: se ejecutan con los permisos (RLS) del
-- usuario que las llama.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Guardar cotización (cabecera + ítems) en una sola transacción
-- ---------------------------------------------------------------------
create or replace function public.save_quotation(p_id uuid, p_header jsonb, p_items jsonb)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  v_id uuid := p_id;
begin
  if jsonb_array_length(coalesce(p_items, '[]'::jsonb)) = 0 then
    raise exception 'La cotización debe tener al menos un ítem.';
  end if;

  if v_id is null then
    insert into public.quotations (customer_id, service_type_id, issue_date, expiry_date, title, main_material,
                                   estimated_weight, stone, size, notes, terms, tax_rate)
    values ((p_header ->> 'customer_id')::uuid, (p_header ->> 'service_type_id')::uuid,
            coalesce((p_header ->> 'issue_date')::date, current_date),
            (p_header ->> 'expiry_date')::date,
            p_header ->> 'title', p_header ->> 'main_material',
            (p_header ->> 'estimated_weight')::numeric, p_header ->> 'stone', p_header ->> 'size',
            p_header ->> 'notes', p_header ->> 'terms',
            coalesce((p_header ->> 'tax_rate')::numeric, 18))
    returning id into v_id;
  else
    update public.quotations
       set customer_id = (p_header ->> 'customer_id')::uuid,
           service_type_id = (p_header ->> 'service_type_id')::uuid,
           issue_date = (p_header ->> 'issue_date')::date,
           expiry_date = (p_header ->> 'expiry_date')::date,
           title = p_header ->> 'title',
           main_material = p_header ->> 'main_material',
           estimated_weight = (p_header ->> 'estimated_weight')::numeric,
           stone = p_header ->> 'stone',
           size = p_header ->> 'size',
           notes = p_header ->> 'notes',
           terms = p_header ->> 'terms',
           tax_rate = coalesce((p_header ->> 'tax_rate')::numeric, tax_rate)
     where id = v_id;
    if not found then
      raise exception 'Cotización no encontrada o sin permisos.';
    end if;
    delete from public.quotation_items where quotation_id = v_id;
  end if;

  insert into public.quotation_items (quotation_id, position, description, detail, material_id, material_name,
                                      quantity, unit, unit_price, discount)
  select v_id, (i.ord - 1)::integer, i.item ->> 'description', i.item ->> 'detail',
         nullif(i.item ->> 'material_id', '')::uuid, i.item ->> 'material_name',
         (i.item ->> 'quantity')::numeric, coalesce(i.item ->> 'unit', 'und'),
         (i.item ->> 'unit_price')::numeric, coalesce((i.item ->> 'discount')::numeric, 0)
    from jsonb_array_elements(p_items) with ordinality as i(item, ord);

  return v_id;
end;
$$;

-- ---------------------------------------------------------------------
-- Duplicar cotización (queda en Borrador con fechas nuevas)
-- ---------------------------------------------------------------------
create or replace function public.duplicate_quotation(p_id uuid)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  v_new uuid;
  v_days integer;
begin
  select coalesce(s.quote_validity_days, 15) into v_days
    from public.settings s where s.org_id = public.current_org_id();

  insert into public.quotations (customer_id, service_type_id, issue_date, expiry_date, title, main_material,
                                 estimated_weight, stone, size, notes, terms, tax_rate)
  select customer_id, service_type_id, current_date, current_date + coalesce(v_days, 15), title, main_material,
         estimated_weight, stone, size, notes, terms, tax_rate
    from public.quotations where id = p_id
  returning id into v_new;

  if v_new is null then
    raise exception 'Cotización no encontrada o sin permisos.';
  end if;

  insert into public.quotation_items (quotation_id, position, description, detail, material_id, material_name,
                                      quantity, unit, unit_price, discount)
  select v_new, position, description, detail, material_id, material_name, quantity, unit, unit_price, discount
    from public.quotation_items where quotation_id = p_id;

  return v_new;
end;
$$;

-- Marca como vencidas las cotizaciones enviadas fuera de plazo
create or replace function public.expire_quotations()
returns integer
language sql
set search_path = public
as $$
  with upd as (
    update public.quotations set status = 'VENCIDA'
     where status = 'ENVIADA' and expiry_date < current_date
    returning 1
  )
  select count(*)::integer from upd;
$$;

-- ---------------------------------------------------------------------
-- Generar etapas de producción a partir de la plantilla
-- ---------------------------------------------------------------------
create or replace function public.create_order_stages(p_order_id uuid)
returns integer
language plpgsql
set search_path = public
as $$
declare
  v_count integer;
begin
  if exists (select 1 from public.order_production_stages where order_id = p_order_id) then
    raise exception 'El pedido ya tiene etapas de producción.';
  end if;

  insert into public.order_production_stages (org_id, order_id, stage_id, name, position, is_quality_check)
  select o.org_id, o.id, ps.id, ps.name, ps.position, ps.is_quality_check
    from public.orders o
    join public.production_stages ps on ps.org_id = o.org_id and ps.active
   where o.id = p_order_id;
  get diagnostics v_count = row_count;

  if v_count = 0 then
    raise exception 'Pedido no encontrado, sin permisos o sin etapas configuradas.';
  end if;
  return v_count;
end;
$$;

-- ---------------------------------------------------------------------
-- Convertir cotización aprobada en pedido (reglas 1 y 2)
-- ---------------------------------------------------------------------
create or replace function public.convert_quotation_to_order(
  p_quotation_id uuid,
  p_assigned_to uuid default null,
  p_due_date date default null,
  p_priority text default 'MEDIA',
  p_create_stages boolean default true)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  q public.quotations%rowtype;
  v_order_id uuid;
begin
  select * into q from public.quotations where id = p_quotation_id for update;
  if not found then
    raise exception 'Cotización no encontrada o sin permisos.';
  end if;
  if q.status <> 'APROBADA' then
    raise exception 'Solo una cotización aprobada puede convertirse en pedido.';
  end if;
  if q.order_id is not null then
    raise exception 'La cotización % ya fue convertida en pedido.', q.number;
  end if;

  insert into public.orders (org_id, customer_id, quotation_id, service_type_id, status, priority, title, description,
                             main_material, estimated_weight, stone, size, notes, assigned_to, start_date,
                             due_date, tax_rate)
  values (q.org_id, q.customer_id, q.id, q.service_type_id, 'APROBADO', coalesce(p_priority, 'MEDIA'), q.title,
          (select string_agg(description || coalesce(': ' || detail, ''), E'\n' order by position)
             from public.quotation_items where quotation_id = q.id),
          q.main_material, q.estimated_weight, q.stone, q.size, q.notes, p_assigned_to, current_date,
          p_due_date, q.tax_rate)
  returning id into v_order_id;

  insert into public.order_items (org_id, order_id, position, description, detail, material_id, material_name,
                                  quantity, unit, unit_price, discount)
  select org_id, v_order_id, position, description, detail, material_id, material_name,
         quantity, unit, unit_price, discount
    from public.quotation_items where quotation_id = q.id;

  update public.quotations set order_id = v_order_id where id = q.id;

  if p_create_stages then
    perform public.create_order_stages(v_order_id);
  end if;

  return v_order_id;
end;
$$;

-- ---------------------------------------------------------------------
-- Guardar pedido directo (sin cotización): cabecera + ítems
-- ---------------------------------------------------------------------
create or replace function public.save_order(p_id uuid, p_header jsonb, p_items jsonb)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  v_id uuid := p_id;
begin
  if jsonb_array_length(coalesce(p_items, '[]'::jsonb)) = 0 then
    raise exception 'El pedido debe tener al menos un ítem.';
  end if;

  if v_id is null then
    insert into public.orders (customer_id, service_type_id, priority, title, description, main_material,
                               estimated_weight, stone, size, notes, assigned_to, start_date, due_date, tax_rate)
    values ((p_header ->> 'customer_id')::uuid, (p_header ->> 'service_type_id')::uuid,
            coalesce(p_header ->> 'priority', 'MEDIA'), p_header ->> 'title', p_header ->> 'description',
            p_header ->> 'main_material', (p_header ->> 'estimated_weight')::numeric, p_header ->> 'stone',
            p_header ->> 'size', p_header ->> 'notes', nullif(p_header ->> 'assigned_to', '')::uuid,
            coalesce((p_header ->> 'start_date')::date, current_date), (p_header ->> 'due_date')::date,
            coalesce((p_header ->> 'tax_rate')::numeric, 18))
    returning id into v_id;
  else
    update public.orders
       set customer_id = (p_header ->> 'customer_id')::uuid,
           service_type_id = (p_header ->> 'service_type_id')::uuid,
           priority = coalesce(p_header ->> 'priority', priority),
           title = p_header ->> 'title',
           description = p_header ->> 'description',
           main_material = p_header ->> 'main_material',
           estimated_weight = (p_header ->> 'estimated_weight')::numeric,
           stone = p_header ->> 'stone',
           size = p_header ->> 'size',
           notes = p_header ->> 'notes',
           assigned_to = nullif(p_header ->> 'assigned_to', '')::uuid,
           start_date = coalesce((p_header ->> 'start_date')::date, start_date),
           due_date = (p_header ->> 'due_date')::date,
           tax_rate = coalesce((p_header ->> 'tax_rate')::numeric, tax_rate)
     where id = v_id;
    if not found then
      raise exception 'Pedido no encontrado o sin permisos.';
    end if;
    delete from public.order_items where order_id = v_id;
  end if;

  insert into public.order_items (order_id, position, description, detail, material_id, material_name,
                                  quantity, unit, unit_price, discount)
  select v_id, (i.ord - 1)::integer, i.item ->> 'description', i.item ->> 'detail',
         nullif(i.item ->> 'material_id', '')::uuid, i.item ->> 'material_name',
         (i.item ->> 'quantity')::numeric, coalesce(i.item ->> 'unit', 'und'),
         (i.item ->> 'unit_price')::numeric, coalesce((i.item ->> 'discount')::numeric, 0)
    from jsonb_array_elements(p_items) with ordinality as i(item, ord);

  return v_id;
end;
$$;

-- ---------------------------------------------------------------------
-- Resumen 360° del cliente
-- ---------------------------------------------------------------------
create or replace view public.customer_stats
with (security_invoker = true) as
select c.id as customer_id,
       count(o.id) filter (where o.status <> 'CANCELADO')                         as orders_count,
       coalesce(sum(o.total) filter (where o.status <> 'CANCELADO'), 0)           as total_purchased,
       coalesce(sum(o.balance) filter (where o.status <> 'CANCELADO'), 0)         as balance,
       max(o.created_at)                                                          as last_order_at,
       greatest(max(o.updated_at),
                (select max(q.updated_at) from public.quotations q where q.customer_id = c.id),
                (select max(p.created_at) from public.payments p join public.orders po on po.id = p.order_id
                  where po.customer_id = c.id))                                   as last_interaction_at
  from public.customers c
  left join public.orders o on o.customer_id = c.id
 group by c.id;

-- ---------------------------------------------------------------------
-- Dashboard gerencial en una sola llamada
-- ---------------------------------------------------------------------
create or replace function public.get_dashboard()
returns jsonb
language sql
stable
set search_path = public
as $$
  with active_orders as (
    select * from public.orders where status not in ('ENTREGADO', 'CERRADO', 'CANCELADO')
  ),
  months as (
    select date_trunc('month', current_date) - (n || ' month')::interval as m
      from generate_series(0, 5) n
  )
  select jsonb_build_object(
    'kpis', jsonb_build_object(
      'active_orders',       (select count(*) from active_orders),
      'in_production',       (select count(*) from active_orders where status in ('DISENO', 'PRODUCCION', 'CONTROL_CALIDAD')),
      'ready_to_deliver',    (select count(*) from active_orders where status = 'LISTO_ENTREGA'),
      'pending_quotations',  (select count(*) from public.quotations where status in ('BORRADOR', 'ENVIADA')),
      'sales_month',         (select coalesce(sum(total), 0) from public.orders
                               where status <> 'CANCELADO' and created_at >= date_trunc('month', current_date)),
      'collected_month',     (select coalesce(sum(amount), 0) from public.payments
                               where not voided and payment_date >= date_trunc('month', current_date)),
      'receivable',          (select coalesce(sum(balance), 0) from public.orders
                               where status <> 'CANCELADO' and balance > 0),
      'overdue_orders',      (select count(*) from active_orders where due_date < current_date and status <> 'PAUSADO')
    ),
    'orders_by_status', (select coalesce(jsonb_agg(jsonb_build_object('status', status, 'count', c) order by c desc), '[]')
                           from (select status, count(*) c from public.orders group by status) s),
    'sales_by_month', (select jsonb_agg(jsonb_build_object(
                          'month', to_char(m.m, 'YYYY-MM'),
                          'sales', (select coalesce(sum(total), 0) from public.orders
                                     where status <> 'CANCELADO' and date_trunc('month', created_at) = m.m),
                          'collected', (select coalesce(sum(amount), 0) from public.payments
                                         where not voided and date_trunc('month', payment_date) = m.m)) order by m.m)
                         from months m),
    'orders_by_service', (select coalesce(jsonb_agg(jsonb_build_object('service', st.name, 'count', c) order by c desc), '[]')
                            from (select service_type_id, count(*) c from public.orders
                                   where status <> 'CANCELADO' group by service_type_id) s
                            join public.service_types st on st.id = s.service_type_id),
    'production_by_stage', (select coalesce(jsonb_agg(jsonb_build_object('stage', name, 'position', position, 'count', c) order by position), '[]')
                              from (select ops.name, min(ops.position) position, count(*) c
                                      from public.order_production_stages ops
                                      join active_orders o on o.id = ops.order_id
                                     where ops.is_current
                                     group by ops.name) s),
    'upcoming_deliveries', (select coalesce(jsonb_agg(row_to_json(u) order by u.due_date), '[]')
                              from (select o.id, o.number, c.full_name as customer_name, o.title, o.due_date,
                                           o.status, o.balance
                                      from active_orders o join public.customers c on c.id = o.customer_id
                                     where o.due_date is not null and o.status <> 'PAUSADO'
                                     order by o.due_date limit 10) u),
    'alerts', jsonb_build_object(
      'overdue', (select coalesce(jsonb_agg(row_to_json(a)), '[]') from (
                    select o.id, o.number, c.full_name as customer_name, o.due_date
                      from active_orders o join public.customers c on c.id = o.customer_id
                     where o.due_date < current_date and o.status <> 'PAUSADO'
                     order by o.due_date limit 10) a),
      'pending_quotations', (select coalesce(jsonb_agg(row_to_json(a)), '[]') from (
                    select q.id, q.number, c.full_name as customer_name, q.expiry_date, q.total
                      from public.quotations q join public.customers c on c.id = q.customer_id
                     where q.status in ('BORRADOR', 'ENVIADA')
                     order by q.expiry_date limit 10) a),
      'pending_payments', (select coalesce(jsonb_agg(row_to_json(a)), '[]') from (
                    select o.id, o.number, c.full_name as customer_name, o.balance
                      from public.orders o join public.customers c on c.id = o.customer_id
                     where o.status in ('LISTO_ENTREGA', 'ENTREGADO') and o.balance > 0
                     order by o.balance desc limit 10) a),
      'upcoming', (select coalesce(jsonb_agg(row_to_json(a)), '[]') from (
                    select o.id, o.number, c.full_name as customer_name, o.due_date
                      from active_orders o join public.customers c on c.id = o.customer_id
                     where o.due_date between current_date and current_date + 7
                     order by o.due_date limit 10) a)
    )
  );
$$;

-- >>> 0008_rls_storage.sql
-- =====================================================================
-- 0008_rls_storage.sql
-- Row Level Security. La seguridad real vive aquí; los guards de Angular
-- solo mejoran la experiencia de usuario.
--
-- Matriz de acceso:
--   ADMIN       acceso total
--   GERENTE     clientes, cotizaciones, pedidos, producción, materiales, pagos, entregas, dashboard
--   VENDEDOR    clientes, cotizaciones, pedidos, pagos (adelantos), entregas
--   SUPERVISOR  pedidos, producción, control de calidad, materiales (movimientos), entregas
--   ORFEBRE     solo pedidos asignados (a él o a una de sus etapas) y su producción
-- =====================================================================

-- ¿Puede el usuario actual ver el pedido?
create or replace function public.can_view_order(p_order_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.orders o
     where o.id = p_order_id
       and o.org_id = public.current_org_id()
       and (
         public.has_role('ADMIN', 'GERENTE', 'VENDEDOR', 'SUPERVISOR')
         or (public.has_role('ORFEBRE') and (
               o.assigned_to = auth.uid()
               or exists (select 1 from public.order_production_stages s
                           where s.order_id = o.id and s.assigned_to = auth.uid())))
       )
  );
$$;

-- Ruta de Storage "{order_id}/archivo" -> ¿puede acceder?
create or replace function public.can_access_order_file(p_path text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select case
    when split_part(p_path, '/', 1) ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      then public.can_view_order(split_part(p_path, '/', 1)::uuid)
    else false
  end;
$$;

alter table public.organizations           enable row level security;
alter table public.profiles                enable row level security;
alter table public.settings                enable row level security;
alter table public.document_sequences      enable row level security;
alter table public.service_types           enable row level security;
alter table public.production_stages       enable row level security;
alter table public.customers               enable row level security;
alter table public.customer_contacts       enable row level security;
alter table public.materials               enable row level security;
alter table public.quotations              enable row level security;
alter table public.quotation_items         enable row level security;
alter table public.orders                  enable row level security;
alter table public.order_items             enable row level security;
alter table public.order_production_stages enable row level security;
alter table public.order_history           enable row level security;
alter table public.material_movements      enable row level security;
alter table public.payments                enable row level security;
alter table public.deliveries              enable row level security;
alter table public.attachments             enable row level security;

-- document_sequences: sin políticas (solo accesible vía funciones SECURITY DEFINER)

-- ---------------------------------------------------------------------
-- Organización, perfiles y configuración
-- ---------------------------------------------------------------------
create policy org_select on public.organizations for select to authenticated
  using (id = public.current_org_id());
create policy org_update on public.organizations for update to authenticated
  using (id = public.current_org_id() and public.has_role('ADMIN'));

create policy profiles_select on public.profiles for select to authenticated
  using (id = auth.uid() or org_id = public.current_org_id());
create policy profiles_update on public.profiles for update to authenticated
  using (id = auth.uid() or (org_id = public.current_org_id() and public.has_role('ADMIN')))
  with check (id = auth.uid() or org_id = public.current_org_id());  -- org/rol protegidos por trigger

create policy settings_select on public.settings for select to authenticated
  using (org_id = public.current_org_id());
create policy settings_update on public.settings for update to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN'));

create policy service_types_select on public.service_types for select to authenticated
  using (org_id = public.current_org_id());
create policy service_types_write on public.service_types for all to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN'))
  with check (org_id = public.current_org_id() and public.has_role('ADMIN'));

create policy production_stages_select on public.production_stages for select to authenticated
  using (org_id = public.current_org_id());
create policy production_stages_write on public.production_stages for all to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN'))
  with check (org_id = public.current_org_id() and public.has_role('ADMIN'));

-- ---------------------------------------------------------------------
-- Clientes
-- ---------------------------------------------------------------------
create policy customers_select on public.customers for select to authenticated
  using (org_id = public.current_org_id() and (
    public.has_role('ADMIN', 'GERENTE', 'VENDEDOR', 'SUPERVISOR')
    or exists (select 1 from public.orders o where o.customer_id = customers.id and public.can_view_order(o.id))
  ));
create policy customers_insert on public.customers for insert to authenticated
  with check (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR'));
create policy customers_update on public.customers for update to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR'))
  with check (org_id = public.current_org_id());

create policy customer_contacts_select on public.customer_contacts for select to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR', 'SUPERVISOR'));
create policy customer_contacts_write on public.customer_contacts for all to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR'))
  with check (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR'));

-- ---------------------------------------------------------------------
-- Materiales
-- ---------------------------------------------------------------------
create policy materials_select on public.materials for select to authenticated
  using (org_id = public.current_org_id());
create policy materials_insert on public.materials for insert to authenticated
  with check (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE'));
create policy materials_update on public.materials for update to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE'))
  with check (org_id = public.current_org_id());

create policy mm_select on public.material_movements for select to authenticated
  using (org_id = public.current_org_id() and (
    public.has_role('ADMIN', 'GERENTE', 'SUPERVISOR')
    or (order_id is not null and public.can_view_order(order_id))
  ));
create policy mm_insert on public.material_movements for insert to authenticated
  with check (org_id = public.current_org_id() and (
    public.has_role('ADMIN', 'GERENTE', 'SUPERVISOR')
    or (order_id is not null and public.can_view_order(order_id))
  ));
-- Sin update/delete: los movimientos son inmutables.

-- ---------------------------------------------------------------------
-- Cotizaciones
-- ---------------------------------------------------------------------
create policy quotations_select on public.quotations for select to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR'));
create policy quotations_insert on public.quotations for insert to authenticated
  with check (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR'));
create policy quotations_update on public.quotations for update to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR'))
  with check (org_id = public.current_org_id());

create policy quotation_items_all on public.quotation_items for all to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR'))
  with check (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR'));

-- ---------------------------------------------------------------------
-- Pedidos
-- ---------------------------------------------------------------------
-- Condición inline (no can_view_order) para que INSERT ... RETURNING vea la fila nueva
create policy orders_select on public.orders for select to authenticated
  using (org_id = public.current_org_id() and (
    public.has_role('ADMIN', 'GERENTE', 'VENDEDOR', 'SUPERVISOR')
    or (public.has_role('ORFEBRE') and (
          assigned_to = auth.uid()
          or exists (select 1 from public.order_production_stages s
                      where s.order_id = orders.id and s.assigned_to = auth.uid())))
  ));
create policy orders_insert on public.orders for insert to authenticated
  with check (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR'));
create policy orders_update on public.orders for update to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR', 'SUPERVISOR'))
  with check (org_id = public.current_org_id());

create policy order_items_select on public.order_items for select to authenticated
  using (public.can_view_order(order_id));
create policy order_items_write on public.order_items for all to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR'))
  with check (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR'));

create policy ops_select on public.order_production_stages for select to authenticated
  using (public.can_view_order(order_id));
create policy ops_insert on public.order_production_stages for insert to authenticated
  with check (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR', 'SUPERVISOR'));
create policy ops_delete on public.order_production_stages for delete to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'SUPERVISOR'));
create policy ops_update on public.order_production_stages for update to authenticated
  using (org_id = public.current_org_id() and (
    public.has_role('ADMIN', 'GERENTE', 'SUPERVISOR')
    or (public.has_role('ORFEBRE') and (
          assigned_to = auth.uid()
          or exists (select 1 from public.orders o where o.id = order_id and o.assigned_to = auth.uid())))
  ))
  with check (org_id = public.current_org_id());

create policy order_history_select on public.order_history for select to authenticated
  using (public.can_view_order(order_id));
-- Sin políticas de escritura: solo los triggers registran auditoría.

-- ---------------------------------------------------------------------
-- Pagos
-- ---------------------------------------------------------------------
create policy payments_select on public.payments for select to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR'));
create policy payments_insert on public.payments for insert to authenticated
  with check (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR'));
create policy payments_update on public.payments for update to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE'))
  with check (org_id = public.current_org_id());

-- ---------------------------------------------------------------------
-- Entregas
-- ---------------------------------------------------------------------
create policy deliveries_select on public.deliveries for select to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR', 'SUPERVISOR'));
create policy deliveries_insert on public.deliveries for insert to authenticated
  with check (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR', 'SUPERVISOR'));
create policy deliveries_update on public.deliveries for update to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR', 'SUPERVISOR'))
  with check (org_id = public.current_org_id());

-- ---------------------------------------------------------------------
-- Adjuntos
-- ---------------------------------------------------------------------
create policy attachments_select on public.attachments for select to authenticated
  using (public.can_view_order(order_id));
create policy attachments_insert on public.attachments for insert to authenticated
  with check (org_id = public.current_org_id() and public.can_view_order(order_id));
create policy attachments_update on public.attachments for update to authenticated
  using (org_id = public.current_org_id() and (public.has_role('ADMIN', 'GERENTE') or uploaded_by = auth.uid()))
  with check (org_id = public.current_org_id());

-- ---------------------------------------------------------------------
-- Supabase Storage: bucket privado "orders", rutas {order_id}/{archivo}
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('orders', 'orders', false, 10485760,
        array['image/jpeg', 'image/png', 'image/webp', 'image/gif', 'application/pdf',
              'image/svg+xml', 'application/msword',
              'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
              'application/vnd.ms-excel',
              'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'])
on conflict (id) do nothing;

create policy orders_files_select on storage.objects for select to authenticated
  using (bucket_id = 'orders' and public.can_access_order_file(name));
create policy orders_files_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'orders' and public.can_access_order_file(name));
create policy orders_files_delete on storage.objects for delete to authenticated
  using (bucket_id = 'orders' and public.can_access_order_file(name)
         and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR', 'SUPERVISOR', 'ORFEBRE'));

-- ---------------------------------------------------------------------
-- Funciones RPC: solo usuarios autenticados
-- ---------------------------------------------------------------------
revoke execute on function public.save_quotation(uuid, jsonb, jsonb) from public, anon;
revoke execute on function public.duplicate_quotation(uuid) from public, anon;
revoke execute on function public.expire_quotations() from public, anon;
revoke execute on function public.create_order_stages(uuid) from public, anon;
revoke execute on function public.convert_quotation_to_order(uuid, uuid, date, text, boolean) from public, anon;
revoke execute on function public.save_order(uuid, jsonb, jsonb) from public, anon;
revoke execute on function public.get_dashboard() from public, anon;
grant execute on function public.save_quotation(uuid, jsonb, jsonb) to authenticated;
grant execute on function public.duplicate_quotation(uuid) to authenticated;
grant execute on function public.expire_quotations() to authenticated;
grant execute on function public.create_order_stages(uuid) to authenticated;
grant execute on function public.convert_quotation_to_order(uuid, uuid, date, text, boolean) to authenticated;
grant execute on function public.save_order(uuid, jsonb, jsonb) to authenticated;
grant execute on function public.get_dashboard() to authenticated;

-- >>> 0009_saas_platform.sql
-- =====================================================================
-- 0009_saas_platform.sql
-- Plataforma SaaS multiempresa:
--   * Planes (límite de usuarios) y suscripción por organización.
--   * Pagos de suscripción registrados por el superadministrador.
--   * Solicitudes de acceso públicas y alta solo por invitación.
--   * Vencimiento: PRUEBA/ACTIVA -> GRACIA -> VENCIDA (solo lectura);
--     SUSPENDIDA/CANCELADA bloquean el acceso a los datos.
-- Todo se aplica en la base de datos (triggers + RLS), no solo en Angular.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Planes
-- ---------------------------------------------------------------------
create table public.plans (
  code              text primary key,
  name              text not null,
  max_users         integer not null check (max_users > 0),
  price_month       numeric(10, 2) not null check (price_month >= 0),
  price_year        numeric(10, 2) not null check (price_year >= 0),
  -- Precio mensual por usuario adicional; null = el plan no admite usuarios extra.
  extra_user_price  numeric(10, 2) check (extra_user_price is null or extra_user_price >= 0),
  position          integer not null default 0,
  active            boolean not null default true
);

insert into public.plans (code, name, max_users, price_month, price_year, extra_user_price, position) values
  ('BASICO',  'Básico',  3,  79, 790,  null, 1),
  ('TALLER',  'Taller',  8,  149, 1490, null, 2),
  ('EMPRESA', 'Empresa', 20, 299, 2990, 15,  3);

-- ---------------------------------------------------------------------
-- Superadministradores de la plataforma (separados de los roles de empresa:
-- un ADMIN de una orfebrería nunca puede convertirse en superadmin).
-- ---------------------------------------------------------------------
create table public.platform_admins (
  user_id     uuid primary key references auth.users (id) on delete cascade,
  created_at  timestamptz not null default now()
);

create or replace function public.is_platform_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from public.platform_admins where user_id = auth.uid());
$$;

-- ---------------------------------------------------------------------
-- Suscripción (1 por organización)
-- ---------------------------------------------------------------------
create table public.subscriptions (
  org_id              uuid primary key references public.organizations (id) on delete cascade,
  plan_code           text not null references public.plans (code),
  status              text not null default 'TRIAL'
                      check (status in ('TRIAL', 'ACTIVE', 'SUSPENDED', 'CANCELLED')),
  extra_users         integer not null default 0 check (extra_users >= 0),
  current_period_end  date not null,
  grace_days          integer not null default 5 check (grace_days between 0 and 60),
  notes               text,
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now()
);

create trigger subscriptions_updated_at before update on public.subscriptions
  for each row execute function public.set_updated_at();

-- Toda organización nueva nace con 14 días de prueba del plan Básico.
create or replace function public.create_org_subscription()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.subscriptions (org_id, plan_code, status, current_period_end)
  values (new.id, 'BASICO', 'TRIAL', current_date + 14)
  on conflict (org_id) do nothing;
  return new;
end;
$$;

create trigger organizations_create_subscription
  after insert on public.organizations
  for each row execute function public.create_org_subscription();

-- Organizaciones existentes: plan Empresa activo por un año.
insert into public.subscriptions (org_id, plan_code, status, current_period_end)
select id, 'EMPRESA', 'ACTIVE', current_date + 365 from public.organizations
on conflict (org_id) do nothing;

-- Estado efectivo: TRIAL | ACTIVE | GRACE | EXPIRED | SUSPENDED | CANCELLED
create or replace function public.org_access_state(p_org_id uuid)
returns text
language sql
stable
security definer
set search_path = public
as $$
  select coalesce((
    select case
      when s.status in ('SUSPENDED', 'CANCELLED') then s.status
      when current_date <= s.current_period_end then s.status
      when s.status = 'ACTIVE' and current_date <= s.current_period_end + s.grace_days then 'GRACE'
      else 'EXPIRED'
    end
    from public.subscriptions s where s.org_id = p_org_id
  ), 'EXPIRED');
$$;

create or replace function public.org_can_write(p_org_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.org_access_state(p_org_id) in ('TRIAL', 'ACTIVE', 'GRACE');
$$;

create or replace function public.org_seat_limit(p_org_id uuid)
returns integer
language sql
stable
security definer
set search_path = public
as $$
  select p.max_users + s.extra_users
    from public.subscriptions s join public.plans p on p.code = s.plan_code
   where s.org_id = p_org_id;
$$;

-- Una organización suspendida o cancelada deja de "existir" para RLS:
-- todas las políticas filtran por current_org_id().
create or replace function public.current_org_id()
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select p.org_id
    from public.profiles p
    join public.subscriptions s on s.org_id = p.org_id
   where p.id = auth.uid() and p.active and s.status not in ('SUSPENDED', 'CANCELLED');
$$;

-- ---------------------------------------------------------------------
-- Modo solo lectura: bloquea escrituras de negocio con el plan vencido.
-- Se aplica con trigger (no con RLS) para cubrir también las funciones
-- SECURITY DEFINER. Las ejecuciones de servidor (auth.uid() nulo) pasan.
-- ---------------------------------------------------------------------
create or replace function public.enforce_org_writable()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org uuid := case when tg_op = 'DELETE' then old.org_id else new.org_id end;
begin
  if auth.uid() is not null and not public.org_can_write(v_org) then
    raise exception 'El plan de su empresa está vencido: el sistema está en modo solo lectura. Regularice el pago para seguir registrando información.';
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end;
$$;

do $$
declare
  t text;
begin
  foreach t in array array[
    'settings', 'service_types', 'production_stages', 'customers', 'customer_contacts', 'materials',
    'quotations', 'quotation_items', 'orders', 'order_items', 'order_production_stages',
    'material_movements', 'payments', 'deliveries', 'attachments'
  ] loop
    execute format(
      'create trigger aa_subscription_guard before insert or update or delete on public.%I
         for each row execute function public.enforce_org_writable()', t);
  end loop;
end;
$$;

drop policy orders_files_insert on storage.objects;
create policy orders_files_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'orders' and public.can_access_order_file(name)
              and public.org_can_write(public.current_org_id()));

-- ---------------------------------------------------------------------
-- Pagos de suscripción (los registra el superadministrador)
-- ---------------------------------------------------------------------
create table public.subscription_payments (
  id            uuid primary key default gen_random_uuid(),
  org_id        uuid not null references public.organizations (id) on delete cascade,
  plan_code     text not null references public.plans (code),
  amount        numeric(10, 2) not null check (amount > 0),
  method        text not null check (method in ('YAPE', 'PLIN', 'TRANSFERENCIA', 'EFECTIVO', 'TARJETA', 'OTRO')),
  reference     text,
  months        integer not null check (months between 1 and 36),
  paid_at       date not null default current_date,
  period_start  date not null,
  period_end    date not null check (period_end >= period_start),
  created_by    uuid default auth.uid() references auth.users (id),
  created_at    timestamptz not null default now()
);
create index subscription_payments_org_idx on public.subscription_payments (org_id, paid_at desc);

-- ---------------------------------------------------------------------
-- Solicitudes de acceso (formulario público)
-- ---------------------------------------------------------------------
create table public.access_requests (
  id             uuid primary key default gen_random_uuid(),
  company_name   text not null check (length(trim(company_name)) between 2 and 120),
  tax_id         text check (tax_id is null or tax_id ~ '^(10|15|17|20)\d{9}$'),
  contact_name   text not null check (length(trim(contact_name)) between 3 and 120),
  email          text not null check (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  phone          text,
  plan_code      text references public.plans (code),
  message        text check (message is null or length(message) <= 1000),
  status         text not null default 'PENDING' check (status in ('PENDING', 'APPROVED', 'REJECTED')),
  org_id         uuid references public.organizations (id) on delete set null,
  reject_reason  text,
  reviewed_by    uuid references auth.users (id),
  reviewed_at    timestamptz,
  created_at     timestamptz not null default now()
);
create unique index access_requests_pending_email on public.access_requests (lower(email)) where status = 'PENDING';

-- ---------------------------------------------------------------------
-- Invitaciones: única vía para crear usuarios (además del primer arranque).
-- inviteUserByEmail crea el usuario en auth al enviar el correo; el trigger
-- handle_new_user consume la invitación y crea el perfil activo.
-- ---------------------------------------------------------------------
create table public.invitations (
  id           uuid primary key default gen_random_uuid(),
  org_id       uuid not null references public.organizations (id) on delete cascade,
  email        text not null check (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  full_name    text,
  role         text not null check (role in ('ADMIN', 'GERENTE', 'VENDEDOR', 'ORFEBRE', 'SUPERVISOR')),
  status       text not null default 'PENDING' check (status in ('PENDING', 'ACCEPTED', 'REVOKED')),
  invited_by   uuid default auth.uid() references auth.users (id),
  created_at   timestamptz not null default now(),
  accepted_at  timestamptz
);
create unique index invitations_pending_email on public.invitations (lower(email)) where status = 'PENDING';
create index invitations_org_idx on public.invitations (org_id, created_at desc);

-- ---------------------------------------------------------------------
-- Límite de usuarios del plan: activos + invitaciones pendientes.
-- ---------------------------------------------------------------------
create or replace function public.org_seats_used(p_org_id uuid, p_exclude_email text default null)
returns integer
language sql
stable
security definer
set search_path = public
as $$
  select (select count(*) from public.profiles
            where org_id = p_org_id and active
              and (p_exclude_email is null or lower(email) <> lower(p_exclude_email)))::integer
       + (select count(*) from public.invitations
            where org_id = p_org_id and status = 'PENDING'
              and (p_exclude_email is null or lower(email) <> lower(p_exclude_email)))::integer;
$$;

create or replace function public.enforce_seat_limit()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_limit integer;
begin
  if new.active and (tg_op = 'INSERT' or not old.active) then
    v_limit := public.org_seat_limit(new.org_id);
    if v_limit is not null and public.org_seats_used(new.org_id, new.email) >= v_limit then
      raise exception 'Se alcanzó el límite de % usuarios activos del plan. Desactive un usuario o mejore el plan.', v_limit;
    end if;
  end if;
  return new;
end;
$$;

create trigger profiles_seat_limit before insert or update of active on public.profiles
  for each row execute function public.enforce_seat_limit();

-- ---------------------------------------------------------------------
-- Alta de usuarios: solo por invitación. Excepción: instalación vacía,
-- donde el primer usuario crea la organización y es superadministrador.
-- ---------------------------------------------------------------------
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_inv     public.invitations%rowtype;
  v_org_id  uuid;
  v_name    text := coalesce(nullif(trim(new.raw_user_meta_data ->> 'full_name'), ''), split_part(new.email, '@', 1));
begin
  select * into v_inv from public.invitations
   where lower(email) = lower(new.email) and status = 'PENDING'
   order by created_at desc limit 1;

  if found then
    insert into public.profiles (id, org_id, full_name, email, role, active)
    values (new.id, v_inv.org_id, coalesce(nullif(trim(v_inv.full_name), ''), v_name), new.email, v_inv.role, true);
    update public.invitations set status = 'ACCEPTED', accepted_at = now() where id = v_inv.id;
    return new;
  end if;

  if not exists (select 1 from public.organizations) then
    insert into public.organizations (name) values ('Mi Orfebrería') returning id into v_org_id;
    insert into public.settings (org_id) values (v_org_id);
    insert into public.profiles (id, org_id, full_name, email, role, active)
    values (new.id, v_org_id, v_name, new.email, 'ADMIN', true);
    insert into public.platform_admins (user_id) values (new.id);
    return new;
  end if;

  raise exception 'El registro es solo por invitación. Solicite acceso desde la página de inicio.';
end;
$$;

-- El superadministrador inicial es el primer ADMIN de la primera organización
-- (el dueño de la instalación). Cambiar con:
--   insert into public.platform_admins (user_id) select id from auth.users where email = '...';
insert into public.platform_admins (user_id)
select p.id from public.profiles p
 where p.role = 'ADMIN' and p.active
   and p.org_id = (select id from public.organizations order by created_at limit 1)
 order by p.created_at limit 1
on conflict do nothing;

-- ---------------------------------------------------------------------
-- RLS de las tablas nuevas
-- ---------------------------------------------------------------------
alter table public.plans                  enable row level security;
alter table public.platform_admins        enable row level security;
alter table public.subscriptions          enable row level security;
alter table public.subscription_payments  enable row level security;
alter table public.access_requests        enable row level security;
alter table public.invitations            enable row level security;

create policy plans_select on public.plans for select to anon, authenticated using (true);
create policy plans_write on public.plans for all to authenticated
  using (public.is_platform_admin()) with check (public.is_platform_admin());

create policy platform_admins_select on public.platform_admins for select to authenticated
  using (user_id = auth.uid() or public.is_platform_admin());

-- La empresa ve su suscripción y sus pagos (solo el ADMIN ve los pagos); escribe solo la plataforma vía RPC.
create policy subscriptions_select on public.subscriptions for select to authenticated
  using (public.is_platform_admin() or org_id = (select org_id from public.profiles where id = auth.uid()));
create policy subscription_payments_select on public.subscription_payments for select to authenticated
  using (public.is_platform_admin() or (org_id = public.current_org_id() and public.has_role('ADMIN')));

create policy access_requests_select on public.access_requests for select to authenticated
  using (public.is_platform_admin());

-- Datos de otras empresas: el superadmin los obtiene solo vía platform_organizations();
-- las tablas de negocio siguen limitadas a su propia organización.
create policy invitations_select on public.invitations for select to authenticated
  using (public.is_platform_admin() or (org_id = public.current_org_id() and public.has_role('ADMIN')));

-- ---------------------------------------------------------------------
-- RPC públicas y de empresa
-- ---------------------------------------------------------------------

-- Formulario público "Solicitar acceso" (anon).
create or replace function public.submit_access_request(
  p_company_name text, p_tax_id text, p_contact_name text, p_email text,
  p_phone text, p_plan_code text, p_message text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_email text := lower(trim(p_email));
begin
  if exists (select 1 from public.profiles where lower(email) = v_email) then
    raise exception 'Ese correo ya tiene una cuenta. Inicie sesión o use «¿Olvidó su contraseña?».';
  end if;
  if exists (select 1 from public.access_requests where lower(email) = v_email and status = 'PENDING') then
    raise exception 'Ya existe una solicitud pendiente con ese correo. Le contactaremos pronto.';
  end if;
  if (select count(*) from public.access_requests where created_at > now() - interval '1 hour') >= 30 then
    raise exception 'Recibimos demasiadas solicitudes. Intente nuevamente en unos minutos.';
  end if;

  insert into public.access_requests (company_name, tax_id, contact_name, email, phone, plan_code, message)
  values (trim(p_company_name), nullif(trim(p_tax_id), ''), trim(p_contact_name), v_email,
          nullif(trim(p_phone), ''), nullif(p_plan_code, ''), nullif(trim(p_message), ''));
end;
$$;

-- Estado del plan de la empresa del usuario (funciona aun suspendida, para mostrar el aviso).
create or replace function public.my_subscription()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'org_id', s.org_id,
    'plan_code', s.plan_code,
    'plan_name', p.name,
    'max_users', p.max_users,
    'extra_users', s.extra_users,
    'seat_limit', p.max_users + s.extra_users,
    'seats_used', public.org_seats_used(s.org_id),
    'status', s.status,
    'state', public.org_access_state(s.org_id),
    'current_period_end', s.current_period_end,
    'grace_end', s.current_period_end + s.grace_days,
    'days_left', s.current_period_end - current_date
  )
    from public.profiles pr
    join public.subscriptions s on s.org_id = pr.org_id
    join public.plans p on p.code = s.plan_code
   where pr.id = auth.uid();
$$;

-- El ADMIN de la empresa invita a un usuario (reserva un cupo del plan).
-- El correo lo envía la Edge Function send-invitation.
create or replace function public.create_invitation(p_email text, p_full_name text, p_role text)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org    uuid := public.current_org_id();
  v_email  text := lower(trim(p_email));
  v_limit  integer;
  v_id     uuid;
begin
  if v_org is null or not public.has_role('ADMIN') then
    raise exception 'Solo un administrador de la empresa puede invitar usuarios.';
  end if;
  if not public.org_can_write(v_org) then
    raise exception 'El plan de su empresa está vencido. Regularice el pago para invitar usuarios.';
  end if;
  if exists (select 1 from public.profiles where lower(email) = v_email) then
    raise exception 'Ese correo ya tiene una cuenta en el sistema.';
  end if;
  update public.invitations set status = 'REVOKED'
   where org_id = v_org and lower(email) = v_email and status = 'PENDING';
  v_limit := public.org_seat_limit(v_org);
  if public.org_seats_used(v_org) >= v_limit then
    raise exception 'Se alcanzó el límite de % usuarios del plan. Desactive un usuario o mejore el plan.', v_limit;
  end if;

  insert into public.invitations (org_id, email, full_name, role)
  values (v_org, v_email, nullif(trim(p_full_name), ''), p_role)
  returning id into v_id;
  return v_id;
end;
$$;

-- Usada por la Edge Function (con el JWT del usuario) para validar el envío.
create or replace function public.invitation_for_sending(p_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select jsonb_build_object('id', i.id, 'email', i.email, 'full_name', i.full_name, 'org_id', i.org_id)
    from public.invitations i
   where i.id = p_id and i.status = 'PENDING'
     and (public.is_platform_admin()
          or (i.org_id = public.current_org_id() and public.has_role('ADMIN')));
$$;

create or replace function public.revoke_invitation(p_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.invitations set status = 'REVOKED'
   where id = p_id and status = 'PENDING'
     and (public.is_platform_admin()
          or (org_id = public.current_org_id() and public.has_role('ADMIN')));
end;
$$;

-- ---------------------------------------------------------------------
-- RPC del superadministrador
-- ---------------------------------------------------------------------
create or replace function public.assert_platform_admin()
returns void
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.is_platform_admin() then
    raise exception 'Solo el administrador de la plataforma puede realizar esta acción.';
  end if;
end;
$$;

-- Aprueba la solicitud: crea la empresa (catálogos y suscripción por trigger),
-- fija plan y días de prueba, e invita al dueño como ADMIN.
create or replace function public.platform_approve_request(p_id uuid, p_plan_code text, p_trial_days integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  r       public.access_requests%rowtype;
  v_org   uuid;
  v_inv   uuid;
begin
  perform public.assert_platform_admin();
  select * into r from public.access_requests where id = p_id for update;
  if not found or r.status <> 'PENDING' then
    raise exception 'La solicitud no existe o ya fue atendida.';
  end if;
  if exists (select 1 from public.profiles where lower(email) = lower(r.email)) then
    raise exception 'El correo % ya tiene una cuenta en el sistema.', r.email;
  end if;
  if p_trial_days not between 0 and 90 then
    raise exception 'Los días de prueba deben estar entre 0 y 90.';
  end if;

  insert into public.organizations (name) values (r.company_name) returning id into v_org;
  insert into public.settings (org_id, company_name, tax_id, phone, email)
  values (v_org, r.company_name, r.tax_id, r.phone, r.email);
  update public.subscriptions
     set plan_code = coalesce(p_plan_code, r.plan_code, 'BASICO'),
         status = 'TRIAL',
         current_period_end = current_date + p_trial_days
   where org_id = v_org;

  update public.invitations set status = 'REVOKED' where lower(email) = lower(r.email) and status = 'PENDING';
  insert into public.invitations (org_id, email, full_name, role)
  values (v_org, lower(r.email), r.contact_name, 'ADMIN') returning id into v_inv;

  update public.access_requests
     set status = 'APPROVED', org_id = v_org, reviewed_by = auth.uid(), reviewed_at = now()
   where id = p_id;

  return jsonb_build_object('org_id', v_org, 'invitation_id', v_inv, 'email', r.email);
end;
$$;

create or replace function public.platform_reject_request(p_id uuid, p_reason text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.assert_platform_admin();
  update public.access_requests
     set status = 'REJECTED', reject_reason = nullif(trim(p_reason), ''), reviewed_by = auth.uid(), reviewed_at = now()
   where id = p_id and status = 'PENDING';
  if not found then
    raise exception 'La solicitud no existe o ya fue atendida.';
  end if;
end;
$$;

-- Invita a un usuario ADMIN a una empresa existente (p. ej. reemplazo del dueño).
create or replace function public.platform_invite_admin(p_org_id uuid, p_email text, p_full_name text)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_email text := lower(trim(p_email));
  v_id    uuid;
begin
  perform public.assert_platform_admin();
  if exists (select 1 from public.profiles where lower(email) = v_email) then
    raise exception 'Ese correo ya tiene una cuenta en el sistema.';
  end if;
  update public.invitations set status = 'REVOKED' where lower(email) = v_email and status = 'PENDING';
  if public.org_seats_used(p_org_id) >= public.org_seat_limit(p_org_id) then
    raise exception 'La empresa no tiene cupos libres. Aumente los usuarios adicionales o cambie de plan.';
  end if;
  insert into public.invitations (org_id, email, full_name, role)
  values (p_org_id, v_email, nullif(trim(p_full_name), ''), 'ADMIN') returning id into v_id;
  return v_id;
end;
$$;

-- Registra un pago y extiende el periodo. Vigente o en gracia: el nuevo periodo
-- continúa al día siguiente del vencimiento (la gracia no es gratis). Prueba o
-- vencida: empieza en la fecha de pago.
create or replace function public.platform_register_payment(
  p_org_id uuid, p_plan_code text, p_amount numeric, p_method text,
  p_months integer, p_paid_at date, p_reference text
)
returns date
language plpgsql
security definer
set search_path = public
as $$
declare
  s        public.subscriptions%rowtype;
  v_start  date;
  v_end    date;
begin
  perform public.assert_platform_admin();
  select * into s from public.subscriptions where org_id = p_org_id for update;
  if not found then
    raise exception 'La empresa no tiene suscripción.';
  end if;

  v_start := coalesce(p_paid_at, current_date);
  if s.status <> 'TRIAL' and v_start <= s.current_period_end + s.grace_days then
    v_start := s.current_period_end + 1;
  end if;
  v_end := (v_start + make_interval(months => p_months))::date - 1;

  insert into public.subscription_payments (org_id, plan_code, amount, method, reference, months, paid_at, period_start, period_end)
  values (p_org_id, p_plan_code, p_amount, p_method, nullif(trim(p_reference), ''), p_months,
          coalesce(p_paid_at, current_date), v_start, v_end);

  update public.subscriptions
     set plan_code = p_plan_code, status = 'ACTIVE', current_period_end = v_end
   where org_id = p_org_id;
  return v_end;
end;
$$;

-- Edición manual: cambio de plan, usuarios extra, extender/ajustar fecha, suspender o reactivar.
create or replace function public.platform_update_subscription(
  p_org_id uuid, p_plan_code text, p_status text, p_extra_users integer,
  p_current_period_end date, p_grace_days integer, p_notes text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.assert_platform_admin();
  update public.subscriptions
     set plan_code = p_plan_code,
         status = p_status,
         extra_users = p_extra_users,
         current_period_end = p_current_period_end,
         grace_days = p_grace_days,
         notes = nullif(trim(p_notes), '')
   where org_id = p_org_id;
  if not found then
    raise exception 'La empresa no tiene suscripción.';
  end if;
end;
$$;

-- Listado de empresas con su situación de plan y uso.
create or replace function public.platform_organizations()
returns table (
  org_id uuid, name text, tax_id text, email text, phone text,
  plan_code text, plan_name text, status text, state text,
  current_period_end date, days_left integer, grace_days integer, extra_users integer, notes text,
  seats_used integer, seat_limit integer, owner_name text, owner_email text,
  last_payment_at date, total_paid numeric, created_at timestamptz
)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  perform public.assert_platform_admin();
  return query
  select o.id, coalesce(st.company_name, o.name), st.tax_id, st.email, st.phone,
         s.plan_code, p.name, s.status, public.org_access_state(o.id),
         s.current_period_end, (s.current_period_end - current_date)::integer, s.grace_days, s.extra_users, s.notes,
         public.org_seats_used(o.id), p.max_users + s.extra_users,
         ow.full_name, ow.email,
         (select max(sp.paid_at) from public.subscription_payments sp where sp.org_id = o.id),
         coalesce((select sum(sp.amount) from public.subscription_payments sp where sp.org_id = o.id), 0),
         o.created_at
    from public.organizations o
    join public.subscriptions s on s.org_id = o.id
    join public.plans p on p.code = s.plan_code
    left join public.settings st on st.org_id = o.id
    left join lateral (
      select pr.full_name, pr.email from public.profiles pr
       where pr.org_id = o.id and pr.role = 'ADMIN' and pr.active
       order by pr.created_at limit 1
    ) ow on true
   order by s.current_period_end;
end;
$$;

-- Resumen de la plataforma: empresas por estado, ingreso mensual recurrente y cobrado.
create or replace function public.platform_overview()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v jsonb;
begin
  perform public.assert_platform_admin();
  with orgs as (
    select s.org_id, public.org_access_state(s.org_id) as state, p.price_month, p.extra_user_price, s.extra_users
      from public.subscriptions s join public.plans p on p.code = s.plan_code
  )
  select jsonb_build_object(
    'total',      (select count(*) from orgs),
    'active',     (select count(*) from orgs where state = 'ACTIVE'),
    'trial',      (select count(*) from orgs where state = 'TRIAL'),
    'grace',      (select count(*) from orgs where state = 'GRACE'),
    'expired',    (select count(*) from orgs where state = 'EXPIRED'),
    'suspended',  (select count(*) from orgs where state in ('SUSPENDED', 'CANCELLED')),
    'pending_requests', (select count(*) from public.access_requests where status = 'PENDING'),
    'expiring_7_days',  (select count(*) from public.subscriptions s
                          where s.status in ('ACTIVE', 'TRIAL') and s.current_period_end between current_date and current_date + 7),
    'mrr', (select coalesce(sum(price_month + coalesce(extra_user_price, 0) * extra_users), 0)
              from orgs where state in ('ACTIVE', 'GRACE')),
    'collected_month', (select coalesce(sum(amount), 0) from public.subscription_payments
                         where date_trunc('month', paid_at) = date_trunc('month', current_date)),
    'revenue_by_month', (
      select coalesce(jsonb_agg(jsonb_build_object('month', to_char(m, 'YYYY-MM'), 'amount', coalesce(t.amount, 0)) order by m), '[]'::jsonb)
        from generate_series(date_trunc('month', current_date) - interval '11 months', date_trunc('month', current_date), interval '1 month') m
        left join (select date_trunc('month', paid_at) as month, sum(amount) as amount
                     from public.subscription_payments group by 1) t on t.month = m
    )
  ) into v;
  return v;
end;
$$;

-- Avisos por correo del día (Edge Function subscription-reminders, con service_role):
-- 7, 3, 1 y 0 días antes del vencimiento, al entrar en gracia y al vencer.
create or replace function public.subscription_reminders_due()
returns table (
  org_id uuid, company_name text, plan_name text, status text, state text,
  current_period_end date, days_left integer, grace_end date, admin_emails text[]
)
language sql
stable
security definer
set search_path = public
as $$
  select s.org_id, coalesce(st.company_name, o.name), p.name, s.status, public.org_access_state(s.org_id),
         s.current_period_end, (s.current_period_end - current_date)::integer, s.current_period_end + s.grace_days,
         array(select pr.email from public.profiles pr where pr.org_id = s.org_id and pr.role = 'ADMIN' and pr.active)
    from public.subscriptions s
    join public.organizations o on o.id = s.org_id
    join public.plans p on p.code = s.plan_code
    left join public.settings st on st.org_id = s.org_id
   where s.status in ('TRIAL', 'ACTIVE')
     and (
       (s.current_period_end - current_date) in (7, 3, 1, 0)
       or current_date = s.current_period_end + 1
       or (s.status = 'ACTIVE' and s.grace_days > 0 and current_date = s.current_period_end + s.grace_days + 1)
     );
$$;

-- ---------------------------------------------------------------------
-- Permisos de ejecución
-- ---------------------------------------------------------------------
revoke execute on function public.subscription_reminders_due() from public, anon, authenticated;
grant execute on function public.subscription_reminders_due() to service_role;

revoke execute on function public.submit_access_request(text, text, text, text, text, text, text) from public;
grant execute on function public.submit_access_request(text, text, text, text, text, text, text) to anon, authenticated;

revoke execute on function public.is_platform_admin() from public, anon;
revoke execute on function public.assert_platform_admin() from public, anon;
revoke execute on function public.org_access_state(uuid) from public, anon;
revoke execute on function public.org_can_write(uuid) from public, anon;
revoke execute on function public.org_seat_limit(uuid) from public, anon;
revoke execute on function public.org_seats_used(uuid, text) from public, anon;
grant execute on function public.is_platform_admin() to authenticated;
grant execute on function public.assert_platform_admin() to authenticated;
grant execute on function public.org_access_state(uuid) to authenticated;
grant execute on function public.org_can_write(uuid) to authenticated;
grant execute on function public.org_seat_limit(uuid) to authenticated;
grant execute on function public.org_seats_used(uuid, text) to authenticated;

revoke execute on function public.my_subscription() from public, anon;
revoke execute on function public.create_invitation(text, text, text) from public, anon;
revoke execute on function public.invitation_for_sending(uuid) from public, anon;
revoke execute on function public.revoke_invitation(uuid) from public, anon;
revoke execute on function public.platform_approve_request(uuid, text, integer) from public, anon;
revoke execute on function public.platform_reject_request(uuid, text) from public, anon;
revoke execute on function public.platform_invite_admin(uuid, text, text) from public, anon;
revoke execute on function public.platform_register_payment(uuid, text, numeric, text, integer, date, text) from public, anon;
revoke execute on function public.platform_update_subscription(uuid, text, text, integer, date, integer, text) from public, anon;
revoke execute on function public.platform_organizations() from public, anon;
revoke execute on function public.platform_overview() from public, anon;
grant execute on function public.my_subscription() to authenticated;
grant execute on function public.create_invitation(text, text, text) to authenticated;
grant execute on function public.invitation_for_sending(uuid) to authenticated;
grant execute on function public.revoke_invitation(uuid) to authenticated;
grant execute on function public.platform_approve_request(uuid, text, integer) to authenticated;
grant execute on function public.platform_reject_request(uuid, text) to authenticated;
grant execute on function public.platform_invite_admin(uuid, text, text) to authenticated;
grant execute on function public.platform_register_payment(uuid, text, numeric, text, integer, date, text) to authenticated;
grant execute on function public.platform_update_subscription(uuid, text, text, integer, date, integer, text) to authenticated;
grant execute on function public.platform_organizations() to authenticated;
grant execute on function public.platform_overview() to authenticated;

-- >>> 0010_reports.sql
-- =====================================================================
-- 0010 — Reportes gerenciales (ADMIN y GERENTE)
-- Funciones de solo lectura con SECURITY INVOKER: el aislamiento por
-- empresa lo sigue aplicando RLS. Cada función valida además el rol.
-- =====================================================================

create or replace function public.assert_report_access()
returns void
language plpgsql
stable
set search_path = public
as $$
begin
  if not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede consultar reportes.' using errcode = '42501';
  end if;
end;
$$;

-- ---------------------------------------------------------------------
-- 1. Ventas por periodo (fecha de creación del pedido; excluye cancelados)
-- ---------------------------------------------------------------------
create or replace function public.report_sales(
  p_from date,
  p_to date,
  p_service_type_id uuid default null,
  p_customer_id uuid default null,
  p_assigned_to uuid default null
)
returns table (
  id uuid, number text, order_date date, customer_name text, service_name text, title text,
  assignee_name text, status text, subtotal numeric, discount_total numeric, tax_amount numeric,
  total numeric, amount_paid numeric, balance numeric
)
language plpgsql
stable
set search_path = public
as $$
#variable_conflict use_column
begin
  perform public.assert_report_access();
  return query
    select o.id, o.number, o.created_at::date, c.full_name, st.name, o.title,
           pr.full_name, o.status, o.subtotal, o.discount_total, o.tax_amount,
           o.total, o.amount_paid, o.balance
      from public.orders o
      join public.customers c on c.id = o.customer_id
      join public.service_types st on st.id = o.service_type_id
      left join public.profiles pr on pr.id = o.assigned_to
     where o.status <> 'CANCELADO'
       and o.created_at::date between p_from and p_to
       and (p_service_type_id is null or o.service_type_id = p_service_type_id)
       and (p_customer_id is null or o.customer_id = p_customer_id)
       and (p_assigned_to is null or o.assigned_to = p_assigned_to)
     order by o.created_at;
end;
$$;

-- ---------------------------------------------------------------------
-- 2. Cuentas por cobrar con antigüedad
-- La deuda se cuenta desde la entrega real; si no se entregó, desde la
-- fecha de entrega comprometida; si no tiene, desde la creación.
-- ---------------------------------------------------------------------
create or replace function public.report_receivables(p_customer_id uuid default null)
returns table (
  id uuid, number text, customer_name text, customer_phone text, title text, status text,
  due_date date, delivered_at timestamptz, reference_date date, total numeric, amount_paid numeric,
  balance numeric, days_old integer, bucket text
)
language plpgsql
stable
set search_path = public
as $$
#variable_conflict use_column
begin
  perform public.assert_report_access();
  return query
    select x.id, x.number, x.customer_name, x.customer_phone, x.title, x.status, x.due_date, x.delivered_at,
           x.reference_date, x.total, x.amount_paid, x.balance, x.days_old,
           case when x.days_old < 0 then 'POR_VENCER'
                when x.days_old <= 30 then '0_30'
                when x.days_old <= 60 then '31_60'
                when x.days_old <= 90 then '61_90'
                else 'MAS_90' end
      from (
        select o.id, o.number, c.full_name as customer_name, coalesce(c.whatsapp, c.phone) as customer_phone,
               o.title, o.status, o.due_date, o.delivered_at,
               coalesce(o.delivered_at::date, o.due_date, o.created_at::date) as reference_date,
               o.total, o.amount_paid, o.balance,
               (current_date - coalesce(o.delivered_at::date, o.due_date, o.created_at::date))::integer as days_old
          from public.orders o
          join public.customers c on c.id = o.customer_id
         where o.status <> 'CANCELADO'
           and o.balance > 0
           and (p_customer_id is null or o.customer_id = p_customer_id)
      ) x
     order by x.days_old desc;
end;
$$;

-- ---------------------------------------------------------------------
-- 3. Cobranza / caja
-- ---------------------------------------------------------------------
create or replace function public.report_collections(
  p_from date,
  p_to date,
  p_method text default null,
  p_include_voided boolean default false
)
returns table (
  id uuid, payment_date date, order_id uuid, order_number text, customer_name text, method text,
  reference text, is_advance boolean, amount numeric, voided boolean, void_reason text,
  voided_by_name text, created_by_name text
)
language plpgsql
stable
set search_path = public
as $$
#variable_conflict use_column
begin
  perform public.assert_report_access();
  return query
    select p.id, p.payment_date, o.id, o.number, c.full_name, p.method, p.reference, p.is_advance,
           p.amount, p.voided, p.void_reason, vb.full_name, cb.full_name
      from public.payments p
      join public.orders o on o.id = p.order_id
      join public.customers c on c.id = o.customer_id
      left join public.profiles vb on vb.id = p.voided_by
      left join public.profiles cb on cb.id = p.created_by
     where p.payment_date between p_from and p_to
       and (p_method is null or p.method = p_method)
       and (p_include_voided or not p.voided)
     order by p.payment_date, p.created_at;
end;
$$;

-- ---------------------------------------------------------------------
-- 4. Pedidos atrasados y por entregar (activos con entrega hasta hoy + N días)
-- ---------------------------------------------------------------------
create or replace function public.report_order_deadlines(
  p_days_ahead integer default 7,
  p_assigned_to uuid default null
)
returns table (
  id uuid, number text, customer_name text, customer_phone text, title text, status text,
  priority text, current_stage_name text, progress integer, assignee_name text, due_date date,
  days_left integer, balance numeric
)
language plpgsql
stable
set search_path = public
as $$
#variable_conflict use_column
begin
  perform public.assert_report_access();
  return query
    select o.id, o.number, c.full_name, coalesce(c.whatsapp, c.phone), o.title, o.status, o.priority,
           o.current_stage_name, o.progress, pr.full_name, o.due_date,
           (o.due_date - current_date)::integer, o.balance
      from public.orders o
      join public.customers c on c.id = o.customer_id
      left join public.profiles pr on pr.id = o.assigned_to
     where o.status not in ('ENTREGADO', 'CERRADO', 'CANCELADO')
       and o.due_date is not null
       and o.due_date <= current_date + greatest(coalesce(p_days_ahead, 7), 0)
       and (p_assigned_to is null or o.assigned_to = p_assigned_to)
     order by o.due_date,
              case o.priority when 'URGENTE' then 1 when 'ALTA' then 2 when 'MEDIA' then 3 else 4 end;
end;
$$;

-- ---------------------------------------------------------------------
-- 5. Stock valorizado
-- ---------------------------------------------------------------------
create or replace function public.report_stock(p_type text default null, p_include_inactive boolean default false)
returns table (
  id uuid, name text, type text, purity text, unit text, stock numeric, min_stock numeric,
  reference_cost numeric, stock_value numeric, below_min boolean, active boolean
)
language plpgsql
stable
set search_path = public
as $$
#variable_conflict use_column
begin
  perform public.assert_report_access();
  return query
    select m.id, m.name, m.type, m.purity, m.unit, m.stock, m.min_stock, m.reference_cost,
           round(m.stock * m.reference_cost, 2), (m.active and m.stock <= m.min_stock), m.active
      from public.materials m
     where (p_type is null or m.type = p_type)
       and (p_include_inactive or m.active)
     order by m.type, m.name;
end;
$$;

-- ---------------------------------------------------------------------
-- 6. Material de clientes en custodia (saldo pendiente por pedido)
-- ---------------------------------------------------------------------
create or replace function public.report_client_custody(p_customer_id uuid default null)
returns table (
  order_id uuid, order_number text, order_status text, customer_name text, customer_phone text,
  material_name text, purity text, unit text, received numeric, used numeric, returned numeric,
  balance numeric, last_movement date
)
language plpgsql
stable
set search_path = public
as $$
#variable_conflict use_column
begin
  perform public.assert_report_access();
  return query
    select o.id, o.number, o.status, c.full_name, coalesce(c.whatsapp, c.phone),
           ocm.material_name, ocm.purity, ocm.unit, coalesce(ocm.received, 0), ocm.used, ocm.returned,
           ocm.balance,
           (select max(mm.movement_date) from public.material_movements mm
             where mm.order_id = ocm.order_id and mm.material_id = ocm.material_id and mm.ownership = 'CLIENTE')
      from public.order_client_materials ocm
      join public.orders o on o.id = ocm.order_id
      join public.customers c on c.id = o.customer_id
     where ocm.balance <> 0
       and (p_customer_id is null or o.customer_id = p_customer_id)
     order by c.full_name, o.number, ocm.material_name;
end;
$$;

-- ---------------------------------------------------------------------
-- Permisos
-- ---------------------------------------------------------------------
revoke execute on function public.assert_report_access() from public, anon;
revoke execute on function public.report_sales(date, date, uuid, uuid, uuid) from public, anon;
revoke execute on function public.report_receivables(uuid) from public, anon;
revoke execute on function public.report_collections(date, date, text, boolean) from public, anon;
revoke execute on function public.report_order_deadlines(integer, uuid) from public, anon;
revoke execute on function public.report_stock(text, boolean) from public, anon;
revoke execute on function public.report_client_custody(uuid) from public, anon;
grant execute on function public.assert_report_access() to authenticated;
grant execute on function public.report_sales(date, date, uuid, uuid, uuid) to authenticated;
grant execute on function public.report_receivables(uuid) to authenticated;
grant execute on function public.report_collections(date, date, text, boolean) to authenticated;
grant execute on function public.report_order_deadlines(integer, uuid) to authenticated;
grant execute on function public.report_stock(text, boolean) to authenticated;
grant execute on function public.report_client_custody(uuid) to authenticated;

-- >>> 0011_branches.sql
-- =====================================================================
-- 0011_branches.sql
-- Sucursales por empresa:
--   * Tabla branches; cada empresa tiene una sucursal principal (se crea
--     sola al crear la organización). Los datos existentes pasan a ella.
--   * Cotizaciones, pedidos, pagos, entregas y movimientos de material
--     llevan branch_id. Ítems, etapas, historial y adjuntos lo heredan
--     del pedido/cotización.
--   * Stock por sucursal (material_stock) y traslados entre sucursales.
--     materials.stock queda como total consolidado de la empresa.
--   * Visibilidad: ADMIN y GERENTE ven todas las sucursales; VENDEDOR y
--     SUPERVISOR solo las asignadas (user_branches); ORFEBRE sigue viendo
--     solo sus pedidos asignados, de cualquier sucursal.
--   * Límite de sucursales por plan (plans.max_branches, null = ilimitado).
--   * La numeración (COT/PED/ENT) sigue siendo única por empresa.
-- Clientes, catálogo de materiales, servicios y etapas siguen compartidos.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Límite de sucursales por plan
-- ---------------------------------------------------------------------
alter table public.plans
  add column max_branches integer check (max_branches is null or max_branches > 0);

update public.plans set max_branches = 1 where code = 'BASICO';
update public.plans set max_branches = 3 where code = 'TALLER';
update public.plans set max_branches = null where code = 'EMPRESA';

-- ---------------------------------------------------------------------
-- Sucursales
-- ---------------------------------------------------------------------
create table public.branches (
  id          uuid primary key default gen_random_uuid(),
  org_id      uuid not null default public.current_org_id() references public.organizations (id) on delete cascade,
  code        text not null check (code ~ '^[A-Z0-9]{2,6}$'),     -- abreviatura: LIM, AQP, MIRA...
  name        text not null check (length(trim(name)) > 0),
  address     text,
  phone       text,
  is_main     boolean not null default false,
  active      boolean not null default true,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  unique (org_id, code),
  unique (org_id, name)
);
create index branches_org_idx on public.branches (org_id, active);
-- Regla: una sola sucursal principal por empresa
create unique index branches_one_main_uidx on public.branches (org_id) where is_main;

create trigger branches_updated_at before update on public.branches
  for each row execute function public.set_updated_at();

-- Sucursal principal para las empresas existentes (los datos actuales pasan a ella)
insert into public.branches (org_id, code, name, address, phone, is_main)
select o.id, 'PRI', 'Principal', s.address, s.phone, true
  from public.organizations o
  left join public.settings s on s.org_id = o.id;

-- Sucursal preferida del usuario (la usa la app como valor por defecto)
alter table public.profiles
  add column default_branch_id uuid references public.branches (id) on delete set null;

-- Sucursales asignadas a cada usuario. ADMIN y GERENTE ven todas sin asignación.
create table public.user_branches (
  org_id      uuid not null references public.organizations (id) on delete cascade,
  user_id     uuid not null references public.profiles (id) on delete cascade,
  branch_id   uuid not null references public.branches (id) on delete cascade,
  created_at  timestamptz not null default now(),
  primary key (user_id, branch_id)
);
create index user_branches_branch_idx on public.user_branches (branch_id);

-- Usuarios existentes: asignados a la sucursal principal de su empresa
insert into public.user_branches (org_id, user_id, branch_id)
select p.org_id, p.id, b.id
  from public.profiles p
  join public.branches b on b.org_id = p.org_id and b.is_main;

-- Sucursales con las que nace el usuario invitado (null = la principal)
alter table public.invitations add column branch_ids uuid[];

-- ---------------------------------------------------------------------
-- Funciones de acceso por sucursal (SECURITY DEFINER para evitar recursión RLS)
-- ---------------------------------------------------------------------

-- Sucursales visibles para el usuario actual (incluye inactivas, por el histórico).
-- En políticas usar `branch_id in (select public.current_branch_ids())`
-- para que se evalúe una sola vez por consulta.
create or replace function public.current_branch_ids()
returns setof uuid
language sql
stable
security definer
set search_path = public
as $$
  select b.id
    from public.branches b
   where b.org_id = public.current_org_id()
     and (public.has_role('ADMIN', 'GERENTE')
          or exists (select 1 from public.user_branches ub
                      where ub.user_id = auth.uid() and ub.branch_id = b.id));
$$;

create or replace function public.has_branch_access(p_branch_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from public.current_branch_ids() x where x = p_branch_id);
$$;

create or replace function public.main_branch_id(p_org_id uuid)
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select id from public.branches where org_id = p_org_id and is_main;
$$;

-- Sucursal por defecto para un registro nuevo: la preferida del usuario,
-- luego la primera asignada y, por último, la principal de la empresa.
create or replace function public.default_branch_id(p_org_id uuid)
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(
    (select b.id from public.profiles p
       join public.branches b on b.id = p.default_branch_id
      where p.id = auth.uid() and b.org_id = p_org_id and b.active),
    (select b.id from public.user_branches ub
       join public.branches b on b.id = ub.branch_id
      where ub.user_id = auth.uid() and b.org_id = p_org_id and b.active
      order by b.is_main desc, b.name limit 1),
    public.main_branch_id(p_org_id)
  );
$$;

create or replace function public.org_branch_limit(p_org_id uuid)
returns integer
language sql
stable
security definer
set search_path = public
as $$
  select p.max_branches
    from public.subscriptions s join public.plans p on p.code = s.plan_code
   where s.org_id = p_org_id;
$$;

create or replace function public.org_branches_used(p_org_id uuid)
returns integer
language sql
stable
security definer
set search_path = public
as $$
  select count(*)::integer from public.branches where org_id = p_org_id and active;
$$;

-- ---------------------------------------------------------------------
-- Reglas de sucursales
-- ---------------------------------------------------------------------
create or replace function public.branches_before_write()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_main_change boolean := coalesce(current_setting('app.branch_main_change', true), '') = 'on';
  v_limit integer;
begin
  new.code := upper(trim(new.code));
  new.name := trim(new.name);

  if tg_op = 'INSERT' then
    -- La primera sucursal de la empresa es la principal; las demás nunca nacen como principal.
    new.is_main := not exists (select 1 from public.branches where org_id = new.org_id and is_main);
  else
    if new.org_id <> old.org_id then
      raise exception 'Una sucursal no puede cambiar de empresa.';
    end if;
    if new.is_main is distinct from old.is_main and not v_main_change then
      raise exception 'Para cambiar la sucursal principal use la opción «Marcar como principal».';
    end if;
  end if;

  if new.is_main and not new.active then
    raise exception 'La sucursal principal no se puede desactivar.';
  end if;

  if tg_op = 'UPDATE' and old.active and not new.active then
    if exists (select 1 from public.material_stock where branch_id = new.id and stock > 0) then
      raise exception 'La sucursal % todavía tiene stock de materiales. Trasládelo antes de desactivarla.', new.name;
    end if;
    if exists (select 1 from public.orders where branch_id = new.id
                 and status not in ('ENTREGADO', 'CERRADO', 'CANCELADO')) then
      raise exception 'La sucursal % tiene pedidos en curso. Termínelos o muévalos antes de desactivarla.', new.name;
    end if;
  end if;

  -- Límite del plan: sucursales activas
  if new.active and (tg_op = 'INSERT' or not old.active) then
    v_limit := public.org_branch_limit(new.org_id);
    if v_limit is not null and public.org_branches_used(new.org_id) >= v_limit then
      raise exception 'Su plan permite % sucursal(es) activa(s). Desactive una o mejore el plan.', v_limit;
    end if;
  end if;
  return new;
end;
$$;

-- El orden alfabético hace que corra después de aa_subscription_guard
create trigger branches_before_write before insert or update on public.branches
  for each row execute function public.branches_before_write();

-- Toda organización nueva nace con su sucursal principal. El nombre del
-- trigger es posterior a organizations_create_subscription a propósito:
-- la suscripción debe existir antes para el control de plan.
create or replace function public.create_org_main_branch()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.branches (org_id, code, name, is_main)
  values (new.id, 'PRI', 'Principal', true);
  return new;
end;
$$;

create trigger organizations_main_branch
  after insert on public.organizations
  for each row execute function public.create_org_main_branch();

-- ---------------------------------------------------------------------
-- Stock por sucursal. materials.stock = suma de todas las sucursales.
-- Solo lo escriben los triggers de movimientos (sin políticas de escritura).
-- ---------------------------------------------------------------------
create table public.material_stock (
  org_id       uuid not null references public.organizations (id) on delete cascade,
  material_id  uuid not null references public.materials (id) on delete cascade,
  branch_id    uuid not null references public.branches (id),
  stock        numeric(14, 3) not null default 0 check (stock >= 0),
  min_stock    numeric(14, 3) not null default 0 check (min_stock >= 0),
  updated_at   timestamptz not null default now(),
  primary key (material_id, branch_id)
);
create index material_stock_branch_idx on public.material_stock (branch_id);

-- El stock actual y el mínimo pasan a la sucursal principal
insert into public.material_stock (org_id, material_id, branch_id, stock, min_stock)
select m.org_id, m.id, b.id, m.stock, m.min_stock
  from public.materials m
  join public.branches b on b.org_id = m.org_id and b.is_main;

-- ---------------------------------------------------------------------
-- branch_id en documentos y movimientos. Los registros existentes pasan
-- a la sucursal principal (triggers desactivados para no tocar updated_at
-- ni la auditoría).
-- ---------------------------------------------------------------------
do $$
declare
  t text;
begin
  foreach t in array array['quotations', 'orders', 'payments', 'deliveries', 'material_movements'] loop
    execute format('alter table public.%I add column branch_id uuid references public.branches (id)', t);
    execute format('alter table public.%I disable trigger user', t);
    execute format(
      'update public.%I x set branch_id = b.id from public.branches b where b.org_id = x.org_id and b.is_main', t);
    execute format('alter table public.%I enable trigger user', t);
    execute format('alter table public.%I alter column branch_id set not null', t);
  end loop;
end;
$$;

create index quotations_branch_idx on public.quotations (branch_id, status);
create index orders_branch_idx on public.orders (branch_id, status);
create index payments_branch_date_idx on public.payments (branch_id, payment_date);
create index deliveries_branch_idx on public.deliveries (branch_id, status, scheduled_date);
create index mm_branch_idx on public.material_movements (branch_id, movement_date desc);

-- Traslados: dos movimientos enlazados por transfer_id (salida en origen, entrada en destino)
alter table public.material_movements drop constraint material_movements_movement_type_check;
alter table public.material_movements
  add constraint material_movements_movement_type_check check (movement_type in (
    'ENTRADA', 'SALIDA', 'AJUSTE', 'CONSUMO', 'DEVOLUCION', 'TRASLADO_SALIDA', 'TRASLADO_ENTRADA'));

alter table public.material_movements
  add column transfer_id uuid,
  add column counterpart_branch_id uuid references public.branches (id),
  add constraint mm_transfer_fields check (
    (movement_type in ('TRASLADO_SALIDA', 'TRASLADO_ENTRADA'))
      = (transfer_id is not null and counterpart_branch_id is not null)),
  add constraint mm_transfer_company check (
    movement_type not in ('TRASLADO_SALIDA', 'TRASLADO_ENTRADA') or (ownership = 'EMPRESA' and order_id is null)),
  add constraint mm_transfer_branches check (counterpart_branch_id is null or counterpart_branch_id <> branch_id);
create index mm_transfer_idx on public.material_movements (transfer_id) where transfer_id is not null;

-- ---------------------------------------------------------------------
-- Asignación y validación de la sucursal en cada registro.
--   * Sin branch_id: pagos, entregas y movimientos de un pedido toman la
--     sucursal del pedido; un pedido convertido, la de su cotización; el
--     resto, la sucursal por defecto del usuario.
--   * Una sucursal elegida a mano debe estar activa y ser accesible.
-- Nombre "ab_" para correr después de aa_subscription_guard y antes de
-- las reglas de cada tabla (que ya necesitan branch_id).
-- ---------------------------------------------------------------------
create or replace function public.assign_branch()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row       jsonb := to_jsonb(new);
  v_order_id  uuid;
  v_derived   uuid;
  v_inherited boolean;
  v_branch    public.branches%rowtype;
begin
  if tg_op = 'UPDATE' and new.branch_id is not distinct from old.branch_id then
    return new;
  end if;

  if tg_op = 'INSERT' then
    if tg_table_name in ('payments', 'deliveries', 'material_movements') then
      v_order_id := (v_row ->> 'order_id')::uuid;
      if v_order_id is not null then
        select branch_id into v_derived from public.orders where id = v_order_id;
      end if;
    elsif tg_table_name = 'orders' and v_row ->> 'quotation_id' is not null then
      select branch_id into v_derived from public.quotations where id = (v_row ->> 'quotation_id')::uuid;
    end if;
    v_derived := coalesce(v_derived, public.default_branch_id(new.org_id));
    new.branch_id := coalesce(new.branch_id, v_derived);
  end if;

  -- Lo heredado del pedido no se revalida: el acceso al pedido ya lo controla RLS.
  v_inherited := v_order_id is not null and new.branch_id is not distinct from v_derived;

  select * into v_branch from public.branches where id = new.branch_id;
  if not found or v_branch.org_id <> new.org_id then
    raise exception 'La sucursal indicada no pertenece a la empresa.';
  end if;
  if not v_branch.active and not v_inherited then
    raise exception 'La sucursal % está inactiva.', v_branch.name;
  end if;
  if auth.uid() is not null
     and not v_inherited
     and coalesce(current_setting('app.material_transfer', true), '') <> 'on'
     and not public.has_branch_access(new.branch_id) then
    raise exception 'No tiene acceso a la sucursal %.', v_branch.name;
  end if;
  return new;
end;
$$;

do $$
declare
  t text;
begin
  foreach t in array array['quotations', 'orders', 'payments', 'deliveries', 'material_movements'] loop
    execute format(
      'create trigger ab_assign_branch before insert or update of branch_id on public.%I
         for each row execute function public.assign_branch()', t);
  end loop;
end;
$$;

create trigger aa_subscription_guard before insert or update or delete on public.branches
  for each row execute function public.enforce_org_writable();
create trigger aa_subscription_guard before insert or update or delete on public.user_branches
  for each row execute function public.enforce_org_writable();

-- ---------------------------------------------------------------------
-- Movimientos de material: el stock se lleva por sucursal y el total
-- consolidado se mantiene en materials.stock.
-- ---------------------------------------------------------------------
create or replace function public.material_movements_before_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_delta          numeric;
  v_stock          numeric;
  v_branch_stock   numeric;
  v_branch_name    text;
  v_name           text;
  v_unit           text;
  v_client_balance numeric;
begin
  if new.order_id is not null then
    perform public.assert_order_editable(new.order_id);
  end if;

  if new.movement_type in ('TRASLADO_SALIDA', 'TRASLADO_ENTRADA')
     and coalesce(current_setting('app.material_transfer', true), '') <> 'on' then
    raise exception 'Los traslados entre sucursales solo se registran con la opción «Trasladar».';
  end if;

  -- Bloquear el material serializa los movimientos de todas sus sucursales
  select stock, name, unit into v_stock, v_name, v_unit
    from public.materials where id = new.material_id for update;

  if new.ownership = 'EMPRESA' then
    v_delta := case new.movement_type
      when 'ENTRADA' then new.quantity
      when 'DEVOLUCION' then new.quantity
      when 'AJUSTE' then new.quantity
      when 'TRASLADO_ENTRADA' then new.quantity
      else -new.quantity end;

    select stock into v_branch_stock
      from public.material_stock where material_id = new.material_id and branch_id = new.branch_id;
    v_branch_stock := coalesce(v_branch_stock, 0);

    if v_branch_stock + v_delta < 0 then
      select name into v_branch_name from public.branches where id = new.branch_id;
      raise exception 'Stock insuficiente de % en %: disponible % %, requerido % %.',
        v_name, v_branch_name, trim(to_char(v_branch_stock, 'FM999G990D000')), v_unit,
        trim(to_char(abs(v_delta), 'FM999G990D000')), v_unit;
    end if;

    insert into public.material_stock (org_id, material_id, branch_id, stock)
    values (new.org_id, new.material_id, new.branch_id, v_branch_stock + v_delta)
    on conflict (material_id, branch_id)
    do update set stock = excluded.stock, updated_at = now();

    perform set_config('app.stock_update', 'on', true);
    update public.materials set stock = v_stock + v_delta where id = new.material_id;
    perform set_config('app.stock_update', 'off', true);
    new.stock_after := v_branch_stock + v_delta;      -- saldo de la sucursal
  else
    if new.movement_type in ('CONSUMO', 'DEVOLUCION') then
      select coalesce(balance, 0) into v_client_balance
        from public.order_client_materials
       where order_id = new.order_id and material_id = new.material_id;
      if coalesce(v_client_balance, 0) < new.quantity then
        raise exception 'El saldo de % entregado por el cliente es % %; no alcanza para %.',
          v_name, trim(to_char(coalesce(v_client_balance, 0), 'FM999G990D000')), v_unit,
          trim(to_char(new.quantity, 'FM999G990D000'));
      end if;
    end if;
  end if;
  return new;
end;
$$;

-- ---------------------------------------------------------------------
-- RPC de sucursales
-- ---------------------------------------------------------------------

-- Traslado de material de la empresa entre sucursales (salida + entrada en una transacción).
create or replace function public.transfer_material(
  p_material_id uuid,
  p_from_branch_id uuid,
  p_to_branch_id uuid,
  p_quantity numeric,
  p_notes text default null)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org       uuid := public.current_org_id();
  v_transfer  uuid := gen_random_uuid();
  v_notes     text := nullif(trim(p_notes), '');
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE', 'SUPERVISOR') then
    raise exception 'No tiene permisos para trasladar materiales.';
  end if;
  if coalesce(p_quantity, 0) <= 0 then
    raise exception 'La cantidad a trasladar debe ser mayor que cero.';
  end if;
  if p_from_branch_id = p_to_branch_id then
    raise exception 'La sucursal de origen y la de destino deben ser distintas.';
  end if;
  if not exists (select 1 from public.materials where id = p_material_id and org_id = v_org) then
    raise exception 'Material no encontrado.';
  end if;
  if not public.has_branch_access(p_from_branch_id) then
    raise exception 'No tiene acceso a la sucursal de origen.';
  end if;
  if not exists (select 1 from public.branches where id = p_to_branch_id and org_id = v_org and active) then
    raise exception 'La sucursal de destino no existe o está inactiva.';
  end if;

  perform set_config('app.material_transfer', 'on', true);
  insert into public.material_movements (org_id, material_id, branch_id, movement_type, ownership, quantity,
                                         notes, transfer_id, counterpart_branch_id)
  values (v_org, p_material_id, p_from_branch_id, 'TRASLADO_SALIDA', 'EMPRESA', p_quantity,
          v_notes, v_transfer, p_to_branch_id),
         (v_org, p_material_id, p_to_branch_id, 'TRASLADO_ENTRADA', 'EMPRESA', p_quantity,
          v_notes, v_transfer, p_from_branch_id);
  perform set_config('app.material_transfer', 'off', true);
  return v_transfer;
end;
$$;

-- Stock mínimo de un material en una sucursal (alertas por sucursal).
create or replace function public.set_branch_min_stock(p_material_id uuid, p_branch_id uuid, p_min_stock numeric)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org uuid := public.current_org_id();
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede configurar el stock mínimo.';
  end if;
  if not public.org_can_write(v_org) then
    raise exception 'El plan de su empresa está vencido: el sistema está en modo solo lectura.';
  end if;
  if coalesce(p_min_stock, -1) < 0 then
    raise exception 'El stock mínimo no puede ser negativo.';
  end if;
  if not exists (select 1 from public.materials where id = p_material_id and org_id = v_org)
     or not exists (select 1 from public.branches where id = p_branch_id and org_id = v_org) then
    raise exception 'Material o sucursal no encontrados.';
  end if;

  insert into public.material_stock (org_id, material_id, branch_id, min_stock)
  values (v_org, p_material_id, p_branch_id, p_min_stock)
  on conflict (material_id, branch_id)
  do update set min_stock = excluded.min_stock, updated_at = now();
end;
$$;

-- El ADMIN define las sucursales de un usuario (reemplaza la lista completa).
create or replace function public.set_user_branches(p_user_id uuid, p_branch_ids uuid[])
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org uuid := public.current_org_id();
  v_ids uuid[] := coalesce(p_branch_ids, array[]::uuid[]);
begin
  if v_org is null or not public.has_role('ADMIN') then
    raise exception 'Solo un administrador puede asignar sucursales.';
  end if;
  if not exists (select 1 from public.profiles where id = p_user_id and org_id = v_org) then
    raise exception 'Usuario no encontrado.';
  end if;
  if exists (select 1 from unnest(v_ids) x
              where not exists (select 1 from public.branches b where b.id = x and b.org_id = v_org)) then
    raise exception 'Una de las sucursales indicadas no pertenece a la empresa.';
  end if;

  delete from public.user_branches where user_id = p_user_id and not (branch_id = any (v_ids));
  insert into public.user_branches (org_id, user_id, branch_id)
  select v_org, p_user_id, x from unnest(v_ids) x
  on conflict do nothing;

  update public.profiles set default_branch_id = null
   where id = p_user_id and default_branch_id is not null and not (default_branch_id = any (v_ids));
end;
$$;

-- Cambia la sucursal principal de la empresa.
create or replace function public.set_main_branch(p_branch_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org uuid := public.current_org_id();
begin
  if v_org is null or not public.has_role('ADMIN') then
    raise exception 'Solo un administrador puede cambiar la sucursal principal.';
  end if;
  if not exists (select 1 from public.branches where id = p_branch_id and org_id = v_org and active) then
    raise exception 'La sucursal no existe o está inactiva.';
  end if;

  perform set_config('app.branch_main_change', 'on', true);
  update public.branches set is_main = false where org_id = v_org and is_main and id <> p_branch_id;
  update public.branches set is_main = true where id = p_branch_id;
  perform set_config('app.branch_main_change', 'off', true);
end;
$$;

-- ---------------------------------------------------------------------
-- Funciones de negocio: aceptan y conservan la sucursal
-- (header.branch_id opcional; vacío = sucursal por defecto del usuario)
-- ---------------------------------------------------------------------
create or replace function public.save_quotation(p_id uuid, p_header jsonb, p_items jsonb)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  v_id uuid := p_id;
begin
  if jsonb_array_length(coalesce(p_items, '[]'::jsonb)) = 0 then
    raise exception 'La cotización debe tener al menos un ítem.';
  end if;

  if v_id is null then
    insert into public.quotations (branch_id, customer_id, service_type_id, issue_date, expiry_date, title, main_material,
                                   estimated_weight, stone, size, notes, terms, tax_rate)
    values (nullif(p_header ->> 'branch_id', '')::uuid,
            (p_header ->> 'customer_id')::uuid, (p_header ->> 'service_type_id')::uuid,
            coalesce((p_header ->> 'issue_date')::date, current_date),
            (p_header ->> 'expiry_date')::date,
            p_header ->> 'title', p_header ->> 'main_material',
            (p_header ->> 'estimated_weight')::numeric, p_header ->> 'stone', p_header ->> 'size',
            p_header ->> 'notes', p_header ->> 'terms',
            coalesce((p_header ->> 'tax_rate')::numeric, 18))
    returning id into v_id;
  else
    update public.quotations
       set branch_id = coalesce(nullif(p_header ->> 'branch_id', '')::uuid, branch_id),
           customer_id = (p_header ->> 'customer_id')::uuid,
           service_type_id = (p_header ->> 'service_type_id')::uuid,
           issue_date = (p_header ->> 'issue_date')::date,
           expiry_date = (p_header ->> 'expiry_date')::date,
           title = p_header ->> 'title',
           main_material = p_header ->> 'main_material',
           estimated_weight = (p_header ->> 'estimated_weight')::numeric,
           stone = p_header ->> 'stone',
           size = p_header ->> 'size',
           notes = p_header ->> 'notes',
           terms = p_header ->> 'terms',
           tax_rate = coalesce((p_header ->> 'tax_rate')::numeric, tax_rate)
     where id = v_id;
    if not found then
      raise exception 'Cotización no encontrada o sin permisos.';
    end if;
    delete from public.quotation_items where quotation_id = v_id;
  end if;

  insert into public.quotation_items (quotation_id, position, description, detail, material_id, material_name,
                                      quantity, unit, unit_price, discount)
  select v_id, (i.ord - 1)::integer, i.item ->> 'description', i.item ->> 'detail',
         nullif(i.item ->> 'material_id', '')::uuid, i.item ->> 'material_name',
         (i.item ->> 'quantity')::numeric, coalesce(i.item ->> 'unit', 'und'),
         (i.item ->> 'unit_price')::numeric, coalesce((i.item ->> 'discount')::numeric, 0)
    from jsonb_array_elements(p_items) with ordinality as i(item, ord);

  return v_id;
end;
$$;

create or replace function public.duplicate_quotation(p_id uuid)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  v_new uuid;
  v_days integer;
begin
  select coalesce(s.quote_validity_days, 15) into v_days
    from public.settings s where s.org_id = public.current_org_id();

  insert into public.quotations (branch_id, customer_id, service_type_id, issue_date, expiry_date, title, main_material,
                                 estimated_weight, stone, size, notes, terms, tax_rate)
  select branch_id, customer_id, service_type_id, current_date, current_date + coalesce(v_days, 15), title, main_material,
         estimated_weight, stone, size, notes, terms, tax_rate
    from public.quotations where id = p_id
  returning id into v_new;

  if v_new is null then
    raise exception 'Cotización no encontrada o sin permisos.';
  end if;

  insert into public.quotation_items (quotation_id, position, description, detail, material_id, material_name,
                                      quantity, unit, unit_price, discount)
  select v_new, position, description, detail, material_id, material_name, quantity, unit, unit_price, discount
    from public.quotation_items where quotation_id = p_id;

  return v_new;
end;
$$;

create or replace function public.convert_quotation_to_order(
  p_quotation_id uuid,
  p_assigned_to uuid default null,
  p_due_date date default null,
  p_priority text default 'MEDIA',
  p_create_stages boolean default true)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  q public.quotations%rowtype;
  v_order_id uuid;
begin
  select * into q from public.quotations where id = p_quotation_id for update;
  if not found then
    raise exception 'Cotización no encontrada o sin permisos.';
  end if;
  if q.status <> 'APROBADA' then
    raise exception 'Solo una cotización aprobada puede convertirse en pedido.';
  end if;
  if q.order_id is not null then
    raise exception 'La cotización % ya fue convertida en pedido.', q.number;
  end if;

  insert into public.orders (org_id, branch_id, customer_id, quotation_id, service_type_id, status, priority, title,
                             description, main_material, estimated_weight, stone, size, notes, assigned_to,
                             start_date, due_date, tax_rate)
  values (q.org_id, q.branch_id, q.customer_id, q.id, q.service_type_id, 'APROBADO', coalesce(p_priority, 'MEDIA'),
          q.title,
          (select string_agg(description || coalesce(': ' || detail, ''), E'\n' order by position)
             from public.quotation_items where quotation_id = q.id),
          q.main_material, q.estimated_weight, q.stone, q.size, q.notes, p_assigned_to, current_date,
          p_due_date, q.tax_rate)
  returning id into v_order_id;

  insert into public.order_items (org_id, order_id, position, description, detail, material_id, material_name,
                                  quantity, unit, unit_price, discount)
  select org_id, v_order_id, position, description, detail, material_id, material_name,
         quantity, unit, unit_price, discount
    from public.quotation_items where quotation_id = q.id;

  update public.quotations set order_id = v_order_id where id = q.id;

  if p_create_stages then
    perform public.create_order_stages(v_order_id);
  end if;

  return v_order_id;
end;
$$;

create or replace function public.save_order(p_id uuid, p_header jsonb, p_items jsonb)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  v_id uuid := p_id;
begin
  if jsonb_array_length(coalesce(p_items, '[]'::jsonb)) = 0 then
    raise exception 'El pedido debe tener al menos un ítem.';
  end if;

  if v_id is null then
    insert into public.orders (branch_id, customer_id, service_type_id, priority, title, description, main_material,
                               estimated_weight, stone, size, notes, assigned_to, start_date, due_date, tax_rate)
    values (nullif(p_header ->> 'branch_id', '')::uuid,
            (p_header ->> 'customer_id')::uuid, (p_header ->> 'service_type_id')::uuid,
            coalesce(p_header ->> 'priority', 'MEDIA'), p_header ->> 'title', p_header ->> 'description',
            p_header ->> 'main_material', (p_header ->> 'estimated_weight')::numeric, p_header ->> 'stone',
            p_header ->> 'size', p_header ->> 'notes', nullif(p_header ->> 'assigned_to', '')::uuid,
            coalesce((p_header ->> 'start_date')::date, current_date), (p_header ->> 'due_date')::date,
            coalesce((p_header ->> 'tax_rate')::numeric, 18))
    returning id into v_id;
  else
    update public.orders
       set branch_id = coalesce(nullif(p_header ->> 'branch_id', '')::uuid, branch_id),
           customer_id = (p_header ->> 'customer_id')::uuid,
           service_type_id = (p_header ->> 'service_type_id')::uuid,
           priority = coalesce(p_header ->> 'priority', priority),
           title = p_header ->> 'title',
           description = p_header ->> 'description',
           main_material = p_header ->> 'main_material',
           estimated_weight = (p_header ->> 'estimated_weight')::numeric,
           stone = p_header ->> 'stone',
           size = p_header ->> 'size',
           notes = p_header ->> 'notes',
           assigned_to = nullif(p_header ->> 'assigned_to', '')::uuid,
           start_date = coalesce((p_header ->> 'start_date')::date, start_date),
           due_date = (p_header ->> 'due_date')::date,
           tax_rate = coalesce((p_header ->> 'tax_rate')::numeric, tax_rate)
     where id = v_id;
    if not found then
      raise exception 'Pedido no encontrado o sin permisos.';
    end if;
    delete from public.order_items where order_id = v_id;
  end if;

  insert into public.order_items (order_id, position, description, detail, material_id, material_name,
                                  quantity, unit, unit_price, discount)
  select v_id, (i.ord - 1)::integer, i.item ->> 'description', i.item ->> 'detail',
         nullif(i.item ->> 'material_id', '')::uuid, i.item ->> 'material_name',
         (i.item ->> 'quantity')::numeric, coalesce(i.item ->> 'unit', 'und'),
         (i.item ->> 'unit_price')::numeric, coalesce((i.item ->> 'discount')::numeric, 0)
    from jsonb_array_elements(p_items) with ordinality as i(item, ord);

  return v_id;
end;
$$;

-- ---------------------------------------------------------------------
-- Usuarios, invitaciones y plan
-- ---------------------------------------------------------------------

-- Igual que en 0009, más la asignación de sucursales del usuario nuevo.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_inv     public.invitations%rowtype;
  v_org_id  uuid;
  v_name    text := coalesce(nullif(trim(new.raw_user_meta_data ->> 'full_name'), ''), split_part(new.email, '@', 1));
begin
  select * into v_inv from public.invitations
   where lower(email) = lower(new.email) and status = 'PENDING'
   order by created_at desc limit 1;

  if found then
    insert into public.profiles (id, org_id, full_name, email, role, active)
    values (new.id, v_inv.org_id, coalesce(nullif(trim(v_inv.full_name), ''), v_name), new.email, v_inv.role, true);

    insert into public.user_branches (org_id, user_id, branch_id)
    select v_inv.org_id, new.id, b.id
      from public.branches b
     where b.org_id = v_inv.org_id
       and (case when coalesce(cardinality(v_inv.branch_ids), 0) = 0 then b.is_main
                 else b.id = any (v_inv.branch_ids) end);
    if not found then
      insert into public.user_branches (org_id, user_id, branch_id)
      values (v_inv.org_id, new.id, public.main_branch_id(v_inv.org_id));
    end if;

    update public.invitations set status = 'ACCEPTED', accepted_at = now() where id = v_inv.id;
    return new;
  end if;

  if not exists (select 1 from public.organizations) then
    insert into public.organizations (name) values ('Mi Orfebrería') returning id into v_org_id;
    insert into public.settings (org_id) values (v_org_id);
    insert into public.profiles (id, org_id, full_name, email, role, active)
    values (new.id, v_org_id, v_name, new.email, 'ADMIN', true);
    insert into public.user_branches (org_id, user_id, branch_id)
    values (v_org_id, new.id, public.main_branch_id(v_org_id));
    insert into public.platform_admins (user_id) values (new.id);
    return new;
  end if;

  raise exception 'El registro es solo por invitación. Solicite acceso desde la página de inicio.';
end;
$$;

-- Nueva firma con las sucursales del invitado (opcional: null = la principal).
drop function public.create_invitation(text, text, text);

create or replace function public.create_invitation(
  p_email text, p_full_name text, p_role text, p_branch_ids uuid[] default null)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org    uuid := public.current_org_id();
  v_email  text := lower(trim(p_email));
  v_limit  integer;
  v_id     uuid;
begin
  if v_org is null or not public.has_role('ADMIN') then
    raise exception 'Solo un administrador de la empresa puede invitar usuarios.';
  end if;
  if not public.org_can_write(v_org) then
    raise exception 'El plan de su empresa está vencido. Regularice el pago para invitar usuarios.';
  end if;
  if exists (select 1 from public.profiles where lower(email) = v_email) then
    raise exception 'Ese correo ya tiene una cuenta en el sistema.';
  end if;
  if exists (select 1 from unnest(coalesce(p_branch_ids, array[]::uuid[])) x
              where not exists (select 1 from public.branches b where b.id = x and b.org_id = v_org and b.active)) then
    raise exception 'Una de las sucursales indicadas no existe o está inactiva.';
  end if;
  update public.invitations set status = 'REVOKED'
   where org_id = v_org and lower(email) = v_email and status = 'PENDING';
  v_limit := public.org_seat_limit(v_org);
  if public.org_seats_used(v_org) >= v_limit then
    raise exception 'Se alcanzó el límite de % usuarios del plan. Desactive un usuario o mejore el plan.', v_limit;
  end if;

  insert into public.invitations (org_id, email, full_name, role, branch_ids)
  values (v_org, v_email, nullif(trim(p_full_name), ''), p_role, nullif(p_branch_ids, array[]::uuid[]))
  returning id into v_id;
  return v_id;
end;
$$;

create or replace function public.my_subscription()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'org_id', s.org_id,
    'plan_code', s.plan_code,
    'plan_name', p.name,
    'max_users', p.max_users,
    'extra_users', s.extra_users,
    'seat_limit', p.max_users + s.extra_users,
    'seats_used', public.org_seats_used(s.org_id),
    'max_branches', p.max_branches,
    'branches_used', public.org_branches_used(s.org_id),
    'status', s.status,
    'state', public.org_access_state(s.org_id),
    'current_period_end', s.current_period_end,
    'grace_end', s.current_period_end + s.grace_days,
    'days_left', s.current_period_end - current_date
  )
    from public.profiles pr
    join public.subscriptions s on s.org_id = pr.org_id
    join public.plans p on p.code = s.plan_code
   where pr.id = auth.uid();
$$;

-- Listado del superadministrador, ahora con el uso de sucursales.
drop function public.platform_organizations();

create or replace function public.platform_organizations()
returns table (
  org_id uuid, name text, tax_id text, email text, phone text,
  plan_code text, plan_name text, status text, state text,
  current_period_end date, days_left integer, grace_days integer, extra_users integer, notes text,
  seats_used integer, seat_limit integer, branches_used integer, branch_limit integer,
  owner_name text, owner_email text, last_payment_at date, total_paid numeric, created_at timestamptz
)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  perform public.assert_platform_admin();
  return query
  select o.id, coalesce(st.company_name, o.name), st.tax_id, st.email, st.phone,
         s.plan_code, p.name, s.status, public.org_access_state(o.id),
         s.current_period_end, (s.current_period_end - current_date)::integer, s.grace_days, s.extra_users, s.notes,
         public.org_seats_used(o.id), p.max_users + s.extra_users,
         public.org_branches_used(o.id), p.max_branches,
         ow.full_name, ow.email,
         (select max(sp.paid_at) from public.subscription_payments sp where sp.org_id = o.id),
         coalesce((select sum(sp.amount) from public.subscription_payments sp where sp.org_id = o.id), 0),
         o.created_at
    from public.organizations o
    join public.subscriptions s on s.org_id = o.id
    join public.plans p on p.code = s.plan_code
    left join public.settings st on st.org_id = o.id
    left join lateral (
      select pr.full_name, pr.email from public.profiles pr
       where pr.org_id = o.id and pr.role = 'ADMIN' and pr.active
       order by pr.created_at limit 1
    ) ow on true
   order by s.current_period_end;
end;
$$;

-- ---------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------
alter table public.branches        enable row level security;
alter table public.user_branches   enable row level security;
alter table public.material_stock  enable row level security;

-- Todos los usuarios de la empresa ven la lista de sucursales (nombres para
-- selectores y traslados); los datos de cada una se filtran aparte.
create policy branches_select on public.branches for select to authenticated
  using (org_id = public.current_org_id());
create policy branches_insert on public.branches for insert to authenticated
  with check (org_id = public.current_org_id() and public.has_role('ADMIN'));
create policy branches_update on public.branches for update to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN'))
  with check (org_id = public.current_org_id());
-- Sin delete: las sucursales se desactivan.

-- Escritura solo vía set_user_branches().
create policy user_branches_select on public.user_branches for select to authenticated
  using (org_id = public.current_org_id() and (user_id = auth.uid() or public.has_role('ADMIN')));

-- Escritura solo vía triggers de movimientos y set_branch_min_stock().
create policy material_stock_select on public.material_stock for select to authenticated
  using (org_id = public.current_org_id() and branch_id in (select public.current_branch_ids()));

-- ¿Puede el usuario actual ver el pedido? (ahora también por sucursal)
create or replace function public.can_view_order(p_order_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.orders o
     where o.id = p_order_id
       and o.org_id = public.current_org_id()
       and (
         (public.has_role('ADMIN', 'GERENTE', 'VENDEDOR', 'SUPERVISOR')
           and o.branch_id in (select public.current_branch_ids()))
         or (public.has_role('ORFEBRE') and (
               o.assigned_to = auth.uid()
               or exists (select 1 from public.order_production_stages s
                           where s.order_id = o.id and s.assigned_to = auth.uid())))
       )
  );
$$;

-- Cotizaciones
drop policy quotations_select on public.quotations;
drop policy quotations_insert on public.quotations;
drop policy quotations_update on public.quotations;
drop policy quotation_items_all on public.quotation_items;

create policy quotations_select on public.quotations for select to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR')
         and branch_id in (select public.current_branch_ids()));
create policy quotations_insert on public.quotations for insert to authenticated
  with check (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR')
              and branch_id in (select public.current_branch_ids()));
create policy quotations_update on public.quotations for update to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR')
         and branch_id in (select public.current_branch_ids()))
  with check (org_id = public.current_org_id() and branch_id in (select public.current_branch_ids()));

-- Los ítems siguen a su cotización (la subconsulta aplica la RLS de quotations)
create policy quotation_items_all on public.quotation_items for all to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR')
         and exists (select 1 from public.quotations q where q.id = quotation_items.quotation_id))
  with check (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR')
              and exists (select 1 from public.quotations q where q.id = quotation_items.quotation_id));

-- Pedidos
drop policy orders_select on public.orders;
drop policy orders_insert on public.orders;
drop policy orders_update on public.orders;
drop policy order_items_write on public.order_items;
drop policy ops_insert on public.order_production_stages;
drop policy ops_delete on public.order_production_stages;
drop policy ops_update on public.order_production_stages;

-- Condición inline (no can_view_order) para que INSERT ... RETURNING vea la fila nueva
create policy orders_select on public.orders for select to authenticated
  using (org_id = public.current_org_id() and (
    (public.has_role('ADMIN', 'GERENTE', 'VENDEDOR', 'SUPERVISOR')
      and branch_id in (select public.current_branch_ids()))
    or (public.has_role('ORFEBRE') and (
          assigned_to = auth.uid()
          or exists (select 1 from public.order_production_stages s
                      where s.order_id = orders.id and s.assigned_to = auth.uid())))
  ));
create policy orders_insert on public.orders for insert to authenticated
  with check (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR')
              and branch_id in (select public.current_branch_ids()));
create policy orders_update on public.orders for update to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR', 'SUPERVISOR')
         and branch_id in (select public.current_branch_ids()))
  with check (org_id = public.current_org_id() and branch_id in (select public.current_branch_ids()));

create policy order_items_write on public.order_items for all to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR')
         and public.can_view_order(order_id))
  with check (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR')
              and public.can_view_order(order_id));

create policy ops_insert on public.order_production_stages for insert to authenticated
  with check (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR', 'SUPERVISOR')
              and public.can_view_order(order_id));
create policy ops_delete on public.order_production_stages for delete to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'SUPERVISOR')
         and public.can_view_order(order_id));
create policy ops_update on public.order_production_stages for update to authenticated
  using (org_id = public.current_org_id() and (
    (public.has_role('ADMIN', 'GERENTE', 'SUPERVISOR') and public.can_view_order(order_id))
    or (public.has_role('ORFEBRE') and (
          assigned_to = auth.uid()
          or exists (select 1 from public.orders o where o.id = order_id and o.assigned_to = auth.uid())))
  ))
  with check (org_id = public.current_org_id());

-- Movimientos de material
drop policy mm_select on public.material_movements;
drop policy mm_insert on public.material_movements;

create policy mm_select on public.material_movements for select to authenticated
  using (org_id = public.current_org_id() and (
    (public.has_role('ADMIN', 'GERENTE', 'SUPERVISOR') and branch_id in (select public.current_branch_ids()))
    or (order_id is not null and public.can_view_order(order_id))
  ));
create policy mm_insert on public.material_movements for insert to authenticated
  with check (org_id = public.current_org_id() and (
    (public.has_role('ADMIN', 'GERENTE', 'SUPERVISOR') and branch_id in (select public.current_branch_ids()))
    or (order_id is not null and public.can_view_order(order_id))
  ));

-- Pagos: visibles en la sucursal donde se cobraron y en la del pedido
drop policy payments_select on public.payments;
drop policy payments_insert on public.payments;
drop policy payments_update on public.payments;

create policy payments_select on public.payments for select to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR')
         and (branch_id in (select public.current_branch_ids()) or public.can_view_order(order_id)));
create policy payments_insert on public.payments for insert to authenticated
  with check (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR')
              and branch_id in (select public.current_branch_ids()));
create policy payments_update on public.payments for update to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE')
         and branch_id in (select public.current_branch_ids()))
  with check (org_id = public.current_org_id());

-- Entregas
drop policy deliveries_select on public.deliveries;
drop policy deliveries_insert on public.deliveries;
drop policy deliveries_update on public.deliveries;

create policy deliveries_select on public.deliveries for select to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR', 'SUPERVISOR')
         and (branch_id in (select public.current_branch_ids()) or public.can_view_order(order_id)));
create policy deliveries_insert on public.deliveries for insert to authenticated
  with check (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR', 'SUPERVISOR')
              and branch_id in (select public.current_branch_ids()));
create policy deliveries_update on public.deliveries for update to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR', 'SUPERVISOR')
         and branch_id in (select public.current_branch_ids()))
  with check (org_id = public.current_org_id());

-- ---------------------------------------------------------------------
-- Dashboard con filtro opcional de sucursal (null = todas las visibles)
-- ---------------------------------------------------------------------
drop function public.get_dashboard();

create or replace function public.get_dashboard(p_branch_id uuid default null)
returns jsonb
language sql
stable
set search_path = public
as $$
  with orders_b as (
    select * from public.orders where p_branch_id is null or branch_id = p_branch_id
  ),
  active_orders as (
    select * from orders_b where status not in ('ENTREGADO', 'CERRADO', 'CANCELADO')
  ),
  quotations_b as (
    select * from public.quotations where p_branch_id is null or branch_id = p_branch_id
  ),
  payments_b as (
    select * from public.payments where not voided and (p_branch_id is null or branch_id = p_branch_id)
  ),
  months as (
    select date_trunc('month', current_date) - (n || ' month')::interval as m
      from generate_series(0, 5) n
  )
  select jsonb_build_object(
    'kpis', jsonb_build_object(
      'active_orders',       (select count(*) from active_orders),
      'in_production',       (select count(*) from active_orders where status in ('DISENO', 'PRODUCCION', 'CONTROL_CALIDAD')),
      'ready_to_deliver',    (select count(*) from active_orders where status = 'LISTO_ENTREGA'),
      'pending_quotations',  (select count(*) from quotations_b where status in ('BORRADOR', 'ENVIADA')),
      'sales_month',         (select coalesce(sum(total), 0) from orders_b
                               where status <> 'CANCELADO' and created_at >= date_trunc('month', current_date)),
      'collected_month',     (select coalesce(sum(amount), 0) from payments_b
                               where payment_date >= date_trunc('month', current_date)),
      'receivable',          (select coalesce(sum(balance), 0) from orders_b
                               where status <> 'CANCELADO' and balance > 0),
      'overdue_orders',      (select count(*) from active_orders where due_date < current_date and status <> 'PAUSADO')
    ),
    'orders_by_status', (select coalesce(jsonb_agg(jsonb_build_object('status', status, 'count', c) order by c desc), '[]')
                           from (select status, count(*) c from orders_b group by status) s),
    'sales_by_month', (select jsonb_agg(jsonb_build_object(
                          'month', to_char(m.m, 'YYYY-MM'),
                          'sales', (select coalesce(sum(total), 0) from orders_b
                                     where status <> 'CANCELADO' and date_trunc('month', created_at) = m.m),
                          'collected', (select coalesce(sum(amount), 0) from payments_b
                                         where date_trunc('month', payment_date) = m.m)) order by m.m)
                         from months m),
    'orders_by_service', (select coalesce(jsonb_agg(jsonb_build_object('service', st.name, 'count', c) order by c desc), '[]')
                            from (select service_type_id, count(*) c from orders_b
                                   where status <> 'CANCELADO' group by service_type_id) s
                            join public.service_types st on st.id = s.service_type_id),
    'production_by_stage', (select coalesce(jsonb_agg(jsonb_build_object('stage', name, 'position', position, 'count', c) order by position), '[]')
                              from (select ops.name, min(ops.position) position, count(*) c
                                      from public.order_production_stages ops
                                      join active_orders o on o.id = ops.order_id
                                     where ops.is_current
                                     group by ops.name) s),
    'upcoming_deliveries', (select coalesce(jsonb_agg(row_to_json(u) order by u.due_date), '[]')
                              from (select o.id, o.number, c.full_name as customer_name, o.title, o.due_date,
                                           o.status, o.balance
                                      from active_orders o join public.customers c on c.id = o.customer_id
                                     where o.due_date is not null and o.status <> 'PAUSADO'
                                     order by o.due_date limit 10) u),
    'alerts', jsonb_build_object(
      'overdue', (select coalesce(jsonb_agg(row_to_json(a)), '[]') from (
                    select o.id, o.number, c.full_name as customer_name, o.due_date
                      from active_orders o join public.customers c on c.id = o.customer_id
                     where o.due_date < current_date and o.status <> 'PAUSADO'
                     order by o.due_date limit 10) a),
      'pending_quotations', (select coalesce(jsonb_agg(row_to_json(a)), '[]') from (
                    select q.id, q.number, c.full_name as customer_name, q.expiry_date, q.total
                      from quotations_b q join public.customers c on c.id = q.customer_id
                     where q.status in ('BORRADOR', 'ENVIADA')
                     order by q.expiry_date limit 10) a),
      'pending_payments', (select coalesce(jsonb_agg(row_to_json(a)), '[]') from (
                    select o.id, o.number, c.full_name as customer_name, o.balance
                      from orders_b o join public.customers c on c.id = o.customer_id
                     where o.status in ('LISTO_ENTREGA', 'ENTREGADO') and o.balance > 0
                     order by o.balance desc limit 10) a),
      'upcoming', (select coalesce(jsonb_agg(row_to_json(a)), '[]') from (
                    select o.id, o.number, c.full_name as customer_name, o.due_date
                      from active_orders o join public.customers c on c.id = o.customer_id
                     where o.due_date between current_date and current_date + 7
                     order by o.due_date limit 10) a)
    )
  );
$$;

-- ---------------------------------------------------------------------
-- Reportes con filtro opcional de sucursal y su nombre en cada fila
-- ---------------------------------------------------------------------
drop function public.report_sales(date, date, uuid, uuid, uuid);
drop function public.report_receivables(uuid);
drop function public.report_collections(date, date, text, boolean);
drop function public.report_order_deadlines(integer, uuid);
drop function public.report_stock(text, boolean);
drop function public.report_client_custody(uuid);

create or replace function public.report_sales(
  p_from date,
  p_to date,
  p_service_type_id uuid default null,
  p_customer_id uuid default null,
  p_assigned_to uuid default null,
  p_branch_id uuid default null
)
returns table (
  id uuid, number text, order_date date, branch_name text, customer_name text, service_name text, title text,
  assignee_name text, status text, subtotal numeric, discount_total numeric, tax_amount numeric,
  total numeric, amount_paid numeric, balance numeric
)
language plpgsql
stable
set search_path = public
as $$
#variable_conflict use_column
begin
  perform public.assert_report_access();
  return query
    select o.id, o.number, o.created_at::date, b.name, c.full_name, st.name, o.title,
           pr.full_name, o.status, o.subtotal, o.discount_total, o.tax_amount,
           o.total, o.amount_paid, o.balance
      from public.orders o
      join public.branches b on b.id = o.branch_id
      join public.customers c on c.id = o.customer_id
      join public.service_types st on st.id = o.service_type_id
      left join public.profiles pr on pr.id = o.assigned_to
     where o.status <> 'CANCELADO'
       and o.created_at::date between p_from and p_to
       and (p_service_type_id is null or o.service_type_id = p_service_type_id)
       and (p_customer_id is null or o.customer_id = p_customer_id)
       and (p_assigned_to is null or o.assigned_to = p_assigned_to)
       and (p_branch_id is null or o.branch_id = p_branch_id)
     order by o.created_at;
end;
$$;

create or replace function public.report_receivables(p_customer_id uuid default null, p_branch_id uuid default null)
returns table (
  id uuid, number text, branch_name text, customer_name text, customer_phone text, title text, status text,
  due_date date, delivered_at timestamptz, reference_date date, total numeric, amount_paid numeric,
  balance numeric, days_old integer, bucket text
)
language plpgsql
stable
set search_path = public
as $$
#variable_conflict use_column
begin
  perform public.assert_report_access();
  return query
    select x.id, x.number, x.branch_name, x.customer_name, x.customer_phone, x.title, x.status, x.due_date,
           x.delivered_at, x.reference_date, x.total, x.amount_paid, x.balance, x.days_old,
           case when x.days_old < 0 then 'POR_VENCER'
                when x.days_old <= 30 then '0_30'
                when x.days_old <= 60 then '31_60'
                when x.days_old <= 90 then '61_90'
                else 'MAS_90' end
      from (
        select o.id, o.number, b.name as branch_name, c.full_name as customer_name,
               coalesce(c.whatsapp, c.phone) as customer_phone,
               o.title, o.status, o.due_date, o.delivered_at,
               coalesce(o.delivered_at::date, o.due_date, o.created_at::date) as reference_date,
               o.total, o.amount_paid, o.balance,
               (current_date - coalesce(o.delivered_at::date, o.due_date, o.created_at::date))::integer as days_old
          from public.orders o
          join public.branches b on b.id = o.branch_id
          join public.customers c on c.id = o.customer_id
         where o.status <> 'CANCELADO'
           and o.balance > 0
           and (p_customer_id is null or o.customer_id = p_customer_id)
           and (p_branch_id is null or o.branch_id = p_branch_id)
      ) x
     order by x.days_old desc;
end;
$$;

-- La caja se cuenta en la sucursal donde se cobró (payments.branch_id)
create or replace function public.report_collections(
  p_from date,
  p_to date,
  p_method text default null,
  p_include_voided boolean default false,
  p_branch_id uuid default null
)
returns table (
  id uuid, payment_date date, branch_name text, order_id uuid, order_number text, customer_name text, method text,
  reference text, is_advance boolean, amount numeric, voided boolean, void_reason text,
  voided_by_name text, created_by_name text
)
language plpgsql
stable
set search_path = public
as $$
#variable_conflict use_column
begin
  perform public.assert_report_access();
  return query
    select p.id, p.payment_date, b.name, o.id, o.number, c.full_name, p.method, p.reference, p.is_advance,
           p.amount, p.voided, p.void_reason, vb.full_name, cb.full_name
      from public.payments p
      join public.branches b on b.id = p.branch_id
      join public.orders o on o.id = p.order_id
      join public.customers c on c.id = o.customer_id
      left join public.profiles vb on vb.id = p.voided_by
      left join public.profiles cb on cb.id = p.created_by
     where p.payment_date between p_from and p_to
       and (p_method is null or p.method = p_method)
       and (p_include_voided or not p.voided)
       and (p_branch_id is null or p.branch_id = p_branch_id)
     order by p.payment_date, p.created_at;
end;
$$;

create or replace function public.report_order_deadlines(
  p_days_ahead integer default 7,
  p_assigned_to uuid default null,
  p_branch_id uuid default null
)
returns table (
  id uuid, number text, branch_name text, customer_name text, customer_phone text, title text, status text,
  priority text, current_stage_name text, progress integer, assignee_name text, due_date date,
  days_left integer, balance numeric
)
language plpgsql
stable
set search_path = public
as $$
#variable_conflict use_column
begin
  perform public.assert_report_access();
  return query
    select o.id, o.number, b.name, c.full_name, coalesce(c.whatsapp, c.phone), o.title, o.status, o.priority,
           o.current_stage_name, o.progress, pr.full_name, o.due_date,
           (o.due_date - current_date)::integer, o.balance
      from public.orders o
      join public.branches b on b.id = o.branch_id
      join public.customers c on c.id = o.customer_id
      left join public.profiles pr on pr.id = o.assigned_to
     where o.status not in ('ENTREGADO', 'CERRADO', 'CANCELADO')
       and o.due_date is not null
       and o.due_date <= current_date + greatest(coalesce(p_days_ahead, 7), 0)
       and (p_assigned_to is null or o.assigned_to = p_assigned_to)
       and (p_branch_id is null or o.branch_id = p_branch_id)
     order by o.due_date,
              case o.priority when 'URGENTE' then 1 when 'ALTA' then 2 when 'MEDIA' then 3 else 4 end;
end;
$$;

-- Sin sucursal: stock consolidado y mínimo global. Con sucursal: su stock y su mínimo.
create or replace function public.report_stock(
  p_type text default null,
  p_include_inactive boolean default false,
  p_branch_id uuid default null
)
returns table (
  id uuid, name text, type text, purity text, unit text, stock numeric, min_stock numeric,
  reference_cost numeric, stock_value numeric, below_min boolean, active boolean
)
language plpgsql
stable
set search_path = public
as $$
#variable_conflict use_column
begin
  perform public.assert_report_access();
  return query
    select m.id, m.name, m.type, m.purity, m.unit, x.qty, x.min_qty, m.reference_cost,
           round(x.qty * m.reference_cost, 2), (m.active and x.qty <= x.min_qty), m.active
      from public.materials m
      left join public.material_stock ms on ms.material_id = m.id and ms.branch_id = p_branch_id
      cross join lateral (
        select case when p_branch_id is null then m.stock else coalesce(ms.stock, 0) end as qty,
               case when p_branch_id is null then m.min_stock else coalesce(ms.min_stock, 0) end as min_qty
      ) x
     where (p_type is null or m.type = p_type)
       and (p_include_inactive or m.active)
     order by m.type, m.name;
end;
$$;

create or replace function public.report_client_custody(p_customer_id uuid default null, p_branch_id uuid default null)
returns table (
  order_id uuid, order_number text, order_status text, branch_name text, customer_name text, customer_phone text,
  material_name text, purity text, unit text, received numeric, used numeric, returned numeric,
  balance numeric, last_movement date
)
language plpgsql
stable
set search_path = public
as $$
#variable_conflict use_column
begin
  perform public.assert_report_access();
  return query
    select o.id, o.number, o.status, b.name, c.full_name, coalesce(c.whatsapp, c.phone),
           ocm.material_name, ocm.purity, ocm.unit, coalesce(ocm.received, 0), ocm.used, ocm.returned,
           ocm.balance,
           (select max(mm.movement_date) from public.material_movements mm
             where mm.order_id = ocm.order_id and mm.material_id = ocm.material_id and mm.ownership = 'CLIENTE')
      from public.order_client_materials ocm
      join public.orders o on o.id = ocm.order_id
      join public.branches b on b.id = o.branch_id
      join public.customers c on c.id = o.customer_id
     where ocm.balance <> 0
       and (p_customer_id is null or o.customer_id = p_customer_id)
       and (p_branch_id is null or o.branch_id = p_branch_id)
     order by c.full_name, o.number, ocm.material_name;
end;
$$;

-- ---------------------------------------------------------------------
-- Permisos de ejecución
-- ---------------------------------------------------------------------
revoke execute on function public.assign_branch() from public, anon, authenticated;
revoke execute on function public.branches_before_write() from public, anon, authenticated;
revoke execute on function public.create_org_main_branch() from public, anon, authenticated;
revoke execute on function public.main_branch_id(uuid) from public, anon, authenticated;

revoke execute on function public.current_branch_ids() from public, anon;
revoke execute on function public.has_branch_access(uuid) from public, anon;
revoke execute on function public.default_branch_id(uuid) from public, anon;
revoke execute on function public.org_branch_limit(uuid) from public, anon;
revoke execute on function public.org_branches_used(uuid) from public, anon;
revoke execute on function public.transfer_material(uuid, uuid, uuid, numeric, text) from public, anon;
revoke execute on function public.set_branch_min_stock(uuid, uuid, numeric) from public, anon;
revoke execute on function public.set_user_branches(uuid, uuid[]) from public, anon;
revoke execute on function public.set_main_branch(uuid) from public, anon;
revoke execute on function public.create_invitation(text, text, text, uuid[]) from public, anon;
revoke execute on function public.platform_organizations() from public, anon;
revoke execute on function public.get_dashboard(uuid) from public, anon;
revoke execute on function public.report_sales(date, date, uuid, uuid, uuid, uuid) from public, anon;
revoke execute on function public.report_receivables(uuid, uuid) from public, anon;
revoke execute on function public.report_collections(date, date, text, boolean, uuid) from public, anon;
revoke execute on function public.report_order_deadlines(integer, uuid, uuid) from public, anon;
revoke execute on function public.report_stock(text, boolean, uuid) from public, anon;
revoke execute on function public.report_client_custody(uuid, uuid) from public, anon;

grant execute on function public.current_branch_ids() to authenticated;
grant execute on function public.has_branch_access(uuid) to authenticated;
grant execute on function public.default_branch_id(uuid) to authenticated;
grant execute on function public.org_branch_limit(uuid) to authenticated;
grant execute on function public.org_branches_used(uuid) to authenticated;
grant execute on function public.transfer_material(uuid, uuid, uuid, numeric, text) to authenticated;
grant execute on function public.set_branch_min_stock(uuid, uuid, numeric) to authenticated;
grant execute on function public.set_user_branches(uuid, uuid[]) to authenticated;
grant execute on function public.set_main_branch(uuid) to authenticated;
grant execute on function public.create_invitation(text, text, text, uuid[]) to authenticated;
grant execute on function public.platform_organizations() to authenticated;
grant execute on function public.get_dashboard(uuid) to authenticated;
grant execute on function public.report_sales(date, date, uuid, uuid, uuid, uuid) to authenticated;
grant execute on function public.report_receivables(uuid, uuid) to authenticated;
grant execute on function public.report_collections(date, date, text, boolean, uuid) to authenticated;
grant execute on function public.report_order_deadlines(integer, uuid, uuid) to authenticated;
grant execute on function public.report_stock(text, boolean, uuid) to authenticated;
grant execute on function public.report_client_custody(uuid, uuid) to authenticated;

-- >>> 0012_taller_joyeros_precios.sql
-- =====================================================================
-- 0012_taller_joyeros_precios.sql
-- Documentos comerciales, taller y joyeros (equivalente a la sección 1b y
-- 4.17 de database/mssql/orfebreria_mssql.sql):
--   * Moneda por documento (PEN / USD) en cotizaciones, pedidos y pagos.
--   * Peso en gramos por ítem (columna Gr. de los documentos).
--   * Marca de la empresa para los documentos: logo, eslogan, celular, ciudad.
--   * Proforma (PRO) y orden de producción (OP): un número por pedido,
--     asignado al emitirlo por primera vez.
--   * Recibo de ingreso (RI) por cada cobro y recibo de egreso (RE) por cada
--     pago a un joyero externo.
--   * Joyeros externos (no usan el sistema) y orden de producción del pedido:
--     joyero, material entregado, indicaciones y acabado (merma calculada).
--   * Precio de venta del día por material.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Esquema
-- ---------------------------------------------------------------------
alter table public.settings
  add column logo    text,     -- data URL (PNG/JPEG)
  add column slogan  text,     -- una línea por viñeta
  add column mobile  text,     -- Cel. / RPC
  add column city    text;     -- "Lima, 16 de octubre del 2026"

alter table public.document_sequences drop constraint document_sequences_doc_type_check;
alter table public.document_sequences
  add constraint document_sequences_doc_type_check
  check (doc_type in ('COT', 'PED', 'ENT', 'PRO', 'OP', 'RI', 'RE'));

alter table public.quotations
  add column currency text not null default 'PEN' check (currency in ('PEN', 'USD'));
alter table public.orders
  add column currency text not null default 'PEN' check (currency in ('PEN', 'USD'));
alter table public.quotation_items
  add column weight numeric(10, 2) check (weight is null or weight > 0);
alter table public.order_items
  add column weight numeric(10, 2) check (weight is null or weight > 0);

-- Joyeros externos. Se les paga por pedido.
create table public.jewelers (
  id               uuid primary key default gen_random_uuid(),
  org_id           uuid not null default public.current_org_id() references public.organizations (id) on delete cascade,
  full_name        text not null check (length(trim(full_name)) > 0),
  document_number  text check (document_number ~ '^[0-9]+$'),
  phone            text,
  specialty        text,
  notes            text,
  active           boolean not null default true,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now()
);
create index jewelers_org_idx on public.jewelers (org_id, active);
create unique index jewelers_document_uidx on public.jewelers (org_id, document_number) where document_number is not null;

create trigger jewelers_updated_at before update on public.jewelers
  for each row execute function public.set_updated_at();
create trigger aa_subscription_guard before insert or update or delete on public.jewelers
  for each row execute function public.enforce_org_writable();

-- Pedido: proforma, orden de producción y taller
alter table public.orders
  add column proforma_number          text,
  add column proforma_issued_at       timestamptz,
  add column production_number        text,
  add column production_issued_at     timestamptz,
  add column jeweler_id               uuid references public.jewelers (id),
  add column material_delivered_at    date,
  add column material_weight_out      numeric(10, 2) check (material_weight_out is null or material_weight_out > 0),
  add column production_instructions  text,
  add column product_delivered_at     date,
  add column weight_returned          numeric(10, 2) check (weight_returned is null or weight_returned > 0),
  add column production_notes         text;
alter table public.orders
  add column waste_weight numeric(10, 2) generated always as (material_weight_out - weight_returned) stored;   -- merma
create unique index orders_proforma_uidx on public.orders (org_id, proforma_number) where proforma_number is not null;
create unique index orders_production_uidx on public.orders (org_id, production_number) where production_number is not null;
create index orders_jeweler_idx on public.orders (jeweler_id) where jeweler_id is not null;

-- Pagos: moneda (la del pedido), recibo de ingreso, quién entrega el dinero y cheque
alter table public.payments
  add column currency        text not null default 'PEN' check (currency in ('PEN', 'USD')),
  add column receipt_number  text,
  add column received_from   text;
create unique index payments_receipt_uidx on public.payments (org_id, receipt_number) where receipt_number is not null;
alter table public.payments drop constraint payments_method_check;
alter table public.payments
  add constraint payments_method_check
  check (method in ('EFECTIVO', 'YAPE', 'PLIN', 'TRANSFERENCIA', 'TARJETA', 'CHEQUE', 'OTRO'));

-- Historial: emisión de documentos y pagos a joyeros
alter table public.order_history drop constraint order_history_event_type_check;
alter table public.order_history
  add constraint order_history_event_type_check
  check (event_type in ('CREACION', 'MODIFICACION', 'ESTADO', 'RESPONSABLE', 'PRODUCCION',
                        'PAGO', 'MATERIAL', 'ARCHIVO', 'ENTREGA', 'CIERRE', 'DOCUMENTO', 'EGRESO'));

-- Recibos de egreso: pagos a joyeros, siempre ligados a un pedido. No se eliminan: se anulan.
create table public.jeweler_payments (
  id            uuid primary key default gen_random_uuid(),
  org_id        uuid not null references public.organizations (id) on delete cascade,
  branch_id     uuid not null references public.branches (id),
  number        text not null,
  jeweler_id    uuid not null references public.jewelers (id),
  order_id      uuid not null references public.orders (id),
  payment_date  date not null default current_date,
  amount        numeric(12, 2) not null check (amount > 0),
  currency      text not null default 'PEN' check (currency in ('PEN', 'USD')),
  method        text not null check (method in ('EFECTIVO', 'YAPE', 'PLIN', 'TRANSFERENCIA', 'TARJETA', 'CHEQUE', 'OTRO')),
  reference     text,
  concept       text not null check (length(trim(concept)) > 0),
  voided        boolean not null default false,
  voided_at     timestamptz,
  voided_by     uuid references public.profiles (id),
  void_reason   text,
  created_by    uuid references public.profiles (id),     -- autorizado por
  created_at    timestamptz not null default now(),
  unique (org_id, number)
);
create index jp_jeweler_idx on public.jeweler_payments (jeweler_id, payment_date);
create index jp_order_idx on public.jeweler_payments (order_id);
create index jp_org_date_idx on public.jeweler_payments (org_id, payment_date);
create trigger aa_subscription_guard before insert or update or delete on public.jeweler_payments
  for each row execute function public.enforce_org_writable();

-- Precio de venta del día por material (S/ por unidad). Rige el último con fecha <= hoy.
create table public.material_prices (
  id           uuid primary key default gen_random_uuid(),
  org_id       uuid not null references public.organizations (id) on delete cascade,
  material_id  uuid not null references public.materials (id) on delete cascade,
  price_date   date not null,
  price        numeric(12, 2) not null check (price > 0),
  created_by   uuid references public.profiles (id),
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  unique (material_id, price_date)
);
create index material_prices_org_idx on public.material_prices (org_id, price_date desc);
create trigger aa_subscription_guard before insert or update or delete on public.material_prices
  for each row execute function public.enforce_org_writable();

-- ---------------------------------------------------------------------
-- Formato de montos con moneda
-- ---------------------------------------------------------------------
create or replace function public.format_money(p_amount numeric, p_currency text)
returns text
language sql
immutable
set search_path = public
as $$
  select case when p_currency = 'USD' then 'US$ ' else 'S/ ' end || to_char(p_amount, 'FM999G999G990D00');
$$;

-- ---------------------------------------------------------------------
-- Pagos: moneda del pedido y recibo de ingreso (RI) en cada cobro
-- ---------------------------------------------------------------------
create or replace function public.payments_before_write()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_balance  numeric;
  v_status   text;
  v_currency text;
begin
  -- Asignar el número de recibo a un pago anterior a los recibos no es una modificación del pago
  if tg_op = 'UPDATE' and old.receipt_number is null and new.receipt_number is not null
     and (to_jsonb(new) - 'receipt_number') = (to_jsonb(old) - 'receipt_number') then
    return new;
  end if;

  perform public.assert_order_editable(new.order_id);

  if tg_op = 'INSERT' then
    select balance, status, currency into v_balance, v_status, v_currency
      from public.orders where id = new.order_id for update;
    new.currency := v_currency;
    if new.amount > v_balance and not new.overpayment_confirmed then
      raise exception 'El monto (%) supera el saldo pendiente (%). Confirme explícitamente el pago.',
        public.format_money(new.amount, v_currency), public.format_money(v_balance, v_currency);
    end if;
    new.voided := false;
    new.received_from := nullif(trim(new.received_from), '');
    new.receipt_number := public.next_document_number(new.org_id, 'RI');
  else
    if (new.order_id, new.amount, new.method, new.payment_date, new.currency) is distinct from
       (old.order_id, old.amount, old.method, old.payment_date, old.currency) then
      raise exception 'Un pago registrado no se puede modificar; anúlelo y registre uno nuevo.';
    end if;
    if old.receipt_number is not null and new.receipt_number is distinct from old.receipt_number then
      raise exception 'El número de recibo no se puede cambiar.';
    end if;
    if old.voided and not new.voided then
      raise exception 'Un pago anulado no se puede reactivar.';
    end if;
    if new.voided and not old.voided then
      if length(trim(coalesce(new.void_reason, ''))) = 0 then
        raise exception 'Indique el motivo de la anulación.';
      end if;
      new.voided_at := now();
      new.voided_by := auth.uid();
    end if;
  end if;
  return new;
end;
$$;

create or replace function public.payments_after_write()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_number text;
begin
  if tg_op = 'UPDATE' and new.voided = old.voided then
    return null;      -- p. ej. asignación del número de recibo
  end if;

  update public.orders o
     set amount_paid = coalesce((select sum(amount) from public.payments
                                  where order_id = new.order_id and not voided), 0)
   where o.id = new.order_id;

  select number into v_number from public.orders where id = new.order_id;
  if tg_op = 'INSERT' then
    perform public.log_order_event(new.order_id, 'PAGO',
      public.current_user_name() || ' registró ' ||
      case when new.is_advance then 'un adelanto' else 'un pago' end || ' de ' ||
      public.format_money(new.amount, new.currency) ||
      ' (' || initcap(lower(new.method)) || ') en ' || v_number ||
      coalesce('. Recibo ' || new.receipt_number, '') || '.',
      null, new.amount::text);
  elsif new.voided and not old.voided then
    perform public.log_order_event(new.order_id, 'PAGO',
      public.current_user_name() || ' anuló un pago de ' || public.format_money(new.amount, new.currency) ||
      ' en ' || v_number || coalesce(' (recibo ' || new.receipt_number || ')', '') ||
      '. Motivo: ' || new.void_reason || '.',
      new.amount::text, null);
  end if;
  return null;
end;
$$;

-- Columnas calculadas para el recibo (PostgREST: select=*,balance_after,created_by_name)
-- Saldo del pedido después de este pago (0 o menos = este pago lo canceló).
create or replace function public.balance_after(p public.payments)
returns numeric
language sql
stable
set search_path = public
as $$
  select o.total - coalesce((
           select sum(x.amount) from public.payments x
            where x.order_id = p.order_id and not x.voided
              and (x.payment_date, x.created_at) <= (p.payment_date, p.created_at)), 0)
    from public.orders o where o.id = p.order_id;
$$;

create or replace function public.created_by_name(p public.payments)
returns text
language sql
stable
set search_path = public
as $$
  select full_name from public.profiles where id = p.created_by;
$$;

-- Recibo de ingreso de un pago (asigna número a los pagos anteriores a esta versión)
create or replace function public.issue_payment_receipt(p_payment_id uuid)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org      uuid := public.current_org_id();
  v_order    uuid;
  v_receipt  text;
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE', 'VENDEDOR') then
    raise exception 'No tiene permisos para emitir recibos.';
  end if;
  select order_id, receipt_number into v_order, v_receipt
    from public.payments where id = p_payment_id and org_id = v_org for update;
  if v_order is null or not public.can_view_order(v_order) then
    raise exception 'Pago no encontrado.';
  end if;
  if v_receipt is null then
    if not public.org_can_write(v_org) then
      raise exception 'El plan de su empresa está vencido: el sistema está en modo solo lectura. Regularice el pago para seguir registrando información.';
    end if;
    v_receipt := public.next_document_number(v_org, 'RI');
    update public.payments set receipt_number = v_receipt where id = p_payment_id;
  end if;
  return v_receipt;
end;
$$;

-- ---------------------------------------------------------------------
-- Cotizaciones y pedidos: moneda por documento y peso por ítem
-- ---------------------------------------------------------------------
create or replace function public.save_quotation(p_id uuid, p_header jsonb, p_items jsonb)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  v_id uuid := p_id;
  v_currency text := coalesce(nullif(p_header ->> 'currency', ''), 'PEN');
begin
  if jsonb_array_length(coalesce(p_items, '[]'::jsonb)) = 0 then
    raise exception 'La cotización debe tener al menos un ítem.';
  end if;
  if v_currency not in ('PEN', 'USD') then
    raise exception 'Moneda no válida.';
  end if;

  if v_id is null then
    insert into public.quotations (branch_id, customer_id, service_type_id, issue_date, expiry_date, title, main_material,
                                   estimated_weight, stone, size, notes, terms, tax_rate, currency)
    values (nullif(p_header ->> 'branch_id', '')::uuid,
            (p_header ->> 'customer_id')::uuid, (p_header ->> 'service_type_id')::uuid,
            coalesce((p_header ->> 'issue_date')::date, current_date),
            (p_header ->> 'expiry_date')::date,
            p_header ->> 'title', p_header ->> 'main_material',
            (p_header ->> 'estimated_weight')::numeric, p_header ->> 'stone', p_header ->> 'size',
            p_header ->> 'notes', p_header ->> 'terms',
            coalesce((p_header ->> 'tax_rate')::numeric, 18), v_currency)
    returning id into v_id;
  else
    update public.quotations
       set branch_id = coalesce(nullif(p_header ->> 'branch_id', '')::uuid, branch_id),
           customer_id = (p_header ->> 'customer_id')::uuid,
           service_type_id = (p_header ->> 'service_type_id')::uuid,
           issue_date = (p_header ->> 'issue_date')::date,
           expiry_date = (p_header ->> 'expiry_date')::date,
           title = p_header ->> 'title',
           main_material = p_header ->> 'main_material',
           estimated_weight = (p_header ->> 'estimated_weight')::numeric,
           stone = p_header ->> 'stone',
           size = p_header ->> 'size',
           notes = p_header ->> 'notes',
           terms = p_header ->> 'terms',
           tax_rate = coalesce((p_header ->> 'tax_rate')::numeric, tax_rate),
           currency = v_currency
     where id = v_id;
    if not found then
      raise exception 'Cotización no encontrada o sin permisos.';
    end if;
    delete from public.quotation_items where quotation_id = v_id;
  end if;

  insert into public.quotation_items (quotation_id, position, description, detail, material_id, material_name,
                                      quantity, unit, weight, unit_price, discount)
  select v_id, (i.ord - 1)::integer, i.item ->> 'description', i.item ->> 'detail',
         nullif(i.item ->> 'material_id', '')::uuid, i.item ->> 'material_name',
         (i.item ->> 'quantity')::numeric, coalesce(i.item ->> 'unit', 'und'),
         nullif(i.item ->> 'weight', '')::numeric,
         (i.item ->> 'unit_price')::numeric, coalesce((i.item ->> 'discount')::numeric, 0)
    from jsonb_array_elements(p_items) with ordinality as i(item, ord);

  return v_id;
end;
$$;

create or replace function public.duplicate_quotation(p_id uuid)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  v_new uuid;
  v_days integer;
begin
  select coalesce(s.quote_validity_days, 15) into v_days
    from public.settings s where s.org_id = public.current_org_id();

  insert into public.quotations (branch_id, customer_id, service_type_id, issue_date, expiry_date, title, main_material,
                                 estimated_weight, stone, size, notes, terms, tax_rate, currency)
  select branch_id, customer_id, service_type_id, current_date, current_date + coalesce(v_days, 15), title, main_material,
         estimated_weight, stone, size, notes, terms, tax_rate, currency
    from public.quotations where id = p_id
  returning id into v_new;

  if v_new is null then
    raise exception 'Cotización no encontrada o sin permisos.';
  end if;

  insert into public.quotation_items (quotation_id, position, description, detail, material_id, material_name,
                                      quantity, unit, weight, unit_price, discount)
  select v_new, position, description, detail, material_id, material_name, quantity, unit, weight, unit_price, discount
    from public.quotation_items where quotation_id = p_id;

  return v_new;
end;
$$;

create or replace function public.convert_quotation_to_order(
  p_quotation_id uuid,
  p_assigned_to uuid default null,
  p_due_date date default null,
  p_priority text default 'MEDIA',
  p_create_stages boolean default true)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  q public.quotations%rowtype;
  v_order_id uuid;
begin
  select * into q from public.quotations where id = p_quotation_id for update;
  if not found then
    raise exception 'Cotización no encontrada o sin permisos.';
  end if;
  if q.status <> 'APROBADA' then
    raise exception 'Solo una cotización aprobada puede convertirse en pedido.';
  end if;
  if q.order_id is not null then
    raise exception 'La cotización % ya fue convertida en pedido.', q.number;
  end if;

  insert into public.orders (org_id, branch_id, customer_id, quotation_id, service_type_id, status, priority, title,
                             description, main_material, estimated_weight, stone, size, notes, assigned_to,
                             start_date, due_date, tax_rate, currency)
  values (q.org_id, q.branch_id, q.customer_id, q.id, q.service_type_id, 'APROBADO', coalesce(p_priority, 'MEDIA'),
          q.title,
          (select string_agg(description || coalesce(': ' || detail, ''), E'\n' order by position)
             from public.quotation_items where quotation_id = q.id),
          q.main_material, q.estimated_weight, q.stone, q.size, q.notes, p_assigned_to, current_date,
          p_due_date, q.tax_rate, q.currency)
  returning id into v_order_id;

  insert into public.order_items (org_id, order_id, position, description, detail, material_id, material_name,
                                  quantity, unit, weight, unit_price, discount)
  select org_id, v_order_id, position, description, detail, material_id, material_name,
         quantity, unit, weight, unit_price, discount
    from public.quotation_items where quotation_id = q.id;

  update public.quotations set order_id = v_order_id where id = q.id;

  if p_create_stages then
    perform public.create_order_stages(v_order_id);
  end if;

  return v_order_id;
end;
$$;

create or replace function public.save_order(p_id uuid, p_header jsonb, p_items jsonb)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  v_id uuid := p_id;
  v_currency text := coalesce(nullif(p_header ->> 'currency', ''), 'PEN');
begin
  if jsonb_array_length(coalesce(p_items, '[]'::jsonb)) = 0 then
    raise exception 'El pedido debe tener al menos un ítem.';
  end if;
  if v_currency not in ('PEN', 'USD') then
    raise exception 'Moneda no válida.';
  end if;

  if v_id is null then
    insert into public.orders (branch_id, customer_id, service_type_id, priority, title, description, main_material,
                               estimated_weight, stone, size, notes, assigned_to, start_date, due_date, tax_rate, currency)
    values (nullif(p_header ->> 'branch_id', '')::uuid,
            (p_header ->> 'customer_id')::uuid, (p_header ->> 'service_type_id')::uuid,
            coalesce(p_header ->> 'priority', 'MEDIA'), p_header ->> 'title', p_header ->> 'description',
            p_header ->> 'main_material', (p_header ->> 'estimated_weight')::numeric, p_header ->> 'stone',
            p_header ->> 'size', p_header ->> 'notes', nullif(p_header ->> 'assigned_to', '')::uuid,
            coalesce((p_header ->> 'start_date')::date, current_date), (p_header ->> 'due_date')::date,
            coalesce((p_header ->> 'tax_rate')::numeric, 18), v_currency)
    returning id into v_id;
  else
    if exists (select 1 from public.orders where id = v_id and currency <> v_currency)
       and exists (select 1 from public.payments where order_id = v_id and not voided) then
      raise exception 'No se puede cambiar la moneda de un pedido con pagos registrados.';
    end if;
    update public.orders
       set branch_id = coalesce(nullif(p_header ->> 'branch_id', '')::uuid, branch_id),
           customer_id = (p_header ->> 'customer_id')::uuid,
           service_type_id = (p_header ->> 'service_type_id')::uuid,
           priority = coalesce(p_header ->> 'priority', priority),
           title = p_header ->> 'title',
           description = p_header ->> 'description',
           main_material = p_header ->> 'main_material',
           estimated_weight = (p_header ->> 'estimated_weight')::numeric,
           stone = p_header ->> 'stone',
           size = p_header ->> 'size',
           notes = p_header ->> 'notes',
           assigned_to = nullif(p_header ->> 'assigned_to', '')::uuid,
           start_date = coalesce((p_header ->> 'start_date')::date, start_date),
           due_date = (p_header ->> 'due_date')::date,
           tax_rate = coalesce((p_header ->> 'tax_rate')::numeric, tax_rate),
           currency = v_currency
     where id = v_id;
    if not found then
      raise exception 'Pedido no encontrado o sin permisos.';
    end if;
    delete from public.order_items where order_id = v_id;
  end if;

  insert into public.order_items (order_id, position, description, detail, material_id, material_name,
                                  quantity, unit, weight, unit_price, discount)
  select v_id, (i.ord - 1)::integer, i.item ->> 'description', i.item ->> 'detail',
         nullif(i.item ->> 'material_id', '')::uuid, i.item ->> 'material_name',
         (i.item ->> 'quantity')::numeric, coalesce(i.item ->> 'unit', 'und'),
         nullif(i.item ->> 'weight', '')::numeric,
         (i.item ->> 'unit_price')::numeric, coalesce((i.item ->> 'discount')::numeric, 0)
    from jsonb_array_elements(p_items) with ordinality as i(item, ord);

  return v_id;
end;
$$;

-- ---------------------------------------------------------------------
-- Proforma y orden de producción: un número por pedido; las reimpresiones lo reutilizan
-- ---------------------------------------------------------------------
create or replace function public.issue_order_document(p_order_id uuid, p_doc_type text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org     uuid := public.current_org_id();
  v_number  text;
  v_order   text;
begin
  if p_doc_type not in ('PRO', 'OP') then
    raise exception 'Tipo de documento no válido.';
  end if;
  if v_org is null
     or (p_doc_type = 'PRO' and not public.has_role('ADMIN', 'GERENTE', 'VENDEDOR'))
     or (p_doc_type = 'OP' and not public.has_role('ADMIN', 'GERENTE', 'VENDEDOR', 'SUPERVISOR')) then
    raise exception 'No tiene permisos para emitir este documento.';
  end if;
  if not public.can_view_order(p_order_id) then
    raise exception 'Pedido no encontrado o sin permisos.';
  end if;

  select number, case when p_doc_type = 'PRO' then proforma_number else production_number end
    into v_order, v_number
    from public.orders where id = p_order_id for update;

  if v_number is null then
    if not public.org_can_write(v_org) then
      raise exception 'El plan de su empresa está vencido: el sistema está en modo solo lectura. Regularice el pago para seguir registrando información.';
    end if;
    v_number := public.next_document_number(v_org, p_doc_type);
    if p_doc_type = 'PRO' then
      update public.orders set proforma_number = v_number, proforma_issued_at = now() where id = p_order_id;
    else
      update public.orders set production_number = v_number, production_issued_at = now() where id = p_order_id;
    end if;
    perform public.log_order_event(p_order_id, 'DOCUMENTO',
      public.current_user_name() || ' emitió ' ||
      case when p_doc_type = 'PRO' then 'la proforma ' else 'la orden de producción ' end ||
      v_number || ' del pedido ' || v_order || '.', null, v_number);
  end if;
  return v_number;
end;
$$;

-- ---------------------------------------------------------------------
-- Orden de producción (taller): joyero, material entregado, indicaciones y acabado
-- ---------------------------------------------------------------------
create or replace function public.save_order_production(
  p_order_id                 uuid,
  p_jeweler_id               uuid default null,
  p_material_delivered_at    date default null,
  p_material_weight_out      numeric default null,
  p_production_instructions  text default null,
  p_product_delivered_at     date default null,
  p_weight_returned          numeric default null,
  p_production_notes         text default null)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org       uuid := public.current_org_id();
  o           public.orders%rowtype;
  v_old_name  text;
  v_new_name  text;
  v_actor     text := public.current_user_name();
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE', 'VENDEDOR', 'SUPERVISOR') then
    raise exception 'No tiene permisos para registrar la orden de producción.';
  end if;
  if not public.can_view_order(p_order_id) then
    raise exception 'Pedido no encontrado o sin permisos.';
  end if;
  perform public.assert_order_editable(p_order_id);

  if p_jeweler_id is not null and not exists (select 1 from public.jewelers where id = p_jeweler_id and org_id = v_org) then
    raise exception 'El joyero indicado no existe.';
  end if;
  if coalesce(p_material_weight_out, 1) <= 0 or coalesce(p_weight_returned, 1) <= 0 then
    raise exception 'Los pesos deben ser mayores que cero.';
  end if;
  if p_weight_returned is not null and p_material_weight_out is null then
    raise exception 'Registre primero el peso del material entregado al joyero.';
  end if;
  if p_product_delivered_at is not null and p_material_delivered_at is not null
     and p_product_delivered_at < p_material_delivered_at then
    raise exception 'La fecha de entrega del producto no puede ser anterior a la entrega del material.';
  end if;

  select * into o from public.orders where id = p_order_id for update;

  update public.orders
     set jeweler_id = p_jeweler_id,
         material_delivered_at = p_material_delivered_at,
         material_weight_out = p_material_weight_out,
         production_instructions = nullif(trim(p_production_instructions), ''),
         product_delivered_at = p_product_delivered_at,
         weight_returned = p_weight_returned,
         production_notes = nullif(trim(p_production_notes), '')
   where id = p_order_id;

  if o.jeweler_id is distinct from p_jeweler_id then
    select full_name into v_old_name from public.jewelers where id = o.jeweler_id;
    select full_name into v_new_name from public.jewelers where id = p_jeweler_id;
    perform public.log_order_event(p_order_id, 'PRODUCCION',
      v_actor || ' asignó el pedido ' || o.number || ' al joyero ' || coalesce(v_new_name, '(sin joyero)') ||
      coalesce(' (antes: ' || v_old_name || ')', '') || '.', v_old_name, v_new_name);
  end if;
  if o.material_weight_out is distinct from p_material_weight_out and p_material_weight_out is not null then
    perform public.log_order_event(p_order_id, 'PRODUCCION',
      v_actor || ' registró ' || to_char(p_material_weight_out, 'FM999G990D00') || ' g de material entregado al taller.');
  end if;
  if o.weight_returned is distinct from p_weight_returned and p_weight_returned is not null then
    perform public.log_order_event(p_order_id, 'PRODUCCION',
      v_actor || ' registró ' || to_char(p_weight_returned, 'FM999G990D00') ||
      ' g en el producto entregado por el taller (merma ' ||
      to_char(p_material_weight_out - p_weight_returned, 'FM999G990D00') || ' g).');
  end if;
end;
$$;

-- ---------------------------------------------------------------------
-- Joyeros
-- ---------------------------------------------------------------------
create or replace function public.jewelers_list(p_include_inactive boolean default false)
returns table (
  id uuid, full_name text, document_number text, phone text, specialty text, notes text, active boolean,
  created_at timestamptz, updated_at timestamptz, active_orders integer, paid_pen numeric, paid_usd numeric
)
language sql
stable
set search_path = public
as $$
  select j.id, j.full_name, j.document_number, j.phone, j.specialty, j.notes, j.active, j.created_at, j.updated_at,
         (select count(*)::integer from public.orders o
           where o.jeweler_id = j.id and o.status not in ('ENTREGADO', 'CERRADO', 'CANCELADO')),
         case when public.has_role('ADMIN', 'GERENTE') then
           (select coalesce(sum(amount), 0) from public.jeweler_payments
             where jeweler_id = j.id and not voided and currency = 'PEN') end,
         case when public.has_role('ADMIN', 'GERENTE') then
           (select coalesce(sum(amount), 0) from public.jeweler_payments
             where jeweler_id = j.id and not voided and currency = 'USD') end
    from public.jewelers j
   where j.org_id = public.current_org_id() and (p_include_inactive or j.active)
   order by j.active desc, j.full_name;
$$;

create or replace function public.save_jeweler(
  p_id               uuid,
  p_full_name        text,
  p_document_number  text default null,
  p_phone            text default null,
  p_specialty        text default null,
  p_notes            text default null,
  p_active           boolean default true)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  v_org   uuid := public.current_org_id();
  v_id    uuid := p_id;
  v_name  text := trim(coalesce(p_full_name, ''));
  v_doc   text := nullif(trim(p_document_number), '');
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE', 'SUPERVISOR') then
    raise exception 'No tiene permisos para registrar joyeros.';
  end if;
  if length(v_name) = 0 then
    raise exception 'Indique el nombre del joyero.';
  end if;
  if v_doc is not null and v_doc !~ '^[0-9]+$' then
    raise exception 'El DNI solo debe contener números.';
  end if;
  if v_doc is not null and exists (select 1 from public.jewelers
                                    where org_id = v_org and document_number = v_doc and (v_id is null or id <> v_id)) then
    raise exception 'Ya existe un joyero con el DNI %.', v_doc;
  end if;

  if v_id is null then
    insert into public.jewelers (org_id, full_name, document_number, phone, specialty, notes, active)
    values (v_org, v_name, v_doc, nullif(trim(p_phone), ''), nullif(trim(p_specialty), ''),
            nullif(trim(p_notes), ''), coalesce(p_active, true))
    returning id into v_id;
  else
    update public.jewelers
       set full_name = v_name, document_number = v_doc, phone = nullif(trim(p_phone), ''),
           specialty = nullif(trim(p_specialty), ''), notes = nullif(trim(p_notes), ''),
           active = coalesce(p_active, active)
     where id = v_id and org_id = v_org;
    if not found then
      raise exception 'Joyero no encontrado.';
    end if;
  end if;
  return v_id;
end;
$$;

-- Recibo de egreso: pago a un joyero por un pedido (en la moneda del pedido)
create or replace function public.register_jeweler_payment(
  p_order_id      uuid,
  p_jeweler_id    uuid,
  p_amount        numeric,
  p_method        text,
  p_concept       text,
  p_payment_date  date default null,
  p_reference     text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org      uuid := public.current_org_id();
  v_id       uuid := gen_random_uuid();
  v_number   text;
  v_jeweler  text;
  o          public.orders%rowtype;
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede registrar pagos a joyeros.';
  end if;
  if not public.can_view_order(p_order_id) then
    raise exception 'Pedido no encontrado o sin permisos.';
  end if;
  perform public.assert_order_editable(p_order_id);

  select full_name into v_jeweler from public.jewelers where id = p_jeweler_id and org_id = v_org;
  if v_jeweler is null then
    raise exception 'Seleccione un joyero válido.';
  end if;
  if coalesce(p_amount, 0) <= 0 then
    raise exception 'El monto debe ser mayor que cero.';
  end if;
  if length(trim(coalesce(p_concept, ''))) = 0 then
    raise exception 'Indique el detalle del pago.';
  end if;
  if p_method not in ('EFECTIVO', 'YAPE', 'PLIN', 'TRANSFERENCIA', 'TARJETA', 'CHEQUE', 'OTRO') then
    raise exception 'Método de pago no válido.';
  end if;

  select * into o from public.orders where id = p_order_id;
  v_number := public.next_document_number(v_org, 'RE');
  insert into public.jeweler_payments (id, org_id, branch_id, number, jeweler_id, order_id, payment_date, amount, currency,
                                       method, reference, concept, created_by)
  values (v_id, v_org, o.branch_id, v_number, p_jeweler_id, p_order_id, coalesce(p_payment_date, current_date), p_amount,
          o.currency, p_method, nullif(trim(p_reference), ''), trim(p_concept), auth.uid());

  perform public.log_order_event(p_order_id, 'EGRESO',
    public.current_user_name() || ' pagó ' || public.format_money(p_amount, o.currency) || ' al joyero ' || v_jeweler ||
    ' por el pedido ' || o.number || '. Recibo ' || v_number || '.', null, p_amount::text);
  return jsonb_build_object('id', v_id, 'number', v_number);
end;
$$;

create or replace function public.void_jeweler_payment(p_id uuid, p_reason text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org  uuid := public.current_org_id();
  jp     public.jeweler_payments%rowtype;
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede anular pagos a joyeros.';
  end if;
  select * into jp from public.jeweler_payments where id = p_id and org_id = v_org for update;
  if not found then
    raise exception 'Recibo no encontrado.';
  end if;
  if jp.voided then
    raise exception 'El recibo ya está anulado.';
  end if;
  if length(trim(coalesce(p_reason, ''))) = 0 then
    raise exception 'Indique el motivo de la anulación.';
  end if;
  perform public.assert_order_editable(jp.order_id);

  update public.jeweler_payments
     set voided = true, voided_at = now(), voided_by = auth.uid(), void_reason = trim(p_reason)
   where id = p_id;

  perform public.log_order_event(jp.order_id, 'EGRESO',
    public.current_user_name() || ' anuló el recibo de egreso ' || jp.number || ' (' ||
    public.format_money(jp.amount, jp.currency) || ') del pedido ' ||
    (select number from public.orders where id = jp.order_id) || '. Motivo: ' || trim(p_reason) || '.',
    jp.amount::text, null);
end;
$$;

-- Pagos a joyeros (por joyero, pedido y periodo)
create or replace function public.jeweler_payments_list(
  p_jeweler_id      uuid default null,
  p_order_id        uuid default null,
  p_from            date default null,
  p_to              date default null,
  p_include_voided  boolean default false)
returns table (
  id uuid, number text, jeweler_id uuid, jeweler_name text, jeweler_document text,
  order_id uuid, order_number text, order_title text, customer_name text,
  payment_date date, amount numeric, currency text, method text, reference text, concept text,
  voided boolean, voided_at timestamptz, void_reason text, voided_by_name text,
  branch_id uuid, branch_name text, created_by_name text, created_at timestamptz
)
language sql
stable
set search_path = public
as $$
  select jp.id, jp.number, jp.jeweler_id, j.full_name, j.document_number,
         jp.order_id, o.number, o.title, c.full_name,
         jp.payment_date, jp.amount, jp.currency, jp.method, jp.reference, jp.concept,
         jp.voided, jp.voided_at, jp.void_reason, vb.full_name,
         jp.branch_id, b.name, cb.full_name, jp.created_at
    from public.jeweler_payments jp
    join public.jewelers j on j.id = jp.jeweler_id
    join public.orders o on o.id = jp.order_id
    join public.customers c on c.id = o.customer_id
    join public.branches b on b.id = jp.branch_id
    left join public.profiles vb on vb.id = jp.voided_by
    left join public.profiles cb on cb.id = jp.created_by
   where (p_jeweler_id is null or jp.jeweler_id = p_jeweler_id)
     and (p_order_id is null or jp.order_id = p_order_id)
     and (p_from is null or jp.payment_date >= p_from)
     and (p_to is null or jp.payment_date <= p_to)
     and (p_include_voided or not jp.voided)
   order by jp.payment_date desc, jp.created_at desc;
$$;

-- ---------------------------------------------------------------------
-- Precios del día
-- ---------------------------------------------------------------------
-- Columnas calculadas del material (select=*,day_price,day_price_date)
create or replace function public.day_price(m public.materials)
returns numeric
language sql
stable
set search_path = public
as $$
  select price from public.material_prices
   where material_id = m.id and price_date <= current_date
   order by price_date desc limit 1;
$$;

create or replace function public.day_price_date(m public.materials)
returns date
language sql
stable
set search_path = public
as $$
  select price_date from public.material_prices
   where material_id = m.id and price_date <= current_date
   order by price_date desc limit 1;
$$;

-- Precio vigente de cada material activo, con el anterior para ver la variación
create or replace function public.material_prices_current()
returns table (
  material_id uuid, name text, type text, purity text, unit text, reference_cost numeric,
  price numeric, price_date date, previous_price numeric, previous_date date, updated_by text
)
language sql
stable
set search_path = public
as $$
  select m.id, m.name, m.type, m.purity, m.unit, m.reference_cost,
         dp.price, dp.price_date, prev.price, prev.price_date, pr.full_name
    from public.materials m
    left join lateral (
      select p.price, p.price_date, p.created_by from public.material_prices p
       where p.material_id = m.id and p.price_date <= current_date
       order by p.price_date desc limit 1) dp on true
    left join lateral (
      select p.price, p.price_date from public.material_prices p
       where p.material_id = m.id and p.price_date < dp.price_date
       order by p.price_date desc limit 1) prev on true
    left join public.profiles pr on pr.id = dp.created_by
   where m.org_id = public.current_org_id() and m.active
   order by case m.type when 'ORO' then 1 when 'PLATA' then 2 when 'PLATINO' then 3 else 4 end, m.name;
$$;

-- Registra (o corrige) los precios de una fecha. p_prices: [{"material_id": "...", "price": 285.5}, ...]
create or replace function public.save_material_prices(p_price_date date, p_prices jsonb)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org   uuid := public.current_org_id();
  v_date  date := coalesce(p_price_date, current_date);
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede registrar precios.';
  end if;
  if v_date > current_date then
    raise exception 'No se pueden registrar precios con fecha futura.';
  end if;
  if jsonb_typeof(p_prices) <> 'array' then
    raise exception 'Lista de precios no válida.';
  end if;

  if not exists (select 1 from jsonb_array_elements(p_prices) x where x ->> 'price' is not null) then
    raise exception 'Indique al menos un precio.';
  end if;
  if exists (select 1 from jsonb_array_elements(p_prices) x
              where x ->> 'price' is not null and (x ->> 'price')::numeric <= 0) then
    raise exception 'Los precios deben ser mayores que cero.';
  end if;
  if exists (select 1 from jsonb_array_elements(p_prices) x
              where x ->> 'price' is not null
                and not exists (select 1 from public.materials m
                                 where m.id = nullif(x ->> 'material_id', '')::uuid and m.org_id = v_org)) then
    raise exception 'Material no encontrado.';
  end if;

  insert into public.material_prices (org_id, material_id, price_date, price, created_by)
  select v_org, (x ->> 'material_id')::uuid, v_date, (x ->> 'price')::numeric(12, 2), auth.uid()
    from jsonb_array_elements(p_prices) x
   where x ->> 'price' is not null
  on conflict (material_id, price_date)
  do update set price = excluded.price, created_by = excluded.created_by, updated_at = now();
end;
$$;

create or replace function public.material_price_history(p_material_id uuid, p_limit integer default 60)
returns table (price_date date, price numeric, updated_by text, updated_at timestamptz)
language sql
stable
set search_path = public
as $$
  select p.price_date, p.price, pr.full_name, p.updated_at
    from public.material_prices p
    left join public.profiles pr on pr.id = p.created_by
   where p.material_id = p_material_id and p.org_id = public.current_org_id()
   order by p.price_date desc
   limit coalesce(p_limit, 60);
$$;

-- ---------------------------------------------------------------------
-- Dashboard: montos en soles y, aparte, los de pedidos en dólares (*_usd)
-- ---------------------------------------------------------------------
create or replace function public.get_dashboard(p_branch_id uuid default null)
returns jsonb
language sql
stable
set search_path = public
as $$
  with orders_b as (
    select * from public.orders where p_branch_id is null or branch_id = p_branch_id
  ),
  active_orders as (
    select * from orders_b where status not in ('ENTREGADO', 'CERRADO', 'CANCELADO')
  ),
  quotations_b as (
    select * from public.quotations where p_branch_id is null or branch_id = p_branch_id
  ),
  payments_b as (
    select * from public.payments where not voided and (p_branch_id is null or branch_id = p_branch_id)
  ),
  months as (
    select date_trunc('month', current_date) - (n || ' month')::interval as m
      from generate_series(0, 5) n
  )
  select jsonb_build_object(
    'kpis', jsonb_build_object(
      'active_orders',       (select count(*) from active_orders),
      'in_production',       (select count(*) from active_orders where status in ('DISENO', 'PRODUCCION', 'CONTROL_CALIDAD')),
      'ready_to_deliver',    (select count(*) from active_orders where status = 'LISTO_ENTREGA'),
      'pending_quotations',  (select count(*) from quotations_b where status in ('BORRADOR', 'ENVIADA')),
      'sales_month',         (select coalesce(sum(total), 0) from orders_b
                               where currency = 'PEN' and status <> 'CANCELADO' and created_at >= date_trunc('month', current_date)),
      'sales_month_usd',     (select coalesce(sum(total), 0) from orders_b
                               where currency = 'USD' and status <> 'CANCELADO' and created_at >= date_trunc('month', current_date)),
      'collected_month',     (select coalesce(sum(amount), 0) from payments_b
                               where currency = 'PEN' and payment_date >= date_trunc('month', current_date)),
      'collected_month_usd', (select coalesce(sum(amount), 0) from payments_b
                               where currency = 'USD' and payment_date >= date_trunc('month', current_date)),
      'receivable',          (select coalesce(sum(balance), 0) from orders_b
                               where currency = 'PEN' and status <> 'CANCELADO' and balance > 0),
      'receivable_usd',      (select coalesce(sum(balance), 0) from orders_b
                               where currency = 'USD' and status <> 'CANCELADO' and balance > 0),
      'overdue_orders',      (select count(*) from active_orders where due_date < current_date and status <> 'PAUSADO')
    ),
    'orders_by_status', (select coalesce(jsonb_agg(jsonb_build_object('status', status, 'count', c) order by c desc), '[]')
                           from (select status, count(*) c from orders_b group by status) s),
    'sales_by_month', (select jsonb_agg(jsonb_build_object(
                          'month', to_char(m.m, 'YYYY-MM'),
                          'sales', (select coalesce(sum(total), 0) from orders_b
                                     where currency = 'PEN' and status <> 'CANCELADO' and date_trunc('month', created_at) = m.m),
                          'collected', (select coalesce(sum(amount), 0) from payments_b
                                         where currency = 'PEN' and date_trunc('month', payment_date) = m.m)) order by m.m)
                         from months m),
    'orders_by_service', (select coalesce(jsonb_agg(jsonb_build_object('service', st.name, 'count', c) order by c desc), '[]')
                            from (select service_type_id, count(*) c from orders_b
                                   where status <> 'CANCELADO' group by service_type_id) s
                            join public.service_types st on st.id = s.service_type_id),
    'production_by_stage', (select coalesce(jsonb_agg(jsonb_build_object('stage', name, 'position', position, 'count', c) order by position), '[]')
                              from (select ops.name, min(ops.position) position, count(*) c
                                      from public.order_production_stages ops
                                      join active_orders o on o.id = ops.order_id
                                     where ops.is_current
                                     group by ops.name) s),
    'upcoming_deliveries', (select coalesce(jsonb_agg(row_to_json(u) order by u.due_date), '[]')
                              from (select o.id, o.number, c.full_name as customer_name, o.title, o.due_date,
                                           o.status, o.balance, o.currency
                                      from active_orders o join public.customers c on c.id = o.customer_id
                                     where o.due_date is not null and o.status <> 'PAUSADO'
                                     order by o.due_date limit 10) u),
    'alerts', jsonb_build_object(
      'overdue', (select coalesce(jsonb_agg(row_to_json(a)), '[]') from (
                    select o.id, o.number, c.full_name as customer_name, o.due_date
                      from active_orders o join public.customers c on c.id = o.customer_id
                     where o.due_date < current_date and o.status <> 'PAUSADO'
                     order by o.due_date limit 10) a),
      'pending_quotations', (select coalesce(jsonb_agg(row_to_json(a)), '[]') from (
                    select q.id, q.number, c.full_name as customer_name, q.expiry_date, q.total, q.currency
                      from quotations_b q join public.customers c on c.id = q.customer_id
                     where q.status in ('BORRADOR', 'ENVIADA')
                     order by q.expiry_date limit 10) a),
      'pending_payments', (select coalesce(jsonb_agg(row_to_json(a)), '[]') from (
                    select o.id, o.number, c.full_name as customer_name, o.balance, o.currency
                      from orders_b o join public.customers c on c.id = o.customer_id
                     where o.status in ('LISTO_ENTREGA', 'ENTREGADO') and o.balance > 0
                     order by o.balance desc limit 10) a),
      'upcoming', (select coalesce(jsonb_agg(row_to_json(a)), '[]') from (
                    select o.id, o.number, c.full_name as customer_name, o.due_date
                      from active_orders o join public.customers c on c.id = o.customer_id
                     where o.due_date between current_date and current_date + 7
                     order by o.due_date limit 10) a)
    )
  );
$$;

-- ---------------------------------------------------------------------
-- Reportes: moneda en cada fila y filtro opcional por moneda
-- ---------------------------------------------------------------------
drop function public.report_sales(date, date, uuid, uuid, uuid, uuid);
drop function public.report_receivables(uuid, uuid);
drop function public.report_collections(date, date, text, boolean, uuid);
drop function public.report_order_deadlines(integer, uuid, uuid);

create or replace function public.report_sales(
  p_from date,
  p_to date,
  p_service_type_id uuid default null,
  p_customer_id uuid default null,
  p_assigned_to uuid default null,
  p_branch_id uuid default null,
  p_currency text default null
)
returns table (
  id uuid, number text, order_date date, branch_name text, customer_name text, service_name text, title text,
  assignee_name text, status text, subtotal numeric, discount_total numeric, tax_amount numeric,
  total numeric, amount_paid numeric, balance numeric, currency text
)
language plpgsql
stable
set search_path = public
as $$
#variable_conflict use_column
begin
  perform public.assert_report_access();
  return query
    select o.id, o.number, o.created_at::date, b.name, c.full_name, st.name, o.title,
           pr.full_name, o.status, o.subtotal, o.discount_total, o.tax_amount,
           o.total, o.amount_paid, o.balance, o.currency
      from public.orders o
      join public.branches b on b.id = o.branch_id
      join public.customers c on c.id = o.customer_id
      join public.service_types st on st.id = o.service_type_id
      left join public.profiles pr on pr.id = o.assigned_to
     where o.status <> 'CANCELADO'
       and o.created_at::date between p_from and p_to
       and (p_service_type_id is null or o.service_type_id = p_service_type_id)
       and (p_customer_id is null or o.customer_id = p_customer_id)
       and (p_assigned_to is null or o.assigned_to = p_assigned_to)
       and (p_branch_id is null or o.branch_id = p_branch_id)
       and (p_currency is null or o.currency = p_currency)
     order by o.created_at;
end;
$$;

create or replace function public.report_receivables(
  p_customer_id uuid default null, p_branch_id uuid default null, p_currency text default null)
returns table (
  id uuid, number text, branch_name text, customer_name text, customer_phone text, title text, status text,
  due_date date, delivered_at timestamptz, reference_date date, total numeric, amount_paid numeric,
  balance numeric, currency text, days_old integer, bucket text
)
language plpgsql
stable
set search_path = public
as $$
#variable_conflict use_column
begin
  perform public.assert_report_access();
  return query
    select x.id, x.number, x.branch_name, x.customer_name, x.customer_phone, x.title, x.status, x.due_date,
           x.delivered_at, x.reference_date, x.total, x.amount_paid, x.balance, x.currency, x.days_old,
           case when x.days_old < 0 then 'POR_VENCER'
                when x.days_old <= 30 then '0_30'
                when x.days_old <= 60 then '31_60'
                when x.days_old <= 90 then '61_90'
                else 'MAS_90' end
      from (
        select o.id, o.number, b.name as branch_name, c.full_name as customer_name,
               coalesce(c.whatsapp, c.phone) as customer_phone,
               o.title, o.status, o.due_date, o.delivered_at,
               coalesce(o.delivered_at::date, o.due_date, o.created_at::date) as reference_date,
               o.total, o.amount_paid, o.balance, o.currency,
               (current_date - coalesce(o.delivered_at::date, o.due_date, o.created_at::date))::integer as days_old
          from public.orders o
          join public.branches b on b.id = o.branch_id
          join public.customers c on c.id = o.customer_id
         where o.status <> 'CANCELADO'
           and o.balance > 0
           and (p_customer_id is null or o.customer_id = p_customer_id)
           and (p_branch_id is null or o.branch_id = p_branch_id)
           and (p_currency is null or o.currency = p_currency)
      ) x
     order by x.days_old desc;
end;
$$;

create or replace function public.report_collections(
  p_from date,
  p_to date,
  p_method text default null,
  p_include_voided boolean default false,
  p_branch_id uuid default null,
  p_currency text default null
)
returns table (
  id uuid, payment_date date, branch_name text, order_id uuid, order_number text, receipt_number text,
  customer_name text, method text, reference text, is_advance boolean, amount numeric, currency text,
  voided boolean, void_reason text, voided_by_name text, created_by_name text
)
language plpgsql
stable
set search_path = public
as $$
#variable_conflict use_column
begin
  perform public.assert_report_access();
  return query
    select p.id, p.payment_date, b.name, o.id, o.number, p.receipt_number, c.full_name, p.method, p.reference,
           p.is_advance, p.amount, p.currency, p.voided, p.void_reason, vb.full_name, cb.full_name
      from public.payments p
      join public.branches b on b.id = p.branch_id
      join public.orders o on o.id = p.order_id
      join public.customers c on c.id = o.customer_id
      left join public.profiles vb on vb.id = p.voided_by
      left join public.profiles cb on cb.id = p.created_by
     where p.payment_date between p_from and p_to
       and (p_method is null or p.method = p_method)
       and (p_include_voided or not p.voided)
       and (p_branch_id is null or p.branch_id = p_branch_id)
       and (p_currency is null or p.currency = p_currency)
     order by p.payment_date, p.created_at;
end;
$$;

create or replace function public.report_order_deadlines(
  p_days_ahead integer default 7,
  p_assigned_to uuid default null,
  p_branch_id uuid default null
)
returns table (
  id uuid, number text, branch_name text, customer_name text, customer_phone text, title text, status text,
  priority text, current_stage_name text, progress integer, assignee_name text, due_date date,
  days_left integer, balance numeric, currency text
)
language plpgsql
stable
set search_path = public
as $$
#variable_conflict use_column
begin
  perform public.assert_report_access();
  return query
    select o.id, o.number, b.name, c.full_name, coalesce(c.whatsapp, c.phone), o.title, o.status, o.priority,
           o.current_stage_name, o.progress, pr.full_name, o.due_date,
           (o.due_date - current_date)::integer, o.balance, o.currency
      from public.orders o
      join public.branches b on b.id = o.branch_id
      join public.customers c on c.id = o.customer_id
      left join public.profiles pr on pr.id = o.assigned_to
     where o.status not in ('ENTREGADO', 'CERRADO', 'CANCELADO')
       and o.due_date is not null
       and o.due_date <= current_date + greatest(coalesce(p_days_ahead, 7), 0)
       and (p_assigned_to is null or o.assigned_to = p_assigned_to)
       and (p_branch_id is null or o.branch_id = p_branch_id)
     order by o.due_date,
              case o.priority when 'URGENTE' then 1 when 'ALTA' then 2 when 'MEDIA' then 3 else 4 end;
end;
$$;

-- ---------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------
alter table public.jewelers          enable row level security;
alter table public.jeweler_payments  enable row level security;
alter table public.material_prices   enable row level security;

create policy jewelers_select on public.jewelers for select to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR', 'SUPERVISOR'));
create policy jewelers_insert on public.jewelers for insert to authenticated
  with check (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'SUPERVISOR'));
create policy jewelers_update on public.jewelers for update to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'SUPERVISOR'))
  with check (org_id = public.current_org_id());
-- Sin delete: los joyeros se desactivan.

-- Escritura solo vía register_jeweler_payment() y void_jeweler_payment().
create policy jeweler_payments_select on public.jeweler_payments for select to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE')
         and branch_id in (select public.current_branch_ids()));

-- Escritura solo vía save_material_prices().
create policy material_prices_select on public.material_prices for select to authenticated
  using (org_id = public.current_org_id());

-- ---------------------------------------------------------------------
-- Permisos de ejecución
-- ---------------------------------------------------------------------
revoke execute on function public.payments_before_write() from public, anon, authenticated;
revoke execute on function public.payments_after_write() from public, anon, authenticated;

do $$
declare
  f text;
begin
  foreach f in array array[
    'public.format_money(numeric, text)',
    'public.balance_after(public.payments)',
    'public.created_by_name(public.payments)',
    'public.issue_payment_receipt(uuid)',
    'public.save_quotation(uuid, jsonb, jsonb)',
    'public.duplicate_quotation(uuid)',
    'public.convert_quotation_to_order(uuid, uuid, date, text, boolean)',
    'public.save_order(uuid, jsonb, jsonb)',
    'public.issue_order_document(uuid, text)',
    'public.save_order_production(uuid, uuid, date, numeric, text, date, numeric, text)',
    'public.jewelers_list(boolean)',
    'public.save_jeweler(uuid, text, text, text, text, text, boolean)',
    'public.register_jeweler_payment(uuid, uuid, numeric, text, text, date, text)',
    'public.void_jeweler_payment(uuid, text)',
    'public.jeweler_payments_list(uuid, uuid, date, date, boolean)',
    'public.day_price(public.materials)',
    'public.day_price_date(public.materials)',
    'public.material_prices_current()',
    'public.save_material_prices(date, jsonb)',
    'public.material_price_history(uuid, integer)',
    'public.get_dashboard(uuid)',
    'public.report_sales(date, date, uuid, uuid, uuid, uuid, text)',
    'public.report_receivables(uuid, uuid, text)',
    'public.report_collections(date, date, text, boolean, uuid, text)',
    'public.report_order_deadlines(integer, uuid, uuid)'
  ] loop
    execute format('revoke execute on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated, service_role', f);
  end loop;
end;
$$;

-- >>> 0013_endurecimiento_seguridad.sql
-- =====================================================================
-- 0013_endurecimiento_seguridad.sql
-- Recomendaciones del linter de Supabase (aplicado el 2026-10-20):
--   * search_path fijo en las funciones auxiliares que no lo tenían.
--   * Las funciones de trigger no se exponen por la API (los triggers no verifican EXECUTE).
--   * Ninguna función SECURITY DEFINER es ejecutable sin sesión, salvo
--     submit_access_request (página pública de solicitud de acceso).
--   * Funciones internas fuera del alcance de los usuarios con sesión.
-- =====================================================================
do $$
declare r record;
begin
  -- 1) search_path fijo en las funciones señaladas
  for r in select p.oid::regprocedure sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname in ('set_updated_at','protect_profile_fields','protect_material_stock',
                  'order_status_label','stage_status_label','format_money','materials_initial_stock_before') loop
    execute format('alter function %s set search_path = public', r.sig);
  end loop;

  -- 2) Funciones de trigger: nadie necesita llamarlas por la API (los triggers no verifican EXECUTE)
  for r in select p.oid::regprocedure sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.prorettype in ('trigger'::regtype, 'event_trigger'::regtype) loop
    execute format('revoke execute on function %s from public, anon, authenticated', r.sig);
  end loop;

  -- 3) SECURITY DEFINER restantes: fuera de anon (salvo la solicitud de acceso), se mantienen authenticated y service_role
  for r in select p.oid::regprocedure sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.prosecdef
              and p.prorettype not in ('trigger'::regtype, 'event_trigger'::regtype)
              and p.proname <> 'submit_access_request' loop
    execute format('grant execute on function %s to authenticated, service_role', r.sig);
    execute format('revoke execute on function %s from public, anon', r.sig);
  end loop;

  -- 4) Funciones internas sin uso desde la app
  for r in select p.oid::regprocedure sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname in ('seed_org_catalogs','create_org_subscription','rls_auto_enable','handle_new_user') loop
    execute format('revoke execute on function %s from authenticated', r.sig);
  end loop;
end;
$$;

-- >>> 0014_superadmin_sin_empresa.sql
-- =====================================================================
-- 0014_superadmin_sin_empresa.sql
-- El superadministrador de la plataforma no pertenece a ninguna empresa
-- (igual que en database/mssql/fix_superadmin_sin_empresa.sql).
--   * Un usuario creado con raw_app_meta_data.platform_admin = 'true' queda
--     como superadministrador sin perfil de empresa. app_metadata solo lo
--     escribe el servidor (service_role / SQL), nunca el cliente.
--   * El resto de handle_new_user() no cambia (invitación o primer usuario).
-- =====================================================================
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_inv     public.invitations%rowtype;
  v_org_id  uuid;
  v_name    text := coalesce(nullif(trim(new.raw_user_meta_data ->> 'full_name'), ''), split_part(new.email, '@', 1));
begin
  -- Superadministrador de la plataforma: sin empresa ni perfil
  if coalesce(new.raw_app_meta_data ->> 'platform_admin', '') = 'true' then
    insert into public.platform_admins (user_id) values (new.id) on conflict do nothing;
    return new;
  end if;

  select * into v_inv from public.invitations
   where lower(email) = lower(new.email) and status = 'PENDING'
   order by created_at desc limit 1;

  if found then
    insert into public.profiles (id, org_id, full_name, email, role, active)
    values (new.id, v_inv.org_id, coalesce(nullif(trim(v_inv.full_name), ''), v_name), new.email, v_inv.role, true);

    insert into public.user_branches (org_id, user_id, branch_id)
    select v_inv.org_id, new.id, b.id
      from public.branches b
     where b.org_id = v_inv.org_id
       and (case when coalesce(cardinality(v_inv.branch_ids), 0) = 0 then b.is_main
                 else b.id = any (v_inv.branch_ids) end);
    if not found then
      insert into public.user_branches (org_id, user_id, branch_id)
      values (v_inv.org_id, new.id, public.main_branch_id(v_inv.org_id));
    end if;

    update public.invitations set status = 'ACCEPTED', accepted_at = now() where id = v_inv.id;
    return new;
  end if;

  if not exists (select 1 from public.organizations) then
    insert into public.organizations (name) values ('Mi Orfebrería') returning id into v_org_id;
    insert into public.settings (org_id) values (v_org_id);
    insert into public.profiles (id, org_id, full_name, email, role, active)
    values (new.id, v_org_id, v_name, new.email, 'ADMIN', true);
    insert into public.user_branches (org_id, user_id, branch_id)
    values (v_org_id, new.id, public.main_branch_id(v_org_id));
    insert into public.platform_admins (user_id) values (new.id);
    return new;
  end if;

  raise exception 'El registro es solo por invitación. Solicite acceso desde la página de inicio.';
end;
$$;

revoke execute on function public.handle_new_user() from public, anon, authenticated;

-- >>> 0014_superadmin_unico.sql
-- =====================================================================
-- 0014 · Superadministrador único de la plataforma
-- =====================================================================
-- Solo jjcastilloo79@gmail.com administra la plataforma (aprobar solicitudes,
-- empresas, planes y pagos de suscripción). Ningún otro usuario, aunque sea
-- ADMIN de su empresa, puede figurar en platform_admins.
--   * Se quitan los superadmins actuales que no sean ese correo.
--   * Un trigger impide insertar a cualquier otro usuario.
--   * Si ese correo se registra sin invitación, entra como superadmin sin empresa.
-- =====================================================================

create or replace function public.platform_owner_email()
returns text
language sql
immutable
as $$ select 'jjcastilloo79@gmail.com'::text $$;

-- is_platform_admin() también exige el correo, por si alguien insertara una fila a mano.
create or replace function public.is_platform_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.platform_admins pa
      join auth.users u on u.id = pa.user_id
     where pa.user_id = auth.uid()
       and lower(u.email) = public.platform_owner_email()
  );
$$;

create or replace function public.check_platform_admin()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if not exists (select 1 from auth.users where id = new.user_id and lower(email) = public.platform_owner_email()) then
    raise exception 'Solo % puede ser administrador de la plataforma.', public.platform_owner_email();
  end if;
  return new;
end;
$$;

drop trigger if exists trg_platform_admins_check on public.platform_admins;
create trigger trg_platform_admins_check
  before insert or update on public.platform_admins
  for each row execute function public.check_platform_admin();

delete from public.platform_admins pa
 using auth.users u
 where u.id = pa.user_id and lower(u.email) <> public.platform_owner_email();

insert into public.platform_admins (user_id)
select id from auth.users where lower(email) = public.platform_owner_email()
on conflict do nothing;

-- Igual que en 0011, pero el superadmin es solo el dueño de la plataforma (sin empresa).
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_inv     public.invitations%rowtype;
  v_org_id  uuid;
  v_name    text := coalesce(nullif(trim(new.raw_user_meta_data ->> 'full_name'), ''), split_part(new.email, '@', 1));
begin
  if lower(new.email) = public.platform_owner_email() then
    insert into public.platform_admins (user_id) values (new.id) on conflict do nothing;
  end if;

  select * into v_inv from public.invitations
   where lower(email) = lower(new.email) and status = 'PENDING'
   order by created_at desc limit 1;

  if found then
    insert into public.profiles (id, org_id, full_name, email, role, active)
    values (new.id, v_inv.org_id, coalesce(nullif(trim(v_inv.full_name), ''), v_name), new.email, v_inv.role, true);

    insert into public.user_branches (org_id, user_id, branch_id)
    select v_inv.org_id, new.id, b.id
      from public.branches b
     where b.org_id = v_inv.org_id
       and (case when coalesce(cardinality(v_inv.branch_ids), 0) = 0 then b.is_main
                 else b.id = any (v_inv.branch_ids) end);
    if not found then
      insert into public.user_branches (org_id, user_id, branch_id)
      values (v_inv.org_id, new.id, public.main_branch_id(v_inv.org_id));
    end if;

    update public.invitations set status = 'ACCEPTED', accepted_at = now() where id = v_inv.id;
    return new;
  end if;

  -- El dueño de la plataforma no necesita empresa.
  if lower(new.email) = public.platform_owner_email() then
    return new;
  end if;

  if not exists (select 1 from public.organizations) then
    insert into public.organizations (name) values ('Mi Orfebrería') returning id into v_org_id;
    insert into public.settings (org_id) values (v_org_id);
    insert into public.profiles (id, org_id, full_name, email, role, active)
    values (new.id, v_org_id, v_name, new.email, 'ADMIN', true);
    insert into public.user_branches (org_id, user_id, branch_id)
    values (v_org_id, new.id, public.main_branch_id(v_org_id));
    return new;
  end if;

  raise exception 'El registro es solo por invitación. Solicite acceso desde la página de inicio.';
end;
$$;

revoke execute on function public.handle_new_user() from public, anon, authenticated;
revoke execute on function public.check_platform_admin() from public, anon, authenticated;

-- >>> 0015_estados_de_cuenta.sql
-- =====================================================================
-- 0015_estados_de_cuenta.sql
-- Correos automáticos al cierre del día (Edge Function daily-statements):
--   * Estado de cuenta al cliente que tuvo pagos, adelantos o anulaciones
--     ese día: movimientos del día y saldo de sus pedidos.
--   * Cierre de caja a los ADMIN y GERENTE: cobrado por método y moneda,
--     adelantos, anulaciones y pagos a joyeros.
-- Se activa por empresa (settings.daily_statements_enabled) a la hora
-- elegida (hora de Lima). pg_cron llama a la función cada hora en punto.
-- El cliente puede quedar fuera con customers.statement_email = false.
-- =====================================================================

create extension if not exists pg_cron with schema pg_catalog;
create extension if not exists pg_net with schema extensions;

alter table public.settings
  add column daily_statements_enabled boolean not null default false,
  add column daily_statements_hour integer not null default 20
    check (daily_statements_hour between 0 and 23);

alter table public.customers
  add column statement_email boolean not null default true;

-- Registro de envíos (evita duplicados si la tarea se reintenta y queda como constancia)
create table public.statement_sends (
  id              uuid primary key default gen_random_uuid(),
  org_id          uuid not null references public.organizations (id) on delete cascade,
  kind            text not null check (kind in ('CLIENTE', 'CIERRE')),
  statement_date  date not null,
  customer_id     uuid references public.customers (id) on delete set null,
  recipients      text[] not null default '{}',
  status          text not null check (status in ('ENVIADO', 'ERROR')),
  detail          text,
  created_at      timestamptz not null default now()
);
create index statement_sends_org_idx on public.statement_sends (org_id, created_at desc);
create unique index statement_sends_once_uidx on public.statement_sends
  (org_id, kind, statement_date, coalesce(customer_id, '00000000-0000-0000-0000-000000000000'::uuid))
  where status = 'ENVIADO';

alter table public.statement_sends enable row level security;
-- Escritura solo desde la Edge Function (service_role).
create policy statement_sends_select on public.statement_sends for select to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE'));

-- ---------------------------------------------------------------------
-- Secreto compartido entre pg_cron y la Edge Function (Vault)
-- ---------------------------------------------------------------------
select vault.create_secret(encode(extensions.gen_random_bytes(24), 'hex'), 'statements_cron_secret',
                           'Encabezado x-cron-secret de la Edge Function daily-statements')
 where not exists (select 1 from vault.secrets where name = 'statements_cron_secret');

create or replace function public.check_statements_secret(p_secret text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from vault.decrypted_secrets
                  where name = 'statements_cron_secret' and decrypted_secret = p_secret);
$$;

-- ---------------------------------------------------------------------
-- Datos para la Edge Function
-- ---------------------------------------------------------------------
-- Empresas a procesar ahora (hora de Lima). p_org fuerza una empresa (prueba manual).
create or replace function public.statement_orgs_due(p_org uuid default null)
returns table (org_id uuid, statement_date date)
language sql
stable
security definer
set search_path = public
as $$
  select s.org_id, (now() at time zone 'America/Lima')::date
    from public.settings s
   where case when p_org is not null then s.org_id = p_org
              else s.daily_statements_enabled
                   and s.daily_statements_hour = extract(hour from now() at time zone 'America/Lima')::integer
                   and public.org_access_state(s.org_id) not in ('SUSPENDED', 'CANCELLED') end;
$$;

-- Estados de cuenta pendientes de enviar y cierre de caja de una empresa en una fecha
create or replace function public.daily_statement_data(p_org uuid, p_date date)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  with pays as (
    select p.*, o.number as order_number, o.title as order_title, o.customer_id
      from public.payments p
      join public.orders o on o.id = p.order_id
     where p.org_id = p_org
       and (p.payment_date = p_date
            or (p.voided and (p.voided_at at time zone 'America/Lima')::date = p_date))
  ),
  cust as (
    select c.id, c.full_name, c.email
      from public.customers c
     where c.id in (select customer_id from pays)
       and c.statement_email
       and nullif(trim(c.email), '') is not null
       and not exists (select 1 from public.statement_sends ss
                        where ss.org_id = p_org and ss.kind = 'CLIENTE' and ss.statement_date = p_date
                          and ss.customer_id = c.id and ss.status = 'ENVIADO')
  )
  select jsonb_build_object(
    'date', p_date,
    'company', (select jsonb_build_object('name', coalesce(st.company_name, o.name), 'tax_id', st.tax_id,
                                          'address', st.address, 'phone', st.phone, 'mobile', st.mobile,
                                          'email', st.email, 'logo', st.logo,
                                          -- Responder a: correo de la empresa o, si no tiene, el del primer ADMIN activo
                                          'reply_to', coalesce(nullif(trim(st.email), ''),
                                            (select pr.email from public.profiles pr
                                              where pr.org_id = p_org and pr.role = 'ADMIN' and pr.active
                                              order by pr.created_at limit 1)))
                  from public.organizations o left join public.settings st on st.org_id = o.id
                 where o.id = p_org),
    'customers', coalesce((
      select jsonb_agg(jsonb_build_object(
               'customer_id', c.id, 'name', c.full_name, 'email', trim(c.email),
               'movements', (select jsonb_agg(jsonb_build_object(
                                      'receipt_number', p.receipt_number, 'order_number', p.order_number,
                                      'order_title', p.order_title, 'payment_date', p.payment_date,
                                      'method', p.method, 'amount', p.amount, 'currency', p.currency,
                                      'is_advance', p.is_advance, 'voided', p.voided, 'void_reason', p.void_reason)
                                    order by p.created_at)
                               from pays p where p.customer_id = c.id),
               'orders', (select jsonb_agg(jsonb_build_object(
                                   'number', o.number, 'title', o.title, 'status', o.status, 'currency', o.currency,
                                   'total', o.total, 'amount_paid', o.amount_paid, 'balance', o.balance)
                                 order by o.created_at)
                            from public.orders o
                           where o.customer_id = c.id and o.status <> 'CANCELADO'
                             and (o.balance > 0 or o.id in (select order_id from pays)))))
        from cust c), '[]'::jsonb),
    'closing', case
      when exists (select 1 from public.statement_sends
                    where org_id = p_org and kind = 'CIERRE' and statement_date = p_date and status = 'ENVIADO')
        then null
      else jsonb_build_object(
        'recipients', (select coalesce(jsonb_agg(distinct pr.email), '[]'::jsonb) from public.profiles pr
                        where pr.org_id = p_org and pr.active and pr.role in ('ADMIN', 'GERENTE')
                          and nullif(trim(pr.email), '') is not null),
        'by_method', (select coalesce(jsonb_agg(jsonb_build_object('method', method, 'currency', currency,
                                                                   'count', n, 'amount', amt)
                                                order by currency, method), '[]'::jsonb)
                        from (select method, currency, count(*) n, sum(amount) amt from public.payments
                               where org_id = p_org and payment_date = p_date and not voided
                               group by method, currency) x),
        'advances', (select coalesce(jsonb_agg(jsonb_build_object('currency', currency, 'count', n, 'amount', amt)),
                                     '[]'::jsonb)
                       from (select currency, count(*) n, sum(amount) amt from public.payments
                              where org_id = p_org and payment_date = p_date and not voided and is_advance
                              group by currency) x),
        'payments', (select coalesce(jsonb_agg(jsonb_build_object(
                                       'receipt_number', p.receipt_number, 'order_number', p.order_number,
                                       'customer', c.full_name, 'method', p.method, 'amount', p.amount,
                                       'currency', p.currency, 'is_advance', p.is_advance)
                                     order by p.created_at), '[]'::jsonb)
                       from pays p join public.customers c on c.id = p.customer_id
                      where not p.voided and p.payment_date = p_date),
        'voided', (select coalesce(jsonb_agg(jsonb_build_object(
                                     'receipt_number', p.receipt_number, 'order_number', p.order_number,
                                     'amount', p.amount, 'currency', p.currency, 'reason', p.void_reason)),
                                   '[]'::jsonb)
                     from pays p where p.voided),
        'jeweler_payments', (select coalesce(jsonb_agg(jsonb_build_object(
                                               'number', jp.number, 'jeweler', j.full_name, 'order_number', o.number,
                                               'amount', jp.amount, 'currency', jp.currency, 'method', jp.method)
                                             order by jp.created_at), '[]'::jsonb)
                               from public.jeweler_payments jp
                               join public.jewelers j on j.id = jp.jeweler_id
                               join public.orders o on o.id = jp.order_id
                              where jp.org_id = p_org and jp.payment_date = p_date and not jp.voided))
    end);
$$;

revoke execute on function public.check_statements_secret(text) from public, anon, authenticated;
revoke execute on function public.statement_orgs_due(uuid) from public, anon, authenticated;
revoke execute on function public.daily_statement_data(uuid, date) from public, anon, authenticated;
grant execute on function public.check_statements_secret(text) to service_role;
grant execute on function public.statement_orgs_due(uuid) to service_role;
grant execute on function public.daily_statement_data(uuid, date) to service_role;

-- ---------------------------------------------------------------------
-- Tarea programada: cada hora en punto. La función decide qué empresas
-- toca procesar según su hora configurada.
-- ---------------------------------------------------------------------
select cron.unschedule(jobid) from cron.job where jobname = 'estados-de-cuenta';
select cron.schedule('estados-de-cuenta', '0 * * * *', $cron$
  select net.http_post(
    url     := 'https://ynxnxdgzsykhobfujyio.supabase.co/functions/v1/daily-statements',
    headers := jsonb_build_object(
                 'Content-Type', 'application/json',
                 'x-cron-secret', (select decrypted_secret from vault.decrypted_secrets
                                    where name = 'statements_cron_secret')),
    body    := '{}'::jsonb,
    timeout_milliseconds := 60000);
$cron$);

-- >>> 0016_seguridad_funciones_internas.sql
-- =====================================================================
-- 0016_seguridad_funciones_internas.sql
-- Hallazgos de la revisión de seguridad del 2026-10-20 (prueba de ataque
-- desde otra empresa):
--   1. Funciones internas SECURITY DEFINER que cualquier usuario con sesión
--      podía llamar por /rest/v1/rpc sin validar la empresa: inyectar eventos
--      en el historial de otro pedido, adelantar la numeración de otra empresa,
--      leer correos de admins de otras empresas, contar sus usuarios, etc.
--      Solo las usan triggers y otras funciones SECURITY DEFINER (que corren
--      con los permisos del dueño), nunca políticas RLS ni la app: se les
--      quita EXECUTE a los usuarios.
--   2. Solicitud de acceso (anónima): límite contra spam.
--   3. Storage: sin SVG (puede llevar scripts incrustados).
--   4. Logo de la empresa: formato y tamaño validados también en la base.
-- =====================================================================

-- 1. Funciones internas fuera de la API
do $$
declare
  r record;
begin
  for r in
    select p.oid::regprocedure as sig
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.proname in (
         'log_order_event', 'next_document_number', 'recalc_order_totals', 'recalc_quotation_totals',
         'sync_order_production', 'subscription_reminders_due', 'org_seats_used', 'org_seat_limit',
         'org_branch_limit', 'org_branches_used', 'main_branch_id', 'default_branch_id', 'org_access_state',
         'assert_order_editable', 'current_user_name', 'is_admin_or_system', 'current_app_role',
         'assert_platform_admin', 'has_branch_access')
  loop
    execute format('grant execute on function %s to service_role', r.sig);
    execute format('revoke execute on function %s from public, anon, authenticated', r.sig);
  end loop;
end;
$$;

-- 2. Solicitud de acceso: una por correo cada 24 horas y como máximo 30 por hora en total
create or replace function public.access_requests_throttle()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if exists (select 1 from public.access_requests
              where lower(email) = lower(new.email) and created_at > now() - interval '24 hours') then
    raise exception 'Ya recibimos una solicitud con este correo. Le responderemos pronto.';
  end if;
  if (select count(*) from public.access_requests where created_at > now() - interval '1 hour') >= 30 then
    raise exception 'Estamos recibiendo muchas solicitudes. Intente nuevamente en unos minutos.';
  end if;
  return new;
end;
$$;

drop trigger if exists access_requests_throttle on public.access_requests;
create trigger access_requests_throttle before insert on public.access_requests
  for each row execute function public.access_requests_throttle();
revoke execute on function public.access_requests_throttle() from public, anon, authenticated;

-- 3. Storage: sin SVG
update storage.buckets
   set allowed_mime_types = array_remove(allowed_mime_types, 'image/svg+xml')
 where id = 'orders';

-- 4. Logo: data URL PNG/JPEG de hasta ~750 KB (la app lo reduce a 600 px de ancho)
alter table public.settings
  add constraint settings_logo_check
  check (logo is null or (logo ~ '^data:image/(png|jpeg);base64,' and length(logo) <= 1000000));

-- >>> 0017_estados_de_cuenta_brevo.sql
-- =====================================================================
-- 0017_estados_de_cuenta_brevo.sql
--   * Envío por Brevo: la API key y el remitente verificado se guardan en
--     Vault (brevo_api_key, mail_sender_email) y solo los lee la Edge
--     Function con service_role.
--   * El estado de cuenta incluye todo lo ocurrido desde el último estado
--     de cuenta enviado a ese cliente (o desde el inicio del día si nunca
--     recibió uno): ningún movimiento se pierde aunque ocurra después de la
--     hora de envío o si un día falló el correo.
--   * El cierre de caja sigue siendo por día (uno por fecha).
-- La API key NO va en este archivo: se carga en Vault con
--   select vault.create_secret('<api key>', 'brevo_api_key', '...');
-- =====================================================================

select vault.create_secret('jjcastilloo79@gmail.com', 'mail_sender_email',
                           'Remitente verificado en Brevo para correos transaccionales')
 where not exists (select 1 from vault.secrets where name = 'mail_sender_email');

-- Configuración de envío para la Edge Function (solo service_role)
create or replace function public.statement_mail_config()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'brevo_api_key', (select decrypted_secret from vault.decrypted_secrets where name = 'brevo_api_key'),
    'sender_email',  (select decrypted_secret from vault.decrypted_secrets where name = 'mail_sender_email'));
$$;
revoke execute on function public.statement_mail_config() from public, anon, authenticated;
grant execute on function public.statement_mail_config() to service_role;

-- Varios estados de cuenta por cliente y fecha son válidos (p. ej. si cambia la hora de envío);
-- el control de duplicados lo da "desde el último enviado". El cierre de caja sigue siendo uno por día.
drop index if exists public.statement_sends_once_uidx;
create unique index statement_sends_closing_once_uidx on public.statement_sends (org_id, statement_date)
  where status = 'ENVIADO' and kind = 'CIERRE';

create or replace function public.daily_statement_data(p_org uuid, p_date date)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  with last_sent as (
    select customer_id, max(created_at) as sent_at
      from public.statement_sends
     where org_id = p_org and kind = 'CLIENTE' and status = 'ENVIADO' and customer_id is not null
     group by customer_id
  ),
  -- Movimientos de cada cliente desde su último estado de cuenta (o desde el inicio de p_date en Lima)
  moves as (
    select p.*, o.number as order_number, o.title as order_title, o.customer_id
      from public.payments p
      join public.orders o on o.id = p.order_id
      left join last_sent ls on ls.customer_id = o.customer_id
     where p.org_id = p_org
       and (p.created_at > coalesce(ls.sent_at, p_date::timestamp at time zone 'America/Lima')
            or (p.voided and p.voided_at > coalesce(ls.sent_at, p_date::timestamp at time zone 'America/Lima')))
  ),
  -- Cierre de caja: movimientos del día p_date
  pays as (
    select p.*, o.number as order_number, o.title as order_title, o.customer_id
      from public.payments p
      join public.orders o on o.id = p.order_id
     where p.org_id = p_org
       and (p.payment_date = p_date
            or (p.voided and (p.voided_at at time zone 'America/Lima')::date = p_date))
  ),
  cust as (
    select c.id, c.full_name, c.email
      from public.customers c
     where c.id in (select customer_id from moves)
       and c.statement_email
       and nullif(trim(c.email), '') is not null
  )
  select jsonb_build_object(
    'date', p_date,
    'company', (select jsonb_build_object('name', coalesce(st.company_name, o.name), 'tax_id', st.tax_id,
                                          'address', st.address, 'phone', st.phone, 'mobile', st.mobile,
                                          'email', st.email, 'logo', st.logo,
                                          'reply_to', coalesce(nullif(trim(st.email), ''),
                                            (select pr.email from public.profiles pr
                                              where pr.org_id = p_org and pr.role = 'ADMIN' and pr.active
                                              order by pr.created_at limit 1)))
                  from public.organizations o left join public.settings st on st.org_id = o.id
                 where o.id = p_org),
    'customers', coalesce((
      select jsonb_agg(jsonb_build_object(
               'customer_id', c.id, 'name', c.full_name, 'email', trim(c.email),
               'movements', (select jsonb_agg(jsonb_build_object(
                                      'receipt_number', m.receipt_number, 'order_number', m.order_number,
                                      'order_title', m.order_title, 'payment_date', m.payment_date,
                                      'method', m.method, 'amount', m.amount, 'currency', m.currency,
                                      'is_advance', m.is_advance, 'voided', m.voided, 'void_reason', m.void_reason)
                                    order by m.created_at)
                               from moves m where m.customer_id = c.id),
               'orders', (select jsonb_agg(jsonb_build_object(
                                   'number', o.number, 'title', o.title, 'status', o.status, 'currency', o.currency,
                                   'total', o.total, 'amount_paid', o.amount_paid, 'balance', o.balance)
                                 order by o.created_at)
                            from public.orders o
                           where o.customer_id = c.id and o.status <> 'CANCELADO'
                             and (o.balance > 0 or o.id in (select order_id from moves)))))
        from cust c), '[]'::jsonb),
    'closing', case
      when exists (select 1 from public.statement_sends
                    where org_id = p_org and kind = 'CIERRE' and statement_date = p_date and status = 'ENVIADO')
        then null
      else jsonb_build_object(
        'recipients', (select coalesce(jsonb_agg(distinct pr.email), '[]'::jsonb) from public.profiles pr
                        where pr.org_id = p_org and pr.active and pr.role in ('ADMIN', 'GERENTE')
                          and nullif(trim(pr.email), '') is not null),
        'by_method', (select coalesce(jsonb_agg(jsonb_build_object('method', method, 'currency', currency,
                                                                   'count', n, 'amount', amt)
                                                order by currency, method), '[]'::jsonb)
                        from (select method, currency, count(*) n, sum(amount) amt from public.payments
                               where org_id = p_org and payment_date = p_date and not voided
                               group by method, currency) x),
        'advances', (select coalesce(jsonb_agg(jsonb_build_object('currency', currency, 'count', n, 'amount', amt)),
                                     '[]'::jsonb)
                       from (select currency, count(*) n, sum(amount) amt from public.payments
                              where org_id = p_org and payment_date = p_date and not voided and is_advance
                              group by currency) x),
        'payments', (select coalesce(jsonb_agg(jsonb_build_object(
                                       'receipt_number', p.receipt_number, 'order_number', p.order_number,
                                       'customer', c.full_name, 'method', p.method, 'amount', p.amount,
                                       'currency', p.currency, 'is_advance', p.is_advance)
                                     order by p.created_at), '[]'::jsonb)
                       from pays p join public.customers c on c.id = p.customer_id
                      where not p.voided and p.payment_date = p_date),
        'voided', (select coalesce(jsonb_agg(jsonb_build_object(
                                     'receipt_number', p.receipt_number, 'order_number', p.order_number,
                                     'amount', p.amount, 'currency', p.currency, 'reason', p.void_reason)),
                                   '[]'::jsonb)
                     from pays p where p.voided),
        'jeweler_payments', (select coalesce(jsonb_agg(jsonb_build_object(
                                               'number', jp.number, 'jeweler', j.full_name, 'order_number', o.number,
                                               'amount', jp.amount, 'currency', jp.currency, 'method', jp.method)
                                             order by jp.created_at), '[]'::jsonb)
                               from public.jeweler_payments jp
                               join public.jewelers j on j.id = jp.jeweler_id
                               join public.orders o on o.id = jp.order_id
                              where jp.org_id = p_org and jp.payment_date = p_date and not jp.voided))
    end);
$$;
revoke execute on function public.daily_statement_data(uuid, date) from public, anon, authenticated;
grant execute on function public.daily_statement_data(uuid, date) to service_role;

-- >>> 0018_tipo_cambio_precio_oro.sql
-- =====================================================================
-- 0018_tipo_cambio_precio_oro.sql
--   * Tipo de cambio por día (USD/PEN), compra y venta:
--       - Automático (org_id null): TC paralelo de Kambista, con el oficial
--         de SUNAT como referencia (y respaldo si Kambista no responde).
--       - Manual (org_id de la empresa): corrige el automático de ese día
--         solo para esa empresa.
--     Rige el registro de la fecha más reciente <= al día consultado; en la
--     misma fecha, el manual gana al automático.
--   * Precio internacional del oro (US$/onza troy) y su equivalente en S/
--     por gramo de oro 24K, al TC de venta del día.
--   * pg_cron consulta las fuentes varias veces al día (hora de Lima) con la
--     extensión http (síncrona); ADMIN/GERENTE pueden forzar la consulta.
-- =====================================================================

create extension if not exists http with schema extensions;

-- ---------------------------------------------------------------------
-- Tablas
-- ---------------------------------------------------------------------
create table public.exchange_rates (
  id          uuid primary key default gen_random_uuid(),
  org_id      uuid references public.organizations (id) on delete cascade,   -- null = automático
  rate_date   date not null,
  buy         numeric(8, 4) not null check (buy > 0),
  sell        numeric(8, 4) not null check (sell > 0),
  source      text not null check (source in ('KAMBISTA', 'SUNAT', 'MANUAL')),
  sunat_buy   numeric(8, 4) check (sunat_buy is null or sunat_buy > 0),
  sunat_sell  numeric(8, 4) check (sunat_sell is null or sunat_sell > 0),
  created_by  uuid references public.profiles (id),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  constraint exchange_rates_manual check ((org_id is null) = (source <> 'MANUAL'))
);
create unique index exchange_rates_auto_uidx on public.exchange_rates (rate_date) where org_id is null;
create unique index exchange_rates_org_uidx on public.exchange_rates (org_id, rate_date) where org_id is not null;
create trigger exchange_rates_updated_at before update on public.exchange_rates
  for each row execute function public.set_updated_at();

create table public.gold_prices (
  price_date  date primary key,
  usd_oz      numeric(12, 2) not null check (usd_oz > 0),       -- US$ por onza troy
  pen_g_24k   numeric(10, 2) check (pen_g_24k is null or pen_g_24k > 0),   -- S/ por gramo 24K
  source      text not null default 'GOLD-API',
  fetched_at  timestamptz not null default now()
);

alter table public.exchange_rates enable row level security;
alter table public.gold_prices    enable row level security;

-- Escritura solo vía funciones.
create policy exchange_rates_select on public.exchange_rates for select to authenticated
  using (org_id is null or org_id = public.current_org_id());
create policy gold_prices_select on public.gold_prices for select to authenticated
  using (true);

-- ---------------------------------------------------------------------
-- Consulta de fuentes externas (pg_cron y botón "Actualizar ahora")
-- ---------------------------------------------------------------------
create or replace function public.refresh_market_rates()
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_date       date := (now() at time zone 'America/Lima')::date;
  v_res        extensions.http_response;
  v_body       jsonb;
  v_buy        numeric;
  v_sell       numeric;
  v_sunat_buy  numeric;
  v_sunat_sell numeric;
  v_usd_oz     numeric;
  v_rate_sell  numeric;
  v_errors     text[] := '{}';
begin
  perform extensions.http_set_curlopt('CURLOPT_TIMEOUT', '15');

  -- TC paralelo (Kambista)
  begin
    v_res := extensions.http_get('https://api.kambista.com/v1/exchange/calculates?originCurrency=USD&destinationCurrency=PEN&amount=1&active=S');
    if v_res.status = 200 then
      v_body := v_res.content::jsonb;
      v_buy  := nullif(v_body #>> '{tc,bid}', '')::numeric;
      v_sell := nullif(v_body #>> '{tc,ask}', '')::numeric;
    else
      v_errors := v_errors || ('Kambista HTTP ' || v_res.status);
    end if;
  exception when others then
    v_errors := v_errors || ('Kambista: ' || sqlerrm);
  end;

  -- TC oficial (SUNAT)
  begin
    v_res := extensions.http_get('https://api.apis.net.pe/v1/tipo-cambio-sunat');
    if v_res.status = 200 then
      v_body := v_res.content::jsonb;
      v_sunat_buy  := nullif(v_body ->> 'compra', '')::numeric;
      v_sunat_sell := nullif(v_body ->> 'venta', '')::numeric;
    else
      v_errors := v_errors || ('SUNAT HTTP ' || v_res.status);
    end if;
  exception when others then
    v_errors := v_errors || ('SUNAT: ' || sqlerrm);
  end;

  if coalesce(v_buy, 0) > 0 and coalesce(v_sell, 0) > 0 then
    insert into public.exchange_rates (rate_date, buy, sell, source, sunat_buy, sunat_sell)
    values (v_date, v_buy, v_sell, 'KAMBISTA', v_sunat_buy, v_sunat_sell)
    on conflict (rate_date) where org_id is null
    do update set buy = excluded.buy, sell = excluded.sell, source = excluded.source,
                  sunat_buy = coalesce(excluded.sunat_buy, exchange_rates.sunat_buy),
                  sunat_sell = coalesce(excluded.sunat_sell, exchange_rates.sunat_sell);
  elsif coalesce(v_sunat_buy, 0) > 0 and coalesce(v_sunat_sell, 0) > 0 then
    -- Sin paralelo: se registra el oficial, sin pisar un paralelo ya obtenido hoy.
    insert into public.exchange_rates (rate_date, buy, sell, source, sunat_buy, sunat_sell)
    values (v_date, v_sunat_buy, v_sunat_sell, 'SUNAT', v_sunat_buy, v_sunat_sell)
    on conflict (rate_date) where org_id is null
    do update set sunat_buy = excluded.sunat_buy, sunat_sell = excluded.sunat_sell,
                  buy  = case when exchange_rates.source = 'SUNAT' then excluded.buy else exchange_rates.buy end,
                  sell = case when exchange_rates.source = 'SUNAT' then excluded.sell else exchange_rates.sell end;
  end if;

  -- Oro internacional (gold-api.com, US$ por onza troy)
  begin
    v_res := extensions.http_get('https://api.gold-api.com/price/XAU');
    if v_res.status = 200 then
      v_usd_oz := nullif(v_res.content::jsonb ->> 'price', '')::numeric;
    else
      v_errors := v_errors || ('Oro HTTP ' || v_res.status);
    end if;
  exception when others then
    v_errors := v_errors || ('Oro: ' || sqlerrm);
  end;

  if coalesce(v_usd_oz, 0) > 0 then
    select sell into v_rate_sell from public.exchange_rates
     where org_id is null and rate_date <= v_date order by rate_date desc limit 1;
    insert into public.gold_prices (price_date, usd_oz, pen_g_24k, fetched_at)
    values (v_date, round(v_usd_oz, 2), round(v_usd_oz / 31.1034768 * v_rate_sell, 2), now())
    on conflict (price_date)
    do update set usd_oz = excluded.usd_oz, pen_g_24k = excluded.pen_g_24k, fetched_at = now();
  end if;

  return jsonb_build_object('date', v_date, 'buy', v_buy, 'sell', v_sell,
                            'sunat_buy', v_sunat_buy, 'sunat_sell', v_sunat_sell,
                            'gold_usd_oz', v_usd_oz, 'errors', to_jsonb(v_errors));
end;
$$;

-- Botón "Actualizar ahora" (ADMIN o GERENTE de una empresa, o superadministrador)
create or replace function public.refresh_market_rates_now()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not (public.has_role('ADMIN', 'GERENTE') or public.is_platform_admin()) then
    raise exception 'Solo un administrador o gerente puede actualizar el tipo de cambio.';
  end if;
  return public.refresh_market_rates();
end;
$$;

-- ---------------------------------------------------------------------
-- Tipo de cambio manual de la empresa
-- ---------------------------------------------------------------------
create or replace function public.save_exchange_rate(p_date date, p_buy numeric, p_sell numeric)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org uuid := public.current_org_id();
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede registrar el tipo de cambio.';
  end if;
  if p_date is null or p_date > (now() at time zone 'America/Lima')::date then
    raise exception 'Indique una fecha que no sea futura.';
  end if;
  if coalesce(p_buy, 0) <= 0 or coalesce(p_sell, 0) <= 0 then
    raise exception 'La compra y la venta deben ser mayores que cero.';
  end if;
  if p_buy > p_sell then
    raise exception 'La compra no puede ser mayor que la venta.';
  end if;

  insert into public.exchange_rates (org_id, rate_date, buy, sell, source, created_by)
  values (v_org, p_date, p_buy, p_sell, 'MANUAL', auth.uid())
  on conflict (org_id, rate_date) where org_id is not null
  do update set buy = excluded.buy, sell = excluded.sell, created_by = excluded.created_by;
end;
$$;

-- Quita la corrección manual de un día: vuelve a regir el automático.
create or replace function public.delete_exchange_rate(p_date date)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org uuid := public.current_org_id();
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede modificar el tipo de cambio.';
  end if;
  delete from public.exchange_rates where org_id = v_org and rate_date = p_date;
end;
$$;

-- TC vigente para la empresa en una fecha (para convertir montos en reportes)
create or replace function public.exchange_rate_on(p_date date default null)
returns table (rate_date date, buy numeric, sell numeric, source text)
language sql
stable
set search_path = public
as $$
  select e.rate_date, e.buy, e.sell, e.source
    from public.exchange_rates e
   where (e.org_id is null or e.org_id = public.current_org_id())
     and e.rate_date <= coalesce(p_date, (now() at time zone 'America/Lima')::date)
   order by e.rate_date desc, (e.org_id is null)
   limit 1;
$$;

-- Indicadores del día para el dashboard: TC, oro internacional y precio del oro de la empresa
create or replace function public.market_today()
returns jsonb
language sql
stable
set search_path = public
as $$
  with today as (select (now() at time zone 'America/Lima')::date as d)
  select jsonb_build_object(
    'date', (select d from today),
    'exchange', (select to_jsonb(x) from public.exchange_rate_on(null) x),
    'sunat', (select jsonb_build_object('rate_date', e.rate_date, 'buy', e.sunat_buy, 'sell', e.sunat_sell)
                from public.exchange_rates e
               where e.org_id is null and e.sunat_sell is not null
               order by e.rate_date desc limit 1),
    'gold', (select jsonb_build_object('price_date', g.price_date, 'usd_oz', g.usd_oz, 'pen_g_24k', g.pen_g_24k,
                                       'fetched_at', g.fetched_at)
               from public.gold_prices g order by g.price_date desc limit 1),
    'company_gold', (select coalesce(jsonb_agg(jsonb_build_object(
                                      'name', c.name, 'purity', c.purity, 'unit', c.unit,
                                      'price', c.price, 'price_date', c.price_date)
                                    order by c.name), '[]'::jsonb)
                       from public.material_prices_current() c
                      where c.type = 'ORO' and c.price is not null));
$$;

-- ---------------------------------------------------------------------
-- Permisos
-- ---------------------------------------------------------------------
revoke execute on function public.refresh_market_rates() from public, anon, authenticated;
grant execute on function public.refresh_market_rates() to service_role;

do $$
declare
  f text;
begin
  foreach f in array array[
    'public.refresh_market_rates_now()',
    'public.save_exchange_rate(date, numeric, numeric)',
    'public.delete_exchange_rate(date)',
    'public.exchange_rate_on(date)',
    'public.market_today()'
  ] loop
    execute format('revoke execute on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated, service_role', f);
  end loop;
end;
$$;

-- ---------------------------------------------------------------------
-- Tarea programada: 8:05, 11:05, 14:05 y 17:05 (Lima = UTC-5)
-- ---------------------------------------------------------------------
select cron.unschedule(jobid) from cron.job where jobname = 'tipo-cambio-oro';
select cron.schedule('tipo-cambio-oro', '5 13,16,19,22 * * *', $cron$ select public.refresh_market_rates(); $cron$);

-- Primer registro al aplicar la migración
select public.refresh_market_rates();

-- >>> 0019_gastos_prestamos.sql
-- =====================================================================
-- 0019_gastos_prestamos.sql
--   * Gastos de la empresa (planilla, servicios, alquiler, impuestos...).
--     No se eliminan: se anulan (como los recibos de egreso).
--   * Préstamos al personal y a joyeros, con sus abonos (en efectivo o
--     descontados del pago al joyero / de la planilla).
--   * Estado de resultados mensual por caja: cobros recibidos del mes
--     menos pagos a joyeros y gastos. Los montos en US$ se pasan a soles
--     con el TC de venta vigente en la fecha de cada movimiento (0018).
--     Los préstamos no son gasto ni ingreso: se informan aparte.
-- =====================================================================

-- Numeración: GA (gasto), PR (préstamo), AP (abono de préstamo)
alter table public.document_sequences drop constraint document_sequences_doc_type_check;
alter table public.document_sequences
  add constraint document_sequences_doc_type_check
  check (doc_type in ('COT', 'PED', 'ENT', 'PRO', 'OP', 'RI', 'RE', 'GA', 'PR', 'AP'));

-- ---------------------------------------------------------------------
-- Conversión a soles con el TC de la empresa en una fecha
-- ---------------------------------------------------------------------
create or replace function public.to_pen(p_amount numeric, p_currency text, p_date date)
returns numeric
language sql
stable
set search_path = public
as $$
  select case when p_currency = 'USD'
              then round(p_amount * coalesce((select sell from public.exchange_rate_on(p_date)),
                                             (select sell from public.exchange_rate_on(null))), 2)
              else p_amount end;
$$;

-- ---------------------------------------------------------------------
-- Gastos
-- ---------------------------------------------------------------------
create table public.expenses (
  id            uuid primary key default gen_random_uuid(),
  org_id        uuid not null references public.organizations (id) on delete cascade,
  branch_id     uuid not null references public.branches (id),
  number        text not null,
  expense_date  date not null default current_date,
  category      text not null check (category in ('PLANILLA', 'SERVICIOS', 'ALQUILER', 'IMPUESTOS', 'COMPRA_MATERIAL',
                                                  'HONORARIOS', 'MARKETING', 'MANTENIMIENTO', 'TRANSPORTE',
                                                  'BANCARIOS', 'OTROS')),
  description   text not null check (length(trim(description)) > 0),
  supplier      text,                                   -- proveedor o persona a quien se paga
  document_ref  text,                                   -- factura, boleta, recibo
  amount        numeric(12, 2) not null check (amount > 0),
  currency      text not null default 'PEN' check (currency in ('PEN', 'USD')),
  method        text not null check (method in ('EFECTIVO', 'YAPE', 'PLIN', 'TRANSFERENCIA', 'TARJETA', 'CHEQUE', 'OTRO')),
  notes         text,
  voided        boolean not null default false,
  voided_at     timestamptz,
  voided_by     uuid references public.profiles (id),
  void_reason   text,
  created_by    uuid references public.profiles (id),
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  unique (org_id, number)
);
create index expenses_org_date_idx on public.expenses (org_id, expense_date);
create trigger expenses_updated_at before update on public.expenses
  for each row execute function public.set_updated_at();
create trigger aa_subscription_guard before insert or update or delete on public.expenses
  for each row execute function public.enforce_org_writable();

-- Registra o corrige un gasto. p_data: {expense_date, category, description, supplier, document_ref,
-- amount, currency, method, notes, branch_id}
create or replace function public.save_expense(p_id uuid, p_data jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org     uuid := public.current_org_id();
  v_id      uuid := coalesce(p_id, gen_random_uuid());
  v_number  text;
  v_branch  uuid := coalesce(nullif(p_data ->> 'branch_id', '')::uuid, public.default_branch_id(v_org));
  v_date    date := coalesce(nullif(p_data ->> 'expense_date', '')::date, current_date);
  e         public.expenses%rowtype;
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede registrar gastos.';
  end if;
  if not public.has_branch_access(v_branch) then
    raise exception 'Sucursal no válida.';
  end if;
  if v_date > current_date then
    raise exception 'La fecha del gasto no puede ser futura.';
  end if;
  if coalesce(nullif(p_data ->> 'amount', '')::numeric, 0) <= 0 then
    raise exception 'El monto debe ser mayor que cero.';
  end if;
  if length(trim(coalesce(p_data ->> 'description', ''))) = 0 then
    raise exception 'Indique la descripción del gasto.';
  end if;

  if p_id is null then
    v_number := public.next_document_number(v_org, 'GA');
    insert into public.expenses (id, org_id, branch_id, number, expense_date, category, description, supplier,
                                 document_ref, amount, currency, method, notes, created_by)
    values (v_id, v_org, v_branch, v_number, v_date, p_data ->> 'category', trim(p_data ->> 'description'),
            nullif(trim(p_data ->> 'supplier'), ''), nullif(trim(p_data ->> 'document_ref'), ''),
            (p_data ->> 'amount')::numeric, coalesce(nullif(p_data ->> 'currency', ''), 'PEN'), p_data ->> 'method',
            nullif(trim(p_data ->> 'notes'), ''), auth.uid());
  else
    select * into e from public.expenses where id = p_id and org_id = v_org for update;
    if not found then
      raise exception 'Gasto no encontrado.';
    end if;
    if e.voided then
      raise exception 'El gasto está anulado y no puede modificarse.';
    end if;
    v_number := e.number;
    update public.expenses
       set branch_id = v_branch, expense_date = v_date, category = p_data ->> 'category',
           description = trim(p_data ->> 'description'), supplier = nullif(trim(p_data ->> 'supplier'), ''),
           document_ref = nullif(trim(p_data ->> 'document_ref'), ''), amount = (p_data ->> 'amount')::numeric,
           currency = coalesce(nullif(p_data ->> 'currency', ''), 'PEN'), method = p_data ->> 'method',
           notes = nullif(trim(p_data ->> 'notes'), '')
     where id = p_id;
  end if;
  return jsonb_build_object('id', v_id, 'number', v_number);
end;
$$;

create or replace function public.void_expense(p_id uuid, p_reason text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org uuid := public.current_org_id();
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede anular gastos.';
  end if;
  if length(trim(coalesce(p_reason, ''))) = 0 then
    raise exception 'Indique el motivo de la anulación.';
  end if;
  update public.expenses
     set voided = true, voided_at = now(), voided_by = auth.uid(), void_reason = trim(p_reason)
   where id = p_id and org_id = v_org and not voided;
  if not found then
    raise exception 'Gasto no encontrado o ya anulado.';
  end if;
end;
$$;

-- ---------------------------------------------------------------------
-- Préstamos
-- ---------------------------------------------------------------------
create table public.loans (
  id                uuid primary key default gen_random_uuid(),
  org_id            uuid not null references public.organizations (id) on delete cascade,
  branch_id         uuid not null references public.branches (id),
  number            text not null,
  beneficiary_type  text not null check (beneficiary_type in ('EMPLEADO', 'JOYERO')),
  jeweler_id        uuid references public.jewelers (id),
  profile_id        uuid references public.profiles (id),
  beneficiary_name  text not null check (length(trim(beneficiary_name)) > 0),
  document_number   text,
  loan_date         date not null default current_date,
  amount            numeric(12, 2) not null check (amount > 0),
  currency          text not null default 'PEN' check (currency in ('PEN', 'USD')),
  installments      integer not null default 1 check (installments between 1 and 60),
  method            text not null check (method in ('EFECTIVO', 'YAPE', 'PLIN', 'TRANSFERENCIA', 'TARJETA', 'CHEQUE', 'OTRO')),
  reason            text not null check (length(trim(reason)) > 0),
  amount_paid       numeric(12, 2) not null default 0,
  balance           numeric(12, 2) generated always as (amount - amount_paid) stored,
  voided            boolean not null default false,
  voided_at         timestamptz,
  voided_by         uuid references public.profiles (id),
  void_reason       text,
  created_by        uuid references public.profiles (id),
  created_at        timestamptz not null default now(),
  unique (org_id, number),
  constraint loans_jeweler check ((beneficiary_type = 'JOYERO') = (jeweler_id is not null))
);
create index loans_org_idx on public.loans (org_id, loan_date);
create index loans_jeweler_idx on public.loans (jeweler_id) where jeweler_id is not null;
create trigger aa_subscription_guard before insert or update or delete on public.loans
  for each row execute function public.enforce_org_writable();

create table public.loan_payments (
  id            uuid primary key default gen_random_uuid(),
  org_id        uuid not null references public.organizations (id) on delete cascade,
  loan_id       uuid not null references public.loans (id),
  number        text not null,
  payment_date  date not null default current_date,
  amount        numeric(12, 2) not null check (amount > 0),
  method        text not null check (method in ('EFECTIVO', 'YAPE', 'PLIN', 'TRANSFERENCIA', 'TARJETA', 'CHEQUE',
                                                'DESCUENTO_PLANILLA', 'DESCUENTO_PAGO_JOYERO', 'OTRO')),
  reference     text,
  voided        boolean not null default false,
  voided_at     timestamptz,
  voided_by     uuid references public.profiles (id),
  void_reason   text,
  created_by    uuid references public.profiles (id),
  created_at    timestamptz not null default now(),
  unique (org_id, number)
);
create index loan_payments_loan_idx on public.loan_payments (loan_id);
create index loan_payments_org_date_idx on public.loan_payments (org_id, payment_date);
create trigger aa_subscription_guard before insert or update or delete on public.loan_payments
  for each row execute function public.enforce_org_writable();

create or replace function public.recalc_loan(p_loan_id uuid)
returns void
language sql
security definer
set search_path = public
as $$
  update public.loans
     set amount_paid = coalesce((select sum(amount) from public.loan_payments
                                  where loan_id = p_loan_id and not voided), 0)
   where id = p_loan_id;
$$;

-- p_data: {beneficiary_type, jeweler_id, profile_id, beneficiary_name, document_number, loan_date, amount,
-- currency, installments, method, reason, branch_id}
create or replace function public.register_loan(p_data jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org     uuid := public.current_org_id();
  v_id      uuid := gen_random_uuid();
  v_number  text;
  v_type    text := p_data ->> 'beneficiary_type';
  v_jeweler uuid := nullif(p_data ->> 'jeweler_id', '')::uuid;
  v_profile uuid := nullif(p_data ->> 'profile_id', '')::uuid;
  v_name    text := nullif(trim(p_data ->> 'beneficiary_name'), '');
  v_doc     text := nullif(trim(p_data ->> 'document_number'), '');
  v_branch  uuid := coalesce(nullif(p_data ->> 'branch_id', '')::uuid, public.default_branch_id(v_org));
  v_date    date := coalesce(nullif(p_data ->> 'loan_date', '')::date, current_date);
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede registrar préstamos.';
  end if;
  if not public.has_branch_access(v_branch) then
    raise exception 'Sucursal no válida.';
  end if;
  if v_type = 'JOYERO' then
    select full_name, coalesce(v_doc, document_number) into v_name, v_doc
      from public.jewelers where id = v_jeweler and org_id = v_org;
    if v_name is null then
      raise exception 'Seleccione un joyero válido.';
    end if;
    v_profile := null;
  elsif v_type = 'EMPLEADO' then
    v_jeweler := null;
    if v_profile is not null then
      select coalesce(v_name, full_name) into v_name from public.profiles where id = v_profile and org_id = v_org;
      if not found then
        raise exception 'Usuario no válido.';
      end if;
    end if;
    if v_name is null then
      raise exception 'Indique el nombre del trabajador.';
    end if;
  else
    raise exception 'Tipo de beneficiario no válido.';
  end if;
  if coalesce(nullif(p_data ->> 'amount', '')::numeric, 0) <= 0 then
    raise exception 'El monto debe ser mayor que cero.';
  end if;
  if length(trim(coalesce(p_data ->> 'reason', ''))) = 0 then
    raise exception 'Indique el motivo del préstamo.';
  end if;
  if v_date > current_date then
    raise exception 'La fecha del préstamo no puede ser futura.';
  end if;

  v_number := public.next_document_number(v_org, 'PR');
  insert into public.loans (id, org_id, branch_id, number, beneficiary_type, jeweler_id, profile_id, beneficiary_name,
                            document_number, loan_date, amount, currency, installments, method, reason, created_by)
  values (v_id, v_org, v_branch, v_number, v_type, v_jeweler, v_profile, v_name, v_doc, v_date,
          (p_data ->> 'amount')::numeric, coalesce(nullif(p_data ->> 'currency', ''), 'PEN'),
          coalesce(nullif(p_data ->> 'installments', '')::integer, 1), p_data ->> 'method', trim(p_data ->> 'reason'),
          auth.uid());
  return jsonb_build_object('id', v_id, 'number', v_number);
end;
$$;

create or replace function public.register_loan_payment(p_loan_id uuid, p_amount numeric, p_method text,
                                                        p_payment_date date default null, p_reference text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org     uuid := public.current_org_id();
  v_id      uuid := gen_random_uuid();
  v_number  text;
  l         public.loans%rowtype;
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede registrar abonos.';
  end if;
  select * into l from public.loans where id = p_loan_id and org_id = v_org for update;
  if not found then
    raise exception 'Préstamo no encontrado.';
  end if;
  if l.voided then
    raise exception 'El préstamo está anulado.';
  end if;
  if coalesce(p_amount, 0) <= 0 then
    raise exception 'El monto debe ser mayor que cero.';
  end if;
  if p_amount > l.balance then
    raise exception 'El abono (%) supera el saldo del préstamo (%).',
      public.format_money(p_amount, l.currency), public.format_money(l.balance, l.currency);
  end if;
  if coalesce(p_payment_date, current_date) > current_date then
    raise exception 'La fecha del abono no puede ser futura.';
  end if;

  v_number := public.next_document_number(v_org, 'AP');
  insert into public.loan_payments (id, org_id, loan_id, number, payment_date, amount, method, reference, created_by)
  values (v_id, v_org, p_loan_id, v_number, coalesce(p_payment_date, current_date), p_amount, p_method,
          nullif(trim(p_reference), ''), auth.uid());
  perform public.recalc_loan(p_loan_id);
  return jsonb_build_object('id', v_id, 'number', v_number);
end;
$$;

create or replace function public.void_loan_payment(p_id uuid, p_reason text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org  uuid := public.current_org_id();
  v_loan uuid;
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede anular abonos.';
  end if;
  if length(trim(coalesce(p_reason, ''))) = 0 then
    raise exception 'Indique el motivo de la anulación.';
  end if;
  update public.loan_payments
     set voided = true, voided_at = now(), voided_by = auth.uid(), void_reason = trim(p_reason)
   where id = p_id and org_id = v_org and not voided
  returning loan_id into v_loan;
  if v_loan is null then
    raise exception 'Abono no encontrado o ya anulado.';
  end if;
  perform public.recalc_loan(v_loan);
end;
$$;

-- Un préstamo solo se anula si no tiene abonos vigentes.
create or replace function public.void_loan(p_id uuid, p_reason text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org uuid := public.current_org_id();
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede anular préstamos.';
  end if;
  if length(trim(coalesce(p_reason, ''))) = 0 then
    raise exception 'Indique el motivo de la anulación.';
  end if;
  if exists (select 1 from public.loan_payments where loan_id = p_id and not voided) then
    raise exception 'Anule primero los abonos del préstamo.';
  end if;
  update public.loans
     set voided = true, voided_at = now(), voided_by = auth.uid(), void_reason = trim(p_reason)
   where id = p_id and org_id = v_org and not voided;
  if not found then
    raise exception 'Préstamo no encontrado o ya anulado.';
  end if;
end;
$$;

-- ---------------------------------------------------------------------
-- Estado de resultados (por caja) de un mes
-- ---------------------------------------------------------------------
create or replace function public.report_profit(p_year integer, p_month integer, p_branch_id uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_org    uuid := public.current_org_id();
  v_from   date := make_date(p_year, p_month, 1);
  v_to     date := (make_date(p_year, p_month, 1) + interval '1 month - 1 day')::date;
  v_result jsonb;
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede ver la utilidad.';
  end if;
  if p_branch_id is not null and not public.has_branch_access(p_branch_id) then
    raise exception 'Sucursal no válida.';
  end if;

  with
  income as (
    select p.method, p.currency, p.amount, public.to_pen(p.amount, p.currency, p.payment_date) as pen
      from public.payments p join public.orders o on o.id = p.order_id
     where p.org_id = v_org and not p.voided and p.payment_date between v_from and v_to
       and (p_branch_id is null or o.branch_id = p_branch_id)),
  labor as (
    select jp.currency, jp.amount, public.to_pen(jp.amount, jp.currency, jp.payment_date) as pen
      from public.jeweler_payments jp
     where jp.org_id = v_org and not jp.voided and jp.payment_date between v_from and v_to
       and (p_branch_id is null or jp.branch_id = p_branch_id)),
  spend as (
    select e.category, e.currency, e.amount, public.to_pen(e.amount, e.currency, e.expense_date) as pen
      from public.expenses e
     where e.org_id = v_org and not e.voided and e.expense_date between v_from and v_to
       and (p_branch_id is null or e.branch_id = p_branch_id)),
  lent as (
    select public.to_pen(l.amount, l.currency, l.loan_date) as pen
      from public.loans l
     where l.org_id = v_org and not l.voided and l.loan_date between v_from and v_to
       and (p_branch_id is null or l.branch_id = p_branch_id)),
  repaid as (
    select public.to_pen(lp.amount, l.currency, lp.payment_date) as pen
      from public.loan_payments lp join public.loans l on l.id = lp.loan_id
     where lp.org_id = v_org and not lp.voided and lp.payment_date between v_from and v_to
       and (p_branch_id is null or l.branch_id = p_branch_id)),
  totals as (
    select (select coalesce(sum(pen), 0) from income) as income,
           (select coalesce(sum(pen), 0) from labor)  as labor,
           (select coalesce(sum(pen), 0) from spend)  as expenses)
  select jsonb_build_object(
    'from', v_from, 'to', v_to,
    'income', t.income,
    'income_usd', (select coalesce(sum(amount), 0) from income where currency = 'USD'),
    'income_by_method', (select coalesce(jsonb_agg(jsonb_build_object('method', method, 'amount', amt) order by amt desc), '[]'::jsonb)
                           from (select method, sum(pen) amt from income group by method) x),
    'labor', t.labor,
    'gross_profit', t.income - t.labor,
    'expenses', t.expenses,
    'expenses_by_category', (select coalesce(jsonb_agg(jsonb_build_object('category', category, 'amount', amt, 'count', n)
                                                       order by amt desc), '[]'::jsonb)
                               from (select category, sum(pen) amt, count(*) n from spend group by category) x),
    'net_profit', t.income - t.labor - t.expenses,
    'margin', case when t.income > 0 then round((t.income - t.labor - t.expenses) / t.income * 100, 1) end,
    'loans_given', (select coalesce(sum(pen), 0) from lent),
    'loans_repaid', (select coalesce(sum(pen), 0) from repaid),
    'exchange_rate', (select sell from public.exchange_rate_on(v_to)))
    into v_result
    from totals t;
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------
-- RLS (escritura solo vía funciones)
-- ---------------------------------------------------------------------
alter table public.expenses      enable row level security;
alter table public.loans         enable row level security;
alter table public.loan_payments enable row level security;

create policy expenses_select on public.expenses for select to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE')
         and branch_id in (select public.current_branch_ids()));
create policy loans_select on public.loans for select to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE')
         and branch_id in (select public.current_branch_ids()));
create policy loan_payments_select on public.loan_payments for select to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE'));

-- ---------------------------------------------------------------------
-- Permisos
-- ---------------------------------------------------------------------
revoke execute on function public.recalc_loan(uuid) from public, anon, authenticated;
grant execute on function public.recalc_loan(uuid) to service_role;

do $$
declare
  f text;
begin
  foreach f in array array[
    'public.to_pen(numeric, text, date)',
    'public.save_expense(uuid, jsonb)',
    'public.void_expense(uuid, text)',
    'public.register_loan(jsonb)',
    'public.register_loan_payment(uuid, numeric, text, date, text)',
    'public.void_loan_payment(uuid, text)',
    'public.void_loan(uuid, text)',
    'public.report_profit(integer, integer, uuid)'
  ] loop
    execute format('revoke execute on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated, service_role', f);
  end loop;
end;
$$;

-- >>> 0020_vitrina_joyas_piedras.sql
-- =====================================================================
-- 0020_vitrina_joyas_piedras.sql
--   * Joyas terminadas en stock (vitrina): una fila por pieza.
--   * Piedras registradas una a una (diamantes y gemas de valor) con las
--     4C de GIA: quilates, color (D–Z), claridad (FL–I3) y talla
--     (Excelente–Pobre), más pulido, simetría, fluorescencia, medidas y
--     certificado. Las piedras pequeñas sin certificado (melee) siguen en
--     materiales por quilates.
--   * product_gems: piedras que lleva cada joya (una piedra registrada o
--     un grupo descrito: "12 brillantes 0.24 ct total").
--   * Venta: un pedido de tipo VENTA cuyo ítem apunta a la joya o a la
--     piedra (order_items.product_id / gem_id). Al guardar el pedido la
--     pieza queda RESERVADA; al entregarlo, VENDIDA; si se cancela, vuelve
--     a stock.
--   * Fotos en el bucket privado "products" (carpeta = empresa).
-- =====================================================================

-- Numeración: JY (joya) y PD (piedra), correlativo sin año (year = 0)
alter table public.document_sequences drop constraint document_sequences_doc_type_check;
alter table public.document_sequences
  add constraint document_sequences_doc_type_check
  check (doc_type in ('COT', 'PED', 'ENT', 'PRO', 'OP', 'RI', 'RE', 'GA', 'PR', 'AP', 'JY', 'PD'));

-- ---------------------------------------------------------------------
-- Joyas
-- ---------------------------------------------------------------------
create table public.products (
  id           uuid primary key default gen_random_uuid(),
  org_id       uuid not null default public.current_org_id() references public.organizations (id) on delete cascade,
  branch_id    uuid not null references public.branches (id),
  code         text not null,
  name         text not null check (length(trim(name)) > 0),
  category     text not null check (category in ('ANILLO', 'ARO_COMPROMISO', 'ARETES', 'COLLAR', 'CADENA', 'DIJE',
                                                 'PULSERA', 'BRAZALETE', 'GEMELOS', 'PRENDEDOR', 'RELOJ', 'OTRO')),
  material_id  uuid references public.materials (id),
  metal        text,                                  -- "Oro 18K", "Plata 925"
  metal_color  text check (metal_color in ('AMARILLO', 'BLANCO', 'ROSADO', 'BICOLOR', 'TRICOLOR')),
  weight_g     numeric(10, 2) check (weight_g is null or weight_g > 0),
  size         text,                                  -- talla del anillo, largo de la cadena
  description  text,
  cost         numeric(12, 2) not null default 0 check (cost >= 0),
  price        numeric(12, 2) not null check (price >= 0),
  currency     text not null default 'PEN' check (currency in ('PEN', 'USD')),
  photo_path   text,
  status       text not null default 'STOCK' check (status in ('STOCK', 'RESERVADO', 'VENDIDO', 'BAJA')),
  order_id     uuid references public.orders (id),    -- pedido que la reserva o la vendió
  sold_at      timestamptz,
  notes        text,
  created_by   uuid default auth.uid() references public.profiles (id),
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  unique (org_id, code)
);
create index products_org_status_idx on public.products (org_id, status, category);
create trigger products_updated_at before update on public.products
  for each row execute function public.set_updated_at();
create trigger aa_subscription_guard before insert or update or delete on public.products
  for each row execute function public.enforce_org_writable();

-- ---------------------------------------------------------------------
-- Piedras (una fila por piedra)
-- ---------------------------------------------------------------------
create table public.gems (
  id                  uuid primary key default gen_random_uuid(),
  org_id              uuid not null default public.current_org_id() references public.organizations (id) on delete cascade,
  branch_id           uuid not null references public.branches (id),
  code                text not null,
  gem_type            text not null default 'DIAMANTE'
                      check (gem_type in ('DIAMANTE', 'ESMERALDA', 'RUBI', 'ZAFIRO', 'TANZANITA', 'AMATISTA', 'TOPACIO',
                                          'AGUAMARINA', 'PERLA', 'OTRA')),
  shape               text not null check (shape in ('REDONDO', 'PRINCESA', 'OVALO', 'PERA', 'ESMERALDA', 'CORAZON',
                                                     'MARQUISE', 'COJIN', 'RADIANT', 'ASSCHER', 'BAGUETTE', 'TRILLION', 'OTRA')),
  carat               numeric(8, 3) not null check (carat > 0),
  color               text,              -- D…Z en diamantes; descripción libre en gemas de color
  clarity             text check (clarity in ('FL', 'IF', 'VVS1', 'VVS2', 'VS1', 'VS2', 'SI1', 'SI2', 'I1', 'I2', 'I3')),
  cut_grade           text check (cut_grade in ('EXCELENTE', 'MUY_BUENA', 'BUENA', 'REGULAR', 'POBRE')),
  polish              text check (polish in ('EXCELENTE', 'MUY_BUENA', 'BUENA', 'REGULAR', 'POBRE')),
  symmetry            text check (symmetry in ('EXCELENTE', 'MUY_BUENA', 'BUENA', 'REGULAR', 'POBRE')),
  fluorescence        text check (fluorescence in ('NINGUNA', 'DEBIL', 'MEDIA', 'FUERTE', 'MUY_FUERTE')),
  length_mm           numeric(6, 2) check (length_mm is null or length_mm > 0),
  width_mm            numeric(6, 2) check (width_mm is null or width_mm > 0),
  depth_mm            numeric(6, 2) check (depth_mm is null or depth_mm > 0),
  lab                 text check (lab in ('GIA', 'IGI', 'HRD', 'AGS', 'GCAL', 'OTRO')),
  certificate_number  text,
  origin              text not null default 'EMPRESA' check (origin in ('EMPRESA', 'CLIENTE')),
  customer_id         uuid references public.customers (id),     -- dueño si es del cliente
  cost                numeric(12, 2) not null default 0 check (cost >= 0),
  price               numeric(12, 2) not null default 0 check (price >= 0),
  currency            text not null default 'USD' check (currency in ('PEN', 'USD')),
  photo_path          text,
  status              text not null default 'STOCK'
                      check (status in ('STOCK', 'RESERVADA', 'MONTADA', 'VENDIDA', 'DEVUELTA', 'BAJA')),
  product_id          uuid references public.products (id),      -- joya en la que está montada
  order_id            uuid references public.orders (id),
  sold_at             timestamptz,
  notes               text,
  created_by          uuid default auth.uid() references public.profiles (id),
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now(),
  unique (org_id, code),
  constraint gems_diamond_color check (gem_type <> 'DIAMANTE' or color is null or color ~ '^[D-Z]$'),
  constraint gems_customer check ((origin = 'CLIENTE') = (customer_id is not null))
);
create index gems_org_status_idx on public.gems (org_id, status, gem_type);
create unique index gems_certificate_uidx on public.gems (org_id, lab, certificate_number) where certificate_number is not null;
create trigger gems_updated_at before update on public.gems
  for each row execute function public.set_updated_at();
create trigger aa_subscription_guard before insert or update or delete on public.gems
  for each row execute function public.enforce_org_writable();

-- Piedras de cada joya
create table public.product_gems (
  id           uuid primary key default gen_random_uuid(),
  org_id       uuid not null default public.current_org_id() references public.organizations (id) on delete cascade,
  product_id   uuid not null references public.products (id) on delete cascade,
  gem_id       uuid references public.gems (id),
  role         text not null default 'CENTRAL' check (role in ('CENTRAL', 'LATERAL', 'PAVE', 'OTRA')),
  description  text,                           -- para grupos sin registro individual
  quantity     integer not null default 1 check (quantity > 0),
  total_carat  numeric(8, 3) check (total_carat is null or total_carat > 0),
  constraint product_gems_what check (gem_id is not null or length(trim(coalesce(description, ''))) > 0)
);
create index product_gems_product_idx on public.product_gems (product_id);
create unique index product_gems_gem_uidx on public.product_gems (gem_id) where gem_id is not null;
create trigger aa_subscription_guard before insert or update or delete on public.product_gems
  for each row execute function public.enforce_org_writable();

-- Código automático (JY-000001 / PD-000001) si no se indica uno
create or replace function public.inventory_before_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_prefix text := case tg_table_name when 'products' then 'JY' else 'PD' end;
  v_next   integer;
begin
  new.branch_id := coalesce(new.branch_id, public.default_branch_id(new.org_id));
  if nullif(trim(new.code), '') is null then
    insert into public.document_sequences as s (org_id, doc_type, year, last_value)
    values (new.org_id, v_prefix, 0, 1)
    on conflict (org_id, doc_type, year) do update set last_value = s.last_value + 1
    returning last_value into v_next;
    new.code := v_prefix || '-' || lpad(v_next::text, 6, '0');
  else
    new.code := upper(trim(new.code));
  end if;
  return new;
end;
$$;
create trigger products_before_insert before insert on public.products
  for each row execute function public.inventory_before_insert();
create trigger gems_before_insert before insert on public.gems
  for each row execute function public.inventory_before_insert();

-- Montar / desmontar una piedra registrada en una joya
create or replace function public.product_gems_sync()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op in ('UPDATE', 'DELETE') and old.gem_id is not null then
    update public.gems set status = 'STOCK', product_id = null
     where id = old.gem_id and product_id = old.product_id and status = 'MONTADA';
  end if;
  if tg_op in ('INSERT', 'UPDATE') and new.gem_id is not null then
    if not exists (select 1 from public.gems
                    where id = new.gem_id and org_id = new.org_id
                      and (status = 'STOCK' or (status = 'MONTADA' and product_id = new.product_id))) then
      raise exception 'La piedra no está disponible en stock.';
    end if;
    update public.gems set status = 'MONTADA', product_id = new.product_id where id = new.gem_id;
  end if;
  return null;
end;
$$;
create trigger product_gems_sync after insert or update or delete on public.product_gems
  for each row execute function public.product_gems_sync();

-- ---------------------------------------------------------------------
-- Venta desde pedidos
-- ---------------------------------------------------------------------
alter table public.order_items
  add column product_id uuid references public.products (id),
  add column gem_id     uuid references public.gems (id),
  add constraint order_items_one_piece check (product_id is null or gem_id is null),
  add constraint order_items_piece_qty check ((product_id is null and gem_id is null) or quantity = 1);
create index order_items_product_idx on public.order_items (product_id) where product_id is not null;
create index order_items_gem_idx on public.order_items (gem_id) where gem_id is not null;

create or replace function public.order_items_inventory_sync()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op in ('UPDATE', 'DELETE') then
    if old.product_id is not null then
      update public.products set status = 'STOCK', order_id = null
       where id = old.product_id and order_id = old.order_id and status = 'RESERVADO';
    end if;
    if old.gem_id is not null then
      update public.gems set status = 'STOCK', order_id = null
       where id = old.gem_id and order_id = old.order_id and status = 'RESERVADA';
    end if;
  end if;

  if tg_op in ('INSERT', 'UPDATE') then
    if new.product_id is not null then
      update public.products set status = 'RESERVADO', order_id = new.order_id
       where id = new.product_id and org_id = new.org_id
         and (status = 'STOCK' or (status = 'RESERVADO' and order_id = new.order_id));
      if not found then
        raise exception 'La joya % ya no está disponible en vitrina.',
          coalesce((select code from public.products where id = new.product_id), '');
      end if;
    end if;
    if new.gem_id is not null then
      update public.gems set status = 'RESERVADA', order_id = new.order_id
       where id = new.gem_id and org_id = new.org_id
         and (status = 'STOCK' or (status = 'RESERVADA' and order_id = new.order_id));
      if not found then
        raise exception 'La piedra % ya no está disponible.',
          coalesce((select code from public.gems where id = new.gem_id), '');
      end if;
    end if;
  end if;
  return null;
end;
$$;
create trigger order_items_inventory_sync after insert or update or delete on public.order_items
  for each row execute function public.order_items_inventory_sync();

-- Al entregar: vendida. Al cancelar: vuelve a stock. Al reabrir una entrega: reservada otra vez.
create or replace function public.orders_inventory_status()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.status in ('ENTREGADO', 'CERRADO') and old.status not in ('ENTREGADO', 'CERRADO') then
    update public.products set status = 'VENDIDO', sold_at = now() where order_id = new.id and status = 'RESERVADO';
    update public.gems set status = 'VENDIDA', sold_at = now() where order_id = new.id and status = 'RESERVADA';
    -- Las piedras montadas en la joya vendida se van con ella.
    update public.gems g set status = 'VENDIDA', sold_at = now(), order_id = new.id
      from public.products p
     where p.order_id = new.id and g.product_id = p.id and g.status = 'MONTADA';
  elsif new.status = 'CANCELADO' then
    update public.products set status = 'STOCK', order_id = null, sold_at = null
     where order_id = new.id and status in ('RESERVADO', 'VENDIDO');
    update public.gems g set status = case when g.product_id is not null then 'MONTADA' else 'STOCK' end,
                             order_id = null, sold_at = null
     where g.order_id = new.id and g.status in ('RESERVADA', 'VENDIDA');
  elsif old.status in ('ENTREGADO', 'CERRADO') and new.status not in ('ENTREGADO', 'CERRADO') then
    update public.products set status = 'RESERVADO', sold_at = null where order_id = new.id and status = 'VENDIDO';
    update public.gems g set status = case when g.product_id is not null then 'MONTADA' else 'RESERVADA' end, sold_at = null
     where g.order_id = new.id and g.status = 'VENDIDA';
  elsif old.status = 'CANCELADO' then
    -- Reapertura: vuelve a reservar las piezas de sus ítems (falla si ya se vendieron en otro pedido).
    update public.order_items set product_id = product_id where order_id = new.id and (product_id is not null or gem_id is not null);
  end if;
  return null;
end;
$$;
create trigger orders_inventory_status after update of status on public.orders
  for each row when (new.status is distinct from old.status)
  execute function public.orders_inventory_status();

-- save_order: ahora guarda la joya o piedra de cada ítem
create or replace function public.save_order(p_id uuid, p_header jsonb, p_items jsonb)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  v_id uuid := p_id;
  v_currency text := coalesce(nullif(p_header ->> 'currency', ''), 'PEN');
begin
  if jsonb_array_length(coalesce(p_items, '[]'::jsonb)) = 0 then
    raise exception 'El pedido debe tener al menos un ítem.';
  end if;
  if v_currency not in ('PEN', 'USD') then
    raise exception 'Moneda no válida.';
  end if;

  if v_id is null then
    insert into public.orders (branch_id, customer_id, service_type_id, priority, title, description, main_material,
                               estimated_weight, stone, size, notes, assigned_to, start_date, due_date, tax_rate, currency)
    values (nullif(p_header ->> 'branch_id', '')::uuid,
            (p_header ->> 'customer_id')::uuid, (p_header ->> 'service_type_id')::uuid,
            coalesce(p_header ->> 'priority', 'MEDIA'), p_header ->> 'title', p_header ->> 'description',
            p_header ->> 'main_material', (p_header ->> 'estimated_weight')::numeric, p_header ->> 'stone',
            p_header ->> 'size', p_header ->> 'notes', nullif(p_header ->> 'assigned_to', '')::uuid,
            coalesce((p_header ->> 'start_date')::date, current_date), (p_header ->> 'due_date')::date,
            coalesce((p_header ->> 'tax_rate')::numeric, 18), v_currency)
    returning id into v_id;
  else
    if exists (select 1 from public.orders where id = v_id and currency <> v_currency)
       and exists (select 1 from public.payments where order_id = v_id and not voided) then
      raise exception 'No se puede cambiar la moneda de un pedido con pagos registrados.';
    end if;
    update public.orders
       set branch_id = coalesce(nullif(p_header ->> 'branch_id', '')::uuid, branch_id),
           customer_id = (p_header ->> 'customer_id')::uuid,
           service_type_id = (p_header ->> 'service_type_id')::uuid,
           priority = coalesce(p_header ->> 'priority', priority),
           title = p_header ->> 'title',
           description = p_header ->> 'description',
           main_material = p_header ->> 'main_material',
           estimated_weight = (p_header ->> 'estimated_weight')::numeric,
           stone = p_header ->> 'stone',
           size = p_header ->> 'size',
           notes = p_header ->> 'notes',
           assigned_to = nullif(p_header ->> 'assigned_to', '')::uuid,
           start_date = coalesce((p_header ->> 'start_date')::date, start_date),
           due_date = (p_header ->> 'due_date')::date,
           tax_rate = coalesce((p_header ->> 'tax_rate')::numeric, tax_rate),
           currency = v_currency
     where id = v_id;
    if not found then
      raise exception 'Pedido no encontrado o sin permisos.';
    end if;
    delete from public.order_items where order_id = v_id;
  end if;

  insert into public.order_items (order_id, position, description, detail, material_id, material_name,
                                  quantity, unit, weight, unit_price, discount, product_id, gem_id)
  select v_id, (i.ord - 1)::integer, i.item ->> 'description', i.item ->> 'detail',
         nullif(i.item ->> 'material_id', '')::uuid, i.item ->> 'material_name',
         (i.item ->> 'quantity')::numeric, coalesce(i.item ->> 'unit', 'und'),
         nullif(i.item ->> 'weight', '')::numeric,
         (i.item ->> 'unit_price')::numeric, coalesce((i.item ->> 'discount')::numeric, 0),
         nullif(i.item ->> 'product_id', '')::uuid, nullif(i.item ->> 'gem_id', '')::uuid
    from jsonb_array_elements(p_items) with ordinality as i(item, ord);

  return v_id;
end;
$$;

-- ---------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------
alter table public.products     enable row level security;
alter table public.gems         enable row level security;
alter table public.product_gems enable row level security;

-- Lectura: todo el personal comercial y de taller; el costo lo oculta la app a quien no es ADMIN/GERENTE.
create policy products_select on public.products for select to authenticated
  using (org_id = public.current_org_id() and branch_id in (select public.current_branch_ids()));
create policy products_insert on public.products for insert to authenticated
  with check (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE')
              and branch_id in (select public.current_branch_ids()));
-- Estado y pedido los cambian solo los triggers (SECURITY DEFINER); BAJA sí puede marcarla el usuario.
create policy products_update on public.products for update to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE'))
  with check (org_id = public.current_org_id() and branch_id in (select public.current_branch_ids()));

create policy gems_select on public.gems for select to authenticated
  using (org_id = public.current_org_id() and branch_id in (select public.current_branch_ids()));
create policy gems_insert on public.gems for insert to authenticated
  with check (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE')
              and branch_id in (select public.current_branch_ids()));
create policy gems_update on public.gems for update to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE'))
  with check (org_id = public.current_org_id() and branch_id in (select public.current_branch_ids()));

create policy product_gems_select on public.product_gems for select to authenticated
  using (org_id = public.current_org_id());
create policy product_gems_write on public.product_gems for all to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE'))
  with check (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE')
              and exists (select 1 from public.products p where p.id = product_id and p.org_id = public.current_org_id()));

-- El usuario no cambia a mano status/order_id/sold_at salvo dar de baja o reactivar una pieza en stock.
create or replace function public.inventory_protect_status()
returns trigger
language plpgsql
as $$
begin
  if current_user in ('authenticated', 'anon')
     and (new.status, new.order_id, new.sold_at) is distinct from (old.status, old.order_id, old.sold_at)
     and not (new.order_id is not distinct from old.order_id and new.sold_at is not distinct from old.sold_at
              and old.status in ('STOCK', 'BAJA') and new.status in ('STOCK', 'BAJA')) then
    raise exception 'El estado de la pieza lo cambian los pedidos (reserva, venta o cancelación).';
  end if;
  return new;
end;
$$;
create trigger products_protect_status before update on public.products
  for each row execute function public.inventory_protect_status();
create trigger gems_protect_status before update on public.gems
  for each row execute function public.inventory_protect_status();

-- ---------------------------------------------------------------------
-- Fotos (bucket privado; la primera carpeta es el id de la empresa)
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('products', 'products', false, 5242880, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do nothing;

create policy products_files_select on storage.objects for select to authenticated
  using (bucket_id = 'products' and (storage.foldername(name))[1] = public.current_org_id()::text);
create policy products_files_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'products' and (storage.foldername(name))[1] = public.current_org_id()::text
              and public.has_role('ADMIN', 'GERENTE'));
create policy products_files_delete on storage.objects for delete to authenticated
  using (bucket_id = 'products' and (storage.foldername(name))[1] = public.current_org_id()::text
         and public.has_role('ADMIN', 'GERENTE'));

revoke execute on function public.inventory_before_insert() from public, anon, authenticated;
revoke execute on function public.product_gems_sync() from public, anon, authenticated;
revoke execute on function public.order_items_inventory_sync() from public, anon, authenticated;
revoke execute on function public.orders_inventory_status() from public, anon, authenticated;
revoke execute on function public.inventory_protect_status() from public, anon, authenticated;

-- >>> 0021_actas_recepcion_reparaciones.sql
-- =====================================================================
-- 0021_actas_recepcion_reparaciones.sql
--   * Origen del material del pedido: EMPRESA, CLIENTE o MIXTO.
--   * Acta de recepción (AR): constancia de lo que el cliente deja en la
--     empresa, con detalle (descripción, ley, cantidad, peso), estado en
--     que se recibe y firma.
--       - MATERIAL: materia prima del cliente para fabricar su joya. Cada
--         línea con material y peso genera la ENTRADA de material del
--         cliente del pedido (saldo en order_client_materials).
--       - REPARACION: pieza del cliente para reparar, con el daño
--         reportado, el peso de entrada y, al devolverla, el de salida.
--   * register_repair(): crea en un paso el pedido de tipo Reparación y su
--     acta.
-- =====================================================================

alter table public.document_sequences drop constraint document_sequences_doc_type_check;
alter table public.document_sequences
  add constraint document_sequences_doc_type_check
  check (doc_type in ('COT', 'PED', 'ENT', 'PRO', 'OP', 'RI', 'RE', 'GA', 'PR', 'AP', 'JY', 'PD', 'AR'));

alter table public.orders
  add column material_source text not null default 'EMPRESA' check (material_source in ('EMPRESA', 'CLIENTE', 'MIXTO'));

create table public.customer_receipts (
  id                uuid primary key default gen_random_uuid(),
  org_id            uuid not null references public.organizations (id) on delete cascade,
  branch_id         uuid not null references public.branches (id),
  number            text not null,
  order_id          uuid not null references public.orders (id),
  customer_id       uuid not null references public.customers (id),
  kind              text not null check (kind in ('MATERIAL', 'REPARACION')),
  received_at       timestamptz not null default now(),
  delivered_by      text,               -- quien entrega, si no es el cliente
  delivered_by_doc  text,
  reported_issue    text,               -- daño o trabajo pedido (reparación)
  condition_notes   text,               -- estado en que se recibe: rayones, piedras faltantes...
  signature_path    text,
  returned_at       timestamptz,        -- devolución de la pieza o del sobrante
  returned_weight   numeric(10, 2) check (returned_weight is null or returned_weight > 0),
  return_notes      text,
  voided            boolean not null default false,
  voided_at         timestamptz,
  voided_by         uuid references public.profiles (id),
  void_reason       text,
  created_by        uuid references public.profiles (id),
  created_at        timestamptz not null default now(),
  unique (org_id, number)
);
create index customer_receipts_order_idx on public.customer_receipts (order_id);
create index customer_receipts_org_idx on public.customer_receipts (org_id, kind, received_at desc);
create trigger aa_subscription_guard before insert or update or delete on public.customer_receipts
  for each row execute function public.enforce_org_writable();

create table public.customer_receipt_items (
  id           uuid primary key default gen_random_uuid(),
  org_id       uuid not null references public.organizations (id) on delete cascade,
  receipt_id   uuid not null references public.customer_receipts (id) on delete cascade,
  position     integer not null default 0,
  description  text not null check (length(trim(description)) > 0),
  material_id  uuid references public.materials (id),
  purity       text,
  quantity     integer not null default 1 check (quantity > 0),
  weight_g     numeric(10, 2) check (weight_g is null or weight_g > 0),
  carats       numeric(8, 3) check (carats is null or carats > 0),
  movement_id  uuid references public.material_movements (id)
);
create index customer_receipt_items_receipt_idx on public.customer_receipt_items (receipt_id, position);

-- Peso total de la pieza al recibirla (suma de las líneas)
create or replace function public.weight_in(public.customer_receipts)
returns numeric
language sql
stable
set search_path = public
as $$
  select sum(weight_g) from public.customer_receipt_items where receipt_id = $1.id;
$$;

-- ---------------------------------------------------------------------
-- Registrar un acta. p_data: {received_at, delivered_by, delivered_by_doc, reported_issue, condition_notes}
-- p_items: [{description, material_id, purity, quantity, weight_g, carats}]
-- ---------------------------------------------------------------------
create or replace function public.register_customer_receipt(p_order_id uuid, p_kind text, p_data jsonb, p_items jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org     uuid := public.current_org_id();
  v_id      uuid := gen_random_uuid();
  v_number  text;
  o         public.orders%rowtype;
  it        record;
  v_unit    text;
  v_qty     numeric;
  v_mov     uuid;
  v_metal   boolean := false;
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE', 'VENDEDOR') then
    raise exception 'No tiene permisos para registrar actas de recepción.';
  end if;
  if not public.can_view_order(p_order_id) then
    raise exception 'Pedido no encontrado o sin permisos.';
  end if;
  perform public.assert_order_editable(p_order_id);
  if p_kind not in ('MATERIAL', 'REPARACION') then
    raise exception 'Tipo de acta no válido.';
  end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Detalle al menos una pieza o material recibido.';
  end if;
  if exists (select 1 from jsonb_array_elements(p_items) x where length(trim(coalesce(x ->> 'description', ''))) = 0) then
    raise exception 'Cada línea debe tener una descripción.';
  end if;
  if exists (select 1 from jsonb_array_elements(p_items) x
              where nullif(x ->> 'material_id', '') is not null
                and not exists (select 1 from public.materials m where m.id = (x ->> 'material_id')::uuid and m.org_id = v_org)) then
    raise exception 'Material no encontrado.';
  end if;

  select * into o from public.orders where id = p_order_id;
  v_number := public.next_document_number(v_org, 'AR');
  insert into public.customer_receipts (id, org_id, branch_id, number, order_id, customer_id, kind, received_at,
                                        delivered_by, delivered_by_doc, reported_issue, condition_notes, created_by)
  values (v_id, v_org, o.branch_id, v_number, p_order_id, o.customer_id, p_kind,
          coalesce(nullif(p_data ->> 'received_at', '')::timestamptz, now()),
          nullif(trim(p_data ->> 'delivered_by'), ''), nullif(trim(p_data ->> 'delivered_by_doc'), ''),
          nullif(trim(p_data ->> 'reported_issue'), ''), nullif(trim(p_data ->> 'condition_notes'), ''), auth.uid());

  for it in select x.item, x.ord from jsonb_array_elements(p_items) with ordinality as x(item, ord) loop
    v_mov := null;
    -- Materia prima del cliente: entra al saldo del cliente en el pedido (no al stock de la empresa)
    if p_kind = 'MATERIAL' and nullif(it.item ->> 'material_id', '') is not null then
      select unit into v_unit from public.materials where id = (it.item ->> 'material_id')::uuid;
      v_qty := case v_unit when 'g' then nullif(it.item ->> 'weight_g', '')::numeric
                           when 'ct' then nullif(it.item ->> 'carats', '')::numeric
                           else nullif(it.item ->> 'quantity', '')::numeric end;
      if coalesce(v_qty, 0) > 0 then
        insert into public.material_movements (org_id, material_id, branch_id, order_id, movement_type, ownership,
                                               quantity, notes, created_by)
        values (v_org, (it.item ->> 'material_id')::uuid, o.branch_id, p_order_id, 'ENTRADA', 'CLIENTE', v_qty,
                'Acta de recepción ' || v_number || ': ' || trim(it.item ->> 'description'), auth.uid())
        returning id into v_mov;
        v_metal := true;
      end if;
    end if;

    insert into public.customer_receipt_items (org_id, receipt_id, position, description, material_id, purity,
                                               quantity, weight_g, carats, movement_id)
    values (v_org, v_id, (it.ord - 1)::integer, trim(it.item ->> 'description'),
            nullif(it.item ->> 'material_id', '')::uuid, nullif(trim(it.item ->> 'purity'), ''),
            coalesce(nullif(it.item ->> 'quantity', '')::integer, 1), nullif(it.item ->> 'weight_g', '')::numeric,
            nullif(it.item ->> 'carats', '')::numeric, v_mov);
  end loop;

  if p_kind = 'MATERIAL' and o.material_source = 'EMPRESA' then
    update public.orders set material_source = 'CLIENTE' where id = p_order_id;
  end if;

  perform public.log_order_event(p_order_id, 'MATERIAL',
    public.current_user_name() || ' registró el acta de recepción ' || v_number ||
    case when p_kind = 'REPARACION' then ' (pieza para reparación)' else ' (material del cliente)' end || '.',
    null, v_number);
  return jsonb_build_object('id', v_id, 'number', v_number, 'material_entries', v_metal);
end;
$$;

-- Devolución de la pieza reparada o del sobrante del material: peso de salida y notas.
create or replace function public.return_customer_receipt(p_id uuid, p_returned_weight numeric, p_notes text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org uuid := public.current_org_id();
  r     public.customer_receipts%rowtype;
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE', 'VENDEDOR') then
    raise exception 'No tiene permisos para registrar la devolución.';
  end if;
  select * into r from public.customer_receipts where id = p_id and org_id = v_org for update;
  if not found or r.voided then
    raise exception 'Acta no encontrada o anulada.';
  end if;
  if not public.can_view_order(r.order_id) then
    raise exception 'Pedido no encontrado o sin permisos.';
  end if;
  update public.customer_receipts
     set returned_at = now(), returned_weight = p_returned_weight, return_notes = nullif(trim(p_notes), '')
   where id = p_id;
  perform public.log_order_event(r.order_id, 'ENTREGA',
    public.current_user_name() || ' registró la devolución de lo recibido en el acta ' || r.number ||
    coalesce(' (peso de salida ' || trim(to_char(p_returned_weight, 'FM999G990D00')) || ' g)', '') || '.', null, r.number);
end;
$$;

create or replace function public.void_customer_receipt(p_id uuid, p_reason text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org uuid := public.current_org_id();
  r     public.customer_receipts%rowtype;
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede anular actas.';
  end if;
  if length(trim(coalesce(p_reason, ''))) = 0 then
    raise exception 'Indique el motivo de la anulación.';
  end if;
  select * into r from public.customer_receipts where id = p_id and org_id = v_org for update;
  if not found or r.voided then
    raise exception 'Acta no encontrada o ya anulada.';
  end if;
  if exists (select 1 from public.customer_receipt_items i where i.receipt_id = p_id and i.movement_id is not null) then
    raise exception 'El acta generó entradas de material del cliente: regularícelas con una devolución en Materiales antes de anularla.';
  end if;
  update public.customer_receipts
     set voided = true, voided_at = now(), voided_by = auth.uid(), void_reason = trim(p_reason)
   where id = p_id;
  perform public.log_order_event(r.order_id, 'MATERIAL',
    public.current_user_name() || ' anuló el acta de recepción ' || r.number || '. Motivo: ' || trim(p_reason) || '.', null, r.number);
end;
$$;

-- Firma del cliente en el acta (archivo en el bucket del pedido)
create or replace function public.set_customer_receipt_signature(p_id uuid, p_path text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order uuid;
begin
  select order_id into v_order from public.customer_receipts where id = p_id and org_id = public.current_org_id();
  if v_order is null or not public.can_view_order(v_order) or not public.has_role('ADMIN', 'GERENTE', 'VENDEDOR') then
    raise exception 'Acta no encontrada o sin permisos.';
  end if;
  if p_path is null or split_part(p_path, '/', 1) <> v_order::text then
    raise exception 'Archivo de firma no válido.';
  end if;
  update public.customer_receipts set signature_path = p_path where id = p_id;
end;
$$;

-- ---------------------------------------------------------------------
-- Reparación en un paso: pedido de tipo Reparación + acta de recepción
-- p_data: {customer_id, title, reported_issue, condition_notes, due_date, price, currency, branch_id,
--          delivered_by, delivered_by_doc}
-- p_items: líneas del acta (la pieza o piezas recibidas)
-- ---------------------------------------------------------------------
create or replace function public.register_repair(p_data jsonb, p_items jsonb)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v_service  uuid;
  v_order    uuid;
  v_receipt  jsonb;
  v_title    text := coalesce(nullif(trim(p_data ->> 'title'), ''), 'Reparación');
  v_issue    text := nullif(trim(p_data ->> 'reported_issue'), '');
begin
  if nullif(p_data ->> 'customer_id', '') is null then
    raise exception 'Seleccione el cliente.';
  end if;
  if v_issue is null then
    raise exception 'Describa el trabajo o daño a reparar.';
  end if;
  select id into v_service from public.service_types
   where org_id = public.current_org_id() and code = 'REPARACION' and active
   order by position limit 1;
  if v_service is null then
    raise exception 'No existe el tipo de servicio «Reparación» activo. Créelo en Configuración.';
  end if;

  v_order := public.save_order(null,
    jsonb_build_object('customer_id', p_data ->> 'customer_id', 'service_type_id', v_service,
                       'branch_id', p_data ->> 'branch_id', 'title', v_title, 'description', v_issue,
                       'due_date', nullif(p_data ->> 'due_date', ''), 'currency', coalesce(nullif(p_data ->> 'currency', ''), 'PEN'),
                       'priority', 'MEDIA', 'tax_rate', coalesce(nullif(p_data ->> 'tax_rate', ''), '0')),
    jsonb_build_array(jsonb_build_object('description', 'Reparación: ' || v_title, 'detail', left(v_issue, 500),
                                         'quantity', 1, 'unit', 'servicio',
                                         'unit_price', coalesce(nullif(p_data ->> 'price', '')::numeric, 0))));

  v_receipt := public.register_customer_receipt(v_order, 'REPARACION', p_data, p_items);
  return jsonb_build_object('order_id', v_order,
                            'order_number', (select number from public.orders where id = v_order),
                            'receipt_id', v_receipt ->> 'id', 'receipt_number', v_receipt ->> 'number');
end;
$$;

-- ---------------------------------------------------------------------
-- RLS (escritura solo vía funciones)
-- ---------------------------------------------------------------------
alter table public.customer_receipts      enable row level security;
alter table public.customer_receipt_items enable row level security;

create policy customer_receipts_select on public.customer_receipts for select to authenticated
  using (org_id = public.current_org_id() and public.can_view_order(order_id));
create policy customer_receipt_items_select on public.customer_receipt_items for select to authenticated
  using (org_id = public.current_org_id()
         and exists (select 1 from public.customer_receipts r where r.id = receipt_id and public.can_view_order(r.order_id)));

do $$
declare
  f text;
begin
  foreach f in array array[
    'public.weight_in(public.customer_receipts)',
    'public.register_customer_receipt(uuid, text, jsonb, jsonb)',
    'public.return_customer_receipt(uuid, numeric, text)',
    'public.void_customer_receipt(uuid, text)',
    'public.set_customer_receipt_signature(uuid, text)',
    'public.register_repair(jsonb, jsonb)'
  ] loop
    execute format('revoke execute on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated, service_role', f);
  end loop;
end;
$$;

-- >>> 0022_sin_saas.sql
-- =====================================================================
-- 0022_sin_saas.sql
-- La app deja de ser SaaS multiempresa con suscripción mensual
-- (decisión del 2026-11-03): es para una sola orfebrería (BRILLOS).
--   * Se eliminan planes, suscripciones, pagos de suscripción, solicitudes
--     de acceso y el superadministrador de plataforma.
--   * Se quitan el modo solo lectura por plan vencido y los límites de
--     usuarios y de sucursales por plan.
--   * Se conservan organizations/org_id (RLS por empresa) y las invitaciones,
--     que siguen siendo la única forma de dar de alta usuarios.
--   * El antiguo superadministrador (jjcastilloo79@gmail.com) pasa a ser
--     ADMIN de BRILLOS.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Modo solo lectura y cupos: triggers en todas las tablas
-- ---------------------------------------------------------------------
do $$
declare
  r record;
begin
  for r in
    select c.oid::regclass as tbl, t.tgname
      from pg_trigger t join pg_class c on c.oid = t.tgrelid
     where not t.tgisinternal
       and t.tgname in ('aa_subscription_guard', 'organizations_create_subscription', 'profiles_seat_limit')
  loop
    execute format('drop trigger %I on %s', r.tgname, r.tbl);
  end loop;
end;
$$;

drop policy if exists orders_files_insert on storage.objects;
create policy orders_files_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'orders' and public.can_access_order_file(name));

-- ---------------------------------------------------------------------
-- 2. RLS: la empresa ya no depende del estado de una suscripción
-- ---------------------------------------------------------------------
create or replace function public.current_org_id()
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select p.org_id from public.profiles p where p.id = auth.uid() and p.active;
$$;

drop policy if exists invitations_select on public.invitations;
create policy invitations_select on public.invitations for select to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN'));

-- ---------------------------------------------------------------------
-- 3. Funciones de negocio sin controles de plan (mismo cuerpo que su
--    última versión, sin el chequeo de vencimiento ni de cupos)
-- ---------------------------------------------------------------------
drop function if exists public.create_invitation(text, text, text);

-- (última versión: 0011_branches.sql)
create or replace function public.create_invitation(
  p_email text, p_full_name text, p_role text, p_branch_ids uuid[] default null)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org    uuid := public.current_org_id();
  v_email  text := lower(trim(p_email));
  v_id     uuid;
begin
  if v_org is null or not public.has_role('ADMIN') then
    raise exception 'Solo un administrador de la empresa puede invitar usuarios.';
  end if;
  if exists (select 1 from public.profiles where lower(email) = v_email) then
    raise exception 'Ese correo ya tiene una cuenta en el sistema.';
  end if;
  if exists (select 1 from unnest(coalesce(p_branch_ids, array[]::uuid[])) x
              where not exists (select 1 from public.branches b where b.id = x and b.org_id = v_org and b.active)) then
    raise exception 'Una de las sucursales indicadas no existe o está inactiva.';
  end if;
  update public.invitations set status = 'REVOKED'
   where org_id = v_org and lower(email) = v_email and status = 'PENDING';

  insert into public.invitations (org_id, email, full_name, role, branch_ids)
  values (v_org, v_email, nullif(trim(p_full_name), ''), p_role, nullif(p_branch_ids, array[]::uuid[]))
  returning id into v_id;
  return v_id;
end;
$$;

-- (última versión: 0011_branches.sql)
create or replace function public.set_branch_min_stock(p_material_id uuid, p_branch_id uuid, p_min_stock numeric)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org uuid := public.current_org_id();
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede configurar el stock mínimo.';
  end if;
  if coalesce(p_min_stock, -1) < 0 then
    raise exception 'El stock mínimo no puede ser negativo.';
  end if;
  if not exists (select 1 from public.materials where id = p_material_id and org_id = v_org)
     or not exists (select 1 from public.branches where id = p_branch_id and org_id = v_org) then
    raise exception 'Material o sucursal no encontrados.';
  end if;

  insert into public.material_stock (org_id, material_id, branch_id, min_stock)
  values (v_org, p_material_id, p_branch_id, p_min_stock)
  on conflict (material_id, branch_id)
  do update set min_stock = excluded.min_stock, updated_at = now();
end;
$$;

-- (última versión: 0012_taller_joyeros_precios.sql)
create or replace function public.issue_payment_receipt(p_payment_id uuid)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org      uuid := public.current_org_id();
  v_order    uuid;
  v_receipt  text;
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE', 'VENDEDOR') then
    raise exception 'No tiene permisos para emitir recibos.';
  end if;
  select order_id, receipt_number into v_order, v_receipt
    from public.payments where id = p_payment_id and org_id = v_org for update;
  if v_order is null or not public.can_view_order(v_order) then
    raise exception 'Pago no encontrado.';
  end if;
  if v_receipt is null then
    v_receipt := public.next_document_number(v_org, 'RI');
    update public.payments set receipt_number = v_receipt where id = p_payment_id;
  end if;
  return v_receipt;
end;
$$;

-- (última versión: 0012_taller_joyeros_precios.sql)
create or replace function public.issue_order_document(p_order_id uuid, p_doc_type text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org     uuid := public.current_org_id();
  v_number  text;
  v_order   text;
begin
  if p_doc_type not in ('PRO', 'OP') then
    raise exception 'Tipo de documento no válido.';
  end if;
  if v_org is null
     or (p_doc_type = 'PRO' and not public.has_role('ADMIN', 'GERENTE', 'VENDEDOR'))
     or (p_doc_type = 'OP' and not public.has_role('ADMIN', 'GERENTE', 'VENDEDOR', 'SUPERVISOR')) then
    raise exception 'No tiene permisos para emitir este documento.';
  end if;
  if not public.can_view_order(p_order_id) then
    raise exception 'Pedido no encontrado o sin permisos.';
  end if;

  select number, case when p_doc_type = 'PRO' then proforma_number else production_number end
    into v_order, v_number
    from public.orders where id = p_order_id for update;

  if v_number is null then
    v_number := public.next_document_number(v_org, p_doc_type);
    if p_doc_type = 'PRO' then
      update public.orders set proforma_number = v_number, proforma_issued_at = now() where id = p_order_id;
    else
      update public.orders set production_number = v_number, production_issued_at = now() where id = p_order_id;
    end if;
    perform public.log_order_event(p_order_id, 'DOCUMENTO',
      public.current_user_name() || ' emitió ' ||
      case when p_doc_type = 'PRO' then 'la proforma ' else 'la orden de producción ' end ||
      v_number || ' del pedido ' || v_order || '.', null, v_number);
  end if;
  return v_number;
end;
$$;

-- (última versión: 0011_branches.sql)
create or replace function public.branches_before_write()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_main_change boolean := coalesce(current_setting('app.branch_main_change', true), '') = 'on';
begin
  new.code := upper(trim(new.code));
  new.name := trim(new.name);

  if tg_op = 'INSERT' then
    -- La primera sucursal de la empresa es la principal; las demás nunca nacen como principal.
    new.is_main := not exists (select 1 from public.branches where org_id = new.org_id and is_main);
  else
    if new.org_id <> old.org_id then
      raise exception 'Una sucursal no puede cambiar de empresa.';
    end if;
    if new.is_main is distinct from old.is_main and not v_main_change then
      raise exception 'Para cambiar la sucursal principal use la opción «Marcar como principal».';
    end if;
  end if;

  if new.is_main and not new.active then
    raise exception 'La sucursal principal no se puede desactivar.';
  end if;

  if tg_op = 'UPDATE' and old.active and not new.active then
    if exists (select 1 from public.material_stock where branch_id = new.id and stock > 0) then
      raise exception 'La sucursal % todavía tiene stock de materiales. Trasládelo antes de desactivarla.', new.name;
    end if;
    if exists (select 1 from public.orders where branch_id = new.id
                 and status not in ('ENTREGADO', 'CERRADO', 'CANCELADO')) then
      raise exception 'La sucursal % tiene pedidos en curso. Termínelos o muévalos antes de desactivarla.', new.name;
    end if;
  end if;
  return new;
end;
$$;

-- (última versión: 0015_estados_de_cuenta.sql)
create or replace function public.statement_orgs_due(p_org uuid default null)
returns table (org_id uuid, statement_date date)
language sql
stable
security definer
set search_path = public
as $$
  select s.org_id, (now() at time zone 'America/Lima')::date
    from public.settings s
   where case when p_org is not null then s.org_id = p_org
              else s.daily_statements_enabled
                   and s.daily_statements_hour = extract(hour from now() at time zone 'America/Lima')::integer end;
$$;

-- (última versión: 0018_tipo_cambio_precio_oro.sql)
create or replace function public.refresh_market_rates_now()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede actualizar el tipo de cambio.';
  end if;
  return public.refresh_market_rates();
end;
$$;

-- (última versión: 0009_saas_platform.sql)
create or replace function public.invitation_for_sending(p_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select jsonb_build_object('id', i.id, 'email', i.email, 'full_name', i.full_name, 'org_id', i.org_id)
    from public.invitations i
   where i.id = p_id and i.status = 'PENDING'
     and i.org_id = public.current_org_id() and public.has_role('ADMIN');
$$;

-- (última versión: 0009_saas_platform.sql)
create or replace function public.revoke_invitation(p_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.invitations set status = 'REVOKED'
   where id = p_id and status = 'PENDING'
     and org_id = public.current_org_id() and public.has_role('ADMIN');
end;
$$;

-- Alta de usuarios: por invitación. Excepción: instalación vacía, donde el
-- primer usuario crea la organización y queda como ADMIN.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_inv     public.invitations%rowtype;
  v_org_id  uuid;
  v_name    text := coalesce(nullif(trim(new.raw_user_meta_data ->> 'full_name'), ''), split_part(new.email, '@', 1));
begin
  select * into v_inv from public.invitations
   where lower(email) = lower(new.email) and status = 'PENDING'
   order by created_at desc limit 1;

  if found then
    insert into public.profiles (id, org_id, full_name, email, role, active)
    values (new.id, v_inv.org_id, coalesce(nullif(trim(v_inv.full_name), ''), v_name), new.email, v_inv.role, true);

    insert into public.user_branches (org_id, user_id, branch_id)
    select v_inv.org_id, new.id, b.id
      from public.branches b
     where b.org_id = v_inv.org_id
       and (case when coalesce(cardinality(v_inv.branch_ids), 0) = 0 then b.is_main
                 else b.id = any (v_inv.branch_ids) end);
    if not found then
      insert into public.user_branches (org_id, user_id, branch_id)
      values (v_inv.org_id, new.id, public.main_branch_id(v_inv.org_id));
    end if;

    update public.invitations set status = 'ACCEPTED', accepted_at = now() where id = v_inv.id;
    return new;
  end if;

  if not exists (select 1 from public.organizations) then
    insert into public.organizations (name) values ('Mi Orfebrería') returning id into v_org_id;
    insert into public.settings (org_id) values (v_org_id);
    insert into public.profiles (id, org_id, full_name, email, role, active)
    values (new.id, v_org_id, v_name, new.email, 'ADMIN', true);
    insert into public.user_branches (org_id, user_id, branch_id)
    values (v_org_id, new.id, public.main_branch_id(v_org_id));
    return new;
  end if;

  raise exception 'El registro es solo por invitación. Pida a un administrador de la empresa que lo invite.';
end;
$$;

revoke execute on function public.handle_new_user() from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 4. El antiguo superadministrador pasa a ser ADMIN de la empresa (BRILLOS)
-- ---------------------------------------------------------------------
do $$
declare
  v_user  uuid;
  v_email text;
  v_org   uuid;
begin
  select id, email into v_user, v_email from auth.users where lower(email) = 'jjcastilloo79@gmail.com';
  -- La empresa de la app (BRILLOS): la única organización, o la más antigua si hubiera varias.
  select id into v_org from public.organizations
   order by (name ilike '%brillos%') desc, created_at limit 1;
  if v_user is null or v_org is null then
    raise notice 'No se encontró el usuario o la empresa BRILLOS: se omite el alta como ADMIN.';
    return;
  end if;

  insert into public.profiles (id, org_id, full_name, email, role, active)
  values (v_user, v_org, 'Juan José Castillo', v_email, 'ADMIN', true)
  on conflict (id) do update set org_id = excluded.org_id, role = 'ADMIN', active = true;

  delete from public.user_branches where user_id = v_user and org_id <> v_org;
  insert into public.user_branches (org_id, user_id, branch_id)
  select v_org, v_user, b.id from public.branches b
   where b.org_id = v_org and b.active
     and not exists (select 1 from public.user_branches ub where ub.user_id = v_user and ub.branch_id = b.id);
end;
$$;

-- ---------------------------------------------------------------------
-- 4b. Se elimina la empresa vacía "Casbernet" (pedido del 2026-11-03).
--     Solo si no tiene usuarios ni datos de negocio; si los tiene, no se borra.
-- ---------------------------------------------------------------------
do $$
declare
  v_org    uuid;
  v_tables text[];
  v_left   text[];
  v_pass   integer := 0;
  t        text;
  n        bigint;
begin
  select id into v_org from public.organizations where name ilike 'casbernet%';
  if v_org is null then
    raise notice 'No existe la empresa Casbernet.';
    return;
  end if;

  foreach t in array array['profiles', 'customers', 'quotations', 'orders', 'payments'] loop
    execute format('select count(*) from public.%I where org_id = $1', t) into n using v_org;
    if n > 0 then
      raise notice 'Casbernet tiene % fila(s) en %: no se borra.', n, t;
      return;
    end if;
  end loop;

  -- Tablas con org_id (catálogos sembrados, correlativos, sucursales, etc.)
  select array_agg(c.table_name::text) into v_tables
    from information_schema.columns c
    join information_schema.tables tb on tb.table_schema = c.table_schema and tb.table_name = c.table_name
   where c.table_schema = 'public' and c.column_name = 'org_id' and tb.table_type = 'BASE TABLE';

  -- Varias pasadas: el orden entre tablas depende de sus propias FK.
  loop
    v_pass := v_pass + 1;
    v_left := array[]::text[];
    foreach t in array v_tables loop
      begin
        execute format('delete from public.%I where org_id = $1', t) using v_org;
      exception when foreign_key_violation or raise_exception then
        v_left := v_left || t;
      end;
    end loop;
    exit when cardinality(v_left) = 0 or v_pass >= 10;
    v_tables := v_left;
  end loop;

  if cardinality(v_left) > 0 then
    raise exception 'No se pudo vaciar Casbernet; quedan datos en: %', array_to_string(v_left, ', ');
  end if;

  delete from public.organizations where id = v_org;
  raise notice 'Empresa Casbernet eliminada.';
end;
$$;

-- ---------------------------------------------------------------------
-- 5. Objetos de la plataforma SaaS (primero las tablas: sus políticas usan las funciones)
-- ---------------------------------------------------------------------
drop table if exists public.subscription_payments;
drop table if exists public.access_requests;
drop table if exists public.subscriptions;
drop table if exists public.plans;
drop table if exists public.platform_admins;

do $$
declare
  r record;
begin
  -- Algunas firmas cambiaron entre migraciones: se borran todas las sobrecargas.
  for r in
    select p.oid::regprocedure as sig
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.proname in (
         'platform_register_payment', 'platform_update_subscription', 'platform_approve_request',
         'platform_reject_request', 'platform_invite_admin', 'platform_organizations', 'platform_overview',
         'submit_access_request', 'my_subscription', 'subscription_reminders_due',
         'create_org_subscription', 'enforce_org_writable', 'enforce_seat_limit', 'access_requests_throttle',
         'org_can_write', 'org_access_state', 'org_seat_limit', 'org_seats_used', 'org_branch_limit',
         'assert_platform_admin', 'check_platform_admin', 'is_platform_admin', 'platform_owner_email')
  loop
    execute format('drop function %s', r.sig);
  end loop;
end;
$$;


-- Recordatorios de vencimiento, si se programaron con pg_cron
do $$
begin
  if exists (select 1 from pg_namespace where nspname = 'cron') then
    perform cron.unschedule(jobid) from cron.job
     where jobname ilike '%subscription%' or command ilike '%subscription-reminders%';
  end if;
end;
$$;

-- >>> 0023_bucket_ayuda.sql
-- =====================================================================
-- 0023 · Bucket público "ayuda": videos tutoriales de cada opción del menú
-- Rutas: videos/{modulo}.mp4 (p. ej. videos/customers.mp4)
-- Lectura pública (el reproductor de la ayuda usa la URL pública);
-- solo ADMIN sube, reemplaza o borra.
-- =====================================================================

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('ayuda', 'ayuda', true, 52428800, array['video/mp4'])
on conflict (id) do update
  set public = excluded.public,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "ayuda_insert_admin" on storage.objects;
create policy "ayuda_insert_admin" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'ayuda' and public.has_role('ADMIN'));

drop policy if exists "ayuda_update_admin" on storage.objects;
create policy "ayuda_update_admin" on storage.objects
  for update to authenticated
  using (bucket_id = 'ayuda' and public.has_role('ADMIN'))
  with check (bucket_id = 'ayuda' and public.has_role('ADMIN'));

drop policy if exists "ayuda_delete_admin" on storage.objects;
create policy "ayuda_delete_admin" on storage.objects
  for delete to authenticated
  using (bucket_id = 'ayuda' and public.has_role('ADMIN'));

-- Upsert de supabase-js necesita poder leer el objeto existente
drop policy if exists "ayuda_select_admin" on storage.objects;
create policy "ayuda_select_admin" on storage.objects
  for select to authenticated
  using (bucket_id = 'ayuda' and public.has_role('ADMIN'));

-- >>> 0024_vitrina_cantidad.sql
-- =====================================================================
-- 0024_vitrina_cantidad.sql
--   Cantidad en la vitrina: cada joya y cada piedra registrada tiene
--   unidades disponibles (products.quantity / gems.quantity).
--   * quantity = unidades disponibles para vender (no reservadas ni vendidas).
--   * Un ítem de pedido con joya o piedra puede llevar N unidades (entero):
--     al guardarlo se descuentan de la vitrina; al quitarlo o cancelar el
--     pedido vuelven; al reabrir un pedido cancelado se vuelven a tomar.
--   * El estado se calcula: STOCK mientras quedan unidades; con 0
--     unidades, RESERVADO/RESERVADA si hay un pedido abierto, VENDIDO/
--     VENDIDA si ya se entregó y BAJA si no hay pedido.
--   * Una piedra con certificado es única (cantidad 1). Solo se monta en
--     una joya una piedra registrada de 1 unidad, y una joya con piedras
--     registradas montadas es única (cantidad 1).
-- =====================================================================

alter table public.products add column quantity integer not null default 1 check (quantity >= 0);
alter table public.gems     add column quantity integer not null default 1 check (quantity >= 0);

-- Piezas existentes: las reservadas o vendidas ya no tienen unidades disponibles.
update public.products set quantity = 0 where status in ('RESERVADO', 'VENDIDO');
update public.gems     set quantity = 0 where status in ('RESERVADA', 'VENDIDA', 'DEVUELTA');

alter table public.gems
  add constraint gems_certificate_unique_qty check (certificate_number is null or quantity <= 1);

alter table public.order_items drop constraint order_items_piece_qty;
alter table public.order_items
  add constraint order_items_piece_qty
  check ((product_id is null and gem_id is null) or (quantity >= 1 and quantity = trunc(quantity)));

-- ---------------------------------------------------------------------
-- Estado calculado de una joya y de una piedra
-- ---------------------------------------------------------------------
create or replace function public.inventory_refresh_product(p_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_qty    integer;
  v_status text;
  v_order  uuid;
  v_open   boolean;
  v_new    text;
begin
  select quantity, status into v_qty, v_status from public.products where id = p_id;
  if not found or v_status = 'BAJA' then
    return;
  end if;

  -- Pedido más relevante: primero los abiertos, luego el más reciente.
  select oi.order_id, o.status not in ('ENTREGADO', 'CERRADO')
    into v_order, v_open
    from public.order_items oi
    join public.orders o on o.id = oi.order_id
   where oi.product_id = p_id and o.status <> 'CANCELADO'
   order by (o.status not in ('ENTREGADO', 'CERRADO')) desc, o.created_at desc
   limit 1;

  v_new := case when v_qty > 0 then 'STOCK'
                when v_open then 'RESERVADO'
                when v_order is not null then 'VENDIDO'
                else 'BAJA' end;

  update public.products
     set status = v_new,
         order_id = case when v_open or v_qty = 0 then v_order end,
         sold_at = case when v_new = 'VENDIDO' then coalesce(sold_at, now()) end
   where id = p_id
     and (status, order_id, sold_at) is distinct from
         (v_new, case when v_open or v_qty = 0 then v_order end,
          case when v_new = 'VENDIDO' then coalesce(sold_at, now()) end);

  -- Las piedras montadas siguen a la joya.
  if v_new = 'VENDIDO' then
    update public.gems set status = 'VENDIDA', sold_at = coalesce(sold_at, now()), order_id = v_order
     where product_id = p_id and status = 'MONTADA';
  else
    update public.gems set status = 'MONTADA', sold_at = null, order_id = null
     where product_id = p_id and status = 'VENDIDA';
  end if;
end;
$$;

create or replace function public.inventory_refresh_gem(p_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_qty     integer;
  v_status  text;
  v_product uuid;
  v_order   uuid;
  v_open    boolean;
  v_new     text;
begin
  select quantity, status, product_id into v_qty, v_status, v_product from public.gems where id = p_id;
  -- Las montadas siguen a su joya; las devueltas y las de baja no cambian solas.
  if not found or v_product is not null or v_status in ('BAJA', 'DEVUELTA', 'MONTADA') then
    return;
  end if;

  select oi.order_id, o.status not in ('ENTREGADO', 'CERRADO')
    into v_order, v_open
    from public.order_items oi
    join public.orders o on o.id = oi.order_id
   where oi.gem_id = p_id and o.status <> 'CANCELADO'
   order by (o.status not in ('ENTREGADO', 'CERRADO')) desc, o.created_at desc
   limit 1;

  v_new := case when v_qty > 0 then 'STOCK'
                when v_open then 'RESERVADA'
                when v_order is not null then 'VENDIDA'
                else 'BAJA' end;

  update public.gems
     set status = v_new,
         order_id = case when v_open or v_qty = 0 then v_order end,
         sold_at = case when v_new = 'VENDIDA' then coalesce(sold_at, now()) end
   where id = p_id
     and (status, order_id, sold_at) is distinct from
         (v_new, case when v_open or v_qty = 0 then v_order end,
          case when v_new = 'VENDIDA' then coalesce(sold_at, now()) end);
end;
$$;

-- Al cambiar la cantidad (o reactivar desde BAJA) se recalcula el estado.
create or replace function public.products_quantity_sync()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  -- Reponer unidades a una joya sin stock la reactiva.
  if tg_op = 'UPDATE' and old.quantity = 0 and new.quantity > 0 and new.status = 'BAJA' then
    update public.products set status = 'STOCK' where id = new.id;
    return null;
  end if;
  perform public.inventory_refresh_product(new.id);
  return null;
end;
$$;
create trigger products_quantity_sync after insert or update of quantity, status on public.products
  for each row execute function public.products_quantity_sync();

create or replace function public.gems_quantity_sync()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  -- Reponer unidades a una piedra sin stock la reactiva.
  if tg_op = 'UPDATE' and old.quantity = 0 and new.quantity > 0 and new.status = 'BAJA' then
    update public.gems set status = 'STOCK' where id = new.id;
    return null;
  end if;
  perform public.inventory_refresh_gem(new.id);
  return null;
end;
$$;
create trigger gems_quantity_sync after insert or update of quantity, status on public.gems
  for each row execute function public.gems_quantity_sync();

-- Una joya con piedras registradas montadas es una pieza única.
create or replace function public.products_check_quantity()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.quantity > 1 and exists (select 1 from public.product_gems where product_id = new.id and gem_id is not null) then
    raise exception 'Una joya con piedras registradas montadas es única: su cantidad debe ser 1.';
  end if;
  return new;
end;
$$;
create trigger products_check_quantity before update of quantity on public.products
  for each row execute function public.products_check_quantity();

-- ---------------------------------------------------------------------
-- Montar / desmontar: solo piedras de 1 unidad en joyas de 1 unidad
-- ---------------------------------------------------------------------
create or replace function public.product_gems_sync()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op in ('UPDATE', 'DELETE') and old.gem_id is not null then
    update public.gems set status = 'STOCK', product_id = null
     where id = old.gem_id and product_id = old.product_id and status = 'MONTADA';
  end if;
  if tg_op in ('INSERT', 'UPDATE') and new.gem_id is not null then
    if not exists (select 1 from public.gems
                    where id = new.gem_id and org_id = new.org_id
                      and (status = 'STOCK' or (status = 'MONTADA' and product_id = new.product_id))) then
      raise exception 'La piedra no está disponible en stock.';
    end if;
    if (select quantity from public.gems where id = new.gem_id) <> 1 then
      raise exception 'Solo se puede montar una piedra registrada de 1 unidad. Para un lote, describa el grupo de piedras.';
    end if;
    if (select quantity from public.products where id = new.product_id) > 1 then
      raise exception 'Una joya con piedras registradas montadas es única: su cantidad debe ser 1.';
    end if;
    update public.gems set status = 'MONTADA', product_id = new.product_id where id = new.gem_id;
  end if;
  return null;
end;
$$;

-- ---------------------------------------------------------------------
-- Ítems de pedido: descuentan y devuelven unidades
-- ---------------------------------------------------------------------
create or replace function public.order_items_inventory_sync()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_active boolean;
  v_avail  integer;
  v_code   text;
begin
  if tg_op in ('UPDATE', 'DELETE') and (old.product_id is not null or old.gem_id is not null) then
    -- Si el pedido ya no existe (borrado en cascada) las unidades también vuelven.
    select status <> 'CANCELADO' into v_active from public.orders where id = old.order_id;
    if coalesce(v_active, true) then
      if old.product_id is not null then
        update public.products set quantity = quantity + old.quantity::integer where id = old.product_id;
      else
        update public.gems set quantity = quantity + old.quantity::integer where id = old.gem_id;
      end if;
    else
      if old.product_id is not null then
        perform public.inventory_refresh_product(old.product_id);
      else
        perform public.inventory_refresh_gem(old.gem_id);
      end if;
    end if;
  end if;

  if tg_op in ('INSERT', 'UPDATE') and (new.product_id is not null or new.gem_id is not null) then
    select status <> 'CANCELADO' into v_active from public.orders where id = new.order_id;
    if coalesce(v_active, false) then
      if new.product_id is not null then
        update public.products set quantity = quantity - new.quantity::integer
         where id = new.product_id and org_id = new.org_id and status <> 'BAJA' and quantity >= new.quantity;
        if not found then
          select code, case when status = 'BAJA' then 0 else quantity end into v_code, v_avail
            from public.products where id = new.product_id;
          raise exception 'La joya % no tiene % unidad(es) disponibles en vitrina (disponibles: %).',
            coalesce(v_code, ''), new.quantity::integer, coalesce(v_avail, 0);
        end if;
      else
        update public.gems set quantity = quantity - new.quantity::integer
         where id = new.gem_id and org_id = new.org_id and product_id is null
           and status not in ('BAJA', 'MONTADA', 'DEVUELTA') and quantity >= new.quantity;
        if not found then
          select code, case when status in ('BAJA', 'MONTADA', 'DEVUELTA') then 0 else quantity end into v_code, v_avail
            from public.gems where id = new.gem_id;
          raise exception 'La piedra % no tiene % unidad(es) disponibles (disponibles: %).',
            coalesce(v_code, ''), new.quantity::integer, coalesce(v_avail, 0);
        end if;
      end if;
    end if;
  end if;
  return null;
end;
$$;

-- ---------------------------------------------------------------------
-- Estado del pedido: cancelar devuelve unidades, reabrir las vuelve a tomar
-- ---------------------------------------------------------------------
create or replace function public.orders_inventory_status()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_code text;
begin
  if new.status = 'CANCELADO' then
    update public.products p set quantity = p.quantity + s.qty
      from (select product_id, sum(quantity)::integer as qty from public.order_items
             where order_id = new.id and product_id is not null group by product_id) s
     where p.id = s.product_id;
    update public.gems g set quantity = g.quantity + s.qty
      from (select gem_id, sum(quantity)::integer as qty from public.order_items
             where order_id = new.id and gem_id is not null group by gem_id) s
     where g.id = s.gem_id;
  elsif old.status = 'CANCELADO' then
    select p.code into v_code
      from (select product_id, sum(quantity)::integer as qty from public.order_items
             where order_id = new.id and product_id is not null group by product_id) s
      join public.products p on p.id = s.product_id
     where p.status = 'BAJA' or p.quantity < s.qty
     limit 1;
    if found then
      raise exception 'La joya % ya no tiene unidades suficientes en vitrina.', v_code;
    end if;
    select g.code into v_code
      from (select gem_id, sum(quantity)::integer as qty from public.order_items
             where order_id = new.id and gem_id is not null group by gem_id) s
      join public.gems g on g.id = s.gem_id
     where g.status in ('BAJA', 'MONTADA', 'DEVUELTA') or g.product_id is not null or g.quantity < s.qty
     limit 1;
    if found then
      raise exception 'La piedra % ya no tiene unidades suficientes.', v_code;
    end if;
    update public.products p set quantity = p.quantity - s.qty
      from (select product_id, sum(quantity)::integer as qty from public.order_items
             where order_id = new.id and product_id is not null group by product_id) s
     where p.id = s.product_id;
    update public.gems g set quantity = g.quantity - s.qty
      from (select gem_id, sum(quantity)::integer as qty from public.order_items
             where order_id = new.id and gem_id is not null group by gem_id) s
     where g.id = s.gem_id;
  end if;

  -- Entregado / reabierto: reservada ↔ vendida.
  perform public.inventory_refresh_product(x.product_id)
     from (select distinct product_id from public.order_items where order_id = new.id and product_id is not null) x;
  perform public.inventory_refresh_gem(x.gem_id)
     from (select distinct gem_id from public.order_items where order_id = new.id and gem_id is not null) x;
  return null;
end;
$$;

revoke execute on function public.inventory_refresh_product(uuid) from public, anon, authenticated;
revoke execute on function public.inventory_refresh_gem(uuid) from public, anon, authenticated;
revoke execute on function public.products_quantity_sync() from public, anon, authenticated;
revoke execute on function public.gems_quantity_sync() from public, anon, authenticated;
revoke execute on function public.products_check_quantity() from public, anon, authenticated;
revoke execute on function public.product_gems_sync() from public, anon, authenticated;
revoke execute on function public.order_items_inventory_sync() from public, anon, authenticated;
revoke execute on function public.orders_inventory_status() from public, anon, authenticated;

-- >>> 0025_precio_por_gramo.sql
-- =====================================================================
-- 0025 · Precio por gramo
--   Cuando la línea se cotiza por gramos (unit = 'g', p. ej. oro) el importe
--   es precio × peso (columna Gr.), no precio × cantidad. Si la línea no
--   tiene peso, se usa la cantidad como antes. El resto de unidades
--   (und, par, ct, servicio…) siguen siendo precio × cantidad.
-- =====================================================================

create or replace function public.line_billable_qty(p_unit text, p_quantity numeric, p_weight numeric)
returns numeric
language sql
immutable
set search_path = public
as $$
  select case when p_unit = 'g' and p_weight is not null and p_weight > 0 then p_weight else p_quantity end;
$$;

-- ---------------------------------------------------------------------
-- Ítems de cotización
-- ---------------------------------------------------------------------
alter table public.quotation_items drop constraint quotation_items_discount;
alter table public.quotation_items drop column subtotal;
alter table public.quotation_items
  add column subtotal numeric(12, 2)
    generated always as (round(public.line_billable_qty(unit, quantity, weight) * unit_price - discount, 2)) stored,
  add constraint quotation_items_discount
    check (discount <= round(public.line_billable_qty(unit, quantity, weight) * unit_price, 2));

-- ---------------------------------------------------------------------
-- Ítems de pedido
-- ---------------------------------------------------------------------
alter table public.order_items drop constraint order_items_discount;
alter table public.order_items drop column subtotal;
alter table public.order_items
  add column subtotal numeric(12, 2)
    generated always as (round(public.line_billable_qty(unit, quantity, weight) * unit_price - discount, 2)) stored,
  add constraint order_items_discount
    check (discount <= round(public.line_billable_qty(unit, quantity, weight) * unit_price, 2));

-- ---------------------------------------------------------------------
-- Totales de cabecera
-- ---------------------------------------------------------------------
create or replace function public.recalc_quotation_totals(p_quotation_id uuid)
returns void
language sql
security definer
set search_path = public
as $$
  update public.quotations q
     set subtotal       = coalesce(t.gross, 0),
         discount_total = coalesce(t.disc, 0)
    from (select round(sum(public.line_billable_qty(unit, quantity, weight) * unit_price), 2) as gross,
                 sum(discount) as disc
            from public.quotation_items where quotation_id = p_quotation_id) t
   where q.id = p_quotation_id
     and (q.subtotal, q.discount_total) is distinct from (coalesce(t.gross, 0), coalesce(t.disc, 0));
$$;
revoke execute on function public.recalc_quotation_totals(uuid) from public, anon, authenticated;

create or replace function public.recalc_order_totals(p_order_id uuid)
returns void
language sql
security definer
set search_path = public
as $$
  update public.orders o
     set subtotal       = coalesce(t.gross, 0),
         discount_total = coalesce(t.disc, 0)
    from (select round(sum(public.line_billable_qty(unit, quantity, weight) * unit_price), 2) as gross,
                 sum(discount) as disc
            from public.order_items where order_id = p_order_id) t
   where o.id = p_order_id
     and (o.subtotal, o.discount_total) is distinct from (coalesce(t.gross, 0), coalesce(t.disc, 0));
$$;
revoke execute on function public.recalc_order_totals(uuid) from public, anon, authenticated;

-- Recalcular los documentos existentes con la nueva regla.
select public.recalc_quotation_totals(id) from public.quotations;
select public.recalc_order_totals(id) from public.orders;

-- >>> 0026_saldo_a_favor.sql
-- =====================================================================
-- 0026_saldo_a_favor.sql
-- Saldo a favor del cliente (cuenta corriente por cliente y moneda).
--   * DEPOSITO:   el cliente deja dinero a cuenta (recibo de ingreso RI).
--   * EXCEDENTE:  lo que un pago supera el saldo del pedido pasa solo al
--                 saldo a favor (el pago queda por el saldo del pedido y
--                 el sobrante se guarda en payments.credit_excess).
--   * APLICACION: un pago de pedido con método SALDO_A_FAVOR consume saldo.
--   * DEVOLUCION: se devuelve dinero al cliente (recibo de egreso RE).
-- No se eliminan: se anulan. El excedente y la aplicación se anulan
-- anulando su pago.
--
-- Caja: el dinero entra al depositarse (DEPOSITO/EXCEDENTE) y sale al
-- devolverse; los pagos con SALDO_A_FAVOR no son dinero nuevo y no
-- cuentan como cobro en el dashboard, la utilidad ni el cierre diario.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Pagos: nuevo método y excedente
-- ---------------------------------------------------------------------
alter table public.payments drop constraint payments_method_check;
alter table public.payments
  add constraint payments_method_check
  check (method in ('EFECTIVO', 'YAPE', 'PLIN', 'TRANSFERENCIA', 'TARJETA', 'CHEQUE', 'OTRO', 'SALDO_A_FAVOR'));
alter table public.payments
  add column credit_excess numeric(12, 2) not null default 0 check (credit_excess >= 0);

-- ---------------------------------------------------------------------
-- Movimientos del saldo a favor
-- ---------------------------------------------------------------------
create table public.customer_credits (
  id              uuid primary key default gen_random_uuid(),
  org_id          uuid not null references public.organizations (id) on delete cascade,
  branch_id       uuid not null references public.branches (id),
  customer_id     uuid not null references public.customers (id),
  kind            text not null check (kind in ('DEPOSITO', 'EXCEDENTE', 'APLICACION', 'DEVOLUCION')),
  movement_date   date not null default current_date,
  amount          numeric(12, 2) not null check (amount > 0),
  currency        text not null check (currency in ('PEN', 'USD')),
  method          text check (method in ('EFECTIVO', 'YAPE', 'PLIN', 'TRANSFERENCIA', 'TARJETA', 'CHEQUE', 'OTRO')),
  reference       text,
  notes           text,
  received_from   text,
  receipt_number  text,
  payment_id      uuid references public.payments (id),
  voided          boolean not null default false,
  voided_at       timestamptz,
  voided_by       uuid references public.profiles (id),
  void_reason     text,
  created_by      uuid references public.profiles (id),
  created_at      timestamptz not null default now(),
  constraint customer_credits_method check ((kind = 'APLICACION') = (method is null)),
  constraint customer_credits_payment check ((kind in ('EXCEDENTE', 'APLICACION')) = (payment_id is not null))
);
create index customer_credits_customer_idx on public.customer_credits (customer_id, currency) where not voided;
create index customer_credits_org_date_idx on public.customer_credits (org_id, movement_date);
create index customer_credits_payment_idx on public.customer_credits (payment_id) where payment_id is not null;

-- Saldo vigente (uso interno: no valida permisos)
create or replace function public.customer_credit_balance(p_customer_id uuid, p_currency text)
returns numeric
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(sum(case when kind in ('DEPOSITO', 'EXCEDENTE') then amount else -amount end), 0)
    from public.customer_credits
   where customer_id = p_customer_id and currency = p_currency and not voided;
$$;

-- Serializa los movimientos de un cliente en una moneda (evita gastar dos veces el mismo saldo)
create or replace function public.lock_customer_credit(p_customer_id uuid, p_currency text)
returns void
language sql
set search_path = public
as $$
  select pg_advisory_xact_lock(hashtextextended('customer_credit:' || p_customer_id::text || ':' || p_currency, 0));
$$;

-- Saldos del cliente: {"PEN": 0, "USD": 0}
create or replace function public.customer_credit_balances(p_customer_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_org uuid := public.current_org_id();
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE', 'VENDEDOR') then
    raise exception 'No tiene permisos para ver el saldo a favor.';
  end if;
  if not exists (select 1 from public.customers where id = p_customer_id and org_id = v_org) then
    raise exception 'Cliente no encontrado.';
  end if;
  return jsonb_build_object('PEN', public.customer_credit_balance(p_customer_id, 'PEN'),
                            'USD', public.customer_credit_balance(p_customer_id, 'USD'));
end;
$$;

-- Depósito a cuenta. p_data: {amount, currency, method, movement_date, reference, notes, received_from, branch_id}
create or replace function public.register_customer_deposit(p_customer_id uuid, p_data jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org      uuid := public.current_org_id();
  v_id       uuid := gen_random_uuid();
  v_branch   uuid := coalesce(nullif(p_data ->> 'branch_id', '')::uuid, public.default_branch_id(v_org));
  v_date     date := coalesce(nullif(p_data ->> 'movement_date', '')::date, current_date);
  v_amount   numeric := coalesce(nullif(p_data ->> 'amount', '')::numeric, 0);
  v_currency text := coalesce(nullif(p_data ->> 'currency', ''), 'PEN');
  v_receipt  text;
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE', 'VENDEDOR') then
    raise exception 'No tiene permisos para registrar depósitos.';
  end if;
  if not exists (select 1 from public.customers where id = p_customer_id and org_id = v_org) then
    raise exception 'Cliente no encontrado.';
  end if;
  if not public.has_branch_access(v_branch) then
    raise exception 'Sucursal no válida.';
  end if;
  if v_amount <= 0 then
    raise exception 'El monto debe ser mayor que cero.';
  end if;
  if v_date > current_date then
    raise exception 'La fecha del depósito no puede ser futura.';
  end if;

  v_receipt := public.next_document_number(v_org, 'RI');
  insert into public.customer_credits (id, org_id, branch_id, customer_id, kind, movement_date, amount, currency, method,
                                       reference, notes, received_from, receipt_number, created_by)
  values (v_id, v_org, v_branch, p_customer_id, 'DEPOSITO', v_date, round(v_amount, 2), v_currency, p_data ->> 'method',
          nullif(trim(p_data ->> 'reference'), ''), nullif(trim(p_data ->> 'notes'), ''),
          nullif(trim(p_data ->> 'received_from'), ''), v_receipt, auth.uid());
  return jsonb_build_object('id', v_id, 'receipt_number', v_receipt);
end;
$$;

-- Devolución al cliente. p_data: {amount, currency, method, movement_date, reference, notes, branch_id}
create or replace function public.refund_customer_credit(p_customer_id uuid, p_data jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org      uuid := public.current_org_id();
  v_id       uuid := gen_random_uuid();
  v_branch   uuid := coalesce(nullif(p_data ->> 'branch_id', '')::uuid, public.default_branch_id(v_org));
  v_date     date := coalesce(nullif(p_data ->> 'movement_date', '')::date, current_date);
  v_amount   numeric := round(coalesce(nullif(p_data ->> 'amount', '')::numeric, 0), 2);
  v_currency text := coalesce(nullif(p_data ->> 'currency', ''), 'PEN');
  v_balance  numeric;
  v_receipt  text;
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede devolver saldo a favor.';
  end if;
  if not exists (select 1 from public.customers where id = p_customer_id and org_id = v_org) then
    raise exception 'Cliente no encontrado.';
  end if;
  if not public.has_branch_access(v_branch) then
    raise exception 'Sucursal no válida.';
  end if;
  if v_amount <= 0 then
    raise exception 'El monto debe ser mayor que cero.';
  end if;
  if v_date > current_date then
    raise exception 'La fecha de la devolución no puede ser futura.';
  end if;

  perform public.lock_customer_credit(p_customer_id, v_currency);
  v_balance := public.customer_credit_balance(p_customer_id, v_currency);
  if v_amount > v_balance then
    raise exception 'La devolución (%) supera el saldo a favor del cliente (%).',
      public.format_money(v_amount, v_currency), public.format_money(v_balance, v_currency);
  end if;

  v_receipt := public.next_document_number(v_org, 'RE');
  insert into public.customer_credits (id, org_id, branch_id, customer_id, kind, movement_date, amount, currency, method,
                                       reference, notes, receipt_number, created_by)
  values (v_id, v_org, v_branch, p_customer_id, 'DEVOLUCION', v_date, v_amount, v_currency, p_data ->> 'method',
          nullif(trim(p_data ->> 'reference'), ''), nullif(trim(p_data ->> 'notes'), ''), v_receipt, auth.uid());
  return jsonb_build_object('id', v_id, 'receipt_number', v_receipt);
end;
$$;

-- Anula un depósito o una devolución (el excedente y la aplicación se anulan anulando su pago)
create or replace function public.void_customer_credit(p_id uuid, p_reason text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org uuid := public.current_org_id();
  c     public.customer_credits%rowtype;
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede anular movimientos del saldo a favor.';
  end if;
  if length(trim(coalesce(p_reason, ''))) = 0 then
    raise exception 'Indique el motivo de la anulación.';
  end if;
  select * into c from public.customer_credits where id = p_id and org_id = v_org;
  if not found or c.voided then
    raise exception 'Movimiento no encontrado o ya anulado.';
  end if;
  if c.kind in ('EXCEDENTE', 'APLICACION') then
    raise exception 'Este movimiento viene de un pago de pedido: anule el pago.';
  end if;

  perform public.lock_customer_credit(c.customer_id, c.currency);
  if c.kind = 'DEPOSITO' and public.customer_credit_balance(c.customer_id, c.currency) < c.amount then
    raise exception 'Parte de este depósito ya se usó en pedidos o se devolvió; anule primero esos movimientos.';
  end if;
  update public.customer_credits
     set voided = true, voided_at = now(), voided_by = auth.uid(), void_reason = trim(p_reason)
   where id = p_id;
end;
$$;

-- ---------------------------------------------------------------------
-- Pagos: aplicación del saldo a favor y excedente
-- (última versión anterior: 0012_taller_joyeros_precios.sql)
-- ---------------------------------------------------------------------
create or replace function public.payments_before_write()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_balance  numeric;
  v_status   text;
  v_currency text;
  v_customer uuid;
  v_credit   numeric;
begin
  -- Asignar el número de recibo a un pago anterior a los recibos no es una modificación del pago
  if tg_op = 'UPDATE' and old.receipt_number is null and new.receipt_number is not null
     and (to_jsonb(new) - 'receipt_number') = (to_jsonb(old) - 'receipt_number') then
    return new;
  end if;

  perform public.assert_order_editable(new.order_id);

  if tg_op = 'INSERT' then
    select balance, status, currency, customer_id into v_balance, v_status, v_currency, v_customer
      from public.orders where id = new.order_id for update;
    new.currency := v_currency;
    new.credit_excess := 0;
    if new.method = 'SALDO_A_FAVOR' then
      if new.amount > v_balance then
        raise exception 'El monto aplicado (%) supera el saldo pendiente del pedido (%).',
          public.format_money(new.amount, v_currency), public.format_money(greatest(v_balance, 0), v_currency);
      end if;
      perform public.lock_customer_credit(v_customer, v_currency);
      v_credit := public.customer_credit_balance(v_customer, v_currency);
      if new.amount > v_credit then
        raise exception 'El cliente tiene % de saldo a favor; no alcanza para aplicar %.',
          public.format_money(v_credit, v_currency), public.format_money(new.amount, v_currency);
      end if;
    elsif new.amount > v_balance then
      -- Lo que supera el saldo del pedido pasa al saldo a favor del cliente
      if v_balance <= 0 then
        raise exception 'El pedido no tiene saldo pendiente. Registre el dinero como depósito en el saldo a favor del cliente.';
      end if;
      new.credit_excess := new.amount - v_balance;
      new.amount := v_balance;
    end if;
    new.voided := false;
    new.received_from := nullif(trim(new.received_from), '');
    new.receipt_number := public.next_document_number(new.org_id, 'RI');
  else
    if (new.order_id, new.amount, new.method, new.payment_date, new.currency, new.credit_excess) is distinct from
       (old.order_id, old.amount, old.method, old.payment_date, old.currency, old.credit_excess) then
      raise exception 'Un pago registrado no se puede modificar; anúlelo y registre uno nuevo.';
    end if;
    if old.receipt_number is not null and new.receipt_number is distinct from old.receipt_number then
      raise exception 'El número de recibo no se puede cambiar.';
    end if;
    if old.voided and not new.voided then
      raise exception 'Un pago anulado no se puede reactivar.';
    end if;
    if new.voided and not old.voided then
      if length(trim(coalesce(new.void_reason, ''))) = 0 then
        raise exception 'Indique el motivo de la anulación.';
      end if;
      new.voided_at := now();
      new.voided_by := auth.uid();
    end if;
  end if;
  return new;
end;
$$;

create or replace function public.payments_after_write()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_number   text;
  v_customer uuid;
  v_method   text := case when new.method = 'SALDO_A_FAVOR' then 'saldo a favor' else initcap(lower(new.method)) end;
begin
  if tg_op = 'UPDATE' and new.voided = old.voided then
    return null;      -- p. ej. asignación del número de recibo
  end if;

  update public.orders o
     set amount_paid = coalesce((select sum(amount) from public.payments
                                  where order_id = new.order_id and not voided), 0)
   where o.id = new.order_id;

  select number, customer_id into v_number, v_customer from public.orders where id = new.order_id;
  if tg_op = 'INSERT' then
    if new.method = 'SALDO_A_FAVOR' then
      insert into public.customer_credits (org_id, branch_id, customer_id, kind, movement_date, amount, currency,
                                           notes, receipt_number, payment_id, created_by)
      values (new.org_id, new.branch_id, v_customer, 'APLICACION', new.payment_date, new.amount, new.currency,
              'Aplicado al pedido ' || v_number, new.receipt_number, new.id, new.created_by);
    end if;
    if new.credit_excess > 0 then
      insert into public.customer_credits (org_id, branch_id, customer_id, kind, movement_date, amount, currency, method,
                                           reference, notes, received_from, receipt_number, payment_id, created_by)
      values (new.org_id, new.branch_id, v_customer, 'EXCEDENTE', new.payment_date, new.credit_excess, new.currency,
              new.method, new.reference, 'Excedente del pago del pedido ' || v_number, new.received_from,
              new.receipt_number, new.id, new.created_by);
    end if;

    perform public.log_order_event(new.order_id, 'PAGO',
      public.current_user_name() || ' registró ' ||
      case when new.is_advance then 'un adelanto' else 'un pago' end || ' de ' ||
      public.format_money(new.amount, new.currency) ||
      ' (' || v_method || ') en ' || v_number ||
      coalesce('. Recibo ' || new.receipt_number, '') ||
      case when new.credit_excess > 0
           then '. ' || public.format_money(new.credit_excess, new.currency) || ' pasaron al saldo a favor del cliente'
           else '' end || '.',
      null, new.amount::text);
  elsif new.voided and not old.voided then
    -- El saldo a favor generado por el pago no debe estar ya usado
    if new.credit_excess > 0 then
      perform public.lock_customer_credit(v_customer, new.currency);
      if public.customer_credit_balance(v_customer, new.currency) < new.credit_excess then
        raise exception 'El saldo a favor que generó este pago (%) ya se usó o se devolvió; anule primero esos movimientos.',
          public.format_money(new.credit_excess, new.currency);
      end if;
    end if;
    update public.customer_credits
       set voided = true, voided_at = now(), voided_by = auth.uid(), void_reason = 'Pago anulado: ' || new.void_reason
     where payment_id = new.id and not voided;

    perform public.log_order_event(new.order_id, 'PAGO',
      public.current_user_name() || ' anuló un pago de ' || public.format_money(new.amount, new.currency) ||
      ' en ' || v_number || coalesce(' (recibo ' || new.receipt_number || ')', '') ||
      '. Motivo: ' || new.void_reason || '.',
      new.amount::text, null);
  end if;
  return null;
end;
$$;

-- ---------------------------------------------------------------------
-- Dashboard: lo cobrado = pagos (sin SALDO_A_FAVOR) + depósitos y
-- excedentes − devoluciones (última versión anterior: 0012)
-- ---------------------------------------------------------------------
create or replace function public.get_dashboard(p_branch_id uuid default null)
returns jsonb
language sql
stable
set search_path = public
as $$
  with orders_b as (
    select * from public.orders where p_branch_id is null or branch_id = p_branch_id
  ),
  active_orders as (
    select * from orders_b where status not in ('ENTREGADO', 'CERRADO', 'CANCELADO')
  ),
  quotations_b as (
    select * from public.quotations where p_branch_id is null or branch_id = p_branch_id
  ),
  payments_b as (
    select currency, amount, payment_date from public.payments
     where not voided and method <> 'SALDO_A_FAVOR' and (p_branch_id is null or branch_id = p_branch_id)
    union all
    select currency, case when kind = 'DEVOLUCION' then -amount else amount end, movement_date
      from public.customer_credits
     where not voided and kind <> 'APLICACION' and (p_branch_id is null or branch_id = p_branch_id)
  ),
  months as (
    select date_trunc('month', current_date) - (n || ' month')::interval as m
      from generate_series(0, 5) n
  )
  select jsonb_build_object(
    'kpis', jsonb_build_object(
      'active_orders',       (select count(*) from active_orders),
      'in_production',       (select count(*) from active_orders where status in ('DISENO', 'PRODUCCION', 'CONTROL_CALIDAD')),
      'ready_to_deliver',    (select count(*) from active_orders where status = 'LISTO_ENTREGA'),
      'pending_quotations',  (select count(*) from quotations_b where status in ('BORRADOR', 'ENVIADA')),
      'sales_month',         (select coalesce(sum(total), 0) from orders_b
                               where currency = 'PEN' and status <> 'CANCELADO' and created_at >= date_trunc('month', current_date)),
      'sales_month_usd',     (select coalesce(sum(total), 0) from orders_b
                               where currency = 'USD' and status <> 'CANCELADO' and created_at >= date_trunc('month', current_date)),
      'collected_month',     (select coalesce(sum(amount), 0) from payments_b
                               where currency = 'PEN' and payment_date >= date_trunc('month', current_date)),
      'collected_month_usd', (select coalesce(sum(amount), 0) from payments_b
                               where currency = 'USD' and payment_date >= date_trunc('month', current_date)),
      'receivable',          (select coalesce(sum(balance), 0) from orders_b
                               where currency = 'PEN' and status <> 'CANCELADO' and balance > 0),
      'receivable_usd',      (select coalesce(sum(balance), 0) from orders_b
                               where currency = 'USD' and status <> 'CANCELADO' and balance > 0),
      'overdue_orders',      (select count(*) from active_orders where due_date < current_date and status <> 'PAUSADO')
    ),
    'orders_by_status', (select coalesce(jsonb_agg(jsonb_build_object('status', status, 'count', c) order by c desc), '[]')
                           from (select status, count(*) c from orders_b group by status) s),
    'sales_by_month', (select jsonb_agg(jsonb_build_object(
                          'month', to_char(m.m, 'YYYY-MM'),
                          'sales', (select coalesce(sum(total), 0) from orders_b
                                     where currency = 'PEN' and status <> 'CANCELADO' and date_trunc('month', created_at) = m.m),
                          'collected', (select coalesce(sum(amount), 0) from payments_b
                                         where currency = 'PEN' and date_trunc('month', payment_date) = m.m)) order by m.m)
                         from months m),
    'orders_by_service', (select coalesce(jsonb_agg(jsonb_build_object('service', st.name, 'count', c) order by c desc), '[]')
                            from (select service_type_id, count(*) c from orders_b
                                   where status <> 'CANCELADO' group by service_type_id) s
                            join public.service_types st on st.id = s.service_type_id),
    'production_by_stage', (select coalesce(jsonb_agg(jsonb_build_object('stage', name, 'position', position, 'count', c) order by position), '[]')
                              from (select ops.name, min(ops.position) position, count(*) c
                                      from public.order_production_stages ops
                                      join active_orders o on o.id = ops.order_id
                                     where ops.is_current
                                     group by ops.name) s),
    'upcoming_deliveries', (select coalesce(jsonb_agg(row_to_json(u) order by u.due_date), '[]')
                              from (select o.id, o.number, c.full_name as customer_name, o.title, o.due_date,
                                           o.status, o.balance, o.currency
                                      from active_orders o join public.customers c on c.id = o.customer_id
                                     where o.due_date is not null and o.status <> 'PAUSADO'
                                     order by o.due_date limit 10) u),
    'alerts', jsonb_build_object(
      'overdue', (select coalesce(jsonb_agg(row_to_json(a)), '[]') from (
                    select o.id, o.number, c.full_name as customer_name, o.due_date
                      from active_orders o join public.customers c on c.id = o.customer_id
                     where o.due_date < current_date and o.status <> 'PAUSADO'
                     order by o.due_date limit 10) a),
      'pending_quotations', (select coalesce(jsonb_agg(row_to_json(a)), '[]') from (
                    select q.id, q.number, c.full_name as customer_name, q.expiry_date, q.total, q.currency
                      from quotations_b q join public.customers c on c.id = q.customer_id
                     where q.status in ('BORRADOR', 'ENVIADA')
                     order by q.expiry_date limit 10) a),
      'pending_payments', (select coalesce(jsonb_agg(row_to_json(a)), '[]') from (
                    select o.id, o.number, c.full_name as customer_name, o.balance, o.currency
                      from orders_b o join public.customers c on c.id = o.customer_id
                     where o.status in ('LISTO_ENTREGA', 'ENTREGADO') and o.balance > 0
                     order by o.balance desc limit 10) a),
      'upcoming', (select coalesce(jsonb_agg(row_to_json(a)), '[]') from (
                    select o.id, o.number, c.full_name as customer_name, o.due_date
                      from active_orders o join public.customers c on c.id = o.customer_id
                     where o.due_date between current_date and current_date + 7
                     order by o.due_date limit 10) a)
    )
  );
$$;

-- ---------------------------------------------------------------------
-- Utilidad por caja: mismos ingresos que el dashboard
-- (última versión anterior: 0019_gastos_prestamos.sql)
-- ---------------------------------------------------------------------
create or replace function public.report_profit(p_year integer, p_month integer, p_branch_id uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_org    uuid := public.current_org_id();
  v_from   date := make_date(p_year, p_month, 1);
  v_to     date := (make_date(p_year, p_month, 1) + interval '1 month - 1 day')::date;
  v_result jsonb;
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede ver la utilidad.';
  end if;
  if p_branch_id is not null and not public.has_branch_access(p_branch_id) then
    raise exception 'Sucursal no válida.';
  end if;

  with
  income as (
    select p.method, p.currency, p.amount, public.to_pen(p.amount, p.currency, p.payment_date) as pen
      from public.payments p join public.orders o on o.id = p.order_id
     where p.org_id = v_org and not p.voided and p.method <> 'SALDO_A_FAVOR'
       and p.payment_date between v_from and v_to
       and (p_branch_id is null or o.branch_id = p_branch_id)
    union all
    select cc.method, cc.currency, x.amount, public.to_pen(x.amount, cc.currency, cc.movement_date)
      from public.customer_credits cc
      cross join lateral (select case when cc.kind = 'DEVOLUCION' then -cc.amount else cc.amount end as amount) x
     where cc.org_id = v_org and not cc.voided and cc.kind <> 'APLICACION'
       and cc.movement_date between v_from and v_to
       and (p_branch_id is null or cc.branch_id = p_branch_id)),
  labor as (
    select jp.currency, jp.amount, public.to_pen(jp.amount, jp.currency, jp.payment_date) as pen
      from public.jeweler_payments jp
     where jp.org_id = v_org and not jp.voided and jp.payment_date between v_from and v_to
       and (p_branch_id is null or jp.branch_id = p_branch_id)),
  spend as (
    select e.category, e.currency, e.amount, public.to_pen(e.amount, e.currency, e.expense_date) as pen
      from public.expenses e
     where e.org_id = v_org and not e.voided and e.expense_date between v_from and v_to
       and (p_branch_id is null or e.branch_id = p_branch_id)),
  lent as (
    select public.to_pen(l.amount, l.currency, l.loan_date) as pen
      from public.loans l
     where l.org_id = v_org and not l.voided and l.loan_date between v_from and v_to
       and (p_branch_id is null or l.branch_id = p_branch_id)),
  repaid as (
    select public.to_pen(lp.amount, l.currency, lp.payment_date) as pen
      from public.loan_payments lp join public.loans l on l.id = lp.loan_id
     where lp.org_id = v_org and not lp.voided and lp.payment_date between v_from and v_to
       and (p_branch_id is null or l.branch_id = p_branch_id)),
  totals as (
    select (select coalesce(sum(pen), 0) from income) as income,
           (select coalesce(sum(pen), 0) from labor)  as labor,
           (select coalesce(sum(pen), 0) from spend)  as expenses)
  select jsonb_build_object(
    'from', v_from, 'to', v_to,
    'income', t.income,
    'income_usd', (select coalesce(sum(amount), 0) from income where currency = 'USD'),
    'income_by_method', (select coalesce(jsonb_agg(jsonb_build_object('method', method, 'amount', amt) order by amt desc), '[]'::jsonb)
                           from (select method, sum(pen) amt from income group by method) x),
    'labor', t.labor,
    'gross_profit', t.income - t.labor,
    'expenses', t.expenses,
    'expenses_by_category', (select coalesce(jsonb_agg(jsonb_build_object('category', category, 'amount', amt, 'count', n)
                                                       order by amt desc), '[]'::jsonb)
                               from (select category, sum(pen) amt, count(*) n from spend group by category) x),
    'net_profit', t.income - t.labor - t.expenses,
    'margin', case when t.income > 0 then round((t.income - t.labor - t.expenses) / t.income * 100, 1) end,
    'loans_given', (select coalesce(sum(pen), 0) from lent),
    'loans_repaid', (select coalesce(sum(pen), 0) from repaid),
    'exchange_rate', (select sell from public.exchange_rate_on(v_to)))
    into v_result
    from totals t;
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------
-- Cierre diario por correo: el resumen por método cuenta la caja real
-- (última versión anterior: 0017_estados_de_cuenta_brevo.sql)
-- ---------------------------------------------------------------------
create or replace function public.daily_statement_data(p_org uuid, p_date date)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  with last_sent as (
    select customer_id, max(created_at) as sent_at
      from public.statement_sends
     where org_id = p_org and kind = 'CLIENTE' and status = 'ENVIADO' and customer_id is not null
     group by customer_id
  ),
  -- Movimientos de cada cliente desde su último estado de cuenta (o desde el inicio de p_date en Lima)
  moves as (
    select p.*, o.number as order_number, o.title as order_title, o.customer_id
      from public.payments p
      join public.orders o on o.id = p.order_id
      left join last_sent ls on ls.customer_id = o.customer_id
     where p.org_id = p_org
       and (p.created_at > coalesce(ls.sent_at, p_date::timestamp at time zone 'America/Lima')
            or (p.voided and p.voided_at > coalesce(ls.sent_at, p_date::timestamp at time zone 'America/Lima')))
  ),
  -- Cierre de caja: movimientos del día p_date
  pays as (
    select p.*, o.number as order_number, o.title as order_title, o.customer_id
      from public.payments p
      join public.orders o on o.id = p.order_id
     where p.org_id = p_org
       and (p.payment_date = p_date
            or (p.voided and (p.voided_at at time zone 'America/Lima')::date = p_date))
  ),
  -- Caja del día: pagos con dinero nuevo + depósitos/excedentes − devoluciones
  cash as (
    select method, currency, amount from public.payments
     where org_id = p_org and payment_date = p_date and not voided and method <> 'SALDO_A_FAVOR'
    union all
    select method, currency, case when kind = 'DEVOLUCION' then -amount else amount end
      from public.customer_credits
     where org_id = p_org and movement_date = p_date and not voided and kind <> 'APLICACION'
  ),
  cust as (
    select c.id, c.full_name, c.email
      from public.customers c
     where c.id in (select customer_id from moves)
       and c.statement_email
       and nullif(trim(c.email), '') is not null
  )
  select jsonb_build_object(
    'date', p_date,
    'company', (select jsonb_build_object('name', coalesce(st.company_name, o.name), 'tax_id', st.tax_id,
                                          'address', st.address, 'phone', st.phone, 'mobile', st.mobile,
                                          'email', st.email, 'logo', st.logo,
                                          'reply_to', coalesce(nullif(trim(st.email), ''),
                                            (select pr.email from public.profiles pr
                                              where pr.org_id = p_org and pr.role = 'ADMIN' and pr.active
                                              order by pr.created_at limit 1)))
                  from public.organizations o left join public.settings st on st.org_id = o.id
                 where o.id = p_org),
    'customers', coalesce((
      select jsonb_agg(jsonb_build_object(
               'customer_id', c.id, 'name', c.full_name, 'email', trim(c.email),
               'movements', (select jsonb_agg(jsonb_build_object(
                                      'receipt_number', m.receipt_number, 'order_number', m.order_number,
                                      'order_title', m.order_title, 'payment_date', m.payment_date,
                                      'method', m.method, 'amount', m.amount, 'currency', m.currency,
                                      'is_advance', m.is_advance, 'voided', m.voided, 'void_reason', m.void_reason)
                                    order by m.created_at)
                               from moves m where m.customer_id = c.id),
               'orders', (select jsonb_agg(jsonb_build_object(
                                   'number', o.number, 'title', o.title, 'status', o.status, 'currency', o.currency,
                                   'total', o.total, 'amount_paid', o.amount_paid, 'balance', o.balance)
                                 order by o.created_at)
                            from public.orders o
                           where o.customer_id = c.id and o.status <> 'CANCELADO'
                             and (o.balance > 0 or o.id in (select order_id from moves)))))
        from cust c), '[]'::jsonb),
    'closing', case
      when exists (select 1 from public.statement_sends
                    where org_id = p_org and kind = 'CIERRE' and statement_date = p_date and status = 'ENVIADO')
        then null
      else jsonb_build_object(
        'recipients', (select coalesce(jsonb_agg(distinct pr.email), '[]'::jsonb) from public.profiles pr
                        where pr.org_id = p_org and pr.active and pr.role in ('ADMIN', 'GERENTE')
                          and nullif(trim(pr.email), '') is not null),
        'by_method', (select coalesce(jsonb_agg(jsonb_build_object('method', method, 'currency', currency,
                                                                   'count', n, 'amount', amt)
                                                order by currency, method), '[]'::jsonb)
                        from (select method, currency, count(*) n, sum(amount) amt from cash
                               group by method, currency) x),
        'advances', (select coalesce(jsonb_agg(jsonb_build_object('currency', currency, 'count', n, 'amount', amt)),
                                     '[]'::jsonb)
                       from (select currency, count(*) n, sum(amount) amt from public.payments
                              where org_id = p_org and payment_date = p_date and not voided and is_advance
                              group by currency) x),
        'payments', (select coalesce(jsonb_agg(jsonb_build_object(
                                       'receipt_number', p.receipt_number, 'order_number', p.order_number,
                                       'customer', c.full_name, 'method', p.method, 'amount', p.amount,
                                       'currency', p.currency, 'is_advance', p.is_advance)
                                     order by p.created_at), '[]'::jsonb)
                       from pays p join public.customers c on c.id = p.customer_id
                      where not p.voided and p.payment_date = p_date),
        'voided', (select coalesce(jsonb_agg(jsonb_build_object(
                                     'receipt_number', p.receipt_number, 'order_number', p.order_number,
                                     'amount', p.amount, 'currency', p.currency, 'reason', p.void_reason)),
                                   '[]'::jsonb)
                     from pays p where p.voided),
        'jeweler_payments', (select coalesce(jsonb_agg(jsonb_build_object(
                                               'number', jp.number, 'jeweler', j.full_name, 'order_number', o.number,
                                               'amount', jp.amount, 'currency', jp.currency, 'method', jp.method)
                                             order by jp.created_at), '[]'::jsonb)
                               from public.jeweler_payments jp
                               join public.jewelers j on j.id = jp.jeweler_id
                               join public.orders o on o.id = jp.order_id
                              where jp.org_id = p_org and jp.payment_date = p_date and not jp.voided))
    end);
$$;

-- ---------------------------------------------------------------------
-- RLS (escritura solo vía funciones y el trigger de pagos)
-- ---------------------------------------------------------------------
alter table public.customer_credits enable row level security;

create policy customer_credits_select on public.customer_credits for select to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR'));

-- ---------------------------------------------------------------------
-- Permisos
-- ---------------------------------------------------------------------
revoke execute on function public.customer_credit_balance(uuid, text) from public, anon, authenticated;
revoke execute on function public.lock_customer_credit(uuid, text) from public, anon, authenticated;
grant execute on function public.customer_credit_balance(uuid, text) to service_role;
grant execute on function public.lock_customer_credit(uuid, text) to service_role;
revoke execute on function public.daily_statement_data(uuid, date) from public, anon, authenticated;
grant execute on function public.daily_statement_data(uuid, date) to service_role;

do $$
declare
  f text;
begin
  foreach f in array array[
    'public.customer_credit_balances(uuid)',
    'public.register_customer_deposit(uuid, jsonb)',
    'public.refund_customer_credit(uuid, jsonb)',
    'public.void_customer_credit(uuid, text)',
    'public.report_profit(integer, integer, uuid)',
    'public.get_dashboard(uuid)'
  ] loop
    execute format('revoke execute on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated, service_role', f);
  end loop;
end;
$$;

-- >>> 0027_bancos_cuentas.sql
-- =====================================================================
-- 0027_bancos_cuentas.sql
-- Bancos y cuentas de la empresa (requiere 0026_saldo_a_favor.sql).
--   * banks: catálogo de bancos peruanos con su código CCE de 3 dígitos
--     (son los 3 primeros dígitos del CCI).
--   * bank_accounts: cuentas de la empresa. Tipos:
--       AHORROS / CORRIENTE: banco + n.° de cuenta + CCI (20 dígitos).
--       BILLETERA: Yape o Plin (celular 9xxxxxxxx, solo soles).
--       CAJA: efectivo (sin banco).
--     No se eliminan si tienen movimientos: se desactivan.
--   * payments.bank_account_id y expenses.bank_account_id: a qué cuenta
--     entró / de cuál salió el dinero. Si no se indica, se asigna sola
--     cuando hay una única cuenta compatible o una principal; si existen
--     varias compatibles y ninguna principal, se exige elegirla. Si aún
--     no hay ninguna cuenta compatible configurada, queda sin cuenta.
--     Compatibilidad método → tipo de cuenta:
--       EFECTIVO → CAJA · YAPE/PLIN → BILLETERA de ese tipo ·
--       TRANSFERENCIA/TARJETA/CHEQUE → AHORROS o CORRIENTE · OTRO → cualquiera.
--     La moneda de la cuenta debe ser la del movimiento.
--   * bank_accounts_summary: entradas (cobros) y salidas (gastos) por
--     cuenta en un periodo.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Catálogo de bancos
-- ---------------------------------------------------------------------
create table public.banks (
  id          uuid primary key default gen_random_uuid(),
  code        text not null unique check (code ~ '^\d{3}$'),
  name        text not null check (length(trim(name)) > 0),
  short_name  text not null check (length(trim(short_name)) between 2 and 20),
  active      boolean not null default true,
  created_at  timestamptz not null default now()
);

insert into public.banks (code, name, short_name) values
  ('002', 'Banco de Crédito del Perú', 'BCP'),
  ('003', 'Interbank', 'Interbank'),
  ('007', 'Citibank del Perú', 'Citibank'),
  ('009', 'Scotiabank Perú', 'Scotiabank'),
  ('011', 'BBVA Perú', 'BBVA'),
  ('018', 'Banco de la Nación', 'B. Nación'),
  ('023', 'Banco de Comercio', 'B. Comercio'),
  ('035', 'Banco Pichincha', 'Pichincha'),
  ('038', 'BanBif', 'BanBif'),
  ('049', 'Mibanco', 'Mibanco'),
  ('053', 'Banco GNB Perú', 'GNB');

-- ---------------------------------------------------------------------
-- Cuentas de la empresa
-- ---------------------------------------------------------------------
create table public.bank_accounts (
  id               uuid primary key default gen_random_uuid(),
  org_id           uuid not null default public.current_org_id() references public.organizations (id) on delete cascade,
  account_type     text not null check (account_type in ('AHORROS', 'CORRIENTE', 'BILLETERA', 'CAJA')),
  bank_id          uuid references public.banks (id),
  wallet           text check (wallet in ('YAPE', 'PLIN')),
  currency         text not null check (currency in ('PEN', 'USD')),
  alias            text not null check (length(trim(alias)) between 3 and 60),
  account_number   text check (account_number ~ '^\d{6,20}$'),
  cci              text check (cci ~ '^\d{20}$'),
  phone            text check (phone ~ '^9\d{8}$'),
  holder_name      text check (holder_name is null or length(trim(holder_name)) between 3 and 150),
  holder_doc_type  text check (holder_doc_type in ('RUC', 'DNI')),
  holder_doc       text,
  is_default       boolean not null default false,
  active           boolean not null default true,
  notes            text,
  created_by       uuid default auth.uid() references public.profiles (id),
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now(),
  constraint bank_accounts_type_fields check (
       (account_type in ('AHORROS', 'CORRIENTE') and bank_id is not null and account_number is not null
          and cci is not null and wallet is null and phone is null)
    or (account_type = 'BILLETERA' and wallet is not null and phone is not null and currency = 'PEN'
          and account_number is null and cci is null)
    or (account_type = 'CAJA' and bank_id is null and wallet is null and phone is null
          and account_number is null and cci is null)),
  constraint bank_accounts_holder_doc check (
       (holder_doc is null and holder_doc_type is null)
    or (holder_doc_type = 'RUC' and holder_doc ~ '^(10|15|17|20)\d{9}$')
    or (holder_doc_type = 'DNI' and holder_doc ~ '^\d{8}$')),
  constraint bank_accounts_default_active check (not is_default or active)
);
create unique index bank_accounts_cci_uidx on public.bank_accounts (org_id, cci) where cci is not null;
create unique index bank_accounts_number_uidx on public.bank_accounts (org_id, bank_id, account_number)
  where account_number is not null;
create unique index bank_accounts_wallet_uidx on public.bank_accounts (org_id, wallet, phone) where wallet is not null;
create unique index bank_accounts_alias_uidx on public.bank_accounts (org_id, lower(trim(alias)));
-- Una principal por moneda y tipo (las billeteras: una por Yape y otra por Plin)
create unique index bank_accounts_default_uidx on public.bank_accounts (org_id, currency, account_type, coalesce(wallet, ''))
  where is_default;
create trigger bank_accounts_updated_at before update on public.bank_accounts
  for each row execute function public.set_updated_at();

-- Cuenta en cobros y gastos (antes de las funciones que la consultan)
alter table public.payments add column bank_account_id uuid references public.bank_accounts (id);
alter table public.expenses add column bank_account_id uuid references public.bank_accounts (id);
create index payments_bank_account_idx on public.payments (bank_account_id, payment_date) where bank_account_id is not null;
create index expenses_bank_account_idx on public.expenses (bank_account_id, expense_date) where bank_account_id is not null;

-- Cajas de efectivo iniciales (principales) para la empresa
insert into public.bank_accounts (org_id, account_type, currency, alias, is_default, created_by)
select o.id, 'CAJA', c.currency, c.alias, true, null
  from public.organizations o
 cross join (values ('PEN', 'Caja soles'), ('USD', 'Caja dólares')) as c (currency, alias);

-- ---------------------------------------------------------------------
-- Validaciones auxiliares
-- ---------------------------------------------------------------------
-- RUC: dígito verificador (módulo 11, pesos 5 4 3 2 7 6 5 4 3 2)
create or replace function public.ruc_is_valid(p_ruc text)
returns boolean
language plpgsql
immutable
set search_path = public
as $$
declare
  w   int[] := array[5, 4, 3, 2, 7, 6, 5, 4, 3, 2];
  s   int := 0;
  dv  int;
begin
  if p_ruc is null or p_ruc !~ '^(10|15|17|20)\d{9}$' then
    return false;
  end if;
  for i in 1..10 loop
    s := s + substr(p_ruc, i, 1)::int * w[i];
  end loop;
  dv := 11 - (s % 11);
  if dv = 10 then dv := 0; elsif dv = 11 then dv := 1; end if;
  return dv = substr(p_ruc, 11, 1)::int;
end;
$$;

-- ¿La cuenta (tipo/billetera) sirve para un método de pago?
create or replace function public.bank_account_accepts(p_type text, p_wallet text, p_method text)
returns boolean
language sql
immutable
set search_path = public
as $$
  select case p_method
           when 'EFECTIVO'      then p_type = 'CAJA'
           when 'YAPE'          then p_type = 'BILLETERA' and p_wallet = 'YAPE'
           when 'PLIN'          then p_type = 'BILLETERA' and p_wallet = 'PLIN'
           when 'TRANSFERENCIA' then p_type in ('AHORROS', 'CORRIENTE')
           when 'TARJETA'       then p_type in ('AHORROS', 'CORRIENTE')
           when 'CHEQUE'        then p_type in ('AHORROS', 'CORRIENTE')
           when 'OTRO'          then true
           else false
         end;
$$;

create or replace function public.bank_account_has_movements(p_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from public.payments where bank_account_id = p_id)
      or exists (select 1 from public.expenses where bank_account_id = p_id);
$$;

-- ---------------------------------------------------------------------
-- Registro y edición de cuentas (solo ADMIN)
-- p_data: {account_type, bank_id, wallet, currency, alias, account_number, cci, phone,
--          holder_name, holder_doc_type, holder_doc, is_default, active, notes}
-- ---------------------------------------------------------------------
create or replace function public.save_bank_account(p_id uuid, p_data jsonb)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org      uuid := public.current_org_id();
  v_id       uuid := coalesce(p_id, gen_random_uuid());
  v_type     text := nullif(p_data ->> 'account_type', '');
  v_bank     uuid := nullif(p_data ->> 'bank_id', '')::uuid;
  v_wallet   text := nullif(p_data ->> 'wallet', '');
  v_currency text := coalesce(nullif(p_data ->> 'currency', ''), 'PEN');
  v_alias    text := nullif(trim(p_data ->> 'alias'), '');
  v_number   text := nullif(regexp_replace(coalesce(p_data ->> 'account_number', ''), '\D', '', 'g'), '');
  v_cci      text := nullif(regexp_replace(coalesce(p_data ->> 'cci', ''), '\D', '', 'g'), '');
  v_phone    text := nullif(regexp_replace(regexp_replace(coalesce(p_data ->> 'phone', ''), '\D', '', 'g'), '^51(9\d{8})$', '\1'), '');
  v_holder   text := nullif(trim(p_data ->> 'holder_name'), '');
  v_doc_type text := nullif(p_data ->> 'holder_doc_type', '');
  v_doc      text := nullif(regexp_replace(coalesce(p_data ->> 'holder_doc', ''), '\D', '', 'g'), '');
  v_active   boolean := coalesce((p_data ->> 'active')::boolean, true);
  v_default  boolean := coalesce((p_data ->> 'is_default')::boolean, false) and coalesce((p_data ->> 'active')::boolean, true);
  v_bank_code text;
  a          public.bank_accounts%rowtype;
begin
  if v_org is null or not public.has_role('ADMIN') then
    raise exception 'Solo un administrador puede registrar cuentas.';
  end if;
  if v_type is null or v_type not in ('AHORROS', 'CORRIENTE', 'BILLETERA', 'CAJA') then
    raise exception 'Seleccione el tipo de cuenta.';
  end if;
  if v_currency not in ('PEN', 'USD') then
    raise exception 'Moneda no válida.';
  end if;
  if v_alias is null or length(v_alias) not between 3 and 60 then
    raise exception 'El nombre de la cuenta debe tener entre 3 y 60 caracteres.';
  end if;

  -- Campos según el tipo
  if v_type in ('AHORROS', 'CORRIENTE') then
    v_wallet := null;
    v_phone := null;
    select code into v_bank_code from public.banks where id = v_bank;
    if v_bank_code is null then
      raise exception 'Seleccione el banco.';
    end if;
    if v_number is null or length(v_number) not between 6 and 20 then
      raise exception 'El número de cuenta debe tener entre 6 y 20 dígitos.';
    end if;
    if v_cci is null or length(v_cci) <> 20 then
      raise exception 'El CCI debe tener exactamente 20 dígitos.';
    end if;
    if left(v_cci, 3) <> v_bank_code then
      raise exception 'El CCI de una cuenta de este banco debe empezar con %.', v_bank_code;
    end if;
  elsif v_type = 'BILLETERA' then
    v_number := null;
    v_cci := null;
    if v_wallet is null or v_wallet not in ('YAPE', 'PLIN') then
      raise exception 'Indique si la billetera es Yape o Plin.';
    end if;
    if v_phone is null or v_phone !~ '^9\d{8}$' then
      raise exception 'El celular de la billetera debe tener 9 dígitos y empezar con 9.';
    end if;
    if v_currency <> 'PEN' then
      raise exception 'Yape y Plin solo operan en soles.';
    end if;
    if v_bank is not null and not exists (select 1 from public.banks where id = v_bank) then
      raise exception 'Banco no válido.';
    end if;
  else -- CAJA
    v_bank := null;
    v_wallet := null;
    v_phone := null;
    v_number := null;
    v_cci := null;
  end if;

  -- Titular
  if v_doc is null then
    v_doc_type := null;
  elsif v_doc_type = 'RUC' then
    if not public.ruc_is_valid(v_doc) then
      raise exception 'El RUC del titular no es válido (revise sus 11 dígitos).';
    end if;
  elsif v_doc_type = 'DNI' then
    if v_doc !~ '^\d{8}$' then
      raise exception 'El DNI del titular debe tener 8 dígitos.';
    end if;
  else
    raise exception 'Indique si el documento del titular es RUC o DNI.';
  end if;

  -- Duplicados (mensajes claros en lugar del error de índice)
  if v_cci is not null and exists (select 1 from public.bank_accounts
                                    where org_id = v_org and cci = v_cci and id <> v_id) then
    raise exception 'Ya existe una cuenta registrada con el CCI %.', v_cci;
  end if;
  if v_number is not null and exists (select 1 from public.bank_accounts
                                       where org_id = v_org and bank_id = v_bank and account_number = v_number
                                         and id <> v_id) then
    raise exception 'Ya existe una cuenta de este banco con el número %.', v_number;
  end if;
  if v_wallet is not null and exists (select 1 from public.bank_accounts
                                       where org_id = v_org and wallet = v_wallet and phone = v_phone and id <> v_id) then
    raise exception 'Ya existe una billetera % con el celular %.', initcap(lower(v_wallet)), v_phone;
  end if;
  if exists (select 1 from public.bank_accounts
              where org_id = v_org and lower(trim(alias)) = lower(v_alias) and id <> v_id) then
    raise exception 'Ya existe una cuenta con el nombre "%".', v_alias;
  end if;

  if p_id is not null then
    select * into a from public.bank_accounts where id = p_id and org_id = v_org for update;
    if not found then
      raise exception 'Cuenta no encontrada.';
    end if;
    if public.bank_account_has_movements(p_id)
       and (a.account_type, a.currency, coalesce(a.wallet, '')) is distinct from (v_type, v_currency, coalesce(v_wallet, '')) then
      raise exception 'La cuenta ya tiene movimientos: no se puede cambiar su tipo ni su moneda. Desactívela y registre una nueva.';
    end if;
  end if;

  -- Solo una principal por moneda y tipo
  if v_default then
    update public.bank_accounts
       set is_default = false
     where org_id = v_org and is_default and id <> v_id
       and currency = v_currency and account_type = v_type and coalesce(wallet, '') = coalesce(v_wallet, '');
  end if;

  if p_id is null then
    insert into public.bank_accounts (id, org_id, account_type, bank_id, wallet, currency, alias, account_number, cci, phone,
                                      holder_name, holder_doc_type, holder_doc, is_default, active, notes, created_by)
    values (v_id, v_org, v_type, v_bank, v_wallet, v_currency, v_alias, v_number, v_cci, v_phone,
            v_holder, v_doc_type, v_doc, v_default, v_active, nullif(trim(p_data ->> 'notes'), ''), auth.uid());
  else
    update public.bank_accounts
       set account_type = v_type, bank_id = v_bank, wallet = v_wallet, currency = v_currency, alias = v_alias,
           account_number = v_number, cci = v_cci, phone = v_phone, holder_name = v_holder,
           holder_doc_type = v_doc_type, holder_doc = v_doc, is_default = v_default, active = v_active,
           notes = nullif(trim(p_data ->> 'notes'), '')
     where id = p_id;
  end if;
  return v_id;
end;
$$;

-- Elimina una cuenta sin movimientos (con movimientos solo se desactiva)
create or replace function public.delete_bank_account(p_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org uuid := public.current_org_id();
begin
  if v_org is null or not public.has_role('ADMIN') then
    raise exception 'Solo un administrador puede eliminar cuentas.';
  end if;
  if public.bank_account_has_movements(p_id) then
    raise exception 'La cuenta tiene movimientos registrados: desactívela en lugar de eliminarla.';
  end if;
  delete from public.bank_accounts where id = p_id and org_id = v_org;
  if not found then
    raise exception 'Cuenta no encontrada.';
  end if;
end;
$$;

-- Alta o edición de un banco del catálogo (solo ADMIN). p_data: {code, name, short_name, active}
create or replace function public.save_bank(p_id uuid, p_data jsonb)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id    uuid := coalesce(p_id, gen_random_uuid());
  v_code  text := nullif(trim(p_data ->> 'code'), '');
  v_name  text := nullif(trim(p_data ->> 'name'), '');
  v_short text := nullif(trim(p_data ->> 'short_name'), '');
begin
  if public.current_org_id() is null or not public.has_role('ADMIN') then
    raise exception 'Solo un administrador puede registrar bancos.';
  end if;
  if v_code is null or v_code !~ '^\d{3}$' then
    raise exception 'El código del banco debe tener 3 dígitos (son los 3 primeros del CCI).';
  end if;
  if v_name is null then
    raise exception 'Indique el nombre del banco.';
  end if;
  if v_short is null or length(v_short) not between 2 and 20 then
    raise exception 'El nombre corto debe tener entre 2 y 20 caracteres.';
  end if;
  if exists (select 1 from public.banks where code = v_code and id <> v_id) then
    raise exception 'Ya existe un banco con el código %.', v_code;
  end if;
  if p_id is not null and exists (select 1 from public.banks where id = p_id and code <> v_code)
     and exists (select 1 from public.bank_accounts where bank_id = p_id and cci is not null) then
    raise exception 'El banco tiene cuentas con CCI registradas: su código no se puede cambiar.';
  end if;

  if p_id is null then
    insert into public.banks (id, code, name, short_name, active)
    values (v_id, v_code, v_name, v_short, coalesce((p_data ->> 'active')::boolean, true));
  else
    update public.banks
       set code = v_code, name = v_name, short_name = v_short, active = coalesce((p_data ->> 'active')::boolean, true)
     where id = p_id;
    if not found then
      raise exception 'Banco no encontrado.';
    end if;
  end if;
  return v_id;
end;
$$;

-- ---------------------------------------------------------------------
-- Cuenta en cobros y gastos
-- ---------------------------------------------------------------------

-- Valida (o asigna) la cuenta de un cobro o un gasto. Corre después de los demás triggers
-- "before" (orden alfabético: ..._zz_...), cuando payments.currency ya tomó la moneda del pedido.
create or replace function public.movement_bank_account()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  a        public.bank_accounts%rowtype;
  v_count  int;
  v_label  text;
begin
  if tg_op = 'UPDATE' then
    if tg_table_name = 'payments' then
      if new.bank_account_id is distinct from old.bank_account_id then
        raise exception 'La cuenta de un pago registrado no se puede cambiar; anúlelo y regístrelo de nuevo.';
      end if;
      return new;
    end if;
    -- Gasto editado: solo se revalida si cambió algo que afecte la cuenta
    if (new.bank_account_id, new.method, new.currency) is not distinct from
       (old.bank_account_id, old.method, old.currency) then
      return new;
    end if;
  end if;

  -- El saldo a favor no es dinero nuevo: no entra a ninguna cuenta
  if new.method = 'SALDO_A_FAVOR' then
    new.bank_account_id := null;
    return new;
  end if;

  v_label := case tg_table_name when 'payments' then 'el cobro' else 'el gasto' end;

  if new.bank_account_id is null then
    select count(*) into v_count
      from public.bank_accounts b
     where b.org_id = new.org_id and b.active and b.currency = new.currency
       and public.bank_account_accepts(b.account_type, b.wallet, new.method);
    if v_count = 0 then
      return new;  -- aún no hay cuentas compatibles configuradas
    end if;
    select b.id into new.bank_account_id
      from public.bank_accounts b
     where b.org_id = new.org_id and b.active and b.currency = new.currency
       and public.bank_account_accepts(b.account_type, b.wallet, new.method)
       and (b.is_default or v_count = 1)
     order by b.is_default desc
     limit 1;
    if new.bank_account_id is null then
      raise exception 'Seleccione la cuenta de %: hay varias cuentas en % para %.',
        v_label, new.currency, initcap(lower(new.method));
    end if;
    return new;
  end if;

  select * into a from public.bank_accounts where id = new.bank_account_id and org_id = new.org_id;
  if not found then
    raise exception 'Cuenta no válida.';
  end if;
  if not a.active and (tg_op = 'INSERT' or new.bank_account_id is distinct from old.bank_account_id) then
    raise exception 'La cuenta "%" está desactivada.', a.alias;
  end if;
  if a.currency <> new.currency then
    raise exception 'La cuenta "%" es en % y % es en %.', a.alias, a.currency, v_label, new.currency;
  end if;
  if not public.bank_account_accepts(a.account_type, a.wallet, new.method) then
    raise exception 'La cuenta "%" no corresponde al método %.', a.alias, initcap(lower(new.method));
  end if;
  return new;
end;
$$;

create trigger payments_zz_bank_account before insert or update on public.payments
  for each row execute function public.movement_bank_account();
create trigger expenses_zz_bank_account before insert or update on public.expenses
  for each row execute function public.movement_bank_account();

-- Gastos: ahora con la cuenta de origen (última versión anterior: 0019_gastos_prestamos.sql)
-- p_data: {expense_date, category, description, supplier, document_ref, amount, currency, method,
--          bank_account_id, notes, branch_id}
create or replace function public.save_expense(p_id uuid, p_data jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org     uuid := public.current_org_id();
  v_id      uuid := coalesce(p_id, gen_random_uuid());
  v_number  text;
  v_branch  uuid := coalesce(nullif(p_data ->> 'branch_id', '')::uuid, public.default_branch_id(v_org));
  v_date    date := coalesce(nullif(p_data ->> 'expense_date', '')::date, current_date);
  v_account uuid := nullif(p_data ->> 'bank_account_id', '')::uuid;
  e         public.expenses%rowtype;
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede registrar gastos.';
  end if;
  if not public.has_branch_access(v_branch) then
    raise exception 'Sucursal no válida.';
  end if;
  if v_date > current_date then
    raise exception 'La fecha del gasto no puede ser futura.';
  end if;
  if coalesce(nullif(p_data ->> 'amount', '')::numeric, 0) <= 0 then
    raise exception 'El monto debe ser mayor que cero.';
  end if;
  if length(trim(coalesce(p_data ->> 'description', ''))) = 0 then
    raise exception 'Indique la descripción del gasto.';
  end if;

  if p_id is null then
    v_number := public.next_document_number(v_org, 'GA');
    insert into public.expenses (id, org_id, branch_id, number, expense_date, category, description, supplier,
                                 document_ref, amount, currency, method, bank_account_id, notes, created_by)
    values (v_id, v_org, v_branch, v_number, v_date, p_data ->> 'category', trim(p_data ->> 'description'),
            nullif(trim(p_data ->> 'supplier'), ''), nullif(trim(p_data ->> 'document_ref'), ''),
            (p_data ->> 'amount')::numeric, coalesce(nullif(p_data ->> 'currency', ''), 'PEN'), p_data ->> 'method',
            v_account, nullif(trim(p_data ->> 'notes'), ''), auth.uid());
  else
    select * into e from public.expenses where id = p_id and org_id = v_org for update;
    if not found then
      raise exception 'Gasto no encontrado.';
    end if;
    if e.voided then
      raise exception 'El gasto está anulado y no puede modificarse.';
    end if;
    v_number := e.number;
    update public.expenses
       set branch_id = v_branch, expense_date = v_date, category = p_data ->> 'category',
           description = trim(p_data ->> 'description'), supplier = nullif(trim(p_data ->> 'supplier'), ''),
           document_ref = nullif(trim(p_data ->> 'document_ref'), ''), amount = (p_data ->> 'amount')::numeric,
           currency = coalesce(nullif(p_data ->> 'currency', ''), 'PEN'), method = p_data ->> 'method',
           bank_account_id = v_account, notes = nullif(trim(p_data ->> 'notes'), '')
     where id = p_id;
  end if;
  return jsonb_build_object('id', v_id, 'number', v_number);
end;
$$;

-- ---------------------------------------------------------------------
-- Entradas y salidas por cuenta en un periodo
-- Entradas: cobros de pedidos vigentes (incluye el excedente que pasó al saldo a favor;
-- los pagos con saldo a favor no son dinero nuevo). Salidas: gastos vigentes.
-- ---------------------------------------------------------------------
create or replace function public.bank_accounts_summary(p_from date, p_to date)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_org uuid := public.current_org_id();
  v_result jsonb;
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede ver los movimientos por cuenta.';
  end if;

  with
  income as (
    select p.bank_account_id, p.currency, sum(p.amount + p.credit_excess) amt, count(*) n
      from public.payments p
     where p.org_id = v_org and not p.voided and p.method <> 'SALDO_A_FAVOR'
       and p.payment_date between p_from and p_to
     group by 1, 2),
  outflow as (
    select e.bank_account_id, e.currency, sum(e.amount) amt, count(*) n
      from public.expenses e
     where e.org_id = v_org and not e.voided and e.expense_date between p_from and p_to
     group by 1, 2)
  select jsonb_build_object(
    'from', p_from, 'to', p_to,
    'accounts', (select coalesce(jsonb_agg(jsonb_build_object(
                    'id', b.id,
                    'income', coalesce(i.amt, 0), 'income_count', coalesce(i.n, 0),
                    'outflow', coalesce(o.amt, 0), 'outflow_count', coalesce(o.n, 0))), '[]'::jsonb)
                   from public.bank_accounts b
                   left join income i on i.bank_account_id = b.id
                   left join outflow o on o.bank_account_id = b.id
                  where b.org_id = v_org),
    'unassigned', (select coalesce(jsonb_agg(jsonb_build_object(
                      'currency', c.currency,
                      'income', coalesce(i.amt, 0), 'income_count', coalesce(i.n, 0),
                      'outflow', coalesce(o.amt, 0), 'outflow_count', coalesce(o.n, 0))), '[]'::jsonb)
                     from (values ('PEN'), ('USD')) c (currency)
                     left join income i on i.bank_account_id is null and i.currency = c.currency
                     left join outflow o on o.bank_account_id is null and o.currency = c.currency
                    where i.n is not null or o.n is not null))
    into v_result;
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------
-- RLS (escritura solo vía funciones)
-- ---------------------------------------------------------------------
alter table public.banks         enable row level security;
alter table public.bank_accounts enable row level security;

create policy banks_select on public.banks for select to authenticated using (true);
create policy bank_accounts_select on public.bank_accounts for select to authenticated
  using (org_id = public.current_org_id() and public.has_role('ADMIN', 'GERENTE', 'VENDEDOR'));

-- ---------------------------------------------------------------------
-- Permisos
-- ---------------------------------------------------------------------
revoke execute on function public.movement_bank_account() from public, anon, authenticated;
revoke execute on function public.bank_account_has_movements(uuid) from public, anon, authenticated;
grant execute on function public.bank_account_has_movements(uuid) to service_role;

do $$
declare
  f text;
begin
  foreach f in array array[
    'public.ruc_is_valid(text)',
    'public.bank_account_accepts(text, text, text)',
    'public.save_bank_account(uuid, jsonb)',
    'public.delete_bank_account(uuid)',
    'public.save_bank(uuid, jsonb)',
    'public.save_expense(uuid, jsonb)',
    'public.bank_accounts_summary(date, date)'
  ] loop
    execute format('revoke execute on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated, service_role', f);
  end loop;
end;
$$;

-- >>> 0028_saldo_a_favor_cuentas.sql
-- =====================================================================
-- 0028_saldo_a_favor_cuentas.sql
-- El saldo a favor (0026) también indica la cuenta (0027) donde entra o
-- de donde sale el dinero:
--   * DEPOSITO y DEVOLUCION: cuenta elegida (o la única/principal del método).
--   * EXCEDENTE: la misma cuenta del pago que lo generó.
--   * APLICACION: sin cuenta (no es dinero nuevo).
-- Resumen por cuenta: los depósitos suman como entradas y las devoluciones
-- como salidas (el excedente ya está dentro del pago).
-- =====================================================================

alter table public.customer_credits add column bank_account_id uuid references public.bank_accounts (id);
create index customer_credits_bank_account_idx on public.customer_credits (bank_account_id, movement_date)
  where bank_account_id is not null;

-- ---------------------------------------------------------------------
-- Validación/asignación de la cuenta (última versión anterior: 0027)
-- ---------------------------------------------------------------------
create or replace function public.movement_bank_account()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  a        public.bank_accounts%rowtype;
  v_count  int;
  v_label  text;
begin
  if tg_op = 'UPDATE' then
    if tg_table_name in ('payments', 'customer_credits') then
      if new.bank_account_id is distinct from old.bank_account_id then
        raise exception 'La cuenta de un movimiento registrado no se puede cambiar; anúlelo y regístrelo de nuevo.';
      end if;
      return new;
    end if;
    -- Gasto editado: solo se revalida si cambió algo que afecte la cuenta
    if (new.bank_account_id, new.method, new.currency) is not distinct from
       (old.bank_account_id, old.method, old.currency) then
      return new;
    end if;
  end if;

  -- El saldo a favor no es dinero nuevo: no entra a ninguna cuenta
  if new.method is null or new.method = 'SALDO_A_FAVOR' then
    new.bank_account_id := null;
    return new;
  end if;

  v_label := case tg_table_name when 'payments' then 'el cobro' when 'customer_credits' then 'el movimiento'
                                else 'el gasto' end;

  if new.bank_account_id is null then
    select count(*) into v_count
      from public.bank_accounts b
     where b.org_id = new.org_id and b.active and b.currency = new.currency
       and public.bank_account_accepts(b.account_type, b.wallet, new.method);
    if v_count = 0 then
      return new;  -- aún no hay cuentas compatibles configuradas
    end if;
    select b.id into new.bank_account_id
      from public.bank_accounts b
     where b.org_id = new.org_id and b.active and b.currency = new.currency
       and public.bank_account_accepts(b.account_type, b.wallet, new.method)
       and (b.is_default or v_count = 1)
     order by b.is_default desc
     limit 1;
    if new.bank_account_id is null then
      raise exception 'Seleccione la cuenta de %: hay varias cuentas en % para %.',
        v_label, new.currency, initcap(lower(new.method));
    end if;
    return new;
  end if;

  select * into a from public.bank_accounts where id = new.bank_account_id and org_id = new.org_id;
  if not found then
    raise exception 'Cuenta no válida.';
  end if;
  if not a.active and (tg_op = 'INSERT' or new.bank_account_id is distinct from old.bank_account_id) then
    raise exception 'La cuenta "%" está desactivada.', a.alias;
  end if;
  if a.currency <> new.currency then
    raise exception 'La cuenta "%" es en % y % es en %.', a.alias, a.currency, v_label, new.currency;
  end if;
  if not public.bank_account_accepts(a.account_type, a.wallet, new.method) then
    raise exception 'La cuenta "%" no corresponde al método %.', a.alias, initcap(lower(new.method));
  end if;
  return new;
end;
$$;

create trigger customer_credits_zz_bank_account before insert or update on public.customer_credits
  for each row execute function public.movement_bank_account();

create or replace function public.bank_account_has_movements(p_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from public.payments where bank_account_id = p_id)
      or exists (select 1 from public.expenses where bank_account_id = p_id)
      or exists (select 1 from public.customer_credits where bank_account_id = p_id);
$$;

-- ---------------------------------------------------------------------
-- Depósito y devolución con cuenta (última versión anterior: 0026)
-- p_data: {..., bank_account_id}
-- ---------------------------------------------------------------------
create or replace function public.register_customer_deposit(p_customer_id uuid, p_data jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org      uuid := public.current_org_id();
  v_id       uuid := gen_random_uuid();
  v_branch   uuid := coalesce(nullif(p_data ->> 'branch_id', '')::uuid, public.default_branch_id(v_org));
  v_date     date := coalesce(nullif(p_data ->> 'movement_date', '')::date, current_date);
  v_amount   numeric := coalesce(nullif(p_data ->> 'amount', '')::numeric, 0);
  v_currency text := coalesce(nullif(p_data ->> 'currency', ''), 'PEN');
  v_receipt  text;
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE', 'VENDEDOR') then
    raise exception 'No tiene permisos para registrar depósitos.';
  end if;
  if not exists (select 1 from public.customers where id = p_customer_id and org_id = v_org) then
    raise exception 'Cliente no encontrado.';
  end if;
  if not public.has_branch_access(v_branch) then
    raise exception 'Sucursal no válida.';
  end if;
  if v_amount <= 0 then
    raise exception 'El monto debe ser mayor que cero.';
  end if;
  if v_date > current_date then
    raise exception 'La fecha del depósito no puede ser futura.';
  end if;

  v_receipt := public.next_document_number(v_org, 'RI');
  insert into public.customer_credits (id, org_id, branch_id, customer_id, kind, movement_date, amount, currency, method,
                                       reference, notes, received_from, receipt_number, bank_account_id, created_by)
  values (v_id, v_org, v_branch, p_customer_id, 'DEPOSITO', v_date, round(v_amount, 2), v_currency, p_data ->> 'method',
          nullif(trim(p_data ->> 'reference'), ''), nullif(trim(p_data ->> 'notes'), ''),
          nullif(trim(p_data ->> 'received_from'), ''), v_receipt, nullif(p_data ->> 'bank_account_id', '')::uuid,
          auth.uid());
  return jsonb_build_object('id', v_id, 'receipt_number', v_receipt);
end;
$$;

create or replace function public.refund_customer_credit(p_customer_id uuid, p_data jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org      uuid := public.current_org_id();
  v_id       uuid := gen_random_uuid();
  v_branch   uuid := coalesce(nullif(p_data ->> 'branch_id', '')::uuid, public.default_branch_id(v_org));
  v_date     date := coalesce(nullif(p_data ->> 'movement_date', '')::date, current_date);
  v_amount   numeric := round(coalesce(nullif(p_data ->> 'amount', '')::numeric, 0), 2);
  v_currency text := coalesce(nullif(p_data ->> 'currency', ''), 'PEN');
  v_balance  numeric;
  v_receipt  text;
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede devolver saldo a favor.';
  end if;
  if not exists (select 1 from public.customers where id = p_customer_id and org_id = v_org) then
    raise exception 'Cliente no encontrado.';
  end if;
  if not public.has_branch_access(v_branch) then
    raise exception 'Sucursal no válida.';
  end if;
  if v_amount <= 0 then
    raise exception 'El monto debe ser mayor que cero.';
  end if;
  if v_date > current_date then
    raise exception 'La fecha de la devolución no puede ser futura.';
  end if;

  perform public.lock_customer_credit(p_customer_id, v_currency);
  v_balance := public.customer_credit_balance(p_customer_id, v_currency);
  if v_amount > v_balance then
    raise exception 'La devolución (%) supera el saldo a favor del cliente (%).',
      public.format_money(v_amount, v_currency), public.format_money(v_balance, v_currency);
  end if;

  v_receipt := public.next_document_number(v_org, 'RE');
  insert into public.customer_credits (id, org_id, branch_id, customer_id, kind, movement_date, amount, currency, method,
                                       reference, notes, receipt_number, bank_account_id, created_by)
  values (v_id, v_org, v_branch, p_customer_id, 'DEVOLUCION', v_date, v_amount, v_currency, p_data ->> 'method',
          nullif(trim(p_data ->> 'reference'), ''), nullif(trim(p_data ->> 'notes'), ''), v_receipt,
          nullif(p_data ->> 'bank_account_id', '')::uuid, auth.uid());
  return jsonb_build_object('id', v_id, 'receipt_number', v_receipt);
end;
$$;

-- ---------------------------------------------------------------------
-- Pagos: el excedente toma la cuenta del pago (última versión anterior: 0026)
-- ---------------------------------------------------------------------
create or replace function public.payments_after_write()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_number   text;
  v_customer uuid;
  v_method   text := case when new.method = 'SALDO_A_FAVOR' then 'saldo a favor' else initcap(lower(new.method)) end;
begin
  if tg_op = 'UPDATE' and new.voided = old.voided then
    return null;      -- p. ej. asignación del número de recibo
  end if;

  update public.orders o
     set amount_paid = coalesce((select sum(amount) from public.payments
                                  where order_id = new.order_id and not voided), 0)
   where o.id = new.order_id;

  select number, customer_id into v_number, v_customer from public.orders where id = new.order_id;
  if tg_op = 'INSERT' then
    if new.method = 'SALDO_A_FAVOR' then
      insert into public.customer_credits (org_id, branch_id, customer_id, kind, movement_date, amount, currency,
                                           notes, receipt_number, payment_id, created_by)
      values (new.org_id, new.branch_id, v_customer, 'APLICACION', new.payment_date, new.amount, new.currency,
              'Aplicado al pedido ' || v_number, new.receipt_number, new.id, new.created_by);
    end if;
    if new.credit_excess > 0 then
      insert into public.customer_credits (org_id, branch_id, customer_id, kind, movement_date, amount, currency, method,
                                           reference, notes, received_from, receipt_number, payment_id,
                                           bank_account_id, created_by)
      values (new.org_id, new.branch_id, v_customer, 'EXCEDENTE', new.payment_date, new.credit_excess, new.currency,
              new.method, new.reference, 'Excedente del pago del pedido ' || v_number, new.received_from,
              new.receipt_number, new.id, new.bank_account_id, new.created_by);
    end if;

    perform public.log_order_event(new.order_id, 'PAGO',
      public.current_user_name() || ' registró ' ||
      case when new.is_advance then 'un adelanto' else 'un pago' end || ' de ' ||
      public.format_money(new.amount, new.currency) ||
      ' (' || v_method || ') en ' || v_number ||
      coalesce('. Recibo ' || new.receipt_number, '') ||
      case when new.credit_excess > 0
           then '. ' || public.format_money(new.credit_excess, new.currency) || ' pasaron al saldo a favor del cliente'
           else '' end || '.',
      null, new.amount::text);
  elsif new.voided and not old.voided then
    -- El saldo a favor generado por el pago no debe estar ya usado
    if new.credit_excess > 0 then
      perform public.lock_customer_credit(v_customer, new.currency);
      if public.customer_credit_balance(v_customer, new.currency) < new.credit_excess then
        raise exception 'El saldo a favor que generó este pago (%) ya se usó o se devolvió; anule primero esos movimientos.',
          public.format_money(new.credit_excess, new.currency);
      end if;
    end if;
    update public.customer_credits
       set voided = true, voided_at = now(), voided_by = auth.uid(), void_reason = 'Pago anulado: ' || new.void_reason
     where payment_id = new.id and not voided;

    perform public.log_order_event(new.order_id, 'PAGO',
      public.current_user_name() || ' anuló un pago de ' || public.format_money(new.amount, new.currency) ||
      ' en ' || v_number || coalesce(' (recibo ' || new.receipt_number || ')', '') ||
      '. Motivo: ' || new.void_reason || '.',
      new.amount::text, null);
  end if;
  return null;
end;
$$;

-- ---------------------------------------------------------------------
-- Entradas y salidas por cuenta (última versión anterior: 0027)
-- Entradas: cobros vigentes (con su excedente) + depósitos del saldo a favor.
-- Salidas: gastos vigentes + devoluciones del saldo a favor.
-- ---------------------------------------------------------------------
create or replace function public.bank_accounts_summary(p_from date, p_to date)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_org uuid := public.current_org_id();
  v_result jsonb;
begin
  if v_org is null or not public.has_role('ADMIN', 'GERENTE') then
    raise exception 'Solo un administrador o gerente puede ver los movimientos por cuenta.';
  end if;

  with
  income as (
    select bank_account_id, currency, sum(amt) amt, count(*) n from (
      select p.bank_account_id, p.currency, p.amount + p.credit_excess amt
        from public.payments p
       where p.org_id = v_org and not p.voided and p.method <> 'SALDO_A_FAVOR'
         and p.payment_date between p_from and p_to
      union all
      select cc.bank_account_id, cc.currency, cc.amount
        from public.customer_credits cc
       where cc.org_id = v_org and not cc.voided and cc.kind = 'DEPOSITO'
         and cc.movement_date between p_from and p_to) x
     group by 1, 2),
  outflow as (
    select bank_account_id, currency, sum(amt) amt, count(*) n from (
      select e.bank_account_id, e.currency, e.amount amt
        from public.expenses e
       where e.org_id = v_org and not e.voided and e.expense_date between p_from and p_to
      union all
      select cc.bank_account_id, cc.currency, cc.amount
        from public.customer_credits cc
       where cc.org_id = v_org and not cc.voided and cc.kind = 'DEVOLUCION'
         and cc.movement_date between p_from and p_to) x
     group by 1, 2)
  select jsonb_build_object(
    'from', p_from, 'to', p_to,
    'accounts', (select coalesce(jsonb_agg(jsonb_build_object(
                    'id', b.id,
                    'income', coalesce(i.amt, 0), 'income_count', coalesce(i.n, 0),
                    'outflow', coalesce(o.amt, 0), 'outflow_count', coalesce(o.n, 0))), '[]'::jsonb)
                   from public.bank_accounts b
                   left join income i on i.bank_account_id = b.id
                   left join outflow o on o.bank_account_id = b.id
                  where b.org_id = v_org),
    'unassigned', (select coalesce(jsonb_agg(jsonb_build_object(
                      'currency', c.currency,
                      'income', coalesce(i.amt, 0), 'income_count', coalesce(i.n, 0),
                      'outflow', coalesce(o.amt, 0), 'outflow_count', coalesce(o.n, 0))), '[]'::jsonb)
                     from (values ('PEN'), ('USD')) c (currency)
                     left join income i on i.bank_account_id is null and i.currency = c.currency
                     left join outflow o on o.bank_account_id is null and o.currency = c.currency
                    where i.n is not null or o.n is not null))
    into v_result;
  return v_result;
end;
$$;

revoke execute on function public.movement_bank_account() from public, anon, authenticated;
revoke execute on function public.bank_account_has_movements(uuid) from public, anon, authenticated;
grant execute on function public.bank_account_has_movements(uuid) to service_role;

-- >>> 0029_dashboard_periodo.sql
-- =====================================================================
-- 0029_dashboard_periodo.sql
--   Dashboard filtrado por periodo: get_dashboard(p_branch_id, p_from, p_to).
--   * Dependen del periodo: ventas, cobrado (y su comparación con el
--     periodo anterior de igual duración), la serie de ventas y cobranza
--     (por semana si el rango dura hasta 62 días; si no, por mes) y los
--     pedidos por estado y por servicio (pedidos creados en el periodo).
--   * Muestran el estado de hoy: pedidos activos, en producción, por
--     entregar, atrasados, cotizaciones pendientes, por cobrar, producción
--     por etapa, próximas entregas y alertas.
--   * Sin fechas toma el mes en curso (comportamiento anterior).
--   (Versión anterior: 0026_saldo_a_favor.sql)
-- =====================================================================

drop function if exists public.get_dashboard(uuid);

create or replace function public.get_dashboard(
  p_branch_id uuid default null,
  p_from      date default null,
  p_to        date default null
)
returns jsonb
language sql
stable
set search_path = public
as $$
  with params as (
    -- Periodo anterior: si empieza el día 1, los mismos días n meses antes (1–15 dic ↔ 1–15 nov,
    -- ene–nov ↔ ene–nov del año pasado); si no, los días inmediatamente previos de igual duración.
    select f, t,
           case when extract(day from f) = 1 then (f - make_interval(months => n))::date else (f - (t - f + 1))::date end as pf,
           case when extract(day from f) <> 1 then (f - 1)::date
                -- termina a fin de mes → el anterior también (nov 1–30 ↔ oct 1–31)
                when t = (date_trunc('month', t) + interval '1 month - 1 day')::date
                  then (date_trunc('month', t) - make_interval(months => n) + interval '1 month - 1 day')::date
                else (t - make_interval(months => n))::date end as pt,
           case when t - f <= 62 then 'week' else 'month' end as g
      from (select f, t,
                   ((extract(year from t) * 12 + extract(month from t)) - (extract(year from f) * 12 + extract(month from f)) + 1)::int as n
              from (select coalesce(p_from, date_trunc('month', current_date)::date) as f,
                           coalesce(p_to, current_date) as t) y) x
  ),
  orders_b as (
    select * from public.orders where p_branch_id is null or branch_id = p_branch_id
  ),
  orders_p as (
    select o.* from orders_b o, params p where o.created_at::date between p.f and p.t
  ),
  active_orders as (
    select * from orders_b where status not in ('ENTREGADO', 'CERRADO', 'CANCELADO')
  ),
  quotations_b as (
    select * from public.quotations where p_branch_id is null or branch_id = p_branch_id
  ),
  payments_b as (
    select currency, amount, payment_date from public.payments
     where not voided and method <> 'SALDO_A_FAVOR' and (p_branch_id is null or branch_id = p_branch_id)
    union all
    select currency, case when kind = 'DEVOLUCION' then -amount else amount end, movement_date
      from public.customer_credits
     where not voided and kind <> 'APLICACION' and (p_branch_id is null or branch_id = p_branch_id)
  ),
  buckets as (
    select greatest(b::date, p.f) as bf,
           least((b + case when p.g = 'week' then interval '1 week' else interval '1 month' end - interval '1 day')::date, p.t) as bt
      from params p,
           generate_series(date_trunc(p.g, p.f::timestamp), p.t::timestamp,
                           case when p.g = 'week' then interval '1 week' else interval '1 month' end) b
  )
  select jsonb_build_object(
    'period', (select jsonb_build_object('from', f, 'to', t, 'prev_from', pf, 'prev_to', pt, 'granularity', g) from params),
    'kpis', jsonb_build_object(
      'active_orders',        (select count(*) from active_orders),
      'in_production',        (select count(*) from active_orders where status in ('DISENO', 'PRODUCCION', 'CONTROL_CALIDAD')),
      'ready_to_deliver',     (select count(*) from active_orders where status = 'LISTO_ENTREGA'),
      'pending_quotations',   (select count(*) from quotations_b where status in ('BORRADOR', 'ENVIADA')),
      'sales_period',         (select coalesce(sum(total), 0) from orders_p where currency = 'PEN' and status <> 'CANCELADO'),
      'sales_period_usd',     (select coalesce(sum(total), 0) from orders_p where currency = 'USD' and status <> 'CANCELADO'),
      'sales_prev',           (select coalesce(sum(o.total), 0) from orders_b o, params p
                                where o.currency = 'PEN' and o.status <> 'CANCELADO' and o.created_at::date between p.pf and p.pt),
      'collected_period',     (select coalesce(sum(amount), 0) from payments_b, params p
                                where currency = 'PEN' and payment_date between p.f and p.t),
      'collected_period_usd', (select coalesce(sum(amount), 0) from payments_b, params p
                                where currency = 'USD' and payment_date between p.f and p.t),
      'collected_prev',       (select coalesce(sum(amount), 0) from payments_b, params p
                                where currency = 'PEN' and payment_date between p.pf and p.pt),
      'orders_period',        (select count(*) from orders_p where status <> 'CANCELADO'),
      'receivable',           (select coalesce(sum(balance), 0) from orders_b
                                where currency = 'PEN' and status <> 'CANCELADO' and balance > 0),
      'receivable_usd',       (select coalesce(sum(balance), 0) from orders_b
                                where currency = 'USD' and status <> 'CANCELADO' and balance > 0),
      'overdue_orders',       (select count(*) from active_orders where due_date < current_date and status <> 'PAUSADO')
    ),
    'orders_by_status', (select coalesce(jsonb_agg(jsonb_build_object('status', status, 'count', c) order by c desc), '[]')
                           from (select status, count(*) c from orders_p group by status) s),
    'sales_trend', (select coalesce(jsonb_agg(jsonb_build_object(
                       'from', bk.bf,
                       'to', bk.bt,
                       'sales', (select coalesce(sum(total), 0) from orders_b
                                  where currency = 'PEN' and status <> 'CANCELADO' and created_at::date between bk.bf and bk.bt),
                       'collected', (select coalesce(sum(amount), 0) from payments_b
                                      where currency = 'PEN' and payment_date between bk.bf and bk.bt)) order by bk.bf), '[]')
                      from buckets bk),
    'orders_by_service', (select coalesce(jsonb_agg(jsonb_build_object('service', st.name, 'count', c) order by c desc), '[]')
                            from (select service_type_id, count(*) c from orders_p
                                   where status <> 'CANCELADO' group by service_type_id) s
                            join public.service_types st on st.id = s.service_type_id),
    'production_by_stage', (select coalesce(jsonb_agg(jsonb_build_object('stage', name, 'position', position, 'count', c) order by position), '[]')
                              from (select ops.name, min(ops.position) position, count(*) c
                                      from public.order_production_stages ops
                                      join active_orders o on o.id = ops.order_id
                                     where ops.is_current
                                     group by ops.name) s),
    'upcoming_deliveries', (select coalesce(jsonb_agg(row_to_json(u) order by u.due_date), '[]')
                              from (select o.id, o.number, c.full_name as customer_name, o.title, o.due_date,
                                           o.status, o.balance, o.currency
                                      from active_orders o join public.customers c on c.id = o.customer_id
                                     where o.due_date is not null and o.status <> 'PAUSADO'
                                     order by o.due_date limit 10) u),
    'alerts', jsonb_build_object(
      'overdue', (select coalesce(jsonb_agg(row_to_json(a)), '[]') from (
                    select o.id, o.number, c.full_name as customer_name, o.due_date
                      from active_orders o join public.customers c on c.id = o.customer_id
                     where o.due_date < current_date and o.status <> 'PAUSADO'
                     order by o.due_date limit 10) a),
      'pending_quotations', (select coalesce(jsonb_agg(row_to_json(a)), '[]') from (
                    select q.id, q.number, c.full_name as customer_name, q.expiry_date, q.total, q.currency
                      from quotations_b q join public.customers c on c.id = q.customer_id
                     where q.status in ('BORRADOR', 'ENVIADA')
                     order by q.expiry_date limit 10) a),
      'pending_payments', (select coalesce(jsonb_agg(row_to_json(a)), '[]') from (
                    select o.id, o.number, c.full_name as customer_name, o.balance, o.currency
                      from orders_b o join public.customers c on c.id = o.customer_id
                     where o.status in ('LISTO_ENTREGA', 'ENTREGADO') and o.balance > 0
                     order by o.balance desc limit 10) a),
      'upcoming', (select coalesce(jsonb_agg(row_to_json(a)), '[]') from (
                    select o.id, o.number, c.full_name as customer_name, o.due_date
                      from active_orders o join public.customers c on c.id = o.customer_id
                     where o.due_date between current_date and current_date + 7
                     order by o.due_date limit 10) a)
    )
  );
$$;

revoke execute on function public.get_dashboard(uuid, date, date) from public, anon;
grant execute on function public.get_dashboard(uuid, date, date) to authenticated, service_role;
