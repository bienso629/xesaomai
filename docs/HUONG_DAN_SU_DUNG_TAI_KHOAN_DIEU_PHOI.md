# HƯỚNG DẪN SỬ DỤNG TÀI KHOẢN ĐIỀU PHỐI

Ứng dụng: **Hệ thống Quản lý Vận tải & App Điều hành Sao Mai (VinTrans)**  
Phiên bản ứng dụng: **v2.13.0** (Windows Desktop `.exe`/`.zip`, Linux Desktop, macOS, Android, iOS)  
Đối tượng áp dụng: **Điều phối viên** (vai trò `dispatcher`)  
Cập nhật lần cuối: **14/12/2026**

---

## 1. TỔNG QUAN VAI TRÒ ĐIỀU PHỐI

Điều phối viên là trung tâm điều hành trực tiếp toàn bộ chuyến hàng, trạng thái xe và chứng từ hiện trường. Công việc hàng ngày gồm 7 nhóm chính:

| Nhóm công việc | Nội dung cốt lõi |
| :--- | :--- |
| **1. Trực ca & Bàn giao ca** | Nhận ca trực tuyến (hỗ trợ nhiều điều phối viên đồng hành cùng lúc), theo dõi danh sách đang trực, bàn giao ca có ghi chú chi tiết cho ca sau. |
| **2. Duyệt 5 ảnh kiểm tra xe tuần & Báo hỏng** | Duyệt bộ 5 ảnh Thứ Bảy (**Duyệt Nhận Chuyến** hoặc **Yêu cầu chụp lại**); xử lý sự cố Báo hỏng (**Cho chạy** hoặc **Đưa vào xưởng**). |
| **3. Tiếp nhận Yêu cầu Zalo OA & Điều đơn 4 bước** | Đọc tự động yêu cầu đặt chuyến (số xe, số tấn, sản phẩm) từ nhóm Zalo OA khách hàng để tạo nhanh đơn hàng; giám sát đủ 4 bước chụp chứng từ (B1–B4), gửi lại Zalo khi lỗi mạng, mở lại đơn và xuất Excel. |
| **4. Duyệt Đề xuất Đổ dầu (Mở QR 1 lần) & Báo nghỉ** | Phê duyệt đề xuất đổ dầu kèm ảnh Taplo để mở Mã QR 1 lần cho xe; phê duyệt hoặc từ chối yêu cầu Báo nghỉ theo khoảng ngày của tài xế. |
| **5. Theo dõi Lịch sử ODO & Định mức** | Soi chuỗi Km ODO tổng hợp từ mọi nguồn chụp Taplo, kiểm tra cờ bất thường (lùi Km, lệch OCR > 20 km), chạy AI đọc lại ODO và đối chiếu định mức nhiên liệu / bảo dưỡng / thay lốp. |
| **6. Giám sát Bản đồ GPS & Đội xe** | Theo dõi vị trí đội xe thời gian thực hợp nhất từ **Vietmap + Bình Anh**, xem xe đang chạy / dừng / có đơn / Off, hỗ trợ đổi trạng thái xe và tra cứu Nhật ký hoạt động tài xế. |
| **7. Quản trị Hội thoại Zalo OA, Khách hàng & Điểm giao** | Theo dõi tin nhắn nhóm Zalo OA realtime, chạy AI duyệt phiếu cân/phiếu giao trong nhóm tự chốt **Hoàn thành** đơn; quản lý Khách hàng (gắn Group ID Zalo) và Điểm nhận/giao (Import Excel, Quét gợi ý GPS). |

---

## 2. ĐĂNG NHẬP, HỒ SƠ CÁ NHÂN VÀ CHUÔNG THÔNG BÁO REALTIME

### 2.1. Đăng nhập hệ thống

1. Mở ứng dụng **SaoMai Tài xế** trên máy tính Windows (bản cài đặt hoặc Portable), Linux, macOS hoặc điện thoại/máy tính bảng.
2. Nhập **Tên đăng nhập** (chỉ dùng Username) và **Mật khẩu**, bấm **Đăng nhập**.
3. Hệ thống tự nhận diện vai trò Điều phối và mở thẳng màn hình **Tổng Quan & Báo Cáo Tuân Thủ**.

### 2.2. Danh sách tài khoản Điều phối chuẩn (mật khẩu mặc định ban đầu: `123456`)

| STT | Họ và Tên | Tên đăng nhập | Số điện thoại | Mật khẩu mặc định |
| :---: | :--- | :--- | :---: | :---: |
| 1 | Nguyễn Văn Tân | `dieuphoi_nguyenvantan` | 0984549998 | `123456` |
| 2 | Vũ Hoàng Quân | `dieuphoi_vuhoangquan` | 0965778885 | `123456` |
| 3 | Triệu Thị Huệ | `dieuphoi_trieuthihue` | 0988498885 | `123456` |

**Lưu ý bảo mật:**

- Mỗi điều phối viên **bắt buộc dùng tài khoản riêng** để ghi nhận đúng lịch sử ca trực, người duyệt ảnh, người duyệt đổ dầu và người tạo đơn.
- Bấm vào **Ảnh đại diện (Avatar)** ở góc trên bên trái thanh điều hướng (Sidebar) để mở **Hồ sơ cá nhân**: tự đổi ảnh đại diện, cập nhật thông tin liên hệ và **đổi mật khẩu** ngay sau lần đăng nhập đầu tiên.

### 2.3. Chuông Thông báo Realtime (WebSocket)

Ở góc trên bên phải thanh tiêu đề luôn có biểu tượng **Chuông thông báo**:

- Kết nối WebSocket thời gian thực và đồng bộ định kỳ mỗi 15 giây, hiển thị ngay số lượng cảnh báo mới chưa đọc.
- Bấm vào chuông sẽ trượt ra bảng tổng hợp sự kiện từ 5 nguồn: **Kiểm tra xe 5 ảnh**, **Đơn hàng (B1–B4)**, **Đề xuất Đổ dầu**, **Báo hỏng xe**, **Yêu cầu Báo nghỉ** — bấm trực tiếp vào từng mục để kiểm tra hoặc xử lý.

---

## 3. CẤU TRÚC MENU VÀ PHẠM VI PHÂN QUYỀN CỦA ĐIỀU PHỐI

Trên máy tính (màn hình rộng >= 768 px), thanh điều hướng (Sidebar) ghim cố định bên trái và có nút thu gọn/mở rộng. Các mục Điều phối được phép truy cập gồm:

### 3.1. Các mục Điều phối ĐƯỢC truy cập

| Nhóm menu | Tên mục trên giao diện | Chức năng chính |
| :--- | :--- | :--- |
| **ĐIỀU HÀNH & TÀI XẾ** | **Bản đồ Giám sát GPS** | Giám sát tọa độ live hợp nhất **Vietmap + Bình Anh**, lọc 4 tab (`Đang chạy`, `Đang dừng`, `Đang có đơn`, `Off`). |
| | **Kiểm tra xe** | Duyệt 5 ảnh tuần Thứ Bảy, đối chiếu ảnh & cờ ODO, xử lý Báo hỏng. |
| | **Đơn hàng vận tải** | Tạo/sửa/xóa đơn, mở **Yêu cầu Zalo OA**, giám sát 4 bước chứng từ, gửi lại Zalo, xuất Excel. |
| | **Lịch sử ODO & Định mức** | Chuỗi Km OCR tổng hợp, phát hiện bất thường ODO, đối chiếu định mức nhiên liệu/nhớt/lốp, AI đọc lại ODO, xuất Excel. |
| **HỆ THỐNG QUẢN TRỊ DỰ ÁN** | **Tổng quan & Báo cáo** | Trực ca Điều phối, thẻ thống kê nhanh, khối duyệt Đổ dầu, khối duyệt Báo nghỉ, bảng LIVE realtime. |
| | **Khách hàng** | Danh sách khách hàng, gắn Group ID Zalo OA, xem điểm nhận/giao liên kết, Import Excel. |
| | **Điểm nhận / giao** | Kho/cảng/trạm gắn theo khách hàng, chọn tọa độ trên bản đồ Vietmap, Quét GPS 30 ngày gợi ý điểm, Import Excel. |
| | **Đội xe & Tài xế** | Theo dõi trạng thái đội xe, đổi trạng thái Báo nghỉ thay tài xế, xem Lịch sử đổ dầu theo xe (nút cảnh báo nhấp nháy), xem Lịch sử hoạt động tài xế, đồng bộ GPS đội xe. |
| **Cấu hình** | **Cấu hình Nhắc nhở nền** | Theo dõi ngưỡng nhắc GPS, thời gian chờ bồn, chạy kịch bản mô phỏng kiểm thử. |
| | **Cấu hình Zalo OA** | Bật/tắt kết nối Zalo OA, làm mới danh sách nhóm, mở **Hội thoại nhóm Zalo OA** trực tiếp, đồng bộ tin nhắn cũ, chạy AI duyệt phiếu chốt Hoàn thành đơn. |

### 3.2. Các mục Điều phối KHÔNG được truy cập (chỉ Admin / Ban Giám đốc)

- **Cây dầu & Đối soát** (quản trị danh mục trạm dầu và upload/import kho ảnh Mã QR cây dầu theo xe).
- **Sản phẩm & Vật liệu** (thêm/sửa/xóa danh mục sản phẩm).
- **Quản lý Tài khoản** (tạo/xóa/đặt lại mật khẩu tài khoản nhân viên).
- **Cấu hình Vai trò & Quyền** (chỉ **Admin**).
- **Cấu hình Proxy AI** (chỉ **Admin** và **Quản lý / Ban Giám đốc**).
- Chỉnh sửa dữ liệu số ODO / số lít đã nghiệm thu trên phiếu đổ dầu và **Đóng ca giúp điều phối khác** (chỉ **Admin**).

---

## 4. TRỰC CA ĐIỀU PHỐI (NHẬN CA - BÀN GIAO CA)

Khối **Điều phối viên Đang trực ca** nằm ngay đầu tab **Tổng quan & Báo cáo**:

1. **Nhận ca trực**:
   - Đầu ca (Ca ngày `07:00 - 19:00` hoặc Ca đêm `19:00 - 07:00`), bấm nút **Nhận ca trực**.
   - Chọn ca trực tương ứng, nhập ghi chú (nếu có) và xác nhận. Hệ thống cho phép **nhiều điều phối viên cùng nhận ca và đồng hành trực tuyến**.
   - *Lưu ý*: Nút **Nhận ca trực** chỉ hiển thị với tài khoản vai trò Điều phối.
2. **Bàn giao ca & Kết thúc**:
   - Cuối ca bấm **Bàn giao / Hết ca**.
   - Nhập rõ **Nội dung bàn giao / Ghi chú ca sau** (đơn đang chờ bơm, xe báo hỏng, yêu cầu đổ dầu/báo nghỉ tồn đọng, lưu ý khách hàng ưu tiên) rồi bấm **Xác nhận Bàn giao**.
3. **Tra cứu Nhật ký & Lịch sử ca trực**:
   - Bấm **Lịch sử ca trực** để lọc theo tên điều phối viên hoặc khoảng ngày nhằm kiểm tra lại nội dung bàn giao các ca trước.
   - Trường hợp quên kết thúc ca, nhờ **Admin** sử dụng chức năng **Đóng ca giúp**.

---

## 5. DUYỆT 5 ẢNH KIỂM TRA XE TUẦN VÀ XỬ LÝ BÁO HỎNG

Vào mục **Kiểm tra xe** trên thanh điều hướng:

### 5.1. Duyệt 5 ảnh kiểm tra xe (Chu kỳ Thứ Bảy hàng tuần)

1. Lọc danh sách lượt chụp theo **Chu kỳ tuần hiện tại (Thứ Bảy -> Thứ Sáu)**, theo ngày cụ thể, biển số xe hoặc trạng thái duyệt (`Chờ duyệt`, `Đã duyệt`, `Yêu cầu chụp lại`).
2. Bấm vào từng xe để kiểm tra bộ 5 ảnh (Gầm trước, Gầm sau, Hông trái, Hông phải, Táp lô/ODO):
   - Đối chiếu ảnh rõ nét, đúng góc chụp, có thấy bánh xe, không có vệt rò dầu hay hư hỏng mới.
   - Kiểm tra **Km OCR táp lô** so với Km lịch sử GPS (nếu lệch > **20 km**, hệ thống gắn **Cờ bất thường**).
3. Ra quyết định:
   - Bấm **Duyệt Nhận Chuyến**: Xe lập tức chuyển sang trạng thái **Đủ điều kiện chạy** trong suốt chu kỳ tuần (app tài xế tự đồng bộ trong tối đa 30 giây).
   - Bấm **Yêu cầu chụp lại**: Nhập rõ lý do vào ô ghi chú (ví dụ: *"Ảnh gầm sau tối"*, *"Ảnh táp lô mờ không đọc được Km"*). Hệ thống tự động **ẩn toàn bộ 5 ảnh cũ**, hiển thị dòng trạng thái **"5 ảnh chụp chưa đạt yêu cầu"** và gửi thông báo để tài xế chụp lại bộ mới.

### 5.2. Xử lý Báo hỏng xe từ tài xế

Khi tài xế gửi Báo hỏng (kèm ảnh cận cảnh và 1 trong 6 hạng mục hư hỏng), chuyến xe bị tạm giữ:

- Bấm **Cho chạy**: Áp dụng khi lỗi nhẹ không ảnh hưởng an toàn — mở khóa cho xe tiếp tục nhận chuyến.
- Bấm **Đưa vào xưởng**: Áp dụng khi lỗi ảnh hưởng an toàn/vận hành (nổ lốp, rò dầu, gãy nhíp, hỏng van xả...) — chuyển xe sang bảo dưỡng và điều phối xe khác đã duyệt 5 ảnh thay thế.

---

## 6. DUYỆT ĐỀ XUẤT ĐỔ DẦU (MỞ MÃ QR 1 LẦN) VÀ YÊU CẦU BÁO NGHỈ

### 6.1. Duyệt Đề xuất Đổ dầu & Mở Mã QR cây dầu 1 lần

Điều phối viên có thể duyệt nhanh tại khối **Đề xuất Đổ dầu** trên màn hình **Tổng quan & Báo cáo**, hoặc bấm nút **Lịch sử đổ dầu** (nút tự động **nhấp nháy cảnh báo** kèm số lượng đang chờ duyệt) tại tab **Đội xe & Tài xế**:

1. Mở chi tiết đề xuất ở trạng thái **Chờ duyệt**: kiểm tra biển số xe, cây dầu chọn đổ, **ảnh đồng hồ Taplo trước khi đổ** và chỉ số **Km OCR AI đọc được**.
2. Kiểm tra xem xe đó đã có **Mã QR cây dầu** gán sẵn trên hệ thống hay chưa (nếu chưa, báo Quản lý/Admin bổ sung tại mục Cây dầu & Đối soát).
3. Bấm **Duyệt** (kèm ghi chú nếu cần): App tài xế lập tức mở khóa hiển thị **Mã QR cây dầu** hiệu lực 1 lần cho xe đó.
4. Hoặc bấm **Từ chối** kèm lý do nếu đề xuất không hợp lý (ảnh Taplo mờ, xe mới đổ dầu chưa đủ định mức...).
5. Sau khi tài xế đổ xong và gửi **Nghiệm thu đổ dầu** (ảnh Taplo sau + ảnh Phiếu nhận dầu), kiểm tra đối chiếu số lít và cờ bất thường AI (nếu phát hiện lệch số liệu, báo **Admin** chỉnh sửa).

### 6.2. Duyệt Yêu cầu Báo nghỉ của tài xế

Tại khối **Yêu cầu Báo nghỉ** trên màn hình **Tổng quan & Báo cáo** (hoặc từ **Chuông thông báo Realtime**):

1. Xem biển số xe, tên tài xế, **Ngày bắt đầu nghỉ**, **Ngày đi làm lại** và **Lý do báo nghỉ**.
2. Bấm **Duyệt** hoặc **Từ chối**:
   - Khi bấm **Duyệt**, bộ lập lịch tự động của hệ thống sẽ tự chuyển xe sang trạng thái **Báo nghỉ** đúng ngày bắt đầu nghỉ (chặn gán đơn hàng mới) và tự động mở lại trạng thái **Sẵn sàng** đúng ngày tài xế quay lại làm việc.
3. Trường hợp tài xế gọi điện báo nghỉ đột xuất không tự bấm app, Điều phối vào tab **Đội xe & Tài xế**, đổi trực tiếp trạng thái xe ở cột **Trạng thái** sang **Báo nghỉ** hoặc **Sẵn sàng**.

---

## 7. QUẢN LÝ ĐƠN HÀNG VẬN TẢI VÀ TỰ ĐỘNG HÓA ZALO OA

Vào mục **Đơn hàng vận tải** trên thanh điều hướng:

### 7.1. Tiếp nhận Yêu cầu đặt chuyến tự động từ nhóm Zalo OA

Trên thanh công cụ tab **Đơn hàng vận tải**, bấm nút **Yêu cầu Zalo OA** (hiển thị huy hiệu màu đỏ báo số yêu cầu mới đang chờ xử lý):

1. Hệ thống tự động quét và bóc tách tin nhắn đặt hàng của khách trong các nhóm Zalo OA đã liên kết, hiển thị rõ: **Tên nhóm / Khách hàng**, **Số lượng xe**, **Số tấn**, **Sản phẩm gợi ý**, **Biển số xe (nếu khách tự chở)**, **Ngày giao** và nội dung tin nhắn gốc.
2. Bấm nút **Quét tin nhắn mới** (hoặc đồng bộ toàn bộ nhóm) để cập nhật yêu cầu mới nhất.
3. Với mỗi yêu cầu hợp lệ:
   - Bấm **Tạo đơn hàng**: Hộp thoại tạo đơn mở ra với **Khách hàng**, **Điểm nhận / Điểm giao liên kết**, **Sản phẩm**, **Khối lượng tấn**, **Loại vận chuyển** và **Ghi chú** đã được điền sẵn tự động — Điều phối chỉ cần chọn xe phù hợp và bấm lưu (nếu khách đặt nhiều xe, có thể tạo liên tiếp cho đủ số chuyến).
   - Bấm **Bỏ qua** nếu tin nhắn không phải yêu cầu đặt chuyến mới, hoặc bấm vào tên nhóm để mở thẳng **Hội thoại Zalo OA** xem đầy đủ ngữ cảnh trao đổi với khách.

### 7.2. Tạo, sửa, theo dõi 4 bước giao hàng và thao tác trên Đơn hàng

1. **Tạo đơn hàng thủ công**: Bấm **Tạo đơn hàng** -> Chọn Khách hàng (hệ thống tự lọc danh sách **Điểm nhận / Điểm giao** gắn với khách hàng đó) -> Chọn Sản phẩm, khối lượng -> Chọn **Xe** và **Tài xế** (hệ thống ưu tiên gợi ý các xe **Sẵn sàng** và **Đã duyệt 5 ảnh tuần**, tự chặn xe đang **Báo nghỉ** / **Ngừng hoạt động**).
2. **Bộ lọc đa tiêu chí**: Lọc theo khoảng ngày, Mã đơn, Sản phẩm, Biển số xe, Tài xế, Nơi nhận, Điểm giao, Loại xe, Trạng thái.
3. **Theo dõi đủ 4 ảnh chứng từ**: Xem trực tiếp bộ 4 ảnh (`B1. Vào nhà máy`, `B2. Ra nhà máy - Phiếu cân`, `B3. Đến công trình`, `B4. Giao hàng xong - Biên bản giao hàng`) cùng ảnh **Sửa chữa** (nếu có phát sinh trên chuyến).
4. **Gửi lại Zalo OA**: Nếu bước nào bị lỗi gửi tin nhắn Zalo do sự cố mạng tạm thời, bấm nút **Gửi lại Zalo** ngay trong chi tiết đơn để đẩy lại ảnh chứng từ vào đúng nhóm khách hàng.
5. **Mở lại đơn hàng**: Khi đơn đã ở trạng thái **Hoàn thành** nhưng tài xế chụp nhầm ảnh cần bổ sung, Điều phối sửa trạng thái đơn mở lại về **Đang vận chuyển** để mở khóa camera gửi ảnh cho tài xế.
6. **Xuất Excel**: Bấm nút **Xuất Excel** trên thanh công cụ để tải danh sách đơn hàng theo đúng bộ lọc đang chọn.

### 7.3. Hội thoại nhóm Zalo OA và AI tự duyệt phiếu chốt Hoàn thành đơn

Vào mục **Cấu hình -> Cấu hình Zalo OA** (hoặc mở từ hộp thoại Yêu cầu Zalo OA):

- Kiểm tra trạng thái kết nối Zalo OA (chỉ bật công tắc kết nối khi vận hành chính thức).
- Bấm mở **Hội thoại nhóm Zalo OA** để xem danh sách toàn bộ nhóm chat khách hàng và đọc tin nhắn thời gian thực.
- Bấm **Đồng bộ lịch sử tin nhắn** cho từng nhóm hoặc toàn bộ nhóm (sử dụng API GMF chính thức của Zalo OA).
- Có thể **nhắn tin trực tiếp** vào nhóm khách hàng, **đổi tên hiển thị nhóm** hoặc bấm nút **Kiểm tra phiếu bằng AI** trên ảnh phiếu cân/phiếu giao mà tài xế gửi thẳng vào nhóm Zalo:
  - Khi AI xác nhận ảnh là phiếu cân / phiếu giao hợp lệ khớp đúng chuyến hàng, hệ thống **tự động chuyển trạng thái đơn hàng tương ứng thành Hoàn thành** và ghi nhật ký đối soát.

---

## 8. LỊCH SỬ ODO, ĐỊNH MỨC VẬN HÀNH VÀ BẢN ĐỒ GPS

### 8.1. Tra cứu Lịch sử ODO & Đối chiếu Định mức

Vào mục **Lịch sử ODO & Định mức**:

- **Tab Chuỗi Lịch sử ODO**: Xem toàn bộ các mốc Km từ mọi lần chụp Taplo (Kiểm tra 5 ảnh, B1 Vào nhà máy, B3 Đến công trình, Đổ dầu trước/sau, Ghi nhận thủ công). Lọc theo Biển số, Loại nghiệp vụ, Khoảng ngày hoặc bật bộ lọc **Chỉ xem bất thường** (bắt tự động lỗi **lùi Km** hoặc **lệch Km xác nhận vs Km OCR > 20 km**).
- **AI đọc lại ODO**: Bấm nút đọc lại trên bất kỳ dòng nào có ảnh Taplo để hệ thống chạy lại Vision AI đối chiếu và cập nhật số Km chuẩn.
- **Tab Đối chiếu Định mức Vận hành**: Xem bảng tổng hợp theo từng xe gồm tiêu hao nhiên liệu thực tế (**L/100km**) so với định mức chuẩn, số Km còn lại tới kỳ **Thay nhớt / Bảo dưỡng** và kỳ **Thay lốp**; có thể cập nhật định mức từng xe hoặc bấm **Xuất Excel** tải báo cáo 2 sheet.

### 8.2. Bản đồ Giám sát GPS

Vào mục **Bản đồ Giám sát GPS**:

- Tự động hợp nhất vị trí xe live từ cả **Vietmap** và **Bình Anh**, làm mới mỗi **30 giây**.
- Chuyển đổi nhanh giữa 4 tab trạng thái: **Đang chạy**, **Đang dừng**, **Đang có đơn** và **Off** (xe đang Báo nghỉ / Ngừng hoạt động).
- Bấm vào từng biển số xe trong bảng bên để định vị ngay trên bản đồ, kiểm tra tốc độ, địa chỉ hiện tại và đơn hàng đang chạy.

### 8.3. Quản lý Khách hàng, Điểm nhận/giao và Đội xe

- **Khách hàng**: Thêm/sửa thông tin khách hàng, gắn đúng **Nhóm Zalo OA (Group ID)** để tự động định tuyến ảnh 4 bước giao hàng, hỗ trợ **Import Excel** theo mẫu chuẩn của công ty.
- **Điểm nhận / giao**: Thêm/sửa kho/cảng/công trình và gắn vào 1 hoặc nhiều khách hàng; bấm **Chọn trên bản đồ** để chấm tọa độ chính xác và đặt bán kính vùng điểm giao (mặc định phục vụ cảnh báo 2 km); dùng **Import Excel** (`DS DIEM VIETMAP.xlsx`) hoặc chạy **Quét gợi ý từ GPS 30 ngày** để duyệt nhanh các điểm xe thường xuyên ghé.
- **Đội xe & Tài xế**: Theo dõi toàn bộ xe nội bộ/thuê ngoài, đổi nhanh trạng thái Báo nghỉ/Hoạt động, bấm nút **Lịch sử đổ dầu** (nhấp nháy khi có đề xuất chờ duyệt) hoặc mở **Lịch sử hoạt động tài xế** để xem toàn bộ dòng thời gian thao tác của tài xế/xe.

---

## 9. CÂU HỎI THƯỜNG GẶP (FAQ)

**Hỏi: Tôi bấm Duyệt Nhận Chuyến rồi nhưng tài xế báo chưa thấy mở khóa?**  
Đáp: App tài xế tự động đồng bộ mỗi **30 giây**. Nếu quá 1–2 phút vẫn chưa hiện, kiểm tra xe đó có đang ở trạng thái **Báo hỏng** hoặc **Báo nghỉ** không, và nhắc tài xế kéo làm mới màn hình Lịch trình xe.

**Hỏi: Khi tạo đơn hàng, tại sao một số xe không xuất hiện hoặc không chọn được?**  
Đáp: Hệ thống chỉ cho phép gán đơn cho xe **Sẵn sàng** (không Báo nghỉ, không Báo hỏng, không Ngừng hoạt động) và đã **được duyệt bộ 5 ảnh trong chu kỳ tuần hiện tại**. Nếu xe chưa được gán tài xế mặc định, liên hệ **Admin / Quản lý** để gán trong mục Đội xe & Tài xế.

**Hỏi: Tài xế gửi ảnh phiếu giao vào nhóm Zalo thay vì chụp qua bước B4 trên app thì xử lý thế nào?**  
Đáp: Vào **Cấu hình Zalo OA -> Hội thoại nhóm Zalo OA**, mở nhóm khách hàng tương ứng. Hệ thống hỗ trợ AI tự động nhận diện ảnh phiếu cân/phiếu giao hợp lệ (hoặc bạn bấm nút kiểm tra phiếu trực tiếp trên tin nhắn ảnh đó) để tự động chuyển đơn hàng sang trạng thái **Hoàn thành**.

**Hỏi: Ảnh bước B2/B4 tài xế đã chụp nhưng không thấy gửi vào nhóm Zalo khách hàng?**  
Đáp: Kiểm tra 2 điểm: (1) Công tắc kết nối trong **Cấu hình Zalo OA** có đang Bật không; (2) Trong mục **Khách hàng**, khách hàng của đơn đó đã được gắn đúng **Group ID Zalo OA** chưa. Sau khi khắc phục, bấm **Gửi lại Zalo** ngay trên đơn hàng.

**Hỏi: Tôi quên không bấm Bàn giao ca cuối giờ thì làm sao?**  
Đáp: Nếu vẫn còn đăng nhập, bạn bấm **Bàn giao / Hết ca** như bình thường. Nếu không có máy tại thời điểm đó, báo **Admin** bấm **Đóng ca giúp** từ màn hình quản trị.

---

## 10. LIÊN HỆ HỖ TRỢ

| Nhóm vấn đề | Đầu mối hỗ trợ |
| :--- | :--- |
| Lỗi phần mềm, tài khoản, đặt lại mật khẩu, đóng ca hộ, phân quyền, cấu hình AI / API | **Duy IT (Admin)** — `it@ximangsaomai.vn` |
| Quản lý danh mục Cây dầu, nạp Mã QR cây dầu, Sản phẩm, chỉnh sửa số liệu đổ dầu | **Admin (Duy IT)** hoặc **Ban Giám đốc / Quản lý**: Cao Sông Lam (`0989077998`), Ngô Thị Kiều Oanh (`0969845554`) |
| Sự cố kỹ thuật phương tiện, quyết định đưa xe vào xưởng | **Bộ phận Kỹ thuật (AZG / Kho)** |
