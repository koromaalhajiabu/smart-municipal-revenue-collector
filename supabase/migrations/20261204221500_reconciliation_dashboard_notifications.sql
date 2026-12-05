-- Four further upgrades, each scoped to what a council (not a national
-- authority) actually needs and can run:
--   1) Mobile money statement reconciliation - admin uploads the
--      provider's own settlement statement and it is matched against
--      what was recorded, instead of trusting a typed-in reference alone.
--   2) Arrears support - no new table; the admin already reads taxpayers,
--      transactions and e_filings, so "who hasn't paid this period" is
--      computed client-side. Nothing to migrate for this one.
--   3) Public transparency dashboard - a citizen-facing view of
--      aggregate totals only (no names, no personal data).
--   4) Notification outbox - every e-Filing status change queues a
--      message; a scheduled Edge Function (ussd-sms-gateway, deployed
--      separately) sends it once the council has its own SMS provider
--      account. The queue is useful on its own even before that.

/* ---------------------------------------------------------------------
   1) Mobile money statement reconciliation
   --------------------------------------------------------------------- */

create table public.momo_statement_imports (
  id uuid primary key,
  provider text not null check (provider in ('Orange Money','Africell Money')),
  file_name text not null default '',
  imported_by uuid references public.admins(user_id),
  line_count integer not null default 0,
  matched_count integer not null default 0,
  created_at timestamptz not null default now()
);

create table public.momo_statement_lines (
  id uuid primary key,
  import_id uuid not null references public.momo_statement_imports(id) on delete cascade,
  statement_date date,
  reference text not null,
  amount numeric(12,2) not null,
  match_status text not null default 'UNMATCHED' check (match_status in ('MATCHED','AMOUNT_MISMATCH','UNMATCHED')),
  matched_transaction_id uuid references public.transactions(id),
  matched_efiling_id uuid references public.e_filings(id),
  created_at timestamptz not null default now()
);

alter table public.momo_statement_imports enable row level security;
alter table public.momo_statement_lines enable row level security;

create policy "admins manage momo imports" on public.momo_statement_imports
  for all to authenticated
  using (exists (select 1 from public.admins a where a.user_id = auth.uid()))
  with check (exists (select 1 from public.admins a where a.user_id = auth.uid()));

create policy "admins manage momo lines" on public.momo_statement_lines
  for all to authenticated
  using (exists (select 1 from public.admins a where a.user_id = auth.uid()))
  with check (exists (select 1 from public.admins a where a.user_id = auth.uid()));

/* ---------------------------------------------------------------------
   3) Public transparency dashboard - aggregate-only, no personal data.
   --------------------------------------------------------------------- */

create or replace function public.public_revenue_overview()
returns table(
  month text,
  channel text,
  transaction_count bigint,
  total_amount numeric
)
language sql
security definer
set search_path = public
stable
as $$
  select
    to_char(date_trunc('month', t.created_at), 'YYYY-MM') as month,
    t.payment_method as channel,
    count(*) as transaction_count,
    sum(t.amount) as total_amount
  from public.transactions t
  where t.created_at >= date_trunc('month', now()) - interval '11 months'
  group by 1, 2
  order by 1 desc, 2;
$$;

revoke all on function public.public_revenue_overview() from public;
grant execute on function public.public_revenue_overview() to anon, authenticated;

create or replace function public.public_revenue_by_zone()
returns table(zone text, transaction_count bigint, total_amount numeric)
language sql
security definer
set search_path = public
stable
as $$
  select t.zone, count(*) as transaction_count, sum(t.amount) as total_amount
  from public.transactions t
  group by 1
  order by 3 desc;
$$;

revoke all on function public.public_revenue_by_zone() from public;
grant execute on function public.public_revenue_by_zone() to anon, authenticated;

/* ---------------------------------------------------------------------
   4) Notification outbox
   --------------------------------------------------------------------- */

create table public.notification_outbox (
  id uuid primary key,
  recipient_phone text not null default '',
  kind text not null check (kind in ('EFILING_CONFIRMED','EFILING_REJECTED')),
  message text not null,
  related_efiling_id uuid references public.e_filings(id),
  status text not null default 'PENDING' check (status in ('PENDING','SENT','FAILED','SKIPPED')),
  provider_response text not null default '',
  created_at timestamptz not null default now(),
  sent_at timestamptz
);

alter table public.notification_outbox enable row level security;

create policy "admins read notification outbox" on public.notification_outbox
  for select to authenticated
  using (exists (select 1 from public.admins a where a.user_id = auth.uid()));

-- Queues a message the moment an e-Filing leaves PENDING, so a message is
-- never missed even if the confirmation happened from a different screen
-- or a retried request.
create or replace function public.queue_efiling_status_notification()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.status = old.status then
    return new;
  end if;
  if new.status = 'CONFIRMED' then
    insert into public.notification_outbox (id, recipient_phone, kind, message, related_efiling_id)
    values (
      gen_random_uuid(), coalesce(new.filer_phone, ''), 'EFILING_CONFIRMED',
      'SmartMunicipal: your ' || new.levy || ' filing for ' || new.business || ' (' || new.period || '), Le ' ||
        to_char(new.declared_amount, 'FM999,999,999') || ', has been CONFIRMED by Freetown City Council. Thank you.',
      new.id
    );
  elsif new.status = 'REJECTED' then
    insert into public.notification_outbox (id, recipient_phone, kind, message, related_efiling_id)
    values (
      gen_random_uuid(), coalesce(new.filer_phone, ''), 'EFILING_REJECTED',
      'SmartMunicipal: your ' || new.levy || ' filing for ' || new.business || ' (' || new.period ||
        ') could not be confirmed. Reason: ' || coalesce(nullif(new.review_notes, ''), 'please contact the council.'),
      new.id
    );
  end if;
  return new;
end;
$$;

create trigger efiling_status_notification
  after update on public.e_filings
  for each row execute function public.queue_efiling_status_notification();

-- This is a trigger function only; it must never be callable directly as an RPC.
revoke all on function public.queue_efiling_status_notification() from public, anon, authenticated;
