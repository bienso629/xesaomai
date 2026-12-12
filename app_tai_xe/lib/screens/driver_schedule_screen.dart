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
import 'camera_inspection_screen.dart';
import 'slip_capture_screen.dart';
import 'breakdown_dialog.dart';

class DriverScheduleScreen extends StatefulWidget {
  const DriverScheduleScreen({super.key});

  @override
  State<DriverScheduleScreen> createState() => _DriverScheduleScreenState();
}

class _DriverScheduleScreenState extends State<DriverScheduleScreen> {
  bool _isLoadingData = true;
  bool _isResting = false;
  bool _isSendingRest = false;
  bool _isBrokenDown = false;
  bool _isUpdatingBreakdown = false;
  List<dynamic> _gasStations = [];
  Map<String, dynamic>? _activeFuelRequest;
  Map<String, dynamic>? _latestFuelRequest;
  Map<String, dynamic>? _activeRestRequest;
  Map<String, dynamic>? _latestRestRequest;
  Timer? _gpsRefreshTimer;

  @override
  void initState() {
    super.initState();
    _loadDriverData();
    _gpsRefreshTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (mounted) {
        _loadDriverData(silent: true);
      }
    });
  }

  @override
  void dispose() {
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
      final results = await Future.wait([
        AdminService.fetchVehicles(includeInactive: true),
        AdminService.fetchOrders(),
        AdminService.fetchGasStations(),
      ]);

      if (!mounted) return;

      final allVehicles = results[0];
      final allOrders = results[1];
      final allGasStations = results[2];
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
      Map<String, dynamic>? latestRestReq;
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
          if (restInfo['latest_request'] is Map) {
            latestRestReq = Map<String, dynamic>.from(
              restInfo['latest_request'] as Map,
            );
          }
        }
      }
      if (!mounted) return;

      setState(() {
        _gasStations = allGasStations;
        _activeFuelRequest = activeFuelReq;
        _latestFuelRequest = latestFuelReq;
        _activeRestRequest = activeRestReq;
        _latestRestRequest = latestRestReq;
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

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final bool isApproved = state.isApprovedByDispatcher;
    final bool hasBreakdownLock =
        _isBrokenDown || state.isVehicleLockedByBreakdown();
    // Khóa nhận chuyến cho đến khi Điều phối bấm "Duyệt Nhận Chuyến" và xe không ở trạng thái Báo hỏng
    final isLocked = !isApproved || hasBreakdownLock;

    return Scaffold(
      backgroundColor: Colors.grey.shade50,
      body: CenterLoadingOverlay(
        isLoading: _isLoadingData || _isSendingRest || _isUpdatingBreakdown,
        message: (_isSendingRest || _isUpdatingBreakdown)
            ? 'Đang cập nhật trạng thái phương tiện...'
            : 'Đang tải lịch trình tài xế...',
        child: RefreshIndicator(
          onRefresh: () async {
            final AppState appState = context.read<AppState>();
            await _loadDriverData(silent: true);
            await appState.refreshInspectionApprovalStatus();
          },
          child: SingleChildScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(12.0, 12.0, 12.0, 20.0),
            child: SafeArea(
              top: false,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // 1. Mục Kiểm tra xe tuần (5 ảnh Thứ Bảy): chỉ hiển thị khi Điều phối CHƯA duyệt xe
                  if (!isApproved) ...[
                    _buildDailyInspectionStatusCard(context, state),
                    const SizedBox(height: 8),
                    // Danh sách 3 chức năng (Báo hỏng / Chạy lại, Báo nghỉ, Đổ dầu) 1 cột full width ngay dưới block Kiểm tra xe tuần
                    _buildDriverActionList(context, state),
                    const SizedBox(height: 12),
                  ] else if (hasBreakdownLock) ...[
                    Container(
                      margin: const EdgeInsets.symmetric(horizontal: 4),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Colors.red.shade50,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: Colors.red.shade300),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.lock_outline,
                            color: Colors.red.shade700,
                            size: 18,
                          ),
                          const SizedBox(width: 8),
                          const Expanded(
                            child: Text(
                              "Xe đang ở trạng thái Báo hỏng. Khi đã khắc phục xong, hãy bấm mục 'Chạy lại' bên dưới để đổi lại trạng thái xe.",
                              style: TextStyle(
                                color: Colors.red,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                  ],

                  // 2. Nghiệp vụ Đổ dầu, Mở Mã QR Cây dầu 1 lần & Nghiệm thu (hiển thị khi có đề xuất đang xử lý)
                  if (_activeFuelRequest != null) ...[
                    _buildFuelRequestAndQrCard(context, state),
                    const SizedBox(height: 12),
                  ],

                  // 3. Khi Điều phối đã duyệt 5 ảnh tuần mới hiển thị Lịch Trình Chuyến và danh sách chức năng bên dưới
                  if (isApproved) ...[
                    _buildActiveScheduleMilestonesCard(context, state, isLocked),
                    const SizedBox(height: 8),
                    _buildDriverActionList(context, state),
                  ],
                ],
              ),
            ),
          ),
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
        builder: (ctx) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
          title: const Text(
            'Trở lại hoạt động',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
          ),
          content: Text(
            approvedReturnVn.isNotEmpty && approvedReturnVn != '--/--/----'
                ? 'Xe $plate đang nghỉ (dự kiến làm lại $approvedReturnVn). Kích hoạt phương tiện trở lại hoạt động bình thường?'
                : 'Kích hoạt lại phương tiện $plate trở lại hoạt động bình thường?',
            style: const TextStyle(fontSize: 13.5),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Hủy'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.green.shade600,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Kích hoạt'),
            ),
          ],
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
      builder: (dialogCtx) => StatefulBuilder(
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
              borderRadius: BorderRadius.circular(4),
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.grey.shade400),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.calendar_today_outlined,
                      size: 18,
                      color: Colors.blue.shade800,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            label,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: Colors.grey.shade700,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _formatDateVn(value),
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.bold,
                              color: Colors.black87,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Icon(
                      Icons.edit_calendar_outlined,
                      size: 18,
                      color: Colors.blueGrey.shade600,
                    ),
                  ],
                ),
              ),
            );
          }

          return AlertDialog(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(4),
            ),
            title: Row(
              children: [
                Icon(
                  Icons.event_busy_outlined,
                  color: Colors.blue.shade800,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    existingPending != null
                        ? 'Yêu cầu Báo nghỉ (Đang chờ duyệt)'
                        : 'Gửi yêu cầu Báo nghỉ',
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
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
                      horizontal: 10,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.blue.shade50,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: Colors.blue.shade200),
                    ),
                    child: Text(
                      'Phương tiện: $plate • Trạng thái Báo nghỉ chỉ có hiệu lực sau khi Điều phối hoặc Quản lý đồng ý duyệt.',
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.blue.shade900,
                        height: 1.35,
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
            actions: [
              TextButton(
                onPressed: isSubmitting
                    ? null
                    : () => Navigator.pop(dialogCtx, null),
                child: const Text('Đóng'),
              ),
              if (pendingId != null)
                OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.red.shade700,
                    side: BorderSide(color: Colors.red.shade300),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(4),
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
                                backgroundColor: Colors.red.shade700,
                                content: Text(
                                  (res['message'] ?? 'Không thể hủy yêu cầu')
                                      .toString(),
                                ),
                              ),
                            );
                          }
                        },
                  child: const Text('Hủy yêu cầu'),
                ),
              ElevatedButton(
                key: const ValueKey('rest_submit_button'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.blue.shade800,
                  foregroundColor: Colors.white,
                  elevation: 0,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(4),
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
                              backgroundColor: Colors.red.shade700,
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
                          ? 'Cập nhật yêu cầu'
                          : 'Gửi yêu cầu Báo nghỉ'),
                ),
              ),
            ],
          );
        },
      ),
    );

    reasonCtrl.dispose();
    if (!mounted || actionResult == null) return;

    if (actionResult == 'submitted') {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.blue.shade800,
          content: Text(
            'Đã gửi yêu cầu Báo nghỉ (${_formatDateVn(startDate)} → ${_formatDateVn(returnDate)}). Đang chờ Điều phối / Quản lý duyệt.',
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
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        title: const Text(
          'Xác nhận Chạy lại',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
        ),
        content: Text(
          'Xác nhận phương tiện $plate đã khắc phục xong sự cố và chuyển lại trạng thái "Sẵn sàng hoạt động"?',
          style: const TextStyle(fontSize: 13.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Hủy'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.green.shade700,
              foregroundColor: Colors.white,
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text(
              'Chạy lại',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
        ],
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

  Widget _buildDriverActionList(BuildContext context, AppState state) {
    final activeStatus = (_activeFuelRequest?['status'] ?? '')
        .toString()
        .toLowerCase();
    final bool isBroken = _isBrokenDown || state.isVehicleLockedByBreakdown();

    final bool fuelApproved =
        activeStatus == 'approved' && _activeFuelRequest != null;
    final bool fuelPending =
        activeStatus == 'pending' && _activeFuelRequest != null;

    final String restStatus = (_activeRestRequest?['status'] ?? '')
        .toString()
        .toLowerCase();
    final bool restPending =
        !_isResting && restStatus == 'pending' && _activeRestRequest != null;
    final DateTime? approvedRestStartD = _activeRestRequest != null
        ? _parseIsoDateOnly(_activeRestRequest!['rest_start_date'])
        : null;
    final DateTime nowDate = DateTime.now();
    final DateTime todayDate =
        DateTime(nowDate.year, nowDate.month, nowDate.day);
    final bool restApprovedNotStarted = !_isResting &&
        restStatus == 'approved' &&
        approvedRestStartD != null &&
        approvedRestStartD.isAfter(todayDate);
    final String latestRestStatus = (_latestRestRequest?['status'] ?? '')
        .toString()
        .toLowerCase();
    final bool restRecentlyRejected =
        !_isResting && !restPending && latestRestStatus == 'rejected';
    final String activeRestStartVn = _activeRestRequest != null
        ? _formatIsoDateStringVn(_activeRestRequest!['rest_start_date'])
        : '';
    final String activeRestReturnVn = _activeRestRequest != null
        ? _formatIsoDateStringVn(_activeRestRequest!['return_work_date'])
        : '';
    final String rejectedNote =
        (_latestRestRequest?['review_note'] ?? '').toString().trim();

    String restSubtitle;
    if (_isResting) {
      restSubtitle = (activeRestStartVn.isNotEmpty &&
              activeRestStartVn != '--/--/----')
          ? 'Nghỉ $activeRestStartVn → làm lại $activeRestReturnVn • Bấm để trở lại hoạt động'
          : 'Xe đang tạm ngừng • Bấm để trở lại hoạt động';
    } else if (restPending) {
      restSubtitle =
          'Chờ duyệt: nghỉ $activeRestStartVn → làm lại $activeRestReturnVn • Bấm để xem/sửa';
    } else if (restApprovedNotStarted) {
      restSubtitle =
          'Đã duyệt nghỉ $activeRestStartVn → làm lại $activeRestReturnVn • Xe vẫn chạy bình thường đến $activeRestStartVn • Bấm để hủy';
    } else if (restRecentlyRejected) {
      restSubtitle = rejectedNote.isNotEmpty
          ? 'Yêu cầu trước bị từ chối ($rejectedNote) • Bấm để gửi lại'
          : 'Yêu cầu báo nghỉ trước bị từ chối • Bấm để gửi lại';
    } else {
      restSubtitle =
          'Chọn ngày nghỉ & ngày làm việc lại gửi Điều phối/Quản lý duyệt';
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. Đổ dầu (Đề xuất đổ dầu / Nghiệm thu sau đổ dầu) — đặt lên trên cùng
        _buildDriverActionListItem(
          key: const ValueKey('driver_action_fuel'),
          icon: Icons.local_gas_station,
          iconColor: Colors.orange.shade800,
          iconBgColor: Colors.orange.shade50,
          title: 'Đổ dầu',
          subtitle: fuelApproved
              ? 'Đã duyệt mã QR • Bấm để chụp ảnh nghiệm thu sau đổ dầu'
              : (fuelPending
                  ? 'Đã gửi đề xuất đổ dầu • Đang chờ điều phối duyệt'
                  : 'Gửi đề xuất cấp nhiên liệu và mở mã QR cây dầu'),
          titleColor: Colors.grey.shade900,
          subtitleColor: Colors.grey.shade600,
          backgroundColor: Colors.white,
          borderColor: fuelApproved
              ? Colors.green.shade400
              : (fuelPending ? Colors.blue.shade300 : Colors.orange.shade200),
          borderWidth: fuelApproved ? 1.3 : 1.0,
          statusBadgeText: fuelApproved
              ? 'Đã duyệt'
              : (fuelPending ? 'Chờ duyệt' : null),
          statusBadgeBgColor:
              fuelApproved ? Colors.green.shade50 : Colors.blue.shade50,
          statusBadgeBorderColor:
              fuelApproved ? Colors.green.shade400 : Colors.blue.shade300,
          statusBadgeTextColor:
              fuelApproved ? Colors.green.shade800 : Colors.blue.shade800,
          trailingColor: Colors.grey.shade500,
          onTap: () {
            if (fuelApproved) {
              _showCompleteFuelRequestDialog(
                _activeFuelRequest!,
                state,
              );
            } else {
              _showCreateFuelRequestDialog(
                state,
                existingRequest: fuelPending ? _activeFuelRequest : null,
              );
            }
          },
        ),
        const SizedBox(height: 8),
        // 2. Báo hỏng -> sau khi Báo hỏng xong sẽ đổi thành Chạy lại
        _buildDriverActionListItem(
          key: const ValueKey('driver_action_breakdown'),
          icon: isBroken
              ? Icons.play_arrow_rounded
              : Icons.report_problem_outlined,
          iconColor: isBroken ? Colors.white : Colors.red.shade700,
          iconBgColor: isBroken ? Colors.green.shade700 : Colors.red.shade50,
          title: isBroken ? 'Chạy lại' : 'Báo hỏng',
          subtitle: isBroken
              ? 'Xe đang báo hỏng • Bấm để chuyển lại trạng thái sẵn sàng'
              : 'Báo sự cố xe đột xuất kèm ảnh hiện trường',
          titleColor: isBroken ? Colors.green.shade900 : Colors.red.shade800,
          subtitleColor:
              isBroken ? Colors.green.shade800 : Colors.grey.shade600,
          backgroundColor: isBroken ? Colors.green.shade50 : Colors.white,
          borderColor: isBroken ? Colors.green.shade400 : Colors.red.shade200,
          borderWidth: isBroken ? 1.3 : 1.0,
          statusBadgeText: isBroken ? 'Đang báo hỏng' : null,
          statusBadgeBgColor: Colors.red.shade50,
          statusBadgeBorderColor: Colors.red.shade300,
          statusBadgeTextColor: Colors.red.shade800,
          trailingColor:
              isBroken ? Colors.green.shade700 : Colors.grey.shade500,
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
        ),
        const SizedBox(height: 8),
        // 3. Báo nghỉ / Chờ duyệt báo nghỉ / Đang nghỉ
        _buildDriverActionListItem(
          key: const ValueKey('driver_action_rest'),
          icon: _isResting
              ? Icons.play_circle_outline
              : (restPending
                  ? Icons.hourglass_top_rounded
                  : (restApprovedNotStarted
                      ? Icons.event_available_outlined
                      : Icons.nightlight_outlined)),
          iconColor: _isResting
              ? Colors.green.shade800
              : (restPending
                  ? Colors.blue.shade800
                  : Colors.blueGrey.shade700),
          iconBgColor: _isResting
              ? Colors.green.shade100
              : (restPending ? Colors.blue.shade100 : Colors.blueGrey.shade50),
          title: _isResting ? 'Đang nghỉ' : 'Báo nghỉ',
          subtitle: restSubtitle,
          titleColor: _isResting
              ? Colors.green.shade900
              : (restPending
                  ? Colors.blue.shade900
                  : Colors.blueGrey.shade900),
          subtitleColor: _isResting
              ? Colors.green.shade800
              : (restPending
                  ? Colors.blue.shade800
                  : (restRecentlyRejected
                      ? Colors.red.shade700
                      : Colors.grey.shade600)),
          backgroundColor: _isResting
              ? Colors.green.shade50
              : (restPending
                  ? Colors.blue.shade50.withValues(alpha: 0.5)
                  : Colors.white),
          borderColor: _isResting
              ? Colors.green.shade400
              : (restPending
                  ? Colors.blue.shade300
                  : (restRecentlyRejected
                      ? Colors.red.shade200
                      : Colors.grey.shade300)),
          borderWidth: (_isResting || restPending) ? 1.3 : 1.0,
          statusBadgeText: _isResting
              ? 'Đã duyệt nghỉ'
              : (restPending
                  ? 'Chờ duyệt'
                  : (restApprovedNotStarted
                      ? 'Đã duyệt'
                      : (restRecentlyRejected ? 'Từ chối' : null))),
          statusBadgeBgColor: _isResting
              ? Colors.white
              : (restPending ? Colors.blue.shade50 : Colors.red.shade50),
          statusBadgeBorderColor: _isResting
              ? Colors.green.shade400
              : (restPending ? Colors.blue.shade300 : Colors.red.shade300),
          statusBadgeTextColor: _isResting
              ? Colors.green.shade800
              : (restPending ? Colors.blue.shade800 : Colors.red.shade800),
          trailingColor: _isResting
              ? Colors.green.shade700
              : (restPending ? Colors.blue.shade700 : Colors.grey.shade500),
          onTap: _isSendingRest
              ? null
              : (restApprovedNotStarted
                  ? _cancelApprovedRestRequest
                  : _toggleVehicleRest),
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
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        title: const Text(
          'Hủy Báo nghỉ đã duyệt',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
        ),
        content: Text(
          'Xe $plate đã được duyệt nghỉ $startVn → làm lại $returnVn (chưa đến ngày nghỉ). Hủy yêu cầu này?',
          style: const TextStyle(fontSize: 13.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Giữ lại'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.red.shade700,
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Hủy Báo nghỉ'),
          ),
        ],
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
            'Đã hủy yêu cầu Báo nghỉ của xe $plate. Xe vẫn hoạt động bình thường.',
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

  Widget _buildDriverActionListItem({
    Key? key,
    required IconData icon,
    required Color iconColor,
    required Color iconBgColor,
    required String title,
    required String subtitle,
    required Color titleColor,
    required Color subtitleColor,
    required Color backgroundColor,
    required Color borderColor,
    double borderWidth = 1.0,
    String? statusBadgeText,
    Color? statusBadgeBgColor,
    Color? statusBadgeBorderColor,
    Color? statusBadgeTextColor,
    required Color trailingColor,
    required VoidCallback? onTap,
  }) {
    return Card(
      key: key,
      elevation: 0,
      margin: const EdgeInsets.symmetric(horizontal: 4, vertical: 0),
      color: backgroundColor,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(4),
        side: BorderSide(color: borderColor, width: borderWidth),
      ),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(4),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: iconBgColor,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Icon(icon, color: iconColor, size: 20),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 14,
                        color: titleColor,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: TextStyle(
                        fontSize: 12,
                        color: subtitleColor,
                        height: 1.3,
                      ),
                    ),
                  ],
                ),
              ),
              if (statusBadgeText != null) ...[
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: statusBadgeBgColor,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(
                      color: statusBadgeBorderColor ?? Colors.transparent,
                    ),
                  ),
                  child: Text(
                    statusBadgeText,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.bold,
                      color: statusBadgeTextColor,
                    ),
                  ),
                ),
              ],
              const SizedBox(width: 6),
              Icon(
                Icons.chevron_right,
                color: trailingColor,
                size: 20,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDailyInspectionStatusCard(BuildContext context, AppState state) {
    final bool completed = state.isInspectionCompleted;
    // Xe chỉ "Đủ điều kiện chạy" khi Điều phối viên đã bấm "Duyệt Nhận Chuyến"
    final bool approved = state.isApprovedByDispatcher;
    final bool hasBreakdownLock =
        _isBrokenDown || state.isVehicleLockedByBreakdown();

    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(4),
        side: BorderSide(color: Colors.grey.shade300, width: 1),
      ),
      color: Colors.white,
      child: Padding(
        padding: const EdgeInsets.all(14.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Row(
                    children: [
                      Icon(Icons.camera_alt_outlined, color: Colors.blue.shade800, size: 20),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: Text(
                          "Kiểm Tra Xe Tuần (5 Ảnh Thứ Bảy)",
                          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: approved
                        ? Colors.green.shade50
                        : (completed ? Colors.blue.shade50 : Colors.orange.shade50),
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(
                      color: approved
                          ? Colors.green.shade300
                          : (completed ? Colors.blue.shade300 : Colors.orange.shade300),
                    ),
                  ),
                  child: Text(
                    approved
                        ? "Đủ điều kiện chạy"
                        : (completed ? "Chờ Điều phối duyệt" : "Chưa chụp 5 ảnh tuần"),
                    style: TextStyle(
                      color: approved
                          ? Colors.green.shade800
                          : (completed ? Colors.blue.shade800 : Colors.orange.shade900),
                      fontWeight: FontWeight.bold,
                      fontSize: 11.5,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              approved
                  ? "• Đã hoàn tất 5 ảnh tuần này (chụp Thứ Bảy: gầm trước, gầm sau, hông trái, hông phải, táp lô)\n• Số ODO xác nhận: ${state.todayInspection?.confirmedKm.toStringAsFixed(0)} km\n• Điều phối đã Duyệt Nhận Chuyến: xe ĐỦ ĐIỀU KIỆN CHẠY đến hết Thứ Sáu tuần này"
                  : (completed
                      ? "• Đã gửi đủ 5 ảnh Thứ Bảy lên hệ thống, đang chờ Điều phối viên kiểm tra\n• Xe CHƯA đủ điều kiện chạy cho đến khi Điều phối bấm \"Duyệt Nhận Chuyến\""
                      : "Theo quy định tuần: 8 giờ Thứ Bảy hằng tuần, tài xế chụp đủ 5 ảnh gửi lên Điều phối kiểm tra. Chỉ khi Điều phối bấm \"Duyệt Nhận Chuyến\" xe mới đủ điều kiện chạy cả tuần (đến hết Thứ Sáu)."),
              style: TextStyle(fontSize: 12.5, color: completed ? Colors.black87 : Colors.grey.shade700, height: 1.4),
            ),
            if (hasBreakdownLock) ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: Colors.red.shade50,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.red.shade300),
                ),
                child: Row(
                  children: [
                    Icon(Icons.lock_outline, color: Colors.red.shade700, size: 18),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text(
                        "Xe đang ở trạng thái Báo hỏng. Khi đã khắc phục xong, hãy bấm mục 'Chạy lại' bên dưới để đổi lại trạng thái xe.",
                        style: TextStyle(color: Colors.red, fontSize: 12, fontWeight: FontWeight.w600),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              height: 44,
              child: ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: completed
                      ? Colors.blueGrey.shade700
                      : Colors.blue.shade800,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
                icon: const Icon(Icons.camera_alt, size: 18),
                label: Text(
                  completed ? "Chụp Lại 5 Ảnh Tuần" : "Chụp 5 ảnh tuần này",
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 13.5,
                  ),
                ),
                onPressed: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => const CameraInspectionScreen(),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildActiveScheduleMilestonesCard(
    BuildContext context,
    AppState state,
    bool isLocked,
  ) {
    final bool approved = state.isApprovedByDispatcher;
    final bool completedInspection = state.isInspectionCompleted;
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

    Future<void> captureStep(String slipType) async {
      final updated = await SlipCaptureScreen.show(
        context,
        slipType: slipType,
        orderId: trip?.orderId,
        orderCode: trip?.orderCode ?? '',
        vehiclePlate: state.selectedPlate,
        orderData: trip?.rawOrder ?? state.activeOrder,
      );
      if (updated != null && mounted) {
        await _loadDriverData(silent: true);
      }
    }

    String badgeText = "BƯỚC $completedSteps/4";
    if (!approved) {
      badgeText = completedInspection ? "CHỜ ĐIỀU PHỐI DUYỆT" : "CHỜ KIỂM TRA XE";
    } else if (!hasAssignedOrder) {
      badgeText = "CHỜ GẮN MÃ LỆNH";
    } else if (allStepsDone) {
      badgeText = "ĐÃ HOÀN THÀNH";
    }

    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(4),
        side: BorderSide(color: Colors.grey.shade300, width: 1),
      ),
      color: Colors.white,
      child: Padding(
        padding: const EdgeInsets.all(14.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Row(
                    children: [
                      Icon(
                        Icons.event_note_outlined,
                        color: Colors.blue.shade800,
                        size: 20,
                      ),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: Text(
                          "Lịch Trình Chuyến & Mốc Giờ",
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 14.5,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: allStepsDone
                        ? Colors.teal.shade50
                        : (hasAssignedOrder
                            ? Colors.blue.shade50
                            : Colors.grey.shade200),
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(
                      color: allStepsDone
                          ? Colors.teal.shade400
                          : (hasAssignedOrder
                              ? Colors.blue.shade300
                              : Colors.grey.shade400),
                    ),
                  ),
                  child: Text(
                    badgeText,
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.bold,
                      color: allStepsDone
                          ? Colors.teal.shade800
                          : (hasAssignedOrder
                              ? Colors.blue.shade800
                              : Colors.black54),
                    ),
                  ),
                ),
              ],
            ),
            const Divider(height: 20),
            if (!hasAssignedOrder)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.orange.shade50,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.orange.shade200),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.info_outline,
                      color: Colors.orange.shade800,
                      size: 18,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        !approved
                            ? "Xe ${state.selectedPlate} chưa được kiểm tra & Duyệt Nhận Chuyến nên chưa có Mã lệnh. Vui lòng chụp đủ 5 ảnh kiểm tra xe và chờ Điều phối viên bấm 'Duyệt Nhận Chuyến' để gắn đơn hàng."
                            : "Xe ${state.selectedPlate} đã được Duyệt Nhận Chuyến. Đang chờ Điều phối viên gắn đơn hàng (Mã lệnh) cho xe.",
                        style: TextStyle(
                          fontSize: 12.5,
                          color: Colors.orange.shade900,
                          height: 1.4,
                        ),
                      ),
                    ),
                  ],
                ),
              )
            else
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.blue.shade50.withValues(alpha: 0.5),
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.blue.shade100),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Expanded(
                          child: Text(
                            "Mã lệnh: ${trip.orderCode}",
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13.5,
                              color: Colors.blue.shade900,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          "Xe: ${state.selectedPlate}",
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 12.5,
                            color: Colors.black87,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      "Điểm giao hàng: ${trip.destinationName}",
                      style: const TextStyle(
                        fontSize: 12.5,
                        color: Colors.black87,
                      ),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 12),

            // Quy trình giao hàng 4 bước tuần tự: chỉ hiển thị nút bước hiện tại (full width),
            // xong bước nào ẩn nút bước đó và mở nút bước kế tiếp.
            if (!allStepsDone)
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
              )
            else
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.green.shade50,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.green.shade200),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.check_circle_outline,
                      size: 18,
                      color: Colors.green.shade700,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        "Đã hoàn thành đủ 4/4 bước (B1. Vào nhà máy • B2. Ra nhà máy • B3. Đến công trình • B4. Giao hàng xong). Đơn hàng đã chuyển sang trạng thái Hoàn thành.",
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.green.shade900,
                          height: 1.35,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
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

    return Material(
      key: ValueKey('driver_delivery_step_$stepNumber'),
      color: isDisabled ? Colors.grey.shade200 : Colors.blue.shade800,
      borderRadius: BorderRadius.circular(4),
      child: InkWell(
        onTap: isDisabled ? null : onTap,
        borderRadius: BorderRadius.circular(4),
        child: Container(
          width: double.infinity,
          constraints: const BoxConstraints(minHeight: 52),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          alignment: Alignment.center,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Icon(
                Icons.camera_alt_outlined,
                size: 20,
                color: isDisabled ? Colors.grey.shade500 : Colors.white,
              ),
              const SizedBox(width: 10),
              Flexible(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        height: 1.25,
                        fontWeight: FontWeight.bold,
                        color: isDisabled ? Colors.grey.shade600 : Colors.white,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      actionHint,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.2,
                        fontWeight: FontWeight.w500,
                        color: isDisabled
                            ? Colors.grey.shade500
                            : Colors.white.withValues(alpha: 0.92),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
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
    String titleLabel = 'Số Km Đồng hồ Taplo (ODO):',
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

  Widget _buildFuelRequestAndQrCard(BuildContext context, AppState state) {
    final activeReq = _activeFuelRequest;
    final latestReq = _latestFuelRequest;
    final String status = (activeReq?['status'] ?? '').toString().toLowerCase();
    final bool isPending = status == 'pending';
    final bool isApproved = status == 'approved';
    final bool qrVisible = activeReq?['qr_visible'] == true;
    final String qrUrl = _resolveFullImageUrl(
      (activeReq?['active_qr_image_url'] ?? '').toString(),
    );
    final String qrWarning = (activeReq?['qr_warning'] ??
            'Lưu ý: Mã QR này chỉ có hiệu lực sử dụng cho 01 lần vào cây dầu (theo 01 lần phê duyệt đề xuất).')
        .toString();

    String badgeText = 'SẴN SÀNG ĐỀ XUẤT';
    Color badgeBg = Colors.orange.shade50;
    Color badgeBorder = Colors.orange.shade300;
    Color badgeTextCol = Colors.orange.shade900;

    if (isPending) {
      badgeText = 'CHỜ ĐIỀU PHỐI DUYỆT';
      badgeBg = Colors.blue.shade50;
      badgeBorder = Colors.blue.shade300;
      badgeTextCol = Colors.blue.shade900;
    } else if (isApproved) {
      badgeText = 'ĐÃ DUYỆT - MỞ MÃ QR 1 LẦN';
      badgeBg = Colors.green.shade50;
      badgeBorder = Colors.green.shade400;
      badgeTextCol = Colors.green.shade900;
    }

    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(4),
        side: BorderSide(
          color: isApproved
              ? Colors.green.shade400
              : (isPending ? Colors.blue.shade300 : Colors.grey.shade300),
          width: isApproved ? 1.5 : 1,
        ),
      ),
      color: Colors.white,
      child: Padding(
        padding: const EdgeInsets.all(14.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Row(
                    children: [
                      Icon(
                        Icons.local_gas_station,
                        color: Colors.orange.shade800,
                        size: 20,
                      ),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: Text(
                          'Nghiệp Vụ Đổ Dầu & Mã QR Cây Dầu',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 14,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: badgeBg,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: badgeBorder),
                  ),
                  child: Text(
                    badgeText,
                    style: TextStyle(
                      color: badgeTextCol,
                      fontWeight: FontWeight.bold,
                      fontSize: 10.5,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),

            // TRƯỜNG HỢP 1: CHƯA CÓ ĐỀ XUẤT ĐANG MỞ (Tạo mới đề xuất đổ dầu)
            if (activeReq == null) ...[
              Text(
                'Khi cần ghé cây dầu: Bấm "Đề xuất đổ dầu" và bắt buộc chụp ảnh Đồng hồ taplo để gửi Điều phối viên duyệt mở Mã QR Cây dầu theo xe.',
                style: TextStyle(
                  fontSize: 12.5,
                  color: Colors.grey.shade700,
                  height: 1.4,
                ),
              ),
              if (latestReq != null &&
                  (latestReq['status'] ?? '').toString() == 'completed') ...[
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Colors.green.shade50,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: Colors.green.shade200),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.verified_outlined,
                        color: Colors.green.shade700,
                        size: 18,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Đã hoàn tất nghiệm thu lượt đổ dầu gần nhất tại ${latestReq['resolved_gas_station_name'] ?? latestReq['gas_station_name'] ?? 'cây dầu'} (Đã chụp đủ Taplo + Phiếu nhận dầu, Mã QR đã tự động ẩn).',
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.green.shade900,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ] else if (latestReq != null &&
                  (latestReq['status'] ?? '').toString() == 'rejected') ...[
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Colors.red.shade50,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: Colors.red.shade200),
                  ),
                  child: Text(
                    'Đề xuất đổ dầu gần nhất bị từ chối${(latestReq['approved_note'] ?? '').toString().isNotEmpty ? ': ${latestReq['approved_note']}' : '.'}',
                    style: TextStyle(
                      fontSize: 12,
                      color: Colors.red.shade800,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                height: 42,
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.orange.shade800,
                    foregroundColor: Colors.white,
                    elevation: 0,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                  icon: const Icon(Icons.local_gas_station, size: 18),
                  label: const Text(
                    'Đề xuất đổ dầu (Chụp Đồng hồ Taplo)',
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 13.5,
                    ),
                  ),
                  onPressed: () => _showCreateFuelRequestDialog(state),
                ),
              ),
            ],

            // TRƯỜNG HỢP 2: ĐANG CHỜ ĐIỀU PHỐI VIÊN BẤM DUYỆT (status == 'pending')
            if (isPending && activeReq != null) ...[
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.blue.shade50,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.blue.shade200),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.hourglass_top_rounded,
                          color: Colors.blue.shade800,
                          size: 18,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Đã gửi đề xuất đổ dầu cho xe ${activeReq['plate_number']} • Đang chờ Điều phối bấm Duyệt (OK)',
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                              color: Colors.blue.shade900,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '• Cây dầu đăng ký: ${activeReq['resolved_gas_station_name'] ?? activeReq['gas_station_name'] ?? 'Theo phân bổ Điều phối'}\n'
                      '• Chỉ số Km Taplo lúc đề xuất: ${activeReq['before_odo_km'] ?? '--'} km\n'
                      '• Tài xế chỉ được phép ghé cây dầu sau khi Điều phối viên bấm Duyệt (OK) và hệ thống mở Mã QR.',
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.blue.shade900,
                        height: 1.4,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: SizedBox(
                      height: 36,
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: Colors.blue.shade800,
                          side: BorderSide(color: Colors.blue.shade300),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                        icon: const Icon(Icons.refresh, size: 16),
                        label: const Text(
                          'Kiểm tra trạng thái duyệt',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        onPressed: () => _loadDriverData(silent: false),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    height: 36,
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.orange.shade800,
                        side: BorderSide(color: Colors.orange.shade300),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                      icon: const Icon(Icons.camera_alt_outlined, size: 16),
                      label: const Text(
                        'Chụp lại Taplo',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      onPressed: () => _showCreateFuelRequestDialog(
                        state,
                        existingRequest: activeReq,
                      ),
                    ),
                  ),
                ],
              ),
            ],

            // TRƯỜNG HỢP 3: ĐIỀU PHỐI ĐÃ DUYỆT -> MỞ MÃ QR 1 LẦN & CHỜ CHỤP 2 ẢNH NGHIỆM THU ĐÓNG QR
            if (isApproved && activeReq != null) ...[
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.green.shade50,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.green.shade300),
                ),
                child: Column(
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.qr_code_scanner,
                          color: Colors.green.shade800,
                          size: 20,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Điều phối đã duyệt (${activeReq['approved_by_name'] ?? 'Điều phối'}) • Mở Mã QR Cây dầu: ${activeReq['resolved_gas_station_name'] ?? activeReq['gas_station_name'] ?? ''}',
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                              color: Colors.green.shade900,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    if (qrVisible && qrUrl.isNotEmpty)
                      InkWell(
                        borderRadius: BorderRadius.circular(4),
                        onTap: () => _showFullScreenFuelQrDialog(
                          qrUrl: qrUrl,
                          plateNumber: (activeReq['plate_number'] ?? '').toString(),
                          stationName:
                              (activeReq['resolved_gas_station_name'] ??
                                      activeReq['gas_station_name'] ??
                                      'Cây dầu')
                                  .toString(),
                          warningText: qrWarning,
                        ),
                        child: Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(
                              color: Colors.indigo.shade300,
                              width: 1.5,
                            ),
                          ),
                          child: Column(
                            children: [
                              SizedBox(
                                width: 220,
                                height: 220,
                                child: Image.network(
                                  qrUrl,
                                  fit: BoxFit.contain,
                                  errorBuilder: (_, __, ___) => Center(
                                    child: Icon(
                                      Icons.qr_code_2,
                                      size: 72,
                                      color: Colors.indigo.shade400,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                'Xe ${activeReq['plate_number']} • Bấm vào ảnh QR để phóng to cho nhân viên cây dầu quét',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: Colors.indigo.shade800,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    const SizedBox(height: 10),
                    // Hộp cảnh báo hiệu lực 1 lần bắt buộc theo Yêu cầu 02
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.amber.shade100,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: Colors.amber.shade600),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            Icons.warning_amber_rounded,
                            color: Colors.red.shade800,
                            size: 18,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              qrWarning,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                                color: Colors.red.shade900,
                                height: 1.35,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              // Giai đoạn 3: Chụp 2 ảnh sau khi đổ dầu xong để đóng lượt đổ và tự động ẩn Mã QR
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: const Color(0xFFF8FAFC),
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.teal.shade300),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Bước nghiệm thu sau khi đổ dầu xong (Đóng lượt đổ & Ẩn Mã QR):',
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 13,
                        color: Colors.teal.shade900,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Bắt buộc chụp đủ 02 ảnh: (1) Ảnh Đồng hồ taplo sau khi đổ và (2) Ảnh Phiếu nhận dầu. Ngay sau khi gửi, Mã QR Cây dầu sẽ tự động ẩn.',
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.grey.shade700,
                        height: 1.35,
                      ),
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      height: 42,
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.teal.shade700,
                          foregroundColor: Colors.white,
                          elevation: 0,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                        icon: const Icon(Icons.task_alt, size: 18),
                        label: const Text(
                          'Chụp Taplo + Phiếu nhận dầu (Đóng lượt đổ & Ẩn QR)',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                          ),
                        ),
                        onPressed: () =>
                            _showCompleteFuelRequestDialog(activeReq, state),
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

  void _showFullScreenFuelQrDialog({
    required String qrUrl,
    required String plateNumber,
    required String stationName,
    required String warningText,
  }) {
    showDialog(
      context: context,
      builder: (ctx) {
        final Size screenSize = MediaQuery.of(ctx).size;
        final double targetWidth = math.min(560.0, screenSize.width * 0.94);
        return Dialog(
          backgroundColor: Colors.white,
          surfaceTintColor: Colors.white,
          constraints: BoxConstraints(
            minWidth: 300,
            maxWidth: targetWidth,
          ),
          insetPadding: const EdgeInsets.all(16),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Icon(Icons.qr_code_2, color: Colors.indigo.shade800, size: 22),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Mã QR Cây dầu - Xe $plateNumber ($stationName)',
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 15,
                        ),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, size: 20),
                      onPressed: () => Navigator.pop(ctx),
                    ),
                  ],
                ),
                const Divider(height: 16),
                SizedBox(
                  width: 300,
                  height: 300,
                  child: InteractiveViewer(
                    minScale: 0.8,
                    maxScale: 4.0,
                    child: Image.network(qrUrl, fit: BoxFit.contain),
                  ),
                ),
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Colors.amber.shade100,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: Colors.amber.shade600),
                  ),
                  child: Text(
                    warningText,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                      color: Colors.red.shade900,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  height: 36,
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.blue.shade800,
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                    onPressed: () => Navigator.pop(ctx),
                    child: const Text('Đóng'),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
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
          content: Text('Vui lòng chọn phương tiện trước khi tạo đề xuất đổ dầu.'),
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
      builder: (ctx) => StatefulBuilder(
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
            backgroundColor: Colors.white,
            surfaceTintColor: Colors.white,
            constraints: BoxConstraints(
              minWidth: 310,
              maxWidth: targetWidth,
            ),
            insetPadding: const EdgeInsets.all(16),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(4),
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
                        child: Text(
                          'Đề xuất đổ dầu - Xe $plate',
                          style: const TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close, size: 20),
                        onPressed: isSubmitting ? null : () => Navigator.pop(ctx),
                      ),
                    ],
                  ),
                  const Divider(height: 20),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.orange.shade50,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: Colors.orange.shade200),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          Icons.info_outline,
                          size: 16,
                          color: Colors.orange.shade800,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Bắt buộc chụp ảnh Đồng hồ taplo trước khi gửi đề xuất',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: Colors.orange.shade900,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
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
                          height: 38,
                          child: ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: Colors.blue.shade800,
                              foregroundColor: Colors.white,
                              elevation: 0,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                            icon: isUploadingPhoto
                                ? const SizedBox(
                                    width: 14,
                                    height: 14,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: Colors.white,
                                    ),
                                  )
                                : const Icon(Icons.camera_alt, size: 16),
                            label: Text(
                              isUploadingPhoto
                                  ? 'Đang tải ảnh...'
                                  : (taploPhotoUrl.isEmpty
                                      ? 'Chụp Taplo'
                                      : 'Chụp lại Taplo'),
                              style: const TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.bold,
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
                      titleLabel: 'Số Km Đồng hồ Taplo (ODO):',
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
                      labelText: 'Số km đồng hồ Taplo hiện tại (ODO) *',
                      hintText: 'Nhập số km hiển thị trên đồng hồ',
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
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      SizedBox(
                        height: 36,
                        child: OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          onPressed: isSubmitting
                              ? null
                              : () => Navigator.pop(ctx),
                          child: const Text('Hủy'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        height: 36,
                        child: ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.orange.shade800,
                            foregroundColor: Colors.white,
                            elevation: 0,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(4),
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
                                          'Đã gửi Đề xuất đổ dầu kèm ảnh Đồng hồ taplo cho Điều phối duyệt!',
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

    final afterOdoCtrl = TextEditingController();
    final litersCtrl = TextEditingController();
    final noteCtrl = TextEditingController();
    bool userEditedAfterOdo = false;
    String afterTaploUrl = '';
    String receiptPhotoUrl = '';
    double? aiAfterOdoKm;
    double? aiConfidence;
    String aiRawText = '';
    String aiSummary = '';
    String aiAnomalyNote = '';
    String aiErrorText = '';
    bool isUploadingTaplo = false;
    bool isScanningAi = false;
    bool isUploadingReceipt = false;
    bool isSubmitting = false;
    String errorText = '';

    double? parseAfterOdoInput() {
      final cleaned = afterOdoCtrl.text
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
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final Size screenSize = MediaQuery.of(ctx).size;
          final double targetWidth = math.min(620.0, screenSize.width * 0.95);
          final previewAfterTaploUrl = _resolveFullImageUrl(afterTaploUrl);

          Future<void> runAiAfterTaploOcr(String urlToScan) async {
            if (urlToScan.trim().isEmpty) return;
            if (!ctx.mounted) return;
            setDialogState(() {
              isScanningAi = true;
              aiAfterOdoKm = null;
              aiErrorText = '';
              errorText = '';
            });
            final res = await AdminService.ocrTaploPhoto(
              plateNumber: plate,
              photoUrl: urlToScan,
              contextLabel: 'nghiệm thu sau khi đổ dầu',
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
                aiAfterOdoKm = readable ? parsedOdo : null;
                aiConfidence = parsedConf;
                aiRawText = '${res['raw_text'] ?? ''}'.trim();
                aiSummary = '${res['summary'] ?? ''}'.trim();
                aiAnomalyNote = '${res['anomaly_note'] ?? ''}'.trim();
                if (readable &&
                    (!userEditedAfterOdo || afterOdoCtrl.text.trim().isEmpty)) {
                  afterOdoCtrl.text = parsedOdo.round().toString();
                }
                aiErrorText = readable
                    ? ''
                    : 'Chưa đọc được số km từ ảnh. Bạn có thể tự nhập số km bên dưới hoặc chụp lại.';
              });
            } else {
              setDialogState(() {
                isScanningAi = false;
                aiAfterOdoKm = null;
                aiErrorText =
                    'Chưa đọc được số km từ ảnh. Bạn có thể tự nhập số km bên dưới.';
              });
            }
          }

          Future<void> pickPhoto({required bool isTaplo}) async {
            setDialogState(() {
              if (isTaplo) {
                isUploadingTaplo = true;
              } else {
                isUploadingReceipt = true;
              }
              errorText = '';
            });
            final uploaded = await _captureFuelPhotoFromCamera();
            if (!ctx.mounted) return;
            if (isTaplo) {
              if (uploaded != null && uploaded.isNotEmpty) {
                setDialogState(() {
                  isUploadingTaplo = false;
                  afterTaploUrl = uploaded;
                  aiAfterOdoKm = null;
                  userEditedAfterOdo = false;
                  aiRawText = '';
                  aiSummary = '';
                  aiAnomalyNote = '';
                  aiErrorText = '';
                });
                await runAiAfterTaploOcr(uploaded);
              } else {
                setDialogState(() {
                  isUploadingTaplo = false;
                  errorText =
                      'Chưa chụp được ảnh Đồng hồ taplo bằng Camera. Vui lòng thử lại.';
                });
              }
            } else {
              setDialogState(() {
                isUploadingReceipt = false;
                if (uploaded != null && uploaded.isNotEmpty) {
                  receiptPhotoUrl = uploaded;
                }
              });
            }
          }

          final double? effectiveAfterOdo =
              parseAfterOdoInput() ?? aiAfterOdoKm;
          final bool canCompleteFuel =
              !isSubmitting &&
              !isUploadingTaplo &&
              !isUploadingReceipt &&
              afterTaploUrl.isNotEmpty &&
              effectiveAfterOdo != null &&
              effectiveAfterOdo > 0 &&
              receiptPhotoUrl.isNotEmpty;

          return Dialog(
            backgroundColor: Colors.white,
            surfaceTintColor: Colors.white,
            constraints: BoxConstraints(
              minWidth: 310,
              maxWidth: targetWidth,
            ),
            insetPadding: const EdgeInsets.all(16),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(4),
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
                              'Nghiệm thu sau khi đổ dầu - Xe $plate',
                              style: const TextStyle(
                                fontSize: 15.5,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            Text(
                              'Chụp đủ 02 ảnh (Đồng hồ taplo + Phiếu nhận dầu) để đóng lượt đổ và ẩn Mã QR',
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
                  const Divider(height: 20),
                  // Ảnh 1: Đồng hồ taplo sau khi đổ (bắt buộc AI OCR)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: Colors.grey.shade50,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(
                        color: (afterTaploUrl.isNotEmpty &&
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
                              (afterTaploUrl.isNotEmpty &&
                                      effectiveAfterOdo != null &&
                                      effectiveAfterOdo > 0)
                                  ? Icons.check_circle
                                  : Icons.speed_outlined,
                              color: (afterTaploUrl.isNotEmpty &&
                                      effectiveAfterOdo != null &&
                                      effectiveAfterOdo > 0)
                                  ? Colors.green.shade700
                                  : Colors.orange.shade800,
                              size: 20,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                afterTaploUrl.isNotEmpty
                                    ? '1. Đã chụp Ảnh Đồng hồ Taplo (sau khi đổ)'
                                    : '1. Ảnh Đồng hồ Taplo sau khi đổ (* Bắt buộc)',
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 12.5,
                                ),
                              ),
                            ),
                            SizedBox(
                              height: 32,
                              child: OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                ),
                                icon: isUploadingTaplo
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
                                  afterTaploUrl.isEmpty
                                      ? 'Chụp Taplo'
                                      : 'Chụp lại',
                                  style: const TextStyle(fontSize: 12),
                                ),
                                onPressed: (isUploadingTaplo || isScanningAi)
                                    ? null
                                    : () => pickPhoto(isTaplo: true),
                              ),
                            ),
                          ],
                        ),
                        if (afterTaploUrl.isNotEmpty) ...[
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
                                errorBuilder: (_, __, ___) => const Center(
                                  child: Icon(Icons.image_outlined, size: 32),
                                ),
                              ),
                            ),
                          ),
                        ],
                        if (isScanningAi ||
                            afterTaploUrl.isNotEmpty ||
                            aiAfterOdoKm != null) ...[
                          const SizedBox(height: 8),
                          _buildAiTaploOcrStatusBox(
                            photoUrl: afterTaploUrl,
                            isScanning: isScanningAi,
                            aiOdoKm: aiAfterOdoKm,
                            aiConfidence: aiConfidence,
                            aiRawText: aiRawText,
                            aiSummary: aiSummary,
                            aiAnomalyNote: aiAnomalyNote,
                            aiErrorText: aiErrorText,
                            onRetryAi: () => runAiAfterTaploOcr(afterTaploUrl),
                            titleLabel: 'Số Km Taplo sau khi đổ:',
                          ),
                        ],
                        const SizedBox(height: 8),
                        TextField(
                          controller: afterOdoCtrl,
                          keyboardType: TextInputType.number,
                          onChanged: (_) {
                            setDialogState(() {
                              userEditedAfterOdo = true;
                            });
                          },
                          decoration: InputDecoration(
                            labelText: 'Số km đồng hồ Taplo sau khi đổ (ODO) *',
                            hintText: 'Nhập số km hiển thị trên đồng hồ',
                            prefixIcon: const Icon(
                              Icons.speed_outlined,
                              size: 18,
                            ),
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
                  // Ảnh 2: Phiếu nhận dầu
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: Colors.grey.shade50,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(
                        color: receiptPhotoUrl.isNotEmpty
                            ? Colors.green.shade400
                            : Colors.grey.shade300,
                      ),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          receiptPhotoUrl.isNotEmpty
                              ? Icons.check_circle
                              : Icons.receipt_long_outlined,
                          color: receiptPhotoUrl.isNotEmpty
                              ? Colors.green.shade700
                              : Colors.orange.shade800,
                          size: 20,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            receiptPhotoUrl.isNotEmpty
                                ? '2. Đã chụp Ảnh Phiếu nhận dầu (Phiếu đổ dầu)'
                                : '2. Ảnh Phiếu nhận dầu / Phiếu đổ dầu (* Bắt buộc)',
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 12.5,
                            ),
                          ),
                        ),
                        SizedBox(
                          height: 32,
                          child: OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                            icon: isUploadingReceipt
                                ? const SizedBox(
                                    width: 13,
                                    height: 13,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(Icons.camera_alt_outlined, size: 15),
                            label: Text(
                              receiptPhotoUrl.isEmpty
                                  ? 'Chụp Phiếu dầu'
                                  : 'Chụp lại',
                              style: const TextStyle(fontSize: 12),
                            ),
                            onPressed: isUploadingReceipt
                                ? null
                                : () => pickPhoto(isTaplo: false),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: litersCtrl,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    decoration: InputDecoration(
                      labelText: 'Số lít dầu nhận (Tùy chọn)',
                      prefixIcon: const Icon(
                        Icons.local_gas_station,
                        size: 18,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: noteCtrl,
                    decoration: InputDecoration(
                      labelText: 'Ghi chú nghiệm thu (Tùy chọn)',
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
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      SizedBox(
                        height: 36,
                        child: OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          onPressed: isSubmitting
                              ? null
                              : () => Navigator.pop(ctx),
                          child: const Text('Hủy'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        height: 36,
                        child: ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.teal.shade700,
                            foregroundColor: Colors.white,
                            elevation: 0,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(4),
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
                              : const Icon(Icons.check_circle_outline, size: 16),
                          label: Text(
                            isSubmitting
                                ? 'Đang gửi...'
                                : 'Hoàn tất đổ dầu & Ẩn Mã QR',
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 12.5,
                            ),
                          ),
                          onPressed: !canCompleteFuel
                              ? null
                              : () async {
                                  final double? submitAfterOdo =
                                      parseAfterOdoInput() ?? aiAfterOdoKm;
                                  if (afterTaploUrl.isEmpty ||
                                      submitAfterOdo == null ||
                                      submitAfterOdo <= 0 ||
                                      receiptPhotoUrl.isEmpty) {
                                    setDialogState(() {
                                      errorText =
                                          'Bắt buộc chụp đủ 02 ảnh (Đồng hồ taplo + Phiếu nhận dầu) và nhập số km ODO sau khi đổ hợp lệ!';
                                    });
                                    return;
                                  }
                                  setDialogState(() {
                                    isSubmitting = true;
                                    errorText = '';
                                  });
                                  final gps =
                                      state.currentGpsStatus ??
                                      state.allFleetVehiclesStatus[state
                                          .selectedPlate];
                                  final res =
                                      await AdminService.completeFuelRequest(
                                        reqId,
                                        afterTaploPhotoUrl: afterTaploUrl,
                                        fuelReceiptPhotoUrl: receiptPhotoUrl,
                                        afterOdoKm: submitAfterOdo,
                                        litersFilled: double.tryParse(
                                          litersCtrl.text
                                              .trim()
                                              .replaceAll(',', '.'),
                                        ),
                                        note: noteCtrl.text.trim(),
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
                                          'Đã nghiệm thu hoàn tất lượt đổ dầu! Mã QR Cây dầu đã tự động ẩn.',
                                        ),
                                      ),
                                    );
                                  } else {
                                    setDialogState(() {
                                      isSubmitting = false;
                                      errorText = (res['message'] ??
                                              'Không thể gửi nghiệm thu')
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
    );
    afterOdoCtrl.dispose();
    litersCtrl.dispose();
    noteCtrl.dispose();
  }
}
