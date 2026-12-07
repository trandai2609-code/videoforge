# VideoForge

Studio **dựng video tự động** chạy như một service riêng. Client (đầu tiên là [AutoCreator](../AutoCreator/README.md)) gửi một kịch bản **đã duyệt** (`RenderSpec`). VideoForge chọn model trong menu, sinh giọng, cảnh, ảnh, để Claude kiểm tra chất lượng, ghép bằng Remotion, rồi trả về video dài 16:9, các short 9:16, thumbnail, phụ đề và **hồ sơ quyền** của mọi thành phần qua webhook có chữ ký.

> Trạng thái: **thiết kế xong, chưa có code.** Bắt đầu từ phase V0 ([docs/07-roadmap.md](docs/07-roadmap.md)).

```
AutoCreator                                   VideoForge
 kịch bản đã duyệt ──POST /v1/jobs (HMAC)──►  chọn model → giọng → sinh cảnh → QA → render → đóng gói
 thư viện video   ◄── webhook job.completed ─  (cảnh lỗi: operator xử lý trong studio)
 Claude review, chấm điểm
 request changes ──POST /v1/jobs/:id/revisions──► chỉ tạo lại cảnh bị góp ý
```

## Tài liệu thiết kế

| File | Nội dung |
|---|---|
| [docs/01-overview.md](docs/01-overview.md) | Mục tiêu, ngoài phạm vi, thuật ngữ, người dùng |
| [docs/02-architecture.md](docs/02-architecture.md) | Bốn runtime (api, web, worker bằng Python, renderer bằng Node), module, package hợp đồng |
| [docs/03-api-contract.md](docs/03-api-contract.md) | **Hợp đồng API v1**: xác thực HMAC, endpoint, `RenderSpec`, webhook, dựng lại, giới hạn |
| [docs/04-pipeline.md](docs/04-pipeline.md) | State machine của job, các giai đoạn, menu model và adapter, lỗi provider, chi phí, studio, revision |
| [docs/05-database.md](docs/05-database.md) · [database/schema.sql](docs/database/schema.sql) | Schema theo module, bất biến, index |
| [docs/06-security-rights.md](docs/06-security-rights.md) | Xác thực, rule bản quyền VideoForge chịu trách nhiệm, audit |
| [docs/07-roadmap.md](docs/07-roadmap.md) | Phase V0–V5 và mốc nối với AutoCreator |
| [docs/adr/](docs/adr/) | Architecture Decision Records |

## Cấu trúc thư mục (dự kiến)

```
VideoForge/
├─ src/
│  ├─ videoforge/
│  │  ├─ apps/
│  │  │  ├─ api/       FastAPI: API v1 cho client, webhook của provider media
│  │  │  ├─ web/       FastAPI + Jinja2 + HTMX: studio cho owner/operator
│  │  │  └─ worker/    procrastinate: pipeline, webhook ra, cron
│  │  ├─ shared/       config, core, db, queue, logger, crypto, storage (chép từ AutoCreator P0)
│  │  ├─ modules/      identity, clients, budget, catalog, jobs, generation, qa, voice, render, assets, delivery, audit
│  │  └─ integrations/ ai (Claude), media (fal, elevenlabs, upload, fake), renderer (client của container Node)
│  └─ videoforge_contract/  Pydantic model, ký HMAC, fixtures, FakeVideoForge (client cài package này)
├─ renderer/      Container Node duy nhất: Remotion + FFmpeg, templates/ + LICENSES.md
├─ tests/
└─ docs/
```

## Stack

Python 3.12 · uv · PostgreSQL 16 · psycopg 3 · procrastinate · FastAPI · Jinja2 + HTMX · Pydantic v2 · structlog · pytest + pgserver · ruff · mypy --strict · `anthropic` SDK · fal · ElevenLabs · S3/R2. **Ngoại lệ:** renderer là container Node chạy Remotion + FFmpeg (Remotion không có bản Python), xem [ADR-0001](docs/adr/0001-separate-service-and-stack.md)
