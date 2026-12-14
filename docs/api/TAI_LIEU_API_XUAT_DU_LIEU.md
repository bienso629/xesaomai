# TÀI LIỆU ĐẶC TẢ KỸ THUẬT REST API TRÍCH XUẤT DỮ LIỆU (JSON & EXCEL)

- **Hệ thống**: Phần mềm Quản lý Vận tải & App Tài xế Sao Mai (VinTrans)
- **Căn cứ Hợp đồng**: Điều 6.3 và Phụ lục 01 (Mục 1, Mục 3, Mục 8, Mục 10) — Hợp đồng số `TADU/02/10/26`
- **Máy chủ Production**: `https://saomai-api.type.vn`
- **Định dạng đầu ra**: `JSON` (UTF-8, phân trang) và `Excel (.xlsx)`

---

## 1. CƠ CHẾ XÁC THỰC (HỖ TRỢ SONG SONG JWT & APP TOKEN)

Mọi endpoint dưới `/api/v1/export/*` hỗ trợ đồng thời **02 phương thức xác thực** để phục vụ cả người dùng quản trị trực tiếp lẫn phần mềm bên thứ ba (phần mềm kế toán, ERP, Power BI, Excel PowerQuery, script đồng bộ):

### Cách 1: Sử dụng App Token chuyên dụng (Khuyên dùng cho phần mềm thứ 3)
App Token là khóa truy cập dài hạn có tiền tố `sm_live_...`, không bị hết hạn sau 7 ngày như phiên đăng nhập người dùng và có thể thu hồi tức thì bất cứ lúc nào.

Truyền App Token qua **một trong các cách sau**:
- Header `X-App-Token: sm_live_<chuỗi_khóa>` *(Khuyên dùng)*
- Header `X-API-Key: sm_live_<chuỗi_khóa>`
- Header `Authorization: Bearer sm_live_<chuỗi_khóa>`

### Cách 2: Sử dụng JWT Bearer Token của tài khoản Quản trị / Điều phối
Đăng nhập qua `POST /api/v1/auth/login` bằng tài khoản thuộc vai trò `admin`, `manager` (Trưởng BP / TGĐ), `dispatcher` (Điều phối) hoặc `mechanic` (Kỹ thuật) để lấy `access_token`, sau đó truyền:
- Header `Authorization: Bearer <access_token>`

*(Lưu ý bảo mật: Tài khoản vai trò `driver` không được phép gọi nhóm API trích xuất dữ liệu toàn công ty).*

---

## 2. QUẢN LÝ KHÓA TÍCH HỢP APP TOKEN (DÀNH CHO ADMIN / QUẢN LÝ)

Chỉ tài khoản `admin` hoặc `manager` (xác thực qua JWT) mới có quyền khởi tạo và thu hồi App Token. Hệ thống chỉ lưu mã băm `SHA-256` trong CSDL, chuỗi khóa gốc chỉ hiển thị **duy nhất 01 lần** lúc tạo.

### 2.1. Tạo App Token mới
- **Method / URL**: `POST https://saomai-api.type.vn/api/v1/admin/app-tokens`
- **Headers**: `Authorization: Bearer <jwt_admin_hoac_manager>`, `Content-Type: application/json`
- **Body mẫu**:
```json
{
  "name": "Phần mềm Kế toán Sao Mai",
  "description": "Đồng bộ chuyến hàng, số tấn phiếu cân và số lít dầu",
  "expires_in_days": 365
}
```
*(Để `expires_in_days: null` nếu muốn khóa không giới hạn thời hạn cho tới khi chủ động thu hồi).*

- **Phản hồi `201 Created`**:
```json
{
  "id": 1,
  "name": "Phần mềm Kế toán Sao Mai",
  "token_prefix": "sm_live_9f31a0c2...",
  "scopes": ["export:read"],
  "is_active": true,
  "expires_at": "2027-12-13T11:30:00+07:00",
  "app_token": "sm_live_9f31a0c2e4b8...",
  "notice": "Lưu lại giá trị app_token ngay bây giờ. Hệ thống chỉ hiển thị chuỗi đầy đủ 01 lần duy nhất."
}
```

### 2.2. Liệt kê, Tạm khóa / Mở lại hoặc Thu hồi App Token
- **Liệt kê danh sách khóa** (kèm `usage_count`, `last_used_at`, `last_used_ip`):
  `GET /api/v1/admin/app-tokens`
- **Bật / tắt hoặc gia hạn khóa**:
  `PATCH /api/v1/admin/app-tokens/{token_id}` với body `{"is_active": false}` hoặc `{"expires_in_days": 180}`
- **Thu hồi khóa ngay lập tức**:
  `DELETE /api/v1/admin/app-tokens/{token_id}` (thêm `?hard_delete=true` nếu muốn xóa hẳn bản ghi).

---

## 3. DANH MỤC CÁC ENDPOINT XUẤT DỮ LIỆU (PHỤ LỤC 01 HỢP ĐỒNG)

Mọi endpoint dưới đây mặc định trả về **JSON**. Để tải trực tiếp tệp **Excel (`.xlsx`)**, chỉ cần thêm tham số `?format=excel` (hoặc gọi đường dẫn hậu tố `/excel`).

### 3.1. Tra cứu tự động danh mục API
- `GET /api/v1/export/catalog` — Trả danh sách toàn bộ tài nguyên, bộ lọc hỗ trợ và căn cứ Phụ lục 01.

### 3.2. Bảng nghiệp vụ vận hành (Mục 4, 5, 6, 7, 8 Phụ lục 01)

| Bảng Phụ lục 01 | Endpoint REST API (JSON) | Xuất Excel (`.xlsx`) | Tham số lọc chính |
|---|---|---|---|
| **Đơn hàng & Nhật ký giao hàng** (`ĐP_KH`, `Ma_so_nha_may`, 4 bước) | `GET /api/v1/export/orders` *(alias: `/delivery-logs`)* | `?format=excel` hoặc `/orders/excel` | `from_date`, `to_date`, `month` (`YYYY-MM`), `status`, `plate_number`, `customer_code`, `driver_id`, `search`, `limit`, `offset` |
| **Mốc giờ chuyến** (`MocChuyen`) | `GET /api/v1/export/trip-milestones` | `?format=excel` | `from_date`, `to_date`, `month`, `plate_number`, `customer_code`, `limit`, `offset` |
| **Phiếu cân & Phiếu giao** (`PhieuCan`, `PhieuGiao`) | `GET /api/v1/export/slips` | `?format=excel` | `from_date`, `to_date`, `month`, `slip_type` (`weigh_slip` / `delivery_slip`), `plate_number`, `customer_code` |
| **Kiểm tra 5 ảnh đầu ngày** (`KiemTraDauNgay`) | `GET /api/v1/export/daily-inspections` | `?format=excel` | `from_date`, `to_date`, `month`, `plate_number`, `driver_id`, `flag_status` (`approved` / `pending` / `rejected`) |
| **Báo hỏng & Sự cố** (`BaoHong`) | `GET /api/v1/export/breakdowns` | `?format=excel` | `from_date`, `to_date`, `month`, `plate_number`, `source` (`pre_trip` / `on_trip`) |
| **Cấp dầu & Đối soát** (`CapDau`) | `GET /api/v1/export/fuel-supplies` | `?format=excel` | `from_date`, `to_date`, `month`, `plate_number`, `status`, `gas_station_id` |
| **Tuân thủ tháng & Phụ cấp** (`TuanThuThang`) | `GET /api/v1/export/monthly-compliance` | `?format=excel` | `month` (`YYYY-MM`), `from_date`, `to_date`, `driver_id` |
| **Lịch sử Km ODO** | `GET /api/v1/export/odo-history` | `?format=excel` | `from_date`, `to_date`, `month`, `plate_number`, `source_type` |
| **Nhắc tự động** (`Nhac`) | `GET /api/v1/export/reminders` | `?format=excel` | `from_date`, `to_date`, `month`, `plate_number`, `driver_id` |
| **Nhật ký thao tác** (`NhatKyThaoTac`) | `GET /api/v1/export/activity-logs` | `?format=excel` | `from_date`, `to_date`, `month`, `plate_number`, `action`, `exclude_gps_ping` |
| **Nhật ký ca trực điều phối** | `GET /api/v1/export/dispatcher-shifts` | `?format=excel` | `from_date`, `to_date`, `month` |
| **Đề xuất báo nghỉ** | `GET /api/v1/export/rest-requests` | `?format=excel` | `from_date`, `to_date`, `month`, `plate_number`, `status` |

### 3.3. Bảng danh mục nền tảng (Mục 3 Phụ lục 01)

| Danh mục | Endpoint REST API (JSON) | Xuất Excel (`.xlsx`) |
|---|---|---|
| **Phương tiện & Đội xe (`DS_xe`)** | `GET /api/v1/export/vehicles` | `GET /api/v1/export/vehicles?format=excel` |
| **Tài xế & Người dùng** *(đã ẩn mật khẩu)* | `GET /api/v1/export/drivers` | `GET /api/v1/export/drivers?format=excel` |
| **Khách hàng & Nhóm Zalo OA** | `GET /api/v1/export/customers` | `GET /api/v1/export/customers?format=excel` |
| **Điểm nhận / Điểm giao** | `GET /api/v1/export/locations` | `GET /api/v1/export/locations?format=excel` |
| **Sản phẩm vận chuyển** | `GET /api/v1/export/products` | `GET /api/v1/export/products?format=excel` |
| **Cây dầu đối soát** | `GET /api/v1/export/gas-stations` | `GET /api/v1/export/gas-stations?format=excel` |

### 3.4. Báo cáo tổng hợp (Mục 10 Phụ lục 01) & Xuất trọn gói đa Sheet

- **Thời gian chờ tại điểm giao theo khách hàng & xe**:
  `GET /api/v1/export/reports/wait-time?month=2026-12` (thêm `&format=excel` để tải `.xlsx`)
- **Báo cáo kỹ thuật (hư hỏng đầu ngày & sửa dọc đường theo tháng, theo xe)**:
  `GET /api/v1/export/reports/technical?month=2026-12`
- **Báo cáo tổng hợp số lít cấp dầu theo xe & cây dầu**:
  `GET /api/v1/export/reports/fuel-summary?month=2026-12`
- **Xuất gộp 01 file Excel 05 Sheet toàn bộ nghiệp vụ Phụ lục 01**:
  `GET /api/v1/export/all/excel?month=2026-12`

---

## 4. VÍ DỤ TÍCH HỢP MẪU CHO PHẦN MỀM BÊN THỨ 3

### 4.1. Gọi bằng `curl`
```bash
# Lấy JSON danh sách đơn hàng đã hoàn thành trong tháng 12/2026
curl -sS "https://saomai-api.type.vn/api/v1/export/orders?month=2026-12&status=completed&limit=200" \
  -H "X-App-Token: sm_live_YOUR_APP_TOKEN"

# Tải file Excel trọn bộ 5 sheet Phụ lục 01 tháng 12/2026
curl -fLOJ "https://saomai-api.type.vn/api/v1/export/all/excel?month=2026-12" \
  -H "X-App-Token: sm_live_YOUR_APP_TOKEN"
```

### 4.2. Gọi bằng Python (Đồng bộ sang phần mềm Kế toán / ERP)
```python
import requests

API_BASE = "https://saomai-api.type.vn"
HEADERS = {"X-App-Token": "sm_live_YOUR_APP_TOKEN"}

resp = requests.get(
    f"{API_BASE}/api/v1/export/orders",
    params={"from_date": "2026-12-01", "to_date": "2026-12-31", "status": "completed", "limit": 1000},
    headers=HEADERS,
    timeout=30,
)
resp.raise_for_status()
payload = resp.json()
print("Tổng đơn hoàn thành:", payload["total"], "| Tổng KL cân (tấn):", payload["summary"]["total_weigh_slip_tons"])
for order in payload["items"]:
    print(order["order_code"], order["customer_code"], order["assigned_vehicle_plate"], order["weigh_slip_tonnage"])
```

### 4.3. Kết nối trực tiếp vào Microsoft Excel (Power Query)
1. Mở Excel -> vào thẻ **Data** -> **Get Data** -> **From Other Sources** -> **From Web** -> chọn **Advanced**.
2. **URL parts**: `https://saomai-api.type.vn/api/v1/export/orders?month=2026-12&format=excel`
3. **HTTP request header parameters**: điền tên header `X-App-Token` và giá trị `sm_live_...` -> bấm **OK** -> bấm **Refresh** bất kỳ lúc nào để cập nhật số liệu trực tiếp từ máy chủ Sao Mai.
