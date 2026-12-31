# Hướng dẫn cấu hình tự động ký Apple (`fastlane match`)

Mục tiêu: chấm dứt hoàn toàn việc xuất tay `.p12` / `.mobileprovision` và tránh bị revoke chứng chỉ lung tung.

## 1. Tạo 1 private Git repo rỗng để chứa chứng chỉ đã mã hóa
- Tạo repo private trên GitHub, ví dụ: `https://github.com/bienso629/saomai-ios-certs.git` (để rỗng, nhánh `main`).
- Không đẩy mã nguồn app vào repo này — chỉ để `fastlane match` lưu chứng chỉ và profile đã mã hóa AES.

## 2. Tạo Personal Access Token (PAT) cho repo chứng chỉ
- Vào **GitHub -> Settings -> Developer settings -> Personal access tokens -> Fine-grained tokens**.
- Chọn duy nhất repo `saomai-ios-certs`, quyền: **Contents: Read and write**.
- Mã hóa chuỗi `username:<PAT>` thành base64 một dòng:
  - Linux: `printf '%s' 'bienso629:<PAT>' | base64 -w0`
  - macOS: `printf '%s' 'bienso629:<PAT>' | base64 | tr -d '\n'`

## 3. Thêm 3 GitHub Secrets vào repo `bienso629/xesaomai`
Đường dẫn: `https://github.com/bienso629/xesaomai/settings/secrets/actions`

| Tên Secret | Giá trị |
| :--- | :--- |
| `MATCH_GIT_URL` | `https://github.com/bienso629/saomai-ios-certs.git` |
| `MATCH_PASSWORD` | Mật khẩu tự chọn để mã hóa/giải mã chứng chỉ (lưu giữ cẩn thận) |
| `MATCH_GIT_BASIC_AUTHORIZATION` | Chuỗi base64 của `bienso629:<PAT>` ở bước 2 |

*(Bộ secrets `APPSTORE_API_KEY_ID`, `APPSTORE_API_ISSUER_ID`, `APPSTORE_API_PRIVATE_KEY`, `APPLE_TEAM_ID` đã có sẵn từ trước.)*

## 4. Khởi tạo lần đầu trên GitHub Actions (không cần máy Mac)
1. Vào **Actions -> Build iOS & macOS -> Run workflow**.
2. Chọn nhánh `main`, đặt `match_mode` = **`init`**, bấm **Run workflow**.
3. `fastlane match` sẽ tự động đồng bộ/tạo chứng chỉ `Apple Distribution` và Provisioning Profile (`com.taxilogistics.driver.saomai`), mã hóa và đẩy lên repo private `saomai-ios-certs`, sau đó build `.ipa`, lưu artifact và đẩy lên TestFlight.

## 5. Vận hành về sau
- **Build hằng ngày (khi `push` lên `main`):** workflow chạy `match_mode = readonly`, chỉ kéo chứng chỉ đã lưu — không tạo chứng chỉ rác, không bao giờ chạm trần 3 cert của Apple.
- **Mỗi năm 1 lần (khi chứng chỉ sắp/đã hết hạn hoặc cần cấp lại):** vào **Run workflow**, chọn `match_mode` = **`renew`**.

## 6. Lưu ý nếu Apple báo chạm giới hạn 3 chứng chỉ Distribution
- Mở `https://developer.apple.com/account/resources/certificates/list`, kiểm tra các chứng chỉ `Apple Distribution` không còn dùng trước khi chạy `match_mode = init` hoặc `renew`.
- Sau khi `match` hoạt động ổn định, có thể xóa 2 secret cũ `IOS_DIST_CERT_P12_BASE64`, `IOS_DIST_CERT_PASSWORD`, `IOS_PROVISION_PROFILE_BASE64`, `MAC_PROVISION_PROFILE_BASE64` (hiện workflow vẫn giữ nhánh fallback cũ để không làm gián đoạn nếu chưa bật `MATCH_*`).
