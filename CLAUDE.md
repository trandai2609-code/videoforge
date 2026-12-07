# VideoForge

Automated video studio service. Clients (first: AutoCreator in `../AutoCreator`) send an approved `RenderSpec`; VideoForge generates voice, shots and images with media models, runs Claude QA, renders with Remotion and returns deliverables plus a rights manifest through signed webhooks. **Python 3.12** like AutoCreator (its ADR-0005); only the Remotion renderer is a small Node container. Docs are Vietnamese with English technical terms; read `docs/02-architecture.md` and `docs/03-api-contract.md` before changing structure.

## Non-negotiable rules
- **Never judge or change content.** The client approved the spec. `prompt-adapt` and `revision_adapt` may only rephrase a shot description for a model; they must not add characters, objects, brands, actions or text. Store every final prompt in `generation_jobs.adapted_prompt`.
- **Every paid call** (media provider or Claude) goes through `budget.authorize(jobId, estimatedUsd)` first: client monthly budget, job `costCapUsd`, regeneration limit, model still enabled. Every provider call has an `idempotency_key`; one row per `(job_id, shot_id, purpose, attempt)`.
- **API contract v1 is the only boundary with clients.** Types live in `src/videoforge_contract` (Pydantic, published as the `videoforge_contract` package; JSON wire format is camelCase via aliases); never redefine them elsewhere. Only additive, optional changes inside `/v1`. Every `POST` requires `Idempotency-Key`. Filter every query by the `client_id` from the verified signature, never from the body.
- **Webhooks out** are written to `delivery.webhook_deliveries` in the same transaction as the state change, signed with the client's webhook secret, with a per-job increasing `seq`. The webhook URL is registered per client, never taken from a request (no SSRF).
- **No arbitrary URLs in** (CR-01): no endpoint downloads media from a client-provided URL. Owner files arrive through `POST /v1/uploads` with a rights declaration.
- Secrets (client HMAC secrets, provider keys) are sealed with the token vault or kept in env; never logged, never returned.

## Copyright rules (see `docs/06-security-rights.md`)
- Check blocked terms (spec + client + global) on shot descriptions at intake **and** on final prompts (CR-10). QA flags `possible_ip` → `needs_attention` (CR-11, CR-25).
- Only models with `commercial_use` and a terms snapshot can be enabled (CR-12). Voices must belong to the client; cloned voices need consent proof (CR-13).
- Every asset has a valid rights record; NC/ND/SA cannot be stored (CR-20..22). Template fonts/music/SFX must be listed in `renderer/templates/LICENSES.md` (CR-24). Disputed assets are never reused (CR-33). Every `hard` rule has a test.

## Module boundaries
Same as AutoCreator, checked by a grimp test: `videoforge.apps` → `videoforge.modules` → `videoforge.shared`; `videoforge.integrations` only from a module's `infrastructure`; import other modules only as `videoforge.modules.<m>` (its `__init__.py`); one Postgres schema per module, no cross-module SQL joins in code; cross-module async via outbox events → procrastinate. `videoforge_contract` depends on nothing internal. The Node `renderer/` has no DB access and no business logic: it receives template props, writes an mp4 to storage and reports back.

## Claude usage
- All Claude calls through `videoforge.integrations.ai` (official `anthropic` SDK): purposes `model_select`, `prompt_adapt`, `qa` (vision, 3 frames per clip), `revision_adapt`, `blocked_term_classify`; default `claude-sonnet-5-5`, structured outputs via `output_config.format`, adaptive thinking, no `budget_tokens`, no assistant prefill. Cost logged to `jobs.ai_calls` and counted in the job's cost.

## Shared code
`videoforge/shared/*` is copied from `autocreator/shared/*` (AutoCreator P0, Python) in phase V0, tests included. A bug fixed in one copy must be fixed in the other.

## Status
Design only. Next: phase V0 (see `docs/07-roadmap.md`).
