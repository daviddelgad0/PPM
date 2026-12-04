-- 11: App functions written against the consolidated PPM ERD (no tables or columns are changed).
-- The badge code is ppm.employee.employee_id. A step's status is derived from OPERATION_ACTIVITY and INSPECTION.
-- Helper functions start with an underscore and are not callable from the browser/API.

create or replace function public._ppm_fmt_time(p_ts timestamptz)
returns text language sql immutable set search_path = '' as $$
    select to_char(p_ts at time zone 'America/Los_Angeles', 'HH24:MI');
$$;

create or replace function public._ppm_find_employee(p_code text)
returns ppm.employee language plpgsql stable security definer set search_path = '' as $$
declare e ppm.employee;
begin
    select * into e from ppm.employee where upper(employee_id) = upper(trim(coalesce(p_code, '')));
    if not found then
        raise exception 'Badge not recognized'
            using errcode = 'PT404',
                  detail = format('No employee has the ID %s. Nothing was recorded.', coalesce(nullif(trim(p_code), ''), '(blank)')),
                  hint = 'Check the number, or scan the badge again. Still not recognized: ask your supervisor.';
    end if;
    return e;
end $$;

create or replace function public._ppm_lock_item(p_barcode text)
returns table (o_item_id text, o_order text, o_order_status text)
language plpgsql security definer set search_path = '' as $$
begin
    return query
        select pi.production_item_id, po.production_order_id, po.order_status
        from ppm.production_item pi
        join ppm.production_order po on po.production_order_id = pi.production_order_id
        where pi.barcode = upper(trim(coalesce(p_barcode, '')))
        for update of pi;
    if not found then
        raise exception 'Item not found'
            using errcode = 'PT404',
                  detail = format('No production item has the ID %s. Nothing was recorded.', coalesce(nullif(trim(p_barcode), ''), '(blank)')),
                  hint = 'Check the number digit by digit, or scan again. Still not found: set the item aside and tell your supervisor.';
    end if;
end $$;

-- One row per routing step of the item, with its derived status.
create or replace function public._ppm_step_status(p_item_id text)
returns table (routing_id text, routing_step_id text, sequence_no integer, operation_code text, operation_name text,
               inspection_required boolean, status text, activity_id text, attempt_no integer,
               start_time timestamptz, end_time timestamptz, employee_id text, employee_name text,
               inspection_result text, inspected_at timestamptz, inspector_name text)
language sql stable security definer set search_path = '' as $$
    select rs.routing_id, rs.routing_step_id, rs.sequence_no, rs.operation_id, o.operation_name, rs.requires_inspection,
           case when a.activity_id is null then 'Not started'
                when a.end_time is null then 'In progress'
                when not rs.requires_inspection then 'Done'
                when i.inspection_id is null then 'Awaiting inspection'
                when i.result = 'Pass' then 'Done'
                else 'Failed inspection' end,
           a.activity_id, a.attempt_no, a.start_time, a.end_time, a.employee_id, e.employee_name,
           i.result, i.inspection_time, ie.employee_name
    from ppm.production_item pi
    join ppm.production_order po on po.production_order_id = pi.production_order_id
    join ppm.routing_step rs on rs.routing_id = po.routing_id
    join ppm.operation o on o.operation_id = rs.operation_id
    left join lateral (select x.* from ppm.operation_activity x
                       where x.production_item_id = pi.production_item_id and x.routing_step_id = rs.routing_step_id
                       order by x.attempt_no desc limit 1) a on true
    left join ppm.employee e on e.employee_id = a.employee_id
    left join lateral (select y.* from ppm.inspection y where y.activity_id = a.activity_id
                       order by y.inspection_time desc limit 1) i on true
    left join ppm.employee ie on ie.employee_id = i.inspector_id
    where pi.production_item_id = p_item_id
    order by rs.sequence_no;
$$;

revoke all on function public._ppm_fmt_time(timestamptz), public._ppm_find_employee(text),
                       public._ppm_lock_item(text), public._ppm_step_status(text) from public, anon, authenticated;

-- ---------------------------------------------------------------------------------------------

create or replace function public.ppm_get_employee(p_employee_code text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare e ppm.employee;
begin
    e := public._ppm_find_employee(p_employee_code);
    return jsonb_build_object('code', e.employee_id, 'name', e.employee_name, 'role', e.role);
end $$;

create or replace function public.ppm_items_today(p_employee_code text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare e ppm.employee;
begin
    e := public._ppm_find_employee(p_employee_code);
    return coalesce((
        select jsonb_agg(jsonb_build_object('barcode', z.barcode, 'product_name', z.product_name,
                                            'sequence_no', z.sequence_no, 'operation', z.operation, 'at', z.at_time)
                         order by z.at_time desc)
        from (select * from (
            select distinct on (pi.production_item_id)
                   pi.barcode, it.item_name as product_name, rs.sequence_no, o.operation_name as operation, x.at_time
            from (
                select a.production_item_id, a.routing_step_id, coalesce(a.end_time, a.start_time) as at_time
                from ppm.operation_activity a
                where a.employee_id = e.employee_id
                  and (a.start_time at time zone 'America/Los_Angeles')::date = (now() at time zone 'America/Los_Angeles')::date
                union all
                select a.production_item_id, a.routing_step_id, i.inspection_time
                from ppm.inspection i join ppm.operation_activity a on a.activity_id = i.activity_id
                where i.inspector_id = e.employee_id
                  and (i.inspection_time at time zone 'America/Los_Angeles')::date = (now() at time zone 'America/Los_Angeles')::date
            ) x
            join ppm.production_item pi on pi.production_item_id = x.production_item_id
            join ppm.production_order po on po.production_order_id = pi.production_order_id
            join ppm.routing r on r.routing_id = po.routing_id
            join ppm.item it on it.item_id = r.item_id
            join ppm.routing_step rs on rs.routing_step_id = x.routing_step_id
            join ppm.operation o on o.operation_id = rs.operation_id
            order by pi.production_item_id, x.at_time desc) d
            order by d.at_time desc limit 8) z), '[]'::jsonb);
end $$;

create or replace function public.ppm_get_item(p_barcode text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
    v_item ppm.production_item;
    v_current integer;
    v_done integer;
    v_total integer;
    v_failed boolean;
    v_started boolean;
    v_last jsonb;
    v_result jsonb;
begin
    select * into v_item from ppm.production_item where barcode = upper(trim(coalesce(p_barcode, '')));
    if not found then
        raise exception 'Item not found'
            using errcode = 'PT404',
                  detail = format('No production item has the ID %s. Nothing was recorded.', coalesce(nullif(trim(p_barcode), ''), '(blank)')),
                  hint = 'Check the number digit by digit, or scan again. Still not found: set the item aside and tell your supervisor.';
    end if;

    select min(st.sequence_no) filter (where st.status <> 'Done'),
           count(*) filter (where st.status = 'Done'), count(*),
           coalesce(bool_or(st.status = 'Failed inspection'), false), coalesce(bool_or(st.status <> 'Not started'), false)
      into v_current, v_done, v_total, v_failed, v_started
    from public._ppm_step_status(v_item.production_item_id) st;

    select jsonb_build_object('sequence_no', ev.sequence_no, 'operation', ev.operation, 'event', ev.event,
                              'at', ev.at_time, 'by', ev.by_name)
      into v_last from (
        select rs.sequence_no, o.operation_name as operation, 'started' as event, a.start_time as at_time, e.employee_name as by_name
        from ppm.operation_activity a
        join ppm.routing_step rs on rs.routing_step_id = a.routing_step_id
        join ppm.operation o on o.operation_id = rs.operation_id
        join ppm.employee e on e.employee_id = a.employee_id
        where a.production_item_id = v_item.production_item_id and a.start_time is not null
        union all
        select rs.sequence_no, o.operation_name, 'finished', a.end_time, e.employee_name
        from ppm.operation_activity a
        join ppm.routing_step rs on rs.routing_step_id = a.routing_step_id
        join ppm.operation o on o.operation_id = rs.operation_id
        join ppm.employee e on e.employee_id = a.employee_id
        where a.production_item_id = v_item.production_item_id and a.end_time is not null
        union all
        select rs.sequence_no, o.operation_name, 'inspection ' || lower(i.result) || 'ed', i.inspection_time, e.employee_name
        from ppm.inspection i
        join ppm.operation_activity a on a.activity_id = i.activity_id
        join ppm.routing_step rs on rs.routing_step_id = a.routing_step_id
        join ppm.operation o on o.operation_id = rs.operation_id
        join ppm.employee e on e.employee_id = i.inspector_id
        where a.production_item_id = v_item.production_item_id
        order by at_time desc limit 1) ev;

    select jsonb_build_object(
        'barcode', v_item.barcode,
        'product_code', it.item_code,
        'product_name', it.item_name,
        'routing_revision', r.revision_no,
        'routing_name', r.routing_id,
        'production_order', po.production_order_id,
        'order_status', po.order_status,
        'order_quantity', po.quantity_planned,
        'steps_done', v_done,
        'steps_total', v_total,
        'item_status', case when v_current is null then 'Completed'
                            when v_failed then 'On hold'
                            when v_started then 'In progress'
                            else 'Not started' end,
        'current_sequence', v_current,
        'last_stage', v_last,
        'operations', (
            select jsonb_agg(jsonb_build_object(
                'sequence_no', st.sequence_no, 'operation_code', st.operation_code, 'operation', st.operation_name,
                'inspection_required', st.inspection_required, 'status', st.status,
                'is_current', st.sequence_no = v_current,
                'attempt_no', st.attempt_no, 'start_time', st.start_time, 'end_time', st.end_time,
                'employee_code', st.employee_id, 'employee', st.employee_name,
                'inspection_result', st.inspection_result, 'inspected_at', st.inspected_at, 'inspector', st.inspector_name
            ) order by st.sequence_no)
            from public._ppm_step_status(v_item.production_item_id) st),
        'history', coalesce((
            select jsonb_agg(jsonb_build_object(
                'sequence_no', rs.sequence_no, 'operation', o.operation_name, 'attempt_no', a.attempt_no,
                'start_time', a.start_time, 'end_time', a.end_time, 'employee', e.employee_name,
                'employee_code', e.employee_id, 'inspection_result', i.result,
                'inspected_at', i.inspection_time, 'inspector', ie.employee_name
            ) order by a.start_time)
            from ppm.operation_activity a
            join ppm.routing_step rs on rs.routing_step_id = a.routing_step_id
            join ppm.operation o on o.operation_id = rs.operation_id
            join ppm.employee e on e.employee_id = a.employee_id
            left join lateral (select y.* from ppm.inspection y where y.activity_id = a.activity_id
                               order by y.inspection_time desc limit 1) i on true
            left join ppm.employee ie on ie.employee_id = i.inspector_id
            where a.production_item_id = v_item.production_item_id), '[]'::jsonb)
    ) into v_result
    from ppm.production_order po
    join ppm.routing r on r.routing_id = po.routing_id
    join ppm.item it on it.item_id = r.item_id
    where po.production_order_id = v_item.production_order_id;

    return v_result;
end $$;

create or replace function public.ppm_start_operation(p_barcode text, p_sequence_no integer, p_employee_code text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
    e ppm.employee;
    it record;
    s record;
    cur record;
    v_between text;
    v_row ppm.operation_activity;
begin
    e := public._ppm_find_employee(p_employee_code);
    if e.role = 'Inspector' then
        raise exception 'Inspectors record inspections, not operations'
            using errcode = 'PT409', detail = 'Nothing was saved.',
                  hint = 'Ask an operator to start this operation.';
    end if;

    select * into it from public._ppm_lock_item(p_barcode);

    if it.o_order_status <> 'Released' then
        raise exception 'Order % is not open for work', it.o_order
            using errcode = 'PT409', detail = format('The order status is %s. Work can''t be recorded on this order right now.', it.o_order_status),
                  hint = 'Set the item aside and ask your supervisor.';
    end if;

    select * into s from public._ppm_step_status(it.o_item_id) st where st.sequence_no = p_sequence_no;
    if not found then
        raise exception 'Op % is not on this item''s routing', p_sequence_no
            using errcode = 'PT404', detail = 'Nothing was saved.', hint = 'Pick an operation from the list.';
    end if;

    if s.status = 'In progress' then
        raise exception 'Op % % is already in progress', s.sequence_no, s.operation_name
            using errcode = 'PT409', detail = format('Started at %s by %s. It can''t be started twice.', public._ppm_fmt_time(s.start_time), s.employee_name),
                  hint = 'Nothing to do. Finish it when the work is done.';
    elsif s.status = 'Awaiting inspection' then
        raise exception 'Op % % is waiting for inspection', s.sequence_no, s.operation_name
            using errcode = 'PT409', detail = format('Finished at %s by %s. It can''t be started again.', public._ppm_fmt_time(s.end_time), s.employee_name),
                  hint = 'Ask an inspector to check the item.';
    elsif s.status = 'Failed inspection' then
        raise exception 'Op % % failed inspection', s.sequence_no, s.operation_name
            using errcode = 'PT409', detail = format('It failed inspection at %s, so this item is on hold. Nothing was saved.', public._ppm_fmt_time(s.inspected_at)),
                  hint = 'Don''t work on the item. Set it aside and tell your supervisor.';
    elsif s.status <> 'Not started' then
        raise exception 'Op % % is already finished', s.sequence_no, s.operation_name
            using errcode = 'PT409', detail = format('Finished at %s by %s. It can''t be started again.', public._ppm_fmt_time(s.end_time), s.employee_name),
                  hint = 'Nothing to do. If the record is wrong, ask a supervisor to correct it.';
    end if;

    select * into cur from public._ppm_step_status(it.o_item_id) st where st.status <> 'Done' order by st.sequence_no limit 1;

    if cur.sequence_no <> p_sequence_no then
        if cur.status = 'Awaiting inspection' then
            raise exception 'Op % % needs inspection first', cur.sequence_no, cur.operation_name
                using errcode = 'PT409',
                      detail = format('Op %s must pass inspection before Op %s can start. Nothing was saved.', cur.sequence_no, p_sequence_no),
                      hint = 'Ask an inspector to check the item. You''ll be able to continue once it passes.';
        elsif cur.status = 'Failed inspection' then
            raise exception 'Op % % failed inspection', cur.sequence_no, cur.operation_name
                using errcode = 'PT409',
                      detail = format('It failed inspection at %s, so this item is on hold. Nothing was saved.', public._ppm_fmt_time(cur.inspected_at)),
                      hint = 'Don''t work on the item. Set it aside and tell your supervisor.';
        end if;

        select case when count(*) = 0 then ''
                    when count(*) = 1 then format(' and Op %s %s hasn''t started', min(st.sequence_no), min(st.operation_name))
                    else format(' and %s later operations haven''t started', count(*)) end
          into v_between
        from public._ppm_step_status(it.o_item_id) st
        where st.sequence_no > cur.sequence_no and st.sequence_no < p_sequence_no;

        raise exception 'Op % % can''t start yet', s.sequence_no, s.operation_name
            using errcode = 'PT409',
                  detail = format('Operations must be done in order. Op %s %s %s%s. Nothing was saved.',
                                  cur.sequence_no, cur.operation_name,
                                  case cur.status when 'In progress' then 'is still in progress' else 'hasn''t started' end,
                                  v_between),
                  hint = format('%s Op %s %s first. If a step was done but not recorded, tell your supervisor.',
                                case cur.status when 'In progress' then 'Finish' else 'Start' end,
                                cur.sequence_no, cur.operation_name);
    end if;

    insert into ppm.operation_activity (activity_id, production_item_id, routing_step_id, employee_id, attempt_no, start_time, activity_status)
    values ('OA-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 12), it.o_item_id, s.routing_step_id, e.employee_id, 1, now(), 'In progress')
    returning * into v_row;

    return jsonb_build_object('event', 'started', 'activity_id', v_row.activity_id, 'barcode', upper(trim(p_barcode)),
                              'sequence_no', p_sequence_no, 'operation', s.operation_name, 'attempt_no', v_row.attempt_no,
                              'employee', e.employee_name, 'employee_code', e.employee_id, 'time', v_row.start_time);
end $$;

create or replace function public.ppm_finish_operation(p_barcode text, p_sequence_no integer, p_employee_code text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
    e ppm.employee;
    it record;
    s record;
    v_row ppm.operation_activity;
begin
    e := public._ppm_find_employee(p_employee_code);
    if e.role = 'Inspector' then
        raise exception 'Inspectors record inspections, not operations'
            using errcode = 'PT409', detail = 'Nothing was saved.',
                  hint = 'Ask an operator to finish this operation.';
    end if;

    select * into it from public._ppm_lock_item(p_barcode);

    if it.o_order_status <> 'Released' then
        raise exception 'Order % is not open for work', it.o_order
            using errcode = 'PT409', detail = format('The order status is %s. Work can''t be recorded on this order right now.', it.o_order_status),
                  hint = 'Set the item aside and ask your supervisor.';
    end if;

    select * into s from public._ppm_step_status(it.o_item_id) st where st.sequence_no = p_sequence_no;
    if not found then
        raise exception 'Op % is not on this item''s routing', p_sequence_no
            using errcode = 'PT404', detail = 'Nothing was saved.', hint = 'Pick an operation from the list.';
    end if;

    if s.status = 'Not started' then
        raise exception 'Op % % hasn''t been started', s.sequence_no, s.operation_name
            using errcode = 'PT409', detail = 'An operation can''t be finished before it is started. Nothing was saved.',
                  hint = 'Start the operation first.';
    elsif s.status <> 'In progress' then
        raise exception 'Op % % is already finished', s.sequence_no, s.operation_name
            using errcode = 'PT409', detail = format('Finished at %s by %s. It can''t be finished twice.', public._ppm_fmt_time(s.end_time), s.employee_name),
                  hint = 'Nothing to do. If the record is wrong, ask a supervisor to correct it.';
    end if;

    update ppm.operation_activity set end_time = now(), activity_status = 'Completed'
     where activity_id = s.activity_id
    returning * into v_row;

    return jsonb_build_object('event', 'finished', 'activity_id', v_row.activity_id, 'barcode', upper(trim(p_barcode)),
                              'sequence_no', p_sequence_no, 'operation', s.operation_name, 'attempt_no', v_row.attempt_no,
                              'employee', e.employee_name, 'employee_code', e.employee_id, 'time', v_row.end_time);
end $$;

create or replace function public.ppm_record_inspection(p_barcode text, p_sequence_no integer, p_employee_code text, p_result text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
    e ppm.employee;
    it record;
    s record;
    v_result text := initcap(trim(coalesce(p_result, '')));
    v_row ppm.inspection;
begin
    if v_result not in ('Pass', 'Fail') then
        raise exception 'Choose Pass or Fail'
            using errcode = 'PT400', detail = 'The inspection result must be Pass or Fail. Nothing was saved.',
                  hint = 'Tap Pass or Fail.';
    end if;

    e := public._ppm_find_employee(p_employee_code);
    if e.role <> 'Inspector' then
        raise exception 'Only inspectors record inspections'
            using errcode = 'PT409', detail = 'Nothing was saved.',
                  hint = 'Ask an inspector to check the item.';
    end if;

    select * into it from public._ppm_lock_item(p_barcode);

    if it.o_order_status <> 'Released' then
        raise exception 'Order % is not open for work', it.o_order
            using errcode = 'PT409', detail = format('The order status is %s. Work can''t be recorded on this order right now.', it.o_order_status),
                  hint = 'Set the item aside and ask your supervisor.';
    end if;

    select * into s from public._ppm_step_status(it.o_item_id) st where st.sequence_no = p_sequence_no;
    if not found then
        raise exception 'Op % is not on this item''s routing', p_sequence_no
            using errcode = 'PT404', detail = 'Nothing was saved.', hint = 'Pick an operation from the list.';
    end if;

    if not s.inspection_required then
        raise exception 'Op % % doesn''t need inspection', s.sequence_no, s.operation_name
            using errcode = 'PT409', detail = 'This step is not marked for inspection on the routing. Nothing was saved.',
                  hint = 'Pick an operation tagged Inspection.';
    elsif s.status in ('Not started', 'In progress') then
        raise exception 'Op % % isn''t finished yet', s.sequence_no, s.operation_name
            using errcode = 'PT409', detail = 'An operation can only be inspected after it is finished. Nothing was saved.',
                  hint = 'Ask an operator to finish the operation first.';
    elsif s.status <> 'Awaiting inspection' then
        raise exception 'Op % % has already been inspected', s.sequence_no, s.operation_name
            using errcode = 'PT409', detail = format('Result: %s at %s by %s. It can''t be inspected twice.', s.inspection_result, public._ppm_fmt_time(s.inspected_at), s.inspector_name),
                  hint = 'Nothing to do. If the record is wrong, ask a supervisor to correct it.';
    end if;

    insert into ppm.inspection (inspection_id, activity_id, inspector_id, result)
    values ('INS-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 12), s.activity_id, e.employee_id, v_result)
    returning * into v_row;

    return jsonb_build_object('event', 'inspection ' || lower(v_result) || 'ed', 'inspection_id', v_row.inspection_id,
                              'barcode', upper(trim(p_barcode)), 'sequence_no', p_sequence_no, 'operation', s.operation_name,
                              'attempt_no', s.attempt_no, 'result', v_result,
                              'employee', e.employee_name, 'employee_code', e.employee_id, 'time', v_row.inspection_time);
end $$;

create or replace function public.ppm_health()
returns jsonb language sql stable security definer set search_path = '' as $$
    select jsonb_build_object(
        'database', current_database(),
        'server_time', now(),
        'items', (select count(*) from ppm.item),
        'production_orders', (select count(*) from ppm.production_order),
        'production_items', (select count(*) from ppm.production_item),
        'employees', (select count(*) from ppm.employee),
        'operation_activities', (select count(*) from ppm.operation_activity),
        'inspections', (select count(*) from ppm.inspection));
$$;

revoke all on function public.ppm_get_employee(text), public.ppm_items_today(text), public.ppm_get_item(text),
                       public.ppm_start_operation(text, integer, text), public.ppm_finish_operation(text, integer, text),
                       public.ppm_record_inspection(text, integer, text, text), public.ppm_health() from public;
grant execute on function public.ppm_get_employee(text), public.ppm_items_today(text), public.ppm_get_item(text),
                          public.ppm_start_operation(text, integer, text), public.ppm_finish_operation(text, integer, text),
                          public.ppm_record_inspection(text, integer, text, text), public.ppm_health() to anon, authenticated;
