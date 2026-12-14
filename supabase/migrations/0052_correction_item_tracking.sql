-- Per-issue tracking for the Phase 6 "Corrections needed" list.
--
-- Until now, CORRECTIONS.resolved (lib/corrections.js) was derived purely
-- from day_records: every date an item lists had to be APPROVED with
-- edited_after_submit = true. That worked while each date carried at
-- most one open item -- it broke the moment two DIFFERENT items shared
-- a date: fixing #10 (duplicate petty cash) on 29 Nov and 1 Dec, and
-- #2/#3 (meter openings) on 2 Dec, flips edited_after_submit on those
-- three dates -- which also silently marks #5 (the 29 Nov delivery
-- duplicate) and #9 (the 1-2 Dec banking-figure duplicate) as "resolved"
-- even though nobody has looked at either. A correction is resolved
-- when a director says so, not when the day it happens to share a date
-- with gets touched for an unrelated reason.
--
-- This table makes resolution an explicit, one-at-a-time director action
-- (same principle as Phase 3's exception ticks -- reviewed is something
-- a director states, never something the system infers) while keeping
-- the day_records signal as supporting context, not the verdict.

create table correction_item_status (
  correction_id int primary key,
  resolved boolean not null default false,
  note text,
  created_by uuid references profiles(id),
  updated_by uuid references profiles(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create trigger correction_item_status_set_created_by
  before insert on correction_item_status
  for each row execute function set_created_by();

create trigger correction_item_status_set_updated_meta
  before update on correction_item_status
  for each row execute function set_updated_meta();

-- No audit_row() trigger here -- that function's record_key falls back
-- from trading_date to id, and this table has neither (correction_id is
-- its own key). Logged explicitly in the function below instead, same
-- as safe_counts' unlock event (0040).

alter table correction_item_status enable row level security;

-- Director-plane only, same as fuel_orders (0044) and every other
-- director-only table -- a manager or cashier has no reason to see or
-- touch the correction backlog.
create policy correction_item_status_admin on correction_item_status
  for all
  using (is_admin())
  with check (is_admin());

-- The one write path: upsert-by-correction_id, so the UI never has to
-- know whether a row already exists. Same explicit is_admin() guard as
-- review_exception()/unreview_exception() (0043) -- RLS backs it too,
-- but the house style here checks in the function, not just the policy.
create function set_correction_item_resolved(
  p_correction_id int,
  p_resolved boolean,
  p_note text
) returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_old correction_item_status;
begin
  if not is_admin() then
    raise exception 'only a director can mark a correction resolved';
  end if;

  select * into v_old from correction_item_status where correction_id = p_correction_id;

  insert into correction_item_status (correction_id, resolved, note)
  values (p_correction_id, p_resolved, p_note)
  on conflict (correction_id) do update
    set resolved = excluded.resolved,
        note = excluded.note;

  insert into audit_log (table_name, record_key, action, old_data, new_data, changed_by)
  values (
    'correction_item_status',
    p_correction_id::text,
    case when v_old.correction_id is null then 'insert' else 'update' end,
    case when v_old.correction_id is null then null
      else jsonb_build_object('resolved', v_old.resolved, 'note', v_old.note) end,
    jsonb_build_object('resolved', p_resolved, 'note', p_note),
    auth.uid()
  );
end;
$$;
