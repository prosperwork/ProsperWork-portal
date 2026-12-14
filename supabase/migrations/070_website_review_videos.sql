-- 070_website_review_videos.sql
-- Adds optional video review support (private Storage bucket + columns).

alter table public.pw_website_reviews
  add column if not exists video_path text,
  add column if not exists video_mime_type text,
  add column if not exists video_size_bytes bigint;

-- Allow written comment to be optional when a video review is attached
alter table public.pw_website_reviews
  alter column comment set default '';

alter table public.pw_website_reviews
  drop constraint if exists pw_website_reviews_comment_check;

alter table public.pw_website_reviews
  drop constraint if exists pw_website_reviews_content_check;

alter table public.pw_website_reviews
  add constraint pw_website_reviews_content_check
  check (
    char_length(trim(coalesce(comment, ''))) <= 1200
    and (
      (video_path is not null and char_length(trim(video_path)) > 0)
      or char_length(trim(coalesce(comment, ''))) >= 10
    )
  );

-- Private bucket for uploaded review videos (max 50 MB, mp4 / webm / mov)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'pw-review-videos',
  'pw-review-videos',
  false,
  52428800,
  array['video/mp4', 'video/webm', 'video/quicktime']
)
on conflict (id) do update
set
  public = excluded.public,
  file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;
