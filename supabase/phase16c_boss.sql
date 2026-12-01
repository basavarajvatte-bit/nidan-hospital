-- =========================================================
-- VATTE HOSPITAL OS — PHASE 16c: BOSS AI FULL UPGRADE
-- PART 1 (know everything): data.read — ONE safe read tool over a registry of data sources (ai_data_sources).
--   Each source is a fixed SELECT written here (never by the AI). The AI only picks: source, date range, search,
--   exact filters, group-by, sum, limit. Every query is forced to the caller's hospital.
--   New module later? → insert one row in ai_data_sources (+ select public.ai_data_refresh()) — Boss AI knows it at once.
-- PART 2 (do actions): HR actions for Doctor / Admin only, through fixed functions:
--   hr.mark_attendance, hr.salary_adjust (bonus / cut), hr.increment, hr.staff_add, hr.staff_update (pad / department / shift),
--   hr.staff_resign.  Payroll tables: salary_adjustments, salary_changes (salary sheet now uses them).
-- PART 3 (safety): every action first makes a PREVIEW ("Sunita Patil — 01 Dec — ABSENT (pehle: present)") and waits in
--   agent_tasks as waiting_approval → the app shows a card [Haan, karo] [Cancel]. Name matching more than one person →
--   error with the list, the AI must ask. Every done action → audit_logs ('ai:<action>', who, chat text, old, new).
--   Undo for the LAST action (boss_undo). RLS stays on; all writes are security-definer functions with role checks.
-- =========================================================

-- ---------- payroll tables ----------
create table if not exists public.salary_adjustments (
  id uuid primary key default gen_random_uuid(),
  hospital_id uuid not null references public.hospitals(id),
  staff_id uuid not null references public.staff_members(id),
  month date not null,                                   -- first day of month
  kind text not null check (kind in ('bonus','deduction')),
  amount numeric(12,2) not null check (amount > 0 and amount <= 10000000),
  reason text not null,
  task_id uuid references public.agent_tasks(id),
  created_by uuid default auth.uid() references auth.users(id),
  created_at timestamptz not null default now(),
  cancelled_at timestamptz, cancelled_by uuid references auth.users(id)
);
create index if not exists salary_adj_idx on public.salary_adjustments(staff_id, month);

create table if not exists public.salary_changes (
  id uuid primary key default gen_random_uuid(),
  hospital_id uuid not null references public.hospitals(id),
  staff_id uuid not null references public.staff_members(id),
  effective_month date not null,
  old_salary numeric(12,2),
  new_salary numeric(12,2) not null check (new_salary >= 0 and new_salary <= 10000000),
  reason text,
  task_id uuid references public.agent_tasks(id),
  created_by uuid default auth.uid() references auth.users(id),
  created_at timestamptz not null default now(),
  cancelled_at timestamptz, cancelled_by uuid references auth.users(id)
);
create index if not exists salary_chg_idx on public.salary_changes(staff_id, effective_month);

do $$ declare t text; begin
  foreach t in array array['salary_adjustments','salary_changes'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists p_read on public.%I', t);
    execute format('create policy p_read on public.%I for select to authenticated using (hospital_id = public.my_hospital() and public.has_role(''{doctor,admin,hr,accountant}''))', t);
    execute format('revoke all on public.%I from anon', t);
    execute format('revoke insert, update, delete on public.%I from authenticated', t);
    execute format('grant select on public.%I to authenticated', t);
  end loop;
end $$;

-- salary edited on the HR screen → remember it as a change from this month (so increments and the screen agree)
create or replace function public.hr_salary_log() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.monthly_salary is distinct from old.monthly_salary and coalesce(current_setting('vatte.salary_by_ai', true), '') <> '1' and new.monthly_salary is not null then
    insert into public.salary_changes(hospital_id, staff_id, effective_month, old_salary, new_salary, reason, created_by)
    values (new.hospital_id, new.id, date_trunc('month', now() at time zone 'Asia/Kolkata')::date, old.monthly_salary, new.monthly_salary, 'HR screen se badla', auth.uid());
  end if;
  return new;
end $$;
drop trigger if exists salary_log on public.staff_members;
create trigger salary_log after update of monthly_salary on public.staff_members for each row execute function public.hr_salary_log();

-- salary for a month: latest change effective by then → else the old salary of the first later change → else card salary
create or replace function public.hr_salary_for(p_staff uuid, p_month date) returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce(
    (select new_salary from public.salary_changes where staff_id = p_staff and cancelled_at is null and effective_month <= date_trunc('month', p_month)::date
      order by effective_month desc, created_at desc limit 1),
    (select old_salary from public.salary_changes where staff_id = p_staff and cancelled_at is null and effective_month > date_trunc('month', p_month)::date
      order by effective_month, created_at limit 1),
    (select monthly_salary from public.staff_members where id = p_staff), 0)
$$;
revoke all on function public.hr_salary_for(uuid, date) from public, anon, authenticated;

-- salary sheet now = attendance-based pay + bonus − deduction (new columns bonus, deduction at the end)
drop function if exists public.hr_salary_sheet(date);
drop function if exists public.hr_salary_rows(uuid, date);
create function public.hr_salary_rows(h uuid, p_month date)
returns table (staff_id uuid, name text, designation text, monthly numeric, days int, present int, half_day int, leave int, unpaid_leave int, off int,
               absent int, not_marked int, overtime numeric, paid_days numeric, payable numeric, paid numeric, due numeric, bonus numeric, deduction numeric)
language sql stable security definer set search_path = public as $$
  with m as (select date_trunc('month', p_month)::date as m0, (date_trunc('month', p_month) + interval '1 month - 1 day')::date as m1),
  s as (
    select st.id, st.full_name, st.designation, public.hr_salary_for(st.id, m.m0) monthly, st.joined_on, st.left_on,
           extract(day from m.m1)::int days,
           count(*) filter (where a.status = 'present')::int present,
           count(*) filter (where a.status = 'half_day')::int half_day,
           count(*) filter (where a.status = 'leave' and not exists (select 1 from public.leave_requests l where l.staff_id = st.id and l.kind = 'unpaid' and l.status = 'approved' and a.day between l.from_day and l.to_day))::int leave,
           count(*) filter (where a.status = 'leave' and exists (select 1 from public.leave_requests l where l.staff_id = st.id and l.kind = 'unpaid' and l.status = 'approved' and a.day between l.from_day and l.to_day))::int unpaid_leave,
           count(*) filter (where a.status = 'off')::int off,
           count(*) filter (where a.status = 'absent')::int absent,
           count(a.id)::int marked,
           coalesce(sum(a.overtime_hours), 0) overtime,
           coalesce((select sum(x.amount) from public.salary_adjustments x where x.staff_id = st.id and x.month = m.m0 and x.kind = 'bonus' and x.cancelled_at is null), 0) bonus,
           coalesce((select sum(x.amount) from public.salary_adjustments x where x.staff_id = st.id and x.month = m.m0 and x.kind = 'deduction' and x.cancelled_at is null), 0) deduction
      from public.staff_members st cross join m
      left join public.attendance a on a.staff_id = st.id and a.day between m.m0 and m.m1
     where st.hospital_id = h and (st.active or st.left_on >= m.m0) and (st.joined_on is null or st.joined_on <= m.m1)
     group by st.id, m.m0, m.m1),
  c as (
    select s.*, round(s.monthly / s.days * (s.present + s.leave + s.off + 0.5 * s.half_day) + s.overtime * s.monthly / s.days / 8, 0) + s.bonus - s.deduction pay,
           coalesce((select sum(amount) from public.salaries sl where sl.staff_id = s.id and sl.month = (select m0 from m)), 0) paid
      from s)
  select c.id, c.full_name, c.designation, c.monthly, c.days, c.present, c.half_day, c.leave, c.unpaid_leave, c.off, c.absent,
         greatest(least(c.days, least(coalesce(c.left_on, (select m1 from m)), (select m1 from m), (now() at time zone 'Asia/Kolkata')::date)
                                 - greatest(coalesce(c.joined_on, (select m0 from m)), (select m0 from m)) + 1) - c.marked, 0),
         c.overtime, c.present + c.leave + c.off + 0.5 * c.half_day,
         greatest(c.pay, 0), c.paid, greatest(c.pay, 0) - c.paid, c.bonus, c.deduction
    from c order by c.full_name
$$;
revoke all on function public.hr_salary_rows(uuid, date) from public, anon, authenticated;

create function public.hr_salary_sheet(p_month date)
returns table (staff_id uuid, name text, designation text, monthly numeric, days int, present int, half_day int, leave int, unpaid_leave int, off int,
               absent int, not_marked int, overtime numeric, paid_days numeric, payable numeric, paid numeric, due numeric, bonus numeric, deduction numeric)
language sql stable security definer set search_path = public as $$
  select * from public.hr_salary_rows(public.my_hospital(), p_month) where public.has_role('{doctor,admin,hr,accountant}')
$$;
revoke all on function public.hr_salary_sheet(date) from public, anon;
grant execute on function public.hr_salary_sheet(date) to authenticated;

-- increments whose month has come → put on the staff card (nightly + right away when due)
create or replace function public.hr_apply_increments() returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  perform set_config('vatte.salary_by_ai', '1', true);
  update public.staff_members s set monthly_salary = x.new_salary
    from (select distinct on (staff_id) staff_id, new_salary from public.salary_changes
           where cancelled_at is null and effective_month <= date_trunc('month', now() at time zone 'Asia/Kolkata')::date
           order by staff_id, effective_month desc, created_at desc) x
   where s.id = x.staff_id and s.monthly_salary is distinct from x.new_salary;
  get diagnostics n = row_count;
  perform set_config('vatte.salary_by_ai', '', true);
  return n;
end $$;
revoke all on function public.hr_apply_increments() from public, anon, authenticated;
do $$ begin
  perform cron.unschedule('vatte_hr_increments') where exists (select 1 from cron.job where jobname = 'vatte_hr_increments');
  perform cron.schedule('vatte_hr_increments', '5 19 * * *', $c$select public.hr_apply_increments()$c$);   -- 12:35 AM IST
exception when others then null; end $$;

-- ---------- staff name → exactly one person (never a guess) ----------
create or replace function public.hr_pick_staff(h uuid, p_name text, p_id text default null, p_all boolean default false) returns public.staff_members
language plpgsql stable security definer set search_path = public as $$
declare s public.staff_members; n int; q text; lst text; byword boolean := false;
begin
  if coalesce(trim(p_id), '') <> '' then
    select * into s from public.staff_members where hospital_id = h and id::text like lower(trim(p_id)) || '%' and (p_all or active) limit 2;
    get diagnostics n = row_count;
    if n = 1 then return s; end if;
  end if;
  q := lower(regexp_replace(coalesce(p_name, ''), '^\s*(sister|nurse|dr\.?|doctor|mr\.?|mrs\.?|ms\.?|shri|smt\.?|bhai|madam|sir)\s+', '', 'i'));
  q := trim(regexp_replace(q, '\s+(ji|bhai|sir|madam|tai|didi)\s*$', '', 'i'));
  if length(q) < 2 then raise exception 'Staff ka naam batayein'; end if;
  select count(*), string_agg(format('%s) %s — %s%s (ID %s)', rn, full_name, designation, coalesce(', ' || dep, ''), left(id::text, 8)), E'\n')
    into n, lst
    from (select s2.*, d.name dep, row_number() over (order by s2.full_name) rn from public.staff_members s2 left join public.departments d on d.id = s2.department_id
           where s2.hospital_id = h and (p_all or s2.active) and lower(s2.full_name) like '%' || q || '%') z;
  if n = 0 then
    byword := true;
    -- any word of the name (e.g. "Sunita Patil" → "Sunita")
    select count(*), string_agg(format('%s) %s — %s%s (ID %s)', rn, full_name, designation, coalesce(', ' || dep, ''), left(id::text, 8)), E'\n')
      into n, lst
      from (select s2.*, d.name dep, row_number() over (order by s2.full_name) rn from public.staff_members s2 left join public.departments d on d.id = s2.department_id
             where s2.hospital_id = h and (p_all or s2.active)
               and exists (select 1 from unnest(string_to_array(q, ' ')) w where length(w) >= 3 and lower(s2.full_name) ~ ('\m' || regexp_replace(w, '[^a-z0-9]', '', 'g')))) z;
  end if;
  if n = 0 then raise exception 'HR staff list mein "%" naam ka koi nahi mila. (Sirf HR staff card wale logon par hazri / salary lagti hai — HR → Staff mein jodein.)', p_name; end if;
  if n > 1 then raise exception 'EK SE ZYADA MILE — doctor se poochho kaun sa, phir staff_id (ID) ke saath dobara chalao:%', E'\n' || lst; end if;
  select s2.* into s from public.staff_members s2 where s2.hospital_id = h and (p_all or s2.active)
     and ((not byword and lower(s2.full_name) like '%' || q || '%') or (byword and exists (select 1 from unnest(string_to_array(q, ' ')) w where length(w) >= 3 and lower(s2.full_name) ~ ('\m' || regexp_replace(w, '[^a-z0-9]', '', 'g')))))
   limit 1;
  return s;
end $$;
revoke all on function public.hr_pick_staff(uuid, text, text, boolean) from public, anon, authenticated;

create or replace function public.vatte_month(v text) returns date
language plpgsql stable as $$
begin
  if coalesce(trim(v), '') = '' then return date_trunc('month', now() at time zone 'Asia/Kolkata')::date; end if;
  if v ~ '^\d{4}-\d{2}$' then return (v || '-01')::date; end if;
  return date_trunc('month', v::date)::date;
exception when others then raise exception 'Mahina samajh nahi aaya: % (YYYY-MM likhein)', v;
end $$;
create or replace function public.vatte_rs(n numeric) returns text language sql immutable as $$ select '₹' || to_char(coalesce(n, 0), 'FM99,99,99,990') $$;
create or replace function public.vatte_staff_label(s public.staff_members) returns text language sql stable security definer set search_path = public as $$
  select s.full_name || ' (' || s.designation || coalesce(', ' || (select name from public.departments where id = s.department_id), '') || ', ID ' || left(s.id::text, 8) || ')'
$$;

-- ---------- engine: preview before approval, chat text, audit, undo ----------
alter table public.agent_actions add column if not exists preview text;     -- agent_p_* (h, input) → {text, input}
alter table public.agent_actions add column if not exists undo text;        -- agent_u_* (h, task) → summary
alter table public.agent_tasks add column if not exists preview text;
alter table public.agent_tasks add column if not exists undone_at timestamptz;
alter table public.agent_tasks add column if not exists undone_by uuid references auth.users(id);

create or replace function public.agent_submit(p_action text, p_input jsonb default '{}') returns public.agent_tasks
language plpgsql security definer set search_path = public as $$
declare act public.agent_actions; t public.agent_tasks; h uuid := public.my_hospital(); r text; pv jsonb; inp jsonb := coalesce(p_input, '{}');
begin
  select * into act from public.agent_actions where id = p_action;
  if act.id is null then raise exception 'Ye kaam kisi agent ke paas nahi hai: %', p_action; end if;
  if h is null or not public.has_role(act.requester_roles) then
    raise exception 'Aapka role is kaam ko chalane ki permission nahi rakhta'; end if;
  if (select status from public.agents where id = act.agent_id) = 'paused' then raise exception 'Ye agent abhi band (paused) hai'; end if;
  if act.preview is not null then
    if act.preview !~ '^agent_p_[a-z_]+$' then raise exception 'Preview galat'; end if;
    execute format('select public.%I($1, $2)', act.preview) into pv using h, inp;   -- raises on bad / ambiguous input
    inp := coalesce(pv->'input', inp) || jsonb_build_object('_chat', inp->'_chat');
  end if;
  insert into public.agent_tasks(hospital_id, agent_id, action, requested_by, input, risk, status, preview, summary)
  values (h, act.agent_id, act.id, auth.uid(), inp, act.risk,
          case when act.risk = 'low' then 'queued' else 'waiting_approval' end, pv->>'text', pv->>'text') returning * into t;
  if act.kind = 'act' then
    update public.agent_tasks set input = input || jsonb_build_object('_task', t.id::text) where id = t.id returning * into t;
  end if;
  perform public.agent_log(h, t.id, t.agent_id, 'info', 'Kaam mila: ' || act.title || coalesce(' — ' || (pv->>'text'), '') ||
    case when act.risk <> 'low' then ' (approval ka intezaar — ' || act.risk || ')' else '' end);
  if act.risk = 'low' then
    return public.agent_exec(t.id);
  end if;
  -- the doctor / admin asking will confirm on the card; tell approvers only if someone else asked
  if not public.has_role(act.approver_roles) then
    for r in select unnest(act.approver_roles) loop
      perform public.agent_notify(h, r, 'warning', '✋ Approval chahiye: ' || act.title,
        coalesce(pv->>'text' || E'\n', '') || 'AI Agents → Approval mein dekhein. Maanga: ' || coalesce((select full_name from public.profiles where id = auth.uid()), 'staff'),
        'agent:approval:' || t.id);
    end loop;
  end if;
  return t;
end $$;
revoke all on function public.agent_submit(text, jsonb) from public, anon;
grant execute on function public.agent_submit(text, jsonb) to authenticated;

create or replace function public.ai_audit(h uuid, p_action text, t_input jsonb, d jsonb) returns void
language sql security definer set search_path = public as $$
  insert into public.audit_logs(hospital_id, actor_id, action, details)
  values (h, auth.uid(), 'ai:' || p_action, d || jsonb_build_object('chat', t_input->>'_chat', 'task_id', t_input->>'_task',
          'by', (select full_name from public.profiles where id = auth.uid())))
$$;
revoke all on function public.ai_audit(uuid, text, jsonb, jsonb) from public, anon, authenticated;

drop trigger if exists exec_tag on public.agent_tasks;

-- ===== hr.mark_attendance =====
create or replace function public.agent_p_hr_attendance(h uuid, inp jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.staff_members; d date := coalesce(nullif(inp->>'day','')::date, (now() at time zone 'Asia/Kolkata')::date);
        st text := lower(coalesce(inp->>'status','')); old text; lbl jsonb := '{"present":"PRESENT (haazir)","absent":"ABSENT (gair-haazir)","half_day":"HALF DAY","leave":"LEAVE (chhutti)","off":"WEEKLY OFF"}';
begin
  st := case when st in ('absent','absenty','gair-haazir','gairhazir','a') then 'absent' when st in ('present','haazir','hazir','p') then 'present'
             when st in ('half','half_day','half-day','aadha') then 'half_day' when st in ('leave','chhutti','cl','sl') then 'leave' when st in ('off','weekly_off') then 'off' else st end;
  if not (lbl ? st) then raise exception 'Status batayein: present / absent / half_day / leave / off'; end if;
  if d > (now() at time zone 'Asia/Kolkata')::date then raise exception 'Aage ki date ki hazri nahi lagti'; end if;
  if d < (now() at time zone 'Asia/Kolkata')::date - 31 then raise exception '31 din se purani hazri nahi badal sakte'; end if;
  s := public.hr_pick_staff(h, inp->>'staff', inp->>'staff_id');
  select status into old from public.attendance where staff_id = s.id and day = d;
  if old = st then raise exception '% ki % ko pehle se % lagi hai', s.full_name, to_char(d, 'DD Mon'), st; end if;
  return jsonb_build_object('text', public.vatte_staff_label(s) || ' — ' || to_char(d, 'DD Mon YYYY') || ' — ' || (lbl->>st) || ' (pehle: ' || coalesce(old, 'hazri nahi lagi') || ')',
    'input', jsonb_build_object('staff_id', s.id, 'day', d, 'status', st));
end $$;
create or replace function public.agent_h_hr_attendance(h uuid, inp jsonb, req uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.staff_members; old public.attendance; d date := (inp->>'day')::date;
begin
  select * into s from public.staff_members where id = (inp->>'staff_id')::uuid and hospital_id = h;
  select * into old from public.attendance where staff_id = s.id and day = d;
  perform public.hr_mark_attendance(d, jsonb_build_array(jsonb_build_object('staff_id', s.id, 'status', inp->>'status', 'shift', coalesce(old.shift, s.shift),
                                                                             'overtime_hours', coalesce(old.overtime_hours, 0))));
  perform public.ai_audit(h, 'hr.mark_attendance', inp, jsonb_build_object('staff', s.full_name, 'day', d, 'old', old.status, 'new', inp->>'status'));
  return jsonb_build_object('summary', s.full_name || ' — ' || to_char(d, 'DD Mon') || ': ' || (inp->>'status') || ' laga diya ✓',
    'undo', jsonb_build_object('staff_id', s.id, 'day', d, 'old', to_jsonb(old)), 'alert', false);
end $$;
create or replace function public.agent_u_hr_attendance(h uuid, t public.agent_tasks) returns text
language plpgsql security definer set search_path = public as $$
declare u jsonb := t.result->'undo'; o jsonb := u->'old';
begin
  if o is null or o = 'null'::jsonb or o->>'id' is null then
    delete from public.attendance where staff_id = (u->>'staff_id')::uuid and day = (u->>'day')::date;
  else
    update public.attendance set status = o->>'status', shift = o->>'shift', overtime_hours = coalesce((o->>'overtime_hours')::numeric, 0), marked_by = auth.uid()
     where staff_id = (u->>'staff_id')::uuid and day = (u->>'day')::date;
  end if;
  return 'Hazri pehle jaisi kar di (' || coalesce(o->>'status', 'nahi lagi') || ')';
end $$;

-- ===== hr.salary_adjust (bonus / deduction) =====
create or replace function public.agent_p_hr_salary_adjust(h uuid, inp jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.staff_members; k text := lower(coalesce(inp->>'kind','')); amt numeric := round(nullif(inp->>'amount','')::numeric, 2);
        m date := public.vatte_month(inp->>'month'); r record; why text := nullif(trim(inp->>'reason'), '');
begin
  k := case when k in ('bonus','inaam','extra','add') then 'bonus' when k in ('deduction','cut','katauti','kaato','fine','penalty') then 'deduction' else k end;
  if k not in ('bonus','deduction') then raise exception 'kind batayein: bonus ya deduction (cut)'; end if;
  if amt is null or amt <= 0 or amt > 1000000 then raise exception 'Rakam sahi batayein (1 se 10,00,000)'; end if;
  if k = 'deduction' and why is null then raise exception 'Payment cut ka kaaran batayein (jaise: late aana)'; end if;
  if m < date_trunc('month', now() at time zone 'Asia/Kolkata')::date - interval '2 month' then raise exception '2 mahine se purani salary nahi badal sakte'; end if;
  s := public.hr_pick_staff(h, inp->>'staff', inp->>'staff_id');
  select * into r from public.hr_salary_rows(h, m) x where x.staff_id = s.id;
  return jsonb_build_object('text', public.vatte_staff_label(s) || ' — ' || to_char(m, 'Mon YYYY') || ' — ' ||
      case k when 'bonus' then 'BONUS +' else 'PAYMENT CUT −' end || public.vatte_rs(amt) || coalesce(' · kaaran: ' || why, '') ||
      ' · is mahine ki salary: ' || public.vatte_rs(r.payable) || ' → ' || public.vatte_rs(greatest(coalesce(r.payable, 0) + case k when 'bonus' then amt else -amt end, 0)) ||
      ' (abhi tak ki hazri ke hisaab se)',
    'input', jsonb_build_object('staff_id', s.id, 'kind', k, 'amount', amt, 'month', m, 'reason', coalesce(why, case k when 'bonus' then 'Bonus' end)));
end $$;
create or replace function public.agent_h_hr_salary_adjust(h uuid, inp jsonb, req uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.staff_members; a public.salary_adjustments; m date := (inp->>'month')::date; b numeric; af numeric;
begin
  if not public.has_role('{doctor,admin}') then raise exception 'Sirf Doctor / Admin'; end if;
  select * into s from public.staff_members where id = (inp->>'staff_id')::uuid and hospital_id = h;
  select payable into b from public.hr_salary_rows(h, m) x where x.staff_id = s.id;
  insert into public.salary_adjustments(hospital_id, staff_id, month, kind, amount, reason, task_id, created_by)
  values (h, s.id, m, inp->>'kind', (inp->>'amount')::numeric, inp->>'reason', nullif(inp->>'_task','')::uuid, auth.uid()) returning * into a;
  select payable into af from public.hr_salary_rows(h, m) x where x.staff_id = s.id;
  perform public.ai_audit(h, 'hr.salary_adjust', inp, jsonb_build_object('staff', s.full_name, 'month', to_char(m, 'Mon YYYY'), 'kind', a.kind,
          'amount', a.amount, 'reason', a.reason, 'old', b, 'new', af));
  return jsonb_build_object('summary', s.full_name || ' — ' || to_char(m, 'Mon YYYY') || ' — ' || case a.kind when 'bonus' then 'bonus ' else 'cut ' end
          || public.vatte_rs(a.amount) || ' ✓ · salary ' || public.vatte_rs(b) || ' → ' || public.vatte_rs(af),
    'undo', jsonb_build_object('adj_id', a.id), 'alert', false);
end $$;
create or replace function public.agent_u_hr_salary_adjust(h uuid, t public.agent_tasks) returns text
language plpgsql security definer set search_path = public as $$
begin
  update public.salary_adjustments set cancelled_at = now(), cancelled_by = auth.uid() where id = (t.result->'undo'->>'adj_id')::uuid and hospital_id = h and cancelled_at is null;
  return 'Bonus / cut hata diya';
end $$;

-- ===== hr.increment =====
create or replace function public.agent_p_hr_increment(h uuid, inp jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.staff_members; m date; old numeric; pct numeric := nullif(inp->>'percent','')::numeric; amt numeric := nullif(inp->>'amount','')::numeric;
        neu numeric := nullif(inp->>'new_salary','')::numeric;
begin
  m := case when coalesce(inp->>'from_month','') = '' then (date_trunc('month', now() at time zone 'Asia/Kolkata') + interval '1 month')::date else public.vatte_month(inp->>'from_month') end;
  if m < date_trunc('month', now() at time zone 'Asia/Kolkata')::date - interval '2 month' then raise exception '2 mahine se purana increment nahi'; end if;
  s := public.hr_pick_staff(h, inp->>'staff', inp->>'staff_id');
  old := public.hr_salary_for(s.id, m);
  if coalesce(old, 0) = 0 and neu is null then raise exception '% ki salary card par likhi nahi hai — nayi salary (new_salary) batayein', s.full_name; end if;
  neu := round(coalesce(neu, case when pct is not null then old * (1 + pct / 100) when amt is not null then old + amt end), 0);
  if neu is null then raise exception 'Increment kitna? percent ya amount ya new_salary batayein'; end if;
  if neu < 0 or neu > 10000000 then raise exception 'Nayi salary galat hai'; end if;
  if pct is not null and (pct < -50 or pct > 200) then raise exception 'Percent -50 se 200 tak'; end if;
  return jsonb_build_object('text', public.vatte_staff_label(s) || ' — ' || to_char(m, 'Mon YYYY') || ' se — mahine ki salary ' || public.vatte_rs(old) || ' → ' || public.vatte_rs(neu)
      || ' (' || case when neu >= old then '+' else '' end || public.vatte_rs(neu - old) || case when old > 0 then ', ' || round((neu - old) * 100 / old, 1) || '%' else '' end || ')'
      || coalesce(' · kaaran: ' || nullif(trim(inp->>'reason'), ''), ''),
    'input', jsonb_build_object('staff_id', s.id, 'from_month', m, 'old_salary', old, 'new_salary', neu, 'reason', coalesce(nullif(trim(inp->>'reason'), ''), 'Increment')));
end $$;
create or replace function public.agent_h_hr_increment(h uuid, inp jsonb, req uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.staff_members; c public.salary_changes;
begin
  if not public.has_role('{doctor,admin}') then raise exception 'Sirf Doctor / Admin'; end if;
  select * into s from public.staff_members where id = (inp->>'staff_id')::uuid and hospital_id = h;
  insert into public.salary_changes(hospital_id, staff_id, effective_month, old_salary, new_salary, reason, task_id, created_by)
  values (h, s.id, (inp->>'from_month')::date, (inp->>'old_salary')::numeric, (inp->>'new_salary')::numeric, inp->>'reason', nullif(inp->>'_task','')::uuid, auth.uid())
  returning * into c;
  perform public.hr_apply_increments();
  perform public.ai_audit(h, 'hr.increment', inp, jsonb_build_object('staff', s.full_name, 'from', to_char(c.effective_month, 'Mon YYYY'), 'old', c.old_salary, 'new', c.new_salary, 'reason', c.reason));
  return jsonb_build_object('summary', s.full_name || ' — ' || to_char(c.effective_month, 'Mon YYYY') || ' se salary ' || public.vatte_rs(c.old_salary) || ' → ' || public.vatte_rs(c.new_salary) || ' ✓',
    'undo', jsonb_build_object('change_id', c.id, 'staff_id', s.id, 'card_salary', s.monthly_salary), 'alert', false);
end $$;
create or replace function public.agent_u_hr_increment(h uuid, t public.agent_tasks) returns text
language plpgsql security definer set search_path = public as $$
declare u jsonb := t.result->'undo';
begin
  update public.salary_changes set cancelled_at = now(), cancelled_by = auth.uid() where id = (u->>'change_id')::uuid and hospital_id = h;
  perform set_config('vatte.salary_by_ai', '1', true);
  update public.staff_members set monthly_salary = nullif(u->>'card_salary','')::numeric where id = (u->>'staff_id')::uuid and hospital_id = h;
  perform set_config('vatte.salary_by_ai', '', true);
  perform public.hr_apply_increments();
  return 'Increment wapas le liya';
end $$;

-- ===== hr.staff_add =====
create or replace function public.agent_p_hr_staff_add(h uuid, inp jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare nm text := initcap(trim(coalesce(inp->>'name',''))); pad text := trim(coalesce(inp->>'designation','')); sal numeric := nullif(inp->>'monthly_salary','')::numeric;
        sh text := nullif(lower(inp->>'shift'), ''); same text;
begin
  if length(nm) < 2 or pad = '' then raise exception 'Naya staff: naam aur pad (jaise Staff nurse, Ward boy) batayein'; end if;
  if sh is not null and sh not in ('morning','evening','night','general') then raise exception 'Shift: morning / evening / night / general'; end if;
  if sal is not null and (sal < 0 or sal > 10000000) then raise exception 'Salary galat'; end if;
  select string_agg(full_name || ' (' || designation || ')', ', ') into same from public.staff_members where hospital_id = h and active and lower(full_name) = lower(nm);
  return jsonb_build_object('text', 'NAYA STAFF: ' || nm || ' — ' || pad || coalesce(', ' || nullif(trim(inp->>'department'), ''), '') || coalesce(' · shift ' || sh, '')
      || coalesce(' · salary ' || public.vatte_rs(sal), ' · salary likhi nahi') || coalesce(' · phone ' || nullif(trim(inp->>'phone'), ''), '')
      || ' · joining ' || to_char(coalesce(nullif(inp->>'joined_on','')::date, (now() at time zone 'Asia/Kolkata')::date), 'DD Mon YYYY')
      || coalesce(' ⚠️ Is naam se pehle se hai: ' || same, ''),
    'input', jsonb_build_object('name', nm, 'designation', pad, 'department', nullif(trim(inp->>'department'), ''), 'shift', sh, 'monthly_salary', sal,
      'phone', nullif(trim(inp->>'phone'), ''), 'joined_on', coalesce(nullif(inp->>'joined_on','')::date, (now() at time zone 'Asia/Kolkata')::date)));
end $$;
create or replace function public.agent_h_hr_staff_add(h uuid, inp jsonb, req uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.staff_members;
begin
  s := public.hr_save_staff(null, inp->>'name', inp->>'designation', inp->>'department', inp->>'phone', (inp->>'joined_on')::date,
                            nullif(inp->>'monthly_salary','')::numeric, inp->>'shift', null, true, null);
  perform public.ai_audit(h, 'hr.staff_add', inp, jsonb_build_object('staff', s.full_name, 'new', inp - '_chat' - '_task'));
  return jsonb_build_object('summary', 'Naya staff joda ✓ ' || public.vatte_staff_label(s), 'undo', jsonb_build_object('staff_id', s.id), 'alert', false);
end $$;
create or replace function public.agent_u_hr_staff_add(h uuid, t public.agent_tasks) returns text
language plpgsql security definer set search_path = public as $$
declare sid uuid := (t.result->'undo'->>'staff_id')::uuid;
begin
  if exists (select 1 from public.attendance where staff_id = sid) or exists (select 1 from public.salaries where staff_id = sid)
     or exists (select 1 from public.salary_adjustments where staff_id = sid) or exists (select 1 from public.salary_changes where staff_id = sid) then
    update public.staff_members set active = false, left_on = (now() at time zone 'Asia/Kolkata')::date where id = sid and hospital_id = h;
    return 'Staff card band (inactive) kar diya — hazri / salary record the isliye mitaya nahi';
  end if;
  delete from public.staff_members where id = sid and hospital_id = h;
  return 'Naya staff card hata diya';
end $$;

-- ===== hr.staff_update (pad / department / shift / phone = roster change) =====
create or replace function public.agent_p_hr_staff_update(h uuid, inp jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.staff_members; dep text; ch text := ''; sh text := nullif(lower(inp->>'shift'), '');
begin
  s := public.hr_pick_staff(h, inp->>'staff', inp->>'staff_id');
  select name into dep from public.departments where id = s.department_id;
  if sh is not null and sh not in ('morning','evening','night','general') then raise exception 'Shift: morning / evening / night / general'; end if;
  if nullif(trim(inp->>'designation'), '') is not null then ch := ch || ' · pad: ' || s.designation || ' → ' || trim(inp->>'designation'); end if;
  if nullif(trim(inp->>'department'), '') is not null then ch := ch || ' · department: ' || coalesce(dep, '—') || ' → ' || trim(inp->>'department'); end if;
  if sh is not null then ch := ch || ' · shift: ' || coalesce(s.shift, '—') || ' → ' || sh; end if;
  if nullif(trim(inp->>'phone'), '') is not null then ch := ch || ' · phone badla'; end if;
  if ch = '' then raise exception 'Kya badalna hai? designation / department / shift / phone batayein (salary ke liye increment)'; end if;
  return jsonb_build_object('text', public.vatte_staff_label(s) || ch,
    'input', jsonb_build_object('staff_id', s.id, 'designation', nullif(trim(inp->>'designation'), ''), 'department', nullif(trim(inp->>'department'), ''),
                                'shift', sh, 'phone', nullif(trim(inp->>'phone'), '')));
end $$;
create or replace function public.agent_h_hr_staff_update(h uuid, inp jsonb, req uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.staff_members; n public.staff_members; dep text;
begin
  select * into s from public.staff_members where id = (inp->>'staff_id')::uuid and hospital_id = h;
  select name into dep from public.departments where id = s.department_id;
  n := public.hr_save_staff(s.id, s.full_name, coalesce(inp->>'designation', s.designation), coalesce(inp->>'department', dep), coalesce(inp->>'phone', s.phone),
                            s.joined_on, s.monthly_salary, coalesce(inp->>'shift', s.shift), s.profile_id, s.active, s.emergency_phone);
  perform public.ai_audit(h, 'hr.staff_update', inp, jsonb_build_object('staff', s.full_name,
          'old', jsonb_build_object('designation', s.designation, 'department', dep, 'shift', s.shift),
          'new', jsonb_build_object('designation', n.designation, 'department', coalesce(inp->>'department', dep), 'shift', n.shift)));
  return jsonb_build_object('summary', 'Badal diya ✓ ' || public.vatte_staff_label(n) || coalesce(' · shift ' || n.shift, ''),
    'undo', jsonb_build_object('staff_id', s.id, 'designation', s.designation, 'department', dep, 'shift', s.shift, 'phone', s.phone), 'alert', false);
end $$;
create or replace function public.agent_u_hr_staff_update(h uuid, t public.agent_tasks) returns text
language plpgsql security definer set search_path = public as $$
declare u jsonb := t.result->'undo'; s public.staff_members;
begin
  select * into s from public.staff_members where id = (u->>'staff_id')::uuid and hospital_id = h;
  perform public.hr_save_staff(s.id, s.full_name, u->>'designation', u->>'department', u->>'phone', s.joined_on, s.monthly_salary, u->>'shift', s.profile_id, s.active, s.emergency_phone);
  return 'Pad / department / shift pehle jaisa kar diya';
end $$;

-- ===== hr.staff_resign =====
create or replace function public.agent_p_hr_staff_resign(h uuid, inp jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.staff_members; d date := coalesce(nullif(inp->>'last_day','')::date, (now() at time zone 'Asia/Kolkata')::date);
begin
  s := public.hr_pick_staff(h, inp->>'staff', inp->>'staff_id');
  return jsonb_build_object('text', public.vatte_staff_label(s) || ' — RESIGNED / naukri chhodi · aakhri din ' || to_char(d, 'DD Mon YYYY')
      || coalesce(' · kaaran: ' || nullif(trim(inp->>'reason'), ''), '') || ' · (staff card band hoga, purana record rahega)',
    'input', jsonb_build_object('staff_id', s.id, 'last_day', d, 'reason', nullif(trim(inp->>'reason'), '')));
end $$;
create or replace function public.agent_h_hr_staff_resign(h uuid, inp jsonb, req uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.staff_members;
begin
  if not public.has_role('{doctor,admin}') then raise exception 'Sirf Doctor / Admin'; end if;
  select * into s from public.staff_members where id = (inp->>'staff_id')::uuid and hospital_id = h and active;
  if s.id is null then raise exception 'Staff nahi mila ya pehle se band hai'; end if;
  update public.staff_members set active = false, left_on = (inp->>'last_day')::date where id = s.id;
  perform public.ai_audit(h, 'hr.staff_resign', inp, jsonb_build_object('staff', s.full_name, 'old', 'active', 'new', 'resigned ' || (inp->>'last_day'), 'reason', inp->>'reason'));
  return jsonb_build_object('summary', s.full_name || ' — resigned ✓ (aakhri din ' || to_char((inp->>'last_day')::date, 'DD Mon') || ')', 'undo', jsonb_build_object('staff_id', s.id), 'alert', false);
end $$;
create or replace function public.agent_u_hr_staff_resign(h uuid, t public.agent_tasks) returns text
language plpgsql security definer set search_path = public as $$
begin
  update public.staff_members set active = true, left_on = null where id = (t.result->'undo'->>'staff_id')::uuid and hospital_id = h;
  return 'Staff wapas chalu (active) kar diya';
end $$;

-- ---------- Undo: only the LAST done AI action, Doctor / Admin ----------
create or replace function public.boss_last_action() returns public.agent_tasks
language sql stable security definer set search_path = public as $$
  select t.* from public.agent_tasks t join public.agent_actions a on a.id = t.action
   where t.hospital_id = public.my_hospital() and a.undo is not null and t.status = 'done' and t.undone_at is null
     and public.has_role('{doctor,admin}')
   order by t.updated_at desc, (select max(l.id) from public.agent_logs l where l.task_id = t.id) desc nulls last limit 1
$$;
revoke all on function public.boss_last_action() from public, anon;
grant execute on function public.boss_last_action() to authenticated;

create or replace function public.boss_undo(p_task uuid) returns text
language plpgsql security definer set search_path = public as $$
declare t public.agent_tasks; a public.agent_actions; msg text; h uuid := public.my_hospital();
begin
  if not public.has_role('{doctor,admin}') then raise exception 'Undo sirf Doctor / Admin'; end if;
  if (public.boss_last_action()).id is distinct from p_task then raise exception 'Sirf sabse aakhri AI kaam ka Undo ho sakta hai'; end if;
  select * into t from public.agent_tasks where id = p_task and hospital_id = h for update;
  select * into a from public.agent_actions where id = t.action;
  if a.undo !~ '^agent_u_[a-z_]+$' then raise exception 'Is kaam ka undo nahi'; end if;
  execute format('select public.%I($1, $2)', a.undo) into msg using h, t;
  update public.agent_tasks set undone_at = now(), undone_by = auth.uid(), updated_at = now() where id = t.id;
  perform public.agent_log(h, t.id, t.agent_id, 'warning', 'UNDO: ' || msg);
  insert into public.audit_logs(hospital_id, actor_id, action, details)
  values (h, auth.uid(), 'ai:undo', jsonb_build_object('task_id', t.id, 'undid', t.action, 'what', t.summary, 'result', msg,
          'by', (select full_name from public.profiles where id = auth.uid())));
  return msg;
end $$;
revoke all on function public.boss_undo(uuid) from public, anon;
grant execute on function public.boss_undo(uuid) to authenticated;

-- ---------- register the actions ----------
insert into public.agent_actions(id, agent_id, title, description, kind, risk, requester_roles, approver_roles, tables, ord, handler, params, preview, undo) values
 ('hr.mark_attendance','hr','Hazri lagao','Kisi staff ki kisi din ki hazri lagao / badlo: present, absent, half_day, leave, off. Pehle confirm card banta hai.','act','controlled',
  '{doctor,admin}','{doctor,admin}','{attendance,staff_members}',20,'agent_h_hr_attendance',
  '{"type":"object","properties":{"staff":{"type":"string","description":"staff ka naam (jaise Sunita)"},"staff_id":{"type":"string","description":"agar ek se zyada mile to list ka ID"},"day":{"type":"string","description":"YYYY-MM-DD (khaali = aaj)"},"status":{"type":"string","enum":["present","absent","half_day","leave","off"]}},"required":["staff","status"]}',
  'agent_p_hr_attendance','agent_u_hr_attendance'),
 ('hr.salary_adjust','hr','Bonus / payment cut','Kisi staff ki kisi mahine ki salary mein bonus jodo ya payment cut (deduction) karo, kaaran ke saath.','act','controlled',
  '{doctor,admin}','{doctor,admin}','{salary_adjustments,staff_members}',21,'agent_h_hr_salary_adjust',
  '{"type":"object","properties":{"staff":{"type":"string"},"staff_id":{"type":"string"},"kind":{"type":"string","enum":["bonus","deduction"]},"amount":{"type":"number","description":"rupaye"},"month":{"type":"string","description":"YYYY-MM (khaali = is mahine)"},"reason":{"type":"string"}},"required":["staff","kind","amount"]}',
  'agent_p_hr_salary_adjust','agent_u_hr_salary_adjust'),
 ('hr.increment','hr','Salary increment','Kisi staff ki mahine ki salary badhao: percent YA amount YA new_salary, kis mahine se (khaali = agle mahine se).','act','controlled',
  '{doctor,admin}','{doctor,admin}','{salary_changes,staff_members}',22,'agent_h_hr_increment',
  '{"type":"object","properties":{"staff":{"type":"string"},"staff_id":{"type":"string"},"percent":{"type":"number"},"amount":{"type":"number","description":"rupaye badhane hain"},"new_salary":{"type":"number"},"from_month":{"type":"string","description":"YYYY-MM (khaali = agla mahina)"},"reason":{"type":"string"}},"required":["staff"]}',
  'agent_p_hr_increment','agent_u_hr_increment'),
 ('hr.staff_add','hr','Naya staff jodo','Naya employee HR staff list mein jodo: naam, pad, department, shift, salary, phone, joining date.','act','controlled',
  '{doctor,admin}','{doctor,admin}','{staff_members,departments}',23,'agent_h_hr_staff_add',
  '{"type":"object","properties":{"name":{"type":"string"},"designation":{"type":"string","description":"pad: Doctor / Staff nurse / Ward boy / Receptionist…"},"department":{"type":"string"},"shift":{"type":"string","enum":["morning","evening","night","general"]},"monthly_salary":{"type":"number"},"phone":{"type":"string"},"joined_on":{"type":"string","description":"YYYY-MM-DD"}},"required":["name","designation"]}',
  'agent_p_hr_staff_add','agent_u_hr_staff_add'),
 ('hr.staff_update','hr','Staff badlo (pad / department / shift / duty)','Kisi staff ka pad, department, shift (duty roster) ya phone badlo.','act','controlled',
  '{doctor,admin}','{doctor,admin}','{staff_members,departments}',24,'agent_h_hr_staff_update',
  '{"type":"object","properties":{"staff":{"type":"string"},"staff_id":{"type":"string"},"designation":{"type":"string"},"department":{"type":"string"},"shift":{"type":"string","enum":["morning","evening","night","general"]},"phone":{"type":"string"}},"required":["staff"]}',
  'agent_p_hr_staff_update','agent_u_hr_staff_update'),
 ('hr.staff_resign','hr','Staff resigned','Staff ne naukri chhodi: staff card band karo (purana record rehta hai).','act','controlled',
  '{doctor,admin}','{doctor,admin}','{staff_members}',25,'agent_h_hr_staff_resign',
  '{"type":"object","properties":{"staff":{"type":"string"},"staff_id":{"type":"string"},"last_day":{"type":"string","description":"YYYY-MM-DD (khaali = aaj)"},"reason":{"type":"string"}},"required":["staff"]}',
  'agent_p_hr_staff_resign','agent_u_hr_staff_resign')
on conflict (id) do update set title=excluded.title, description=excluded.description, kind=excluded.kind, risk=excluded.risk, requester_roles=excluded.requester_roles,
  approver_roles=excluded.approver_roles, tables=excluded.tables, ord=excluded.ord, handler=excluded.handler, params=excluded.params, preview=excluded.preview, undo=excluded.undo;

-- =========================================================
-- PART 1: data.read over a registry of data sources
-- =========================================================
create table if not exists public.ai_data_sources (
  id text primary key,
  title text not null,
  about text not null,
  source text not null,            -- fixed SELECT; must output hospital_id and (if dated) a date column "din"
  columns text[] not null,         -- columns the AI may filter / group / sum / see
  dated boolean not null default true,
  search_cols text[] not null default '{}',
  ord int not null default 100
);
alter table public.ai_data_sources enable row level security;
drop policy if exists p_read on public.ai_data_sources;
create policy p_read on public.ai_data_sources for select to authenticated using (true);
revoke all on public.ai_data_sources from anon;
revoke insert, update, delete on public.ai_data_sources from authenticated;

create or replace function public.agent_h_data_read(h uuid, inp jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.ai_data_sources; w text := 'x.hospital_id = $1'; k text; v text; q text := nullif(trim(inp->>'search'), '');
        f date := nullif(inp->>'from','')::date; t date := nullif(inp->>'to','')::date; g text := nullif(inp->>'group_by', ''); sm text := nullif(inp->>'sum', '');
        lim int := least(greatest(coalesce(nullif(inp->>'limit','')::int, 50), 1), 200); n bigint; tot numeric; items jsonb; sel text;
begin
  select * into s from public.ai_data_sources where id = inp->>'source';
  if s.id is null then
    raise exception 'source galat. Ye hain: %', (select string_agg(id, ', ' order by ord) from public.ai_data_sources);
  end if;
  if (f is not null or t is not null) then
    if not s.dated then raise exception '% mein date nahi hoti — from/to mat do', s.id; end if;
    w := w || ' and x.din between $2 and $3';
  end if;
  if q is not null and cardinality(s.search_cols) > 0 then
    w := w || ' and (' || (select string_agg(format('x.%I::text ilike %L', c, '%' || replace(replace(q, '%', ''), '_', '') || '%'), ' or ') from unnest(s.search_cols) c) || ')';
  end if;
  for k, v in select trim(split_part(pair, '=', 1)), trim(substr(pair, strpos(pair, '=') + 1))
                from unnest(string_to_array(coalesce(inp->>'where', ''), ';')) pair where strpos(pair, '=') > 0 loop
    if not (k = any(s.columns)) then raise exception 'where mein "%" column nahi. Columns: %', k, array_to_string(s.columns, ', '); end if;
    w := w || format(' and lower(x.%I::text) = lower(%L)', k, v);
  end loop;
  if g is not null and not (g = any(s.columns)) then raise exception 'group_by "%" column nahi. Columns: %', g, array_to_string(s.columns, ', '); end if;
  if sm is not null and not (sm = any(s.columns)) then raise exception 'sum "%" column nahi. Columns: %', sm, array_to_string(s.columns, ', '); end if;

  execute format('select count(*), %s from (%s) x where %s', case when sm is null then 'null::numeric' else format('sum(x.%I::numeric)', sm) end, s.source, w)
    into n, tot using h, coalesce(f, '1900-01-01'::date), coalesce(t, '2999-12-31'::date);

  if g is not null then
    execute format('select coalesce(jsonb_agg(z order by z.ginti desc), ''[]'') from (select x.%I::text as %I, count(*) ginti%s from (%s) x where %s group by 1 limit 100) z',
                   g, g, case when sm is null then '' else format(', sum(x.%I::numeric) as kul_%s', sm, sm) end, s.source, w)
      into items using h, coalesce(f, '1900-01-01'::date), coalesce(t, '2999-12-31'::date);
  else
    sel := (select string_agg(format('x.%I', c), ', ') from unnest(s.columns) c);
    execute format('select coalesce(jsonb_agg(to_jsonb(z)), ''[]'') from (select %s from (%s) x where %s %s limit %s) z',
                   sel, s.source, w, case when s.dated then 'order by x.din desc nulls last' else '' end, lim)
      into items using h, coalesce(f, '1900-01-01'::date), coalesce(t, '2999-12-31'::date);
  end if;
  return jsonb_build_object('summary', s.title || ': ' || n || ' record' || coalesce(' · kul ' || sm || ' = ' || tot, '')
           || case when g is null and n > lim then ' (pehle ' || lim || ' dikhaye)' else '' end,
    'total_rows', n, 'sum', tot, 'items', items, 'alert', false);
end $$;
revoke all on function public.agent_h_data_read(uuid, jsonb) from public, anon, authenticated;

-- the tool description always lists every registered source (call after adding a source)
create or replace function public.ai_data_refresh() returns void
language sql security definer set search_path = public as $$
  update public.agent_actions set description =
    'Hospital ka KOI BHI data padho (asli numbers / naam). source chuno; from/to (YYYY-MM-DD) date ke liye; search = naam/shabd; where = "column=value; col2=value2" (exact); group_by = column ke hisaab se ginti; sum = column ka total; limit. Sources: '
    || (select string_agg(id || ' [' || about || '; columns: ' || array_to_string(columns, ', ') || case when not dated then '; date nahi' else '' end || ']', ' | ' order by ord) from public.ai_data_sources)
   where id = 'data.read'
$$;

insert into public.agent_actions(id, agent_id, title, description, kind, risk, requester_roles, approver_roles, tables, ord, handler, params) values
 ('data.read','boss','Data padho (sab kuch)','(ai_data_refresh bharega)','check','low','{doctor,admin}','{}','{patients,admissions,encounters,staff_members,attendance}',2,'agent_h_data_read',
  '{"type":"object","properties":{"source":{"type":"string"},"from":{"type":"string","description":"YYYY-MM-DD"},"to":{"type":"string","description":"YYYY-MM-DD"},"search":{"type":"string"},"where":{"type":"string","description":"column=value; column2=value2 (exact)"},"group_by":{"type":"string"},"sum":{"type":"string"},"limit":{"type":"integer"}},"required":["source"]}')
on conflict (id) do update set title=excluded.title, kind=excluded.kind, risk=excluded.risk, requester_roles=excluded.requester_roles, tables=excluded.tables, ord=excluded.ord, handler=excluded.handler, params=excluded.params;

-- data sources (din = date in India time). patient / uhid / phone keys are hidden from the outside AI as codes.
insert into public.ai_data_sources(id, title, about, dated, search_cols, ord, columns, source) values
('patients','Registered patients','har registered patient; din = register date', true, '{patient,uhid}', 1,
 '{din,patient,uhid,phone,gender,umar,blood_group,allergy,address}',
 $s$select p.hospital_id, (p.created_at at time zone 'Asia/Kolkata')::date din, p.full_name patient, p.uhid, p.phone, p.gender, p.age_years umar, p.blood_group, nullif(p.allergies,'') allergy, p.address from public.patients p$s$),
('admissions','IPD admissions','admit hue patient; din = admit date; status admitted/discharged/lama/expired', true, '{patient,uhid,ward,bed}', 2,
 '{din,patient,uhid,status,ward,bed,admit_time,discharge_date,din_ruke,doctor,diagnosis}',
 $s$select a.hospital_id, (a.admitted_at at time zone 'Asia/Kolkata')::date din, p.full_name patient, p.uhid, a.status, r.name ward, b.label bed,
   to_char(a.admitted_at at time zone 'Asia/Kolkata', 'HH12:MI AM') admit_time, (a.discharged_at at time zone 'Asia/Kolkata')::date discharge_date,
   greatest(1, ceil(extract(epoch from coalesce(a.discharged_at, now()) - a.admitted_at) / 86400.0))::int din_ruke,
   (select full_name from public.profiles d where d.id = e.doctor_id) doctor,
   (select coalesce(c.final_dx, c.provisional_dx) from public.clinical_notes c where c.patient_id = a.patient_id order by c.created_at desc limit 1) diagnosis
  from public.admissions a join public.patients p on p.id = a.patient_id left join public.beds b on b.id = a.bed_id left join public.rooms r on r.id = b.room_id
  left join public.encounters e on e.id = a.encounter_id$s$),
('discharges','Discharges','discharge / LAMA / expired; din = discharge date', true, '{patient,uhid}', 3,
 '{din,patient,uhid,status,ward,admit_date,din_ruke,summary_bani}',
 $s$select a.hospital_id, (a.discharged_at at time zone 'Asia/Kolkata')::date din, p.full_name patient, p.uhid, a.status, r.name ward,
   (a.admitted_at at time zone 'Asia/Kolkata')::date admit_date, greatest(1, ceil(extract(epoch from a.discharged_at - a.admitted_at) / 86400.0))::int din_ruke,
   exists (select 1 from public.discharge_summaries s where s.admission_id = a.id) summary_bani
  from public.admissions a join public.patients p on p.id = a.patient_id left join public.beds b on b.id = a.bed_id left join public.rooms r on r.id = b.room_id
  where a.discharged_at is not null$s$),
('opd_visits','OPD / IPD visits','har visit (encounter); kind opd/ipd/emergency; din = visit date', true, '{patient,uhid,shikayat,diagnosis}', 4,
 '{din,patient,uhid,kind,status,samay,shikayat,diagnosis,doctor,token}',
 $s$select e.hospital_id, (e.started_at at time zone 'Asia/Kolkata')::date din, p.full_name patient, p.uhid, e.kind, e.status,
   to_char(e.started_at at time zone 'Asia/Kolkata', 'HH12:MI AM') samay, e.chief_complaint shikayat,
   (select coalesce(c.final_dx, c.provisional_dx) from public.clinical_notes c where c.encounter_id = e.id order by c.created_at desc limit 1) diagnosis,
   (select full_name from public.profiles d where d.id = e.doctor_id) doctor, (select q.token_no from public.opd_queue q where q.encounter_id = e.id limit 1) token
  from public.encounters e join public.patients p on p.id = e.patient_id where e.status <> 'cancelled'$s$),
('nidan_triage','Nidan history (sister triage)','Nidan history sessions; complaints, emergency, status; din = shuru date', true, '{patient,uhid,complaints}', 5,
 '{din,patient,uhid,status,complaints,emergency,red_flags_haan,language,doctor_notes,reviewed}',
 $s$select x.hospital_id, (x.created_at at time zone 'Asia/Kolkata')::date din, p.full_name patient, p.uhid, x.status,
   (select string_agg(coalesce(c.name_en, j->>'id'), ', ') from jsonb_array_elements(coalesce(x.complaints, '[]')) j left join public.hx_complaints c on c.id = j->>'id') complaints,
   x.emergency, (select count(distinct q.id) from public.hx_answers a join public.hx_questions q on q.id = a.question_id where a.session_id = x.id and q.red_flag
                  and a.value #>> '{}' in ('yes','true','haan','positive')) red_flags_haan,
   x.language, x.doctor_notes, x.reviewed_at is not null reviewed
  from public.hx_sessions x join public.patients p on p.id = x.patient_id$s$),
('lab_tests','Lab tests','har lab test order; status ordered/sample_collected/processing/reported/cancelled; price; din = order date', true, '{patient,uhid,test}', 6,
 '{din,patient,uhid,test,category,status,urgent,critical,price,result,reported_date}',
 $s$select o.hospital_id, (o.ordered_at at time zone 'Asia/Kolkata')::date din, p.full_name patient, p.uhid, t.name test, t.category, o.status, o.urgent, o.is_critical critical,
   t.price, o.result, (o.reported_at at time zone 'Asia/Kolkata')::date reported_date
  from public.lab_orders o join public.patients p on p.id = o.patient_id join public.lab_tests t on t.id = o.test_id$s$),
('bills','Bills (invoices)','har bill; category opd/ipd/pharmacy/lab/other; status unpaid/partial/paid/cancelled; baaki; din = bill date', true, '{patient,uhid,invoice_no}', 7,
 '{din,invoice_no,patient,uhid,category,total,discount,paid,baaki,status}',
 $s$select i.hospital_id, (i.created_at at time zone 'Asia/Kolkata')::date din, i.invoice_no, p.full_name patient, p.uhid, i.category, i.total, i.discount,
   public.invoice_paid(i.id) paid, case when i.status = 'cancelled' then 0 else i.total - i.discount - public.invoice_paid(i.id) end baaki, i.status
  from public.invoices i left join public.patients p on p.id = i.patient_id$s$),
('collection','Collection (payments / refunds)','paise mile (payment) aur refund (minus); method cash/upi/card; din = payment date. Kul collection = sum amount', true, '{patient,uhid,invoice_no}', 8,
 '{din,amount,method,category,invoice_no,patient,uhid,refund,samay}',
 $s$select y.hospital_id, (y.created_at at time zone 'Asia/Kolkata')::date din, y.amount, y.method, i.category, i.invoice_no, p.full_name patient, p.uhid,
   (y.amount < 0 or y.reverses_id is not null) refund, to_char(y.created_at at time zone 'Asia/Kolkata', 'HH12:MI AM') samay
  from public.payments y join public.invoices i on i.id = y.invoice_id left join public.patients p on p.id = i.patient_id$s$),
('expenses','Kharche (expenses)','hospital ke kharche (salary bhi); category, amount, kisko; din = kharch date', true, '{category,paid_to,note}', 9,
 '{din,category,amount,paid_to,method,note}',
 $s$select e.hospital_id, e.spent_on din, e.category, e.amount, e.paid_to, e.method, e.note from public.expenses e$s$),
('staff','Staff (HR cards)','HR staff list; active true/false; pad, department, shift (duty), salary; din = joining date', true, '{staff,pad,department}', 10,
 '{din,staff,pad,department,shift,monthly_salary,active,left_on,app_role,staff_id}',
 $s$select s.hospital_id, s.joined_on din, s.full_name staff, s.designation pad, d.name department, s.shift, s.monthly_salary, s.active, s.left_on,
   (select role from public.profiles p where p.id = s.profile_id) app_role, left(s.id::text, 8) staff_id
  from public.staff_members s left join public.departments d on d.id = s.department_id$s$),
('attendance','Hazri (attendance)','roz ki hazri; status present/absent/half_day/leave/off; din = hazri ka din', true, '{staff,pad,department}', 11,
 '{din,staff,pad,department,status,shift,check_in,check_out,overtime_hours}',
 $s$select a.hospital_id, a.day din, s.full_name staff, s.designation pad, d.name department, a.status, a.shift,
   to_char(a.check_in at time zone 'Asia/Kolkata', 'HH12:MI AM') check_in, to_char(a.check_out at time zone 'Asia/Kolkata', 'HH12:MI AM') check_out, a.overtime_hours
  from public.attendance a join public.staff_members s on s.id = a.staff_id left join public.departments d on d.id = s.department_id$s$),
('leaves','Chhutti (leave requests)','chhutti ki arzi; status pending/approved/rejected; din = chhutti shuru', true, '{staff,reason}', 12,
 '{din,staff,pad,to_day,kind,reason,status}',
 $s$select l.hospital_id, l.from_day din, s.full_name staff, s.designation pad, l.to_day, l.kind, l.reason, l.status
  from public.leave_requests l join public.staff_members s on s.id = l.staff_id$s$),
('salary_paid','Salary di gayi','salary payments; month = kis mahine ki; din = dene ki date', true, '{staff}', 13,
 '{din,staff,pad,month,amount,method,note}',
 $s$select x.hospital_id, (x.paid_at at time zone 'Asia/Kolkata')::date din, s.full_name staff, s.designation pad, to_char(x.month, 'YYYY-MM') as month, x.amount, x.method, x.note
  from public.salaries x join public.staff_members s on s.id = x.staff_id$s$),
('salary_changes','Bonus / cut / increment','bonus, payment cut, increment ka record; cancelled = undo hua', true, '{staff,reason}', 14,
 '{din,staff,kya,amount,month,old_salary,new_salary,reason,cancelled}',
 $s$select a.hospital_id, (a.created_at at time zone 'Asia/Kolkata')::date din, s.full_name staff, a.kind kya, a.amount, to_char(a.month, 'YYYY-MM') as month,
   null::numeric old_salary, null::numeric new_salary, a.reason, a.cancelled_at is not null cancelled
  from public.salary_adjustments a join public.staff_members s on s.id = a.staff_id
 union all
 select c.hospital_id, (c.created_at at time zone 'Asia/Kolkata')::date, s.full_name, 'increment', c.new_salary - coalesce(c.old_salary, 0), to_char(c.effective_month, 'YYYY-MM'),
   c.old_salary, c.new_salary, c.reason, c.cancelled_at is not null
  from public.salary_changes c join public.staff_members s on s.id = c.staff_id$s$),
('medicines','Dawa stock','har dawa: kul stock, sabse paas expiry, kam stock (low), MRP, rack; din = sabse paas expiry', true, '{medicine,generic}', 15,
 '{din,medicine,generic,form,strength,schedule,stock,reorder_level,low,mrp,rack,expired_stock}',
 $s$select m.hospital_id, (select min(b.expiry_date) from public.medicine_batches b where b.medicine_id = m.id and b.quantity > 0) din, m.name medicine, m.generic_name generic,
   m.form, m.strength, m.schedule, coalesce((select sum(b.quantity) from public.medicine_batches b where b.medicine_id = m.id and b.expiry_date >= current_date), 0) stock,
   m.reorder_level, coalesce((select sum(b.quantity) from public.medicine_batches b where b.medicine_id = m.id and b.expiry_date >= current_date), 0) <= coalesce(m.reorder_level, 0) low,
   m.mrp, m.rack, coalesce((select sum(b.quantity) from public.medicine_batches b where b.medicine_id = m.id and b.expiry_date < current_date), 0) expired_stock
  from public.medicines m where m.active$s$),
('pharmacy_sales','Dawa bikri','pharmacy mein biki dawa (bill ki line); din = bikri date', true, '{medicine,patient,uhid}', 16,
 '{din,medicine,quantity,rate,amount,invoice_no,patient,uhid,bill_status}',
 $s$select i.hospital_id, (i.created_at at time zone 'Asia/Kolkata')::date din, coalesce(m.name, it.description) medicine, it.quantity, it.rate, it.quantity * it.rate amount,
   i.invoice_no, p.full_name patient, p.uhid, i.status bill_status
  from public.invoice_items it join public.invoices i on i.id = it.invoice_id left join public.medicine_batches b on b.id = it.batch_id
  left join public.medicines m on m.id = b.medicine_id left join public.patients p on p.id = i.patient_id
  where it.batch_id is not null and i.status <> 'cancelled'$s$),
('appointments','Appointments','appointments; status booked/arrived/done/cancelled/no_show; din = appointment date', true, '{patient,uhid,reason}', 17,
 '{din,samay,patient,uhid,status,reason,doctor}',
 $s$select a.hospital_id, (a.starts_at at time zone 'Asia/Kolkata')::date din, to_char(a.starts_at at time zone 'Asia/Kolkata', 'HH12:MI AM') samay, p.full_name patient, p.uhid,
   a.status, a.reason, (select full_name from public.profiles d where d.id = a.doctor_id) doctor
  from public.appointments a join public.patients p on p.id = a.patient_id$s$),
('follow_ups','Follow-up','follow-up calls; status pending/done/missed; din = due date', true, '{patient,uhid,reason}', 18,
 '{din,patient,uhid,phone,reason,status,feedback}',
 $s$select f.hospital_id, f.due_on din, p.full_name patient, p.uhid, p.phone, f.reason, f.status, f.feedback from public.follow_ups f join public.patients p on p.id = f.patient_id$s$),
('beds','Beds','har bed aur ward; status free/occupied/cleaning/blocked; abhi kaunsa patient', false, '{bed,ward,patient}', 19,
 '{bed,ward,ward_kind,status,patient,uhid}',
 $s$select b.hospital_id, b.label bed, r.name ward, r.kind ward_kind, b.status,
   (select p.full_name from public.admissions a join public.patients p on p.id = a.patient_id where a.bed_id = b.id and a.status = 'admitted' limit 1) patient,
   (select p.uhid from public.admissions a join public.patients p on p.id = a.patient_id where a.bed_id = b.id and a.status = 'admitted' limit 1) uhid
  from public.beds b left join public.rooms r on r.id = b.room_id$s$),
('vitals','Vitals','sister ke liye vitals; din = date', true, '{patient,uhid}', 20,
 '{din,samay,patient,uhid,bp,pulse,spo2,temp_f,resp}',
 $s$select v.hospital_id, (v.recorded_at at time zone 'Asia/Kolkata')::date din, to_char(v.recorded_at at time zone 'Asia/Kolkata', 'HH12:MI AM') samay, p.full_name patient, p.uhid,
   coalesce(v.bp_systolic::text, '–') || '/' || coalesce(v.bp_diastolic::text, '–') bp, v.pulse, v.spo2, v.temperature_f temp_f, v.resp_rate resp
  from public.vitals v join public.patients p on p.id = v.patient_id$s$),
('incidents','Incidents (galti / ghatna)','incident reports; severity, status; din = kab hua', true, '{kind,location,description}', 21,
 '{din,incident_no,kind,severity,location,status,description}',
 $s$select i.hospital_id, (i.happened_at at time zone 'Asia/Kolkata')::date din, i.incident_no, i.kind, i.severity, i.location, i.status, left(i.description, 200) description from public.incidents i$s$),
('repairs','Repair / complaint tickets','repair tickets; status, priority, cost; din = ticket date', true, '{title,location}', 22,
 '{din,ticket_no,title,location,priority,status,assigned_to,cost}',
 $s$select t.hospital_id, (t.created_at at time zone 'Asia/Kolkata')::date din, t.ticket_no, t.title, t.location, t.priority, t.status, t.assigned_to, t.cost from public.ops_tickets t$s$),
('purchases','Kharid (purchases)','dawa / saman ki kharid; status; total; din = date', true, '{supplier,purpose}', 23,
 '{din,kind,status,total,supplier,purpose}',
 $s$select x.hospital_id, (x.created_at at time zone 'Asia/Kolkata')::date din, x.kind, x.status, x.total, s.name supplier, x.purpose
  from public.purchases x left join public.suppliers s on s.id = x.supplier_id$s$),
('quality_checks','Quality checklist','roz ki checklist (hand hygiene, BMW, crash cart…); failed = kitne point fail; din = date', true, '{checklist,remarks}', 24,
 '{din,checklist,shift,failed,remarks}',
 $s$select q.hospital_id, q.day din, t.name checklist, q.shift, q.failed, q.remarks from public.quality_checks q left join public.quality_templates t on t.id = q.template_id$s$),
('ai_actions','Boss AI ke kaam','AI se kiye gaye / maange gaye kaam (hazri, bonus…); status waiting_approval/done/rejected; undone; din = date', true, '{kaam,preview}', 25,
 '{din,kaam,preview,status,undone,result}',
 $s$select t.hospital_id, (t.created_at at time zone 'Asia/Kolkata')::date din, a.title kaam, t.preview, t.status, t.undone_at is not null undone, coalesce(t.summary, t.error) result
  from public.agent_tasks t join public.agent_actions a on a.id = t.action where a.kind = 'act'$s$)
on conflict (id) do update set title=excluded.title, about=excluded.about, source=excluded.source, columns=excluded.columns, dated=excluded.dated, search_cols=excluded.search_cols, ord=excluded.ord;

select public.ai_data_refresh();

-- Boss gets everything; HR AI gets the HR actions + data
update public.ai_chat_agents set tools = array(select distinct unnest(tools || '{data.read,hr.staff_list,hr.mark_attendance,hr.salary_adjust,hr.increment,hr.staff_add,hr.staff_update,hr.staff_resign}'))
 where agent_id = 'boss';
update public.ai_chat_agents set tools = array(select distinct unnest(tools || '{hr.mark_attendance,hr.salary_adjust,hr.increment,hr.staff_add,hr.staff_update,hr.staff_resign}'))
 where agent_id = 'hr';
update public.agents set allowed_tables = array(select distinct unnest(allowed_tables || '{salary_adjustments,salary_changes}')) where id = 'hr';

-- boss.daily_report must not run data.read (needs a source) — it skips actions with required params already.

do $$
declare f text;
begin
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and (p.proname like 'agent\_h\_%' or p.proname like 'agent\_p\_%' or p.proname like 'agent\_u\_%' or p.proname in ('vatte_staff_label'))
  loop execute format('revoke all on function %s from public, anon, authenticated', f); end loop;
end $$;
