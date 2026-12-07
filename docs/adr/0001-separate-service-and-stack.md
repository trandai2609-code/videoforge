# ADR-0001 — VideoForge là service riêng, cùng stack Python với AutoCreator

- **Trạng thái:** Accepted (sửa ngày 2026-12-07: stack chuyển sang Python theo [AutoCreator ADR-0005](../../../AutoCreator/docs/adr/0005-python-stack.md))
- **Ngày:** 2026-12-07
- **Liên quan:** [AutoCreator ADR-0003](../../../AutoCreator/docs/adr/0003-videoforge-separate-studio.md) (lý do tách), [AutoCreator ADR-0002](../../../AutoCreator/docs/adr/0002-media-generation-providers.md) (thiết kế tạo media, nay thực hiện ở đây)

## Bối cảnh

Owner muốn AutoCreator chỉ quản lý nội dung và video thành phẩm, còn việc dựng video do một app chuyên dụng làm. Lý do tách (tài nguyên, nhịp thay đổi, rủi ro chi phí, dùng lại) ghi ở ADR-0003 của AutoCreator. ADR này chốt cách xây VideoForge.

## Quyết định

1. **Project riêng, DB riêng, storage riêng, deploy riêng.** Không đọc DB của client, client không đọc DB của VideoForge.
2. **Phục vụ nhiều client.** Mọi dữ liệu gắn `client_id`. VideoForge không biết topic, kênh hay nền tảng. `externalRef` của client được lưu và trả lại nguyên vẹn.
3. **Hợp đồng API v1 là ranh giới duy nhất** ([03-api-contract.md](../03-api-contract.md)): HTTP + HMAC, `Idempotency-Key`, webhook có chữ ký và `seq`. Kiểu dữ liệu nằm trong package Python `videoforge_contract` (Pydantic), kèm fixtures JSON và `FakeVideoForge`.
4. **Cùng stack với AutoCreator:** Python 3.12, uv, PostgreSQL 16, psycopg 3, procrastinate, outbox, Pydantic v2, structlog, pytest, mypy, ruff, test kiến trúc bằng `grimp`. Thêm FastAPI cho `apps/api`, FastAPI + Jinja2 + HTMX cho studio.
   - **Ngoại lệ: renderer.** Remotion chỉ có trên Node, nên `renderer/` là một container Node nhỏ chạy Remotion và FFmpeg. Nó nhận props JSON từ worker Python (job `render.variant`), ghi mp4 vào storage và trả kết quả. Renderer không truy cập DB và không chứa logic nghiệp vụ. Template React nằm cùng chỗ với renderer.
5. **Chép `autocreator/shared/*` từ AutoCreator P0** (thành `videoforge/shared/*`) thay vì tạo package dùng chung ngay. Hai repo độc lập. Xem xét gộp khi hai bản lệch nhau đáng kể.
6. **Claude chỉ lập kế hoạch và kiểm tra** (chọn model, chuyển prompt, QA, sửa prompt theo góp ý). Worker gọi provider sau khi `budget.authorize` cho phép. Không dùng vòng lặp tool use để Claude tự gọi model media.

## Hệ quả

- ✅ Thay model, template, cách render mà không đụng AutoCreator.
- ✅ Phát triển song song nhờ `FakeVideoForge`.
- ✅ Dùng lại được cho dự án khác bằng cách thêm client.
- ⚠️ Hai bản `shared/*` phải được sửa lỗi ở cả hai nơi. Ghi chú trong CLAUDE.md của mỗi repo.
- ⚠️ Bốn runtime, một DB nữa phải vận hành và sao lưu.

## Phương án đã cân nhắc

| Phương án | Lý do không chọn |
|---|---|
| TypeScript toàn bộ (quyết định ban đầu) | Owner chuyển cả hai app sang Python (AutoCreator ADR-0005). Chỉ renderer cần Node |
| Render bằng MoviePy hoặc FFmpeg thuần trong Python | Bỏ Remotion thì mất template React, chữ động, phụ đề đẹp. Có thể xem lại nếu template đủ đơn giản |
| Một app duy nhất (`api` + `web` chung một FastAPI) | API cho client cần ổn định và xác thực khác hẳn UI. Tách ra rẻ vì dùng chung module |
| Dùng dịch vụ dựng video có sẵn (SaaS) | Không kiểm soát được chi phí theo cảnh, hồ sơ quyền và QA. Có thể thêm như một adapter sau |
