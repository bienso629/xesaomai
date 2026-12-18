import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'admin_service.dart';

/// Thứ tự chuẩn 4 bước chụp hình khi đi giao hàng:
/// B1. Vào nhà máy -> B2. Ra nhà máy -> B3. Đến công trình -> B4. Giao hàng xong.
const List<String> kDeliveryPhotoStepOrder = [
  'pump_slip_before',
  'weigh_slip',
  'arrival_photo',
  'delivery_slip',
];

/// Một ảnh chứng từ bước giao hàng đang được lưu cục bộ trên máy để tự động gửi ngầm.
class OfflineDeliveryPhotoItem {
  final String id;
  final String userKey;
  final int orderId;
  final String orderCode;
  final String vehiclePlate;
  final String photoType;
  final String localPhotoPath;
  final String note;
  final double? tonnage;
  final String slipCode;
  final double? odoKm;
  final String location;
  final double gpsLat;
  final double gpsLng;
  final double gpsAccuracy;
  final String gpsCapturedAt;
  final DateTime createdAt;
  final int retryCount;
  final DateTime? nextRetryAt;
  final String? lastError;

  const OfflineDeliveryPhotoItem({
    required this.id,
    required this.userKey,
    required this.orderId,
    required this.orderCode,
    required this.vehiclePlate,
    required this.photoType,
    required this.localPhotoPath,
    this.note = '',
    this.tonnage,
    this.slipCode = '',
    this.odoKm,
    this.location = '',
    required this.gpsLat,
    required this.gpsLng,
    required this.gpsAccuracy,
    required this.gpsCapturedAt,
    required this.createdAt,
    this.retryCount = 0,
    this.nextRetryAt,
    this.lastError,
  });

  int get stepIndex {
    final idx = kDeliveryPhotoStepOrder.indexOf(photoType);
    return idx >= 0 ? idx : 99;
  }

  OfflineDeliveryPhotoItem copyWith({
    String? localPhotoPath,
    String? note,
    double? tonnage,
    String? slipCode,
    double? odoKm,
    String? location,
    double? gpsLat,
    double? gpsLng,
    double? gpsAccuracy,
    String? gpsCapturedAt,
    DateTime? createdAt,
    int? retryCount,
    DateTime? nextRetryAt,
    bool clearNextRetryAt = false,
    String? lastError,
    bool clearLastError = false,
  }) {
    return OfflineDeliveryPhotoItem(
      id: id,
      userKey: userKey,
      orderId: orderId,
      orderCode: orderCode,
      vehiclePlate: vehiclePlate,
      photoType: photoType,
      localPhotoPath: localPhotoPath ?? this.localPhotoPath,
      note: note ?? this.note,
      tonnage: tonnage ?? this.tonnage,
      slipCode: slipCode ?? this.slipCode,
      odoKm: odoKm ?? this.odoKm,
      location: location ?? this.location,
      gpsLat: gpsLat ?? this.gpsLat,
      gpsLng: gpsLng ?? this.gpsLng,
      gpsAccuracy: gpsAccuracy ?? this.gpsAccuracy,
      gpsCapturedAt: gpsCapturedAt ?? this.gpsCapturedAt,
      createdAt: createdAt ?? this.createdAt,
      retryCount: retryCount ?? this.retryCount,
      nextRetryAt: clearNextRetryAt ? null : (nextRetryAt ?? this.nextRetryAt),
      lastError: clearLastError ? null : (lastError ?? this.lastError),
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'user_key': userKey,
    'order_id': orderId,
    'order_code': orderCode,
    'vehicle_plate': vehiclePlate,
    'photo_type': photoType,
    'local_photo_path': localPhotoPath,
    'note': note,
    if (tonnage != null) 'tonnage': tonnage,
    'slip_code': slipCode,
    if (odoKm != null) 'odo_km': odoKm,
    'location': location,
    'gps_lat': gpsLat,
    'gps_lng': gpsLng,
    'gps_accuracy': gpsAccuracy,
    'gps_captured_at': gpsCapturedAt,
    'created_at': createdAt.toIso8601String(),
    'retry_count': retryCount,
    if (nextRetryAt != null) 'next_retry_at': nextRetryAt!.toIso8601String(),
    if (lastError != null) 'last_error': lastError,
  };

  static OfflineDeliveryPhotoItem? fromJson(Map<String, dynamic> map) {
    final id = (map['id'] ?? '').toString().trim();
    final orderId = map['order_id'] is int
        ? map['order_id'] as int
        : int.tryParse('${map['order_id'] ?? ''}');
    final photoType = (map['photo_type'] ?? '').toString().trim();
    final localPath = (map['local_photo_path'] ?? '').toString().trim();
    if (id.isEmpty || orderId == null || photoType.isEmpty || localPath.isEmpty) {
      return null;
    }

    double? parseNum(dynamic raw) {
      if (raw == null) return null;
      if (raw is num) return raw.toDouble();
      return double.tryParse(raw.toString().trim());
    }

    return OfflineDeliveryPhotoItem(
      id: id,
      userKey: (map['user_key'] ?? 'default').toString().trim(),
      orderId: orderId,
      orderCode: (map['order_code'] ?? '').toString(),
      vehiclePlate: (map['vehicle_plate'] ?? '').toString(),
      photoType: photoType,
      localPhotoPath: localPath,
      note: (map['note'] ?? '').toString(),
      tonnage: parseNum(map['tonnage']),
      slipCode: (map['slip_code'] ?? '').toString(),
      odoKm: parseNum(map['odo_km']),
      location: (map['location'] ?? '').toString(),
      gpsLat: parseNum(map['gps_lat']) ?? 0.0,
      gpsLng: parseNum(map['gps_lng']) ?? 0.0,
      gpsAccuracy: parseNum(map['gps_accuracy']) ?? 0.0,
      gpsCapturedAt: (map['gps_captured_at'] ?? '').toString(),
      createdAt:
          DateTime.tryParse((map['created_at'] ?? '').toString()) ??
          DateTime.now(),
      retryCount: map['retry_count'] is int
          ? map['retry_count'] as int
          : (int.tryParse('${map['retry_count'] ?? 0}') ?? 0),
      nextRetryAt: map['next_retry_at'] != null
          ? DateTime.tryParse(map['next_retry_at'].toString())
          : null,
      lastError: map['last_error']?.toString(),
    );
  }
}

/// Snapshot cục bộ của đơn hàng & trạng thái duyệt xe đang hoạt động
/// để tài xế mở lại app khi mất mạng vẫn còn nguyên đơn hàng và tiếp tục chụp B1-B4.
class CachedDriverTripSnapshot {
  final String userKey;
  final String selectedPlate;
  final bool isApprovedByDispatcher;
  final bool isInspectionCompleted;
  final bool isInspectionRetakeRequired;
  final String inspectionRejectionReason;
  final Map<String, dynamic>? activeOrder;
  final DateTime savedAt;

  const CachedDriverTripSnapshot({
    required this.userKey,
    required this.selectedPlate,
    required this.isApprovedByDispatcher,
    required this.isInspectionCompleted,
    required this.isInspectionRetakeRequired,
    required this.inspectionRejectionReason,
    required this.activeOrder,
    required this.savedAt,
  });

  Map<String, dynamic> toJson() => {
    'user_key': userKey,
    'selected_plate': selectedPlate,
    'is_approved_by_dispatcher': isApprovedByDispatcher,
    'is_inspection_completed': isInspectionCompleted,
    'is_inspection_retake_required': isInspectionRetakeRequired,
    'inspection_rejection_reason': inspectionRejectionReason,
    'active_order': activeOrder,
    'saved_at': savedAt.toIso8601String(),
  };

  static CachedDriverTripSnapshot? fromJson(Map<String, dynamic> map) {
    final plate = (map['selected_plate'] ?? '').toString().trim();
    if (plate.isEmpty) return null;
    final rawOrder = map['active_order'];
    return CachedDriverTripSnapshot(
      userKey: (map['user_key'] ?? 'default').toString(),
      selectedPlate: plate,
      isApprovedByDispatcher: map['is_approved_by_dispatcher'] == true,
      isInspectionCompleted: map['is_inspection_completed'] == true,
      isInspectionRetakeRequired: map['is_inspection_retake_required'] == true,
      inspectionRejectionReason:
          (map['inspection_rejection_reason'] ?? '').toString(),
      activeOrder: rawOrder is Map
          ? Map<String, dynamic>.from(rawOrder)
          : null,
      savedAt:
          DateTime.tryParse((map['saved_at'] ?? '').toString()) ??
          DateTime.now(),
    );
  }
}

/// Kết quả một lượt gửi ngay hoặc xếp hàng offline khi tài xế xác nhận ảnh bước giao hàng.
class OfflineCaptureSubmitResult {
  /// true nếu ảnh đã được gửi lên server ngay lập tức thành công.
  final bool syncedImmediately;

  /// true nếu gặp lỗi mạng/tạm thời và ảnh đã được lưu bền vững trên máy để tự động gửi ngầm.
  final bool queuedOffline;

  /// Phản hồi đơn hàng mới nhất từ server (khi syncedImmediately == true).
  final Map<String, dynamic>? serverOrder;

  /// Mục hàng đợi đã lưu (khi queuedOffline == true).
  final OfflineDeliveryPhotoItem? queuedItem;

  /// Thông báo lỗi vĩnh viễn từ máy chủ (vd: 400/403 do nghiệp vụ, không xếp hàng offline).
  final String? permanentError;

  const OfflineCaptureSubmitResult({
    this.syncedImmediately = false,
    this.queuedOffline = false,
    this.serverOrder,
    this.queuedItem,
    this.permanentError,
  });
}

/// Kết quả một lượt chạy đồng bộ nền.
class OfflineSyncBatchResult {
  final int uploadedCount;
  final int remainingCount;
  final bool authExpired;
  final Map<int, Map<String, dynamic>> updatedOrdersById;

  const OfflineSyncBatchResult({
    required this.uploadedCount,
    required this.remainingCount,
    required this.authExpired,
    required this.updatedOrdersById,
  });
}

typedef DeliveryPhotoSubmitter = Future<Map<String, dynamic>?> Function({
  required int orderId,
  required String photoType,
  required String photoBase64,
  String? note,
  double? tonnage,
  String? slipCode,
  double? odoKm,
  String? location,
  double? gpsLat,
  double? gpsLng,
  double? gpsAccuracy,
  String? gpsCapturedAt,
});

/// Dịch vụ hàng đợi offline bền vững cho quy trình chụp 4 ảnh giao hàng (B1 -> B4).
///
/// Thiết kế đảm bảo:
/// 1. Ghi file ảnh vào thư mục lưu trữ bền vững của ứng dụng + metadata JSON vào SharedPreferences
///    (không mất dữ liệu khi mất mạng, đóng app hay khởi động lại điện thoại).
/// 2. Luôn đồng bộ theo đúng trình tự B1 -> B2 -> B3 -> B4 trên từng đơn hàng để khớp quy tắc backend.
/// 3. Chỉ cho phép 1 luồng đồng bộ chạy tại một thời điểm (chống gửi trùng), backoff tăng dần 5s->15s->30s->60s.
/// 4. Lưu kèm snapshot đơn hàng đang chạy để khi mở app lúc mất mạng vẫn hiển thị đầy đủ chuyến hàng.
class OfflineDeliveryQueueService {
  static const String _queuePrefsKey = 'offline_delivery_photo_queue_v1';
  static const String _snapshotPrefsPrefix = 'offline_driver_trip_snapshot_v1_';
  static const Uuid _uuid = Uuid();

  final DeliveryPhotoSubmitter _submitter;
  final Future<Directory> Function()? storageDirResolver;
  final DateTime Function() _nowProvider;

  List<OfflineDeliveryPhotoItem> _items = [];
  bool _loaded = false;
  bool _isSyncing = false;

  OfflineDeliveryQueueService({
    DeliveryPhotoSubmitter? submitter,
    this.storageDirResolver,
    DateTime Function()? nowProvider,
  }) : _submitter = submitter ?? _defaultSubmitter,
       _nowProvider = nowProvider ?? DateTime.now;

  static Future<Map<String, dynamic>?> _defaultSubmitter({
    required int orderId,
    required String photoType,
    required String photoBase64,
    String? note,
    double? tonnage,
    String? slipCode,
    double? odoKm,
    String? location,
    double? gpsLat,
    double? gpsLng,
    double? gpsAccuracy,
    String? gpsCapturedAt,
  }) {
    return AdminService.submitOrderAttachment(
      orderId: orderId,
      photoType: photoType,
      photoBase64: photoBase64,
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
  }

  static bool isDeliveryStep(String photoType) {
    return kDeliveryPhotoStepOrder.contains(photoType.trim().toLowerCase());
  }

  static String stepLabel(String photoType) {
    switch (photoType.trim().toLowerCase()) {
      case 'pump_slip_before':
        return 'B1. Vào nhà máy';
      case 'weigh_slip':
        return 'B2. Ra nhà máy';
      case 'arrival_photo':
        return 'B3. Đến công trình';
      case 'delivery_slip':
        return 'B4. Giao hàng xong';
      default:
        return 'Chứng từ giao hàng';
    }
  }

  bool get isLoaded => _loaded;
  bool get isSyncing => _isSyncing;

  List<OfflineDeliveryPhotoItem> get allItems => List.unmodifiable(_items);

  List<OfflineDeliveryPhotoItem> itemsForUser(String userKey) {
    final key = _normalizeUserKey(userKey);
    return _items
        .where((it) => it.userKey == key || it.userKey == 'default')
        .toList(growable: false);
  }

  List<OfflineDeliveryPhotoItem> itemsForOrder(int orderId, {String? userKey}) {
    final list = userKey == null ? _items : itemsForUser(userKey);
    final matched = list.where((it) => it.orderId == orderId).toList();
    matched.sort((a, b) => a.stepIndex.compareTo(b.stepIndex));
    return matched;
  }

  bool hasPendingStep(int orderId, String photoType, {String? userKey}) {
    final normalized = photoType.trim().toLowerCase();
    final list = userKey == null ? _items : itemsForUser(userKey);
    return list.any(
      (it) => it.orderId == orderId && it.photoType == normalized,
    );
  }

  static String _normalizeUserKey(String? raw) {
    final s = (raw ?? '').trim().toLowerCase();
    return s.isEmpty ? 'default' : s;
  }

  Future<Directory> _resolveQueueDirectory() async {
    Directory baseDir;
    if (storageDirResolver != null) {
      baseDir = await storageDirResolver!();
    } else {
      try {
        baseDir = await getApplicationSupportDirectory();
      } catch (_) {
        baseDir = Directory.systemTemp;
      }
    }
    final queueDir = Directory(
      '${baseDir.path}${Platform.pathSeparator}offline_delivery_queue',
    );
    if (!await queueDir.exists()) {
      await queueDir.create(recursive: true);
    }
    return queueDir;
  }

  /// Tải danh sách hàng đợi đã lưu trên máy từ SharedPreferences.
  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_queuePrefsKey);
      if (raw == null || raw.trim().isEmpty) {
        _items = [];
      } else {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          final parsed = <OfflineDeliveryPhotoItem>[];
          for (final entry in decoded) {
            if (entry is Map) {
              final item = OfflineDeliveryPhotoItem.fromJson(
                Map<String, dynamic>.from(entry),
              );
              if (item != null) {
                parsed.add(item);
              }
            }
          }
          _items = _sortQueue(parsed);
        }
      }
    } catch (e) {
      debugPrint('OfflineDeliveryQueueService.load error: $e');
      _items = [];
    } finally {
      _loaded = true;
    }
  }

  Future<void> _persistQueue() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final encoded = jsonEncode(_items.map((e) => e.toJson()).toList());
      await prefs.setString(_queuePrefsKey, encoded);
    } catch (e) {
      debugPrint('OfflineDeliveryQueueService._persistQueue error: $e');
    }
  }

  List<OfflineDeliveryPhotoItem> _sortQueue(
    List<OfflineDeliveryPhotoItem> items,
  ) {
    final earliestByOrder = <int, DateTime>{};
    for (final it in items) {
      final prev = earliestByOrder[it.orderId];
      if (prev == null || it.createdAt.isBefore(prev)) {
        earliestByOrder[it.orderId] = it.createdAt;
      }
    }
    final sorted = List<OfflineDeliveryPhotoItem>.from(items);
    sorted.sort((a, b) {
      if (a.orderId == b.orderId) {
        final stepCmp = a.stepIndex.compareTo(b.stepIndex);
        if (stepCmp != 0) return stepCmp;
        return a.createdAt.compareTo(b.createdAt);
      }
      final orderTimeA = earliestByOrder[a.orderId] ?? a.createdAt;
      final orderTimeB = earliestByOrder[b.orderId] ?? b.createdAt;
      final timeCmp = orderTimeA.compareTo(orderTimeB);
      if (timeCmp != 0) return timeCmp;
      return a.orderId.compareTo(b.orderId);
    });
    return sorted;
  }

  /// Lưu snapshot đơn hàng & trạng thái duyệt xe của tài xế xuống máy.
  Future<void> saveDriverSnapshot(CachedDriverTripSnapshot snapshot) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = '$_snapshotPrefsPrefix${_normalizeUserKey(snapshot.userKey)}';
      await prefs.setString(key, jsonEncode(snapshot.toJson()));
    } catch (e) {
      debugPrint('saveDriverSnapshot error: $e');
    }
  }

  /// Đọc snapshot đơn hàng & trạng thái duyệt xe gần nhất từ máy.
  Future<CachedDriverTripSnapshot?> loadDriverSnapshot(String userKey) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = '$_snapshotPrefsPrefix${_normalizeUserKey(userKey)}';
      final raw = prefs.getString(key);
      if (raw == null || raw.trim().isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return CachedDriverTripSnapshot.fromJson(
          Map<String, dynamic>.from(decoded),
        );
      }
    } catch (e) {
      debugPrint('loadDriverSnapshot error: $e');
    }
    return null;
  }

  /// Copy ảnh từ cache tạm sang thư mục bền vững của app, đưa vào hàng đợi offline
  /// và thử gửi ngay nếu có mạng.
  ///
  /// - Nếu gửi lên máy chủ thành công ngay: xóa khỏi hàng đợi & trả `syncedImmediately: true`.
  /// - Nếu mất mạng / timeout / lỗi máy chủ 5xx / bước trước của đơn đó vẫn đang chờ gửi:
  ///   giữ nguyên trong hàng đợi bền vững & trả `queuedOffline: true`.
  /// - Nếu máy chủ từ chối vĩnh viễn (lỗi nghiệp vụ 400/403/404): xóa mục vừa thêm & trả `permanentError`.
  Future<OfflineCaptureSubmitResult> enqueueAndTrySync({
    required String userKey,
    required int orderId,
    required String orderCode,
    required String vehiclePlate,
    required String photoType,
    required String sourcePhotoPath,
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
    if (!_loaded) {
      await load();
    }

    final normalizedType = photoType.trim().toLowerCase();
    final normalizedUser = _normalizeUserKey(userKey);
    final sourceFile = File(sourcePhotoPath);
    if (!await sourceFile.exists()) {
      return const OfflineCaptureSubmitResult(
        permanentError: 'Không tìm thấy tệp ảnh vừa chụp trên thiết bị.',
      );
    }

    // 1. Copy ảnh sang thư mục bền vững để tránh bị Android/iOS dọn cache khi tắt app
    final queueDir = await _resolveQueueDirectory();
    final eventId = _uuid.v4();
    final persistedPath =
        '${queueDir.path}${Platform.pathSeparator}ord_${orderId}_${normalizedType}_$eventId.jpg';
    final bytes = await sourceFile.readAsBytes();
    await File(persistedPath).writeAsBytes(bytes, flush: true);

    final newItem = OfflineDeliveryPhotoItem(
      id: eventId,
      userKey: normalizedUser,
      orderId: orderId,
      orderCode: orderCode,
      vehiclePlate: vehiclePlate,
      photoType: normalizedType,
      localPhotoPath: persistedPath,
      note: note.trim(),
      tonnage: tonnage,
      slipCode: slipCode.trim(),
      odoKm: odoKm,
      location: location.trim(),
      gpsLat: gpsLat,
      gpsLng: gpsLng,
      gpsAccuracy: gpsAccuracy,
      gpsCapturedAt: gpsCapturedAt,
      createdAt: _nowProvider(),
    );

    // 2. Nếu tài xế chụp lại cùng (orderId, photoType) khi ảnh cũ chưa kịp gửi -> thay thế gọn gàng
    final existingIdx = _items.indexWhere(
      (it) => it.orderId == orderId && it.photoType == normalizedType,
    );
    OfflineDeliveryPhotoItem? replacedOldItem;
    if (existingIdx != -1) {
      replacedOldItem = _items[existingIdx];
      _items[existingIdx] = newItem;
    } else {
      _items.add(newItem);
    }
    _items = _sortQueue(_items);
    await _persistQueue();
    if (replacedOldItem != null) {
      await _safeDeleteFile(replacedOldItem.localPhotoPath);
    }

    // 3. Nếu cùng đơn hàng có bước trước đó (vd B1) đang chờ gửi, hoặc hệ thống đang sync dở:
    //    thử chạy sync theo backoff hiện hành (force: false) để vừa giữ đúng thứ tự B1->B4,
    //    vừa không bắt tài xế chờ timeout lặp lại khi điện thoại vừa xác nhận mất mạng.
    final hasEarlierStepPending = _items.any(
      (it) => it.orderId == orderId && it.stepIndex < newItem.stepIndex,
    );
    if (hasEarlierStepPending || _isSyncing) {
      if (!_isSyncing) {
        final batch = await syncPendingQueue(
          force: false,
          userKey: normalizedUser,
        );
        final stillPending = _items.any((it) => it.id == newItem.id);
        if (!stillPending && batch.updatedOrdersById.containsKey(orderId)) {
          return OfflineCaptureSubmitResult(
            syncedImmediately: true,
            serverOrder: batch.updatedOrdersById[orderId],
          );
        }
      }
      return OfflineCaptureSubmitResult(
        queuedOffline: true,
        queuedItem: _items.firstWhere(
          (it) => it.id == newItem.id,
          orElse: () => newItem,
        ),
      );
    }

    // 4. Không có bước trước chờ gửi: thử gửi ngay item này một lần (có khóa đồng bộ)
    _isSyncing = true;
    try {
      final b64 = 'data:image/jpeg;base64,${base64Encode(bytes)}';
      final res = await _submitter(
        orderId: newItem.orderId,
        photoType: newItem.photoType,
        photoBase64: b64,
        note: newItem.note,
        tonnage: newItem.tonnage,
        slipCode: newItem.slipCode,
        odoKm: newItem.odoKm,
        location: newItem.location,
        gpsLat: newItem.gpsLat,
        gpsLng: newItem.gpsLng,
        gpsAccuracy: newItem.gpsAccuracy,
        gpsCapturedAt: newItem.gpsCapturedAt,
      );

      if (res != null && !res.containsKey('_error')) {
        // Thành công ngay lập tức -> xóa khỏi hàng đợi và dọn file copy cục bộ
        _items.removeWhere((it) => it.id == newItem.id);
        await _persistQueue();
        await _safeDeleteFile(newItem.localPhotoPath);
        return OfflineCaptureSubmitResult(
          syncedImmediately: true,
          serverOrder: res,
        );
      }

      if (_isTransientOrAuthError(res)) {
        // Mất mạng / timeout / 5xx / 401 -> giữ nguyên trong hàng đợi để tự gửi ngầm
        final idx = _items.indexWhere((it) => it.id == newItem.id);
        if (idx != -1) {
          final now = _nowProvider();
          _items[idx] = _items[idx].copyWith(
            retryCount: 1,
            nextRetryAt: now.add(_backoffDuration(1)),
            lastError: res?['_error']?.toString() ?? 'Mất kết nối máy chủ',
          );
          await _persistQueue();
        }
        return OfflineCaptureSubmitResult(
          queuedOffline: true,
          queuedItem: _items.firstWhere(
            (it) => it.id == newItem.id,
            orElse: () => newItem,
          ),
        );
      }

      // Lỗi nghiệp vụ vĩnh viễn (400/403/404) -> không giữ trong hàng đợi, báo lỗi cho tài xế
      _items.removeWhere((it) => it.id == newItem.id);
      await _persistQueue();
      await _safeDeleteFile(newItem.localPhotoPath);
      return OfflineCaptureSubmitResult(
        permanentError:
            res?['_error']?.toString() ??
            'Không thể tải ảnh phiếu lên máy chủ.',
      );
    } catch (e) {
      // Lỗi mạng ngoài dự kiến -> giữ trong hàng đợi để tự gửi ngầm
      final idx = _items.indexWhere((it) => it.id == newItem.id);
      if (idx != -1) {
        final now = _nowProvider();
        _items[idx] = _items[idx].copyWith(
          retryCount: 1,
          nextRetryAt: now.add(_backoffDuration(1)),
          lastError: 'Không thể kết nối máy chủ: $e',
        );
        await _persistQueue();
      }
      return OfflineCaptureSubmitResult(
        queuedOffline: true,
        queuedItem: _items.firstWhere(
          (it) => it.id == newItem.id,
          orElse: () => newItem,
        ),
      );
    } finally {
      _isSyncing = false;
    }
  }

  /// Tự động gửi ngầm toàn bộ hàng đợi ảnh giao hàng theo đúng thứ tự B1 -> B2 -> B3 -> B4.
  /// Có khóa chống chạy song song (`_isSyncing`).
  Future<OfflineSyncBatchResult> syncPendingQueue({
    bool force = false,
    String? userKey,
  }) async {
    if (!_loaded) {
      await load();
    }
    if (_isSyncing) {
      return OfflineSyncBatchResult(
        uploadedCount: 0,
        remainingCount: userKey == null
            ? _items.length
            : itemsForUser(userKey).length,
        authExpired: false,
        updatedOrdersById: const {},
      );
    }

    final normalizedUser = userKey == null ? null : _normalizeUserKey(userKey);
    final candidates = _sortQueue(
      normalizedUser == null ? _items : itemsForUser(normalizedUser),
    );
    if (candidates.isEmpty) {
      return const OfflineSyncBatchResult(
        uploadedCount: 0,
        remainingCount: 0,
        authExpired: false,
        updatedOrdersById: {},
      );
    }

    _isSyncing = true;
    int uploadedCount = 0;
    bool authExpired = false;
    final updatedOrdersById = <int, Map<String, dynamic>>{};
    final blockedOrderIds = <int>{};

    try {
      for (final item in candidates) {
        if (blockedOrderIds.contains(item.orderId)) {
          continue;
        }
        // Kiểm tra item vẫn còn trong hàng đợi
        final liveIndex = _items.indexWhere((it) => it.id == item.id);
        if (liveIndex == -1) continue;
        final current = _items[liveIndex];

        final now = _nowProvider();
        if (!force &&
            current.nextRetryAt != null &&
            now.isBefore(current.nextRetryAt!)) {
          // Chưa tới lúc thử lại của bước này -> chặn luôn các bước sau của cùng đơn
          blockedOrderIds.add(current.orderId);
          continue;
        }

        final file = File(current.localPhotoPath);
        if (!await file.exists()) {
          // File vật lý không còn tồn tại -> dọn mục hỏng để không kẹt mãi
          _items.removeWhere((it) => it.id == current.id);
          await _persistQueue();
          continue;
        }

        Map<String, dynamic>? res;
        try {
          final bytes = await file.readAsBytes();
          final b64 = 'data:image/jpeg;base64,${base64Encode(bytes)}';
          res = await _submitter(
            orderId: current.orderId,
            photoType: current.photoType,
            photoBase64: b64,
            note: current.note,
            tonnage: current.tonnage,
            slipCode: current.slipCode,
            odoKm: current.odoKm,
            location: current.location,
            gpsLat: current.gpsLat,
            gpsLng: current.gpsLng,
            gpsAccuracy: current.gpsAccuracy,
            gpsCapturedAt: current.gpsCapturedAt,
          );
        } catch (e) {
          res = {
            '_error': 'Không thể kết nối máy chủ: $e',
            '_networkError': true,
          };
        }

        if (res != null && !res.containsKey('_error')) {
          uploadedCount++;
          updatedOrdersById[current.orderId] = res;
          _items.removeWhere((it) => it.id == current.id);
          await _persistQueue();
          await _safeDeleteFile(current.localPhotoPath);
          continue;
        }

        final int? statusCode = res?['_statusCode'] is int
            ? res!['_statusCode'] as int
            : int.tryParse('${res?['_statusCode'] ?? ''}');
        if (statusCode == 401) {
          // Hết phiên đăng nhập: giữ nguyên toàn bộ ảnh trên máy, dừng lượt sync hiện tại
          authExpired = true;
          break;
        }

        if (_isTransientOrAuthError(res)) {
          final nextRetryCount = current.retryCount + 1;
          final idx = _items.indexWhere((it) => it.id == current.id);
          if (idx != -1) {
            _items[idx] = _items[idx].copyWith(
              retryCount: nextRetryCount,
              nextRetryAt: _nowProvider().add(_backoffDuration(nextRetryCount)),
              lastError: res?['_error']?.toString() ?? 'Mất kết nối máy chủ',
            );
            await _persistQueue();
          }
          blockedOrderIds.add(current.orderId);
          // Nếu đang rớt mạng hoàn toàn (_networkError == true), dừng sớm lượt này luôn
          if (res == null || res['_networkError'] == true) {
            break;
          }
          continue;
        }

        // Lỗi 4xx từ server:
        // Nếu đơn đã hoàn thành hoặc không còn tồn tại trên server -> dọn mục cũ để không lặp vô hạn
        final errText = (res?['_error'] ?? '').toString().toLowerCase();
        final isAlreadyCompletedOrGone =
            statusCode == 404 ||
            errText.contains('trạng thái hoàn thành') ||
            errText.contains('không tìm thấy đơn');
        if (isAlreadyCompletedOrGone) {
          _items.removeWhere((it) => it.id == current.id);
          await _persistQueue();
          await _safeDeleteFile(current.localPhotoPath);
          continue;
        }

        // Các lỗi 400 khác (vd: chờ bước trước): giữ lại và chặn bước kế tiếp của đơn đó
        final nextRetryCount = current.retryCount + 1;
        final idx = _items.indexWhere((it) => it.id == current.id);
        if (idx != -1) {
          _items[idx] = _items[idx].copyWith(
            retryCount: nextRetryCount,
            nextRetryAt: _nowProvider().add(_backoffDuration(nextRetryCount)),
            lastError: res?['_error']?.toString(),
          );
          await _persistQueue();
        }
        blockedOrderIds.add(current.orderId);
      }
    } finally {
      _isSyncing = false;
    }

    return OfflineSyncBatchResult(
      uploadedCount: uploadedCount,
      remainingCount: normalizedUser == null
          ? _items.length
          : itemsForUser(normalizedUser).length,
      authExpired: authExpired,
      updatedOrdersById: updatedOrdersById,
    );
  }

  /// Trộn các bước ảnh đang chờ gửi ngầm lên bản ghi `order` để UI (Trang chính + Chi tiết đơn)
  /// hiển thị ngay tiến độ B1..B4 cục bộ và không bị bật lùi khi server chưa nhận kịp ảnh.
  Map<String, dynamic> applyPendingOverlayToOrder(
    Map<String, dynamic> order, {
    String? userKey,
  }) {
    final int? oid = order['id'] is int
        ? order['id'] as int
        : int.tryParse('${order['id'] ?? ''}');
    if (oid == null) return order;

    final pending = itemsForOrder(oid, userKey: userKey);
    if (pending.isEmpty) return order;

    final merged = Map<String, dynamic>.from(order);
    final pendingTypes = <String>[];

    for (final item in pending) {
      pendingTypes.add(item.photoType);
      final capturedIso = item.gpsCapturedAt.isNotEmpty
          ? item.gpsCapturedAt
          : item.createdAt.toIso8601String();
      switch (item.photoType) {
        case 'pump_slip_before':
          merged['pump_slip_before_photo_url'] = item.localPhotoPath;
          merged['pump_slip_before_time'] = capturedIso;
          if (item.odoKm != null && item.odoKm! > 0) {
            merged['pump_slip_before_odo_km'] = item.odoKm;
          }
          if (item.note.isNotEmpty) {
            merged['pump_slip_before_note'] = item.note;
          }
          merged['pump_slip_before_gps_lat'] = item.gpsLat;
          merged['pump_slip_before_gps_lng'] = item.gpsLng;
          merged['pump_slip_before_gps_accuracy'] = item.gpsAccuracy;
          merged['pump_slip_before_gps_captured_at'] = capturedIso;
          merged['pump_slip_before_offline_pending'] = true;
          break;
        case 'weigh_slip':
          merged['weigh_slip_photo_url'] = item.localPhotoPath;
          merged['weigh_slip_time'] = capturedIso;
          if (item.tonnage != null) {
            merged['weigh_slip_tonnage'] = item.tonnage;
          }
          if (item.slipCode.isNotEmpty) {
            merged['weigh_slip_code'] = item.slipCode;
          }
          merged['weigh_slip_gps_lat'] = item.gpsLat;
          merged['weigh_slip_gps_lng'] = item.gpsLng;
          merged['weigh_slip_gps_accuracy'] = item.gpsAccuracy;
          merged['weigh_slip_gps_captured_at'] = capturedIso;
          merged['weigh_slip_offline_pending'] = true;
          break;
        case 'arrival_photo':
          merged['arrival_photo_url'] = item.localPhotoPath;
          merged['arrival_photo_time'] = capturedIso;
          if (item.odoKm != null && item.odoKm! > 0) {
            merged['arrival_photo_odo_km'] = item.odoKm;
          }
          if (item.note.isNotEmpty) {
            merged['arrival_photo_note'] = item.note;
          }
          merged['arrival_photo_gps_lat'] = item.gpsLat;
          merged['arrival_photo_gps_lng'] = item.gpsLng;
          merged['arrival_photo_gps_accuracy'] = item.gpsAccuracy;
          merged['arrival_photo_gps_captured_at'] = capturedIso;
          merged['arrival_photo_offline_pending'] = true;
          break;
        case 'delivery_slip':
          merged['delivery_slip_photo_url'] = item.localPhotoPath;
          merged['delivery_slip_time'] = capturedIso;
          if (item.note.isNotEmpty) {
            merged['delivery_slip_note'] = item.note;
          }
          merged['delivery_slip_gps_lat'] = item.gpsLat;
          merged['delivery_slip_gps_lng'] = item.gpsLng;
          merged['delivery_slip_gps_accuracy'] = item.gpsAccuracy;
          merged['delivery_slip_gps_captured_at'] = capturedIso;
          merged['delivery_slip_offline_pending'] = true;
          break;
      }
    }
    merged['_offline_pending_steps'] = pendingTypes;
    return merged;
  }

  static bool _isTransientOrAuthError(Map<String, dynamic>? res) {
    if (res == null) return true;
    if (res['_networkError'] == true) return true;
    final int? code = res['_statusCode'] is int
        ? res['_statusCode'] as int
        : int.tryParse('${res['_statusCode'] ?? ''}');
    if (code == null) {
      // Nếu không có mã HTTP (vd: test/service cũ báo lỗi kết nối), kiểm tra chuỗi lỗi
      final msg = (res['_error'] ?? '').toString().toLowerCase();
      return msg.contains('không thể kết nối') ||
          msg.contains('socket') ||
          msg.contains('timeout') ||
          msg.contains('connection') ||
          msg.contains('network') ||
          msg.contains('clientexception') ||
          msg.contains('failed host lookup');
    }
    return code == 401 || code == 408 || code == 429 || code >= 500;
  }

  static Duration _backoffDuration(int retryCount) {
    switch (retryCount) {
      case 1:
        return const Duration(seconds: 5);
      case 2:
        return const Duration(seconds: 15);
      case 3:
        return const Duration(seconds: 30);
      default:
        return const Duration(seconds: 60);
    }
  }

  static Future<void> _safeDeleteFile(String path) async {
    try {
      final f = File(path);
      if (await f.exists()) {
        await f.delete();
      }
    } catch (_) {}
  }
}
