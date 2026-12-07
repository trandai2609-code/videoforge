# 04 — Pipeline dựng video

Các quyết định gốc (Claude là đạo diễn chứ không tự gọi API, catalog là dữ liệu, bắt đầu bằng cổng gộp fal, chặn chi phí trước khi chạy, QA bằng vision) lấy từ [ADR-0002 của AutoCreator](../../AutoCreator/docs/adr/0002-media-generation-providers.md) và được thực hiện ở đây.

## 1. State machine của job

```
POST /v1/jobs ── validate spec (Pydantic, model enabled, voice hợp lệ, từ cấm, cost cap ≥ ước tính, ngân sách client)
   │ 422 nếu sai
   ▼
accepted ─► selecting_models (chỉ khi media.mode = auto) ─► references ─► voicing ─► generating ⇄ qa
                                                                                       │
                                     cảnh hết lượt / content_policy / chạm cost cap ─► needs_attention
                                     (policy.pauseOnNeedsAttention = false: bỏ cảnh   │ operator xử lý
                                      hoặc thay bằng text card, đi tiếp)              ▼
                                                                         mọi cảnh accepted / skipped
                                                                                       ▼
                                                              rendering (mỗi variant một render job)
                                                                                       ▼
                                                     packaging (thumbnail, phụ đề, timeline, rights manifest)
                                                                                       ▼
                                                                      completed ─► webhook job.completed
bất kỳ ─► failed (lỗi không phục hồi) │ cancelled (client hủy)
```

Mỗi lần đổi giai đoạn: cập nhật `jobs.status`, tăng `event_seq`, ghi `delivery.webhook_deliveries` (`job.stage_changed`), tất cả trong một transaction.

## 2. Các giai đoạn

| Giai đoạn | Làm gì | Claude |
|---|---|---|
| **selecting_models** | Chọn model cho từng cảnh trong các model `enabled` đủ capability. Validate: model hợp lệ, tổng ước tính ≤ `costCapUsd`. Không đạt thì dùng lựa chọn `fixed` của spec, rồi đến mặc định của client | `model_select` (`claude-sonnet-5-5`, structured output `[{shotRef, modelId, reason}]`) |
| **references** | Tạo ảnh tham chiếu nhân vật và phong cách cho mỗi `continuityGroup`, để các cảnh nhất quán | `prompt_adapt` |
| **voicing** | TTS theo từng section. Đo thời lượng thật, co giãn `durationMs` của cảnh cho khớp lời đọc. Nếu `voice.mode = owner_upload` thì dùng file đã upload | — |
| **generating** | Mỗi cảnh một job `generation.shot`: `prompt-adapt` → kiểm tra từ cấm trên prompt cuối → `budget.authorize` → `submit(idempotencyKey)` → webhook của provider hoặc poll → tải output về storage → asset `ai_generated` | `prompt_adapt` (`claude-sonnet-5-5`) |
| **qa** | Trích 3 frame mỗi clip. Chấm `{score 0–1, matchesDescription, issues[]}`. `score ≥ qaMinScore` thì accepted. Thấp hơn và còn lượt thì tạo lại với prompt sửa theo `issues[]`. Hết lượt, hoặc `issues[].type = possible_ip` (CR-11) thì `needs_attention` | `qa` (`claude-sonnet-5-5`, vision) |
| **rendering** | Worker Python dựng props của template từ cảnh đã accepted, giọng, phụ đề, nhạc, rồi gọi renderer (container Node) chạy Remotion → mp4 H.264/AAC. Template phải `enabled` (license đã kiểm, CR-24) | — |
| **packaging** | Thumbnail (sinh ảnh + chữ theo `spec.thumbnail`, QA theo CR-25), phụ đề VTT từ lời đọc và thời gian thật, `timeline` (section và cảnh theo ms), `deliverable_sources` → rights manifest, **gói cho review của client**: frame mẫu theo cảnh (FFmpeg) và số đo kỹ thuật (`ebur128` cho LUFS và true peak, `silencedetect`, độ lệch lời đọc và cảnh), URL tải có chữ ký | `qa` cho thumbnail |

Bước `prompt-adapt` **chỉ được đổi cách viết** mô tả cảnh cho hợp với model (từ khóa, độ dài, cú pháp). Không thêm nhân vật, đồ vật, thương hiệu hay hành động mới. Prompt cuối được lưu trong `generation_jobs.adapted_prompt` để đối chiếu.

## 3. Menu model và adapter

```python
MediaKind = Literal["video", "image", "tts", "avatar", "music"]
Aspect = Literal["16:9", "9:16", "1:1"]

class MediaCapabilities(BaseModel):
    kind: MediaKind
    aspects: list[Aspect]
    min_duration_sec: float | None = None         # video
    max_duration_sec: float | None = None
    resolutions: list[str] = []                   # "720p", "1080p"
    generates_audio: bool = False                 # clip có âm thanh sẵn
    image_to_video: bool = False                  # nhận ảnh tham chiếu đầu vào
    max_reference_images: int = 0
    languages: list[str] = []                     # tts / avatar
    max_concurrent: int
    supports_webhook: bool

class MediaPricing(BaseModel):
    unit: Literal["second", "image", "1k_chars", "minute"]
    usd_per_unit: Decimal
    notes: str | None = None

class GenerationRequest(BaseModel):
    model: ModelRef                               # adapter, model_ref, params
    prompt: str                                   # đã qua prompt-adapt và kiểm tra từ cấm
    negative_prompt: str | None = None
    aspect: Aspect
    duration_sec: float | None = None
    reference_image_urls: list[str] = []          # presigned URL, hết hạn sau 15 phút
    voice_id: str | None = None                   # tts / avatar
    text: str | None = None
    language: str | None = None
    idempotency_key: str                          # = generation_jobs.idempotency_key
    webhook_url: str | None = None

# Trạng thái: Pending(state="queued"|"running", external_job_id)
#           | Succeeded(external_job_id, output_url, cost_usd?, duration_sec?)
#           | Failed(external_job_id?, error)
GenerationStatus = Pending | Succeeded | Failed

# Lỗi (mỗi loại một dataclass):
#   ContentPolicy(message)        provider từ chối prompt → không retry, chuyển operator
#   RateLimited(retry_after_sec)
#   QuotaExhausted()              hết credit → dừng adapter, báo owner
#   Transient(message)            5xx, timeout → retry có backoff
#   InvalidRequest(message)       sai tham số → không retry, sửa adapter
MediaError = ContentPolicy | RateLimited | QuotaExhausted | Transient | InvalidRequest

class MediaProvider(Protocol):
    adapter: str                                  # "fal", "elevenlabs", "upload", ...
    def estimate_cost(self, req: GenerationRequest, pricing: MediaPricing) -> Decimal: ...
    async def submit(self, req: GenerationRequest) -> Result[SubmittedJob, MediaError]: ...
    async def get_status(self, external_job_id: str) -> Result[GenerationStatus, MediaError]: ...
    def parse_webhook(self, headers: Mapping[str, str], body: bytes) -> Result[GenerationStatus, MediaError]: ...  # kiểm tra chữ ký
    async def list_voices(self) -> list[Voice]: ...  # chỉ adapter tts
```

- Thêm model của adapter đã có = thêm một dòng `catalog.media_models`. Thêm nhà cung cấp mới = viết adapter mới.
- Adapter ban đầu: `fal` (cổng gộp cho video và ảnh), `elevenlabs` (TTS), `upload` (asset của owner, chi phí 0).
- Adapter không biết gì về catalog, client hay ngân sách.
- Output được tải về storage của VideoForge ngay khi xong, vì URL của provider thường hết hạn sớm.
- Job `generation.shot` (procrastinate) chạy theo queue của từng `adapter`. Số job chạy cùng lúc của nhóm lấy từ `capabilities.max_concurrent` (worker riêng cho queue đó với `concurrency` tương ứng, hoặc lock theo adapter).

## 4. Lỗi từ provider

| Lỗi | Xử lý |
|---|---|
| `transient`, timeout | Retry với backoff, tối đa 3 lần, **cùng** `idempotency_key`. Không tính là một lượt tạo lại |
| `rate_limited` | Hoãn theo `retryAfterSec` |
| `quota_exhausted` | Tạm dừng mọi job của adapter, báo owner nạp credit. Job của client đứng ở `generating` |
| `content_policy` | Không retry. Cảnh chuyển `needs_attention` |
| `invalid_request` | Không retry. Ghi lỗi để sửa adapter. Cảnh chuyển `needs_attention` |

Job `generation.poll` chạy mỗi 30 giây làm dự phòng khi không có webhook từ provider. Webhook đến sau khi đã poll xong sẽ bị bỏ qua nhờ `UNIQUE (adapter, external_job_id)`.

## 5. Chi phí

- `budget.authorize(jobId, estimatedUsd)` trước **mỗi** lần gọi provider (và mỗi lượt Claude), theo thứ tự:
  1. Ngân sách tháng của client.
  2. `costCapUsd` của job (thực tế + job này).
  3. `maxRegenerationsPerShot` (chỉ với lượt tạo lại tự động).
  4. Model còn `enabled`.
- Chạm 80% cost cap thì có webhook `job.cost_threshold`. Chạm 100% thì các cảnh còn lại chuyển `needs_attention` (operator quyết định nâng cap, hoặc bỏ cảnh hay dùng text card).
- `generation_jobs.cost_usd` (từ phản hồi của provider khi có, nếu không thì dùng ước tính) và `jobs.ai_calls.cost_usd` là sổ cái. `jobs.actual_cost_usd` là tổng các dòng đó.
- Hủy job: lần gọi provider đang chạy vẫn tính tiền, phần còn lại dừng. `job.cancelled` báo chi phí thật.

## 6. Studio: xử lý cảnh `needs_attention`

Client gửi `studioUrl` cho owner qua thông báo. Trong studio, mỗi cảnh hiện clip, 3 frame QA, điểm, danh sách lỗi, prompt đã dùng, chi phí. Các nút:

| Nút | Kết quả |
|---|---|
| **Chấp nhận** | `accepted_by = user` dù điểm QA thấp |
| **Tạo lại** | Có thể đổi model và thêm ghi chú về **cách dựng** (không đổi nội dung). Không bị giới hạn lượt tự động, nhưng vẫn qua `budget.authorize` |
| **Thay bằng upload** | Upload file kèm khai báo quyền (CR-20..22) |
| **Bỏ cảnh** | `skipped`. Template kéo dài cảnh trước hoặc chèn text card |
| **Nâng cost cap** | Chỉ owner. Không vượt ngân sách tháng của client. Ghi audit |

## 7. Dựng lại theo góp ý (revision)

```
POST /v1/jobs/:id/revisions {notes[], costCapUsd}
   ├─ job gốc phải completed. Tạo job mới (revision + 1, parent_job_id), dùng lại spec gốc
   ├─ quy mỗi note ra cảnh:  shot → cảnh đó · section → mọi cảnh trong section
   │                          time → cảnh chứa mốc thời gian trên timeline của deliverable · global → render lại toàn bộ
   ├─ cảnh không bị nhắc tới: copy asset đã accepted (accepted_by = carried_over), chi phí 0
   ├─ cảnh bị nhắc tới: Claude (revision_adapt) sửa prompt theo note, không thêm nội dung → kiểm tra từ cấm → tạo lại
   └─ note "global" về âm thanh, nhạc, nhịp: chỉ render lại với tham số template khác, không gọi model
```

## 8. Giữ file

| Dữ liệu | Thời gian |
|---|---|
| Deliverable (video, thumbnail, phụ đề) | 30 ngày sau `job.completed`. Client phải tự tải về |
| Clip bị QA loại, ảnh tham chiếu | 7 ngày |
| Asset đã accepted | 90 ngày (để dựng lại theo góp ý), sau đó chỉ giữ hồ sơ |
| Hồ sơ quyền, bằng chứng license, bản chụp điều khoản, prompt, `generation_jobs` | Theo CR-34: chừng nào client còn dùng video + 3 năm. Mặc định giữ vĩnh viễn (dữ liệu nhỏ) |
