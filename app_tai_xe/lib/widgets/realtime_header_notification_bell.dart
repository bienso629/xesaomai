import '../screens/notifications_screen.dart';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'center_loading_overlay.dart';
import '../config/api_config.dart';
import '../services/app_state.dart';
import '../services/admin_service.dart';
import '../models/breakdown_model.dart';

class RealtimeHeaderNotificationBell extends StatefulWidget {
  final bool onDarkHeader;
  const RealtimeHeaderNotificationBell({super.key, this.onDarkHeader = false});

  @override
  State<RealtimeHeaderNotificationBell> createState() =>
      _RealtimeHeaderNotificationBellState();
}

class _RealtimeHeaderNotificationBellState
    extends State<RealtimeHeaderNotificationBell>
    with SingleTickerProviderStateMixin {
  Timer? _timer;
  Timer? _initialDelayTimer;
  bool _isLoading = false;
  bool _isSilentFetchInFlight = false;
  bool _isPanelOpen = false;
  List<dynamic> _inspections = [];
  List<dynamic> _orders = [];
  List<dynamic> _fuelRequests = [];
  List<dynamic> _breakdowns = [];
  List<dynamic> _restRequests = [];

  late final AnimationController _animController;
  late final Animation<Offset> _slideAnim;
  late final Animation<double> _fadeAnim;
  late final ValueNotifier<List<Map<String, dynamic>>> _reportsNotifier;
  OverlayEntry? _slidePanelOverlay;

  @override
  void initState() {
    super.initState();
    _reportsNotifier = ValueNotifier<List<Map<String, dynamic>>>([]);
    _animController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 260),
    );
    _slideAnim = Tween<Offset>(
      begin: const Offset(1.0, 0.0),
      end: Offset.zero,
    ).animate(
      CurvedAnimation(
        parent: _animController,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.easeInCubic,
      ),
    );
    _fadeAnim = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(
        parent: _animController,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.easeInCubic,
      ),
    );

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        context.read<AppState>().ensureReadNotificationsLoaded();
      }
    });

    final bool isManager = _isManagementUser(context.read<AppState>());
    if (isManager) {
      _fetchData();
    } else {
      // Tài xế: nhường luồng mở màn chính tải trước, sau đó mới đồng bộ chuông
      _initialDelayTimer = Timer(const Duration(milliseconds: 600), () {
        if (mounted) _fetchData(silent: true);
      });
    }
    _timer = Timer.periodic(
      Duration(seconds: isManager ? 15 : 30),
      (_) {
        if (mounted) _fetchData(silent: true);
      },
    );
  }

  @override
  void dispose() {
    _initialDelayTimer?.cancel();
    _timer?.cancel();
    if (_isPanelOpen) {
      _slidePanelOverlay?.remove();
      _slidePanelOverlay = null;
    }
    _animController.dispose();
    _reportsNotifier.dispose();
    super.dispose();
  }

  Future<void> _fetchData({bool silent = false}) async {
    if (_isSilentFetchInFlight || (_isLoading && !silent)) return;
    _isSilentFetchInFlight = true;
    if (!silent) setState(() => _isLoading = true);
    try {
      final state = context.read<AppState>();
      final bool isManager = _isManagementUser(state);
      final String myPlate = state.selectedPlate.trim();
      final int? myUserId = state.currentUserId;

      final results = await Future.wait([
        isManager
            ? AdminService.fetchInspections()
            : AdminService.fetchInspectionsOrNull(
                plateNumber: myPlate.isNotEmpty ? myPlate : null,
                driverId: myUserId,
                matchPlateOrDriver: true,
                limit: 30,
              ),
        isManager
            ? AdminService.fetchOrdersOrNull(compact: true)
            : AdminService.fetchOrdersOrNull(
                plateNumber: myPlate.isNotEmpty ? myPlate : null,
                driverId: myUserId,
                matchPlateOrDriver: true,
                compact: true,
                limit: 60,
              ),
        AdminService.fetchFuelRequests(
          plateNumber: (!isManager && myPlate.isNotEmpty) ? myPlate : null,
          limit: isManager ? 50 : 20,
        ),
        AdminService.fetchBreakdowns(
          plateNumber: (!isManager && myPlate.isNotEmpty) ? myPlate : null,
          limit: isManager ? 80 : 20,
        ),
        AdminService.fetchRestRequests(
          plateNumber: (!isManager && myPlate.isNotEmpty) ? myPlate : null,
          limit: isManager ? 50 : 20,
        ),
      ]);
      if (mounted) {
        final nextInspections = results[0] ?? const <dynamic>[];
        final nextOrders = results[1];
        setState(() {
          if (nextInspections.isNotEmpty || _inspections.isEmpty) {
            _inspections = nextInspections;
          }
          if (nextOrders != null) {
            _orders = nextOrders;
          }
          _fuelRequests = results[2] ?? const <dynamic>[];
          _breakdowns = results[3] ?? const <dynamic>[];
          _restRequests = results[4] ?? const <dynamic>[];
          _isLoading = false;
        });
        final collected = _collectReports(state);
        await state.seedHistoricalNotificationsIfNeeded(collected);
        if (mounted) {
          _reportsNotifier.value = collected;
        }
      }
    } catch (_) {
      if (mounted && !silent) setState(() => _isLoading = false);
    } finally {
      _isSilentFetchInFlight = false;
    }
  }

  DateTime _parseTime(dynamic raw, [DateTime? fallback]) {
    if (raw != null) {
      final dt = DateTime.tryParse(raw.toString());
      if (dt != null) return dt.toLocal();
    }
    return fallback ?? DateTime.fromMillisecondsSinceEpoch(0);
  }

  String _formatClock(DateTime dt) {
    if (dt.millisecondsSinceEpoch == 0) return '--:--';
    final h = dt.hour.toString().padLeft(2, '0');
    final m = dt.minute.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final mo = dt.month.toString().padLeft(2, '0');
    return '$h:$m ($d/$mo)';
  }

  bool _isManagementUser(AppState state) {
    final username = (state.currentUsername ?? '').trim().toLowerCase();
    if (username == 'admin') return true;
    return state.userRoles.any(
      (r) => ['admin', 'manager', 'dispatcher'].contains(r.toLowerCase()),
    );
  }

  bool _matchesDriverScope(
    AppState state, {
    String plate = '',
    dynamic driverId,
    String driverUsername = '',
  }) {
    final myPlate = state.selectedPlate.trim().toUpperCase();
    final itemPlate = plate.trim().toUpperCase();
    if (myPlate.isNotEmpty && itemPlate.isNotEmpty && itemPlate == myPlate) {
      return true;
    }
    final myId = state.currentUserId;
    if (myId != null &&
        driverId != null &&
        int.tryParse(driverId.toString()) == myId) {
      return true;
    }
    final myUsername = (state.currentUsername ?? '').trim().toLowerCase();
    if (myUsername.isNotEmpty &&
        driverUsername.trim().toLowerCase() == myUsername) {
      return true;
    }
    return false;
  }

  List<Map<String, dynamic>> _collectReports(AppState state) {
    final reports = <Map<String, dynamic>>[];
    final bool isManager = _isManagementUser(state);

    // 1. Báo cáo Kiểm tra xe 5 ảnh
    for (final item in _inspections) {
      if (item is! Map) continue;
      final plate = (item['plate_number'] ?? 'Chưa rõ xe').toString();
      if (!isManager &&
          !_matchesDriverScope(
            state,
            plate: plate,
            driverId: item['driver_id'],
            driverUsername: (item['driver_username'] ?? '').toString(),
          )) {
        continue;
      }
      final driverName =
          (item['driver_name'] ?? item['driver_username'] ?? 'Tài xế')
              .toString();
      final phone = (item['driver_phone'] ?? '').toString();
      final flagStatus = (item['flag_status'] ?? 'pending').toString();
      final hasDeviation = item['flag_deviation_km'] == true;
      final hasAbnormal = item['has_abnormal_flag'] == true;
      final kmConfirmed = item['km_confirmed'] ?? item['km_ocr'];
      final flagReason = (item['flag_reason'] ?? '').toString().trim();
      final dt = _parseTime(item['completed_at'] ?? item['created_at']);
      final rawId = item['id'] ?? '${plate}_${dt.millisecondsSinceEpoch}';
      final notifId =
          'insp_${rawId}_${flagStatus}_${hasAbnormal}_$hasDeviation';

      String statusLabel;
      Color badgeColor;
      IconData iconData;
      String groupKey = 'INSPECTION';

      if (flagStatus == 'approved') {
        statusLabel = 'Đủ điều kiện nhận chuyến';
        badgeColor = Colors.green.shade700;
        iconData = Icons.verified_rounded;
      } else if (flagStatus == 'rejected' || hasAbnormal) {
        statusLabel = 'Yêu cầu chụp lại / Bất thường';
        badgeColor = Colors.red.shade700;
        iconData = Icons.report_problem_rounded;
        groupKey = 'ALERT';
      } else if (flagStatus == 'monitoring' || hasDeviation) {
        statusLabel = 'Đang theo dõi kỹ thuật';
        badgeColor = Colors.orange.shade800;
        iconData = Icons.visibility_rounded;
        groupKey = 'ALERT';
      } else {
        statusLabel = 'Vừa gửi 5 ảnh giao ca';
        badgeColor = Colors.blue.shade700;
        iconData = Icons.photo_camera_rounded;
      }

      final kmText =
          kmConfirmed != null ? 'ODO: $kmConfirmed km' : 'Đủ 5 góc ảnh';
      final desc = flagReason.isNotEmpty
          ? 'Kiểm tra xe $plate ($kmText) • Ghi chú: $flagReason'
          : 'Đã gửi báo cáo kiểm tra 5 ảnh xe $plate ($kmText)';

      reports.add({
        'id': notifId,
        'driver_name': driverName,
        'phone': phone,
        'plate': plate,
        'title': statusLabel,
        'description': desc,
        'time_label': _formatClock(dt),
        'timestamp': dt,
        'color': badgeColor,
        'icon': iconData,
        'group': groupKey,
        'type': 'INSPECTION',
      });
    }

    // 2. Báo cáo Đơn hàng & Cảnh báo GPS ngoài bán kính
    for (final o in _orders) {
      if (o is! Map) continue;
      final orderCode = (o['order_code'] ?? '').toString();
      final plate = (o['assigned_vehicle_plate'] ?? '').toString();
      final driverName = (o['driver_name'] ?? '').toString();
      if (plate.isEmpty && driverName.isEmpty) continue;
      if (!isManager &&
          !_matchesDriverScope(
            state,
            plate: plate,
            driverId: o['assigned_driver_id'],
          )) {
        continue;
      }

      final status = (o['status'] ?? 'assigned').toString().toLowerCase();
      final product = (o['product_name'] ?? 'Vật liệu').toString();
      final pickup = (o['pickup_address'] ?? '').toString();
      final delivery = (o['delivery_address'] ?? '').toString();
      final tons = o['cargo_weight_tons'];
      final dt = _parseTime(o['updated_at'] ?? o['created_at']);
      final rawOrderId =
          o['id'] ?? (orderCode.isNotEmpty ? orderCode : dt.millisecondsSinceEpoch);
      final bool hasFactoryIn =
          (o['pump_slip_before_photo_url'] ?? '').toString().trim().isNotEmpty;
      final bool hasDeliverySlip =
          (o['delivery_slip_photo_url'] ?? '').toString().trim().isNotEmpty;
      final bool hasArrivalPhoto =
          (o['arrival_photo_url'] ?? '').toString().trim().isNotEmpty;
      final bool hasWeighSlip =
          (o['weigh_slip_photo_url'] ?? '').toString().trim().isNotEmpty;
      final String photoMilestoneTag =
          '${hasFactoryIn ? 'f' : ''}${hasWeighSlip ? 'w' : ''}${hasArrivalPhoto ? 'a' : ''}${hasDeliverySlip ? 'd' : ''}';
      final orderNotifId = 'order_${rawOrderId}_${status}_$photoMilestoneTag';

      String statusLabel;
      Color badgeColor;
      IconData iconData;
      String groupKey = 'TRIP';

      switch (status) {
        case 'completed':
        case 'done':
          statusLabel = 'Hoàn thành chuyến hàng';
          badgeColor = Colors.green.shade700;
          iconData = Icons.task_alt_rounded;
          break;
        case 'delayed':
        case 'incident':
        case 'cancelled':
          statusLabel = 'Cảnh báo chậm trễ / Sự cố';
          badgeColor = Colors.red.shade700;
          iconData = Icons.warning_amber_rounded;
          groupKey = 'ALERT';
          break;
        case 'in_progress':
        case 'in_transit':
        case 'delivering':
        case 'moving':
          if (hasDeliverySlip) {
            statusLabel = 'B4. Đã giao hàng xong • Chờ duyệt hoàn thành';
            badgeColor = Colors.teal.shade700;
            iconData = Icons.fact_check_rounded;
          } else if (hasArrivalPhoto) {
            statusLabel = 'B3. Đã đến công trình (Taplo)';
            badgeColor = Colors.teal.shade700;
            iconData = Icons.location_on_rounded;
          } else if (hasWeighSlip) {
            statusLabel = 'B2. Đã ra nhà máy (Phiếu cân)';
            badgeColor = Colors.blue.shade700;
            iconData = Icons.local_shipping_rounded;
          } else if (hasFactoryIn) {
            statusLabel = 'B1. Đã vào nhà máy (Taplo)';
            badgeColor = Colors.lightBlue.shade700;
            iconData = Icons.speed_outlined;
          } else {
            statusLabel = 'Đang vận chuyển trên đường';
            badgeColor = Colors.blue.shade700;
            iconData = Icons.local_shipping_rounded;
          }
          break;
        case 'arrived':
        case 'at_site':
          statusLabel = 'Đã đến điểm giao hàng';
          badgeColor = Colors.teal.shade700;
          iconData = Icons.location_on_rounded;
          break;
        case 'pumping':
        case 'unloading':
          statusLabel = 'Đang bơm / xả hàng';
          badgeColor = Colors.indigo.shade700;
          iconData = Icons.downloading_rounded;
          break;
        default:
          statusLabel = 'Đã nhận lệnh điều động';
          badgeColor = Colors.amber.shade900;
          iconData = Icons.assignment_ind_rounded;
      }

      final weightStr = tons != null ? ' • $tons tấn' : '';
      reports.add({
        'id': orderNotifId,
        'driver_name': driverName.isNotEmpty ? driverName : 'Tài xế xe $plate',
        'phone': '',
        'plate': plate.isNotEmpty ? plate : 'Chưa gán xe',
        'title': statusLabel,
        'description':
            'Đơn $orderCode ($product$weightStr): $pickup → $delivery',
        'time_label': _formatClock(dt),
        'timestamp': dt,
        'color': badgeColor,
        'icon': iconData,
        'group': groupKey,
        'type': 'ORDER',
      });

      // Kiểm tra xem có ảnh nào bị CẢNH BÁO NGOÀI BÁN KÍNH GPS (matched == 'NONE')
      final photoGeo = o['photo_geo_check'];
      if (photoGeo is Map) {
        photoGeo.forEach((photoType, checkData) {
          if (checkData is Map && checkData['matched'] == 'NONE') {
            final pName = _getPhotoTypeName(photoType.toString());
            final distPickup =
                checkData['pickup_distance_m'] ?? checkData['pickup_dist_m'];
            final distDelivery = checkData['delivery_distance_m'] ??
                checkData['delivery_dist_m'];

            String distMsg = '';
            if (distPickup != null && distDelivery != null) {
              distMsg =
                  ' (Cách Nhận: ${distPickup}m, Cách Giao: ${distDelivery}m)';
            }

            reports.add({
              'id': 'gps_${rawOrderId}_$photoType',
              'driver_name':
                  driverName.isNotEmpty ? driverName : 'Tài xế xe $plate',
              'phone': '',
              'plate': plate.isNotEmpty ? plate : 'Chưa gán xe',
              'title': 'CẢNH BÁO GPS: Ảnh ngoài bán kính',
              'description':
                  'Đơn $orderCode: Chụp ảnh $pName không thuộc Nơi nhận & Điểm giao$distMsg',
              'time_label': _formatClock(dt),
              'timestamp': dt,
              'color': Colors.red.shade700,
              'icon': Icons.location_off_rounded,
              'group': 'ALERT',
              'type': 'GPS_ALERT',
            });
          }
        });
      }
    }

    // 3. Báo cáo hỏng xe từ máy chủ (bảng bao_hong) & dự phòng phiên cục bộ AppState
    final Set<String> serverBreakdownPlatesPending = {};
    for (final item in _breakdowns) {
      if (item is! Map) continue;
      final plate = (item['plate_number'] ?? 'Chưa rõ xe').toString();
      if (!isManager &&
          !_matchesDriverScope(
            state,
            plate: plate,
            driverId: item['driver_id'],
            driverUsername: (item['driver_username'] ?? '').toString(),
          )) {
        continue;
      }
      final bhId = item['id'];
      final driverName =
          (item['driver_name'] ?? item['driver_username'] ?? 'Tài xế')
              .toString();
      final phone = (item['driver_phone'] ?? '').toString();
      final category = (item['category'] ?? 'Sự cố kỹ thuật').toString();
      final description = (item['description'] ?? '').toString().trim();
      final decision =
          (item['decision'] ?? 'pending').toString().trim().toLowerCase();
      final vehStatus =
          (item['vehicle_status'] ?? '').toString().trim().toLowerCase();
      final isResumed = decision == 'resumed' || decision == 'cho_chay';
      final dt = _parseTime(
        isResumed
            ? (item['decided_at'] ?? item['created_at'])
            : item['created_at'],
      );
      if (!isResumed) {
        serverBreakdownPlatesPending.add(plate.trim().toUpperCase());
      }

      final String title = isResumed
          ? 'Xe đã chạy lại sau báo hỏng ($category)'
          : 'Báo hỏng xe: $category';
      final String desc = isResumed
          ? 'Xe $plate đã khắc phục xong sự cố ($category) và trở lại trạng thái Sẵn sàng hoạt động'
          : (description.isNotEmpty
              ? description
              : 'Tài xế báo hỏng xe $plate ($category) • Xe đang tạm dừng');

      reports.add({
        'id': 'breakdown_srv_${bhId}_$decision',
        'breakdown_id': bhId,
        'breakdown_decision': decision,
        'breakdown_vehicle_status': vehStatus,
        'breakdown_category': category,
        'breakdown_photo_url': (item['img_url'] ?? '').toString().trim(),
        'breakdown_description': description,
        'driver_name': driverName,
        'phone': phone,
        'plate': plate,
        'title': title,
        'description': desc,
        'time_label': _formatClock(dt),
        'timestamp': dt,
        'color': isResumed ? Colors.green.shade700 : Colors.red.shade700,
        'icon': isResumed
            ? Icons.play_circle_filled_rounded
            : Icons.car_crash_rounded,
        'group': isResumed ? 'TRIP' : 'ALERT',
        'type': 'BREAKDOWN',
      });
    }

    for (final b in state.breakdownReports) {
      if (serverBreakdownPlatesPending
          .contains(b.vehiclePlate.trim().toUpperCase())) {
        continue;
      }
      final dt = b.timestamp;
      reports.add({
        'id': 'breakdown_${b.id}_${b.decision}',
        'driver_name': state.currentDriverName,
        'phone': '',
        'plate': b.vehiclePlate,
        'title': 'Báo hỏng xe: ${b.category.displayName}',
        'description': b.description.isNotEmpty
            ? b.description
            : 'Tài xế gửi cảnh báo sự cố kỹ thuật cần hỗ trợ',
        'time_label': _formatClock(dt),
        'timestamp': dt,
        'color': Colors.red.shade700,
        'icon': Icons.car_crash_rounded,
        'group': 'ALERT',
        'type': 'VEHICLE',
      });
    }

    // 4. Báo cáo Đề xuất đổ dầu & Mở Mã QR 1 lần (Task T2)
    for (final item in _fuelRequests) {
      if (item is! Map) continue;
      final reqId = item['id'];
      final plate = (item['plate_number'] ?? 'Chưa rõ xe').toString();
      if (!isManager &&
          !_matchesDriverScope(
            state,
            plate: plate,
            driverId: item['driver_id'],
            driverUsername: (item['driver_username'] ?? '').toString(),
          )) {
        continue;
      }
      final driverName =
          (item['resolved_driver_name'] ?? item['driver_name'] ?? 'Tài xế')
              .toString();
      final phone = (item['driver_phone'] ?? '').toString();
      final st = (item['status'] ?? 'pending').toString().toLowerCase();
      final stationName =
          (item['resolved_gas_station_name'] ??
                  item['gas_station_name'] ??
                  'Cây dầu')
              .toString();
      final beforeKm = item['before_odo_km'];
      final afterKm = item['after_odo_km'];
      final liters = item['liters_filled'];
      final dt = _parseTime(
        item['completed_at'] ??
            item['approved_at'] ??
            item['updated_at'] ??
            item['requested_at'],
      );
      final notifId = 'fuel_${reqId}_$st';

      String title;
      String desc;
      Color badgeColor;
      IconData iconData;
      String groupKey;

      if (st == 'pending') {
        title = 'Đề xuất đổ dầu • Chờ duyệt mở Mã QR';
        desc =
            'Xe $plate xin đổ dầu tại $stationName${beforeKm != null ? ' • Taplo: $beforeKm km' : ''} (Đã chụp ảnh Đồng hồ taplo)';
        badgeColor = Colors.deepOrange.shade700;
        iconData = Icons.local_gas_station_rounded;
        groupKey = 'ALERT';
      } else if (st == 'approved') {
        title = 'Đã duyệt đổ dầu • Đang mở Mã QR 1 lần';
        desc =
            'Xe $plate đang mở Mã QR tại $stationName • Chờ tài xế chụp Taplo + Phiếu nhận dầu để đóng QR';
        badgeColor = Colors.green.shade700;
        iconData = Icons.qr_code_2_rounded;
        groupKey = 'TRIP';
      } else if (st == 'completed') {
        title = 'Hoàn tất đổ dầu & Nghiệm thu (Đã ẩn QR)';
        desc =
            'Xe $plate đã đổ dầu xong tại $stationName${liters != null ? ' ($liters lít)' : ''}${afterKm != null ? ' • Taplo sau đổ: $afterKm km' : ''}';
        badgeColor = Colors.teal.shade700;
        iconData = Icons.verified_rounded;
        groupKey = 'TRIP';
      } else {
        title = 'Từ chối đề xuất đổ dầu';
        desc = 'Xe $plate tại $stationName';
        badgeColor = Colors.red.shade700;
        iconData = Icons.cancel_outlined;
        groupKey = 'ALERT';
      }

      reports.add({
        'id': notifId,
        'fuel_request_id': reqId,
        'fuel_status': st,
        'driver_name': driverName,
        'phone': phone,
        'plate': plate,
        'title': title,
        'description': desc,
        'time_label': _formatClock(dt),
        'timestamp': dt,
        'color': badgeColor,
        'icon': iconData,
        'group': groupKey,
        'type': 'FUEL_REQUEST',
      });
    }

    // 5. Yêu cầu Báo nghỉ của Tài xế (chờ Điều phối / Quản lý đồng ý)
    String formatRestDateVn(dynamic raw) {
      final s = (raw ?? '').toString().trim();
      if (s.isEmpty) return '--/--/----';
      final dt = DateTime.tryParse(s.length >= 10 ? s.substring(0, 10) : s);
      if (dt == null) return s;
      return '${dt.day.toString().padLeft(2, '0')}/${dt.month.toString().padLeft(2, '0')}/${dt.year}';
    }

    for (final item in _restRequests) {
      if (item is! Map) continue;
      final reqId = item['id'];
      final plate = (item['plate_number'] ?? 'Chưa rõ xe').toString();
      if (!isManager &&
          !_matchesDriverScope(
            state,
            plate: plate,
            driverId: item['driver_id'],
            driverUsername:
                (item['resolved_driver_username'] ??
                        item['driver_username'] ??
                        '')
                    .toString(),
          )) {
        continue;
      }
      final st = (item['status'] ?? 'pending').toString().trim().toLowerCase();
      if (st == 'cancelled') continue;
      final driverName =
          (item['resolved_driver_name'] ?? item['driver_name'] ?? 'Tài xế')
              .toString();
      final phone = (item['driver_phone'] ?? '').toString();
      final startVn = (item['rest_start_date_vn'] ?? '').toString().isNotEmpty
          ? item['rest_start_date_vn'].toString()
          : formatRestDateVn(item['rest_start_date']);
      final returnVn = (item['return_work_date_vn'] ?? '').toString().isNotEmpty
          ? item['return_work_date_vn'].toString()
          : formatRestDateVn(item['return_work_date']);
      final restDays = item['rest_days'];
      final reason = (item['reason'] ?? '').toString().trim();
      final reviewNote = (item['review_note'] ?? '').toString().trim();
      final reviewedBy = (item['reviewed_by_name'] ?? '').toString().trim();
      final dt = _parseTime(
        item['reviewed_at'] ?? item['updated_at'] ?? item['created_at'],
      );
      final notifId = 'rest_${reqId}_$st';

      String title;
      String desc;
      Color badgeColor;
      IconData iconData;
      String groupKey;
      final daysText = restDays != null ? ' ($restDays ngày)' : '';

      if (st == 'pending') {
        title = 'Yêu cầu Báo nghỉ • Chờ duyệt';
        desc =
            'Xe $plate xin nghỉ $startVn → làm lại $returnVn$daysText${reason.isNotEmpty ? ' • Lý do: $reason' : ''}';
        badgeColor = Colors.deepOrange.shade700;
        iconData = Icons.event_busy_rounded;
        groupKey = 'ALERT';
      } else if (st == 'approved') {
        title = 'Đã duyệt Báo nghỉ';
        desc =
            'Xe $plate nghỉ từ $startVn, làm việc lại $returnVn$daysText${reviewedBy.isNotEmpty ? ' • Duyệt bởi: $reviewedBy' : ''}';
        badgeColor = Colors.teal.shade700;
        iconData = Icons.event_available_rounded;
        groupKey = 'TRIP';
      } else if (st == 'completed') {
        title = 'Đã kết thúc Báo nghỉ (Chạy lại)';
        desc = 'Xe $plate đã trở lại hoạt động (lịch nghỉ $startVn → $returnVn)';
        badgeColor = Colors.green.shade700;
        iconData = Icons.play_circle_filled_rounded;
        groupKey = 'TRIP';
      } else {
        title = 'Từ chối yêu cầu Báo nghỉ';
        desc =
            'Xe $plate ($startVn → $returnVn)${reviewNote.isNotEmpty ? ' • Lý do: $reviewNote' : ''}';
        badgeColor = Colors.red.shade700;
        iconData = Icons.cancel_outlined;
        groupKey = 'ALERT';
      }

      reports.add({
        'id': notifId,
        'rest_request_id': reqId,
        'rest_status': st,
        'rest_start_vn': startVn,
        'rest_return_vn': returnVn,
        'rest_days': restDays,
        'rest_reason': reason,
        'rest_review_note': reviewNote,
        'rest_reviewed_by': reviewedBy,
        'driver_name': driverName,
        'phone': phone,
        'plate': plate,
        'title': title,
        'description': desc,
        'time_label': _formatClock(dt),
        'timestamp': dt,
        'color': badgeColor,
        'icon': iconData,
        'group': groupKey,
        'type': 'REST_REQUEST',
      });
    }

    // Sắp xếp mới nhất lên đầu
    reports.sort((a, b) {
      final tA = a['timestamp'] as DateTime;
      final tB = b['timestamp'] as DateTime;
      return tB.compareTo(tA);
    });

    return reports;
  }

  String _getPhotoTypeName(String key) {
    switch (key) {
      case 'pump_slip_before':
        return 'B1. Vào nhà máy (Taplo)';
      case 'weigh_slip':
        return 'B2. Ra nhà máy (Phiếu cân)';
      case 'arrival_photo':
        return 'B3. Đến công trình (Taplo)';
      case 'delivery_slip':
        return 'B4. Giao hàng xong (BB giao hàng)';
      default:
        return 'Giao nhận ca';
    }
  }

  double _calculateTopOffset() {
    final mediaQuery = MediaQuery.of(context);
    final topPadding = mediaQuery.padding.top;
    final RenderBox? box = context.findRenderObject() as RenderBox?;
    if (box != null && box.hasSize) {
      final pos = box.localToGlobal(Offset.zero);
      final calculatedBottom = pos.dy + box.size.height + 4.0;
      final standard = kToolbarHeight + topPadding + 1.0;
      if ((calculatedBottom - standard).abs() < 12.0) {
        return standard;
      }
      return calculatedBottom;
    }
    return kToolbarHeight + topPadding + 1.0;
  }

  void _toggleSlidePanel() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => const NotificationsScreen(),
      ),
    );
  }

  void _openSlidePanel() {
    if (_isPanelOpen) return;
    _slidePanelOverlay?.remove();
    _slidePanelOverlay = _buildOverlayEntry();
    Overlay.of(context).insert(_slidePanelOverlay!);
    setState(() => _isPanelOpen = true);
    _animController.forward();
  }

  Future<void> _closeSlidePanel() async {
    if (!_isPanelOpen) return;
    setState(() => _isPanelOpen = false);
    try {
      await _animController.reverse();
    } catch (_) {}
    if (!_isPanelOpen) {
      _slidePanelOverlay?.remove();
      _slidePanelOverlay = null;
    }
  }

  OverlayEntry _buildOverlayEntry() {
    return OverlayEntry(
      builder: (ctx) {
        final size = MediaQuery.of(ctx).size;
        final topOffset = _calculateTopOffset();
        final panelWidth = size.width > 500 ? 400.0 : size.width * 0.92;

        return CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.escape): _closeSlidePanel,
          },
          child: Focus(
            autofocus: true,
            child: Stack(
              children: [
                // 1. Nền mờ Backdrop bên dưới Header
                Positioned(
                  left: 0,
                  top: topOffset,
                  right: 0,
                  bottom: 0,
                  child: FadeTransition(
                    opacity: _fadeAnim,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: _closeSlidePanel,
                      child: Container(
                        color: Colors.black.withValues(alpha: 0.25),
                      ),
                    ),
                  ),
                ),

                // 2. Slide Panel từ lề phải
                Positioned(
                  top: topOffset,
                  bottom: 0,
                  right: 0,
                  width: panelWidth,
                  child: SlideTransition(
                    position: _slideAnim,
                    child: Material(
                      elevation: 16,
                      shadowColor: Colors.black54,
                      child: Container(
                        decoration: BoxDecoration(
                          color: Colors.white,
                          border: Border(
                            left: BorderSide(
                              color: Colors.grey.shade300,
                              width: 1,
                            ),
                          ),
                        ),
                        child: _SlideNotificationPanelContent(
                          reportsNotifier: _reportsNotifier,
                          onRefresh: () => _fetchData(silent: false),
                          onClose: _closeSlidePanel,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final reports = _collectReports(state);

    // Đảm bảo dữ liệu lịch sử cũ trước hôm nay đã được seed lần đầu cho tài khoản hiện tại
    if ((!state.isNotifStorageReady || !state.isNotifInitialSeeded) &&
        reports.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          state.seedHistoricalNotificationsIfNeeded(reports);
        }
      });
    }

    // Cập nhật tức thì danh sách báo cáo khi có biến động số lượng hoặc bản tin đầu
    final String prevFirstId = _reportsNotifier.value.isNotEmpty
        ? (_reportsNotifier.value.first['id'] ?? '').toString()
        : '';
    final String currFirstId =
        reports.isNotEmpty ? (reports.first['id'] ?? '').toString() : '';
    if (_reportsNotifier.value.length != reports.length ||
        prevFirstId != currFirstId) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _reportsNotifier.value = reports;
        }
      });
    }

    final unreadReports = reports
        .where((r) => !state.isNotificationRead((r['id'] ?? '').toString()))
        .toList();
    final int unreadCount = unreadReports.length;
    final int unreadAlertCount =
        unreadReports.where((r) => r['group'] == 'ALERT').length;
    final int totalCount = reports.length;

    final bool isActive = _isPanelOpen;
    final bool hasUnreadAlert = unreadAlertCount > 0;
    final bool hasAnyUnread = unreadCount > 0;

    final Color activeThemeColor =
        hasUnreadAlert ? Colors.red.shade600 : Colors.blue.shade700;

    String tooltipText;
    if (isActive) {
      tooltipText = 'Đóng bảng thông báo';
    } else if (hasAnyUnread) {
      tooltipText = hasUnreadAlert
          ? 'Báo cáo Realtime: $unreadCount tin chưa đọc ($unreadAlertCount cảnh báo mới)'
          : 'Báo cáo Realtime: $unreadCount tin mới chưa đọc';
    } else {
      tooltipText = 'Báo cáo Realtime: Đã đọc tất cả ($totalCount thông báo)';
    }

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
      decoration: BoxDecoration(
        color: isActive
            ? (hasUnreadAlert ? Colors.red.shade50 : Colors.blue.shade50)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(4),
        border: isActive
            ? Border.all(
                color: hasUnreadAlert
                    ? Colors.red.shade400
                    : Colors.blue.shade600,
                width: 1.5,
              )
            : Border.all(color: Colors.transparent, width: 1.5),
      ),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          IconButton(
            icon: Icon(
              hasUnreadAlert
                  ? Icons.notifications_active_rounded
                  : (hasAnyUnread || isActive
                      ? Icons.notifications_rounded
                      : Icons.notifications_none_rounded),
              color: hasUnreadAlert
                  ? Colors.red.shade600
                  : (hasAnyUnread || isActive
                      ? Colors.blue.shade800
                      : Colors.blueGrey.shade700),
              size: 22,
            ),
            tooltip: tooltipText,
            onPressed: _toggleSlidePanel,
          ),
          // Chỉ hiển thị con số trên chuông khi thực sự có tin CHƯA ĐỌC
          if (hasAnyUnread)
            Positioned(
              right: 4,
              top: 4,
              child: GestureDetector(
                onTap: _toggleSlidePanel,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 5, vertical: 2),
                  decoration: BoxDecoration(
                    color: activeThemeColor,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: Colors.white, width: 1.5),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.15),
                        blurRadius: 4,
                        offset: const Offset(0, 2),
                      ),
                    ],
                  ),
                  constraints:
                      const BoxConstraints(minWidth: 16, minHeight: 16),
                  child: Text(
                    unreadCount > 99 ? '99+' : '$unreadCount',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 10,
                      fontWeight: FontWeight.bold,
                    ),
                    textAlign: TextAlign.center,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _SlideNotificationPanelContent extends StatefulWidget {
  final ValueNotifier<List<Map<String, dynamic>>> reportsNotifier;
  final Future<void> Function() onRefresh;
  final VoidCallback onClose;

  const _SlideNotificationPanelContent({
    required this.reportsNotifier,
    required this.onRefresh,
    required this.onClose,
  });

  @override
  State<_SlideNotificationPanelContent> createState() =>
      _SlideNotificationPanelContentState();
}

class _SlideNotificationPanelContentState
    extends State<_SlideNotificationPanelContent> {
  String _filterGroup = 'ALL'; // ALL, UNREAD, ALERT
  bool _isRefreshing = false;

  bool _canReviewFuel(AppState state) {
    final username = (state.currentUsername ?? '').trim().toLowerCase();
    if (username == 'admin') return true;
    return state.userRoles.any(
      (r) => ['admin', 'manager', 'dispatcher'].contains(r.toLowerCase()),
    );
  }

  String _resolveFullPhotoUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return trimmed;
    }
    if (trimmed.startsWith('/')) {
      return '${ApiConfig.host}$trimmed';
    }
    return '${ApiConfig.host}/$trimmed';
  }

  void _showBreakdownDetailDialog(
    BuildContext context,
    Map<String, dynamic> item, {
    required bool canManage,
  }) {
    final plate = (item['plate'] ?? '').toString();
    final driver = (item['driver_name'] ?? 'Tài xế').toString();
    final phone = (item['phone'] ?? '').toString();
    final category = (item['breakdown_category'] ?? 'Sự cố kỹ thuật').toString();
    final desc = (item['breakdown_description'] ?? item['description'] ?? '')
        .toString()
        .trim();
    final time = (item['time_label'] ?? '').toString();
    final decision = (item['breakdown_decision'] ?? 'pending').toString();
    final vehStatus = (item['breakdown_vehicle_status'] ?? '').toString();
    final photoUrl = _resolveFullPhotoUrl(
      (item['breakdown_photo_url'] ?? '').toString(),
    );
    final bool isStillBroken =
        decision == 'pending' || vehStatus == 'maintenance';

    showDialog(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        title: Row(
          children: [
            Icon(
              isStillBroken
                  ? Icons.car_crash_rounded
                  : Icons.play_circle_filled_rounded,
              color:
                  isStillBroken ? Colors.red.shade700 : Colors.green.shade700,
              size: 20,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                isStillBroken
                    ? 'Chi tiết Báo hỏng - Xe $plate'
                    : 'Đã chạy lại sau báo hỏng - Xe $plate',
                style: const TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        ),
        content: SizedBox(
          width: 440,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: isStillBroken
                        ? Colors.red.shade50
                        : Colors.green.shade50,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(
                      color: isStillBroken
                          ? Colors.red.shade200
                          : Colors.green.shade200,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Tài xế: $driver${phone.isNotEmpty ? ' ($phone)' : ''}',
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Hạng mục sự cố: $category • Thời gian: $time',
                        style: TextStyle(
                          fontSize: 12.5,
                          color: Colors.grey.shade800,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Trạng thái hiện tại: ${isStillBroken ? "Đang Báo hỏng / Sửa chữa" : "Đã chạy lại (Sẵn sàng hoạt động)"}',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: isStillBroken
                              ? Colors.red.shade800
                              : Colors.green.shade800,
                        ),
                      ),
                    ],
                  ),
                ),
                if (desc.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  const Text(
                    'Mô tả sự cố:',
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 4),
                  Text(desc, style: const TextStyle(fontSize: 13)),
                ],
                if (photoUrl.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  const Text(
                    'Ảnh hiện trường:',
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 6),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: Container(
                      width: double.infinity,
                      height: 220,
                      color: Colors.black12,
                      child: Image.network(
                        photoUrl,
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) => const Center(
                          child: Icon(Icons.broken_image_outlined, size: 40),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx),
            child: const Text('Đóng'),
          ),
          if (canManage && isStillBroken && plate.isNotEmpty)
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.green.shade700,
                foregroundColor: Colors.white,
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
              icon: const Icon(Icons.play_arrow_rounded, size: 16),
              label: const Text('Kích hoạt Chạy lại'),
              onPressed: () async {
                final res = await AdminService.updateVehicle(plate, {
                  'status': 'ready',
                });
                if (!dialogCtx.mounted) return;
                Navigator.pop(dialogCtx);
                if (!context.mounted) return;
                if (res['success'] == true) {
                  widget.onRefresh();
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      backgroundColor: Colors.green.shade700,
                      content: Text(
                        'Đã kích hoạt xe $plate trở lại trạng thái Sẵn sàng hoạt động',
                      ),
                    ),
                  );
                } else {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      backgroundColor: Colors.red.shade700,
                      content: Text(
                        (res['message'] ?? 'Không thể cập nhật trạng thái xe')
                            .toString(),
                      ),
                    ),
                  );
                }
              },
            ),
        ],
      ),
    );
  }

  Future<void> _handleReviewRestRequest(
    BuildContext context, {
    required int reqId,
    required String plate,
    required String action,
    String? note,
    String? notifId,
    bool isRead = false,
  }) async {
    final res = await AdminService.reviewRestRequest(
      reqId,
      action: action,
      note: note,
    );
    if (!context.mounted) return;
    if (res['success'] == true) {
      if (notifId != null && !isRead) {
        context.read<AppState>().markNotificationRead(notifId);
      }
      widget.onRefresh();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor:
              action == 'approve' ? Colors.green.shade700 : Colors.blueGrey.shade700,
          content: Text(
            action == 'approve'
                ? 'Đã duyệt Báo nghỉ cho xe $plate. Xe sẽ tự chuyển sang Báo nghỉ đúng ngày bắt đầu nghỉ.'
                : 'Đã từ chối yêu cầu Báo nghỉ của xe $plate.',
          ),
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.red.shade700,
          content: Text(
            (res['message'] ?? 'Không thể xử lý yêu cầu Báo nghỉ').toString(),
          ),
        ),
      );
    }
  }

  Future<void> _promptRejectRestRequest(
    BuildContext context, {
    required int reqId,
    required String plate,
    String? notifId,
    bool isRead = false,
  }) async {
    final noteCtrl = TextEditingController();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        title: Text(
          'Từ chối Báo nghỉ — Xe $plate',
          style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.bold),
        ),
        content: TextField(
          controller: noteCtrl,
          maxLines: 2,
          decoration: const InputDecoration(
            labelText: 'Lý do từ chối (tùy chọn)',
            hintText: 'Nhập lý do từ chối yêu cầu báo nghỉ...',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx, false),
            child: const Text('Hủy'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.red.shade700,
              foregroundColor: Colors.white,
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
            ),
            onPressed: () => Navigator.pop(dialogCtx, true),
            child: const Text('Từ chối'),
          ),
        ],
      ),
    );
    final note = noteCtrl.text.trim();
    noteCtrl.dispose();
    if (confirmed != true || !context.mounted) return;
    await _handleReviewRestRequest(
      context,
      reqId: reqId,
      plate: plate,
      action: 'reject',
      note: note,
      notifId: notifId,
      isRead: isRead,
    );
  }

  void _showRestRequestDetailDialog(
    BuildContext context,
    Map<String, dynamic> item, {
    required bool canManage,
  }) {
    final int? reqId = int.tryParse((item['rest_request_id'] ?? '').toString());
    final plate = (item['plate'] ?? '').toString();
    final driver = (item['driver_name'] ?? 'Tài xế').toString();
    final phone = (item['phone'] ?? '').toString();
    final st = (item['rest_status'] ?? 'pending').toString();
    final startVn = (item['rest_start_vn'] ?? '--/--/----').toString();
    final returnVn = (item['rest_return_vn'] ?? '--/--/----').toString();
    final restDays = item['rest_days'];
    final reason = (item['rest_reason'] ?? '').toString().trim();
    final reviewNote = (item['rest_review_note'] ?? '').toString().trim();
    final reviewedBy = (item['rest_reviewed_by'] ?? '').toString().trim();
    final bool isPending = st == 'pending';

    String statusText = 'Đang chờ duyệt';
    Color statusColor = Colors.deepOrange.shade800;
    if (st == 'approved') {
      statusText = 'Đã duyệt Báo nghỉ';
      statusColor = Colors.teal.shade800;
    } else if (st == 'rejected') {
      statusText = 'Đã từ chối';
      statusColor = Colors.red.shade800;
    } else if (st == 'completed') {
      statusText = 'Đã kết thúc (Chạy lại)';
      statusColor = Colors.green.shade800;
    }

    showDialog(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        title: Row(
          children: [
            Icon(
              isPending
                  ? Icons.event_busy_rounded
                  : Icons.event_available_rounded,
              color: statusColor,
              size: 20,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Yêu cầu Báo nghỉ — Xe $plate',
                style: const TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        ),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.grey.shade50,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.grey.shade300),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Tài xế: $driver${phone.isNotEmpty ? ' ($phone)' : ''}',
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'Ngày bắt đầu nghỉ: $startVn',
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Ngày làm việc lại: $returnVn${restDays != null ? ' ($restDays ngày nghỉ)' : ''}',
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'Trạng thái: $statusText',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.bold,
                        color: statusColor,
                      ),
                    ),
                    if (reviewedBy.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        'Người duyệt: $reviewedBy',
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.grey.shade700,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (reason.isNotEmpty) ...[
                const SizedBox(height: 10),
                const Text(
                  'Lý do báo nghỉ:',
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 4),
                Text(reason, style: const TextStyle(fontSize: 13)),
              ],
              if (reviewNote.isNotEmpty) ...[
                const SizedBox(height: 10),
                const Text(
                  'Ghi chú duyệt / từ chối:',
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 4),
                Text(reviewNote, style: const TextStyle(fontSize: 13)),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx),
            child: const Text('Đóng'),
          ),
          if (canManage && isPending && reqId != null) ...[
            OutlinedButton(
              style: OutlinedButton.styleFrom(
                foregroundColor: Colors.red.shade700,
                side: BorderSide(color: Colors.red.shade300),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
              onPressed: () {
                Navigator.pop(dialogCtx);
                _promptRejectRestRequest(
                  context,
                  reqId: reqId,
                  plate: plate,
                  notifId: (item['id'] ?? '').toString(),
                );
              },
              child: const Text('Từ chối'),
            ),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.green.shade700,
                foregroundColor: Colors.white,
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
              icon: const Icon(Icons.check_circle_outline, size: 16),
              label: const Text('Đồng ý Báo nghỉ'),
              onPressed: () async {
                Navigator.pop(dialogCtx);
                await _handleReviewRestRequest(
                  context,
                  reqId: reqId,
                  plate: plate,
                  action: 'approve',
                  notifId: (item['id'] ?? '').toString(),
                );
              },
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final bool canReviewFuel = _canReviewFuel(state);

    return CenterLoadingOverlay(
      isLoading: _isRefreshing,
      message: 'Đang làm mới thông báo...',
      child: ValueListenableBuilder<List<Map<String, dynamic>>>(
        valueListenable: widget.reportsNotifier,
        builder: (ctx, allReports, _) {
          final int unreadCount = allReports
              .where(
                (r) => !state.isNotificationRead((r['id'] ?? '').toString()),
              )
              .length;
          final int alertCount =
              allReports.where((r) => r['group'] == 'ALERT').length;

          final filtered = allReports.where((r) {
            final id = (r['id'] ?? '').toString();
            final isRead = state.isNotificationRead(id);
            if (_filterGroup == 'UNREAD') return !isRead;
            if (_filterGroup == 'ALERT') return r['group'] == 'ALERT';
            return true;
          }).toList();

          return Column(
            children: [
              // 1. Header đơn giản, gọn gàng
              Container(
                padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
                decoration: BoxDecoration(
                  color: Colors.white,
                  border: Border(
                    bottom: BorderSide(color: Colors.grey.shade300, width: 1),
                  ),
                ),
                child: Row(
                  children: [
                    const Text(
                      'Báo cáo trạng thái',
                      style: TextStyle(
                        color: Color(0xFF0F172A),
                        fontSize: 15,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    if (unreadCount > 0) ...[
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.blue.shade50,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: Colors.blue.shade200),
                        ),
                        child: Text(
                          '$unreadCount mới',
                          style: TextStyle(
                            color: Colors.blue.shade800,
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                    const Spacer(),
                    if (unreadCount > 0)
                      TextButton(
                        onPressed: () {
                          final allIds = allReports
                              .map((r) => (r['id'] ?? '').toString())
                              .where((id) => id.isNotEmpty);
                          state.markAllNotificationsRead(allIds);
                        },
                        style: TextButton.styleFrom(
                          foregroundColor: Colors.blue.shade800,
                          minimumSize: const Size(0, 32),
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                        child: const Text(
                          'Đọc hết',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    IconButton(
                      icon: Icon(
                        Icons.refresh_rounded,
                        color: Colors.blueGrey.shade700,
                        size: 20,
                      ),
                      tooltip: 'Làm mới',
                      constraints:
                          const BoxConstraints(minWidth: 34, minHeight: 34),
                      padding: EdgeInsets.zero,
                      onPressed: () async {
                        setState(() => _isRefreshing = true);
                        await widget.onRefresh();
                        if (mounted) setState(() => _isRefreshing = false);
                      },
                    ),
                    IconButton(
                      icon: Icon(
                        Icons.close_rounded,
                        color: Colors.blueGrey.shade700,
                        size: 20,
                      ),
                      tooltip: 'Đóng',
                      constraints:
                          const BoxConstraints(minWidth: 34, minHeight: 34),
                      padding: EdgeInsets.zero,
                      onPressed: widget.onClose,
                    ),
                  ],
                ),
              ),

              // 2. Bộ lọc tối giản 3 mục chia đều
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: Colors.grey.shade50,
                  border: Border(
                    bottom: BorderSide(color: Colors.grey.shade200, width: 1),
                  ),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: _buildFilterTab(
                        key: 'ALL',
                        label: 'Tất cả (${allReports.length})',
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: _buildFilterTab(
                        key: 'UNREAD',
                        label: 'Chưa đọc ($unreadCount)',
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: _buildFilterTab(
                        key: 'ALERT',
                        label: 'Cảnh báo ($alertCount)',
                        isDanger: true,
                      ),
                    ),
                  ],
                ),
              ),

              // 3. Danh sách thông báo gọn, thoáng
              Expanded(
                child: SafeArea(
                  top: false,
                  child: filtered.isEmpty
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  _filterGroup == 'UNREAD'
                                      ? Icons.check_circle_outline_rounded
                                      : Icons.notifications_none_rounded,
                                  size: 38,
                                  color: Colors.grey.shade400,
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  _filterGroup == 'UNREAD'
                                      ? 'Đã đọc hết thông báo'
                                      : 'Chưa có thông báo nào',
                                  style: TextStyle(
                                    fontSize: 13,
                                    color: Colors.grey.shade600,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        )
                      : ListView.separated(
                          padding: EdgeInsets.zero,
                          itemCount: filtered.length,
                          separatorBuilder: (_, _) => Divider(
                            height: 1,
                            thickness: 1,
                            color: Colors.grey.shade200,
                          ),
                          itemBuilder: (context, idx) {
                            final item = filtered[idx];
                            final String notifId =
                                (item['id'] ?? '').toString();
                            final bool isRead =
                                state.isNotificationRead(notifId);
                            final Color baseColor =
                                item['color'] ?? Colors.blue.shade700;
                            final IconData icon = item['icon'] ?? Icons.info;
                            final String driver =
                                (item['driver_name'] ?? '').toString().trim();
                            final String plate =
                                (item['plate'] ?? '').toString().trim();
                            final String title =
                                (item['title'] ?? '').toString().trim();
                            final String desc =
                                (item['description'] ?? '').toString().trim();
                            final String time =
                                (item['time_label'] ?? '').toString().trim();
                            final bool isAlert = item['group'] == 'ALERT';

                            final String metaLine = [
                              if (plate.isNotEmpty) plate,
                              if (driver.isNotEmpty) driver,
                            ].join(' • ');

                            final Color rowBg = !isRead
                                ? (isAlert
                                    ? Colors.red.shade50.withValues(alpha: 0.55)
                                    : Colors.blue.shade50
                                        .withValues(alpha: 0.45))
                                : Colors.white;

                            return Material(
                              color: rowBg,
                              child: InkWell(
                                mouseCursor: SystemMouseCursors.click,
                                onTap: () {
                                  if (!isRead) {
                                    state.markNotificationRead(notifId);
                                  }
                                  if (item['type'] == 'BREAKDOWN') {
                                    _showBreakdownDetailDialog(
                                      context,
                                      item,
                                      canManage: canReviewFuel,
                                    );
                                  } else if (item['type'] == 'REST_REQUEST') {
                                    _showRestRequestDetailDialog(
                                      context,
                                      item,
                                      canManage: canReviewFuel,
                                    );
                                  }
                                },
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 10,
                                  ),
                                  child: Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      // Icon trạng thái + chấm báo chưa đọc
                                      Stack(
                                        clipBehavior: Clip.none,
                                        children: [
                                          Container(
                                            width: 32,
                                            height: 32,
                                            decoration: BoxDecoration(
                                              color: baseColor.withValues(
                                                alpha: isRead ? 0.08 : 0.14,
                                              ),
                                              borderRadius:
                                                  BorderRadius.circular(4),
                                            ),
                                            child: Icon(
                                              icon,
                                              color: isRead
                                                  ? baseColor.withValues(
                                                      alpha: 0.65,
                                                    )
                                                  : baseColor,
                                              size: 18,
                                            ),
                                          ),
                                          if (!isRead)
                                            Positioned(
                                              top: -3,
                                              right: -3,
                                              child: Container(
                                                width: 8,
                                                height: 8,
                                                decoration: BoxDecoration(
                                                  color: isAlert
                                                      ? Colors.red.shade600
                                                      : Colors.blue.shade700,
                                                  shape: BoxShape.circle,
                                                  border: Border.all(
                                                    color: Colors.white,
                                                    width: 1.2,
                                                  ),
                                                ),
                                              ),
                                            ),
                                        ],
                                      ),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Row(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Expanded(
                                                  child: Text(
                                                    title,
                                                    style: TextStyle(
                                                      fontSize: 13,
                                                      fontWeight: !isRead
                                                          ? FontWeight.w700
                                                          : FontWeight.w500,
                                                      color: !isRead
                                                          ? (isAlert
                                                              ? Colors
                                                                  .red.shade900
                                                              : const Color(
                                                                  0xFF0F172A,
                                                                ))
                                                          : Colors
                                                              .blueGrey.shade700,
                                                    ),
                                                  ),
                                                ),
                                                if (time.isNotEmpty) ...[
                                                  const SizedBox(width: 8),
                                                  Text(
                                                    time,
                                                    style: TextStyle(
                                                      fontSize: 11,
                                                      color:
                                                          Colors.grey.shade600,
                                                    ),
                                                  ),
                                                ],
                                              ],
                                            ),
                                            if (metaLine.isNotEmpty) ...[
                                              const SizedBox(height: 2),
                                              Text(
                                                metaLine,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 11.5,
                                                  fontWeight: FontWeight.w600,
                                                  color: isRead
                                                      ? Colors.grey.shade600
                                                      : Colors
                                                          .blueGrey.shade800,
                                                ),
                                              ),
                                            ],
                                            if (desc.isNotEmpty) ...[
                                              const SizedBox(height: 3),
                                              Text(
                                                desc,
                                                maxLines: 2,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  height: 1.3,
                                                  color: Colors.grey.shade700,
                                                ),
                                              ),
                                            ],
                                            if (canReviewFuel &&
                                                item['type'] ==
                                                    'FUEL_REQUEST' &&
                                                item['fuel_status'] ==
                                                    'pending' &&
                                                item['fuel_request_id'] !=
                                                    null) ...[
                                              const SizedBox(height: 8),
                                              SizedBox(
                                                height: 32,
                                                child: ElevatedButton.icon(
                                                  style:
                                                      ElevatedButton.styleFrom(
                                                    backgroundColor:
                                                        Colors.green.shade700,
                                                    foregroundColor:
                                                        Colors.white,
                                                    elevation: 0,
                                                    padding: const EdgeInsets
                                                        .symmetric(
                                                      horizontal: 10,
                                                    ),
                                                    tapTargetSize:
                                                        MaterialTapTargetSize
                                                            .shrinkWrap,
                                                    shape:
                                                        RoundedRectangleBorder(
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                        4,
                                                      ),
                                                    ),
                                                  ),
                                                  icon: const Icon(
                                                    Icons.check_circle_outline,
                                                    size: 14,
                                                  ),
                                                  label: const Text(
                                                    'Duyệt mở Mã QR',
                                                    style: TextStyle(
                                                      fontSize: 12,
                                                      fontWeight:
                                                          FontWeight.w600,
                                                    ),
                                                  ),
                                                  onPressed: () async {
                                                    final int? reqId =
                                                        int.tryParse(
                                                      item['fuel_request_id']
                                                          .toString(),
                                                    );
                                                    if (reqId == null) return;
                                                    final res = await AdminService
                                                        .reviewFuelRequest(
                                                      reqId,
                                                      action: 'approve',
                                                    );
                                                    if (!context.mounted) {
                                                      return;
                                                    }
                                                    if (res['success'] ==
                                                        true) {
                                                      if (!isRead) {
                                                        state
                                                            .markNotificationRead(
                                                          notifId,
                                                        );
                                                      }
                                                      widget.onRefresh();
                                                      ScaffoldMessenger.of(
                                                        context,
                                                      ).showSnackBar(
                                                        SnackBar(
                                                          backgroundColor: Colors
                                                              .green.shade700,
                                                          content: Text(
                                                            'Đã duyệt mở Mã QR đổ dầu cho xe $plate',
                                                          ),
                                                        ),
                                                      );
                                                    } else {
                                                      ScaffoldMessenger.of(
                                                        context,
                                                      ).showSnackBar(
                                                        SnackBar(
                                                          backgroundColor: Colors
                                                              .red.shade700,
                                                          content: Text(
                                                            (res['message'] ??
                                                                    'Không thể duyệt đề xuất')
                                                                .toString(),
                                                          ),
                                                        ),
                                                      );
                                                    }
                                                  },
                                                ),
                                              ),
                                            ],
                                            if (canReviewFuel &&
                                                item['type'] ==
                                                    'REST_REQUEST' &&
                                                item['rest_status'] ==
                                                    'pending' &&
                                                item['rest_request_id'] !=
                                                    null) ...[
                                              const SizedBox(height: 8),
                                              Row(
                                                children: [
                                                  SizedBox(
                                                    height: 32,
                                                    child: ElevatedButton.icon(
                                                      style: ElevatedButton
                                                          .styleFrom(
                                                        backgroundColor: Colors
                                                            .green.shade700,
                                                        foregroundColor:
                                                            Colors.white,
                                                        elevation: 0,
                                                        padding:
                                                            const EdgeInsets
                                                                .symmetric(
                                                          horizontal: 10,
                                                        ),
                                                        tapTargetSize:
                                                            MaterialTapTargetSize
                                                                .shrinkWrap,
                                                        shape:
                                                            RoundedRectangleBorder(
                                                          borderRadius:
                                                              BorderRadius
                                                                  .circular(4),
                                                        ),
                                                      ),
                                                      icon: const Icon(
                                                        Icons
                                                            .check_circle_outline,
                                                        size: 14,
                                                      ),
                                                      label: const Text(
                                                        'Đồng ý',
                                                        style: TextStyle(
                                                          fontSize: 12,
                                                          fontWeight:
                                                              FontWeight.w600,
                                                        ),
                                                      ),
                                                      onPressed: () async {
                                                        final int? reqId =
                                                            int.tryParse(
                                                          item['rest_request_id']
                                                              .toString(),
                                                        );
                                                        if (reqId == null) {
                                                          return;
                                                        }
                                                        await _handleReviewRestRequest(
                                                          context,
                                                          reqId: reqId,
                                                          plate: plate,
                                                          action: 'approve',
                                                          notifId: notifId,
                                                          isRead: isRead,
                                                        );
                                                      },
                                                    ),
                                                  ),
                                                  const SizedBox(width: 8),
                                                  SizedBox(
                                                    height: 32,
                                                    child: OutlinedButton(
                                                      style: OutlinedButton
                                                          .styleFrom(
                                                        foregroundColor: Colors
                                                            .red.shade700,
                                                        side: BorderSide(
                                                          color: Colors
                                                              .red.shade300,
                                                        ),
                                                        padding:
                                                            const EdgeInsets
                                                                .symmetric(
                                                          horizontal: 10,
                                                        ),
                                                        tapTargetSize:
                                                            MaterialTapTargetSize
                                                                .shrinkWrap,
                                                        shape:
                                                            RoundedRectangleBorder(
                                                          borderRadius:
                                                              BorderRadius
                                                                  .circular(4),
                                                        ),
                                                      ),
                                                      onPressed: () async {
                                                        final int? reqId =
                                                            int.tryParse(
                                                          item['rest_request_id']
                                                              .toString(),
                                                        );
                                                        if (reqId == null) {
                                                          return;
                                                        }
                                                        await _promptRejectRestRequest(
                                                          context,
                                                          reqId: reqId,
                                                          plate: plate,
                                                          notifId: notifId,
                                                          isRead: isRead,
                                                        );
                                                      },
                                                      child: const Text(
                                                        'Từ chối',
                                                        style: TextStyle(
                                                          fontSize: 12,
                                                          fontWeight:
                                                              FontWeight.w600,
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ],
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildFilterTab({
    required String key,
    required String label,
    bool isDanger = false,
  }) {
    final bool isSelected = _filterGroup == key;
    final Color activeColor =
        isDanger ? Colors.red.shade700 : Colors.blue.shade800;

    return SizedBox(
      height: 32,
      child: InkWell(
        onTap: () => setState(() => _filterGroup = key),
        borderRadius: BorderRadius.circular(4),
        mouseCursor: SystemMouseCursors.click,
        child: Container(
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 6),
          decoration: BoxDecoration(
            color: isSelected ? activeColor : Colors.white,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(
              color: isSelected ? activeColor : Colors.grey.shade300,
              width: 1,
            ),
          ),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                color: isSelected
                    ? Colors.white
                    : (isDanger ? Colors.red.shade700 : Colors.blueGrey.shade800),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
