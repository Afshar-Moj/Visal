-- Visal migration 0005: enforce all message writes through a trusted database function.
-- Apply only after reviewing the live Supabase audit and confirming migrations 0001-0004.
-- This migration is NOT applied to any live project by committing this file.

begin;

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;
grant usage on schema private to authenticated;

-- Minimal server-managed account controls. No client role receives write access.
create table if not exists private.account_controls (
  user_id uuid primary key references auth.users(id) on delete cascade,
  account_disabled boolean not null default false,
  messaging_suspended_until timestamptz,
  updated_at timestamptz not null default now()
);

alter table private.account_controls enable row level security;
revoke all on private.account_controls from public, anon, authenticated;

-- Remove direct INSERT so authenticated clients cannot bypass the checks below.
drop policy if exists "messages_send_as_member" on public.messages;
revoke insert on public.messages from anon, authenticated;

create or replace function public.send_message(
  p_conversation_id uuid,
  p_body text
)
returns public.messages
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_sender uuid := auth.uid();
  v_other uuid;
  v_message public.messages;
begin
  if v_sender is null then
    raise exception 'Authentication required.' using errcode = '28000';
  end if;

  if p_conversation_id is null
     or p_body is null
     or char_length(trim(p_body)) < 1
     or char_length(p_body) > 4000 then
    raise exception 'Invalid message.' using errcode = '22023';
  end if;

  select case
    when c.user_one = v_sender then c.user_two
    when c.user_two = v_sender then c.user_one
    else null
  end
  into v_other
  from public.conversations c
  where c.id = p_conversation_id
  for update;

  if v_other is null then
    raise exception 'Conversation not found or access denied.' using errcode = '42501';
  end if;

  -- Require both accounts to have a qualifying private birth date.
  if not exists (
    select 1 from public.private_user_data d
    where d.user_id = v_sender
      and d.birth_date <= (current_date - interval '18 years')::date
  ) or not exists (
    select 1 from public.private_user_data d
    where d.user_id = v_other
      and d.birth_date <= (current_date - interval '18 years')::date
  ) then
    raise exception 'Age eligibility could not be confirmed.' using errcode = '42501';
  end if;

  if private.is_blocked_pair(v_sender, v_other) then
    raise exception 'Messaging is unavailable.' using errcode = '42501';
  end if;

  if exists (
    select 1 from private.account_controls ac
    where ac.user_id in (v_sender, v_other)
      and (
        ac.account_disabled
        or (ac.messaging_suspended_until is not null and ac.messaging_suspended_until > now())
      )
  ) then
    raise exception 'Messaging is unavailable.' using errcode = '42501';
  end if;

  insert into public.messages (conversation_id, sender_id, body)
  values (p_conversation_id, v_sender, trim(p_body))
  returning * into v_message;

  return v_message;
end;
$function$;

revoke all on function public.send_message(uuid, text) from public, anon;
grant execute on function public.send_message(uuid, text) to authenticated;

commit;
