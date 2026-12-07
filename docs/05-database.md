# 05 — Cơ sở dữ liệu (PostgreSQL 16)

DDL tham chiếu: [database/schema.sql](database/schema.sql). Ở phase V0 nó sẽ thành migration `0001_init.sql`, sau đó migration là nguồn sự thật (giống AutoCreator).

**DB riêng**, không dùng chung với AutoCreator. Quy ước giống AutoCreator: mỗi module một schema, `uuid` PK, `timestamptz`, `text` + `CHECK` thay cho enum, không xóa cứng dữ liệu nghiệp vụ, `audit` append-only.

## Quan hệ chính

```
clients.clients ──┬── client_secrets (niêm phong, ≤ 2 active mỗi loại)
                  ├── idempotency_keys
                  ├── budgets (theo tháng)
                  ├── catalog.voices ──► catalog.media_models (menu)
                  └── jobs.jobs (revision 0, 1, … qua parent_job_id)
                         ├── shots ── generation_jobs ──► media_models, assets (output)
                         ├── ai_calls (Claude)
                         ├── deliverables ── deliverable_sources ──► assets.assets (hồ sơ quyền)
                         │       └── render_jobs ──► catalog.templates
                         └── delivery.webhook_deliveries (seq)
```

## Bất biến ở DB

| Bất biến | Cơ chế |
|---|---|
| Một job cho mỗi yêu cầu của client | `UNIQUE (client_id, client_job_ref)` |
| Revision luôn có job cha, lần đầu thì không | `CHECK ((revision = 0) = (parent_job_id IS NULL))` |
| Không trả tiền hai lần cho một lần thử | `generation_jobs.idempotency_key UNIQUE` + `UNIQUE NULLS NOT DISTINCT (job_id, shot_id, purpose, attempt)` |
| Không nhận trùng kết quả từ provider | `generation_jobs_external_idx (adapter, external_job_id)` |
| Cảnh `accepted` luôn có asset và người chấp nhận | `CHECK` trên `jobs.shots` |
| Deliverable `rendered` có đủ video, thumbnail, timeline | `CHECK` trên `jobs.deliverables` |
| Model chỉ vào menu khi được dùng thương mại và có bản chụp điều khoản (CR-12) | `CHECK (NOT enabled OR (commercial_use AND terms_snapshot_key IS NOT NULL))` |
| Giọng clone phải có bằng chứng đồng ý (CR-13) | `CHECK (origin <> 'owner_clone' OR consent_proof_key IS NOT NULL)` |
| Template chỉ bật khi license đã kiểm (CR-24) | `CHECK (NOT enabled OR licenses_ok)` |
| Không lưu được license NC/ND/SA. Stock, nhạc, CC có nguồn và bằng chứng. CC BY có attribution. Asset AI có model (CR-12, CR-20..22) | `CHECK` trên `assets.assets` |
| Asset bị tranh chấp phải có tham chiếu incident | `CHECK (rights_status = 'ok' OR dispute_ref IS NOT NULL)` |
| Webhook URL chỉ HTTPS (trừ localhost khi dev) | `CHECK` trên `clients.clients.webhook_url` |
| Không gửi hai event cùng `seq` cho một job | `UNIQUE (job_id, seq)` trên `webhook_deliveries` |
| Audit không sửa được | Trigger `audit.forbid_mutation` |

Các bất biến trên đã được thử bằng PGlite khi thiết kế (insert vi phạm đều bị từ chối). Ở V0 chúng trở thành test pytest chính thức trên Postgres thật, giống `tests/db/test_schema_invariants.py` của AutoCreator.

## Index cho truy vấn nóng

| Truy vấn | Index |
|---|---|
| Menu theo loại | `media_models_menu_idx (kind) WHERE enabled` |
| Job đang chạy của client (giới hạn đồng thời) | `jobs_active_idx (client_id)` |
| Cảnh cần operator xử lý | `shots_attention_idx` |
| Job provider đang chạy (poll dự phòng) | `generation_jobs_inflight_idx (adapter, submitted_at)` |
| Webhook đến hạn gửi | `webhook_deliveries_due_idx (next_attempt_at) WHERE status='pending'` |
| Deliverable nào dùng asset bị tranh chấp | `deliverable_sources_asset_idx (asset_id)` |
