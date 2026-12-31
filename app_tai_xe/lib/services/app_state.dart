import 'dart:async';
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
import 'offline_delivery_queue_service.dart';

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
    unawaited(hydrateOfflineDeliveryState());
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

  // Chụp đủ 5 ảnh trong ngày Thứ Bảy là tự động đạt (không cần Điều phối duyệt).
  bool isApprovedByDispatcher = false;

  // Khóa dầu tự động nếu qua hết 23:59 ngày Thứ Bảy mà xe chưa chụp đủ 5 ảnh.
  bool isFuelLocked = false;
  String fuelLockReason = '';
  DateTime? inspectionDeadline;

  // Cờ yêu cầu chụp lại (flag_status == 'rejected') và lý do kèm theo
  bool isInspectionRetakeRequired = false;
  String inspectionRejectionReason = '';

  /// Cho phép chụp / chụp lại 5 ảnh tuần khi chưa đủ 5 ảnh trong chu kỳ
  /// hoặc khi bị yêu cầu chụp lại.
  bool get canCaptureWeeklyInspection =>
      isInspectionRetakeRequired ||
      (!isInspectionCompleted && !isApprovedByDispatcher);

  /// Hạn chót chụp đủ 5 ảnh trong chu kỳ tuần hiện tại: 23:59:59 Thứ Bảy.
  static DateTime inspectionCycleDeadline([DateTime? now]) {
    final DateTime sat = inspectionCycleSaturday(now);
    return DateTime(sat.year, sat.month, sat.day, 23, 59, 59);
  }

  /// Kiểm tra cục bộ (khi mất mạng) xem đã quá 23:59:59 Thứ Bảy chưa.
  static bool isPastSaturdayDeadline([DateTime? now]) {
    final DateTime ref = now ?? DateTime.now();
    return ref.isAfter(inspectionCycleDeadline(ref));
  }

  // Danh sách báo hỏng
  final List<BreakdownReport> breakdownReports = [];

  // Danh sách nhắc nhở
  final List<ReminderRecord> activeReminders = [];

  // Chuyến xe hiện tại
  TripMilestone? currentTrip;
  Map<String, dynamic>? activeOrder;

  // Hàng đợi offline cho quy trình chụp 4 ảnh giao hàng (B1 -> B4) & cache đơn hàng cục bộ
  final OfflineDeliveryQueueService offlineDeliveryQueue;
  bool isSyncingOfflineDeliveryQueue = false;
  int offlineDeliverySyncVersion = 0;
  bool _offlineHydratedForCurrentUser = false;
  String _offlineHydratedUserKey = '';
  bool _hasCachedDriverSnapshot = false;
  Future<void>? _inFlightApprovalSync;
  String _inFlightApprovalPlate = '';
  Timer? _offlineSyncTimer;

  bool get hasCachedDriverSnapshot => _hasCachedDriverSnapshot;

  // Lịch sử vi phạm & tuân thủ
  int uninspectedMoveViolations = 0;

  AppState({OfflineDeliveryQueueService? offlineDeliveryQueue})
    : offlineDeliveryQueue =
          offlineDeliveryQueue ?? OfflineDeliveryQueueService() {
    currentTrip = null;
  }

  @override
  void dispose() {
    _offlineSyncTimer?.cancel();
    _offlineSyncTimer = null;
    super.dispose();
  }

  /// Danh sách ảnh 4 bước giao hàng đang chờ gửi ngầm của tài xế hiện tại.
  List<OfflineDeliveryPhotoItem> get pendingDeliveryQueueItems =>
      offlineDeliveryQueue.itemsForUser(_currentNotifUserSuffix);

  /// Số lượng ảnh 4 bước giao hàng đang chờ gửi ngầm lên máy chủ.
  int get pendingDeliverySyncCount => pendingDeliveryQueueItems.length;

  /// Số lượng ảnh đang chờ gửi ngầm riêng của một đơn hàng.
  int pendingDeliverySyncCountForOrder(int? orderId) {
    if (orderId == null) return 0;
    return offlineDeliveryQueue
        .itemsForOrder(orderId, userKey: _currentNotifUserSuffix)
        .length;
  }

  /// Kiểm tra một bước giao hàng của đơn hàng có đang nằm trong hàng đợi offline hay không.
  bool hasPendingOfflineDeliveryStep(int? orderId, String photoType) {
    if (orderId == null) return false;
    return offlineDeliveryQueue.hasPendingStep(
      orderId,
      photoType,
      userKey: _currentNotifUserSuffix,
    );
  }

  /// Trộn tiến độ chụp ảnh đang chờ gửi ngầm lên một bản ghi đơn hàng (dùng cho Trang chính & Đơn hàng).
  Map<String, dynamic> applyOfflineOverlayToOrder(Map<String, dynamic> order) {
    return offlineDeliveryQueue.applyPendingOverlayToOrder(
      order,
      userKey: _currentNotifUserSuffix,
    );
  }

  void _ensureOfflineSyncTimer() {
    if (pendingDeliverySyncCount > 0) {
      _offlineSyncTimer ??= Timer.periodic(const Duration(seconds: 15), (_) {
        unawaited(syncOfflineDeliveryQueue());
      });
    } else {
      _offlineSyncTimer?.cancel();
      _offlineSyncTimer = null;
    }
  }

  /// Nạp lại hàng đợi ảnh 4 bước và đơn hàng đã cache dưới điện thoại (giữ nguyên dữ liệu khi mở app lúc mất mạng).
  Future<void> hydrateOfflineDeliveryState({bool forceReload = false}) async {
    final userKey = _currentNotifUserSuffix;
    if (!forceReload &&
        _offlineHydratedForCurrentUser &&
        _offlineHydratedUserKey == userKey &&
        offlineDeliveryQueue.isLoaded) {
      return;
    }

    await offlineDeliveryQueue.load();
    final snapshot = await offlineDeliveryQueue.loadDriverSnapshot(userKey);
    bool changed = false;
    _hasCachedDriverSnapshot = snapshot != null;

    if (snapshot != null && currentTrip == null && activeOrder == null) {
      if (snapshot.selectedPlate.isNotEmpty) {
        selectedPlate = snapshot.selectedPlate;
        changed = true;
      }
      if (!isApprovedByDispatcher && snapshot.isApprovedByDispatcher) {
        isApprovedByDispatcher = true;
        changed = true;
      }
      if (!isInspectionCompleted && snapshot.isInspectionCompleted) {
        isInspectionCompleted = true;
        changed = true;
      }
      if (!isInspectionRetakeRequired && snapshot.isInspectionRetakeRequired) {
        isInspectionRetakeRequired = true;
        inspectionRejectionReason = snapshot.inspectionRejectionReason;
        changed = true;
      }
      if (snapshot.activeOrder != null && isApprovedByDispatcher) {
        syncAssignedTripFromOrder(snapshot.activeOrder, persistSnapshot: false);
        changed = false; // syncAssignedTripFromOrder đã notifyListeners()
      }
    } else if (activeOrder != null) {
      syncAssignedTripFromOrder(activeOrder, persistSnapshot: false);
      changed = false;
    }

    _offlineHydratedForCurrentUser = true;
    _offlineHydratedUserKey = userKey;
    _ensureOfflineSyncTimer();
    if (changed || pendingDeliverySyncCount > 0) {
      notifyListeners();
    }
    if (pendingDeliverySyncCount > 0) {
      unawaited(syncOfflineDeliveryQueue());
    }
  }

  /// Lưu snapshot đơn hàng & trạng thái duyệt xe xuống bộ nhớ máy.
  Future<void> persistDriverOfflineSnapshot() async {
    final plate = selectedPlate.trim();
    if (plate.isEmpty) return;
    await offlineDeliveryQueue.saveDriverSnapshot(
      CachedDriverTripSnapshot(
        userKey: _currentNotifUserSuffix,
        selectedPlate: plate,
        isApprovedByDispatcher: isApprovedByDispatcher,
        isInspectionCompleted: isInspectionCompleted,
        isInspectionRetakeRequired: isInspectionRetakeRequired,
        inspectionRejectionReason: inspectionRejectionReason,
        activeOrder: activeOrder == null
            ? null
            : Map<String, dynamic>.from(activeOrder!),
        savedAt: DateTime.now(),
      ),
    );
  }

  /// Lưu ảnh bước giao hàng (B1..B4) xuống bộ nhớ bền vững của máy rồi thử gửi ngay.
  /// Nếu mất mạng hoặc mạng chập chờn, ảnh nằm lại hàng đợi cục bộ, UI tiến bước ngay
  /// và hệ thống tự động gửi ngầm khi có mạng lại cho đến khi thành công.
  Future<OfflineCaptureSubmitResult> submitDeliveryStepPhoto({
    required int orderId,
    required String orderCode,
    required String vehiclePlate,
    required String photoType,
    required String sourcePhotoPath,
    Map<String, dynamic>? orderData,
    String note = '',
    double? tonnage,
    String slipCode = '',
    double? odoKm,
    String location = '',
    required double gpsLat,
    required double gpsLng,
    required double gpsAccuracy,
    required String gpsCapturedAt,
  }) async {
    final result = await offlineDeliveryQueue.enqueueAndTrySync(
      userKey: _currentNotifUserSuffix,
      orderId: orderId,
      orderCode: orderCode,
      vehiclePlate: vehiclePlate,
      photoType: photoType,
      sourcePhotoPath: sourcePhotoPath,
      note: note,
      tonnage: tonnage,
      slipCode: slipCode,
      odoKm: odoKm,
      location: location,
      gpsLat: gpsLat,
      gpsLng: gpsLng,
      gpsAccuracy: gpsAccuracy,
      gpsCapturedAt: gpsCapturedAt,
    );

    if (result.syncedImmediately && result.serverOrder != null) {
      final serverOrder = result.serverOrder!;
      if (currentTrip?.orderId == orderId ||
          activeOrder?['id'] == orderId ||
          isApprovedByDispatcher) {
        syncAssignedTripFromOrder(serverOrder);
      } else {
        notifyListeners();
      }
      _ensureOfflineSyncTimer();
      return result;
    }

    if (result.queuedOffline) {
      final baseOrder = activeOrder ?? currentTrip?.rawOrder ?? orderData;
      if (baseOrder != null && isApprovedByDispatcher) {
        syncAssignedTripFromOrder(baseOrder);
      } else if (currentTrip != null && currentTrip!.orderId == orderId) {
        final localPath = result.queuedItem?.localPhotoPath ?? sourcePhotoPath;
        final now = DateTime.now();
        switch (photoType) {
          case 'pump_slip_before':
            recordPumpBeforePhoto(photoUrl: localPath, odoKm: odoKm);
            break;
          case 'weigh_slip':
            recordWeighSlip(
              photoUrl: localPath,
              tonnage: tonnage,
              weighTime: now,
            );
            break;
          case 'arrival_photo':
            recordArrivalPhoto(photoUrl: localPath, odoKm: odoKm);
            break;
          case 'delivery_slip':
            recordDeliverySlip(photoUrl: localPath);
            break;
        }
        unawaited(persistDriverOfflineSnapshot());
      } else {
        notifyListeners();
      }
      _ensureOfflineSyncTimer();
      return result;
    }

    _ensureOfflineSyncTimer();
    notifyListeners();
    return result;
  }

  /// Chạy đồng bộ ngầm hàng đợi ảnh giao hàng (theo thứ tự B1 -> B2 -> B3 -> B4).
  Future<OfflineSyncBatchResult> syncOfflineDeliveryQueue({
    bool force = false,
  }) async {
    if (isSyncingOfflineDeliveryQueue || offlineDeliveryQueue.isSyncing) {
      return OfflineSyncBatchResult(
        uploadedCount: 0,
        remainingCount: pendingDeliverySyncCount,
        authExpired: false,
        updatedOrdersById: const {},
      );
    }
    if (!offlineDeliveryQueue.isLoaded) {
      await offlineDeliveryQueue.load();
    }
    if (pendingDeliverySyncCount == 0) {
      _ensureOfflineSyncTimer();
      return const OfflineSyncBatchResult(
        uploadedCount: 0,
        remainingCount: 0,
        authExpired: false,
        updatedOrdersById: {},
      );
    }

    isSyncingOfflineDeliveryQueue = true;
    notifyListeners();
    try {
      final batch = await offlineDeliveryQueue.syncPendingQueue(
        force: force,
        userKey: _currentNotifUserSuffix,
      );
      if (batch.uploadedCount > 0) {
        offlineDeliverySyncVersion++;
        final curOrderId = currentTrip?.orderId;
        if (curOrderId != null &&
            batch.updatedOrdersById.containsKey(curOrderId)) {
          syncAssignedTripFromOrder(batch.updatedOrdersById[curOrderId]);
        } else {
          unawaited(persistDriverOfflineSnapshot());
        }
      }
      return batch;
    } finally {
      isSyncingOfflineDeliveryQueue = false;
      _ensureOfflineSyncTimer();
      notifyListeners();
    }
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
  /// Luôn tự động trộn các ảnh bước giao hàng đang nằm trong hàng đợi offline để UI không bị bật lùi bước.
  void syncAssignedTripFromOrder(
    Map<String, dynamic>? order, {
    bool persistSnapshot = true,
  }) {
    if (!isApprovedByDispatcher || order == null) {
      activeOrder = null;
      if (currentTrip != null) {
        currentTrip = null;
        notifyListeners();
      }
      if (persistSnapshot) {
        unawaited(persistDriverOfflineSnapshot());
      }
      return;
    }
    final effectiveOrder = applyOfflineOverlayToOrder(order);
    activeOrder = effectiveOrder;
    final String code = (effectiveOrder['order_code'] ?? '').toString().trim();
    if (code.isEmpty) {
      activeOrder = null;
      if (currentTrip != null) {
        currentTrip = null;
        notifyListeners();
      }
      if (persistSnapshot) {
        unawaited(persistDriverOfflineSnapshot());
      }
      return;
    }
    final String dest =
        (effectiveOrder['delivery_address'] ??
                effectiveOrder['destination_name'] ??
                'Điểm giao khách hàng')
            .toString()
            .trim();
    final double dLat =
        double.tryParse('${effectiveOrder['delivery_lat'] ?? ''}') ?? 10.7500;
    final double dLng =
        double.tryParse('${effectiveOrder['delivery_lng'] ?? ''}') ?? 106.7500;

    final int? oid = effectiveOrder['id'] is int
        ? effectiveOrder['id'] as int
        : int.tryParse('${effectiveOrder['id'] ?? ''}');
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
        rawOrder: effectiveOrder,
      );
    } else {
      currentTrip!.rawOrder = effectiveOrder;
      if (currentTrip!.orderId == null && oid != null) {
        currentTrip!.orderId = oid;
      }
    }
    double? parseDouble(dynamic raw) {
      if (raw is num) return raw.toDouble();
      return double.tryParse('${raw ?? ''}'.trim());
    }

    DateTime? parseTime(dynamic raw) {
      final s = (raw ?? '').toString().trim();
      if (s.isEmpty) return null;
      return DateTime.tryParse(s);
    }

    final pBefore = (effectiveOrder['pump_slip_before_photo_url'] ?? '')
        .toString()
        .trim();
    currentTrip!.pumpBeforePhotoUrl = pBefore.isNotEmpty ? pBefore : null;
    currentTrip!.pumpBeforeOdoKm = parseDouble(
      effectiveOrder['pump_slip_before_odo_km'],
    );
    currentTrip!.pumpBeforeTime =
        parseTime(effectiveOrder['pump_slip_before_time']) ??
        parseTime(effectiveOrder['pump_slip_before_gps_captured_at']) ??
        (pBefore.isNotEmpty ? currentTrip!.pumpBeforeTime : null);
    final pZalo = (effectiveOrder['pump_slip_before_zalo_status'] ?? '')
        .toString()
        .trim();
    currentTrip!.pumpBeforeZaloStatus = pZalo.isNotEmpty ? pZalo : null;

    final wPhoto = (effectiveOrder['weigh_slip_photo_url'] ?? '')
        .toString()
        .trim();
    currentTrip!.weighSlipPhotoUrl = wPhoto.isNotEmpty ? wPhoto : null;
    currentTrip!.weighTonnage = parseDouble(
      effectiveOrder['weigh_slip_tonnage'],
    );
    currentTrip!.weighTime =
        parseTime(effectiveOrder['weigh_slip_time']) ??
        parseTime(effectiveOrder['weigh_slip_gps_captured_at']) ??
        (wPhoto.isNotEmpty ? currentTrip!.weighTime : null);
    final wZalo = (effectiveOrder['weigh_slip_zalo_status'] ?? '')
        .toString()
        .trim();
    currentTrip!.weighOrderStatus = wZalo.isNotEmpty ? wZalo : null;

    final aPhoto = (effectiveOrder['arrival_photo_url'] ?? '')
        .toString()
        .trim();
    currentTrip!.arrivalPhotoUrl = aPhoto.isNotEmpty ? aPhoto : null;
    currentTrip!.arrivalOdoKm = parseDouble(
      effectiveOrder['arrival_photo_odo_km'],
    );
    currentTrip!.arrivalTime =
        parseTime(effectiveOrder['arrival_photo_time']) ??
        parseTime(effectiveOrder['arrival_photo_gps_captured_at']) ??
        (aPhoto.isNotEmpty ? currentTrip!.arrivalTime : null);
    final aZalo = (effectiveOrder['arrival_photo_zalo_status'] ?? '')
        .toString()
        .trim();
    currentTrip!.arrivalZaloStatus = aZalo.isNotEmpty ? aZalo : null;

    final dPhoto = (effectiveOrder['delivery_slip_photo_url'] ?? '')
        .toString()
        .trim();
    currentTrip!.deliverySlipPhotoUrl = dPhoto.isNotEmpty ? dPhoto : null;
    currentTrip!.deliveryTime =
        parseTime(effectiveOrder['delivery_slip_time']) ??
        parseTime(effectiveOrder['delivery_slip_gps_captured_at']) ??
        (dPhoto.isNotEmpty ? currentTrip!.deliveryTime : null);
    final dZalo = (effectiveOrder['delivery_slip_zalo_status'] ?? '')
        .toString()
        .trim();
    currentTrip!.deliveryZaloStatus = dZalo.isNotEmpty ? dZalo : null;
    if (effectiveOrder['has_breakdown'] == true) {
      currentTrip!.hasBreakdown = true;
      currentTrip!.breakdownReason = (effectiveOrder['breakdown_reason'] ?? '')
          .toString();
      currentTrip!.breakdownPhotoUrl =
          (effectiveOrder['breakdown_photo_url'] ?? '').toString();
    }
    if (persistSnapshot) {
      unawaited(persistDriverOfflineSnapshot());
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
    isInspectionRetakeRequired = false;
    inspectionRejectionReason = '';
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
    // Quy định mới: chụp đủ 5 ảnh trong ngày Thứ Bảy là tự động đạt, không cần điều phối duyệt.
    isApprovedByDispatcher = true;
    isFuelLocked = false;
    fuelLockReason = '';
    isInspectionRetakeRequired = false;
    inspectionRejectionReason = '';
    notifyListeners();
  }

  /// Ngày mở phiên Thứ Bảy của chu kỳ kiểm tra tuần hiện tại (chu kỳ T7 -> T6 kế tiếp).
  static DateTime inspectionCycleSaturday([DateTime? now]) {
    final DateTime ref = now ?? DateTime.now();
    final int daysSinceSaturday = (ref.weekday - DateTime.saturday) % 7;
    return DateTime(ref.year, ref.month, ref.day - daysSinceSaturday);
  }

  /// Số ngày còn lại trong chu kỳ rà soát xe hàng tuần (tính đến Thứ Bảy kế tiếp).
  static int daysRemainingInInspectionCycle([DateTime? now]) {
    final DateTime ref = now ?? DateTime.now();
    final DateTime today = DateTime(ref.year, ref.month, ref.day);
    final DateTime nextSaturday = inspectionCycleSaturday(
      ref,
    ).add(const Duration(days: 7));
    return nextSaturday.difference(today).inDays.clamp(1, 7);
  }

  /// Đồng bộ trạng thái duyệt của Điều phối từ server về cho chu kỳ tuần hiện tại.
  /// Lượt chụp 5 ảnh Thứ Bảy hàng tuần được duyệt sẽ có hiệu lực chạy xe cả tuần
  /// (từ Thứ Bảy đến hết Thứ Sáu kế tiếp), thay vì duyệt lại mỗi ngày.
  /// Xe chỉ đủ điều kiện chạy khi server trả flag_status == 'approved'
  /// (tức Điều phối viên đã bấm "Duyệt Nhận Chuyến").
  Future<void> refreshInspectionApprovalStatus() {
    final targetPlate = selectedPlate;
    final existing = _inFlightApprovalSync;
    if (existing != null && _inFlightApprovalPlate == targetPlate) {
      return existing;
    }

    final future = _runRefreshInspectionApprovalStatus(targetPlate);
    _inFlightApprovalPlate = targetPlate;
    _inFlightApprovalSync = future;
    future.whenComplete(() {
      if (identical(_inFlightApprovalSync, future)) {
        _inFlightApprovalSync = null;
        _inFlightApprovalPlate = '';
      }
    });
    return future;
  }

  Future<void> _runRefreshInspectionApprovalStatus(String targetPlate) async {
    try {
      final statusRes = await AdminService.fetchInspectionStatusOrNull(targetPlate);
      if (statusRes != null && targetPlate == selectedPlate) {
        final String flagStatus = (statusRes['flag_status'] ?? '')
            .toString()
            .trim()
            .toLowerCase();
        final String vehicleStatus = (statusRes['vehicle_status'] ?? '')
            .toString()
            .trim()
            .toLowerCase();
        final bool inspected = statusRes['is_inspected'] == true;
        final bool retakeRequired = flagStatus == 'rejected';
        final bool serverFuelLocked = statusRes['fuel_locked'] == true;
        final String serverLockReason = (statusRes['fuel_lock_reason'] ?? '')
            .toString()
            .trim();
        final DateTime? deadline = DateTime.tryParse(
          (statusRes['inspection_deadline'] ?? '').toString(),
        );
        final bool vehicleBlocked =
            vehicleStatus == 'inactive' ||
            vehicleStatus == 'stopped' ||
            vehicleStatus == 'maintenance';
        final bool canTakeTrip =
            !vehicleBlocked && (statusRes['can_take_trip'] == true || inspected);

        bool changed = false;
        if (isInspectionCompleted != inspected) {
          isInspectionCompleted = inspected;
          changed = true;
        }
        if (isApprovedByDispatcher != canTakeTrip) {
          isApprovedByDispatcher = canTakeTrip;
          changed = true;
        }
        if (isFuelLocked != serverFuelLocked) {
          isFuelLocked = serverFuelLocked;
          changed = true;
        }
        if (fuelLockReason != serverLockReason) {
          fuelLockReason = serverLockReason;
          changed = true;
        }
        if (inspectionDeadline != deadline) {
          inspectionDeadline = deadline;
          changed = true;
        }
        if (isInspectionRetakeRequired != retakeRequired) {
          isInspectionRetakeRequired = retakeRequired;
          changed = true;
        }
        final String rejectionReason = retakeRequired
            ? (statusRes['reason'] ?? '').toString().trim()
            : '';
        if (inspectionRejectionReason != rejectionReason) {
          inspectionRejectionReason = rejectionReason;
          changed = true;
        }
        if (!canTakeTrip && currentTrip != null) {
          currentTrip = null;
          changed = true;
        }
        if (changed) {
          notifyListeners();
        }
        unawaited(persistDriverOfflineSnapshot());
        return;
      }

      // Dự phòng nếu API /inspection/status không khả dụng (tương thích ngược)
      final DateTime cycleSaturday = inspectionCycleSaturday();
      final String cycleStr =
          "${cycleSaturday.year.toString().padLeft(4, '0')}-${cycleSaturday.month.toString().padLeft(2, '0')}-${cycleSaturday.day.toString().padLeft(2, '0')}";
      final data = await AdminService.fetchInspectionsOrNull(
        date: cycleStr,
        plateNumber: targetPlate,
      );
      if (data == null || targetPlate != selectedPlate) {
        return;
      }
      bool approved = false;
      bool completedToday = false;
      bool retakeRequired = false;
      String rejectionReason = '';
      if (data.isNotEmpty) {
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
        retakeRequired = status == 'rejected';
        rejectionReason = retakeRequired
            ? (latest?['flag_reason'] ?? '').toString().trim()
            : '';
        if (!retakeRequired && latest != null) {
          final photoGps = latest['photo_gps'];
          final hasAll5 =
              (latest['img_front_underbody'] ?? '').toString().trim().isNotEmpty &&
              (latest['img_right_side'] ?? '').toString().trim().isNotEmpty &&
              (latest['img_rear_underbody'] ?? '').toString().trim().isNotEmpty &&
              (latest['img_left_side'] ?? '').toString().trim().isNotEmpty &&
              (latest['img_dashboard'] ?? '').toString().trim().isNotEmpty;
          completedToday =
              hasAll5 ||
              status == 'approved' ||
              (photoGps is List && photoGps.length >= 5);
        }
        final String vehicleStatus = (latest?['vehicle_status'] ?? '').toString().trim().toLowerCase();
        final bool pastDeadline = isPastSaturdayDeadline();
        approved =
            vehicleStatus != 'inactive' &&
            vehicleStatus != 'stopped' &&
            vehicleStatus != 'maintenance' &&
            (completedToday || !pastDeadline);
      } else {
        approved = !isPastSaturdayDeadline();
      }
      final bool fallbackFuelLocked = !completedToday && isPastSaturdayDeadline();
      final String fallbackReason = fallbackFuelLocked
          ? 'Chưa chụp đủ 5 ảnh trước 23:59 Thứ Bảy. Hệ thống tự động khóa đổ dầu cho đến khi hoàn tất đủ 5 ảnh.'
          : '';
      bool changed = false;
      if (isInspectionCompleted != completedToday) {
        isInspectionCompleted = completedToday;
        changed = true;
      }
      if (isApprovedByDispatcher != approved) {
        isApprovedByDispatcher = approved;
        changed = true;
      }
      if (isFuelLocked != fallbackFuelLocked) {
        isFuelLocked = fallbackFuelLocked;
        changed = true;
      }
      if (fuelLockReason != fallbackReason) {
        fuelLockReason = fallbackReason;
        changed = true;
      }
      if (isInspectionRetakeRequired != retakeRequired) {
        isInspectionRetakeRequired = retakeRequired;
        changed = true;
      }
      if (inspectionRejectionReason != rejectionReason) {
        inspectionRejectionReason = rejectionReason;
        changed = true;
      }
      if (!approved && currentTrip != null) {
        currentTrip = null;
        changed = true;
      }
      if (changed) {
        notifyListeners();
      }
      unawaited(persistDriverOfflineSnapshot());
    } catch (_) {
      // Lỗi mạng: giữ nguyên trạng thái hiện tại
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
