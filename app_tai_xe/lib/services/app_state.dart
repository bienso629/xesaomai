import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/inspection_model.dart';
import '../models/trip_model.dart';
import '../models/breakdown_model.dart';
import '../models/reminder_model.dart';
import '../models/quanlyxe_model.dart';
import 'quanlyxe_service.dart';
import 'admin_service.dart';

enum UserRole {
  driver,
  manager,
}

class AppState extends ChangeNotifier {
  // Vai trò người dùng hiện tại (Mặc định mở Tổng quan Quản lý hoặc chuyển đổi với Tài xế)
  UserRole currentRole = UserRole.manager;

  // Phiên đăng nhập thực tế từ Backend API
  String? authToken;
  int? currentUserId;
  String? currentUsername;
  String? currentFullName;
  List<String> userRoles = [];

  // Thông tin hồ sơ cá nhân (đồng bộ từ GET /auth/me và PUT /me/profile)
  String? currentPhone;
  String? currentEmail;
  String? currentAddress;
  String? currentAvatarUrl;

  /// Bộ đếm phiên hồ sơ: tăng lên 1 mỗi khi lưu hồ sơ thành công.
  /// Các màn hình khác (vd: danh sách Tài khoản) dựa vào đó để tự làm mới.
  int profileVersion = 0;

  void setLoggedInUser({
    required String token,
    required int userId,
    required String username,
    required String fullName,
    required List<String> roles,
    String? phone,
    String? email,
    String? address,
    String? avatarUrl,
  }) {
    authToken = token;
    currentUserId = userId;
    currentUsername = username;
    currentFullName = fullName;
    userRoles = roles;
    currentPhone = phone;
    currentEmail = email;
    currentAddress = address;
    currentAvatarUrl = avatarUrl;
    currentDriverName = fullName;
    currentDriverId = "TX-${userId.toString().padLeft(4, '0')}";
    if (roles.contains('admin') || roles.contains('manager') || roles.contains('dispatcher') || roles.contains('mechanic') || username.toLowerCase() == 'admin') {
      currentRole = UserRole.manager;
    } else {
      currentRole = UserRole.driver;
    }
    ensureReadNotificationsLoaded();
    notifyListeners();
  }

  /// Tải hồ sơ cá nhân chi tiết từ server (GET /auth/me) và cập nhật AppState.
  Future<void> fetchMyProfile() async {
    try {
      final data = await AdminService.fetchMyProfile();
      if (data == null) return;
      currentUserId = (data['id'] is int) ? data['id'] as int : int.tryParse('${data['id'] ?? ''}');
      currentUsername = (data['username'] ?? currentUsername ?? '').toString();
      currentFullName = (data['full_name'] ?? '').toString();
      currentPhone = (data['phone'] ?? '').toString();
      currentEmail = (data['email'] ?? '').toString();
      currentAddress = (data['address'] ?? '').toString();
      currentAvatarUrl = (data['avatar_url'] ?? '').toString();
      if (data['roles'] is List && (data['roles'] as List).isNotEmpty) {
        userRoles = List<String>.from((data['roles'] as List).map((e) => e.toString()));
      }
      await ensureReadNotificationsLoaded();
      notifyListeners();
    } catch (e) {
      debugPrint('fetchMyProfile error: $e');
    }
  }

  /// Cập nhật hồ sơ cá nhân lên server (PUT /me/profile) và đồng bộ AppState.
  /// Trả về null nếu thành công, ngược lại trả về chuỗi thông báo lỗi.
  Future<String?> updateMyProfile({
    required String fullName,
    required String phone,
    required String email,
    required String address,
    String? avatarUrl,
  }) async {
    final body = <String, dynamic>{
      'full_name': fullName,
      'phone': phone,
      'email': email,
      'address': address,
      if (avatarUrl != null && avatarUrl.isNotEmpty) 'avatar_url': avatarUrl,
    };
    final res = await AdminService.updateMyProfile(body);
    if (res['success'] == true) {
      final data = res['data'];
      // Backend trả về {"status", "message", "profile": {...}} -> lấy 'profile' nếu có
      final Map profile = (data is Map && data['profile'] is Map)
          ? data['profile'] as Map
          : (data is Map ? data : <String, dynamic>{});
      currentFullName = (profile['full_name'] ?? fullName).toString();
      currentPhone = (profile['phone'] ?? phone).toString();
      currentEmail = (profile['email'] ?? email).toString();
      currentAddress = (profile['address'] ?? address).toString();
      if (avatarUrl != null && avatarUrl.isNotEmpty) {
        currentAvatarUrl = avatarUrl;
      }
      if (profile['avatar_url'] != null &&
          profile['avatar_url'].toString().trim().isNotEmpty) {
        currentAvatarUrl = profile['avatar_url'].toString();
      }
      profileVersion++; // Báo cho các màn hình khác biết hồ sơ vừa đổi
      notifyListeners();
      return null;
    }
    return (res['message'] ?? 'Không thể cập nhật hồ sơ.').toString();
  }

  void setRole(UserRole role) {
    currentRole = role;
    notifyListeners();
  }

  // Tài xế hiện tại
  String currentDriverId = "TX-8839";
  String currentDriverName = "Nguyễn Văn Hùng";
  String selectedPlate = "50H-891.21";
  VehicleType selectedVehicleType = VehicleType.howo;

  // Danh mục xe trực (Đồng bộ trực tiếp từ Bình Anh API)
  List<String> availableVehicles = ["50H-891.21", "50H-538.61", "50H-882.60", "51D-477.61", "51D-477.41"];
  List<QuanLyXeInfo> liveVehicles = [];
  QuanLyXeStatus? currentGpsStatus;
  Map<String, QuanLyXeStatus> allFleetVehiclesStatus = {};
  bool isLoadingGps = false;
  bool isLoadingFleetGps = false;

  // Trạng thái kiểm tra xe tuần (chu kỳ Thứ Bảy hàng tuần)
  DailyInspectionRecord? todayInspection;
  bool isInspectionCompleted = false;

  // Xe chỉ ĐỦ ĐIỀU KIỆN CHẠY khi Điều phối viên bấm "Duyệt Nhận Chuyến" trên server.
  // Tài xế gửi đủ 5 ảnh KHÔNG tự động kích hoạt trạng thái này.
  bool isApprovedByDispatcher = false;

  // Danh sách báo hỏng
  final List<BreakdownReport> breakdownReports = [];

  // Danh sách nhắc nhở
  final List<ReminderRecord> activeReminders = [];

  // Chuyến xe hiện tại
  TripMilestone? currentTrip;
  Map<String, dynamic>? activeOrder;

  // Lịch sử vi phạm & tuân thủ
  int uninspectedMoveViolations = 0;

  AppState() {
    currentTrip = null;
    initQuanLyXeData();
  }

  Future<void> initQuanLyXeData() async {
    isLoadingGps = true;
    notifyListeners();
    try {
      final vehicles = await QuanLyXeService.fetchVehicles();
      if (vehicles.isNotEmpty) {
        liveVehicles = vehicles;
        availableVehicles = vehicles.map((v) => v.plate).toList();
        if (!availableVehicles.contains(selectedPlate)) {
          selectedPlate = availableVehicles.first;
        }
      }
      await refreshCurrentVehicleGps();
      await refreshAllFleetGps();
    } catch (e) {
      debugPrint("initQuanLyXeData error: $e");
    } finally {
      isLoadingGps = false;
      notifyListeners();
    }
  }

  Future<void> refreshCurrentVehicleGps() async {
    isLoadingGps = true;
    notifyListeners();
    try {
      final status = await QuanLyXeService.fetchVehicleStatus(selectedPlate);
      if (status != null) {
        currentGpsStatus = status;
        if (status.driverName.isNotEmpty && status.driverName != 'Chưa gắn thẻ') {
          currentDriverName = status.driverName;
        }
      }
    } catch (e) {
      debugPrint("refreshCurrentVehicleGps error: $e");
    } finally {
      isLoadingGps = false;
      notifyListeners();
    }
  }

  Future<void> refreshAllFleetGps({bool force = false}) async {
    isLoadingFleetGps = true;
    notifyListeners();
    try {
      final statuses = await QuanLyXeService.fetchAllVehiclesStatus(forceRefresh: force);
      if (statuses.isNotEmpty) {
        allFleetVehiclesStatus = statuses;
        // Đồng bộ danh sách biển số từ cả 2 nguồn Vietmap + Bình Anh
        final mergedPlates = statuses.keys.toList()..sort();
        availableVehicles = mergedPlates;
        if (!availableVehicles.contains(selectedPlate) && availableVehicles.isNotEmpty) {
          selectedPlate = availableVehicles.first;
        }
        // Nếu xe đang chọn có trong danh sách statuses thì cập nhật luôn currentGpsStatus
        if (statuses.containsKey(selectedPlate)) {
          currentGpsStatus = statuses[selectedPlate];
        }
      }
    } catch (e) {
      debugPrint("refreshAllFleetGps error: $e");
    } finally {
      isLoadingFleetGps = false;
      notifyListeners();
    }
  }

  /// Đồng bộ chuyến hiện tại từ đơn hàng do Điều phối gắn sau khi xe đã được Duyệt Nhận Chuyến.
  /// Nếu xe chưa được duyệt nhận chuyến hoặc chưa có đơn hàng gắn cho xe -> currentTrip = null.
  void syncAssignedTripFromOrder(Map<String, dynamic>? order) {
    if (!isApprovedByDispatcher || order == null) {
      activeOrder = null;
      if (currentTrip != null) {
        currentTrip = null;
        notifyListeners();
      }
      return;
    }
    activeOrder = order;
    final String code = (order['order_code'] ?? '').toString().trim();
    if (code.isEmpty) {
      activeOrder = null;
      if (currentTrip != null) {
        currentTrip = null;
        notifyListeners();
      }
      return;
    }
    final String dest = (order['delivery_address'] ?? order['destination_name'] ?? 'Điểm giao khách hàng').toString().trim();
    final double dLat = double.tryParse('${order['delivery_lat'] ?? ''}') ?? 10.7500;
    final double dLng = double.tryParse('${order['delivery_lng'] ?? ''}') ?? 106.7500;

    final int? oid = order['id'] is int
        ? order['id'] as int
        : int.tryParse('${order['id'] ?? ''}');
    if (currentTrip == null ||
        currentTrip!.orderCode != code ||
        currentTrip!.vehiclePlate != selectedPlate) {
      currentTrip = TripMilestone(
        orderId: oid,
        orderCode: code,
        vehiclePlate: selectedPlate,
        destinationName: dest,
        destinationLat: dLat,
        destinationLng: dLng,
        rawOrder: order,
      );
    } else {
      currentTrip!.rawOrder = order;
      if (currentTrip!.orderId == null && oid != null) {
        currentTrip!.orderId = oid;
      }
    }
    double? parseDouble(dynamic raw) {
      if (raw is num) return raw.toDouble();
      return double.tryParse('${raw ?? ''}'.trim());
    }

    final pBefore = (order['pump_slip_before_photo_url'] ?? '').toString().trim();
    currentTrip!.pumpBeforePhotoUrl = pBefore.isNotEmpty ? pBefore : null;
    currentTrip!.pumpBeforeOdoKm = parseDouble(order['pump_slip_before_odo_km']);
    final pZalo = (order['pump_slip_before_zalo_status'] ?? '').toString().trim();
    currentTrip!.pumpBeforeZaloStatus = pZalo.isNotEmpty ? pZalo : null;

    final wPhoto = (order['weigh_slip_photo_url'] ?? '').toString().trim();
    currentTrip!.weighSlipPhotoUrl = wPhoto.isNotEmpty ? wPhoto : null;
    currentTrip!.weighTonnage = parseDouble(order['weigh_slip_tonnage']);
    final wZalo = (order['weigh_slip_zalo_status'] ?? '').toString().trim();
    currentTrip!.weighOrderStatus = wZalo.isNotEmpty ? wZalo : null;

    final aPhoto = (order['arrival_photo_url'] ?? '').toString().trim();
    currentTrip!.arrivalPhotoUrl = aPhoto.isNotEmpty ? aPhoto : null;
    currentTrip!.arrivalOdoKm = parseDouble(order['arrival_photo_odo_km']);
    final aZalo = (order['arrival_photo_zalo_status'] ?? '').toString().trim();
    currentTrip!.arrivalZaloStatus = aZalo.isNotEmpty ? aZalo : null;

    final dPhoto = (order['delivery_slip_photo_url'] ?? '').toString().trim();
    currentTrip!.deliverySlipPhotoUrl = dPhoto.isNotEmpty ? dPhoto : null;
    final dZalo = (order['delivery_slip_zalo_status'] ?? '').toString().trim();
    currentTrip!.deliveryZaloStatus = dZalo.isNotEmpty ? dZalo : null;
    if (order['has_breakdown'] == true) {
      currentTrip!.hasBreakdown = true;
      currentTrip!.breakdownReason = (order['breakdown_reason'] ?? '').toString();
      currentTrip!.breakdownPhotoUrl = (order['breakdown_photo_url'] ?? '').toString();
    }
    notifyListeners();
  }

  void setVehicle(String plate, VehicleType type) {
    selectedPlate = plate;
    selectedVehicleType = type;
    // Đổi xe thì reset kiểm tra đầu ngày và xóa chuyến của xe cũ cho đến khi đồng bộ lại
    currentTrip = null;
    isInspectionCompleted = false;
    isApprovedByDispatcher = false;
    todayInspection = null;
    refreshCurrentVehicleGps();
    notifyListeners();
  }

  // Cập nhật kết quả kiểm tra 5 ảnh tuần (Thứ Bảy)
  void completeDailyInspection({
    required List<PhotoMetadata> photos,
    required double ocrKm,
    required double confirmedKm,
    required bool isKmFlagged,
  }) {
    todayInspection = DailyInspectionRecord(
      id: "KT-${DateTime.now().millisecondsSinceEpoch}",
      date: DateTime.now(),
      vehiclePlate: selectedPlate,
      driverId: currentDriverId,
      vehicleType: selectedVehicleType,
      photos: photos,
      ocrKm: ocrKm,
      confirmedKm: confirmedKm,
      isKmFlagged: isKmFlagged,
      isCompleted: true,
      flagStatus: isKmFlagged ? 'Theo doi' : 'None',
    );
    isInspectionCompleted = true;
    // Tài xế mới chỉ gửi đủ 5 ảnh: reset cờ duyệt, chờ Điều phối bấm "Duyệt Nhận Chuyến"
    isApprovedByDispatcher = false;
    notifyListeners();
  }

  /// Ngày mở phiên Thứ Bảy của chu kỳ kiểm tra tuần hiện tại (chu kỳ T7 -> T6 kế tiếp).
  static DateTime inspectionCycleSaturday([DateTime? now]) {
    final DateTime ref = now ?? DateTime.now();
    final int daysSinceSaturday = (ref.weekday - DateTime.saturday) % 7;
    return DateTime(ref.year, ref.month, ref.day - daysSinceSaturday);
  }

  /// Đồng bộ trạng thái duyệt của Điều phối từ server về cho chu kỳ tuần hiện tại.
  /// Lượt chụp 5 ảnh Thứ Bảy hàng tuần được duyệt sẽ có hiệu lực chạy xe cả tuần
  /// (từ Thứ Bảy đến hết Thứ Sáu kế tiếp), thay vì duyệt lại mỗi ngày.
  /// Xe chỉ đủ điều kiện chạy khi server trả flag_status == 'approved'
  /// (tức Điều phối viên đã bấm "Duyệt Nhận Chuyến").
  Future<void> refreshInspectionApprovalStatus() async {
    try {
      final DateTime cycleSaturday = inspectionCycleSaturday();
      final String cycleStr =
          "${cycleSaturday.year.toString().padLeft(4, '0')}-${cycleSaturday.month.toString().padLeft(2, '0')}-${cycleSaturday.day.toString().padLeft(2, '0')}";
      final data = await AdminService.fetchInspections(
        date: cycleStr,
        plateNumber: selectedPlate,
      );
      bool approved = false;
      if (data.isNotEmpty) {
        // Chọn bản ghi kiểm tra có id lớn nhất (mới nhất) của biển số đang chọn
        Map<String, dynamic>? latest;
        int maxId = -1;
        for (final item in data) {
          if (item is! Map) continue;
          final rawId = item['id'];
          final int id = rawId is int ? rawId : (int.tryParse('$rawId') ?? -1);
          if (id > maxId) {
            maxId = id;
            latest = item as Map<String, dynamic>;
          }
        }
        final status = (latest?['flag_status'] ?? '').toString().trim().toLowerCase();
        approved = status == 'approved';
        // Xe đang "Tạm ngừng hoạt động" (Báo nghỉ): tài xế KHÔNG được nhận chuyến/đơn hàng
        // dù đã được Duyệt Nhận Chuyến. Chỉ mở lại khi Điều phối kích hoạt lại xe
        // hoặc Duyệt Nhận Chuyến mới (server tự kích hoạt lại xe khi duyệt).
        final String vehicleStatus = (latest?['vehicle_status'] ?? '').toString().trim().toLowerCase();
        if (vehicleStatus == 'inactive' || vehicleStatus == 'stopped') {
          approved = false;
        }
      }
      final bool completedToday = data.isNotEmpty;
      bool changed = false;
      if (isInspectionCompleted != completedToday) {
        isInspectionCompleted = completedToday;
        changed = true;
      }
      if (isApprovedByDispatcher != approved) {
        isApprovedByDispatcher = approved;
        changed = true;
      }
      if (!approved && currentTrip != null) {
        currentTrip = null;
        changed = true;
      }
      if (changed) {
        notifyListeners();
      }
    } catch (_) {
      // Lỗi mạng: giữ nguyên trạng thái hiện tại, không tự ý kích hoạt
    }
  }

  // Báo hỏng xe
  void addBreakdownReport(BreakdownCategory cat, String photoPath, String desc) {
    final report = BreakdownReport(
      id: "BH-${DateTime.now().millisecondsSinceEpoch}",
      timestamp: DateTime.now(),
      vehiclePlate: selectedPlate,
      driverId: currentDriverId,
      category: cat,
      photoPath: photoPath,
      description: desc,
      decision: "cho_duyet",
    );
    breakdownReports.add(report);
    notifyListeners();
  }

  // Điều phối duyệt báo hỏng
  void resolveBreakdown(String reportId, String decision, String handlerName) {
    final index = breakdownReports.indexWhere((r) => r.id == reportId);
    if (index != -1) {
      breakdownReports[index].decision = decision;
      breakdownReports[index].decisionBy = handlerName;
      breakdownReports[index].decisionTime = DateTime.now();
      notifyListeners();
    }
  }

  // Xử lý cờ bất thường
  void resolveInspectionFlag(String decision, String handlerName) {
    if (todayInspection != null) {
      todayInspection = DailyInspectionRecord(
        id: todayInspection!.id,
        date: todayInspection!.date,
        vehiclePlate: todayInspection!.vehiclePlate,
        driverId: todayInspection!.driverId,
        vehicleType: todayInspection!.vehicleType,
        photos: todayInspection!.photos,
        ocrKm: todayInspection!.ocrKm,
        confirmedKm: todayInspection!.confirmedKm,
        isKmFlagged: todayInspection!.isKmFlagged,
        isCompleted: todayInspection!.isCompleted,
        flagStatus: decision,
        flagHandler: "$handlerName (${DateTime.now().hour}:${DateTime.now().minute.toString().padLeft(2, '0')})",
      );
      notifyListeners();
    }
  }

  // Kiểm tra xe đang chọn có đang bị giữ bởi báo hỏng không
  bool isVehicleLockedByBreakdown([String? plateNumber]) {
    final target = (plateNumber ?? selectedPlate).trim();
    return breakdownReports.any(
      (b) =>
          (target.isEmpty || b.vehiclePlate == target) &&
          (b.decision == "cho_duyet" || b.decision == "vao_xuong"),
    );
  }

  // Mở khóa trạng thái báo hỏng cục bộ cho phương tiện khi tài xế bấm "Chạy lại" hoặc xe đã chuyển sang 'ready'
  void clearBreakdownLockForPlate(String plateNumber, {String? handlerName}) {
    final target = plateNumber.trim();
    bool changed = false;
    for (final b in breakdownReports) {
      if ((target.isEmpty || b.vehiclePlate == target) &&
          (b.decision == "cho_duyet" || b.decision == "vao_xuong")) {
        b.decision = "cho_chay";
        b.decisionBy = handlerName ?? currentDriverName;
        b.decisionTime = DateTime.now();
        changed = true;
      }
    }
    if (currentTrip != null && currentTrip!.hasBreakdown) {
      currentTrip!.hasBreakdown = false;
      changed = true;
    }
    if (changed) {
      notifyListeners();
    }
  }

  // Mốc giờ chuyến: ĐẾN ĐIỂM GIAO
  bool recordArrival({required double lat, required double lng, required bool forceConfirm}) {
    if (currentTrip == null) return false;

    // Tính khoảng cách tới đích
    final distKm = _calculateDistanceKm(lat, lng, currentTrip!.destinationLat, currentTrip!.destinationLng);
    if (distKm > 2.0 && !forceConfirm) {
      return false; // Cần popup xác nhận nếu cách xa > 2km
    }

    currentTrip!.arrivedTime = DateTime.now();
    currentTrip!.arrivedLat = lat;
    currentTrip!.arrivedLng = lng;
    currentTrip!.arrivedSource = "app";
    notifyListeners();
    return true;
  }

  // B1. Vào nhà máy: chụp Đồng hồ taplo (kèm GPS & ODO)
  void recordPumpBeforePhoto({required String photoUrl, double? odoKm}) {
    if (currentTrip == null) return;
    currentTrip!.pumpBeforePhotoUrl = photoUrl;
    if (odoKm != null && odoKm > 0) {
      currentTrip!.pumpBeforeOdoKm = odoKm;
    }
    currentTrip!.pumpBeforeTime = DateTime.now();
    notifyListeners();
  }

  // B2. Ra nhà máy: chụp Phiếu cân (kèm GPS, mã, tấn)
  void recordWeighSlip({
    required String photoUrl,
    double? tonnage,
    required DateTime weighTime,
  }) {
    if (currentTrip == null) return;
    currentTrip!.weighSlipPhotoUrl = photoUrl;
    if (tonnage != null) {
      currentTrip!.weighTonnage = tonnage;
    }
    currentTrip!.weighTime = weighTime;
    currentTrip!.weighOrderStatus = "pending";
    notifyListeners();
  }

  // B3. Đến công trình: chụp Đồng hồ taplo (kèm GPS & ODO)
  void recordArrivalPhoto({required String photoUrl, double? odoKm}) {
    if (currentTrip == null) return;
    currentTrip!.arrivalPhotoUrl = photoUrl;
    if (odoKm != null && odoKm > 0) {
      currentTrip!.arrivalOdoKm = odoKm;
    }
    currentTrip!.arrivalTime = DateTime.now();
    notifyListeners();
  }

  // B4. Giao hàng xong: chụp Biên bản giao hàng -> tự động chuyển đơn sang Hoàn thành
  void recordDeliverySlip({required String photoUrl}) {
    if (currentTrip == null) return;
    currentTrip!.deliverySlipPhotoUrl = photoUrl;
    currentTrip!.deliveryTime = DateTime.now();
    currentTrip!.deliveryZaloStatus = "pending";
    if (currentTrip!.rawOrder != null) {
      currentTrip!.rawOrder = {
        ...currentTrip!.rawOrder!,
        'delivery_slip_photo_url': photoUrl,
        'status': 'completed',
      };
    }
    notifyListeners();
  }

  // Kích hoạt mô phỏng nhắc nhở nền
  void triggerReminder(ReminderType type, String message) {
    activeReminders.insert(
      0,
      ReminderRecord(
        id: "REM-${DateTime.now().millisecondsSinceEpoch}",
        type: type,
        driverId: currentDriverId,
        vehiclePlate: selectedPlate,
        attemptCount: 1,
        sentTime: DateTime.now(),
        message: message,
      ),
    );
    if (type == ReminderType.movingWithoutInspection) {
      uninspectedMoveViolations++;
    }
    notifyListeners();
  }

  // Tính khoảng cách Haversine sơ bộ
  double _calculateDistanceKm(double lat1, double lon1, double lat2, double lon2) {
    const p = 0.017453292519943295;
    final a = 0.5 - cos((lat2 - lat1) * p) / 2 +
        cos(lat1 * p) * cos(lat2 * p) * (1 - cos((lon2 - lon1) * p)) / 2;
    return 12742 * asin(sqrt(a));
  }

  // =========================================================================
  // QUẢN LÝ TRẠNG THÁI ĐÃ ĐỌC / CHƯA ĐỌC THÔNG BÁO REALTIME HEADER
  // =========================================================================
  Set<String> readNotificationIds = {};
  bool _notifStorageLoaded = false;
  bool _notifInitialSeeded = false;
  String _loadedNotifUserKey = '';

  String get _currentNotifUserSuffix {
    final u = (currentUsername ?? '').trim().toLowerCase();
    if (u.isNotEmpty) return u;
    if (currentUserId != null && currentUserId! > 0) return 'uid_$currentUserId';
    return 'default';
  }

  String get _notifReadIdsKey => 'notif_read_ids_v1_$_currentNotifUserSuffix';
  String get _notifSeededFlagKey => 'notif_seeded_v1_$_currentNotifUserSuffix';

  bool get isNotifStorageReady =>
      _notifStorageLoaded && _loadedNotifUserKey == _currentNotifUserSuffix;
  bool get isNotifInitialSeeded => _notifInitialSeeded;

  Future<void> ensureReadNotificationsLoaded() async {
    final suffix = _currentNotifUserSuffix;
    if (_notifStorageLoaded && _loadedNotifUserKey == suffix) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedList = prefs.getStringList(_notifReadIdsKey) ?? const [];
      final seeded = prefs.getBool(_notifSeededFlagKey) ?? false;
      readNotificationIds = savedList.toSet();
      _notifInitialSeeded = seeded;
      _loadedNotifUserKey = suffix;
      _notifStorageLoaded = true;
      notifyListeners();
    } catch (e) {
      debugPrint('ensureReadNotificationsLoaded error: $e');
    }
  }

  Future<void> _persistReadNotifications() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      List<String> list = readNotificationIds.toList();
      if (list.length > 3000) {
        list = list.sublist(list.length - 3000);
        readNotificationIds = list.toSet();
      }
      await prefs.setStringList(_notifReadIdsKey, list);
      await prefs.setBool(_notifSeededFlagKey, _notifInitialSeeded);
    } catch (e) {
      debugPrint('_persistReadNotifications error: $e');
    }
  }

  /// Khởi tạo thông minh cho lần đầu tiên nâng cấp:
  /// Tự động đánh dấu các bản tin lịch sử từ các ngày trước hôm nay là Đã đọc
  /// để loại bỏ hoàn toàn tình trạng cộng dồn tin cũ gây hiểu nhầm trên badge chuông.
  Future<void> seedHistoricalNotificationsIfNeeded(
      List<Map<String, dynamic>> reports) async {
    await ensureReadNotificationsLoaded();
    if (_notifInitialSeeded || reports.isEmpty) return;

    final now = DateTime.now();
    final startOfToday = DateTime(now.year, now.month, now.day);

    for (final r in reports) {
      final id = (r['id'] ?? '').toString();
      final ts = r['timestamp'];
      if (id.isEmpty) continue;
      if (ts is DateTime && ts.isBefore(startOfToday)) {
        readNotificationIds.add(id);
      }
    }
    _notifInitialSeeded = true;
    notifyListeners();
    await _persistReadNotifications();
  }

  bool isNotificationRead(String id) {
    return readNotificationIds.contains(id);
  }

  Future<void> markNotificationRead(String id) async {
    if (id.isEmpty || readNotificationIds.contains(id)) return;
    readNotificationIds.add(id);
    _notifInitialSeeded = true;
    notifyListeners();
    await _persistReadNotifications();
  }

  Future<void> toggleNotificationRead(String id) async {
    if (id.isEmpty) return;
    if (readNotificationIds.contains(id)) {
      readNotificationIds.remove(id);
    } else {
      readNotificationIds.add(id);
    }
    _notifInitialSeeded = true;
    notifyListeners();
    await _persistReadNotifications();
  }

  Future<void> markAllNotificationsRead(Iterable<String> ids) async {
    bool changed = false;
    for (final id in ids) {
      if (id.isNotEmpty && readNotificationIds.add(id)) {
        changed = true;
      }
    }
    if (!_notifInitialSeeded) {
      _notifInitialSeeded = true;
      changed = true;
    }
    if (changed) {
      notifyListeners();
      await _persistReadNotifications();
    }
  }
}
