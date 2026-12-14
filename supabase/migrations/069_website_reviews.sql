-- 069_website_reviews.sql
-- Public ratings & reviews for the ProsperWork Music Academy website,
-- moderated from the admin portal before publishing.

create table if not exists public.pw_website_reviews (
  id uuid primary key default gen_random_uuid(),
  reviewer_name text not null check (char_length(trim(reviewer_name)) between 2 and 80),
  reviewer_role text not null default 'Parent' check (char_length(trim(reviewer_role)) between 2 and 40),
  instrument text check (instrument is null or char_length(trim(instrument)) <= 60),
  location text check (location is null or char_length(trim(location)) <= 80),
  rating smallint not null check (rating between 1 and 5),
  title text check (title is null or char_length(trim(title)) <= 120),
  comment text not null check (char_length(trim(comment)) between 10 and 1200),
  status text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  is_featured boolean not null default false,
  is_verified boolean not null default false,
  source text not null default 'website' check (source in ('website', 'portal', 'admin')),
  submitted_by_user_id uuid references public.pw_profiles(id) on delete set null,
  reviewed_by uuid references public.pw_profiles(id) on delete set null,
  reviewed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists idx_pw_website_reviews_public
  on public.pw_website_reviews (status, is_featured desc, created_at desc);

create index if not exists idx_pw_website_reviews_created
  on public.pw_website_reviews (created_at desc);

alter table public.pw_website_reviews enable row level security;

drop policy if exists "pw_website_reviews_public_read_approved" on public.pw_website_reviews;
create policy "pw_website_reviews_public_read_approved"
  on public.pw_website_reviews
  for select
  using (status = 'approved');

create or replace function public.pw_touch_website_review_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

drop trigger if exists trg_pw_website_reviews_updated_at on public.pw_website_reviews;
create trigger trg_pw_website_reviews_updated_at
  before update on public.pw_website_reviews
  for each row
  execute function public.pw_touch_website_review_updated_at();
