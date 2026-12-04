-- Scaled-down municipal versions of e-tax filing, valuation and a single
-- consolidated revenue account, sized to Freetown City Council rather than
-- a national tax/customs authority:
--   1) e_filings       - ratepayers self-declare and pay a levy period online,
--                        instead of only being assessed on an in-person visit.
--   2) levy_rate_rules - a simple, transparent, rules-based way to look up the
--                        levy rate for a zone/category/size instead of an
--                        ad-hoc number (a local rate book, not an
--                        import/customs valuation system).
--   3) council_revenue_summary - one reconciled view across every channel
--                        (field cash, mobile money, self-filed) so the
--                        council has a single place that adds up to the
--                        true total collected, in the spirit of a treasury
--                        single account but scoped to the council's own
--                        revenue.
--
-- The taxpayer register was locked down to signed-in collectors and admins
-- only (see 20261019235300_taxpayers_read_signed_in_only.sql), so the public
-- e-filing screen below never reads the taxpayers table directly. It goes
-- through two narrow, SECURITY DEFINER lookup functions that hand back only
-- the few fields a ratepayer needs, never the full row.

/* ---------------------------------------------------------------------
   0) A pseudo-collector row to carry online self-filed payments through
      the existing ledger without changing its NOT NULL collector_id.
   --------------------------------------------------------------------- */
insert into public.collectors (id, name, active)
values ('ONLINE', 'Self-service e-Filing portal', true)
on conflict (id) do nothing;

/* ---------------------------------------------------------------------
   1) Local e-Filing
   --------------------------------------------------------------------- */

create table public.e_filings (
  id uuid primary key,
  taxpayer_id text not null references public.taxpayers(id),
  business text not null,
  zone text not null,
  levy text not null,
  period text not null, -- the levy period being declared, e.g. '2026-12'
  declared_amount numeric(12,2) not null check (declared_amount > 0),
  payment_method text not null check (payment_method in ('Cash','Orange Money','Africell Money')),
  reference text not null default '',
  filer_name text not null default '',
  filer_phone text not null default '',
  status text not null default 'PENDING' check (status in ('PENDING','CONFIRMED','REJECTED')),
  review_notes text not null default '',
  reviewed_by uuid references public.admins(user_id),
  reviewed_at timestamptz,
  transaction_id uuid references public.transactions(id),
  created_at timestamptz not null default now(),
  synced_at timestamptz not null default now()
);

-- A ratepayer cannot declare the same mobile-money receipt twice.
create unique index e_filings_momo_reference_key
  on public.e_filings (payment_method, reference)
  where reference <> '';

-- A taxpayer cannot file the same levy period twice while a filing is pending or confirmed.
create unique index e_filings_one_open_filing_per_period
  on public.e_filings (taxpayer_id, period)
  where status in ('PENDING', 'CONFIRMED');

alter table public.e_filings enable row level security;

-- A ratepayer files from their own phone, unauthenticated, same trust model
-- as a field collector's device inserting a transaction.
create policy "e_filings insert from public" on public.e_filings
  for insert to anon, authenticated with check (true);

-- Only admins browse the raw table (the review queue). A ratepayer checks
-- their own filings through efiling_list_by_taxpayer() below instead, which
-- never hands back anyone else's filer name, phone number or reference.
create policy "admins read e_filings" on public.e_filings
  for select to authenticated
  using (exists (select 1 from public.admins a where a.user_id = auth.uid()));

create policy "admins update e_filings" on public.e_filings
  for update to authenticated
  using (exists (select 1 from public.admins a where a.user_id = auth.uid()));

-- Minimal-disclosure taxpayer lookup for the public e-filing screen: only
-- the three fields needed to fill in a filing, never the owner, address,
-- stall or photo that the locked-down taxpayers table also holds.
create or replace function public.efiling_lookup_taxpayer(p_taxpayer_id text)
returns table(id text, business text, zone text, standard_rate numeric)
language sql
security definer
set search_path = public
stable
as $$
  select t.id, t.business, t.zone, t.standard_rate
  from public.taxpayers t
  where t.id = p_taxpayer_id;
$$;

revoke all on function public.efiling_lookup_taxpayer(text) from public;
grant execute on function public.efiling_lookup_taxpayer(text) to anon, authenticated;

-- Lets a ratepayer see the status of filings for their own taxpayer ID,
-- without exposing anyone else's filer name, phone or mobile money reference
-- (those stay admin-only, via the "admins read e_filings" policy above).
create or replace function public.efiling_list_by_taxpayer(p_taxpayer_id text)
returns table(
  id uuid, period text, levy text, declared_amount numeric,
  payment_method text, status text, review_notes text, created_at timestamptz
)
language sql
security definer
set search_path = public
stable
as $$
  select f.id, f.period, f.levy, f.declared_amount, f.payment_method, f.status, f.review_notes, f.created_at
  from public.e_filings f
  where f.taxpayer_id = p_taxpayer_id
  order by f.created_at desc
  limit 20;
$$;

revoke all on function public.efiling_list_by_taxpayer(text) from public;
grant execute on function public.efiling_list_by_taxpayer(text) to anon, authenticated;

/* ---------------------------------------------------------------------
   2) Local valuation (rate book)
   --------------------------------------------------------------------- */

create table public.levy_rate_rules (
  id uuid primary key,
  zone text not null,
  category text not null,       -- e.g. 'Market stall', 'Shop - retail', 'Warehouse'
  size_band text not null default 'Standard', -- e.g. 'Small', 'Standard', 'Large'
  base_rate numeric(12,2) not null check (base_rate >= 0),
  notes text not null default '',
  active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create unique index levy_rate_rules_unique_band
  on public.levy_rate_rules (zone, category, size_band)
  where active;

alter table public.levy_rate_rules enable row level security;

-- The rate book is public so a ratepayer filing online can see how their
-- levy was worked out (it carries no personal data, unlike the taxpayer
-- register, so this is safe to read without signing in).
create policy "levy rate rules readable" on public.levy_rate_rules
  for select to anon, authenticated using (active);

create policy "admins manage levy rate rules" on public.levy_rate_rules
  for all to authenticated
  using (exists (select 1 from public.admins a where a.user_id = auth.uid()))
  with check (exists (select 1 from public.admins a where a.user_id = auth.uid()));

/* ---------------------------------------------------------------------
   3) Consolidated council revenue account
   --------------------------------------------------------------------- */

-- One reconciled view of everything the council has actually collected,
-- channel by channel and day by day: field collections and confirmed
-- self-filings (which land in transactions with collector_id = 'ONLINE').
create view public.council_revenue_summary
with (security_invoker = true) as
select
  date_trunc('day', t.created_at) as day,
  t.payment_method as channel,
  (t.collector_id = 'ONLINE') as is_self_filed,
  count(*) as transaction_count,
  sum(t.amount) as total_amount
from public.transactions t
group by 1, 2, 3
order by 1 desc, 2;

grant select on public.council_revenue_summary to authenticated;
