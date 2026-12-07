# 01 — Tổng quan

## Mục tiêu

VideoForge là **studio dựng video tự động**. Client (đầu tiên là AutoCreator) gửi một kịch bản **đã được duyệt** dưới dạng `RenderSpec`. VideoForge trả về video hoàn chỉnh kèm hồ sơ quyền của mọi thành phần.

- Chọn model tạo media từ **menu** (catalog), cố định theo lựa chọn hoặc để Claude chọn từng cảnh (Auto).
- Sinh giọng đọc, ảnh tham chiếu, từng cảnh video hoặc ảnh, nhạc nền.
- **Claude kiểm tra chất lượng** (QA bằng vision) và tạo lại cảnh dưới ngưỡng.
- Ghép bằng **Remotion** theo template: video dài 16:9, các short 9:16, thumbnail, phụ đề.
- Giữ **cost cap** cứng cho từng job và ngân sách tháng cho từng client.
- Lưu **hồ sơ quyền** cho mọi asset, đúng các rule bản quyền.
- Có **studio UI** để người vận hành xử lý cảnh lỗi, quản lý menu model, giọng và template.
- **Dựng lại theo góp ý** của reviewer: chỉ tạo lại những cảnh bị góp ý.

## Ngoài phạm vi (cố ý không làm)

| Không làm | Ai làm |
|---|---|
| Viết hay duyệt kịch bản, quyết định nội dung | Client (AutoCreator: `scripting`, `review`) |
| Viết tiêu đề, mô tả, tag | Client |
| Đăng video lên nền tảng, quản lý kênh hay account | Client |
| Review và chấm điểm video thành phẩm | Client (AutoCreator: `review`) |
| Nhập media từ URL tùy ý, tải video của người khác | Không ai (CR-01) |
| Tự xử lý khiếu nại bản quyền | Owner trên nền tảng (CR-32) |

VideoForge **không phán xét nội dung** kịch bản. Nó chỉ dựng những gì client đã duyệt, và chỉ được đổi **cách viết** prompt cho hợp với model, không được thêm nội dung.

## Thuật ngữ

| Thuật ngữ | Nghĩa |
|---|---|
| **Client** | App được gọi API (có `client_id`, secret, webhook URL, ngân sách) |
| **RenderSpec** | Yêu cầu dựng: các section (lời đọc, chữ trên màn hình, cảnh), template, variant, giọng, lựa chọn model, policy (cost cap, ngưỡng QA, từ cấm) |
| **Job** | Một lần dựng một spec. `revision` 0 là lần đầu, các revision sau là dựng lại theo góp ý |
| **Shot** | Một cảnh trong spec. Có trạng thái riêng: pending → generating → qa → accepted, hoặc `needs_attention` |
| **Generation job** | Một lần gọi model có trả tiền (một cảnh, giọng, ảnh tham chiếu, thumbnail, nhạc). Là sổ cái chi phí |
| **Catalog / menu** | Danh sách model (`catalog.media_models`). Dữ liệu chứ không phải code |
| **Adapter** | Code gọi một nhà cung cấp (fal, ElevenLabs, upload…) |
| **Template** | Composition Remotion có version, định nghĩa bố cục, phụ đề, nhạc, chuyển cảnh |
| **Deliverable** | File đầu ra của một variant: video, thumbnail, phụ đề, timeline |
| **Rights manifest** | Hồ sơ quyền của mọi asset tạo nên một deliverable (`sources[]`) |

## Người dùng

- **Owner**: toàn quyền. Quản lý client, secret, ngân sách, catalog model, giọng, template.
- **Operator**: xử lý cảnh `needs_attention` (chấp nhận, tạo lại, thay bằng upload, bỏ cảnh), xem job. Không đổi catalog hay ngân sách.
- **Client** (app): chỉ dùng API v1 trong phạm vi dữ liệu của chính nó.
- **System / AI**: actor trong audit log.
