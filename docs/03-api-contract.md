# 03 — Hợp đồng API v1 (VideoForge ↔ client)

Đây là **bản gốc** của hợp đồng. Client đầu tiên là AutoCreator ([ADR-0003 của AutoCreator](../../AutoCreator/docs/adr/0003-videoforge-separate-studio.md)). VideoForge không biết gì về topic, kênh hay nền tảng đăng. Với nó, mọi thứ chỉ là "client gửi một `RenderSpec`, nhận lại video và hồ sơ quyền".

Model Pydantic của mọi payload nằm trong package Python `videoforge_contract`. Cả hai bên import package này, không ai tự định nghĩa lại kiểu dữ liệu.

> Các khối kiểu dữ liệu bên dưới mô tả **JSON trên dây** bằng ký hiệu kiểu TypeScript cho gọn (camelCase, `?` là trường tùy chọn). Trong Python, field là snake_case và dùng alias camelCase (`alias_generator=to_camel`), nên JSON không đổi.

## 1. Nguyên tắc

| Nguyên tắc | Cụ thể |
|---|---|
| Có version trên URL | `/v1/...`. Thay đổi phá vỡ tương thích sẽ thành `/v2`, và `/v1` được giữ ít nhất 90 ngày |
| Chỉ thêm, không đổi nghĩa | Trong `v1` chỉ được thêm trường tùy chọn. Client phải bỏ qua trường lạ (model đọc dùng `extra="ignore"`) |
| Mọi lệnh tạo đều idempotent | `POST` bắt buộc có header `Idempotency-Key`. Cùng key và cùng body thì trả lại đúng phản hồi cũ. Cùng key nhưng khác body trả `409 IDEMPOTENCY_CONFLICT` |
| Bất đồng bộ | Tạo job trả `202` ngay. Kết quả đến qua **webhook**. `GET /v1/jobs/:id` dùng để đối soát |
| Client tự chịu trách nhiệm nội dung | VideoForge **không duyệt nội dung**. Client chỉ được gửi spec đã qua cổng duyệt của mình. VideoForge vẫn tự chặn những gì liên quan đến tiền và bản quyền media (§6) |
| Không có URL tùy ý | Client **không** gửi URL media để VideoForge tải về (CR-01). Asset của owner được upload qua `POST /v1/uploads` với khai báo quyền |

## 2. Xác thực

Mỗi client có `client_id`, một **API secret** (client dùng để ký request) và một **webhook secret** (VideoForge dùng để ký webhook). Hai secret khác nhau, xoay vòng độc lập. Mỗi secret cho phép 2 giá trị cùng hiệu lực trong lúc xoay.

**Request từ client:**

```
X-VF-Client:     <client_id>
X-VF-Timestamp:  <unix seconds>
X-VF-Signature:  v1=<hex HMAC-SHA256(api_secret, "{timestamp}.{METHOD}.{path}.{sha256_hex(body)}")>
Idempotency-Key: <uuid>          # bắt buộc với POST
```

- Lệch đồng hồ quá 300 giây thì trả `401 STALE_REQUEST`.
- So sánh chữ ký bằng `timingSafeEqual`.
- `path` gồm cả query string.

**Webhook từ VideoForge:** URL webhook được **đăng ký theo client** trong VideoForge (cấu hình, có audit), không truyền theo từng request. Như vậy không ai dùng API để khiến VideoForge gọi tới URL tùy ý (SSRF).

```
X-VF-Event-Id:   <uuid>          # dùng để chống trùng ở phía client
X-VF-Event-Type: job.completed
X-VF-Timestamp:  <unix seconds>
X-VF-Signature:  v1=<hex HMAC-SHA256(webhook_secret, "{timestamp}.{event_id}.{raw_body}")>
```

Client trả `2xx` trong vòng 10 giây, sau khi **đã lưu** event (inbox). Việc xử lý thật làm sau. Nếu không nhận được `2xx`, VideoForge gửi lại với backoff (1 phút → 6 giờ, tối đa 24 giờ). Sau đó event chuyển `dead` và hiện trên dashboard. Thứ tự giao **không được đảm bảo**: client so `job.seq` và bỏ qua event cũ hơn trạng thái đang có.

## 3. Endpoint

| Method | Path | Dùng để |
|---|---|---|
| `GET` | `/v1/models?kind=video\|image\|tts\|avatar\|music` | Menu model đang `enabled` (id, tên, capability, giá, ghi chú điều khoản) |
| `GET` | `/v1/voices?modelId=` | Giọng hợp lệ của client cho một model TTS (CR-13) |
| `GET` | `/v1/templates` | Template render: id, version, variant hỗ trợ, ảnh xem trước |
| `POST` | `/v1/estimates` | `{spec}` → chi phí dự kiến theo từng cảnh và tổng, cùng cảnh báo. Không tốn tiền, không tạo job |
| `POST` | `/v1/uploads` | Xin URL upload có chữ ký cho asset của owner. Bắt buộc gửi kèm khai báo quyền (§5) → `{uploadId, putUrl, expiresAt}` |
| `POST` | `/v1/jobs` | Tạo job dựng video → `202 {jobId, status: "accepted"}` |
| `GET` | `/v1/jobs/:id` | Trạng thái, giai đoạn, chi phí, cảnh cần xử lý, deliverable (nếu xong) |
| `POST` | `/v1/jobs/:id/revisions` | Dựng lại theo góp ý của reviewer → job mới (`revision + 1`), dùng lại các cảnh không bị góp ý |
| `POST` | `/v1/jobs/:id/cancel` | Hủy. Job provider đang chạy vẫn bị tính tiền (provider không hoàn), phần còn lại dừng |
| `GET` | `/v1/deliverables/:id/download` | Đổi lấy URL tải có chữ ký mới (15 phút) |
| `POST` | `/v1/assets/disputes` | `{assetIds[], incidentRef}`: đánh dấu asset bị tranh chấp (CR-30/33). Job đang dựng dùng asset đó sẽ dừng |
| `POST` | `/v1/assets/:id/clear-dispute` | `{note}` (≥ 20 ký tự): owner đã giải quyết xong |

Mã lỗi có dạng `{error: {code, message, details?}}`, gồm: `UNAUTHENTICATED`, `STALE_REQUEST`, `IDEMPOTENCY_CONFLICT`, `INVALID_SPEC` (kèm `details.issues[]` lấy từ lỗi validate của Pydantic), `MODEL_DISABLED`, `VOICE_NOT_ALLOWED`, `BLOCKED_TERM` (kèm vị trí), `CLIENT_BUDGET_EXCEEDED`, `COST_CAP_TOO_LOW`, `NOT_FOUND`, `INVALID_STATE`, `RATE_LIMITED` (kèm `Retry-After`).

## 4. `RenderSpec` v1

```ts
type RenderSpec = {
  specVersion: "1";
  externalRef: {               // VideoForge lưu và gửi trả nguyên vẹn, không diễn giải
    clientJobRef: string;      // AutoCreator: render_request.id
    sourceRef: string;         // AutoCreator: script_version.id
    groupRef?: string;         // AutoCreator: topic.id (dùng để báo cáo chi phí theo nhóm)
  };
  language: string;            // BCP-47, ví dụ "en-US"
  template: { id: string; version: string; brandKit?: BrandKit };
  variants: Array<{ kind: "long_16x9" | "short_9x16"; count: number }>;   // short: count 1..5
  voice:
    | { mode: "tts"; modelId: string; voiceId: string }
    | { mode: "owner_upload"; uploadId: string };                         // giọng thật của owner
  media: {
    mode: "fixed" | "auto";
    video?: string; image?: string; avatar?: string; music?: string;      // modelId trong /v1/models
  };
  sections: Array<{
    ref: string;               // id ổn định, dùng để neo góp ý khi dựng lại
    narration: string;
    onScreenText?: string;
    shots: Array<{
      ref: string;
      kind: "ai_video" | "ai_image" | "avatar" | "owner_upload" | "text_card";
      description: string;     // ĐÃ DUYỆT ở client. VideoForge chỉ đổi cách viết cho hợp model, không thêm nội dung
      durationMs: number;
      uploadId?: string;       // bắt buộc khi kind = owner_upload
      continuityGroup?: string;// các cảnh cùng nhóm dùng chung ảnh tham chiếu nhân vật / phong cách
    }>;
  }>;
  thumbnail?: { text: string; description: string };
  policy: {
    costCapUsd: number;        // trần cứng của job này (cả các lần tạo lại)
    maxRegenerationsPerShot: number;   // 0..5, mặc định 2
    qaMinScore: number;        // 0..1, mặc định 0.7
    blockedTerms: string[];    // bổ sung cho danh sách toàn cục của VideoForge (CR-10)
    aiDisclosureRequired: boolean;
    pauseOnNeedsAttention: boolean;   // true: chờ owner xử lý trong studio. false: tự bỏ cảnh hoặc dùng text card
  };
};
```

Kiểm tra khi nhận spec (trả `422 INVALID_SPEC` hoặc mã riêng):
- Mọi `modelId` phải `enabled`, đủ capability cho loại cảnh và tỉ lệ khung hình của variant.
- `voiceId` phải nằm trong danh sách giọng của client (CR-13).
- `description`, `narration`, `onScreenText`, `thumbnail` không chứa `blockedTerms` hay danh sách toàn cục (CR-10) → `BLOCKED_TERM`.
- `costCapUsd` ≥ chi phí ước tính → nếu không thì `COST_CAP_TOO_LOW` (kèm số ước tính).
- Ngân sách tháng của client còn đủ cho ước tính → nếu không thì `CLIENT_BUDGET_EXCEEDED`.

## 5. Khai báo quyền khi upload

`POST /v1/uploads` body:

```ts
{
  kind: "voice" | "image" | "clip" | "music" | "screen_recording";
  mimeType: string; bytes: number; sha256: string;
  rights: {
    rightsType: "owner_created" | "stock_licensed" | "music_licensed" | "platform_library" | "cc0" | "public_domain" | "cc_by";
    licenseSourceUrl?: string; licenseProofUploadId?: string; attributionText?: string;
    licensePlatform?: "youtube" | "tiktok" | "facebook"; licenseTerritories?: string[]; licenseExpiresAt?: string;
    declaredBy: string;        // email của người khai báo ở phía client
  };
}
```

Quy tắc giống CR-20..22: thiếu bằng chứng, giấy phép NC/ND/SA, hoặc `cc_by` thiếu `attributionText` thì bị từ chối.

## 6. Webhook event

Mọi event có chung phần bọc:

```ts
{ eventId: string; type: string; occurredAt: string; jobId: string; seq: number;   // seq tăng dần theo job
  externalRef: RenderSpec["externalRef"]; data: ... }
```

| `type` | `data` | Client nên làm gì |
|---|---|---|
| `job.accepted` | `{estimatedCostUsd}` | Ghi nhận |
| `job.stage_changed` | `{stage: "selecting_models"\|"references"\|"voicing"\|"generating"\|"qa"\|"rendering"\|"packaging", progress: 0..1}` | Cập nhật thanh tiến độ |
| `job.needs_attention` | `{shots: [{ref, reason, qaIssues[]}], studioUrl}` | Báo owner. Owner xử lý trong studio của VideoForge |
| `job.cost_threshold` | `{actualCostUsd, costCapUsd, ratio: 0.8}` | Báo owner |
| `job.completed` | `JobResult` (dưới đây) | Tải deliverable về, lưu hồ sơ quyền, tạo mục review |
| `job.failed` | `{code, message, actualCostUsd}` | Đánh dấu lỗi, báo owner |
| `job.cancelled` | `{actualCostUsd}` | Ghi nhận |
| `asset.dispute_applied` | `{assetIds[], affectedJobIds[]}` | Ghi nhận |

```ts
type JobResult = {
  revision: number;
  actualCostUsd: number;
  costBreakdown: Array<{ purpose: "shot" | "voice" | "reference" | "thumbnail" | "music" | "qa"; usd: number }>;
  aiGenerated: boolean;        // có clip hoặc ảnh AI chân thực → client phải bật AI disclosure
  deliverables: Array<{
    id: string;
    kind: "long_16x9" | "short_9x16"; seq: number;
    video:     { url: string; sha256: string; bytes: number; durationMs: number; width: number; height: number; mimeType: "video/mp4" };
    thumbnail: { url: string; sha256: string; bytes: number; width: number; height: number };
    subtitles: { url: string; sha256: string; format: "vtt" | "srt"; language: string };
    sections: Array<{ ref: string; startMs: number; endMs: number }>;   // để neo góp ý theo mốc thời gian
    shots:    Array<{ ref: string; sectionRef: string; startMs: number; endMs: number }>;
    sources:  RightsEntry[];   // hồ sơ quyền của mọi asset tạo nên deliverable này
    review?: {                 // đầu vào cho bước review của client (AutoCreator: Claude review, ADR-0004)
      frames: Array<{ atMs: number; shotRef: string; url: string; sha256: string; width: number; height: number }>;
                               // 1–3 frame mỗi cảnh, short tối đa 24, video dài tối đa 60, JPEG cạnh dài ≤ 1280 px
      technical: {
        loudnessLufs: number;      // integrated loudness (EBU R128)
        truePeakDb: number;
        silenceRatio: number;      // 0..1, phần thời lượng im lặng
        narrationDriftMs: number;  // lệch lớn nhất giữa lời đọc và cảnh tương ứng
        fps: number; bitrateKbps: number; hasAudio: boolean;
      };
    };
  }>;
  urlsExpireAt: string;        // URL tải hết hạn sau 24 giờ. Sau đó dùng /v1/deliverables/:id/download
};

type RightsEntry = {
  assetId: string;
  role: "shot" | "voice" | "music" | "sfx" | "font" | "thumbnail" | "subtitle" | "other";
  rightsType: "ai_generated" | "owner_created" | "stock_licensed" | "music_licensed" | "platform_library" | "cc0" | "public_domain" | "cc_by";
  aiModel?: { adapter: string; modelRef: string; termsSnapshotRef: string };   // bắt buộc khi ai_generated
  licenseSourceUrl?: string; licenseProofRef?: string; attributionText?: string;
  licensePlatform?: "youtube" | "tiktok" | "facebook"; licenseTerritories?: string[]; licenseExpiresAt?: string;
  rightsStatus: "ok" | "disputed" | "revoked";
};
```

## 7. Dựng lại theo góp ý

`POST /v1/jobs/:id/revisions`:

```ts
{
  notes: Array<{
    text: string;
    target:
      | { type: "shot"; ref: string }
      | { type: "section"; ref: string }
      | { type: "time"; deliverableId: string; atMs: number; endMs?: number }   // VideoForge tự quy ra shot
      | { type: "global" };                                                     // ví dụ "nhạc nền quá to"
  }>;
  costCapUsd: number;          // trần cho riêng lần dựng lại này
}
```

- Góp ý **không được thêm nội dung mới** vào kịch bản. Muốn đổi lời đọc hay cảnh thì client phải tạo version kịch bản mới, duyệt lại, rồi gửi job mới.
- Góp ý được Claude dùng để sửa cách viết prompt (giống bước `prompt-adapt`). Prompt mới vẫn qua kiểm tra `blockedTerms`.
- Cảnh không bị nhắc tới được giữ nguyên asset cũ, nên không tốn tiền.

## 8. Giới hạn

| Giới hạn | Mặc định theo client |
|---|---|
| Job đang chạy cùng lúc | 3 |
| Request mỗi phút | 120 |
| Kích thước spec | 256 KB |
| Số cảnh mỗi job | 200 |
| Upload | 2 GB mỗi file |
| Giữ deliverable | 30 ngày sau `job.completed` (client phải tự tải về). Hồ sơ quyền giữ theo CR-34 |

## 9. Kiểm thử hợp đồng

- `videoforge_contract` có **bộ ví dụ chuẩn** (`fixtures/*.json`) cho mọi request và event.
- VideoForge test rằng nó chấp nhận mọi request mẫu và chỉ phát ra event khớp schema.
- AutoCreator test rằng nó xử lý được mọi event mẫu, kể cả event trùng và event đến sai thứ tự.
- Có `FakeVideoForge` (server giả trong package contract) để AutoCreator chạy end-to-end mà không tốn tiền: nhận job, phát chuỗi event mẫu, trả về một file mp4 nhỏ.
