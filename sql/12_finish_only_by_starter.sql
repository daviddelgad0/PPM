-- Business rule BR5 (PPM Production Item Tracking, wireframe message 4):
-- only the employee who started an operation can finish it.
-- Applied to the individual Supabase database as migration ppm_finish_only_by_starter.
-- Replaces public.ppm_finish_operation from sql/11; no table or column changes.

create or replace function public.ppm_finish_operation(p_barcode text, p_sequence_no integer, p_employee_code text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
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

    -- Business rule BR5: only the employee who started an operation can finish it.
    if s.employee_id <> e.employee_id then
        raise exception '% started this operation', s.employee_name
            using errcode = 'PT409', detail = format('Only the person who started Op %s can finish it. Nothing was saved.', s.sequence_no),
                  hint = format('Ask %s to finish it, or ask a supervisor.', s.employee_name);
    end if;

    update ppm.operation_activity set end_time = now(), activity_status = 'Completed'
     where activity_id = s.activity_id
    returning * into v_row;

    return jsonb_build_object('event', 'finished', 'activity_id', v_row.activity_id, 'barcode', upper(trim(p_barcode)),
                              'sequence_no', p_sequence_no, 'operation', s.operation_name, 'attempt_no', v_row.attempt_no,
                              'employee', e.employee_name, 'employee_code', e.employee_id, 'time', v_row.end_time);
end $function$;
