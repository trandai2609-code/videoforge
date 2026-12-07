-- VideoForge — reference schema (PostgreSQL 16)
-- Will produce the first migration in phase V0. Each module owns one schema.
-- Conventions (same as AutoCreator): uuid PK, timestamptz (UTC), text + CHECK instead of enum types,
-- updated_at maintained by trigger, soft state via status columns (no hard delete of business rows).

BEGIN;

-- =====================================================================
-- core
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS core;

CREATE OR REPLACE FUNCTION core.touch_updated_at() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END $$;

-- Transactional outbox (same design as AutoCreator's @autocreator/db outbox).
CREATE TABLE core.outbox (
  id             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  event_name     text NOT NULL,
  event_version  smallint NOT NULL DEFAULT 1,
  payload        jsonb NOT NULL,
  correlation_id text NOT NULL,
  occurred_at    timestamptz NOT NULL DEFAULT now(),
  status         text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'dispatched', 'dead')),
  attempts       int NOT NULL DEFAULT 0,
  last_error     text,
  dispatched_at  timestamptz
);
CREATE INDEX outbox_pending_idx ON core.outbox (id) WHERE status = 'pending';

-- =====================================================================
-- identity: people who log into the studio UI (owner, operator)
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS identity;

CREATE TABLE identity.users (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  email       text NOT NULL UNIQUE,
  name        text NOT NULL,
  role        text NOT NULL CHECK (role IN ('owner', 'operator')),   -- operator: handle shots, no catalog/budget changes
  is_active   boolean NOT NULL DEFAULT true,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now()
);
CREATE TRIGGER users_touch BEFORE UPDATE ON identity.users FOR EACH ROW EXECUTE FUNCTION core.touch_updated_at();

-- =====================================================================
-- clients: apps allowed to call the API (AutoCreator is the first)
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS clients;

CREATE TABLE clients.clients (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  slug               text NOT NULL UNIQUE CHECK (slug ~ '^[a-z0-9-]{3,40}$'),   -- X-VF-Client
  name               text NOT NULL,
  status             text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'suspended')),
  webhook_url        text NOT NULL CHECK (webhook_url ~ '^https://' OR webhook_url ~ '^http://(localhost|127\.0\.0\.1)(:[0-9]+)?/'),
  max_concurrent_jobs smallint NOT NULL DEFAULT 3 CHECK (max_concurrent_jobs BETWEEN 1 AND 50),
  requests_per_minute int NOT NULL DEFAULT 120 CHECK (requests_per_minute > 0),
  blocked_terms      text[] NOT NULL DEFAULT '{}',          -- client-wide additions to the global list
  created_by         uuid NOT NULL REFERENCES identity.users(id),
  created_at         timestamptz NOT NULL DEFAULT now(),
  updated_at         timestamptz NOT NULL DEFAULT now()
);
CREATE TRIGGER clients_touch BEFORE UPDATE ON clients.clients FOR EACH ROW EXECUTE FUNCTION core.touch_updated_at();

-- HMAC secrets, sealed with the token vault (AES-256-GCM envelope). Two may be active during rotation.
CREATE TABLE clients.client_secrets (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  client_id     uuid NOT NULL REFERENCES clients.clients(id),
  purpose       text NOT NULL CHECK (purpose IN ('api', 'webhook')),
  sealed_secret bytea NOT NULL,
  dek_sealed    bytea NOT NULL,
  kek_version   smallint NOT NULL,
  hint          text NOT NULL,                              -- last 4 characters, for the UI
  status        text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'retired')),
  created_at    timestamptz NOT NULL DEFAULT now(),
  retired_at    timestamptz,
  CHECK ((status = 'retired') = (retired_at IS NOT NULL))
);
-- at most two active secrets per client and purpose (checked by the rotate use case)
CREATE INDEX client_secrets_active_idx ON clients.client_secrets (client_id, purpose) WHERE status = 'active';

-- Idempotency-Key store for every POST (same key + same body hash → same response).
CREATE TABLE clients.idempotency_keys (
  client_id     uuid NOT NULL REFERENCES clients.clients(id),
  key           text NOT NULL CHECK (length(key) BETWEEN 8 AND 200),
  method        text NOT NULL,
  path          text NOT NULL,
  body_sha256   text NOT NULL CHECK (body_sha256 ~ '^[0-9a-f]{64}$'),
  status_code   smallint,
  response      jsonb,
  created_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (client_id, key)
);

-- Monthly spend limit per client (media + Claude), in USD.
CREATE TABLE clients.budgets (
  client_id     uuid NOT NULL REFERENCES clients.clients(id),
  month         date NOT NULL CHECK (extract(day FROM month) = 1),
  limit_usd     numeric(10,2) NOT NULL CHECK (limit_usd >= 0),
  spent_usd     numeric(12,4) NOT NULL DEFAULT 0 CHECK (spent_usd >= 0),
  PRIMARY KEY (client_id, month)
);

-- =====================================================================
-- catalog: the model menu (data, not code) and voices
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS catalog;

CREATE TABLE catalog.media_models (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  kind               text NOT NULL CHECK (kind IN ('video', 'image', 'tts', 'avatar', 'music')),
  adapter            text NOT NULL,                    -- registry key in packages/integrations/media
  model_ref          text NOT NULL,                    -- provider's model id
  display_name       text NOT NULL,
  description        text NOT NULL DEFAULT '',
  capabilities       jsonb NOT NULL,                   -- MediaCapabilities (Zod-validated)
  pricing            jsonb NOT NULL,                   -- MediaPricing {unit, usdPerUnit}
  default_params     jsonb NOT NULL DEFAULT '{}',
  commercial_use     boolean NOT NULL DEFAULT false,   -- terms allow monetized use on our plan (CR-12)
  license_terms      text NOT NULL DEFAULT '',         -- copied to assets.license_terms
  terms_url          text,
  terms_snapshot_key text,                             -- capture of the terms when enabled (CR-12, CR-34)
  prompt_guide       text,                             -- prompts/adapt/<adapter>.md version
  enabled            boolean NOT NULL DEFAULT false,
  pricing_checked_at timestamptz,
  created_at         timestamptz NOT NULL DEFAULT now(),
  updated_at         timestamptz NOT NULL DEFAULT now(),
  UNIQUE (adapter, model_ref),
  CHECK (NOT enabled OR (commercial_use AND terms_snapshot_key IS NOT NULL))
);
CREATE INDEX media_models_menu_idx ON catalog.media_models (kind) WHERE enabled;
CREATE TRIGGER media_models_touch BEFORE UPDATE ON catalog.media_models FOR EACH ROW EXECUTE FUNCTION core.touch_updated_at();

-- Voices a client may use (CR-13): provider stock voices, or the client owner's own cloned voice with consent.
CREATE TABLE catalog.voices (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  client_id          uuid NOT NULL REFERENCES clients.clients(id),
  media_model_id     uuid NOT NULL REFERENCES catalog.media_models(id),
  voice_ref          text NOT NULL,                    -- provider voice id
  display_name       text NOT NULL,
  origin             text NOT NULL CHECK (origin IN ('provider_stock', 'owner_clone')),
  consent_proof_key  text,                             -- signed consent of the person whose voice it is
  enabled            boolean NOT NULL DEFAULT true,
  created_at         timestamptz NOT NULL DEFAULT now(),
  UNIQUE (client_id, media_model_id, voice_ref),
  CHECK (origin <> 'owner_clone' OR consent_proof_key IS NOT NULL)
);

-- Render templates (Remotion compositions). Code lives in apps/renderer/templates/<id>; this is the registry.
CREATE TABLE catalog.templates (
  id            text NOT NULL,
  version       text NOT NULL,
  display_name  text NOT NULL,
  variants      text[] NOT NULL CHECK (variants <@ ARRAY['long_16x9', 'short_9x16']::text[] AND cardinality(variants) > 0),
  preview_key   text,
  licenses_ok   boolean NOT NULL DEFAULT false,           -- CI verified templates/LICENSES.md (CR-24)
  enabled       boolean NOT NULL DEFAULT false,
  created_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (id, version),
  CHECK (NOT enabled OR licenses_ok)
);

-- =====================================================================
-- assets: every file with its rights record (docs/06-security-rights.md)
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS assets;

CREATE TABLE assets.assets (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  client_id          uuid NOT NULL REFERENCES clients.clients(id),
  kind               text NOT NULL CHECK (kind IN ('voice', 'image', 'clip', 'music', 'sfx', 'font', 'subtitle', 'video', 'thumbnail', 'screen_recording', 'license_proof')),
  storage_key        text NOT NULL UNIQUE,
  mime_type          text NOT NULL,
  bytes              bigint NOT NULL CHECK (bytes >= 0),
  duration_ms        int,
  width              int,
  height             int,
  checksum_sha256    text NOT NULL CHECK (checksum_sha256 ~ '^[0-9a-f]{64}$'),
  provider           text,                             -- 'upload', 'fal', 'elevenlabs', 'remotion', 'template'
  media_model_id     uuid REFERENCES catalog.media_models(id),
  rights_type        text NOT NULL CHECK (rights_type IN ('ai_generated', 'owner_created', 'stock_licensed', 'music_licensed',
                                                          'platform_library', 'cc0', 'public_domain', 'cc_by', 'rendered', 'proof')),
  license_source_url text,
  license_proof_asset_id uuid REFERENCES assets.assets(id),
  license_terms      text,
  attribution_text   text,
  license_platform   text CHECK (license_platform IN ('youtube', 'tiktok', 'facebook')),
  license_territories text[],
  license_expires_at timestamptz,
  declared_by        text,                             -- client-side person who declared the rights (uploads)
  rights_status      text NOT NULL DEFAULT 'ok' CHECK (rights_status IN ('ok', 'disputed', 'revoked')),
  dispute_ref        text,                             -- client's incident reference
  rights_note        text,
  created_at         timestamptz NOT NULL DEFAULT now(),
  CHECK (rights_type <> 'ai_generated' OR media_model_id IS NOT NULL),                                          -- CR-12
  CHECK (rights_type NOT IN ('stock_licensed', 'music_licensed', 'cc0', 'public_domain', 'cc_by')
         OR (license_source_url IS NOT NULL AND license_proof_asset_id IS NOT NULL)),                          -- CR-21
  CHECK (rights_type <> 'cc_by' OR attribution_text IS NOT NULL),                                              -- CR-22
  CHECK (rights_type <> 'platform_library' OR license_platform IS NOT NULL),
  CHECK (rights_type <> 'owner_created' OR declared_by IS NOT NULL),
  CHECK (rights_type <> 'rendered' OR kind IN ('video', 'thumbnail', 'subtitle')),
  CHECK ((rights_type = 'proof') = (kind = 'license_proof')),
  CHECK (rights_status = 'ok' OR dispute_ref IS NOT NULL)
);
CREATE INDEX assets_disputed_idx ON assets.assets (id) WHERE rights_status <> 'ok';

-- POST /v1/uploads: signed upload slot, becomes an asset after the file is verified.
CREATE TABLE assets.uploads (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  client_id       uuid NOT NULL REFERENCES clients.clients(id),
  kind            text NOT NULL,
  mime_type       text NOT NULL,
  bytes           bigint NOT NULL CHECK (bytes > 0 AND bytes <= 2147483648),
  sha256          text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
  rights          jsonb NOT NULL,                     -- declaration from the request (validated by Zod + CR-20..22)
  storage_key     text NOT NULL UNIQUE,
  status          text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'verified', 'rejected', 'expired')),
  asset_id        uuid REFERENCES assets.assets(id),
  expires_at      timestamptz NOT NULL,
  created_at      timestamptz NOT NULL DEFAULT now(),
  CHECK ((status = 'verified') = (asset_id IS NOT NULL))
);

-- =====================================================================
-- jobs: one RenderSpec → deliverables
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS jobs;

CREATE TABLE jobs.jobs (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  client_id           uuid NOT NULL REFERENCES clients.clients(id),
  client_job_ref      text NOT NULL,                  -- externalRef.clientJobRef
  external_ref        jsonb NOT NULL,                 -- echoed back in every webhook
  revision            smallint NOT NULL DEFAULT 0 CHECK (revision >= 0),
  parent_job_id       uuid REFERENCES jobs.jobs(id),
  revision_notes      jsonb,
  spec_version        text NOT NULL DEFAULT '1',
  spec                jsonb NOT NULL,                 -- RenderSpec as received (immutable)
  status              text NOT NULL DEFAULT 'accepted'
                      CHECK (status IN ('accepted', 'selecting_models', 'references', 'voicing', 'generating', 'qa',
                                        'needs_attention', 'rendering', 'packaging', 'completed', 'failed', 'cancelled')),
  estimated_cost_usd  numeric(10,4) NOT NULL DEFAULT 0,
  cost_cap_usd        numeric(10,2) NOT NULL CHECK (cost_cap_usd >= 0),
  actual_cost_usd     numeric(10,4) NOT NULL DEFAULT 0 CHECK (actual_cost_usd >= 0),
  event_seq           int NOT NULL DEFAULT 0,          -- last webhook seq emitted for this job
  ai_generated        boolean NOT NULL DEFAULT false,
  error_code          text,
  error               text,
  started_at          timestamptz,
  finished_at         timestamptz,
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now(),
  UNIQUE (client_id, client_job_ref),
  CHECK ((revision = 0) = (parent_job_id IS NULL)),
  CHECK (status NOT IN ('completed', 'failed', 'cancelled') OR finished_at IS NOT NULL)
);
CREATE INDEX jobs_active_idx ON jobs.jobs (client_id) WHERE status NOT IN ('completed', 'failed', 'cancelled');
CREATE TRIGGER jobs_touch BEFORE UPDATE ON jobs.jobs FOR EACH ROW EXECUTE FUNCTION core.touch_updated_at();

-- One row per spec shot (sections[].shots[]). A revision copies accepted shots that were not mentioned in notes.
CREATE TABLE jobs.shots (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  job_id             uuid NOT NULL REFERENCES jobs.jobs(id),
  section_ref        text NOT NULL,
  shot_ref           text NOT NULL,
  seq                smallint NOT NULL,
  kind               text NOT NULL CHECK (kind IN ('ai_video', 'ai_image', 'avatar', 'owner_upload', 'text_card')),
  description        text NOT NULL,                  -- approved by the client, model-agnostic
  duration_ms        int NOT NULL CHECK (duration_ms > 0),
  continuity_group   text,
  media_model_id     uuid REFERENCES catalog.media_models(id),
  selection_reason   text,                           -- Claude's reason in auto mode
  revision_note      text,                           -- note that forced a regeneration in this revision
  status             text NOT NULL DEFAULT 'pending'
                     CHECK (status IN ('pending', 'generating', 'qa', 'accepted', 'needs_attention', 'skipped')),
  regenerations      smallint NOT NULL DEFAULT 0 CHECK (regenerations >= 0),
  accepted_asset_id  uuid REFERENCES assets.assets(id),
  accepted_by        text CHECK (accepted_by IN ('qa', 'user', 'carried_over')),
  attention_reason   text,
  updated_at         timestamptz NOT NULL DEFAULT now(),
  UNIQUE (job_id, shot_ref),
  CHECK ((status = 'accepted') = (accepted_asset_id IS NOT NULL)),
  CHECK (status <> 'accepted' OR accepted_by IS NOT NULL)
);
CREATE INDEX shots_attention_idx ON jobs.shots (job_id) WHERE status = 'needs_attention';
CREATE TRIGGER shots_touch BEFORE UPDATE ON jobs.shots FOR EACH ROW EXECUTE FUNCTION core.touch_updated_at();

-- Every paid call to a media model (and Claude QA cost rows). Also the cost ledger.
CREATE TABLE jobs.generation_jobs (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  job_id             uuid NOT NULL REFERENCES jobs.jobs(id),
  shot_id            uuid REFERENCES jobs.shots(id),
  purpose            text NOT NULL CHECK (purpose IN ('shot', 'voice', 'reference', 'thumbnail', 'music')),
  attempt            smallint NOT NULL DEFAULT 1 CHECK (attempt >= 1),
  media_model_id     uuid NOT NULL REFERENCES catalog.media_models(id),
  adapter            text NOT NULL,
  model_ref          text NOT NULL,
  adapted_prompt     text NOT NULL,
  prompt_version     text,
  params             jsonb NOT NULL DEFAULT '{}',
  idempotency_key    text NOT NULL UNIQUE,
  external_job_id    text,
  status             text NOT NULL DEFAULT 'queued'
                     CHECK (status IN ('queued', 'submitted', 'running', 'succeeded', 'failed', 'cancelled')),
  estimated_cost_usd numeric(10,4) NOT NULL DEFAULT 0,
  cost_usd           numeric(10,4),
  output_asset_id    uuid REFERENCES assets.assets(id),
  qa                 jsonb,                          -- {score, matchesDescription, issues[]}
  error_kind         text CHECK (error_kind IN ('content_policy', 'rate_limited', 'quota_exhausted', 'transient', 'invalid_request', 'timeout')),
  error              text,
  correlation_id     text NOT NULL,
  submitted_at       timestamptz,
  finished_at        timestamptz,
  created_at         timestamptz NOT NULL DEFAULT now(),
  UNIQUE NULLS NOT DISTINCT (job_id, shot_id, purpose, attempt),
  CHECK ((purpose = 'shot') = (shot_id IS NOT NULL)),
  CHECK (status <> 'succeeded' OR output_asset_id IS NOT NULL)
);
CREATE INDEX generation_jobs_inflight_idx ON jobs.generation_jobs (adapter, submitted_at) WHERE status IN ('submitted', 'running');
CREATE UNIQUE INDEX generation_jobs_external_idx ON jobs.generation_jobs (adapter, external_job_id) WHERE external_job_id IS NOT NULL;

-- Claude calls (model_select, prompt_adapt, qa) — cost counted in the job and client budget.
CREATE TABLE jobs.ai_calls (
  id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  job_id          uuid REFERENCES jobs.jobs(id),
  purpose         text NOT NULL CHECK (purpose IN ('model_select', 'prompt_adapt', 'qa', 'revision_adapt', 'blocked_term_classify')),
  model           text NOT NULL,
  prompt_version  text NOT NULL,
  input_tokens    int NOT NULL, output_tokens int NOT NULL,
  cache_read_tokens int NOT NULL DEFAULT 0, cache_write_tokens int NOT NULL DEFAULT 0,
  cost_usd        numeric(10,6) NOT NULL,
  stop_reason     text,
  correlation_id  text NOT NULL,
  created_at      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ai_calls_job_idx ON jobs.ai_calls (job_id);

-- Output files of a job (one per variant kind × seq).
CREATE TABLE jobs.deliverables (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  job_id             uuid NOT NULL REFERENCES jobs.jobs(id),
  kind               text NOT NULL CHECK (kind IN ('long_16x9', 'short_9x16')),
  seq                smallint NOT NULL DEFAULT 1,
  status             text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'rendering', 'rendered', 'failed', 'expired')),
  video_asset_id     uuid REFERENCES assets.assets(id),
  thumbnail_asset_id uuid REFERENCES assets.assets(id),
  subtitle_asset_id  uuid REFERENCES assets.assets(id),
  timeline           jsonb,                          -- {sections:[{ref,startMs,endMs}], shots:[{ref,sectionRef,startMs,endMs}]}
  expires_at         timestamptz,                    -- files deleted after this (rights records stay)
  UNIQUE (job_id, kind, seq),
  CHECK (status <> 'rendered' OR (video_asset_id IS NOT NULL AND thumbnail_asset_id IS NOT NULL AND timeline IS NOT NULL))
);

-- Which assets a deliverable is made of (rights manifest sent to the client; disputes look it up).
CREATE TABLE jobs.deliverable_sources (
  deliverable_id  uuid NOT NULL REFERENCES jobs.deliverables(id),
  asset_id        uuid NOT NULL REFERENCES assets.assets(id),
  role            text NOT NULL CHECK (role IN ('shot', 'voice', 'music', 'sfx', 'font', 'thumbnail', 'subtitle', 'other')),
  PRIMARY KEY (deliverable_id, asset_id)
);
CREATE INDEX deliverable_sources_asset_idx ON jobs.deliverable_sources (asset_id);

CREATE TABLE jobs.render_jobs (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  deliverable_id   uuid NOT NULL REFERENCES jobs.deliverables(id),
  template_id      text NOT NULL,
  template_version text NOT NULL,
  props            jsonb NOT NULL,
  status           text NOT NULL DEFAULT 'queued' CHECK (status IN ('queued', 'running', 'succeeded', 'failed')),
  attempts         int NOT NULL DEFAULT 0,
  started_at       timestamptz,
  finished_at      timestamptz,
  error            text,
  FOREIGN KEY (template_id, template_version) REFERENCES catalog.templates(id, version)
);

-- =====================================================================
-- delivery: outgoing signed webhooks to clients
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS delivery;

CREATE TABLE delivery.webhook_deliveries (
  event_id        uuid PRIMARY KEY DEFAULT gen_random_uuid(),   -- X-VF-Event-Id
  client_id       uuid NOT NULL REFERENCES clients.clients(id),
  job_id          uuid REFERENCES jobs.jobs(id),
  event_type      text NOT NULL,
  seq             int,
  payload         jsonb NOT NULL,
  status          text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'delivered', 'dead')),
  attempts        int NOT NULL DEFAULT 0,
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  last_status     smallint,
  last_error      text,
  created_at      timestamptz NOT NULL DEFAULT now(),
  delivered_at    timestamptz,
  UNIQUE (job_id, seq),
  CHECK ((status = 'delivered') = (delivered_at IS NOT NULL))
);
CREATE INDEX webhook_deliveries_due_idx ON delivery.webhook_deliveries (next_attempt_at) WHERE status = 'pending';

-- =====================================================================
-- audit (append-only)
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS audit;

CREATE TABLE audit.audit_log (
  id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  at              timestamptz NOT NULL DEFAULT now(),
  actor_type      text NOT NULL CHECK (actor_type IN ('user', 'client', 'system', 'ai')),
  actor_id        text NOT NULL,
  action          text NOT NULL,
  client_id       uuid,
  job_id          uuid,
  subject         jsonb,
  outcome         text NOT NULL CHECK (outcome IN ('success', 'denied', 'failure')),
  details         jsonb NOT NULL DEFAULT '{}',
  correlation_id  text
);
CREATE INDEX audit_job_idx ON audit.audit_log (job_id, at DESC);

CREATE OR REPLACE FUNCTION audit.forbid_mutation() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'audit.audit_log is append-only';
END $$;
CREATE TRIGGER audit_no_update BEFORE UPDATE OR DELETE ON audit.audit_log FOR EACH ROW EXECUTE FUNCTION audit.forbid_mutation();
CREATE TRIGGER audit_no_truncate BEFORE TRUNCATE ON audit.audit_log FOR EACH STATEMENT EXECUTE FUNCTION audit.forbid_mutation();

COMMIT;
