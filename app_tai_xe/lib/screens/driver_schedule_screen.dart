import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:permission_handler/permission_handler.dart';
import '../config/api_config.dart';
import '../widgets/center_loading_overlay.dart';
import 'package:provider/provider.dart';
import '../models/inspection_model.dart';
import '../services/admin_service.dart';
import '../services/app_state.dart';
import '../theme/driver_mobile_theme.dart';
import '../widgets/driver_mobile_components.dart';
import 'camera_inspection_screen.dart';
import 'driver_arrived_zone_screen.dart';
import 'driver_community_screen.dart';
import 'driver_fuel_screen.dart';
import 'driver_income_screen.dart';
import 'driver_waiting_delivery_screen.dart';
import 'driver_weigh_slip_confirm_screen.dart';
import 'slip_capture_screen.dart';
import 'breakdown_dialog.dart';

class DriverScheduleScreen extends StatefulWidget {
  final bool embeddedInHomeHeader;
  final VoidCallback? onOpenOrders;
  final VoidCallback? onTapHeaderLogo;
  final Widget? headerTrailingBell;

  const DriverScheduleScreen({
    super.key,
    this.embeddedInHomeHeader = false,
    this.onOpenOrders,
    this.onTapHeaderLogo,
    this.headerTrailingBell,
  });

  @override
  State<DriverScheduleScreen> createState() => _DriverScheduleScreenState();
}

class _DriverScheduleScreenState extends State<DriverScheduleScreen>
    with WidgetsBindingObserver {
  bool _isLoadingData = true;
  bool _isResting = false;
  bool _isSendingRest = false;
  bool _isBrokenDown = false;
  bool _isUpdatingBreakdown = false;
  int _todayCompletedTripsCount = 0;
  List<dynamic> _gasStations = [];
  Map<String, dynamic>? _activeFuelRequest;
  Map<String, dynamic>? _latestFuelRequest;
  Map<String, dynamic>? _activeRestRequest;
  Timer? _gpsRefreshTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _bootstrapOfflineAndLoad();
    _gpsRefreshTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (mounted) {
        _loadDriverData(silent: true);
      }
    });
  }

  Future<void> _bootstrapOfflineAndLoad() async {
    final state = context.read<AppState>();
    await state.hydrateOfflineDeliveryState();
    if (!mounted) return;
    await _loadDriverData();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState lifecycle) {
    if (lifecycle == AppLifecycleState.resumed && mounted) {
      final state = context.read<AppState>();
      unawaited(
        state.syncOfflineDeliveryQueue(force: true).then((batch) {
          if (mounted && batch.uploadedCount > 0) {
            _loadDriverData(silent: true);
          }
        }),
      );
      _loadDriverData(silent: true);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _gpsRefreshTimer?.cancel();
    super.dispose();
  }

  Future<void> _loadDriverData({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _isLoadingData = true;
      });
    }

    try {
      final state = context.read<AppState>();
      if (state.pendingDeliverySyncCount > 0) {
        await state.syncOfflineDeliveryQueue();
        if (!mounted) return;
      }

      final results = await Future.wait<dynamic>([
        AdminService.fetchVehiclesOrNull(includeInactive: true),
        AdminService.fetchOrdersOrNull(),
        AdminService.fetchGasStations(),
      ]);

      if (!mounted) return;

      final List<dynamic>? allVehiclesOrNull = results[0] as List<dynamic>?;
      final List<dynamic>? allOrdersOrNull = results[1] as List<dynamic>?;
      final List<dynamic> allGasStations = results[2] as List<dynamic>;

      // Mất kết nối mạng / timeout: giữ nguyên đơn hàng & trạng thái đã lưu dưới máy
      // để tài xế vẫn tiếp tục chụp 4 bước offline không bị mất chuyến.
      if (allVehiclesOrNull == null || allOrdersOrNull == null) {
        if (mounted) {
          setState(() {
            if (allGasStations.isNotEmpty) {
              _gasStations = allGasStations;
            }
            _isLoadingData = false;
          });
        }
        return;
      }

      final allVehicles = allVehiclesOrNull;
      final allOrders = allOrdersOrNull;
      final myUserId = state.currentUserId;
      final myUsername = (state.currentUsername ?? '').trim().toLowerCase();

      // Lọc danh sách xe mà tài xế này được chỉ định quản lý (default_driver_id hoặc driver_username)
      final assignedVehicles = allVehicles.where((v) {
        if (v is! Map) return false;
        final defDriverId = v['default_driver_id'];
        final drvUser = (v['driver_username'] ?? '').toString().trim().toLowerCase();
        if (myUserId != null && defDriverId != null && defDriverId == myUserId) {
          return true;
        }
        if (myUsername.isNotEmpty && drvUser == myUsername) {
          return true;
        }
        return false;
      }).toList();

      // Nếu tài xế có xe chỉ định và xe đang chọn trong AppState chưa khớp, tự động gán xe chỉ định đầu tiên
      if (assignedVehicles.isNotEmpty) {
        final assignedPlates = assignedVehicles.map((v) => v['plate_number'].toString()).toList();
        if (!assignedPlates.contains(state.selectedPlate)) {
          final firstPlate = assignedPlates.first;
          VehicleType vType = VehicleType.howo;
          if (firstPlate.contains("772")) vType = VehicleType.shacman;
          if (firstPlate.contains("441")) vType = VehicleType.daewoo;
          state.setVehicle(firstPlate, vType);
        }
      }

      // Đồng bộ trạng thái Kiểm tra xe & Duyệt Nhận Chuyến của xe đang chọn từ server
      await state.refreshInspectionApprovalStatus();
      if (!mounted) return;

      // Chỉ khi xe ĐÃ ĐƯỢC DUYỆT NHẬN CHUYẾN (isApprovedByDispatcher == true)
      // mới cho phép lấy đơn hàng do Điều phối viên gắn cho xe/tài xế
      final activePlate = state.selectedPlate;
      List<dynamic> driverOrders = [];
      if (state.isApprovedByDispatcher) {
        driverOrders = allOrders.where((o) {
          if (o is! Map) return false;
          final status = (o['status'] ?? '').toString().trim().toLowerCase();
          if (status == 'completed' || status == 'cancelled' || status == 'waiting') {
            return false;
          }
          final ordDriverId = o['assigned_driver_id'];
          final ordPlate = (o['assigned_vehicle_plate'] ?? '').toString().trim();
          if (ordPlate.isNotEmpty && ordPlate == activePlate) {
            return true;
          }
          if (myUserId != null && ordDriverId != null && ordDriverId == myUserId) {
            return true;
          }
          return false;
        }).toList();
      }

      // Đếm số chuyến hoàn thành hôm nay của tài xế/xe để hiện trên thẻ Đơn hàng
      final String todayPrefix = _formatDateIso(DateTime.now());
      int todayCompletedCount = 0;
      for (final o in allOrders) {
        if (o is! Map) continue;
        final ordPlate = (o['assigned_vehicle_plate'] ?? '').toString().trim();
        final ordDriverId = o['assigned_driver_id'];
        final bool belongsToDriver =
            (activePlate.isNotEmpty && ordPlate == activePlate) ||
            (myUserId != null && ordDriverId != null && ordDriverId == myUserId);
        if (!belongsToDriver) continue;
        final st = (o['status'] ?? '').toString().trim().toLowerCase();
        final updated =
            (o['updated_at'] ?? o['created_at'] ?? '').toString().trim();
        if (st == 'completed' && updated.startsWith(todayPrefix)) {
          todayCompletedCount++;
        }
      }

      // Đồng bộ currentTrip: chỉ có Mã lệnh khi xe đã được Duyệt Nhận Chuyến + có đơn hàng gắn
      final Map<String, dynamic>? activeOrder = driverOrders.isNotEmpty
          ? Map<String, dynamic>.from(driverOrders.first as Map)
          : null;
      state.syncAssignedTripFromOrder(activeOrder);

      // Cập nhật trạng thái Báo nghỉ / Báo hỏng và thông tin yêu cầu đổ dầu theo xe đang chọn
      final selected = state.selectedPlate;
      Map? selectedVehicle;
      for (final v in assignedVehicles) {
        if (v is Map && (v['plate_number'] ?? '').toString() == selected) {
          selectedVehicle = v;
          break;
        }
      }
      final String vehStatus = (selectedVehicle?['status'] ?? '')
          .toString()
          .trim()
          .toLowerCase();
      final bool isResting = selectedVehicle != null && vehStatus == 'inactive';
      final bool isBrokenDown =
          selectedVehicle != null && vehStatus == 'maintenance';
      // Nếu máy chủ đã chuyển xe về 'ready' (VD: Điều phối kích hoạt lại), đồng bộ mở khóa cục bộ
      if (selectedVehicle != null &&
          vehStatus == 'ready' &&
          state.isVehicleLockedByBreakdown(selected)) {
        state.clearBreakdownLockForPlate(selected);
      }

      Map<String, dynamic>? activeFuelReq;
      Map<String, dynamic>? latestFuelReq;
      Map<String, dynamic>? activeRestReq;
      if (selected.trim().isNotEmpty) {
        final reqResults = await Future.wait([
          AdminService.fetchActiveFuelRequest(selected),
          AdminService.fetchActiveRestRequest(selected),
        ]);
        final fuelInfo = reqResults[0];
        final restInfo = reqResults[1];
        if (fuelInfo != null) {
          if (fuelInfo['active_request'] is Map) {
            activeFuelReq = Map<String, dynamic>.from(
              fuelInfo['active_request'] as Map,
            );
          }
          if (fuelInfo['latest_request'] is Map) {
            latestFuelReq = Map<String, dynamic>.from(
              fuelInfo['latest_request'] as Map,
            );
          }
        }
        if (restInfo != null) {
          if (restInfo['active_request'] is Map) {
            activeRestReq = Map<String, dynamic>.from(
              restInfo['active_request'] as Map,
            );
          }
        }
      }
      if (!mounted) return;

      setState(() {
        _gasStations = allGasStations;
        _todayCompletedTripsCount = todayCompletedCount;
        _activeFuelRequest = activeFuelReq;
        _latestFuelRequest = latestFuelReq;
        _activeRestRequest = activeRestReq;
        _isResting = isResting;
        _isBrokenDown = isBrokenDown;
        _isLoadingData = false;
      });

      await state.refreshCurrentVehicleGps();
    } catch (_) {
      if (mounted) {
        setState(() {
          _isLoadingData = false;
        });
      }
    }
  }

  String? _formatStepClock(DateTime? dt) {
    if (dt == null) return null;
    final local = dt.toLocal();
    final h = local.hour.toString().padLeft(2, '0');
    final m = local.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }

  void _openFuelScreen(AppState state) {
    final plate = state.selectedPlate.trim();
    Navigator.of(context)
        .push(
          MaterialPageRoute(
            builder: (_) => DriverFuelScreen(
              activeFuelRequest: _activeFuelRequest,
              latestFuelRequest: _latestFuelRequest,
              onRefreshFuelData: () async {
                await state.refreshInspectionApprovalStatus();
                if (plate.isEmpty) return null;
                final info = await AdminService.fetchActiveFuelRequest(plate);
                await _loadDriverData(silent: true);
                return info;
              },
              onProposeFuel: ({existingRequest}) async {
                await _showCreateFuelRequestDialog(
                  state,
                  existingRequest: existingRequest,
                );
              },
              onCompleteFuel: (activeReq) async {
                await _showCompleteFuelRequestDialog(activeReq, state);
              },
            ),
          ),
        )
        .then((_) {
          if (mounted) _loadDriverData(silent: true);
        });
  }

  void _openIncomeScreen() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => DriverIncomeScreen(
          todayTripsCount: _todayCompletedTripsCount,
        ),
      ),
    );
  }

  void _openCommunityScreen() {
    final String restStatus = (_activeRestRequest?['status'] ?? '')
        .toString()
        .toLowerCase();
    final DateTime? approvedRestStartD = _activeRestRequest != null
        ? _parseIsoDateOnly(_activeRestRequest!['rest_start_date'])
        : null;
    final DateTime nowDate = DateTime.now();
    final DateTime todayDate = DateTime(
      nowDate.year,
      nowDate.month,
      nowDate.day,
    );
    final bool restApprovedNotStarted =
        !_isResting &&
        restStatus == 'approved' &&
        approvedRestStartD != null &&
        approvedRestStartD.isAfter(todayDate);

    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => DriverCommunityScreen(
          onOpenRestRequest: () {
            Navigator.of(context).pop();
            if (restApprovedNotStarted) {
              _cancelApprovedRestRequest();
            } else {
              _toggleVehicleRest();
            }
          },
        ),
      ),
    );
  }

  void _openInspectionScreen() {
    final state = context.read<AppState>();
    if (!state.canCaptureWeeklyInspection) {
      return;
    }
    Navigator.of(context)
        .push(
          MaterialPageRoute(
            builder: (_) => const CameraInspectionScreen(),
          ),
        )
        .then((_) {
          if (mounted) _loadDriverData(silent: true);
        });
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final bool isApproved = state.isApprovedByDispatcher;
    final bool hasBreakdownLock =
        _isBrokenDown || state.isVehicleLockedByBreakdown();
    // Khóa nhận chuyến cho đến khi Điều phối bấm "Duyệt Nhận Chuyến" và xe không ở trạng thái Báo hỏng
    final isLocked = !isApproved || hasBreakdownLock;

    final int pendingSyncCount = state.pendingDeliverySyncCount;
    final bool isSyncingOffline = state.isSyncingOfflineDeliveryQueue;
    final String headerSyncText = pendingSyncCount > 0
        ? (isSyncingOffline
              ? 'Đang gửi $pendingSyncCount ảnh...'
              : 'Chờ gửi $pendingSyncCount ảnh')
        : (hasBreakdownLock
              ? 'Đang báo hỏng'
              : (_isResting ? 'Đang nghỉ' : 'Đã gửi hết'));
    final Color headerSyncDot = pendingSyncCount > 0
        ? DriverColors.orange
        : (hasBreakdownLock
              ? const Color(0xFFF87171)
              : (_isResting ? DriverColors.orange : const Color(0xFF22C55E)));

    return Theme(
      data: DriverMobileTheme.apply(Theme.of(context)),
      child: Scaffold(
        backgroundColor: DriverColors.bg,
        body: Column(
          children: [
            if (!widget.embeddedInHomeHeader)
              DriverHomeHeader(
                driverName:
                    (state.currentFullName ?? state.currentUsername ?? 'Tài xế'),
                plateNumber: state.selectedPlate,
                syncText: headerSyncText,
                syncDotColor: headerSyncDot,
                onTapLogo: widget.onTapHeaderLogo,
                trailingBell: widget.headerTrailingBell,
              ),
            Expanded(
              child: CenterLoadingOverlay(
                isLoading:
                    _isLoadingData || _isSendingRest || _isUpdatingBreakdown,
                message: (_isSendingRest || _isUpdatingBreakdown)
                    ? 'Đang cập nhật trạng thái phương tiện...'
                    : 'Đang tải lịch trình tài xế...',
                child: LayoutBuilder(
                  builder: (ctx, constraints) {
                    final bool isWide = constraints.maxWidth >= 680;
                    return RefreshIndicator(
                      color: DriverColors.navy,
                      backgroundColor: DriverColors.card,
                      onRefresh: () async {
                        final AppState appState = context.read<AppState>();
                        await appState.syncOfflineDeliveryQueue(force: true);
                        await _loadDriverData(silent: true);
                        await appState.refreshInspectionApprovalStatus();
                      },
                      child: SingleChildScrollView(
                        physics: const AlwaysScrollableScrollPhysics(),
                        padding: const EdgeInsets.fromLTRB(16, 14, 16, 18),
                        child: Center(
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: isWide ? 600 : double.infinity,
                              minHeight: math.max(0.0, constraints.maxHeight - 32),
                            ),
                            child: Column(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  if (hasBreakdownLock) ...[
                                    Container(
                                      padding: const EdgeInsets.all(14),
                                      decoration: BoxDecoration(
                                        color: DriverColors.dangerBg,
                                        borderRadius: BorderRadius.circular(
                                          DriverRadius.card,
                                        ),
                                        border: Border.all(
                                          color: DriverColors.dangerBorder,
                                          width: 1.5,
                                        ),
                                      ),
                                      child: const Row(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Icon(
                                            Icons.lock_outline_rounded,
                                            color: DriverColors.danger,
                                            size: 20,
                                          ),
                                          SizedBox(width: 10),
                                          Expanded(
                                            child: Text(
                                              "Xe đang ở trạng thái Báo hỏng. Khi đã khắc phục xong, bấm 'Chạy lại' ở đáy màn hình để mở lại xe.",
                                              style: TextStyle(
                                                color: DriverColors.danger,
                                                fontSize: 13.5,
                                                fontWeight: FontWeight.w700,
                                                height: 1.4,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(height: 12),
                                  ],

                                  // 1. Thẻ Chuyến hôm nay (Hero Card chuẩn ảnh 01_trang_chinh.png)
                                  _buildActiveScheduleMilestonesCard(
                                    context,
                                    state,
                                    isLocked,
                                  ),
                                  const SizedBox(height: 12),

                                  // 2. Hàng 2 thẻ giữa: Đổ dầu | Đơn hàng (chuẩn ảnh 01_trang_chinh.png)
                                  _buildMidTwoTileRow(context, state),
                                  const SizedBox(height: 12),

                                  // 3. Thẻ ngang Rà soát xe (8 ảnh, mỗi tuần một lần - chuẩn ảnh 01_trang_chinh.png)
                                  _buildWeeklyInspectionSummaryTile(
                                    context,
                                    state,
                                  ),
                                ],
                              ),

                              // 4. Hàng 2 nút neo dưới đáy: Báo hỏng (Chạy lại) | Báo nghỉ (chuẩn ảnh 01_trang_chinh.png)
                              Padding(
                                padding: const EdgeInsets.only(top: 18),
                                child: SafeArea(
                                  top: false,
                                  child: _buildBottomActionBar(context, state),
                                ),
                              ),
                            ],
                          ),
                        ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _formatDateIso(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  String _formatDateVn(DateTime dt) {
    final d = dt.day.toString().padLeft(2, '0');
    final m = dt.month.toString().padLeft(2, '0');
    return '$d/$m/${dt.year}';
  }

  String _formatIsoDateStringVn(dynamic raw) {
    final s = (raw ?? '').toString().trim();
    if (s.isEmpty) return '--/--/----';
    final parsed = DateTime.tryParse(s.length >= 10 ? s.substring(0, 10) : s);
    if (parsed == null) return s;
    return _formatDateVn(parsed);
  }

  DateTime? _parseIsoDateOnly(dynamic raw) {
    final s = (raw ?? '').toString().trim();
    if (s.isEmpty) return null;
    final parsed = DateTime.tryParse(s.length >= 10 ? s.substring(0, 10) : s);
    if (parsed == null) return null;
    return DateTime(parsed.year, parsed.month, parsed.day);
  }

  Future<void> _toggleVehicleRest() async {
    final String plate = context.read<AppState>().selectedPlate.trim();
    if (plate.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Chưa chọn phương tiện'),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }

    // Trường hợp xe đã được duyệt Báo nghỉ (_isResting == true): cho phép tài xế kích hoạt trở lại hoạt động
    if (_isResting) {
      final String approvedReturnVn = _activeRestRequest != null
          ? _formatIsoDateStringVn(_activeRestRequest!['return_work_date'])
          : '';
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => Theme(
          data: DriverMobileTheme.apply(Theme.of(ctx)),
          child: AlertDialog(
            backgroundColor: DriverColors.card,
            surfaceTintColor: DriverColors.card,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(DriverRadius.card),
            ),
            title: const Text(
              'Trở lại hoạt động',
              style: TextStyle(
                fontSize: 17.5,
                fontWeight: FontWeight.w800,
                color: DriverColors.navy,
              ),
            ),
            content: Text(
              approvedReturnVn.isNotEmpty && approvedReturnVn != '--/--/----'
                  ? 'Xe $plate đang nghỉ (dự kiến làm lại $approvedReturnVn). Kích hoạt phương tiện trở lại hoạt động bình thường?'
                  : 'Kích hoạt lại phương tiện $plate trở lại hoạt động bình thường?',
              style: const TextStyle(
                fontSize: 15,
                color: DriverColors.textSecondary,
                height: 1.4,
              ),
            ),
            insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 24),
            actionsPadding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            actions: [
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: DriverColors.navy,
                        side: const BorderSide(color: DriverColors.border, width: 1.5),
                        minimumSize: const Size(0, 48),
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(DriverRadius.button),
                        ),
                      ),
                      onPressed: () => Navigator.pop(ctx, false),
                      child: const Text('Hủy', style: TextStyle(fontWeight: FontWeight.w700)),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 2,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: DriverColors.success,
                        foregroundColor: Colors.white,
                        minimumSize: const Size(0, 48),
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                        elevation: 0,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(DriverRadius.button),
                        ),
                      ),
                      onPressed: () => Navigator.pop(ctx, true),
                      child: const Text('Kích hoạt ngay', style: TextStyle(fontWeight: FontWeight.w700)),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
      if (confirmed != true || !mounted) return;

      setState(() => _isSendingRest = true);
      final res = await AdminService.updateVehicle(plate, {'status': 'ready'});
      if (!mounted) return;
      setState(() => _isSendingRest = false);

      if (res['success'] == true) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Đã kích hoạt lại $plate trở lại hoạt động'),
            backgroundColor: Colors.green.shade600,
          ),
        );
        setState(() => _isResting = false);
        if (mounted) await _loadDriverData(silent: true);
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              res['message']?.toString() ?? 'Cập nhật trạng thái thất bại',
            ),
            backgroundColor: Colors.red.shade700,
          ),
        );
      }
      return;
    }

    // Trường hợp tài xế bấm Báo nghỉ: mở hộp thoại chọn ngày nghỉ + ngày làm việc lại để gửi Điều phối / Quản lý duyệt
    final Map<String, dynamic>? existingPending =
        (_activeRestRequest != null &&
                (_activeRestRequest!['status'] ?? '')
                        .toString()
                        .toLowerCase() ==
                    'pending')
            ? _activeRestRequest
            : null;
    await _showRestRequestDialog(plate, existingPending: existingPending);
  }

  Future<void> _showRestRequestDialog(
    String plate, {
    Map<String, dynamic>? existingPending,
  }) async {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    DateTime startDate =
        _parseIsoDateOnly(existingPending?['rest_start_date']) ?? today;
    if (startDate.isBefore(today)) {
      startDate = today;
    }
    DateTime returnDate =
        _parseIsoDateOnly(existingPending?['return_work_date']) ??
            startDate.add(const Duration(days: 1));
    if (!returnDate.isAfter(startDate)) {
      returnDate = startDate.add(const Duration(days: 1));
    }

    final reasonCtrl = TextEditingController(
      text: (existingPending?['reason'] ?? '').toString(),
    );
    bool isSubmitting = false;
    final int? pendingId = existingPending != null
        ? int.tryParse((existingPending['id'] ?? '').toString())
        : null;

    final String? actionResult = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) => Theme(
        data: DriverMobileTheme.apply(Theme.of(dialogCtx)),
        child: StatefulBuilder(
          builder: (ctx, setDialogState) {
          final int restDays = returnDate.difference(startDate).inDays;

          Widget buildDateField({
            required Key fieldKey,
            required String label,
            required DateTime value,
            required VoidCallback onTap,
          }) {
            return InkWell(
              key: fieldKey,
              onTap: isSubmitting ? null : onTap,
              borderRadius: BorderRadius.circular(DriverRadius.input),
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 12,
                ),
                decoration: BoxDecoration(
                  color: DriverColors.card,
                  borderRadius: BorderRadius.circular(DriverRadius.input),
                  border: Border.all(color: DriverColors.border, width: 1.5),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.calendar_today_outlined,
                      size: 20,
                      color: DriverColors.navy,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            label,
                            style: const TextStyle(
                              fontSize: 12.5,
                              color: DriverColors.textMuted,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            _formatDateVn(value),
                            style: const TextStyle(
                              fontSize: 15.5,
                              fontWeight: FontWeight.w800,
                              color: DriverColors.textPrimary,
                              fontFeatures: DriverTypography.tabular,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Icon(
                      Icons.edit_calendar_outlined,
                      size: 20,
                      color: DriverColors.textMuted,
                    ),
                  ],
                ),
              ),
            );
          }

          return Theme(
            data: DriverMobileTheme.apply(Theme.of(dialogCtx)),
            child: AlertDialog(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(DriverRadius.card),
              ),
              title: Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: DriverColors.infoBg,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    alignment: Alignment.center,
                    child: const Icon(
                      Icons.event_busy_outlined,
                      color: DriverColors.navy,
                      size: 20,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      existingPending != null
                          ? 'Yêu cầu Báo nghỉ (Đang chờ duyệt)'
                          : 'Gửi yêu cầu Báo nghỉ',
                      style: const TextStyle(
                        fontSize: 17.5,
                        fontWeight: FontWeight.w800,
                        color: DriverColors.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: DriverColors.infoBg,
                        borderRadius: BorderRadius.circular(DriverRadius.inner),
                        border: Border.all(color: DriverColors.infoBorder),
                      ),
                      child: Text(
                        'Phương tiện: $plate • Trạng thái Báo nghỉ chỉ có hiệu lực sau khi Điều phối hoặc Quản lý đồng ý duyệt.',
                        style: const TextStyle(
                          fontSize: 13.5,
                          color: DriverColors.navy,
                          height: 1.4,
                        ),
                      ),
                    ),
                  const SizedBox(height: 12),
                  buildDateField(
                    fieldKey: const ValueKey('rest_start_date_picker'),
                    label: 'Ngày bắt đầu nghỉ *',
                    value: startDate,
                    onTap: () async {
                      final picked = await showDatePicker(
                        context: ctx,
                        initialDate: startDate,
                        firstDate: today,
                        lastDate: today.add(const Duration(days: 180)),
                        helpText: 'Chọn ngày bắt đầu nghỉ',
                      );
                      if (picked != null) {
                        setDialogState(() {
                          startDate = DateTime(
                            picked.year,
                            picked.month,
                            picked.day,
                          );
                          if (!returnDate.isAfter(startDate)) {
                            returnDate = startDate.add(const Duration(days: 1));
                          }
                        });
                      }
                    },
                  ),
                  const SizedBox(height: 10),
                  buildDateField(
                    fieldKey: const ValueKey('rest_return_date_picker'),
                    label: 'Ngày làm việc lại *',
                    value: returnDate,
                    onTap: () async {
                      final minReturn = startDate.add(const Duration(days: 1));
                      final picked = await showDatePicker(
                        context: ctx,
                        initialDate: returnDate.isBefore(minReturn)
                            ? minReturn
                            : returnDate,
                        firstDate: minReturn,
                        lastDate: today.add(const Duration(days: 365)),
                        helpText: 'Chọn ngày làm việc lại',
                      );
                      if (picked != null) {
                        setDialogState(() {
                          returnDate = DateTime(
                            picked.year,
                            picked.month,
                            picked.day,
                          );
                        });
                      }
                    },
                  ),
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.grey.shade100,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: Colors.grey.shade300),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.schedule_outlined,
                          size: 16,
                          color: Colors.blueGrey.shade700,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Số ngày nghỉ dự kiến: $restDays ngày (${_formatDateVn(startDate)} → ${_formatDateVn(returnDate)})',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: Colors.blueGrey.shade900,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    key: const ValueKey('rest_reason_input'),
                    controller: reasonCtrl,
                    enabled: !isSubmitting,
                    maxLines: 2,
                    decoration: const InputDecoration(
                      labelText: 'Lý do báo nghỉ (không bắt buộc)',
                      hintText: 'Nhập lý do nghỉ phép / việc cá nhân...',
                    ),
                  ),
                ],
              ),
            ),
            insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 24),
            actionsPadding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            actions: [
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: DriverColors.navy,
                        side: const BorderSide(color: DriverColors.border, width: 1.5),
                        minimumSize: const Size(0, 48),
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(DriverRadius.button),
                        ),
                      ),
                      onPressed: isSubmitting
                          ? null
                          : () => Navigator.pop(dialogCtx, null),
                      child: const Text('Đóng', style: TextStyle(fontWeight: FontWeight.w700)),
                    ),
                  ),
                  if (pendingId != null) ...[
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: DriverColors.danger,
                          side: const BorderSide(color: DriverColors.dangerBorder, width: 1.5),
                          minimumSize: const Size(0, 48),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(DriverRadius.button),
                          ),
                        ),
                        onPressed: isSubmitting
                            ? null
                            : () async {
                                setDialogState(() => isSubmitting = true);
                                final res =
                                    await AdminService.cancelRestRequest(pendingId);
                                if (!dialogCtx.mounted) return;
                                setDialogState(() => isSubmitting = false);
                                if (res['success'] == true) {
                                  Navigator.pop(dialogCtx, 'cancelled');
                                } else {
                                  ScaffoldMessenger.of(dialogCtx).showSnackBar(
                                    SnackBar(
                                      backgroundColor: DriverColors.danger,
                                      content: Text(
                                        (res['message'] ?? 'Không thể hủy yêu cầu')
                                            .toString(),
                                      ),
                                    ),
                                  );
                                }
                              },
                        child: const Text('Hủy yêu cầu', style: TextStyle(fontWeight: FontWeight.w700)),
                      ),
                    ),
                  ],
                  const SizedBox(width: 8),
                  Expanded(
                    flex: pendingId != null ? 1 : 2,
                    child: ElevatedButton(
                      key: const ValueKey('rest_submit_button'),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: DriverColors.orange,
                        foregroundColor: DriverColors.textPrimary,
                        elevation: 0,
                        minimumSize: const Size(0, 48),
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(DriverRadius.button),
                        ),
                      ),
                      onPressed: isSubmitting
                          ? null
                          : () async {
                              setDialogState(() => isSubmitting = true);
                              final res = await AdminService.createRestRequest(
                                plateNumber: plate,
                                restStartDate: _formatDateIso(startDate),
                                returnWorkDate: _formatDateIso(returnDate),
                                reason: reasonCtrl.text.trim(),
                              );
                              if (!dialogCtx.mounted) return;
                              setDialogState(() => isSubmitting = false);
                              if (res['success'] == true) {
                                Navigator.pop(dialogCtx, 'submitted');
                              } else {
                                ScaffoldMessenger.of(dialogCtx).showSnackBar(
                                  SnackBar(
                                    backgroundColor: DriverColors.danger,
                                    content: Text(
                                      (res['message'] ??
                                              'Không thể gửi yêu cầu Báo nghỉ')
                                          .toString(),
                                    ),
                                  ),
                                );
                              }
                            },
                      child: Text(
                        isSubmitting
                            ? 'Đang gửi...'
                            : (existingPending != null
                                ? 'Cập nhật'
                                : 'Gửi Báo nghỉ'),
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                  ),
                ],
              ),
            ],
            ),
          );
        },
        ),
      ),
    );

    reasonCtrl.dispose();
    if (!mounted || actionResult == null) return;

    if (actionResult == 'submitted') {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.blue.shade800,
          content: Text(
            'Đã gửi Báo nghỉ (${_formatDateVn(startDate)} → ${_formatDateVn(returnDate)}). Đang chờ duyệt.',
          ),
        ),
      );
      await _loadDriverData(silent: true);
    } else if (actionResult == 'cancelled') {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.blueGrey.shade700,
          content: const Text('Đã hủy yêu cầu Báo nghỉ đang chờ duyệt.'),
        ),
      );
      await _loadDriverData(silent: true);
    }
  }

  Future<void> _resumeVehicleFromBreakdown() async {
    final state = context.read<AppState>();
    final String plate = state.selectedPlate.trim();
    if (plate.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Chưa chọn phương tiện'),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => Theme(
        data: DriverMobileTheme.apply(Theme.of(ctx)),
        child: AlertDialog(
          backgroundColor: DriverColors.card,
          surfaceTintColor: DriverColors.card,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(DriverRadius.card)),
          title: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: DriverColors.successBg,
                  borderRadius: BorderRadius.circular(DriverRadius.inner),
                ),
                child: const Icon(Icons.check_circle_outline, color: DriverColors.success, size: 24),
              ),
              const SizedBox(width: 12),
              const Expanded(
                child: Text(
                  'Xác nhận Chạy lại',
                  style: TextStyle(fontSize: 17.5, fontWeight: FontWeight.w800, color: DriverColors.navy),
                ),
              ),
            ],
          ),
          content: Text(
            'Xác nhận phương tiện $plate đã khắc phục xong sự cố và chuyển lại trạng thái "Sẵn sàng hoạt động"?',
            style: const TextStyle(fontSize: 15, color: DriverColors.textSecondary, height: 1.4),
          ),
          insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 24),
          actionsPadding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          actions: [
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: DriverColors.navy,
                      side: const BorderSide(color: DriverColors.border, width: 1.5),
                      minimumSize: const Size(0, 48),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(DriverRadius.button)),
                    ),
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('Hủy', style: TextStyle(fontWeight: FontWeight.w700)),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 2,
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: DriverColors.success,
                      foregroundColor: Colors.white,
                      minimumSize: const Size(0, 48),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(DriverRadius.button),
                      ),
                    ),
                    onPressed: () => Navigator.pop(ctx, true),
                    child: const Text(
                      'Xác nhận Chạy lại',
                      style: TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _isUpdatingBreakdown = true);
    final res = await AdminService.updateVehicle(plate, {'status': 'ready'});
    if (!mounted) return;
    setState(() => _isUpdatingBreakdown = false);

    if (res['success'] == true) {
      state.clearBreakdownLockForPlate(plate);
      setState(() {
        _isBrokenDown = false;
        _isResting = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Đã chuyển xe $plate sang trạng thái "Sẵn sàng hoạt động"!',
          ),
          backgroundColor: Colors.green.shade700,
        ),
      );
      await _loadDriverData(silent: true);
      if (mounted) {
        await state.refreshInspectionApprovalStatus();
      }
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            res['message']?.toString() ?? 'Cập nhật trạng thái xe thất bại',
          ),
          backgroundColor: Colors.red.shade700,
        ),
      );
    }
  }

  /// Hàng 2 thẻ giữa: Đổ dầu | Đơn hàng (chuẩn ảnh 01_trang_chinh.png)
  Widget _buildMidTwoTileRow(BuildContext context, AppState state) {
    final bool isApproved = state.isApprovedByDispatcher;
    final bool isInspectionSubmitted = state.isInspectionCompleted;
    final bool hasBreakdownLock =
        _isBrokenDown || state.isVehicleLockedByBreakdown();
    final bool isLocked = !isApproved || hasBreakdownLock;

    final activeStatus = (_activeFuelRequest?['status'] ?? '')
        .toString()
        .toLowerCase();
    final bool fuelApproved =
        !isLocked && activeStatus == 'approved' && _activeFuelRequest != null;
    final bool fuelPending =
        !isLocked && activeStatus == 'pending' && _activeFuelRequest != null;

    final String lockReasonSub = hasBreakdownLock
        ? 'Khóa • Xe báo hỏng'
        : (isInspectionSubmitted
              ? 'Khóa • Chờ duyệt 8 ảnh'
              : 'Khóa • Cần chụp 8 ảnh');

    final String fuelSub = isLocked
        ? lockReasonSub
        : (fuelApproved
              ? 'Đã mở mã QR'
              : (fuelPending ? 'Chờ duyệt đổ dầu' : 'Bấm khi đổ dầu'));
    final String incomeSub = _todayCompletedTripsCount > 0
        ? '$_todayCompletedTripsCount chuyến hôm nay'
        : 'Xem thu nhập & lương';

    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: Card(
              key: const ValueKey('driver_action_fuel'),
              elevation: 0,
              margin: EdgeInsets.zero,
              color: isLocked ? DriverColors.surfaceSubtle : DriverColors.card,
              clipBehavior: Clip.antiAlias,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(DriverRadius.card),
                side: BorderSide(
                  color: isLocked
                      ? DriverColors.dangerBorder
                      : (fuelApproved
                            ? DriverColors.success
                            : (fuelPending
                                  ? DriverColors.infoBorder
                                  : DriverColors.border)),
                  width: (fuelApproved || isLocked) ? 1.4 : 1,
                ),
              ),
              child: InkWell(
                onTap: () => _openFuelScreen(state),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 36,
                            height: 36,
                            decoration: BoxDecoration(
                              color: isLocked
                                  ? DriverColors.dangerBg
                                  : (fuelApproved
                                        ? DriverColors.successBg
                                        : const Color(0xFFEDF1F7)),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            alignment: Alignment.center,
                            child: Icon(
                              isLocked
                                  ? Icons.lock_outline_rounded
                                  : Icons.local_gas_station_outlined,
                              size: 20,
                              color: isLocked
                                  ? DriverColors.danger
                                  : (fuelApproved
                                        ? DriverColors.success
                                        : DriverColors.navy),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'Đổ dầu',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 16.5,
                                fontWeight: FontWeight.w800,
                                color: isLocked
                                    ? DriverColors.textSecondary
                                    : DriverColors.textPrimary,
                              ),
                            ),
                          ),
                          if (fuelApproved || fuelPending)
                            Container(
                              width: 8,
                              height: 8,
                              decoration: BoxDecoration(
                                color: fuelApproved
                                    ? DriverColors.success
                                    : DriverColors.info,
                                shape: BoxShape.circle,
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Text(
                        fuelSub,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: (isLocked || fuelApproved)
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: isLocked
                              ? DriverColors.danger
                              : (fuelApproved
                                    ? DriverColors.success
                                    : (fuelPending
                                          ? DriverColors.info
                                          : DriverColors.textMuted)),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Card(
              key: const ValueKey('driver_action_income'),
              elevation: 0,
              margin: EdgeInsets.zero,
              color: DriverColors.card,
              clipBehavior: Clip.antiAlias,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(DriverRadius.card),
                side: const BorderSide(color: DriverColors.border, width: 1),
              ),
              child: InkWell(
                onTap: _openIncomeScreen,
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 36,
                            height: 36,
                            decoration: BoxDecoration(
                              color: const Color(0xFFEDF1F7),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            alignment: Alignment.center,
                            child: const Icon(
                              Icons.credit_card_outlined,
                              size: 20,
                              color: DriverColors.navy,
                            ),
                          ),
                          const SizedBox(width: 10),
                          const Expanded(
                            child: Text(
                              'Thu nhập',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 16.5,
                                fontWeight: FontWeight.w800,
                                color: DriverColors.textPrimary,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Text(
                        incomeSub,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                          color: DriverColors.textMuted,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Thẻ ngang Rà soát xe (8 ảnh, mỗi tuần một lần - chuẩn ảnh 01_trang_chinh.png)
  Widget _buildWeeklyInspectionSummaryTile(
    BuildContext context,
    AppState state,
  ) {
    final bool approved = state.isApprovedByDispatcher;
    final bool completed = state.isInspectionCompleted;
    final bool retakeRequired = state.isInspectionRetakeRequired;
    final bool canCapture = state.canCaptureWeeklyInspection;

    final int daysRemaining = AppState.daysRemainingInInspectionCycle();
    final String pillLabel = approved
        ? 'Đã duyệt'
        : (retakeRequired
              ? 'Chụp lại'
              : (completed ? 'Chờ duyệt' : 'Còn $daysRemaining ngày'));
    final DriverStatusTone pillTone = approved
        ? DriverStatusTone.success
        : (retakeRequired
              ? DriverStatusTone.danger
              : (completed ? DriverStatusTone.info : DriverStatusTone.warning));

    return Card(
      key: const ValueKey('driver_action_inspection'),
      elevation: 0,
      margin: EdgeInsets.zero,
      color: canCapture ? DriverColors.card : DriverColors.surfaceSubtle,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(DriverRadius.card),
        side: BorderSide(
          color: retakeRequired
              ? DriverColors.dangerBorder
              : (approved ? DriverColors.successBorder : DriverColors.border),
          width: retakeRequired ? 1.4 : 1,
        ),
      ),
      child: InkWell(
        onTap: canCapture ? _openInspectionScreen : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: approved
                      ? DriverColors.successBg
                      : (retakeRequired
                            ? DriverColors.dangerBg
                            : const Color(0xFFEDF1F7)),
                  borderRadius: BorderRadius.circular(10),
                ),
                alignment: Alignment.center,
                child: Icon(
                  approved
                      ? Icons.verified_outlined
                      : (retakeRequired
                            ? Icons.camera_alt_outlined
                            : Icons.assignment_turned_in_outlined),
                  size: 21,
                  color: approved
                      ? DriverColors.success
                      : (retakeRequired
                            ? DriverColors.danger
                            : DriverColors.navy),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'Rà soát xe',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                        color: canCapture
                            ? DriverColors.textPrimary
                            : DriverColors.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      approved
                          ? 'Đã hoàn tất 8 ảnh tuần này'
                          : (retakeRequired
                                ? 'Điều phối yêu cầu chụp lại 8 ảnh'
                                : (completed
                                      ? 'Đã gửi đủ 8 ảnh • Chờ duyệt'
                                      : '8 ảnh, mỗi tuần một lần')),
                      style: TextStyle(
                        fontSize: 13.5,
                        color: retakeRequired
                            ? DriverColors.danger
                            : DriverColors.textMuted,
                        fontWeight: retakeRequired
                            ? FontWeight.w700
                            : FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              DriverStatusChip(
                label: pillLabel,
                tone: pillTone,
                compact: true,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Hàng 2 nút neo đáy: Báo hỏng (Chạy lại) | Góc anh em (chuẩn ảnh 01_trang_chinh.png)
  Widget _buildBottomActionBar(BuildContext context, AppState state) {
    final bool isBroken = _isBrokenDown || state.isVehicleLockedByBreakdown();

    return Row(
      children: [
        Expanded(
          child: Material(
            key: const ValueKey('driver_action_breakdown'),
            color: isBroken ? DriverColors.successBg : DriverColors.card,
            borderRadius: BorderRadius.circular(DriverRadius.button),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: _isUpdatingBreakdown
                  ? null
                  : (isBroken
                      ? _resumeVehicleFromBreakdown
                      : () async {
                          final reported = await showDialog<bool>(
                            context: context,
                            barrierDismissible: false,
                            builder: (ctx) => const BreakdownDialog(),
                          );
                          if (reported == true && mounted) {
                            setState(() {
                              _isBrokenDown = true;
                              _isResting = false;
                            });
                            await _loadDriverData(silent: true);
                          }
                        }),
              child: Container(
                constraints: const BoxConstraints(minHeight: 54),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 12,
                ),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(DriverRadius.button),
                  border: Border.all(
                    color: isBroken
                        ? DriverColors.success
                        : DriverColors.border,
                    width: 1.5,
                  ),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      isBroken
                          ? Icons.play_arrow_rounded
                          : Icons.build_outlined,
                      size: 20,
                      color: isBroken
                          ? DriverColors.success
                          : DriverColors.textPrimary,
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        isBroken ? 'Chạy lại' : 'Báo hỏng',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.w800,
                          color: isBroken
                              ? DriverColors.success
                              : DriverColors.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Material(
                key: const ValueKey('driver_action_community'),
                color: DriverColors.card,
                borderRadius: BorderRadius.circular(DriverRadius.button),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: _openCommunityScreen,
                  child: Container(
                    width: double.infinity,
                    constraints: const BoxConstraints(minHeight: 54),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 12,
                    ),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(DriverRadius.button),
                      border: Border.all(
                        color: DriverColors.border,
                        width: 1.5,
                      ),
                    ),
                    child: const Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.favorite_border_rounded,
                          size: 20,
                          color: DriverColors.textPrimary,
                        ),
                        SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            'Góc anh em',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 15.5,
                              fontWeight: FontWeight.w800,
                              color: DriverColors.textPrimary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const Positioned(
                right: 10,
                top: 8,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: DriverColors.danger,
                    shape: BoxShape.circle,
                  ),
                  child: SizedBox(width: 8, height: 8),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// Hủy yêu cầu Báo nghỉ ĐÃ DUYỆT nhưng chưa đến ngày bắt đầu nghỉ
  /// (xe chưa từng bị chuyển sang Báo nghỉ nên chỉ hủy yêu cầu, giữ nguyên trạng thái xe).
  Future<void> _cancelApprovedRestRequest() async {
    final String plate = context.read<AppState>().selectedPlate.trim();
    final int? reqId = _activeRestRequest != null
        ? int.tryParse((_activeRestRequest!['id'] ?? '').toString())
        : null;
    if (plate.isEmpty || reqId == null || reqId <= 0) return;
    final String startVn =
        _formatIsoDateStringVn(_activeRestRequest!['rest_start_date']);
    final String returnVn =
        _formatIsoDateStringVn(_activeRestRequest!['return_work_date']);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => Theme(
        data: DriverMobileTheme.apply(Theme.of(ctx)),
        child: AlertDialog(
          backgroundColor: DriverColors.card,
          surfaceTintColor: DriverColors.card,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(DriverRadius.card)),
          title: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: DriverColors.dangerBg,
                  borderRadius: BorderRadius.circular(DriverRadius.inner),
                ),
                child: const Icon(Icons.cancel_outlined, color: DriverColors.danger, size: 24),
              ),
              const SizedBox(width: 12),
              const Expanded(
                child: Text(
                  'Hủy Báo nghỉ đã duyệt',
                  style: TextStyle(fontSize: 17.5, fontWeight: FontWeight.w800, color: DriverColors.navy),
                ),
              ),
            ],
          ),
          content: Text(
            'Xe $plate đã được duyệt nghỉ $startVn → làm lại $returnVn (chưa đến ngày nghỉ). Hủy yêu cầu này?',
            style: const TextStyle(fontSize: 15, color: DriverColors.textSecondary, height: 1.4),
          ),
          insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 24),
          actionsPadding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          actions: [
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: DriverColors.navy,
                      side: const BorderSide(color: DriverColors.border, width: 1.5),
                      minimumSize: const Size(0, 48),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(DriverRadius.button)),
                    ),
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('Giữ lại', style: TextStyle(fontWeight: FontWeight.w700)),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 2,
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: DriverColors.danger,
                      foregroundColor: Colors.white,
                      minimumSize: const Size(0, 48),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(DriverRadius.button),
                      ),
                    ),
                    onPressed: () => Navigator.pop(ctx, true),
                    child: const Text('Hủy Báo nghỉ', style: TextStyle(fontWeight: FontWeight.w700)),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _isSendingRest = true);
    final res = await AdminService.cancelRestRequest(reqId);
    if (!mounted) return;
    setState(() => _isSendingRest = false);
    if (res['success'] == true) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Đã hủy Báo nghỉ xe $plate. Xe hoạt động bình thường.',
          ),
          backgroundColor: Colors.green.shade600,
        ),
      );
      await _loadDriverData(silent: true);
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            (res['message'] ?? 'Không thể hủy yêu cầu Báo nghỉ').toString(),
          ),
          backgroundColor: Colors.red.shade700,
        ),
      );
    }
  }

  /// Thẻ Chuyến hôm nay (Hero Card chuẩn 100% ảnh 01_trang_chinh.png)
  Widget _buildActiveScheduleMilestonesCard(
    BuildContext context,
    AppState state,
    bool isLocked,
  ) {
    final bool approved = state.isApprovedByDispatcher;
    final bool completedInspection = state.isInspectionCompleted;
    final bool retakeRequired = state.isInspectionRetakeRequired;
    final bool canCaptureInspection = state.canCaptureWeeklyInspection;
    final String rejectionReason = state.inspectionRejectionReason.trim();
    final trip = approved ? state.currentTrip : null;
    final bool hasAssignedOrder =
        approved && trip != null && trip.orderCode.trim().isNotEmpty;
    final bool stepDisabled = isLocked || !hasAssignedOrder;

    final bool step1Done =
        (trip?.pumpBeforePhotoUrl ?? '').trim().isNotEmpty;
    final bool step2Done =
        (trip?.weighSlipPhotoUrl ?? '').trim().isNotEmpty;
    final bool step3Done =
        (trip?.arrivalPhotoUrl ?? '').trim().isNotEmpty;
    final bool step4Done =
        (trip?.deliverySlipPhotoUrl ?? '').trim().isNotEmpty;
    final int completedSteps =
        (step1Done ? 1 : 0) +
        (step2Done ? 1 : 0) +
        (step3Done ? 1 : 0) +
        (step4Done ? 1 : 0);
    final bool allStepsDone = step1Done && step2Done && step3Done && step4Done;

    final int pendingForOrder = state.pendingDeliverySyncCountForOrder(
      trip?.orderId,
    );
    final bool isSyncingOffline = state.isSyncingOfflineDeliveryQueue;

    Future<void> captureStep(String slipType) async {
      final nav = Navigator.of(this.context);
      final updated = await SlipCaptureScreen.show(
        this.context,
        slipType: slipType,
        orderId: trip?.orderId,
        orderCode: trip?.orderCode ?? '',
        vehiclePlate: state.selectedPlate,
        orderData: trip?.rawOrder ?? state.activeOrder,
      );
      if (updated == null || !mounted) return;
      final bool isOfflineQueued = updated['_offlineQueued'] == true;
      if (!isOfflineQueued) {
        await _loadDriverData(silent: true);
      }
      if (slipType == 'weigh_slip' && mounted) {
        final rawTon =
            updated['weigh_slip_tonnage'] ?? state.currentTrip?.weighTonnage;
        final double? parsedTon = rawTon is num
            ? rawTon.toDouble()
            : double.tryParse('${rawTon ?? ''}');
        final confirmAction = await nav.push<String>(
          MaterialPageRoute(
            builder: (_) => DriverWeighSlipConfirmScreen(
              tonnage: parsedTon,
              vehiclePlate: state.selectedPlate,
              productName:
                  (updated['product_name'] ??
                          trip?.rawOrder?['product_name'] ??
                          '')
                      .toString(),
              slipCode: (updated['weigh_slip_code'] ?? '').toString(),
              savedOffline: isOfflineQueued,
            ),
          ),
        );
        if (confirmAction == 'retake' && mounted) {
          await captureStep('weigh_slip');
        }
      }
    }

    String badgeText = "BƯỚC $completedSteps/4";
    DriverStatusTone badgeTone = DriverStatusTone.neutral;
    if (!approved) {
      badgeText = retakeRequired
          ? "Yêu cầu chụp lại"
          : (completedInspection ? "Chờ duyệt 8 ảnh" : "Chưa rà soát");
      badgeTone = retakeRequired
          ? DriverStatusTone.danger
          : (completedInspection
                ? DriverStatusTone.info
                : DriverStatusTone.warning);
    } else if (!hasAssignedOrder) {
      badgeText = "Chờ gắn lệnh";
      badgeTone = DriverStatusTone.neutral;
    } else if (allStepsDone) {
      badgeText = "ĐÃ HOÀN THÀNH";
      badgeTone = DriverStatusTone.success;
    }

    final rawOrder = trip?.rawOrder;
    final String productName =
        (rawOrder?['product_name'] ?? rawOrder?['material_name'] ?? '')
            .toString()
            .trim();
    final String pickupName =
        (rawOrder?['pickup_location_name'] ?? rawOrder?['pickup_address'] ?? '')
            .toString()
            .trim();

    return Card(
      key: const Key('driver_today_trip_card'),
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(DriverRadius.card),
        side: const BorderSide(color: DriverColors.border, width: 1),
      ),
      color: DriverColors.card,
      child: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                const Expanded(
                  child: Text(
                    "Chuyến hôm nay",
                    style: TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 14.5,
                      color: DriverColors.textMuted,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                DriverStatusChip(
                  label: badgeText,
                  tone: badgeTone,
                  compact: true,
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (!approved) ...[
              Text(
                retakeRequired
                    ? "Điều phối yêu cầu chụp lại 8 ảnh"
                    : (completedInspection
                          ? "Đang chờ Điều phối duyệt 8 ảnh"
                          : "Cần rà soát xe tuần này"),
                style: const TextStyle(
                  fontSize: 19.5,
                  fontWeight: FontWeight.w800,
                  color: DriverColors.textPrimary,
                  height: 1.25,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                retakeRequired
                    ? (rejectionReason.isNotEmpty
                          ? "Lý do: $rejectionReason. Vui lòng chụp lại đủ 8 ảnh quanh xe để Điều phối duyệt."
                          : "Bộ ảnh trước chưa đạt yêu cầu. Vui lòng chụp lại đủ 8 ảnh quanh xe để Điều phối duyệt.")
                    : (completedInspection
                          ? "Đã gửi đủ 8 ảnh tuần này. Xe ${state.selectedPlate} sẽ tự mở nhận chuyến ngay khi Điều phối bấm Duyệt."
                          : "Chụp đủ 8 ảnh quanh xe mỗi tuần một lần (Thứ Bảy) để Điều phối duyệt nhận chuyến."),
                style: TextStyle(
                  fontSize: 14.5,
                  color: retakeRequired
                      ? DriverColors.danger
                      : DriverColors.textSecondary,
                  fontWeight: retakeRequired
                      ? FontWeight.w600
                      : FontWeight.w400,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 16),
              DriverPrimaryActionButton(
                key: const ValueKey('driver_inspection_hero_cta'),
                label: retakeRequired
                    ? "Chụp lại 8 ảnh tuần này"
                    : (completedInspection
                          ? "Đã gửi đủ 8 ảnh • Chờ duyệt"
                          : "Chụp 8 ảnh tuần này"),
                icon: canCaptureInspection
                    ? Icons.camera_alt_rounded
                    : Icons.hourglass_top_rounded,
                minHeight: 64,
                backgroundColor: DriverColors.orange,
                foregroundColor: DriverColors.textPrimary,
                onTap: canCaptureInspection ? _openInspectionScreen : null,
              ),
            ] else if (!hasAssignedOrder) ...[
              const Text(
                "Đang chờ phân công chuyến",
                style: TextStyle(
                  fontSize: 19.5,
                  fontWeight: FontWeight.w800,
                  color: DriverColors.textPrimary,
                  height: 1.25,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                "Xe ${state.selectedPlate} đã đủ điều kiện chạy. Chuyến mới từ Điều phối sẽ hiện ngay tại đây.",
                style: const TextStyle(
                  fontSize: 14.5,
                  color: DriverColors.textSecondary,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 16),
              const DriverTripStepper(completedSteps: 0),
            ] else ...[
              Text(
                trip.destinationName,
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                  color: DriverColors.textPrimary,
                  height: 1.25,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                [
                  if (productName.isNotEmpty) productName,
                  if (pickupName.isNotEmpty) 'từ $pickupName',
                  'Mã lệnh ${trip.orderCode}',
                ].join(' • '),
                style: const TextStyle(
                  fontSize: 14,
                  color: DriverColors.textSecondary,
                  fontWeight: FontWeight.w500,
                  height: 1.35,
                ),
              ),
              const SizedBox(height: 16),
              DriverTripStepper(
                completedSteps: completedSteps,
                stepTimeLabels: [
                  _formatStepClock(trip.pumpBeforeTime),
                  _formatStepClock(trip.weighTime),
                  _formatStepClock(trip.arrivalTime),
                  _formatStepClock(trip.deliveryTime),
                ],
              ),
              const SizedBox(height: 16),
              if (!allStepsDone) ...[
                _buildFourStepProgressBar(
                  step1Done: step1Done,
                  step2Done: step2Done,
                  step3Done: step3Done,
                  step4Done: step4Done,
                  isDisabled: stepDisabled,
                  onTapStep1: () => captureStep('pump_slip_before'),
                  onTapStep2: () => captureStep('weigh_slip'),
                  onTapStep3: () => captureStep('arrival_photo'),
                  onTapStep4: () => captureStep('delivery_slip'),
                ),
                if (!stepDisabled && step2Done && !step3Done) ...[
                  const SizedBox(height: 8),
                  DriverSecondaryButton(
                    label: 'Xe vào vùng khách • Gọi người nhận',
                    icon: Icons.location_on_outlined,
                    minHeight: 46,
                    onTap: () {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => const DriverArrivedZoneScreen(),
                        ),
                      );
                    },
                  ),
                ] else if (!stepDisabled && step3Done && !step4Done) ...[
                  const SizedBox(height: 8),
                  DriverSecondaryButton(
                    label: 'Đang chờ giao • Chọn lý do chờ',
                    icon: Icons.hourglass_bottom_rounded,
                    minHeight: 46,
                    onTap: () {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => const DriverWaitingDeliveryScreen(),
                        ),
                      );
                    },
                  ),
                ],
                if (pendingForOrder > 0) ...[
                  const SizedBox(height: 10),
                  _buildOfflineSyncBanner(
                    state: state,
                    pendingForOrder: pendingForOrder,
                    isSyncingOffline: isSyncingOffline,
                    allStepsDone: false,
                  ),
                ],
              ] else if (pendingForOrder > 0) ...[
                _buildOfflineSyncBanner(
                  state: state,
                  pendingForOrder: pendingForOrder,
                  isSyncingOffline: isSyncingOffline,
                  allStepsDone: true,
                ),
              ] else
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: DriverColors.successBg,
                    borderRadius: BorderRadius.circular(DriverRadius.inner),
                    border: Border.all(color: DriverColors.successBorder),
                  ),
                  child: const Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.check_circle_rounded,
                        size: 22,
                        color: DriverColors.success,
                      ),
                      SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          "Đã hoàn thành đủ 4/4 bước (B1. Vào nhà máy • B2. Ra nhà máy • B3. Đến công trình • B4. Giao hàng xong). Đơn hàng đã chuyển sang trạng thái Hoàn thành.",
                          style: TextStyle(
                            fontSize: 13.5,
                            color: DriverColors.success,
                            fontWeight: FontWeight.w600,
                            height: 1.4,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildOfflineSyncBanner({
    required AppState state,
    required int pendingForOrder,
    required bool isSyncingOffline,
    required bool allStepsDone,
  }) {
    final String message = allStepsDone
        ? (isSyncingOffline
              ? 'Đã chụp đủ 4/4 bước • Đang tự động gửi ngầm $pendingForOrder ảnh lên máy chủ...'
              : 'Đã chụp đủ 4/4 bước và lưu trên điện thoại. Còn $pendingForOrder ảnh đang chờ tự động gửi ngầm khi có mạng.')
        : (isSyncingOffline
              ? 'Đang tự động gửi ngầm $pendingForOrder ảnh đã lưu lên máy chủ...'
              : 'Đã lưu $pendingForOrder ảnh offline • Tự động gửi khi có mạng');

    return Container(
      key: const ValueKey('driver_offline_sync_banner'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: DriverColors.warningBg,
        borderRadius: BorderRadius.circular(DriverRadius.inner),
        border: Border.all(color: DriverColors.warningBorder),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          if (isSyncingOffline)
            const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: DriverColors.warning,
              ),
            )
          else
            const Icon(
              Icons.cloud_upload_outlined,
              size: 20,
              color: DriverColors.warning,
            ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: DriverColors.warning,
                height: 1.35,
              ),
            ),
          ),
          const SizedBox(width: 8),
          OutlinedButton(
            key: const ValueKey('driver_offline_sync_now_btn'),
            style: OutlinedButton.styleFrom(
              foregroundColor: DriverColors.warning,
              side: const BorderSide(color: DriverColors.warningBorder),
              minimumSize: const Size(0, 32),
              padding: const EdgeInsets.symmetric(horizontal: 10),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
              ),
            ),
            onPressed: isSyncingOffline
                ? null
                : () async {
                    final batch = await state.syncOfflineDeliveryQueue(
                      force: true,
                    );
                    if (!mounted) return;
                    if (batch.uploadedCount > 0) {
                      await _loadDriverData(silent: true);
                    }
                  },
            child: Text(
              isSyncingOffline ? 'Đang gửi' : 'Gửi ngay',
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFourStepProgressBar({
    required bool step1Done,
    required bool step2Done,
    required bool step3Done,
    required bool step4Done,
    required bool isDisabled,
    required VoidCallback onTapStep1,
    required VoidCallback onTapStep2,
    required VoidCallback onTapStep3,
    required VoidCallback onTapStep4,
  }) {
    late final int stepNumber;
    late final String title;
    late final String actionHint;
    late final VoidCallback onTap;

    if (!step1Done) {
      stepNumber = 1;
      title = 'B1. Vào nhà máy';
      actionHint = 'Chụp Đồng hồ taplo';
      onTap = onTapStep1;
    } else if (!step2Done) {
      stepNumber = 2;
      title = 'B2. Ra nhà máy';
      actionHint = 'Chụp Phiếu cân';
      onTap = onTapStep2;
    } else if (!step3Done) {
      stepNumber = 3;
      title = 'B3. Đến công trình';
      actionHint = 'Chụp Đồng hồ taplo';
      onTap = onTapStep3;
    } else if (!step4Done) {
      stepNumber = 4;
      title = 'B4. Giao hàng xong';
      actionHint = 'Chụp Biên bản giao hàng';
      onTap = onTapStep4;
    } else {
      return const SizedBox.shrink();
    }

    return DriverPrimaryActionButton(
      key: ValueKey('driver_delivery_step_$stepNumber'),
      label: title,
      subtitle: actionHint,
      icon: Icons.camera_alt_outlined,
      minHeight: 66,
      onTap: isDisabled ? null : onTap,
    );
  }

  // ============ NGHIỆP VỤ ĐỔ DẦU, MỞ MÃ QR 1 LẦN & NGHIỆM THU (TASK T2) ============

  String _resolveFullImageUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return trimmed;
    }
    if (trimmed.startsWith('/')) {
      return '${ApiConfig.host}$trimmed';
    }
    return '${ApiConfig.host}/$trimmed';
  }

  Widget _buildAiTaploOcrStatusBox({
    required String photoUrl,
    required bool isScanning,
    required double? aiOdoKm,
    required double? aiConfidence,
    required String aiRawText,
    required String aiSummary,
    required String aiAnomalyNote,
    required String aiErrorText,
    required VoidCallback onRetryAi,
    String titleLabel = 'Nhập nhanh số Taplo:',
  }) {
    if (isScanning) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: Colors.blue.shade50,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: Colors.blue.shade200),
        ),
        child: Row(
          children: [
            SizedBox(
              width: 15,
              height: 15,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: Colors.blue.shade800,
              ),
            ),
            const SizedBox(width: 10),
            const Expanded(
              child: Text(
                'Đang tự động đọc số km từ ảnh (có thể nhập tay bên dưới)...',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
              ),
            ),
          ],
        ),
      );
    }

    if (aiOdoKm != null && aiOdoKm > 0) {
      if (aiAnomalyNote.isEmpty) return const SizedBox.shrink();
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: Colors.amber.shade50,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: Colors.amber.shade300),
        ),
        child: Text(
          'Lưu ý: $aiAnomalyNote',
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: Colors.orange.shade900,
          ),
        ),
      );
    }

    if (photoUrl.isNotEmpty) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: Colors.amber.shade50,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: Colors.amber.shade300),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                aiErrorText.isNotEmpty
                    ? aiErrorText
                    : 'Chưa đọc được số km từ ảnh. Bạn có thể tự nhập số km bên dưới hoặc chụp lại.',
                style: TextStyle(
                  fontSize: 12,
                  color: Colors.amber.shade900,
                ),
              ),
            ),
            const SizedBox(width: 8),
            OutlinedButton(
              style: OutlinedButton.styleFrom(
                foregroundColor: Colors.blue.shade800,
                side: BorderSide(color: Colors.blue.shade300),
                minimumSize: const Size(0, 28),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
              onPressed: onRetryAi,
              child: const Text('Đọc lại', style: TextStyle(fontSize: 11.5)),
            ),
          ],
        ),
      );
    }

    return const SizedBox.shrink();
  }

  Future<String?> _captureFuelPhotoFromCamera() async {
    try {
      if (!Platform.isAndroid && !Platform.isIOS) {
        return null;
      }
      final camStatus = await Permission.camera.request();
      if (!camStatus.isGranted && !camStatus.isLimited) {
        return null;
      }
      final picker = ImagePicker();
      final XFile? photo = await picker.pickImage(
        source: ImageSource.camera,
        imageQuality: 82,
        maxWidth: 1600,
      );
      if (photo != null) {
        final bytes = await photo.readAsBytes();
        final res = await AdminService.uploadImageBytes(bytes, photo.name);
        if (res['success'] == true &&
            (res['url'] ?? '').toString().isNotEmpty) {
          return res['url'].toString();
        }
      }
    } catch (_) {}
    return null;
  }

  Future<void> _showCreateFuelRequestDialog(
    AppState state, {
    Map<String, dynamic>? existingRequest,
  }) async {
    final String plate = state.selectedPlate.trim();
    if (plate.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          backgroundColor: Colors.orange,
          content: Text('Vui lòng chọn xe trước khi đề xuất đổ dầu.'),
        ),
      );
      return;
    }

    final bool hasBreakdownLock =
        _isBrokenDown || state.isVehicleLockedByBreakdown();
    if (!state.isApprovedByDispatcher || hasBreakdownLock) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: DriverColors.danger,
          content: Text(
            hasBreakdownLock
                ? 'Xe $plate đang Báo hỏng, chưa thể đề xuất đổ dầu.'
                : (state.isInspectionCompleted
                      ? 'Xe $plate đang chờ duyệt 8 ảnh, chưa thể đổ dầu.'
                      : 'Xe $plate chưa rà soát 8 ảnh tuần này.'),
          ),
        ),
      );
      return;
    }

    int? selectedStationId = int.tryParse(
      (existingRequest?['gas_station_id'] ?? '').toString(),
    );
    if (selectedStationId == null && _gasStations.isNotEmpty) {
      for (final gs in _gasStations) {
        if (gs is Map && gs['qr_plates'] is List) {
          final plates = (gs['qr_plates'] as List)
              .map((e) => e.toString().toUpperCase())
              .toList();
          if (plates.contains(plate.toUpperCase())) {
            selectedStationId = int.tryParse((gs['id'] ?? '').toString());
            break;
          }
        }
      }
      selectedStationId ??= int.tryParse(
        (_gasStations.first['id'] ?? '').toString(),
      );
    }

    final gps =
        state.currentGpsStatus ?? state.allFleetVehiclesStatus[state.selectedPlate];

    final noteCtrl = TextEditingController(
      text: (existingRequest?['request_note'] ?? '').toString(),
    );
    String taploPhotoUrl =
        (existingRequest?['before_taplo_photo_url'] ?? '').toString();
    final rawExistingOdo =
        existingRequest?['before_odo_km'] ??
        existingRequest?['ai_before_odo_km'];
    final double? parsedExistingOdo = rawExistingOdo is num
        ? rawExistingOdo.toDouble()
        : double.tryParse('${rawExistingOdo ?? ''}');
    final beforeOdoCtrl = TextEditingController(
      text: (parsedExistingOdo != null && parsedExistingOdo > 0)
          ? parsedExistingOdo.round().toString()
          : '',
    );
    bool userEditedBeforeOdo = beforeOdoCtrl.text.trim().isNotEmpty;
    final rawExistingAiOdo = existingRequest?['ai_before_odo_km'];
    final double? parsedExistingAiOdo = rawExistingAiOdo is num
        ? rawExistingAiOdo.toDouble()
        : double.tryParse('${rawExistingAiOdo ?? ''}');
    double? aiBeforeOdoKm =
        (taploPhotoUrl.isNotEmpty &&
            parsedExistingAiOdo != null &&
            parsedExistingAiOdo > 0)
        ? parsedExistingAiOdo
        : null;
    double? aiConfidence = existingRequest?['ai_confidence'] is num
        ? (existingRequest!['ai_confidence'] as num).toDouble()
        : null;
    String aiRawText = '';
    String aiSummary = (existingRequest?['ai_summary'] ?? '').toString().trim();
    String aiAnomalyNote =
        (existingRequest?['ai_anomaly_note'] ?? '').toString().trim();
    String aiErrorText = '';
    bool isUploadingPhoto = false;
    bool isScanningAi = false;
    bool isSubmitting = false;
    bool autoScanTriggered = false;
    String errorText = '';

    double? parseBeforeOdoInput() {
      final cleaned = beforeOdoCtrl.text
          .trim()
          .replaceAll(' ', '')
          .replaceAll('.', '')
          .replaceAll(',', '');
      if (cleaned.isEmpty) return null;
      final v = double.tryParse(cleaned);
      return (v != null && v > 0) ? v : null;
    }

    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => Theme(
        data: DriverMobileTheme.apply(Theme.of(ctx)),
        child: StatefulBuilder(
          builder: (ctx, setDialogState) {
            final Size screenSize = MediaQuery.of(ctx).size;
            final double targetWidth = math.min(580.0, screenSize.width * 0.95);
          final previewTaploUrl = _resolveFullImageUrl(taploPhotoUrl);

          Future<void> runAiBeforeTaploOcr(String urlToScan) async {
            if (urlToScan.trim().isEmpty) return;
            if (!ctx.mounted) return;
            setDialogState(() {
              isScanningAi = true;
              aiBeforeOdoKm = null;
              aiErrorText = '';
              errorText = '';
            });
            final res = await AdminService.ocrTaploPhoto(
              plateNumber: plate,
              photoUrl: urlToScan,
              contextLabel: 'đề xuất đổ dầu (trước khi đổ)',
            );
            if (!ctx.mounted) return;
            if (res['success'] == true) {
              final rawOdo = res['odo_km'];
              final parsedOdo = rawOdo is num
                  ? rawOdo.toDouble()
                  : double.tryParse('${rawOdo ?? ''}');
              final rawConf = res['confidence'];
              final parsedConf = rawConf is num
                  ? rawConf.toDouble()
                  : double.tryParse('${rawConf ?? ''}');
              final bool readable =
                  res['readable'] == true &&
                  parsedOdo != null &&
                  parsedOdo > 0;
              setDialogState(() {
                isScanningAi = false;
                aiBeforeOdoKm = readable ? parsedOdo : null;
                aiConfidence = parsedConf;
                aiRawText = '${res['raw_text'] ?? ''}'.trim();
                aiSummary = '${res['summary'] ?? ''}'.trim();
                aiAnomalyNote = '${res['anomaly_note'] ?? ''}'.trim();
                if (readable &&
                    (!userEditedBeforeOdo ||
                        beforeOdoCtrl.text.trim().isEmpty)) {
                  beforeOdoCtrl.text = parsedOdo.round().toString();
                }
                aiErrorText = readable
                    ? ''
                    : 'Chưa đọc được số km từ ảnh. Bạn có thể tự nhập số km bên dưới hoặc chụp lại.';
              });
            } else {
              setDialogState(() {
                isScanningAi = false;
                aiBeforeOdoKm = null;
                aiErrorText =
                    'Chưa đọc được số km từ ảnh. Bạn có thể tự nhập số km bên dưới.';
              });
            }
          }

          if (!autoScanTriggered &&
              taploPhotoUrl.isNotEmpty &&
              aiBeforeOdoKm == null) {
            autoScanTriggered = true;
            WidgetsBinding.instance.addPostFrameCallback(
              (_) => runAiBeforeTaploOcr(taploPhotoUrl),
            );
          }

          Future<void> handleTakeTaplo() async {
            setDialogState(() {
              isUploadingPhoto = true;
              errorText = '';
            });
            final uploaded = await _captureFuelPhotoFromCamera();
            if (!ctx.mounted) return;
            if (uploaded != null && uploaded.isNotEmpty) {
              setDialogState(() {
                isUploadingPhoto = false;
                taploPhotoUrl = uploaded;
                aiBeforeOdoKm = null;
                userEditedBeforeOdo = false;
                aiRawText = '';
                aiSummary = '';
                aiAnomalyNote = '';
                aiErrorText = '';
              });
              await runAiBeforeTaploOcr(uploaded);
            } else {
              setDialogState(() {
                isUploadingPhoto = false;
                errorText =
                    'Chưa chụp được ảnh Đồng hồ taplo bằng Camera. Vui lòng thử lại.';
              });
            }
          }

          final double? effectiveBeforeOdo =
              parseBeforeOdoInput() ?? aiBeforeOdoKm;
          final bool canSubmitFuelReq =
              !isSubmitting &&
              !isUploadingPhoto &&
              taploPhotoUrl.trim().isNotEmpty &&
              effectiveBeforeOdo != null &&
              effectiveBeforeOdo > 0;

          return Dialog(
            backgroundColor: DriverColors.card,
            surfaceTintColor: DriverColors.card,
            constraints: BoxConstraints(
              minWidth: 310,
              maxWidth: targetWidth,
            ),
            insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 24),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(DriverRadius.card),
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(18),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: Colors.orange.shade50,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Icon(
                          Icons.local_gas_station,
                          color: Colors.orange.shade800,
                          size: 22,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Bước 1: Đề xuất đổ dầu - Xe $plate',
                              style: const TextStyle(
                                fontSize: 15.5,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            Text(
                              'Trước khi đổ dầu: chụp ảnh đồng hồ Taplo (1/4 hình)',
                              style: TextStyle(
                                fontSize: 12,
                                color: Colors.grey.shade600,
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close, size: 20),
                        onPressed: isSubmitting ? null : () => Navigator.pop(ctx),
                      ),
                    ],
                  ),
                  const Divider(height: 16),
                  const SizedBox(height: 12),
                  if (_gasStations.isNotEmpty) ...[
                    DropdownButtonFormField<int>(
                      value: selectedStationId,
                      isExpanded: true,
                      decoration: InputDecoration(
                        labelText: 'Chọn Cây dầu dự kiến ghé đổ (*)',
                        prefixIcon: const Icon(
                          Icons.local_gas_station_outlined,
                          size: 18,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                      items: _gasStations
                          .map((gs) {
                            final id = int.tryParse((gs['id'] ?? '').toString());
                            if (id == null) return null;
                            final name = (gs['name'] ?? 'Cây dầu #$id').toString();
                            return DropdownMenuItem<int>(
                              value: id,
                              child: Text(
                                name,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 13),
                              ),
                            );
                          })
                          .whereType<DropdownMenuItem<int>>()
                          .toList(),
                      onChanged: (val) {
                        setDialogState(() {
                          selectedStationId = val;
                        });
                      },
                    ),
                    const SizedBox(height: 12),
                  ],
                  // Khu vực bắt buộc chụp ảnh Đồng hồ taplo
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.grey.shade50,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(
                        color: taploPhotoUrl.isNotEmpty
                            ? Colors.green.shade400
                            : Colors.orange.shade300,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const Expanded(
                              child: Text(
                                'Ảnh chụp Đồng hồ Taplo hiện tại (* Bắt buộc)',
                                style: TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                            if (taploPhotoUrl.isNotEmpty)
                              Icon(
                                Icons.check_circle,
                                color: Colors.green.shade700,
                                size: 18,
                              ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        if (taploPhotoUrl.isNotEmpty) ...[
                          ClipRRect(
                            borderRadius: BorderRadius.circular(4),
                            child: Container(
                              height: 150,
                              width: double.infinity,
                              color: Colors.black12,
                              child: Image.network(
                                previewTaploUrl,
                                fit: BoxFit.cover,
                                errorBuilder: (_, __, ___) => const Center(
                                  child: Icon(Icons.image_outlined, size: 40),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 8),
                        ],
                        SizedBox(
                          width: double.infinity,
                          height: 48,
                          child: ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: DriverColors.navy,
                              foregroundColor: Colors.white,
                              elevation: 0,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(DriverRadius.button),
                              ),
                            ),
                            icon: isUploadingPhoto
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: Colors.white,
                                    ),
                                  )
                                : const Icon(Icons.camera_alt_rounded, size: 18),
                            label: Text(
                              isUploadingPhoto
                                  ? 'Đang tải ảnh...'
                                  : (taploPhotoUrl.isEmpty
                                      ? 'Chụp ảnh Taplo'
                                      : 'Chụp lại ảnh Taplo'),
                              style: const TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            onPressed: (isUploadingPhoto || isScanningAi)
                                ? null
                                : handleTakeTaplo,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (isScanningAi ||
                      taploPhotoUrl.isNotEmpty ||
                      aiBeforeOdoKm != null) ...[
                    const SizedBox(height: 10),
                    _buildAiTaploOcrStatusBox(
                      photoUrl: taploPhotoUrl,
                      isScanning: isScanningAi,
                      aiOdoKm: aiBeforeOdoKm,
                      aiConfidence: aiConfidence,
                      aiRawText: aiRawText,
                      aiSummary: aiSummary,
                      aiAnomalyNote: aiAnomalyNote,
                      aiErrorText: aiErrorText,
                      onRetryAi: () => runAiBeforeTaploOcr(taploPhotoUrl),
                      titleLabel: 'Nhập nhanh số Taplo:',
                    ),
                  ],
                  const SizedBox(height: 12),
                  TextField(
                    controller: beforeOdoCtrl,
                    keyboardType: TextInputType.number,
                    onChanged: (_) {
                      setDialogState(() {
                        userEditedBeforeOdo = true;
                      });
                    },
                    decoration: InputDecoration(
                      labelText: 'Nhập nhanh số Taplo *',
                      hintText: 'Nhập nhanh số Taplo',
                      prefixIcon: const Icon(Icons.speed_outlined, size: 18),
                      suffixText: 'km',
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: noteCtrl,
                    decoration: InputDecoration(
                      labelText: 'Ghi chú (Tùy chọn)',
                      hintText: 'VD: Xin đổ dầu chạy chuyến chiều',
                      prefixIcon: const Icon(Icons.notes, size: 18),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                  ),
                  if (errorText.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: Colors.red.shade50,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: Colors.red.shade200),
                      ),
                      child: Text(
                        errorText,
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.red.shade800,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            foregroundColor: DriverColors.navy,
                            side: const BorderSide(color: DriverColors.border, width: 1.5),
                            minimumSize: const Size(0, 48),
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(DriverRadius.button),
                            ),
                          ),
                          onPressed: isSubmitting
                              ? null
                              : () => Navigator.pop(ctx),
                          child: const Text('Hủy', style: TextStyle(fontWeight: FontWeight.w700)),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        flex: 2,
                        child: ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: DriverColors.orange,
                            foregroundColor: DriverColors.textPrimary,
                            minimumSize: const Size(0, 48),
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                            elevation: 0,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(DriverRadius.button),
                            ),
                          ),
                          icon: isSubmitting
                              ? const SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white,
                                  ),
                                )
                              : const Icon(Icons.send_outlined, size: 16),
                          label: Text(
                            isSubmitting
                                ? 'Đang gửi...'
                                : 'Gửi Đề xuất đổ dầu',
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 12.5,
                            ),
                          ),
                          onPressed: !canSubmitFuelReq
                              ? null
                              : () async {
                                  final double? submitOdo =
                                      parseBeforeOdoInput() ?? aiBeforeOdoKm;
                                  if (taploPhotoUrl.trim().isEmpty ||
                                      submitOdo == null ||
                                      submitOdo <= 0) {
                                    setDialogState(() {
                                      errorText =
                                          'Vui lòng chụp ảnh Đồng hồ taplo và nhập số km ODO hợp lệ trước khi gửi đề xuất!';
                                    });
                                    return;
                                  }
                                  setDialogState(() {
                                    isSubmitting = true;
                                    errorText = '';
                                  });
                                  final res =
                                      await AdminService.createFuelRequest(
                                        plateNumber: plate,
                                        beforeTaploPhotoUrl: taploPhotoUrl,
                                        beforeOdoKm: submitOdo,
                                        gasStationId: selectedStationId,
                                        orderId: state.currentTrip?.orderId,
                                        orderCode: state.currentTrip?.orderCode,
                                        requestNote: noteCtrl.text.trim(),
                                        gpsLat: gps?.latitude,
                                        gpsLng: gps?.longitude,
                                      );
                                  if (!mounted) return;
                                  if (res['success'] == true) {
                                    Navigator.pop(ctx);
                                    await _loadDriverData(silent: false);
                                    if (!mounted) return;
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(
                                        backgroundColor: Colors.green.shade700,
                                        content: const Text(
                                          'Đã gửi Đề xuất đổ dầu kèm ảnh Taplo! Đang chờ duyệt.',
                                        ),
                                      ),
                                    );
                                  } else {
                                    setDialogState(() {
                                      isSubmitting = false;
                                      errorText = (res['message'] ??
                                              'Gửi đề xuất thất bại')
                                          .toString();
                                    });
                                  }
                                },
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
        ),
      ),
    );
    beforeOdoCtrl.dispose();
    noteCtrl.dispose();
  }

  Future<void> _showCompleteFuelRequestDialog(
    Map<String, dynamic> activeReq,
    AppState state,
  ) async {
    final int? reqId = int.tryParse((activeReq['id'] ?? '').toString());
    if (reqId == null) return;
    final String plate = (activeReq['plate_number'] ?? state.selectedPlate)
        .toString();
    final gps =
        state.currentGpsStatus ??
        state.allFleetVehiclesStatus[state.selectedPlate];

    final bool? completed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => CompleteFuelRequestDialog(
        requestId: reqId,
        plate: plate,
        gpsLat: gps?.latitude,
        gpsLng: gps?.longitude,
        resolveImageUrl: _resolveFullImageUrl,
        capturePhoto: _captureFuelPhotoFromCamera,
        aiStatusBoxBuilder: ({
          required String photoUrl,
          required bool isScanning,
          required double? aiOdoKm,
          required double? aiConfidence,
          required String aiRawText,
          required String aiSummary,
          required String aiAnomalyNote,
          required String aiErrorText,
          required VoidCallback onRetryAi,
          required String titleLabel,
        }) => _buildAiTaploOcrStatusBox(
          photoUrl: photoUrl,
          isScanning: isScanning,
          aiOdoKm: aiOdoKm,
          aiConfidence: aiConfidence,
          aiRawText: aiRawText,
          aiSummary: aiSummary,
          aiAnomalyNote: aiAnomalyNote,
          aiErrorText: aiErrorText,
          onRetryAi: onRetryAi,
          titleLabel: titleLabel,
        ),
      ),
    );

    if (completed == true && mounted) {
      await _loadDriverData(silent: false);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.green.shade700,
          content: const Text('Đã nghiệm thu đổ dầu đủ 4 hình thành công!'),
        ),
      );
    }
  }
}

enum _FuelCompletePhotoSlot { taplo, tankFull, receipt }

typedef FuelPhotoCapturer = Future<String?> Function();
typedef FuelTaploOcrCaller = Future<Map<String, dynamic>> Function({
  required String plateNumber,
  required String photoUrl,
  required String contextLabel,
});
typedef FuelCompleteSubmitter = Future<Map<String, dynamic>> Function({
  required int requestId,
  required String afterTaploPhotoUrl,
  required String fuelTankPhotoUrl,
  required String fuelReceiptPhotoUrl,
  required double afterOdoKm,
  double? litersFilled,
  String? note,
  double? gpsLat,
  double? gpsLng,
});
typedef FuelAiStatusBoxBuilder = Widget Function({
  required String photoUrl,
  required bool isScanning,
  required double? aiOdoKm,
  required double? aiConfidence,
  required String aiRawText,
  required String aiSummary,
  required String aiAnomalyNote,
  required String aiErrorText,
  required VoidCallback onRetryAi,
  required String titleLabel,
});

/// Hộp thoại Bước 2: Nghiệm thu sau khi đổ dầu gồm đủ 03 ảnh bắt buộc:
/// (1) Đồng hồ taplo sau khi đổ, (2) Miệng bình dầu đầy, (3) Phiếu dầu.
/// Cộng với 01 ảnh Taplo trước khi đổ ở Bước 1 = tổng 04 hình.
class CompleteFuelRequestDialog extends StatefulWidget {
  final int requestId;
  final String plate;
  final double? gpsLat;
  final double? gpsLng;
  final String Function(String rawUrl) resolveImageUrl;
  final FuelPhotoCapturer capturePhoto;
  final FuelTaploOcrCaller? ocrTaploPhoto;
  final FuelCompleteSubmitter? submitComplete;
  final FuelAiStatusBoxBuilder? aiStatusBoxBuilder;

  const CompleteFuelRequestDialog({
    super.key,
    required this.requestId,
    required this.plate,
    this.gpsLat,
    this.gpsLng,
    required this.resolveImageUrl,
    required this.capturePhoto,
    this.ocrTaploPhoto,
    this.submitComplete,
    this.aiStatusBoxBuilder,
  });

  @override
  State<CompleteFuelRequestDialog> createState() =>
      _CompleteFuelRequestDialogState();
}

class _CompleteFuelRequestDialogState extends State<CompleteFuelRequestDialog> {
  final TextEditingController _afterOdoCtrl = TextEditingController();
  final TextEditingController _litersCtrl = TextEditingController();
  final TextEditingController _noteCtrl = TextEditingController();

  bool _userEditedAfterOdo = false;
  String _afterTaploUrl = '';
  String _tankPhotoUrl = '';
  String _receiptPhotoUrl = '';

  double? _aiAfterOdoKm;
  double? _aiConfidence;
  String _aiRawText = '';
  String _aiSummary = '';
  String _aiAnomalyNote = '';
  String _aiErrorText = '';

  bool _isUploadingTaplo = false;
  bool _isScanningAi = false;
  bool _isUploadingTank = false;
  bool _isUploadingReceipt = false;
  bool _isSubmitting = false;
  bool _isClosing = false;
  String _errorText = '';

  @override
  void dispose() {
    _afterOdoCtrl.dispose();
    _litersCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  double? _parseAfterOdoInput() {
    final cleaned = _afterOdoCtrl.text
        .trim()
        .replaceAll(' ', '')
        .replaceAll('.', '')
        .replaceAll(',', '');
    if (cleaned.isEmpty) return null;
    final v = double.tryParse(cleaned);
    return (v != null && v > 0) ? v : null;
  }

  void _closeDialog([bool result = false]) {
    if (_isClosing) return;
    _isClosing = true;
    FocusManager.instance.primaryFocus?.unfocus();
    Navigator.of(context).pop(result);
  }

  Future<void> _runAiAfterTaploOcr(String urlToScan) async {
    if (urlToScan.trim().isEmpty || !mounted || _isClosing) return;
    setState(() {
      _isScanningAi = true;
      _aiAfterOdoKm = null;
      _aiErrorText = '';
      _errorText = '';
    });
    final ocrCaller =
        widget.ocrTaploPhoto ??
        ({
          required String plateNumber,
          required String photoUrl,
          required String contextLabel,
        }) => AdminService.ocrTaploPhoto(
          plateNumber: plateNumber,
          photoUrl: photoUrl,
          contextLabel: contextLabel,
        );

    final res = await ocrCaller(
      plateNumber: widget.plate,
      photoUrl: urlToScan,
      contextLabel: 'nghiệm thu sau khi đổ dầu',
    );
    if (!mounted || _isClosing) return;
    if (res['success'] == true) {
      final rawOdo = res['odo_km'];
      final parsedOdo = rawOdo is num
          ? rawOdo.toDouble()
          : double.tryParse('${rawOdo ?? ''}');
      final rawConf = res['confidence'];
      final parsedConf = rawConf is num
          ? rawConf.toDouble()
          : double.tryParse('${rawConf ?? ''}');
      final bool readable =
          res['readable'] == true && parsedOdo != null && parsedOdo > 0;
      setState(() {
        _isScanningAi = false;
        _aiAfterOdoKm = readable ? parsedOdo : null;
        _aiConfidence = parsedConf;
        _aiRawText = '${res['raw_text'] ?? ''}'.trim();
        _aiSummary = '${res['summary'] ?? ''}'.trim();
        _aiAnomalyNote = '${res['anomaly_note'] ?? ''}'.trim();
        if (readable &&
            (!_userEditedAfterOdo || _afterOdoCtrl.text.trim().isEmpty)) {
          _afterOdoCtrl.text = parsedOdo.round().toString();
        }
        _aiErrorText = readable
            ? ''
            : 'Chưa đọc được số km từ ảnh. Bạn có thể tự nhập số km bên dưới hoặc chụp lại.';
      });
    } else {
      setState(() {
        _isScanningAi = false;
        _aiAfterOdoKm = null;
        _aiErrorText =
            'Chưa đọc được số km từ ảnh. Bạn có thể tự nhập số km bên dưới.';
      });
    }
  }

  Future<void> _pickPhoto(_FuelCompletePhotoSlot slot) async {
    setState(() {
      switch (slot) {
        case _FuelCompletePhotoSlot.taplo:
          _isUploadingTaplo = true;
          break;
        case _FuelCompletePhotoSlot.tankFull:
          _isUploadingTank = true;
          break;
        case _FuelCompletePhotoSlot.receipt:
          _isUploadingReceipt = true;
          break;
      }
      _errorText = '';
    });

    final uploaded = await widget.capturePhoto();
    if (!mounted || _isClosing) return;

    switch (slot) {
      case _FuelCompletePhotoSlot.taplo:
        if (uploaded != null && uploaded.isNotEmpty) {
          setState(() {
            _isUploadingTaplo = false;
            _afterTaploUrl = uploaded;
            _aiAfterOdoKm = null;
            _userEditedAfterOdo = false;
            _aiRawText = '';
            _aiSummary = '';
            _aiAnomalyNote = '';
            _aiErrorText = '';
          });
          await _runAiAfterTaploOcr(uploaded);
        } else {
          setState(() {
            _isUploadingTaplo = false;
            _errorText =
                'Chưa chụp được ảnh Đồng hồ taplo bằng Camera. Vui lòng thử lại.';
          });
        }
        break;
      case _FuelCompletePhotoSlot.tankFull:
        setState(() {
          _isUploadingTank = false;
          if (uploaded != null && uploaded.isNotEmpty) {
            _tankPhotoUrl = uploaded;
          } else {
            _errorText =
                'Chưa chụp được ảnh Miệng bình dầu đầy bằng Camera. Vui lòng thử lại.';
          }
        });
        break;
      case _FuelCompletePhotoSlot.receipt:
        setState(() {
          _isUploadingReceipt = false;
          if (uploaded != null && uploaded.isNotEmpty) {
            _receiptPhotoUrl = uploaded;
          } else {
            _errorText =
                'Chưa chụp được ảnh Phiếu dầu bằng Camera. Vui lòng thử lại.';
          }
        });
        break;
    }
  }

  Future<void> _submit() async {
    final double? submitAfterOdo = _parseAfterOdoInput() ?? _aiAfterOdoKm;
    if (_afterTaploUrl.isEmpty ||
        _tankPhotoUrl.isEmpty ||
        _receiptPhotoUrl.isEmpty ||
        submitAfterOdo == null ||
        submitAfterOdo <= 0) {
      setState(() {
        _errorText =
            'Bắt buộc chụp đủ 03 ảnh sau khi đổ dầu (Đồng hồ taplo, Miệng bình dầu đầy, Phiếu dầu) và nhập số km ODO hợp lệ!';
      });
      return;
    }

    setState(() {
      _isSubmitting = true;
      _errorText = '';
    });

    final submitter =
        widget.submitComplete ??
        ({
          required int requestId,
          required String afterTaploPhotoUrl,
          required String fuelTankPhotoUrl,
          required String fuelReceiptPhotoUrl,
          required double afterOdoKm,
          double? litersFilled,
          String? note,
          double? gpsLat,
          double? gpsLng,
        }) => AdminService.completeFuelRequest(
          requestId,
          afterTaploPhotoUrl: afterTaploPhotoUrl,
          fuelTankPhotoUrl: fuelTankPhotoUrl,
          fuelReceiptPhotoUrl: fuelReceiptPhotoUrl,
          afterOdoKm: afterOdoKm,
          litersFilled: litersFilled,
          note: note,
          gpsLat: gpsLat,
          gpsLng: gpsLng,
        );

    final res = await submitter(
      requestId: widget.requestId,
      afterTaploPhotoUrl: _afterTaploUrl,
      fuelTankPhotoUrl: _tankPhotoUrl,
      fuelReceiptPhotoUrl: _receiptPhotoUrl,
      afterOdoKm: submitAfterOdo,
      litersFilled: double.tryParse(
        _litersCtrl.text.trim().replaceAll(',', '.'),
      ),
      note: _noteCtrl.text.trim(),
      gpsLat: widget.gpsLat,
      gpsLng: widget.gpsLng,
    );
    if (!mounted || _isClosing) return;
    if (res['success'] == true) {
      _closeDialog(true);
    } else {
      setState(() {
        _isSubmitting = false;
        _errorText = (res['message'] ?? 'Không thể gửi nghiệm thu').toString();
      });
    }
  }

  Widget _buildSimplePhotoTile({
    required Key buttonKey,
    required IconData emptyIcon,
    required String emptyLabel,
    required String doneLabel,
    required String captureLabel,
    required String photoUrl,
    required bool isUploading,
    required VoidCallback onCapture,
  }) {
    final bool hasPhoto = photoUrl.isNotEmpty;
    final String previewUrl = widget.resolveImageUrl(photoUrl);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: Colors.grey.shade50,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(
          color: hasPhoto ? Colors.green.shade400 : Colors.grey.shade300,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                hasPhoto ? Icons.check_circle : emptyIcon,
                color: hasPhoto
                    ? Colors.green.shade700
                    : Colors.orange.shade800,
                size: 20,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  hasPhoto ? doneLabel : emptyLabel,
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 12.5,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              SizedBox(
                height: 32,
                child: OutlinedButton.icon(
                  key: buttonKey,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: DriverColors.navy,
                    side: const BorderSide(color: DriverColors.navy, width: 1.2),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(DriverRadius.button),
                    ),
                  ),
                  icon: isUploading
                      ? const SizedBox(
                          width: 13,
                          height: 13,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.camera_alt_outlined, size: 15),
                  label: Text(
                    hasPhoto ? 'Chụp lại' : captureLabel,
                    style: const TextStyle(fontSize: 12),
                  ),
                  onPressed: isUploading ? null : onCapture,
                ),
              ),
            ],
          ),
          if (hasPhoto && previewUrl.isNotEmpty) ...[
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: Container(
                height: 110,
                width: double.infinity,
                color: Colors.black12,
                child: Image.network(
                  previewUrl,
                  fit: BoxFit.cover,
                  errorBuilder: (_, _, _) => const Center(
                    child: Icon(Icons.image_outlined, size: 32),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final Size screenSize = MediaQuery.of(context).size;
    final double targetWidth = math.min(620.0, screenSize.width * 0.95);
    final String previewAfterTaploUrl = widget.resolveImageUrl(_afterTaploUrl);
    final double? effectiveAfterOdo = _parseAfterOdoInput() ?? _aiAfterOdoKm;
    final bool canCompleteFuel =
        !_isSubmitting &&
        !_isUploadingTaplo &&
        !_isUploadingTank &&
        !_isUploadingReceipt &&
        _afterTaploUrl.isNotEmpty &&
        _tankPhotoUrl.isNotEmpty &&
        _receiptPhotoUrl.isNotEmpty &&
        effectiveAfterOdo != null &&
        effectiveAfterOdo > 0;

    return Theme(
      data: DriverMobileTheme.apply(Theme.of(context)),
      child: Dialog(
        backgroundColor: DriverColors.card,
        surfaceTintColor: DriverColors.card,
        constraints: BoxConstraints(minWidth: 310, maxWidth: targetWidth),
        insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 24),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(DriverRadius.card),
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Colors.teal.shade50,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Icon(
                      Icons.task_alt,
                      color: Colors.teal.shade800,
                      size: 22,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Bước 2: Nghiệm thu sau đổ dầu - Xe ${widget.plate}',
                          style: const TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        Text(
                          'Chụp đủ 03 ảnh sau khi đổ: Đồng hồ taplo, Miệng bình dầu đầy, Phiếu dầu (tổng 4 hình cả 2 bước)',
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.grey.shade600,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, size: 20),
                    onPressed: _isSubmitting ? null : () => _closeDialog(false),
                  ),
                ],
              ),
              const Divider(height: 20),
              // Ảnh 1: Đồng hồ taplo sau khi đổ
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.grey.shade50,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(
                    color: (_afterTaploUrl.isNotEmpty &&
                            effectiveAfterOdo != null &&
                            effectiveAfterOdo > 0)
                        ? Colors.green.shade400
                        : Colors.grey.shade300,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          (_afterTaploUrl.isNotEmpty &&
                                  effectiveAfterOdo != null &&
                                  effectiveAfterOdo > 0)
                              ? Icons.check_circle
                              : Icons.speed_outlined,
                          color: (_afterTaploUrl.isNotEmpty &&
                                  effectiveAfterOdo != null &&
                                  effectiveAfterOdo > 0)
                              ? Colors.green.shade700
                              : Colors.orange.shade800,
                          size: 20,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _afterTaploUrl.isNotEmpty
                                ? '1. Đã chụp Ảnh Đồng hồ Taplo (sau khi đổ)'
                                : '1. Ảnh Đồng hồ Taplo sau khi đổ (* Bắt buộc)',
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 12.5,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        SizedBox(
                          height: 32,
                          child: OutlinedButton.icon(
                            key: const ValueKey('fuel_capture_after_taplo_btn'),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: DriverColors.navy,
                              side: const BorderSide(
                                color: DriverColors.navy,
                                width: 1.2,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(
                                  DriverRadius.button,
                                ),
                              ),
                            ),
                            icon: _isUploadingTaplo
                                ? const SizedBox(
                                    width: 13,
                                    height: 13,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(
                                    Icons.camera_alt_outlined,
                                    size: 15,
                                  ),
                            label: Text(
                              _afterTaploUrl.isEmpty
                                  ? 'Chụp Taplo'
                                  : 'Chụp lại',
                              style: const TextStyle(fontSize: 12),
                            ),
                            onPressed: (_isUploadingTaplo || _isScanningAi)
                                ? null
                                : () =>
                                    _pickPhoto(_FuelCompletePhotoSlot.taplo),
                          ),
                        ),
                      ],
                    ),
                    if (_afterTaploUrl.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(4),
                        child: Container(
                          height: 120,
                          width: double.infinity,
                          color: Colors.black12,
                          child: Image.network(
                            previewAfterTaploUrl,
                            fit: BoxFit.cover,
                            errorBuilder: (_, _, _) => const Center(
                              child: Icon(Icons.image_outlined, size: 32),
                            ),
                          ),
                        ),
                      ),
                    ],
                    if (widget.aiStatusBoxBuilder != null &&
                        (_isScanningAi ||
                            _afterTaploUrl.isNotEmpty ||
                            _aiAfterOdoKm != null)) ...[
                      const SizedBox(height: 8),
                      widget.aiStatusBoxBuilder!(
                        photoUrl: _afterTaploUrl,
                        isScanning: _isScanningAi,
                        aiOdoKm: _aiAfterOdoKm,
                        aiConfidence: _aiConfidence,
                        aiRawText: _aiRawText,
                        aiSummary: _aiSummary,
                        aiAnomalyNote: _aiAnomalyNote,
                        aiErrorText: _aiErrorText,
                        onRetryAi: () => _runAiAfterTaploOcr(_afterTaploUrl),
                        titleLabel: 'Số Km Taplo sau khi đổ:',
                      ),
                    ],
                    const SizedBox(height: 8),
                    TextField(
                      key: const ValueKey('fuel_after_odo_input'),
                      controller: _afterOdoCtrl,
                      keyboardType: TextInputType.number,
                      onChanged: (_) {
                        setState(() {
                          _userEditedAfterOdo = true;
                        });
                      },
                      decoration: InputDecoration(
                        labelText: 'Nhập nhanh số Taplo (sau khi đổ) *',
                        hintText: 'Nhập nhanh số Taplo',
                        prefixIcon: const Icon(Icons.speed_outlined, size: 18),
                        suffixText: 'km',
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              // Ảnh 2: Miệng bình dầu đầy
              _buildSimplePhotoTile(
                buttonKey: const ValueKey('fuel_capture_tank_full_btn'),
                emptyIcon: Icons.local_gas_station_outlined,
                emptyLabel: '2. Ảnh Miệng bình dầu đầy (* Bắt buộc)',
                doneLabel: '2. Đã chụp Ảnh Miệng bình dầu đầy',
                captureLabel: 'Chụp Bình dầu',
                photoUrl: _tankPhotoUrl,
                isUploading: _isUploadingTank,
                onCapture: () => _pickPhoto(_FuelCompletePhotoSlot.tankFull),
              ),
              const SizedBox(height: 10),
              // Ảnh 3: Phiếu dầu
              _buildSimplePhotoTile(
                buttonKey: const ValueKey('fuel_capture_receipt_btn'),
                emptyIcon: Icons.receipt_long_outlined,
                emptyLabel: '3. Ảnh Phiếu dầu / Phiếu nhận dầu (* Bắt buộc)',
                doneLabel: '3. Đã chụp Ảnh Phiếu dầu',
                captureLabel: 'Chụp Phiếu dầu',
                photoUrl: _receiptPhotoUrl,
                isUploading: _isUploadingReceipt,
                onCapture: () => _pickPhoto(_FuelCompletePhotoSlot.receipt),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('fuel_liters_input'),
                controller: _litersCtrl,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: InputDecoration(
                  labelText: 'Số lít dầu nhận (Tùy chọn)',
                  prefixIcon: const Icon(Icons.local_gas_station, size: 18),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('fuel_completion_note_input'),
                controller: _noteCtrl,
                decoration: InputDecoration(
                  labelText: 'Ghi chú nghiệm thu (Tùy chọn)',
                  prefixIcon: const Icon(Icons.notes, size: 18),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              ),
              if (_errorText.isNotEmpty) ...[
                const SizedBox(height: 10),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: Colors.red.shade50,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: Colors.red.shade200),
                  ),
                  child: Text(
                    _errorText,
                    style: TextStyle(
                      fontSize: 12,
                      color: Colors.red.shade800,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: DriverColors.navy,
                        side: const BorderSide(
                          color: DriverColors.border,
                          width: 1.5,
                        ),
                        minimumSize: const Size(0, 48),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 12,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(
                            DriverRadius.button,
                          ),
                        ),
                      ),
                      onPressed: _isSubmitting
                          ? null
                          : () => _closeDialog(false),
                      child: const Text(
                        'Hủy',
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 2,
                    child: ElevatedButton.icon(
                      key: const ValueKey('fuel_complete_submit_btn'),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: DriverColors.success,
                        foregroundColor: Colors.white,
                        minimumSize: const Size(0, 48),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 12,
                        ),
                        elevation: 0,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(
                            DriverRadius.button,
                          ),
                        ),
                      ),
                      icon: _isSubmitting
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(Icons.check_circle_outline, size: 16),
                      label: Text(
                        _isSubmitting
                            ? 'Đang gửi...'
                            : 'Hoàn tất đổ dầu & Ẩn Mã QR',
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 12.5,
                        ),
                      ),
                      onPressed: !canCompleteFuel ? null : _submit,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
