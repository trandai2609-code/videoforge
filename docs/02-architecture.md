# 02 — Kiến trúc

## Kiểu kiến trúc

Modular monolith, **cùng stack và cùng quy ước với AutoCreator** (Python 3.12, uv, PostgreSQL 16, psycopg 3, procrastinate, Pydantic v2, structlog, pytest, mypy, test kiến trúc bằng grimp). Ngoại lệ duy nhất là **renderer**: một container Node chạy Remotion + FFmpeg, vì Remotion không có bản Python. Lý do: [ADR-0001](adr/0001-separate-service-and-stack.md).

```
  Client (AutoCreator) ──HTTPS, ký HMAC──► ┌──────────────────────── apps ────────────────────────┐
         ▲                                 │ api (FastAPI)     web (FastAPI+HTMX)  worker          renderer      │
         │                                 │  /v1/*, webhook    studio UI cho       procrastinate:  Node: Remotion│
         └──── webhook có chữ ký ──────────│  của provider      owner/operator      pipeline,       + FFmpeg, chỉ │
                                           │                                        webhook ra      nhận render   │
                                           └──────┬──────────────────┬─────────────────┬───────────────▲────────┘
                                                  │ chỉ gọi public API (__init__.py) của module        │ HTTP nội bộ: worker
                                                  │                                                    │ gửi props, nhận mp4
                                           ┌──────▼────────────────────────────────────────────────────────────┐
                                           │                        videoforge.modules                            │
                                           │ identity  clients  catalog  jobs  generation  qa  voice  render      │
                                           │ assets  delivery  budget  audit                                      │
                                           └──────┬───────────────────────────────────────┬──────────────────────┘
                                                  │ port                                   │
                                           ┌──────▼───────────────┐            ┌───────────▼───────────┐
                                           │ videoforge.           │            │ videoforge.shared      │
                                           │   integrations        │            │ config core db queue   │
                                           │ ai (Claude)           │            │                        │
                                           │ media (fal,           │            │ logger crypto storage  │
                                           │   elevenlabs, upload) │            └───────────┬───────────┘
                                           └──────┬───────────────┘                         ▼
                                                  ▼                              PostgreSQL 16 (DB riêng)
                                   Claude API · fal · ElevenLabs · S3/R2       + procrastinate_*
```

### Bốn runtime

| App | Vai trò | Tài nguyên |
|---|---|---|
| `apps/api` | API v1 cho client (xác thực HMAC, idempotency, rate limit, validate spec). Nhận webhook của provider media. Không làm việc nặng: chỉ ghi DB và đẩy job | Nhẹ, cần độ sẵn sàng cao |
| `apps/web` | Studio UI: danh sách job, xem từng cảnh và điểm QA, xử lý `needs_attention`, catalog model, giọng, template, client, ngân sách, webhook `dead` | Nhẹ |
| `apps/worker` | Pipeline (chọn model, giọng, sinh cảnh, poll, QA, đóng gói), gửi webhook ra cho client, cron (đối soát, dọn file hết hạn) | Trung bình |
| `renderer/` (Node) | Container Node nhỏ chạy Remotion và FFmpeg. Nhận lệnh render (props JSON đã dựng sẵn, key storage đích) qua HTTP nội bộ từ job `render.variant` / `render.thumbnail` của worker Python, ghi mp4 vào storage, trả kết quả. Không truy cập DB, không có logic nghiệp vụ | CPU/RAM lớn, scale riêng |

Tách `api` khỏi `web` để API cho client không bị ảnh hưởng bởi UI, và vì hai bên có cách xác thực khác hẳn nhau (HMAC so với phiên đăng nhập).

## Module

| Module | Trách nhiệm | Sở hữu |
|---|---|---|
| `identity` | Owner, operator đăng nhập studio (Google OIDC qua Authlib, allowlist) | `identity.users` |
| `clients` | Client, secret (niêm phong bằng vault), xác thực HMAC, idempotency, rate limit | `clients.clients`, `client_secrets`, `idempotency_keys` |
| `budget` | Ngân sách tháng của client, cost cap của job, cộng chi phí thật | `clients.budgets` (qua API của module) |
| `catalog` | Menu model, giọng hợp lệ của từng client, registry template | `catalog.*` |
| `jobs` | Nhận spec, state machine của job, revision, điều phối các giai đoạn | `jobs.jobs`, `jobs.shots` |
| `generation` | Gọi model qua adapter, webhook/poll của provider, sổ cái chi phí | `jobs.generation_jobs` |
| `qa` | Trích frame, Claude vision chấm điểm, quyết định tạo lại | ghi vào `generation_jobs.qa` |
| `voice` | TTS theo section, căn thời lượng, hoặc dùng giọng owner upload | (dùng `generation`) |
| `render` | Dựng props cho template, gửi job sang renderer, đóng gói deliverable, timeline | `jobs.deliverables`, `render_jobs`, `deliverable_sources` |
| `assets` | File và hồ sơ quyền, upload có khai báo quyền, tranh chấp | `assets.*` |
| `delivery` | Webhook ra có chữ ký, retry, `dead`, URL tải có chữ ký | `delivery.webhook_deliveries` |
| `audit` | Nhật ký append-only | `audit.audit_log` |

Thứ tự phụ thuộc (mũi tên = "được gọi public API của"):

```
clients ◄─ (api app, budget, delivery)
catalog ──► clients
assets ──► clients, catalog
jobs ──► clients, catalog, budget, assets
generation ──► catalog, budget, assets
qa ──► generation (đọc output), assets
voice ──► generation, catalog
render ──► jobs (đọc spec), assets, catalog
delivery ──► clients
audit ◄─ (tất cả)
```

Giao tiếp chéo không đồng bộ dùng **event qua outbox** giống AutoCreator, ví dụ `generation.shot.generated` → `qa`, `qa.shot.accepted` → `jobs` (kiểm tra đủ cảnh thì sang render), `render.deliverable.rendered` → `jobs` → `delivery` (`job.completed`).

## Quy tắc trong module

Giống AutoCreator: `domain/` (thuần, không I/O), `application/` (use case, port là `Protocol`), `infrastructure/` (SQL viết tay qua psycopg, adapter, prompt), `__init__.py` (public API). Không import sâu, không join chéo schema trong code. Test kiến trúc (grimp) kiểm tra trong CI.

## Package hợp đồng

`src/videoforge_contract` (publish thành package Python `videoforge_contract`, client cài bằng uv):
- Model Pydantic cho mọi request, response, webhook event (`RenderSpec`, `JobResult`, `RightsEntry`…). Field Python là snake_case, JSON trên dây là camelCase (alias), đúng như [03-api-contract.md](03-api-contract.md).
- Hàm ký và kiểm tra chữ ký HMAC (dùng chung cho cả hai phía).
- `fixtures/*.json`: ví dụ chuẩn cho kiểm thử hợp đồng.
- `FakeVideoForge`: server giả để client chạy end-to-end không tốn tiền.

Package này **không phụ thuộc** module nào của VideoForge. Client chỉ import package này.

## Dùng lại phần nền của AutoCreator

`autocreator/shared/*` (config, core, logger, crypto, storage, db + outbox + migrate, queue) được **chép** thành `videoforge/shared/*` ở phase V0, kèm test. Hai repo không phụ thuộc nhau lúc chạy. Nếu hai bản bắt đầu lệch nhau nhiều thì tách thành một package nội bộ dùng chung (quyết định sau, khi có số liệu).

## Các mối quan tâm xuyên suốt

| Vấn đề | Cách xử lý |
|---|---|
| Idempotency vào | `Idempotency-Key` của client lưu trong `clients.idempotency_keys`. `(client_id, client_job_ref)` unique |
| Idempotency ra (provider) | `generation_jobs.idempotency_key` gửi kèm khi provider hỗ trợ. `UNIQUE (job_id, shot_id, purpose, attempt)` để không bao giờ trả tiền hai lần cho một lần thử |
| Webhook ra | Ghi `delivery.webhook_deliveries` cùng transaction với thay đổi trạng thái (outbox), worker gửi và retry. `seq` tăng dần theo job |
| Chi phí | Mỗi lần gọi provider đi qua `budget.authorize(jobId, estimatedUsd)`: cost cap của job, ngân sách tháng của client, giới hạn tạo lại |
| Bản quyền | Kiểm tra từ cấm khi nhận spec và ở `prompt-adapt`, QA `possible_ip`, hồ sơ quyền bắt buộc cho mọi asset ([06](06-security-rights.md)) |
| Quan sát | Log JSON có `correlationId` = `jobId`, `clientJobRef`. Dashboard: job theo trạng thái, chi phí theo client, webhook `dead`, provider lỗi |
| Test | Domain thuần, application với fake port, DB trên Postgres thật (`pgserver`, mỗi test một database), adapter với recorded fixtures, hợp đồng với `fixtures/`. Renderer Node có test riêng (render props mẫu ra mp4 ngắn) |
