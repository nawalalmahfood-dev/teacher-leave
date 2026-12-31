-- المساءلات: staff accountability letters.
-- The table is closed to the browser entirely; everything goes through leave_account(), which checks the
-- signed-in person's code and role. A teacher only ever receives her own letters; managers receive everyone
-- else's (a letter addressed to a manager is handled by the other managers, not by herself).

create table public.leave_accountability (
  id uuid primary key default gen_random_uuid(),
  year int not null,
  number int not null,
  teacher_id uuid not null references public.leave_teachers(id),
  kind text not null check (kind in ('general', 'exam')),
  incident_date date not null,
  details jsonb not null default '{}'::jsonb check (jsonb_typeof(details) = 'object' and length(details::text) <= 6000),
  observation text not null check (length(observation) between 5 and 2000),
  reply_days int not null check (reply_days between 1 and 30),
  created_by uuid not null references public.leave_teachers(id),
  created_at timestamptz not null default now(),
  -- receipt: acknowledged by the teacher in the platform, or delivered on paper and recorded by a manager
  received_at timestamptz,
  received_by uuid references public.leave_teachers(id),
  received_note text not null default '' check (length(received_note) <= 500),
  reply_text text check (length(reply_text) between 3 and 4000),
  reply_path text,
  reply_file_name text,
  replied_at timestamptz,
  opinion text check (opinion in ('accepted', 'partial', 'rejected', 'no_reply')),
  opinion_reason text not null default '' check (length(opinion_reason) <= 2000),
  impact text not null default '' check (length(impact) <= 1000),
  remedy text not null default '' check (length(remedy) <= 1000),
  opinion_by uuid references public.leave_teachers(id),
  opinion_at timestamptz,
  decision text check (decision in ('close', 'warn', 'notice', 'deduct', 'refer', 'other')),
  decision_note text not null default '' check (length(decision_note) <= 1000),
  decision_by uuid references public.leave_teachers(id),
  decision_at timestamptz,
  decision_seen_at timestamptz,
  cancelled_at timestamptz,
  cancelled_by uuid references public.leave_teachers(id),
  unique (year, number)
);
create index leave_accountability_teacher on public.leave_accountability(teacher_id);
alter table public.leave_accountability enable row level security;
revoke all on public.leave_accountability from public, anon, authenticated, service_role;

-- Last day to reply: n school days (Sun-Thu) after the day of receipt.
create function public.leave_account_due(p_received timestamptz, p_days int)
 returns date language sql stable set search_path to ''
as $$
  select max(d) from (
    select g::date as d from generate_series((p_received at time zone 'Asia/Riyadh')::date + 1,
        (p_received at time zone 'Asia/Riyadh')::date + 1 + p_days * 2 + 7, interval '1 day') g
    where extract(dow from g) not in (5, 6) order by g limit p_days) x;
$$;
revoke all on function public.leave_account_due(timestamptz, int) from public, anon, authenticated;

create function public.leave_account(p_actor uuid, p_pin text, p_action text, p_args jsonb default '{}'::jsonb)
 returns jsonb language plpgsql security definer set search_path to ''
as $$
declare
  a jsonb := coalesce(p_args, '{}'::jsonb); is_mgr boolean; r public.leave_accountability;
  v_today date := (now() at time zone 'Asia/Riyadh')::date; v_year int := public.leave_school_year();
  v_t uuid; v_d date; v_n int; v_id uuid; v_txt text; v_path text;
begin
  if not public.leave_pin_ok(p_actor, p_pin) then return public.leave_login_error(p_actor); end if;
  select role = 'manager' into is_mgr from public.leave_teachers where id = p_actor;

  if p_action = 'load' then
    return jsonb_build_object('manager', is_mgr,
      -- her own letters, without the supervisor's internal opinion or the storage path
      'mine', coalesce((select jsonb_agg((to_jsonb(q) - array['reply_path','opinion','opinion_reason','impact','remedy','opinion_by','opinion_at',
            'cancelled_at','cancelled_by','created_by','received_by','decision_by'])
          || jsonb_build_object('has_file', q.reply_path is not null, 'due', public.leave_account_due(q.received_at, q.reply_days),
            'teacher', (select jsonb_build_object('name', t.name, 'job_title', t.job_title, 'specialty', t.specialty) from public.leave_teachers t where t.id = q.teacher_id),
            'issuer', (select jsonb_build_object('name', t.name, 'job_title', t.job_title) from public.leave_teachers t where t.id = q.created_by),
            'decider', (select jsonb_build_object('name', t.name, 'job_title', t.job_title) from public.leave_teachers t where t.id = q.decision_by))
          order by q.created_at desc)
        from public.leave_accountability q where q.teacher_id = p_actor and q.cancelled_at is null), '[]'::jsonb),
      'all', case when is_mgr then coalesce((select jsonb_agg((to_jsonb(q) - array['reply_path','cancelled_at','cancelled_by'])
          || jsonb_build_object('has_file', q.reply_path is not null, 'due', public.leave_account_due(q.received_at, q.reply_days),
            'teacher', (select jsonb_build_object('name', t.name, 'job_title', t.job_title, 'specialty', t.specialty) from public.leave_teachers t where t.id = q.teacher_id),
            'issuer', (select jsonb_build_object('name', t.name, 'job_title', t.job_title) from public.leave_teachers t where t.id = q.created_by),
            'reviewer', (select jsonb_build_object('name', t.name, 'job_title', t.job_title) from public.leave_teachers t where t.id = q.opinion_by),
            'decider', (select jsonb_build_object('name', t.name, 'job_title', t.job_title) from public.leave_teachers t where t.id = q.decision_by))
          order by q.created_at desc)
        from public.leave_accountability q where q.teacher_id <> p_actor and q.cancelled_at is null), '[]'::jsonb) else '[]'::jsonb end);
  end if;

  if p_action = 'create' then
    if not is_mgr then return jsonb_build_object('error', 'forbidden'); end if;
    v_t := (a->>'teacher_id')::uuid; v_d := (a->>'incident_date')::date; v_n := (a->>'reply_days')::int; v_txt := trim(coalesce(a->>'observation', ''));
    if v_t = p_actor then return jsonb_build_object('error', 'self'); end if;
    if v_d is null or v_d > v_today or v_n is null or v_n not between 1 and 30 or length(v_txt) not between 5 and 2000
       or coalesce(a->>'kind', '') not in ('general', 'exam')
       or jsonb_typeof(coalesce(a->'details', '{}'::jsonb)) <> 'object' or length(coalesce(a->'details', '{}'::jsonb)::text) > 6000
       or not exists (select 1 from public.leave_teachers where id = v_t and removed_at is null) then
      return jsonb_build_object('error', 'bad_input'); end if;
    perform pg_advisory_xact_lock(hashtext('leave_accountability'));
    insert into public.leave_accountability(year, number, teacher_id, kind, incident_date, details, observation, reply_days, created_by)
      values (v_year, (select coalesce(max(number), 0) + 1 from public.leave_accountability where year = v_year),
        v_t, a->>'kind', v_d, coalesce(a->'details', '{}'::jsonb), v_txt, v_n, p_actor)
      returning id, number into v_id, v_n;
    return jsonb_build_object('ok', true, 'id', v_id, 'number', v_n);
  end if;

  -- everything below acts on one existing letter
  select * into r from public.leave_accountability where id = (a->>'id')::uuid and cancelled_at is null for update;

  if p_action in ('ack', 'reply', 'decision_ack') then
    if r.id is null or r.teacher_id <> p_actor then return jsonb_build_object('error', 'forbidden'); end if;
    if p_action = 'ack' then
      update public.leave_accountability set received_at = now(), received_by = p_actor where id = r.id and received_at is null;
    elsif p_action = 'reply' then
      v_txt := trim(coalesce(a->>'text', '')); v_path := nullif(a->>'path', '');
      if r.received_at is null or r.replied_at is not null or r.decision is not null then return jsonb_build_object('error', 'closed'); end if;
      if length(v_txt) not between 3 and 4000 or (v_path is not null and v_path !~ ('^' || p_actor::text || '/[A-Za-z0-9.-]+$')) then
        return jsonb_build_object('error', 'bad_input'); end if;
      update public.leave_accountability set reply_text = v_txt, replied_at = now(), reply_path = v_path,
        reply_file_name = case when v_path is not null then left(coalesce(a->>'file_name', ''), 200) end where id = r.id;
    else
      if r.decision is null then return jsonb_build_object('error', 'closed'); end if;
      update public.leave_accountability set decision_seen_at = now() where id = r.id and decision_seen_at is null;
    end if;
    return jsonb_build_object('ok', true);
  end if;

  if p_action not in ('cancel', 'delivered', 'opinion', 'decide') then return jsonb_build_object('error', 'unknown_action'); end if;
  if not is_mgr or r.id is null or r.teacher_id = p_actor then return jsonb_build_object('error', 'forbidden'); end if;

  if p_action = 'cancel' then
    -- once she has replied, the letter stays on record
    if r.replied_at is not null or r.opinion is not null or r.decision is not null then return jsonb_build_object('error', 'closed'); end if;
    update public.leave_accountability set cancelled_at = now(), cancelled_by = p_actor where id = r.id;
  elsif p_action = 'delivered' then
    v_txt := trim(coalesce(a->>'note', ''));
    if r.received_at is not null then return jsonb_build_object('error', 'closed'); end if;
    if length(v_txt) not between 3 and 500 then return jsonb_build_object('error', 'bad_input'); end if;
    update public.leave_accountability set received_at = now(), received_by = p_actor, received_note = v_txt where id = r.id;
  else
    if r.decision is not null then return jsonb_build_object('error', 'closed'); end if;
    -- no opinion or decision before her statement arrives or the reply period ends
    if r.replied_at is null and (r.received_at is null or public.leave_account_due(r.received_at, r.reply_days) >= v_today) then
      return jsonb_build_object('error', 'too_early'); end if;
    if p_action = 'opinion' then
      if coalesce(a->>'opinion', '') not in ('accepted', 'partial', 'rejected', 'no_reply')
         or (a->>'opinion' = 'no_reply') <> (r.replied_at is null) then return jsonb_build_object('error', 'bad_input'); end if;
      update public.leave_accountability set opinion = a->>'opinion', opinion_reason = left(trim(coalesce(a->>'reason', '')), 2000),
        impact = left(trim(coalesce(a->>'impact', '')), 1000), remedy = left(trim(coalesce(a->>'remedy', '')), 1000),
        opinion_by = p_actor, opinion_at = now() where id = r.id;
    else
      if coalesce(a->>'decision', '') not in ('close', 'warn', 'notice', 'deduct', 'refer', 'other')
         or (a->>'decision' = 'other' and trim(coalesce(a->>'note', '')) = '') then return jsonb_build_object('error', 'bad_input'); end if;
      update public.leave_accountability set decision = a->>'decision', decision_note = left(trim(coalesce(a->>'note', '')), 1000),
        decision_by = p_actor, decision_at = now() where id = r.id;
    end if;
  end if;
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.leave_account(uuid, text, text, jsonb) from public;
grant execute on function public.leave_account(uuid, text, text, jsonb) to anon, authenticated;

-- The file service asks this function which file a person may open. Unchanged for performance evidence;
-- a file attached to a statement opens only for its owner and the managers.
create or replace function public.leave_file_path(p_actor uuid, p_pin text, p_report uuid)
 returns text language plpgsql security definer set search_path to ''
as $function$
declare me record; r record;
begin
  if not public.leave_pin_ok(p_actor, p_pin) then return null; end if;
  select role, perf_role into me from public.leave_teachers where id = p_actor;
  select teacher_id, path into r from public.leave_reports where id = p_report and kind = 'file' and removed_at is null;
  if r.path is null then
    select reply_path into r from public.leave_accountability
      where id = p_report and cancelled_at is null and (teacher_id = p_actor or me.role = 'manager');
    return r.reply_path;
  end if;
  if r.teacher_id = p_actor or me.role = 'manager' or me.perf_role in ('viewer','reviewer') then return r.path; end if;
  return null;
end $function$;
