# 06 — Bảo mật và bản quyền

## 1. Xác thực

| Ai | Cách |
|---|---|
| Client (app) | HMAC-SHA256 trên từng request ([03-api-contract.md](03-api-contract.md) §2). Secret niêm phong bằng token vault (AES-256-GCM envelope, KEK có version, giống AutoCreator). Hai secret active cùng lúc khi xoay vòng |
| Owner, operator | Google OIDC (Authlib) + allowlist email. Bắt buộc 2FA trên tài khoản Google |
| Provider media → VideoForge | Webhook kiểm tra chữ ký theo cách của từng provider (`MediaProvider.parseWebhook`) |
| VideoForge → client | Webhook ký bằng webhook secret riêng của client |

- Client chỉ thấy job, upload, asset của chính nó. Mọi truy vấn đều lọc theo `client_id` lấy từ chữ ký, **không** lấy từ body.
- URL webhook đăng ký trong studio (owner, có audit), không nhận từ request, để chặn SSRF. Chỉ HTTPS, trừ localhost khi dev.
- Rate limit theo client (`requests_per_minute`) và số job đồng thời (`max_concurrent_jobs`).
- API key của provider (fal, ElevenLabs) và Claude chỉ nằm trong env của `worker` (và `api` nếu cần kiểm tra webhook của provider). Không bao giờ gửi xuống trình duyệt hay trả cho client.
- URL tải deliverable và URL ảnh tham chiếu gửi cho provider là presigned URL, hết hạn ngắn (15 phút, riêng URL trong `job.completed` là 24 giờ).

## 2. Rule bản quyền do VideoForge thực hiện

Danh mục rule gốc: [AutoCreator/docs/08-copyright-rules.md](../../AutoCreator/docs/08-copyright-rules.md). VideoForge chịu các rule liên quan tới việc **tạo và ghép media**:

| Rule | VideoForge làm gì | Ở đâu |
|---|---|---|
| **CR-01** | Không có endpoint nhận URL media. Asset chỉ đến từ adapter, upload có khai báo quyền, hoặc file license của template | Hợp đồng API, `assets` |
| **CR-10** | Kiểm tra `blockedTerms` (của spec + của client + danh sách toàn cục) trên mô tả cảnh khi nhận spec, và trên **prompt cuối** sau `prompt-adapt`. Hai lớp: so khớp từ (không phân biệt hoa thường, có biến thể) + Claude phân loại (`blocked_term_classify`) | `jobs` (nhận spec), `generation` |
| **CR-11** | QA vision trả `possible_ip` (logo, watermark, chữ của bên thứ ba, nhân vật nhận ra được, mặt giống người nổi tiếng) → `needs_attention` | `qa` |
| **CR-12** | Chỉ model `commercial_use` + có bản chụp điều khoản mới bật được. Asset AI ghi model và điều khoản | DB `CHECK` |
| **CR-13** | `voiceId` phải thuộc `catalog.voices` của client. Giọng clone cần bằng chứng đồng ý | DB `CHECK`, validate spec |
| **CR-14** | Nhạc chỉ từ model hoặc thư viện có license thương mại. Prompt nhạc qua cùng kiểm tra như CR-10 | `generation`, `assets` |
| **CR-20..22** | Upload bắt buộc khai báo quyền. NC/ND/SA không lưu được. Stock, nhạc, CC cần nguồn và bằng chứng. CC BY cần attribution | DB `CHECK`, `POST /v1/uploads` |
| **CR-24** | Font, nhạc hiệu, hiệu ứng trong `apps/renderer/templates/` phải có dòng trong `templates/LICENSES.md`. CI kiểm tra, template chỉ bật khi `licenses_ok` | CI, DB `CHECK` |
| **CR-25** | Thumbnail qua QA: không frame của người khác, mặt người nổi tiếng, logo thương hiệu | `qa` |
| **CR-33** | Asset `disputed` không được dùng lại, kể cả khi dựng lại theo góp ý. Job đang dựng dùng asset đó thì dừng ở `needs_attention` | `assets`, `render` |
| **CR-34** | Giữ hồ sơ quyền, bằng chứng, prompt, model, thời điểm tạo theo thời hạn của client + 3 năm | [04-pipeline.md](04-pipeline.md) §8 |

Rule về **nội dung kịch bản** (CR-02..06, CR-26) và **sau khi đăng** (CR-30..32) là việc của client. Khi client báo tranh chấp (`POST /v1/assets/disputes`), VideoForge đánh dấu asset, dừng các job đang dùng asset đó, và trả `asset.dispute_applied` kèm danh sách job bị ảnh hưởng.

## 3. Audit

Ghi lại: mọi request của client (endpoint, kết quả, không ghi body chứa secret), quyết định `budget.authorize` (allow và deny), mọi lần gọi provider, thay đổi catalog, giọng, template, client, secret, ngân sách, thao tác của operator trên cảnh, nâng cost cap, tranh chấp và gỡ tranh chấp.

## 4. Vận hành

- Sao lưu Postgres hằng ngày. Storage bật versioning cho bucket hồ sơ quyền.
- Cảnh báo khi: provider hết credit, webhook của client chuyển `dead`, chi phí client vượt 80% ngân sách, job kẹt quá 2 giờ ở một giai đoạn, tỉ lệ QA fail của một model tăng bất thường.
- Kill switch của VideoForge: `GLOBAL_PAUSE=true` dừng mọi lần gọi provider (job đứng yên, không mất). Tạm dừng theo client: `clients.status = suspended`.
