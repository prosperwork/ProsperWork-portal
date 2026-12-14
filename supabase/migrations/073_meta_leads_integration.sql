-- ============================================================================
-- Migration 073: Meta Lead Ads Direct Integration
-- Tables, constraints, and indexes for Meta Facebook & Instagram Lead Ads
-- ============================================================================

-- 1. pw_meta_forms: Stores leadgen forms associated with the connected Facebook Page
CREATE TABLE IF NOT EXISTS public.pw_meta_forms (
  id TEXT PRIMARY KEY,                           -- Meta Form ID (e.g., "123456789012345")
  page_id TEXT NOT NULL,                         -- Meta Facebook Page ID
  name TEXT NOT NULL,                            -- Name of the form as configured in Meta Ads Manager
  status TEXT NOT NULL DEFAULT 'ACTIVE',         -- Form status: ACTIVE, ARCHIVED, DELETED, PAUSED
  locale TEXT,                                   -- Form locale (e.g., "en_US")
  questions JSONB NOT NULL DEFAULT '[]'::jsonb,  -- Array of question field definitions from Meta
  leads_count INTEGER NOT NULL DEFAULT 0,        -- Total leads received from this form
  last_synced_at TIMESTAMPTZ,                    -- Last timestamp when existing leads were synced
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Index for page lookups
CREATE INDEX IF NOT EXISTS idx_pw_meta_forms_page_id ON public.pw_meta_forms(page_id);

-- 2. Ensure pw_leads has Meta tracking columns and unique constraint
ALTER TABLE public.pw_leads
  ADD COLUMN IF NOT EXISTS meta_lead_id TEXT,
  ADD COLUMN IF NOT EXISTS meta_form_id TEXT,
  ADD COLUMN IF NOT EXISTS platform TEXT DEFAULT 'manual';

-- Unique partial index on pw_leads for meta_lead_id to prevent any duplicate lead generation
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'pw_leads_meta_lead_id_key'
  ) THEN
    ALTER TABLE public.pw_leads ADD CONSTRAINT pw_leads_meta_lead_id_key UNIQUE (meta_lead_id);
  END IF;
END $$;
CREATE INDEX IF NOT EXISTS idx_pw_leads_meta_lead_id ON public.pw_leads(meta_lead_id);

-- 3. pw_meta_leads: Stores complete raw lead submissions and full custom form questions
CREATE TABLE IF NOT EXISTS public.pw_meta_leads (
  id TEXT PRIMARY KEY,                           -- Meta leadgen_id (e.g., "987654321098765")
  form_id TEXT NOT NULL,                         -- Form ID
  form_name TEXT,                                -- Cached form name
  page_id TEXT NOT NULL,                         -- Facebook Page ID
  ad_id TEXT,                                    -- Ad ID
  ad_name TEXT,                                  -- Ad Name
  adset_id TEXT,                                 -- Ad Set ID
  adset_name TEXT,                               -- Ad Set Name
  campaign_id TEXT,                              -- Campaign ID
  campaign_name TEXT,                            -- Campaign Name
  platform TEXT NOT NULL DEFAULT 'fb',           -- "fb" (Facebook) or "ig" (Instagram)
  field_data JSONB NOT NULL DEFAULT '[]'::jsonb, -- Raw field_data array from Meta Graph API
  answers JSONB NOT NULL DEFAULT '{}'::jsonb,    -- Key-value mapped questions and user answers
  lead_id TEXT REFERENCES public.pw_leads(id) ON DELETE SET NULL, -- Linked lead in pw_leads
  sync_source TEXT NOT NULL DEFAULT 'webhook',   -- "webhook" or "manual"
  raw_payload JSONB,                             -- Full raw JSON payload from Meta Graph API
  created_time TIMESTAMPTZ NOT NULL,             -- Meta's created_time timestamp
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Indexes for fast querying
CREATE INDEX IF NOT EXISTS idx_pw_meta_leads_form_id ON public.pw_meta_leads(form_id);
CREATE INDEX IF NOT EXISTS idx_pw_meta_leads_created_time ON public.pw_meta_leads(created_time DESC);
CREATE INDEX IF NOT EXISTS idx_pw_meta_leads_platform ON public.pw_meta_leads(platform);
CREATE INDEX IF NOT EXISTS idx_pw_meta_leads_lead_id ON public.pw_meta_leads(lead_id);

-- 4. pw_meta_sync_logs: Records manual sync and webhook sync batches for administrator audit
CREATE TABLE IF NOT EXISTS public.pw_meta_sync_logs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  sync_type TEXT NOT NULL,                       -- "webhook" | "manual" | "form_discovery"
  form_id TEXT,
  leads_found INTEGER NOT NULL DEFAULT 0,
  leads_inserted INTEGER NOT NULL DEFAULT 0,
  leads_skipped INTEGER NOT NULL DEFAULT 0,
  status TEXT NOT NULL DEFAULT 'success',        -- "success" | "partial" | "failed"
  error_message TEXT,
  actor_id UUID REFERENCES public.pw_profiles(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_pw_meta_sync_logs_created_at ON public.pw_meta_sync_logs(created_at DESC);

-- Enable RLS and grant service role / authenticated access
ALTER TABLE public.pw_meta_forms ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.pw_meta_leads ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.pw_meta_sync_logs ENABLE ROW LEVEL SECURITY;

-- Allow active staff with workspace.leads or operations.view to view meta forms and leads
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies WHERE tablename = 'pw_meta_forms' AND policyname = 'staff_read_meta_forms'
  ) THEN
    CREATE POLICY staff_read_meta_forms ON public.pw_meta_forms
      FOR SELECT TO authenticated
      USING (
        public.pw_active() AND (
          public.pw_role() IN ('super_admin', 'owner', 'admin', 'general_manager', 'sales_marketing')
          OR public.pw_has_permission('workspace.leads')
          OR public.pw_has_permission('operations.view')
        )
      );
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_policies WHERE tablename = 'pw_meta_leads' AND policyname = 'staff_read_meta_leads'
  ) THEN
    CREATE POLICY staff_read_meta_leads ON public.pw_meta_leads
      FOR SELECT TO authenticated
      USING (
        public.pw_active() AND (
          public.pw_role() IN ('super_admin', 'owner', 'admin', 'general_manager', 'sales_marketing')
          OR public.pw_has_permission('workspace.leads')
          OR public.pw_has_permission('operations.view')
        )
      );
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_policies WHERE tablename = 'pw_meta_sync_logs' AND policyname = 'staff_read_meta_sync_logs'
  ) THEN
    CREATE POLICY staff_read_meta_sync_logs ON public.pw_meta_sync_logs
      FOR SELECT TO authenticated
      USING (
        public.pw_active() AND (
          public.pw_role() IN ('super_admin', 'owner', 'admin')
          OR public.pw_has_permission('workspace.leads')
        )
      );
  END IF;
END $$;

-- Service role bypasses RLS automatically in Supabase

-- 6. Update pw_lead_clock_guard to preserve historical arrival timestamps (e.g. Meta Lead Ads created_time)
CREATE OR REPLACE FUNCTION public.pw_lead_clock_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if TG_OP='UPDATE' and (new.trial_student_id,new.trial_lesson_id,new.trial_verified_at,new.converted_at,new.referral_parent_id) is distinct from(old.trial_student_id,old.trial_lesson_id,old.trial_verified_at,old.converted_at,old.referral_parent_id) and coalesce(current_setting('pw.sales_workflow',true),'')<>'on' then raise exception 'Pipeline records are server controlled' using errcode='42501';end if;
 if TG_OP='INSERT' and(new.trial_student_id is not null or new.trial_lesson_id is not null or new.trial_verified_at is not null or new.converted_at is not null or new.referral_parent_id is not null) and coalesce(current_setting('pw.sales_workflow',true),'')<>'on' then raise exception 'Pipeline records are server controlled' using errcode='42501';end if;
 if TG_OP='INSERT' then
   if new.payload ? 'arrivedAt' and new.payload->>'arrivedAt' is not null and trim(new.payload->>'arrivedAt') <> '' then
     -- preserve historical lead submission timestamp (e.g. from Meta Lead Ads)
     null;
   else
     new.payload:=new.payload||jsonb_build_object('arrivedAt',now());
   end if;
   new.payload:=new.payload-'firstResponseAt';
 else
  new.payload:=new.payload||jsonb_build_object('arrivedAt',coalesce(new.payload->>'arrivedAt', old.payload->>'arrivedAt'));
  new.payload:=new.payload-'firstResponseAt';
  if old.payload ? 'firstResponseAt' then new.payload:=new.payload||jsonb_build_object('firstResponseAt',old.payload->>'firstResponseAt');
  elsif (public.pw_role() in ('super_admin', 'owner') or public.pw_has_permission('workspace.leads') or public.pw_has_permission('workspace.communications')) and new.payload->>'status' in('contacted','callback') and old.payload->>'status'='new' then new.payload:=new.payload||jsonb_build_object('firstResponseAt',clock_timestamp());end if;
 end if;
 if new.payload->>'status'='converted' and new.converted_at is null and(TG_OP='INSERT' or old.payload->>'status'<>'converted') then raise exception 'Use verified permanent conversion, not a status shortcut' using errcode='23514';end if;
 return new;
end $function$;

GRANT ALL ON public.pw_meta_forms TO postgres, service_role;
GRANT ALL ON public.pw_meta_leads TO postgres, service_role;
GRANT ALL ON public.pw_meta_sync_logs TO postgres, service_role;
GRANT SELECT ON public.pw_meta_forms TO authenticated;
GRANT SELECT ON public.pw_meta_leads TO authenticated;
GRANT SELECT ON public.pw_meta_sync_logs TO authenticated;
