-- =========================================================
-- VATTE HOSPITAL OS — PHASE 16b (Boss / HR AI: staff list)
-- Doctor asked Boss AI "kitne doctor hain" and it had no tool. New read-only tool:
--   hr.staff_list — saara staff: HR staff cards + app logins (jinka HR card nahi bana), pad ke hisaab se ginti
--                   (Doctor / Nurse-Sister / baaki), optional filter (jaise "doctor", "nurse", "lab").
-- Staff names go out under key 'staff' (same as hr.today); phone is masked as a code.
-- =========================================================

create or replace function public.agent_h_staff_list(h uuid, inp jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare f text := nullif(trim(lower(inp->>'kaun')), ''); items jsonb; n int; ginti text; nolink int;
begin
  with rows as (
    -- 1) HR staff cards
    select s.full_name staff, s.designation pad, d.name department, p.role app_role, (s.profile_id is not null) app_login,
           s.shift, s.joined_on, s.phone, 'HR card' source
      from public.staff_members s
      left join public.departments d on d.id = s.department_id
      left join public.profiles p on p.id = s.profile_id
     where s.hospital_id = h and s.active
    union all
    -- 2) app logins with a role but no HR card
    select nullif(p.full_name, ''), null, null, p.role, true, null, null, null, 'sirf app login'
      from public.profiles p
     where p.hospital_id = h and p.role <> 'pending'
       and not exists (select 1 from public.staff_members s where s.profile_id = p.id)
  ), cat as (
    select r.*, case
      when r.app_role = 'doctor' or coalesce(r.pad, '') ~* '(doctor|\mdr\M|physician|surgeon|consultant|medical officer|\mr?mo\M|mbbs|bams|bhms|\mmd\M|\mms\M)' then 'Doctor'
      when r.app_role = 'nurse' or coalesce(r.pad, '') ~* '(nurse|sister|gnm|anm|nursing)' then 'Nurse / Sister'
      when r.app_role = 'admin' then 'Administrator'
      when r.app_role = 'receptionist' or coalesce(r.pad, '') ~* 'recep' then 'Receptionist'
      when r.app_role = 'pharmacist' or coalesce(r.pad, '') ~* 'pharma' then 'Pharmacist'
      when r.app_role = 'lab' or coalesce(r.pad, '') ~* '(lab|technician)' then 'Lab'
      when r.app_role = 'accountant' or coalesce(r.pad, '') ~* 'account' then 'Accountant'
      when r.app_role = 'hr' then 'HR'
      else coalesce(initcap(r.pad), 'Doosre') end kism
      from rows r
  ), pick as (
    select * from cat c
     where f is null or lower(c.kism) like '%' || f || '%' or lower(coalesce(c.pad, '')) like '%' || f || '%'
        or lower(coalesce(c.department, '')) like '%' || f || '%' or lower(coalesce(c.app_role, '')) like '%' || f || '%'
        or (f in ('doctors','dr','daktar','डॉक्टर') and c.kism = 'Doctor')
        or (f in ('nurses','sisters','sister','नर्स','सिस्टर') and c.kism = 'Nurse / Sister')
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'staff', coalesce(staff, '(naam nahi)'), 'kism', kism, 'pad', pad, 'department', department,
           'app_login', case when app_login then coalesce(app_role, 'haan') else 'nahi' end,
           'shift', shift, 'joined', to_char(joined_on, 'DD Mon YYYY'), 'phone', phone, 'kahan_se', source)
         order by kism, staff), '[]'),
         count(*),
         count(*) filter (where source = 'sirf app login')
    into items, n, nolink
    from pick;
  select string_agg(k || ': ' || c, ' · ' order by c desc, k) into ginti
    from (select x->>'kism' k, count(*) c from jsonb_array_elements(items) x group by 1) g;
  return jsonb_build_object(
    'summary', case when n = 0 then coalesce('"' || f || '" jaisa koi staff nahi mila', 'Staff list khaali hai (HR → Staff mein jodein)')
                    else 'Kul ' || n || ' staff — ' || coalesce(ginti, '') ||
                         case when nolink > 0 then ' (' || nolink || ' ka sirf app login hai, HR card nahi bana)' else '' end end,
    'items', items, 'alert', false);
end $$;
revoke all on function public.agent_h_staff_list(uuid, jsonb) from public, anon, authenticated;

insert into public.agent_actions(id, agent_id, title, description, kind, risk, requester_roles, approver_roles, tables, ord, handler, params) values
 ('hr.staff_list','hr','Staff list / ginti',
  'Hospital ka saara staff aur ginti: kitne Doctor, Nurse / Sister, Receptionist, Lab, Pharmacist… (HR staff card + app login dono se). "kitne doctor hain" jaise sawaal ke liye kaun="doctor" do.',
  'check','low','{doctor,admin,hr,accountant}','{}','{staff_members,profiles,departments}',15,'agent_h_staff_list',
  '{"type":"object","properties":{"kaun":{"type":"string","description":"filter: doctor / nurse / lab / reception … (khaali = sab)"}}}')
on conflict (id) do update set title=excluded.title, description=excluded.description, kind=excluded.kind, risk=excluded.risk, requester_roles=excluded.requester_roles,
  tables=excluded.tables, ord=excluded.ord, handler=excluded.handler, params=excluded.params;

update public.agents set allowed_tables = array(select distinct unnest(allowed_tables || '{profiles,departments}')) where id = 'hr';
update public.ai_chat_agents set tools = array(select distinct unnest(tools || '{hr.staff_list}')) where agent_id in ('boss','hr');
