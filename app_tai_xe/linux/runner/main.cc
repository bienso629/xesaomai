#include <cstdlib>
#include <cstring>
#include <string>
#include <unistd.h>

#include "my_application.h"

namespace {

// Trên Linux dùng GPU NVIDIA proprietary driver (dòng 580+ trên Ubuntu),
// backend Skia OpenGL mặc định của Flutter có thể gây lỗi NVRM Xid 32 làm mất
// toàn bộ chữ và Material Icons (hỏng Glyph Atlas). Trong khi đó, ép sang Mesa
// llvmpipe (CPU software GL) quá chậm ở độ phân giải 4K dẫn tới timeout khung
// hình OpenGL và segfault trong memcpy khi phóng to cửa sổ.
// Bật Impeller OpenGL qua FLUTTER_ENGINE_SWITCH_* giúp giữ tăng tốc GPU phần
// cứng mượt mà và tránh cả hai lỗi trên. Có thể tắt bằng APP_USE_SKIA=1.
void ConfigureNvidiaImpellerWorkaround() {
  const char* force_skia = std::getenv("APP_USE_SKIA");
  if (force_skia != nullptr && std::strcmp(force_skia, "1") == 0) {
    return;
  }

  const bool has_nvidia = (access("/dev/nvidiactl", F_OK) == 0) ||
                          (access("/proc/driver/nvidia/version", F_OK) == 0);
  if (!has_nvidia) {
    return;
  }

  int count = 0;
  if (const char* raw_count = std::getenv("FLUTTER_ENGINE_SWITCHES")) {
    count = std::atoi(raw_count);
    if (count < 0) {
      count = 0;
    }
  }

  bool updated = false;
  for (int i = 1; i <= count; ++i) {
    const std::string key = "FLUTTER_ENGINE_SWITCH_" + std::to_string(i);
    const char* val = std::getenv(key.c_str());
    if (val != nullptr &&
        (std::strcmp(val, "enable-impeller=false") == 0 ||
         std::strcmp(val, "enable-impeller=true") == 0 ||
         std::strcmp(val, "enable-impeller") == 0)) {
      setenv(key.c_str(), "enable-impeller=true", 1);
      updated = true;
      break;
    }
  }

  if (!updated) {
    const int next_index = count + 1;
    const std::string key =
        "FLUTTER_ENGINE_SWITCH_" + std::to_string(next_index);
    setenv(key.c_str(), "enable-impeller=true", 1);
    setenv("FLUTTER_ENGINE_SWITCHES", std::to_string(next_index).c_str(), 1);
  }
}

}  // namespace

int main(int argc, char** argv) {
  ConfigureNvidiaImpellerWorkaround();
  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, argv);
}
