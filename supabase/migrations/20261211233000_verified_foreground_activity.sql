create schema if not exists liberons_presence_private;
revoke all on schema liberons_presence_private from public, anon, authenticated;

create table liberons_presence_private.foregrounds (
    user_id uuid not null references auth.users(id) on delete cascade,
    auth_session_id uuid not null,
    foreground_id uuid not null,
    seq bigint not null check (seq > 0),
    open_until timestamptz,
    last_interaction_at timestamptz,
    updated_at timestamptz not null,
    primary key (user_id, foreground_id)
);
alter table liberons_presence_private.foregrounds enable row level security;
revoke all on liberons_presence_private.foregrounds from public, anon, authenticated;

create function public.liberons_record_foreground(p_foreground_id uuid, p_seq bigint, p_event text)
returns void language plpgsql security definer set search_path = ''
as $$
declare
    v_user uuid := auth.uid();
    v_session uuid := nullif(auth.jwt()->>'session_id', '')::uuid;
    v_now timestamptz := clock_timestamp();
begin
    if v_user is null or v_session is null or not exists (
        select 1 from auth.sessions s where s.id=v_session and s.user_id=v_user
        and (s.not_after is null or s.not_after > v_now)
    ) then raise exception 'Authentication required' using errcode = '42501'; end if;
    if p_foreground_id is null or p_seq is null or p_seq < 1
       or p_event is null or p_event not in ('heartbeat','interaction','close')
    then raise exception 'Invalid activity event' using errcode = '22023'; end if;

    insert into liberons_presence_private.foregrounds as f
        (user_id, auth_session_id, foreground_id, seq, open_until, last_interaction_at, updated_at)
    values (v_user, v_session, p_foreground_id, p_seq,
        case when p_event <> 'close' then v_now + interval '40 seconds' end,
        case when p_event = 'interaction' then v_now end, v_now)
    on conflict (user_id, foreground_id) do update set
        seq = excluded.seq,
        open_until = excluded.open_until,
        last_interaction_at = coalesce(excluded.last_interaction_at, f.last_interaction_at),
        updated_at = excluded.updated_at
    where f.auth_session_id = v_session and f.seq < excluded.seq and f.open_until is not null;
end;
$$;
revoke all on function public.liberons_record_foreground(uuid,bigint,text) from public,anon,authenticated;
grant execute on function public.liberons_record_foreground(uuid,bigint,text) to authenticated;

create function public.liberons_admin_foreground_activity(p_user_id uuid default null)
returns table(user_id uuid, online_until timestamptz, last_interaction_at timestamptz)
language plpgsql security definer set search_path = ''
as $$
begin
    if coalesce(auth.jwt()->>'aal','') <> 'aal2' or not exists (
        select 1 from public.admin_members a where a.user_id=auth.uid() and a.is_active
          and a.role in ('owner','senior_admin','admin','employee','support')
    ) then raise exception 'Admin access denied' using errcode = '42501'; end if;
    return query
    select f.user_id, max(f.open_until) filter (
        where f.open_until > now() and s.id is not null and (s.not_after is null or s.not_after > now())),
        max(f.last_interaction_at)
    from liberons_presence_private.foregrounds f
    left join auth.sessions s on s.id=f.auth_session_id and s.user_id=f.user_id
    where p_user_id is null or f.user_id=p_user_id
    group by f.user_id;
end;
$$;
revoke all on function public.liberons_admin_foreground_activity(uuid) from public,anon,authenticated;
grant execute on function public.liberons_admin_foreground_activity(uuid) to authenticated;
