-- 09: Trim the MVP to what the consolidated ERD and current data support.
-- Removes the operator work-center rule (no WORK_CENTER in the consolidated ERD),
-- the sales-order link on the item screen (depends on PRODUCTION_ALLOCATION / order fulfillment),
-- the unit number (no ERD attribute), and the rework wording (REWORK_AUTHORIZATION not implemented).
create or replace function public.ppm_get_employee(p_employee_code text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare e ppm.employee;
begin
    e := ppm.find_employee(p_employee_code);
    return jsonb_build_object('code', e.employee_code, 'name', e.employee_name, 'role', e.role);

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
           bool_or(st.status = 'Failed inspection'), bool_or(st.status <> 'Not started')
      into v_current, v_done, v_total, v_failed, v_started
    from ppm.item_step_status(v_item.production_item_id) st;

    select to_jsonb(ev) into v_last from (
        select a.sequence_no, o.description as operation, 'started' as event, a.start_time as at, e.employee_name as by
        from ppm.operation_activity a join ppm.routing_step rs using (routing_id, sequence_no)
        join ppm.operation o on o.operation_id = rs.operation_id join ppm.employee e on e.employee_id = a.employee_id
        where a.production_item_id = v_item.production_item_id
        union all
        select a.sequence_no, o.description, 'finished', a.end_time, e.employee_name
        from ppm.operation_activity a join ppm.routing_step rs using (routing_id, sequence_no)
        join ppm.operation o on o.operation_id = rs.operation_id join ppm.employee e on e.employee_id = a.employee_id
        where a.production_item_id = v_item.production_item_id and a.end_time is not null
        union all
        select a.sequence_no, o.description, 'inspection ' || lower(i.result) || 'ed', i.inspected_at, e.employee_name
        from ppm.inspection i join ppm.operation_activity a on a.activity_id = i.activity_id
        join ppm.routing_step rs using (routing_id, sequence_no)
        join ppm.operation o on o.operation_id = rs.operation_id join ppm.employee e on e.employee_id = i.inspector_id
        where a.production_item_id = v_item.production_item_id
        order by 4 desc limit 1) ev;

    select jsonb_build_object(
        'barcode', v_item.barcode,
        'product_code', p.product_code,
        'product_name', p.product_name,
        'routing_revision', r.revision,
        'routing_name', r.routing_name,
        'production_order', po.production_order_number,
        'order_status', po.status,
        'order_quantity', po.quantity_to_make,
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
                'employee_code', (select employee_code from ppm.employee where employee_id = st.employee_id),
                'employee', st.employee_name,
                'inspection_result', st.inspection_result, 'inspected_at', st.inspected_at, 'inspector', st.inspector_name
            ) order by st.sequence_no)
            from ppm.item_step_status(v_item.production_item_id) st),
        'history', coalesce((
            select jsonb_agg(jsonb_build_object(
                'sequence_no', a.sequence_no, 'operation', o.description, 'attempt_no', a.attempt_no,
                'start_time', a.start_time, 'end_time', a.end_time, 'employee', e.employee_name,
                'employee_code', e.employee_code, 'inspection_result', i.result,
                'inspected_at', i.inspected_at, 'inspector', ie.employee_name
            ) order by a.start_time)
            from ppm.operation_activity a
            join ppm.routing_step rs using (routing_id, sequence_no)
            join ppm.operation o on o.operation_id = rs.operation_id
            join ppm.employee e on e.employee_id = a.employee_id
            left join lateral (select y.* from ppm.inspection y where y.activity_id = a.activity_id
                               order by y.inspected_at desc limit 1) i on true
            left join ppm.employee ie on ie.employee_id = i.inspector_id
            where a.production_item_id = v_item.production_item_id), '[]'::jsonb)
    ) into v_result
    from ppm.production_order po
    join ppm.product p on p.product_id = po.product_id
    join ppm.routing r on r.routing_id = po.routing_id
    where po.order_id = v_item.production_order_id;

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
    e := ppm.find_employee(p_employee_code);
    if e.role = 'Inspector' then
        raise exception 'Inspectors record inspections, not operations'
            using errcode = 'PT409', detail = 'Nothing was saved.',
                  hint = 'Ask an operator to start this operation.';
    end if;

    select * into it from ppm.lock_item(p_barcode);

    if it.o_order_status <> 'Released' then
        raise exception 'Order % is not open for work', it.o_order
            using errcode = 'PT409', detail = format('The order status is %s. Work can''t be recorded on this order right now.', it.o_order_status),
                  hint = 'Set the item aside and ask your supervisor.';
    end if;

    select * into s from ppm.item_step_status(it.o_item_id) st where st.sequence_no = p_sequence_no;
    if not found then
        raise exception 'Op % is not on this item''s routing', p_sequence_no
            using errcode = 'PT404', detail = 'Nothing was saved.', hint = 'Pick an operation from the list.';
    end if;

    if s.status = 'In progress' then
        raise exception 'Op % % is already in progress', s.sequence_no, s.operation_name
            using errcode = 'PT409', detail = format('Started at %s by %s. It can''t be started twice.', ppm.fmt_time(s.start_time), s.employee_name),
                  hint = 'Nothing to do. Finish it when the work is done.';
    elsif s.status <> 'Not started' then
        raise exception 'Op % % is already finished', s.sequence_no, s.operation_name
            using errcode = 'PT409', detail = format('Finished at %s by %s. It can''t be started again.', ppm.fmt_time(s.end_time), s.employee_name),
                  hint = 'Nothing to do. If the record is wrong, ask a supervisor to correct it.';
    end if;

    select * into cur from ppm.item_step_status(it.o_item_id) st where st.status <> 'Done' order by st.sequence_no limit 1;

    if cur.sequence_no <> p_sequence_no then
        if cur.status = 'Awaiting inspection' then
            raise exception 'Op % % needs inspection first', cur.sequence_no, cur.operation_name
                using errcode = 'PT409',
                      detail = format('Op %s must pass inspection before Op %s can start. Nothing was saved.', cur.sequence_no, p_sequence_no),
                      hint = 'Ask an inspector to check the item. You''ll be able to continue once it passes.';
        elsif cur.status = 'Failed inspection' then
            raise exception 'Op % % failed inspection', cur.sequence_no, cur.operation_name
                using errcode = 'PT409',
                      detail = format('It failed inspection at %s, so this item is on hold. Nothing was saved.', ppm.fmt_time(cur.inspected_at)),
                      hint = 'Don''t work on the item. Set it aside and tell your supervisor.';
        end if;

        select case when count(*) = 0 then ''
                    when count(*) = 1 then format(' and Op %s %s hasn''t started', min(st.sequence_no), min(st.operation_name))
                    else format(' and %s later operations haven''t started', count(*)) end
          into v_between
        from ppm.item_step_status(it.o_item_id) st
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

    insert into ppm.operation_activity (production_item_id, routing_id, sequence_no, attempt_no, employee_id)
    values (it.o_item_id, s.routing_id, p_sequence_no,
            coalesce((select max(attempt_no) from ppm.operation_activity
                      where production_item_id = it.o_item_id and routing_id = s.routing_id and sequence_no = p_sequence_no), 0) + 1,
            e.employee_id)
    returning * into v_row;

    return jsonb_build_object('event', 'started', 'activity_id', v_row.activity_id, 'barcode', upper(trim(p_barcode)),
                              'sequence_no', p_sequence_no, 'operation', s.operation_name, 'attempt_no', v_row.attempt_no,
                              'employee', e.employee_name, 'employee_code', e.employee_code, 'time', v_row.start_time);
end $$;

-- Undo the employee work-center assignment added in 08.
alter table ppm.employee drop constraint if exists operator_has_work_center;
drop index if exists ppm.idx_employee_work_center;
alter table ppm.employee drop column if exists work_center_id;
delete from ppm.employee x
 where x.employee_code in ('EMP-0104','EMP-0105','EMP-0106')
   and not exists (select 1 from ppm.operation_activity a where a.employee_id = x.employee_id)
   and not exists (select 1 from ppm.inspection i where i.inspector_id = x.employee_id);
