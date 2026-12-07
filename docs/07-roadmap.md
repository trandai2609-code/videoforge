# 07 — Lộ trình

Mỗi phase có **tiêu chí hoàn thành** kiểm chứng được. Không bắt đầu phase sau khi phase trước chưa đạt. Mốc nối với AutoCreator nằm ở cột cuối.

| Phase | Phạm vi | Tiêu chí hoàn thành | AutoCreator cần |
|---|---|---|---|
| **V0 — Nền móng** | Project uv (chép `autocreator/shared/*` từ AutoCreator P0 thành `videoforge/shared/*`, kèm test), migration `0001` từ `schema.sql` + `0002` bảng job queue, test kiến trúc, CI, docker-compose (Postgres + MinIO) | ruff, mypy --strict, pytest xanh. Bất biến DB có test. Migration chạy trên Postgres sạch | — |
| **V1 — Hợp đồng & khung job** | `videoforge_contract` (Pydantic, ký HMAC, fixtures, `FakeVideoForge`), `apps/api` (xác thực, idempotency, rate limit), `clients`, `jobs` (nhận spec, state machine), `delivery` (webhook ra, retry, `dead`), adapter `fake` (trả clip mẫu) + template đơn giản → job chạy hết vòng | AutoCreator gửi job thật và nhận `job.completed` với file mp4 thật (dựng từ clip mẫu). Request ký sai bị từ chối. Cùng `Idempotency-Key` không tạo hai job. Webhook mất được gửi lại, sai thứ tự vẫn đúng nhờ `seq` (có test) | **P3** dùng được |
| **V2 — Model thật & chi phí** | `catalog` + menu, adapter `fal` (video, ảnh), `elevenlabs` (TTS), `upload`. `/v1/models`, `/v1/voices`, `/v1/estimates`. `generation` (webhook/poll của provider), `voice`, `budget` (cost cap, ngân sách client, giới hạn tạo lại). `renderer/` (container Node: Remotion + FFmpeg, nhận props qua HTTP nội bộ), template long 16:9 + short 9:16, `templates/LICENSES.md` + CI (CR-24) | Một spec thật ra 1 video dài + 2 short bằng model chọn trong menu. Retry lỗi giả lập không tạo lần gọi trả tiền trùng (có test). Chạm cost cap thì dừng đúng (có test). Model chưa có điều khoản không bật được (có test) | **P4** (đăng video thật) |
| **V3 — QA & studio** | `qa` (Claude vision, `possible_ip`), chế độ Auto chọn model, ảnh tham chiếu cho `continuityGroup`, thumbnail + QA (CR-25), phụ đề, timeline, frame mẫu + số đo âm thanh cho review của client (`review` trong `JobResult`). `apps/web` studio (FastAPI + HTMX): job, cảnh, `needs_attention` (chấp nhận, tạo lại, upload thay, bỏ, nâng cap) | Cảnh dưới ngưỡng tự tạo lại. Cảnh có logo hoặc người nổi tiếng không tự qua (có test với frame mẫu). Operator xử lý cảnh xong thì job đi tiếp | Thông báo `needs_attention` có link studio; AI review video (P3) có frame và số đo thật |
| **V4 — Dựng lại & bản quyền** | `POST /v1/jobs/:id/revisions` (quy note ra cảnh, giữ cảnh cũ), `POST /v1/uploads` có khai báo quyền, tranh chấp asset (CR-33), rights manifest đầy đủ, chính sách giữ file | Góp ý theo mốc thời gian chỉ tạo lại đúng cảnh đó, cảnh khác chi phí 0 (có test). Asset `disputed` không dùng lại được (có test). Upload NC/ND/SA bị từ chối (có test) | Request changes trên video; incident bản quyền |
| **V5 — Hoàn thiện** | Adapter gọi thẳng cho model dùng nhiều, GPU tự chạy (nếu đáng), scale renderer, OpenTelemetry, sao lưu và khôi phục, dashboard chi phí theo model | Chạy ổn định 30 ngày. Chi phí trung bình mỗi video giảm so với V2 | — |

## Việc cần làm ngoài code

- Mở tài khoản fal, ElevenLabs, nạp credit. Đọc và **chụp lại** điều khoản dùng thương mại của từng model trước khi bật (CR-12).
- Chọn font, nhạc hiệu, hiệu ứng có license thương mại cho template, ghi vào `templates/LICENSES.md`.
- Tạo client `autocreator` trong studio, cấp secret, đăng ký webhook URL của AutoCreator.

## Quyết định còn mở

| Câu hỏi | Khi nào cần quyết | Mặc định nếu chưa quyết |
|---|---|---|
| Model nào bật đầu tiên trong menu | Trước V2 | Qua fal: một model video có điều khoản thương mại rõ ràng, một model ảnh. ElevenLabs cho TTS |
| Ngân sách tháng của client `autocreator` | Trước V2 | 100 USD |
| Template đầu tiên (phong cách, bố cục) | Trước V2 | Explainer: lời đọc + B-roll AI + chữ trên màn hình + phụ đề lớn cho short |
| Chạy renderer ở đâu | Trước V2 | Cùng VPS với AutoCreator, container riêng, giới hạn CPU. Chuyển sang Remotion Lambda nếu render chậm |
