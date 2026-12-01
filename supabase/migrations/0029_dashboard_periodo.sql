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
