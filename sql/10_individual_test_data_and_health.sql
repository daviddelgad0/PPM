-- 10: Part B (individual). Extra test data and a read-only connectivity check.

-- A production order that is still Planned (not released), so the
-- "order is not open for work" rule can be tested. Same product, routing
-- and sales order line as PO3-205.
insert into ppm.production_order
    (production_order_number, product_id, routing_id, so_line_id, quantity_to_make, order_date, planned_release_date, status)
select 'PO3-206', product_id, routing_id, so_line_id, 2, current_date, current_date + 14, 'Planned'
from ppm.production_order where production_order_number = 'PO3-205'
on conflict (production_order_number) do nothing;

insert into ppm.production_item (barcode, production_order_id, unit_seq)
select v.barcode, po.order_id, v.unit_seq
from ppm.production_order po
cross join (values ('PI-2026-000030', 1), ('PI-2026-000031', 2)) v(barcode, unit_seq)
where po.production_order_number = 'PO3-206'
  and not exists (select 1 from ppm.production_item x where x.barcode = v.barcode);

-- Read-only health check used by the deployed app's /api/health endpoint.
create or replace function public.ppm_health()
returns jsonb language sql stable security definer set search_path = '' as $$
    select jsonb_build_object(
        'database', current_database(),
        'server_time', now(),
        'production_items', (select count(*) from ppm.production_item),
        'production_orders', (select count(*) from ppm.production_order),
        'employees', (select count(*) from ppm.employee),
        'operation_activities', (select count(*) from ppm.operation_activity),
        'inspections', (select count(*) from ppm.inspection));
$$;
revoke all on function public.ppm_health() from public;
grant execute on function public.ppm_health() to anon, authenticated;
