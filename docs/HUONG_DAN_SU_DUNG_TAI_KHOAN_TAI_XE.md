# HƯỚNG DẪN SỬ DỤNG TÀI KHOẢN TÀI XẾ

Ứng dụng: **Hệ thống Quản lý Vận tải & App Tài xế Sao Mai (VinTrans)**  
Phiên bản ứng dụng: **v2.13.0** (Android, iOS)  
Đối tượng áp dụng: **Tài xế vận tải** (vai trò `driver` — tài xế xe nội bộ và tài xế thuê ngoài)  
Cập nhật lần cuối: **14/12/2026**

---

## 1. TỔNG QUAN CÔNG VIỆC CỦA TÀI XẾ

Ứng dụng **SaoMai Tài xế** giúp tài xế thực hiện trọn gói toàn bộ nghiệp vụ vận hành ngay trên điện thoại mà không cần ghi sổ giấy hay gọi điện báo giờ thủ công:

| Nhóm nghiệp vụ | Nội dung chính |
| :--- | :--- |
| **1. Kiểm tra xe tuần (5 ảnh Thứ Bảy)** | Chụp đủ 5 ảnh bắt buộc theo khung mẫu vào Thứ Bảy hàng tuần (hiệu lực cả tuần từ Thứ Bảy đến hết Thứ Sáu tuần kế tiếp) để Điều phối bấm **Duyệt Nhận Chuyến**. |
| **2. Vận hành chuyến hàng (4 bước)** | Thực hiện 4 bước chụp chứng từ gắn GPS & giờ máy chủ: **B1. Vào nhà máy** (Taplo) -> **B2. Ra nhà máy** (Phiếu cân) -> **B3. Đến công trình** (Taplo) -> **B4. Giao hàng xong** (Biên bản giao hàng). Hệ thống tự động gửi ảnh về nhóm Zalo OA khách hàng. |
| **3. Đề xuất Đổ dầu & Mở Mã QR 1 lần** | Chụp ảnh đồng hồ Taplo gửi đề xuất đổ dầu -> Điều phối duyệt mở **Mã QR cây dầu** (hiệu lực 1 lần) -> Đổ xong chụp lại Taplo + Phiếu nhận dầu để nghiệm thu và ẩn mã QR. |
| **4. Báo hỏng / Chạy lại & Báo nghỉ** | Báo hỏng xe kèm ảnh hiện trạng (chuyển sang **Chạy lại** khi sửa xong); gửi đề xuất **Báo nghỉ** theo khoảng ngày để Điều phối / Quản lý phê duyệt. |
| **5. Tra cứu & Hồ sơ cá nhân** | Xem lịch sử đơn hàng, lịch sử 5 ảnh kiểm tra xe, lịch sử đổ dầu; tự đổi ảnh đại diện, thông tin liên hệ và mật khẩu ngay trên app. |

**Nguyên tắc bắt buộc cần nhớ:**

- Xe **chỉ được nhận chuyến** khi đã chụp đủ bộ 5 ảnh trong chu kỳ tuần hiện hành **và** Điều phối đã bấm **Duyệt Nhận Chuyến**, đồng thời xe không ở trạng thái **Báo hỏng** hoặc **Báo nghỉ**.
- Mọi ảnh chụp (Kiểm tra xe, Giao hàng 4 bước, Đổ dầu) đều phải chụp **trực tiếp bằng camera trong ứng dụng** (chặn chọn ảnh từ thư viện), tự động đóng dấu thời gian (UTC+7), tọa độ GPS và biển số xe.
- Chỉ được phép ghé cây dầu đổ nhiên liệu khi đã gửi đề xuất kèm ảnh Taplo **và** Điều phối đã bấm **Duyệt** mở Mã QR.

---

## 2. ĐĂNG NHẬP VÀ QUẢN LÝ HỒ SƠ CÁ NHÂN

### 2.1. Các bước đăng nhập

1. Mở ứng dụng **SaoMai Tài xế** trên điện thoại Android hoặc iOS.
2. Ở lần sử dụng đầu tiên, ứng dụng hiển thị **Thông báo đồng ý thu thập dữ liệu GPS, hình ảnh và mã thiết bị** trong quá trình làm việc — tài xế đọc kỹ và xác nhận đồng ý.
3. Nhập **Tên đăng nhập** (chỉ dùng Username, không nhập số điện thoại) và **Mật khẩu**.
4. Bấm **Đăng nhập**. Hệ thống tự động đưa thẳng vào màn hình **Lịch trình xe** và gán sẵn biển số xe thường trực phụ trách.

### 2.2. Đổi mật khẩu và cập nhật Hồ sơ cá nhân

1. Bấm biểu tượng **Menu (3 gạch ngang)** ở góc trên bên trái.
2. Bấm vào **Ảnh đại diện (Avatar)** ở đầu thanh menu bên để mở màn hình **Hồ sơ cá nhân**.
3. Tại đây tài xế có thể:
   - Bấm biểu tượng bút chỉnh sửa trên Avatar để **đổi ảnh đại diện**, sau đó bấm **Lưu thay đổi**.
   - Cập nhật **Họ và tên**, **Số điện thoại**, **Email**, **Địa chỉ**.
   - Nhập mật khẩu hiện tại, mật khẩu mới và xác nhận mật khẩu mới để **tự đổi mật khẩu** (khuyến nghị đổi ngay sau lần đăng nhập đầu tiên thay cho mật khẩu mặc định `123456`).

### 2.3. Danh sách tài khoản tài xế nội bộ (mật khẩu mặc định ban đầu: `123456`)

| STT | Họ và Tên | Tên đăng nhập | Số điện thoại | Đầu kéo | Rơ-mooc |
| :---: | :--- | :--- | :---: | :---: | :---: |
| 1 | Kim Vết | `taixe_kimvet` | 0787825959 | 50H-449.66 | 50RM02927 |
| 2 | Nguyễn Văn Thảo | `taixe_nguyenvanthao` | 0972840341 | 50H-446.76 | 50RM03249 |
| 3 | Nguyễn Đình Lâm | `taixe_nguyendinhlam` | 0943765579 | 50H-457.21 | 50RM06757 |
| 4 | Trịnh Trung Đấu | `taixe_trinhtrungdau` | 0978784665 | 50H-914.39 | 50RM15623 |
| 5 | Bùi Văn Phong | `taixe_buivanphong` | 0853996963 | 50E-889.50 | 50RM-23607 |
| 6 | Nguyễn Viết Duy | `taixe_nguyenvietduy` | 0376977780 | 50H-540.41 | 50RM03696 |
| 7 | Ngô Tiến Đủ | `taixe_ngotiendu` | 0919541172 | 50H-538.61 | 50RM03898 |
| 8 | Đoàn Hoàng Anh | `taixe_doanhoanganh` | 0798482479 | 50E-329.52 | 50RM22993 |
| 9 | Vũ Tuấn Dương | `taixe_vutuanduong` | 0979319559 | 50H-919.49 | 50RM03075 |
| 10 | Lê Văn Tùng | `taixe_levantung` | 0877725078 | 50H-882.60 | 50RM10642 |
| 11 | Lê Văn Lương | `taixe_levanluong` | 0989463417 | 50E-480.24 | 50RM13758 |
| 12 | Tô Vân Sơn | `taixe_tovanson` | 0978199728 | 50H-900.32 | 50RM15117 |
| 13 | Phan Châu Khoa | `taixe_phanchaukhoa` | 0965551237 | 50E-147.73 | 50RM15113 |
| 14 | Nguyễn Thái Sơn | `taixe_nguyenthaison` | 0917970102 | 50H-162.27 | 50RM15112 |
| 15 | Nguyễn Ngọc Thiên | `taixe_nguyenngocthien` | 0965551237 | 50E-151.64 | 50RM15115 |
| 16 | Lê Văn Tuyến | `taixe_levantuyen` | 0899860400 | 51D-477.61 | 50RM-23606 |
| 17 | Lê Hoàng Hải | `taixe_lehoanghai` | 0858229225 | 51D-477.41 | 50RM-23605 |
| 18 | Kiều Thành Nghĩa | `taixe_kieuthanhnghia` | 0948518283 | 50H-891.21 | 50RM11007 |
| 19 | Đinh Mậu Quang | `taixe_dinhmauquang` | 0908207809 | 50E-477.23 | 50RM13757 |
| 20 | Nguyễn Văn Ngọc | `taixe_nguyenvanngoc` | 0386000448 | 50H-919.51 | 50RM06827 |
| 21 | Thái Thanh Sơn | `taixe_thaithanhson` | 0377121579 | 50E-074.57 | 50RM22994 |
| 22 | Nguyễn Văn Cường | `taixe_nguyenvancuong` | 0967792619 | 50E-075.43 | 50RM23073 |

*Lưu ý: Không dùng chung tài khoản với người khác vì mọi hình ảnh, chỉ số ODO, đề xuất đổ dầu và mốc giờ đều lưu gắn với tài khoản cá nhân. Khi trả xe hoặc giao máy, bấm **Đăng xuất tài khoản** ở chân menu bên.*

---

## 3. CẤU TRÚC MENU DÀNH CHO TÀI XẾ

Mở thanh menu bên (nhóm **DÀNH CHO TÀI XẾ**) gồm 4 mục chính:

| Mục menu | Chức năng |
| :--- | :--- |
| **Lịch trình xe** | Màn hình làm việc chính: Kiểm tra xe tuần (5 ảnh), 3 nút tác vụ (**Đổ dầu**, **Báo hỏng / Chạy lại**, **Báo nghỉ**), hiển thị Mã QR cây dầu đang được duyệt và thực hiện 4 bước giao hàng cho chuyến đang chạy. |
| **Đơn hàng** | Tra cứu toàn bộ lịch sử đơn hàng xe đã vận chuyển; lọc theo biển số, trạng thái (`Tất cả`, `Đang chạy`, `Hoàn thành`, `Đã hủy`), tìm kiếm và xem lại 4 ảnh chứng từ từng đơn. |
| **Hình chụp xe** | Xem lại các bộ 5 ảnh kiểm tra xe đã nộp theo từng tuần/ngày, trạng thái duyệt và ghi chú từ Điều phối. |
| **Lịch sử đổ dầu** | Tra cứu tất cả các lượt đề xuất và nghiệm thu đổ dầu của xe; lọc theo `Đang xử lý`, `Hoàn tất`, `Từ chối`, xem ảnh Taplo trước/sau và phiếu nhận dầu. |

*Tài khoản Tài xế không nhìn thấy các màn hình quản trị của Điều phối / Quản lý.*

---

## 4. KIỂM TRA XE TUẦN (BỘ 5 ẢNH THỨ BẢY)

### 4.1. Quy định chu kỳ kiểm tra

- Theo quy định vận hành hiện hành, chu kỳ kiểm tra xe áp dụng **theo tuần (Thứ Bảy hàng tuần)**:
  - Lúc **08:00 sáng Thứ Bảy** hằng tuần (hoặc trước khi nhận chuyến đầu tiên trong tuần), tài xế chụp đủ bộ **5 ảnh kiểm tra xe** gửi lên hệ thống.
  - Khi Điều phối viên bấm **Duyệt Nhận Chuyến**, lượt kiểm tra có hiệu lực cho cả tuần (từ Thứ Bảy đến hết Thứ Sáu tuần kế tiếp).
  - Sau khi được duyệt, khung **Kiểm Tra Xe Tuần (5 Ảnh Thứ Bảy)** sẽ tự ẩn gọn trên màn hình Lịch trình xe để nhường chỗ cho các chuyến hàng.

### 4.2. Thứ tự chụp 5 ảnh bắt buộc

Tại khung **Kiểm Tra Xe Tuần (5 Ảnh Thứ Bảy)** trên màn hình **Lịch trình xe**, bấm bắt đầu chụp lần lượt đúng 5 góc theo khung mẫu mờ (overlay):

| Bước | Vị trí chụp | Yêu cầu kỹ thuật |
| :---: | :--- | :--- |
| 1 | **Gầm trước** (Cản và Trục lái) | Flash bật mặc định; chụp rõ bánh xe và gầm trước. |
| 2 | **Gầm sau** (Bầu vi sai) | Flash bật mặc định; chụp rõ gầm sau, không để tối mờ. |
| 3 | **Hông trái** (Lốp và Bồn) | Lấy trọn thân trái, lốp và bồn. |
| 4 | **Hông phải** (Bình dầu và Lốp) | Lấy trọn thân phải, bình dầu và lốp. |
| 5 | **Táp lô & Đồng hồ ODO** | Chụp rõ cụm số công-tơ-mét (Km); AI tự động đọc OCR số Km để tài xế kiểm tra và xác nhận (hoặc sửa lại nếu OCR đọc nhầm). |

### 4.3. Trạng thái duyệt và xử lý khi bị Yêu cầu chụp lại

- **CHỜ ĐIỀU PHỐI DUYỆT**: Đã gửi đủ 5 ảnh, ứng dụng tự động đồng bộ trạng thái duyệt mỗi **30 giây/lần**.
- **ĐÃ DUYỆT NHẬN CHUYẾN**: Xe đủ điều kiện nhận đơn hàng trong tuần.
- **YÊU CẦU CHỤP LẠI**: Nếu ảnh mờ, sai góc hoặc lệch ODO, Điều phối sẽ yêu cầu chụp lại kèm ghi chú. Lúc này hệ thống **ẩn toàn bộ 5 ảnh cũ** và hiển thị thông báo **"5 ảnh chụp chưa đạt yêu cầu"** cùng lý do từ Điều phối — tài xế bấm chụp lại bộ 5 ảnh mới rõ nét hơn.

---

## 5. VẬN HÀNH CHUYẾN HÀNG (QUY TRÌNH GIAO HÀNG 4 BƯỚC)

Khi xe đã được Điều phối duyệt và được gán đơn hàng, chuyến đang chạy sẽ xuất hiện ngay trên màn hình **Lịch trình xe** với đầy đủ thông tin: mã đơn, khách hàng, sản phẩm, khối lượng tấn, điểm nhận và điểm giao.

Tài xế thực hiện đầy đủ **04 bước chụp chứng từ** theo đúng thực tế chuyến hàng:

| Bước | Tên bước trên App | Ảnh bắt buộc chụp | Hành vi tự động của hệ thống |
| :---: | :--- | :--- | :--- |
| **B1** | **B1. Vào nhà máy** | **Đồng hồ Taplo** | Ghi nhận thời điểm vào nhà máy, AI đọc chỉ số Km ODO lưu vào Lịch sử ODO, tự động đẩy thông báo + ảnh về nhóm Zalo OA khách hàng. |
| **B2** | **B2. Ra nhà máy** | **Phiếu cân** | Ghi nhận thời điểm rời nhà máy, AI OCR đọc mã lấy hàng, biển số, khối lượng (tấn/kg), tự động gửi phiếu cân vào nhóm Zalo OA khách hàng. |
| **B3** | **B3. Đến công trình** | **Đồng hồ Taplo** | Ghi nhận thời điểm đến điểm giao & chỉ số Km ODO, kiểm tra bán kính GPS (**nếu cách điểm giao > 2 km hệ thống sẽ yêu cầu xác nhận**), tự động đẩy Zalo OA. |
| **B4** | **B4. Giao hàng xong** | **Biên bản giao hàng** | Chụp phiếu/biên bản giao nhận có ký nhận, tự động đẩy về nhóm Zalo OA khách hàng. Hoàn thành đủ 4/4 bước, đơn hàng chuyển sang trạng thái **Hoàn thành**. |

**Lưu ý khi thực hiện chuyến:**

- Nếu thời gian chờ xả hàng tại công trình vượt quá **120 phút**, hệ thống nhắc chọn **Nguyên nhân chờ** từ danh mục quy định.
- Trường hợp đơn hàng đã chuyển **Hoàn thành**, ứng dụng khóa không cho gửi thêm ảnh. Nếu cần bổ sung hoặc chụp lại ảnh sai, liên hệ Điều phối **mở lại trạng thái đơn**.
- Nếu mất sóng 3G/4G tại công trình, tài xế vẫn chụp bình thường; ứng dụng lưu tạm mốc giờ thiết bị và tự đồng bộ khi có mạng trở lại.

---

## 6. NGHIỆP VỤ ĐỀ XUẤT ĐỔ DẦU, MỞ MÃ QR 1 LẦN VÀ NGHIỆM THU

Ngay dưới khối Kiểm tra xe trên màn hình **Lịch trình xe** có 3 nút tác vụ nhanh (xếp 1 cột): **Đổ dầu**, **Báo hỏng / Chạy lại**, **Báo nghỉ**.

Quy trình đổ dầu gồm **03 giai đoạn bắt buộc**:

### Giai đoạn 1 — Gửi Đề xuất Đổ dầu (Trước khi vào trạm)

1. Bấm nút **Đổ dầu** trên màn hình **Lịch trình xe**.
2. Chọn **Cây dầu / Trạm nhiên liệu** dự kiến ghé đổ (và nhập ghi chú nếu cần).
3. Bắt buộc bấm chụp **Ảnh Đồng hồ Taplo (trước khi đổ)**. Hệ thống chạy AI OCR đọc số Km ODO thực tế ngay thời điểm xin đổ (vì xe đã di chuyển thêm từ sau lần kiểm tra tuần).
4. Kiểm tra lại số Km hiển thị và bấm **Gửi đề xuất đổ dầu**. Trạng thái chuyển sang **Đang chờ điều phối duyệt**.

### Giai đoạn 2 — Nhận và quét Mã QR Cây dầu (Hiệu lực 1 lần)

1. Khi Điều phối viên bấm **Duyệt**, màn hình **Lịch trình xe** của tài xế sẽ hiện thẻ màu nổi bật **ĐÃ DUYỆT - MỞ MÃ QR 1 LẦN** kèm hình ảnh **Mã QR cố định của cây dầu** gắn đúng biển số xe.
2. Đưa mã QR này cho nhân viên cây dầu quét để bơm nhiên liệu (khi đổ bình lớn trong cùng lượt vào trạm có thể quét bơm nhiều lần liên tiếp cho tới khi đầy).
3. Hệ thống hiển thị rõ quy tắc kiểm soát:
   > *"Lưu ý: Mã QR này chỉ có hiệu lực sử dụng cho 01 lần vào cây dầu (theo 01 lần phê duyệt đề xuất)."*
   Không được lưu ảnh chụp màn hình Mã QR để tự ý đổ dầu khi chưa gửi đề xuất và chưa có phê duyệt.

### Giai đoạn 3 — Nghiệm thu sau khi đổ dầu xong

1. Ngay sau khi bơm xong tại cây dầu, bấm nút **Nghiệm thu đổ dầu** ngay trên thẻ đề xuất đang duyệt (hoặc bấm lại nút **Đổ dầu**).
2. Bắt buộc chụp đủ **02 ảnh chứng từ**:
   - **Ảnh Đồng hồ Taplo (sau khi đổ)**.
   - **Ảnh Phiếu nhận dầu / Hóa đơn cây dầu** (chụp rõ số lít, thành tiền, biển số).
3. Nhập/xác nhận **Số lít thực tế đã đổ** (hệ thống cũng chạy AI OCR tự đối chiếu số lít và ODO).
4. Bấm **Hoàn tất nghiệm thu**. Hệ thống đóng lượt đổ, **tự động ẩn Mã QR** và lưu vào mục **Lịch sử đổ dầu**.

---

## 7. BÁO HỎNG / CHẠY LẠI VÀ BÁO NGHỈ CÓ PHÊ DUYỆT

### 7.1. Báo hỏng xe và Chạy lại sau sửa chữa

1. Khi xe gặp sự cố kỹ thuật (ở bất kỳ lúc nào hoặc ngay trong lúc chụp 5 ảnh kiểm tra xe), bấm nút **Báo hỏng**.
2. Chọn 1 trong 6 hạng mục hư hỏng: **Lốp xe**, **Rò rỉ dầu mỡ**, **Hệ thống nhíp**, **Bồn chứa / van xả**, **Điện**, **Khác**.
3. Chụp ảnh cận cảnh vị trí hư hỏng và nhập mô tả ngắn gọn.
4. Bấm gửi: thông báo chuyển ngay tới Điều phối và Kỹ thuật. Xe chuyển sang trạng thái **Báo hỏng** (tạm khóa nhận chuyến).
5. Khi xe đã được khắc phục xong và đủ điều kiện vận hành, nút **Báo hỏng** đổi thành **Chạy lại** — bấm **Chạy lại** và xác nhận để đưa xe trở lại trạng thái hoạt động bình thường.

### 7.2. Gửi yêu cầu Báo nghỉ (có phê duyệt)

1. Khi cần xin nghỉ (nghỉ phép, nghỉ bảo dưỡng cá nhân...), bấm nút **Báo nghỉ** trên màn hình **Lịch trình xe**.
2. Chọn **Ngày bắt đầu nghỉ**, **Ngày dự kiến đi làm lại** và nhập **Lý do báo nghỉ** (không bắt buộc).
3. Bấm **Gửi yêu cầu Báo nghỉ**. Trạng thái Báo nghỉ **chỉ có hiệu lực sau khi Điều phối hoặc Quản lý bấm Duyệt**.
4. Nếu đổi kế hoạch khi yêu cầu còn đang chờ duyệt, tài xế bấm **Hủy yêu cầu Báo nghỉ**.
5. Khi yêu cầu đã được duyệt:
   - Hệ thống tự động chuyển xe sang trạng thái nghỉ đúng vào ngày bắt đầu nghỉ và tự mở lại xe vào ngày đi làm lại.
   - Nếu tài xế muốn quay lại làm việc sớm hơn dự kiến, bấm nút kích hoạt trở lại hoạt động ngay trên màn hình Lịch trình xe.

---

## 8. NHẮC NHỞ TỰ ĐỘNG VÀ CHỈ SỐ TUÂN THỦ

Hệ thống chạy nền tự động gửi thông báo đẩy nhắc tài xế trong các tình huống sau:

| Tình huống phát hiện | Phản hồi của hệ thống |
| :--- | :--- |
| Xe di chuyển quá **500 m** (theo GPS) khi chưa có bộ 5 ảnh kiểm tra hợp lệ | Gửi thông báo đẩy ngay, ghi nhận 1 lần vi phạm "chạy chưa kiểm tra" và báo Điều phối. |
| Xe dừng trong vùng điểm giao **15 phút / 30 phút** chưa chụp mốc Đến công trình | Nhắc lần 1 (15 phút); nhắc lần 2 (30 phút) và hiển thị cảnh báo lên màn hình Điều phối. |
| Đã đến điểm giao quá **120 phút** chưa hoàn tất giao hàng | Nhắc tài xế chọn nguyên nhân chờ; quá **240 phút** báo Điều phối và Trưởng bộ phận. |
| Quá **60 phút** sau giờ cân chưa gửi phiếu cân | Nhắc tài xế chụp gửi phiếu cân. |
| Giao ca lúc **07:00 và 19:00** | Gộp toàn bộ mốc/chứng từ còn thiếu thành 01 thông báo nhắc. |
| Không phản hồi sau **02 lần nhắc** | Tự tạo sự cố "Tài xế không liên lạc được" chuyển Điều phối trực ca xử lý. |

Cuối tháng, hệ thống tổng hợp **Báo cáo Tuân thủ** (tỷ lệ đủ ảnh kiểm tra, số lần vi phạm, số lần nhắc) làm căn cứ xét phụ cấp tuân thủ (100% / 50% / 0%).

---

## 9. CÂU HỎI THƯỜNG GẶP (FAQ)

**Hỏi: Tôi đã chụp đủ 5 ảnh Thứ Bảy nhưng sao vẫn chưa thấy đơn hàng mới?**  
Đáp: Bộ 5 ảnh phải được Điều phối viên bấm **Duyệt Nhận Chuyến**. Ứng dụng tự kiểm tra lại mỗi 30 giây; nếu chờ lâu quá 5 phút hoặc thấy thông báo *"5 ảnh chụp chưa đạt yêu cầu"*, hãy kiểm tra lại ghi chú yêu cầu chụp lại hoặc gọi Điều phối trực ca.

**Hỏi: Tại sao tôi bấm nút Đổ dầu mà không thấy Mã QR cây dầu?**  
Đáp: Mã QR chỉ hiển thị sau khi tài xế chụp ảnh Taplo gửi đề xuất **và** Điều phối đã bấm **Duyệt**. Sau khi bạn chụp nghiệm thu đổ dầu xong, mã QR cũng sẽ tự động ẩn đi.

**Hỏi: AI đọc sai số Km trên ảnh đồng hồ Taplo thì xử lý thế nào?**  
Đáp: Ngay trước khi bấm xác nhận gửi (ở bước 5 kiểm tra xe, đề xuất đổ dầu hoặc giao hàng B1/B3), tài xế hoàn toàn có thể sửa lại đúng chữ số trên đồng hồ ODO. Nên chụp thẳng góc, đủ sáng và không bị lóa đèn để AI đọc chuẩn ngay từ đầu.

**Hỏi: Tôi bấm Báo nghỉ rồi nhưng vẫn thấy Điều phối gán đơn?**  
Đáp: Yêu cầu Báo nghỉ chỉ có hiệu lực sau khi Điều phối hoặc Quản lý bấm **Duyệt**, và có hiệu lực kể từ **Ngày bắt đầu nghỉ** đã đăng ký.

**Hỏi: Tôi quên mật khẩu đăng nhập thì sao?**  
Đáp: Liên hệ **Admin (Duy IT)** hoặc Điều phối để nhờ Admin đặt lại mật khẩu; sau khi đăng nhập lại, vào **Avatar -> Hồ sơ cá nhân** để tự đổi sang mật khẩu riêng.

---

## 10. LIÊN HỆ HỖ TRỢ

| Nhóm vấn đề | Đầu mối hỗ trợ |
| :--- | :--- |
| Duyệt 5 ảnh tuần, duyệt Đổ dầu mở QR, duyệt Báo nghỉ, điều đơn & mở lại đơn | **Điều phối viên trực ca** (Ca ngày `07:00 - 19:00`, Ca đêm `19:00 - 07:00`) |
| Lỗi ứng dụng, đặt lại mật khẩu, sai biển số xe gán mặc định | **Duy IT (Admin)** — `it@ximangsaomai.vn` |
| Sự cố kỹ thuật nặng, đưa xe vào xưởng | **Bộ phận Kỹ thuật (AZG / Kho)** qua chức năng Báo hỏng trên app |
