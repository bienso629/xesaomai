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
      if (selected.trim().isNotEmpty) {
        final fuelInfo = await AdminService.fetchActiveFuelRequest(selected);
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
      }
      if (!mounted) return;

      setState(() {
        _gasStations = allGasStations;
        _activeFuelRequest = activeFuelReq;
        _latestFuelRequest = latestFuelReq;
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
      bottomNavigationBar: _buildDriverActionFooter(context, state),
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
            padding: const EdgeInsets.all(12.0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // 1. Mục Kiểm tra xe đầu ngày (5 ảnh): chỉ hiển thị khi Điều phối CHƯA duyệt xe
                if (!isApproved) ...[
                  _buildDailyInspectionStatusCard(context, state),
                  const SizedBox(height: 12),
                ] else if (hasBreakdownLock) ...[
                  Container(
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
                            "Xe đang ở trạng thái Báo hỏng. Khi đã khắc phục xong, hãy bấm nút 'Chạy lại' ở thanh dưới cùng để đổi lại trạng thái xe.",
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

                // 3. Khi Điều phối đã duyệt 5 ảnh đầu ngày mới hiển thị Lịch Trình Chuyến
                if (isApproved) ...[
                  _buildActiveScheduleMilestonesCard(context, state, isLocked),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _toggleVehicleRest() async {
    final String plate = context.read<AppState>().selectedPlate;
    if (plate.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Chưa chọn phương tiện'),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }
    final bool goingRest = !_isResting;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        title: Text(
          goingRest ? 'Xác nhận Báo nghỉ' : 'Trở lại hoạt động',
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
        ),
        content: Text(
          goingRest
              ? 'Chuyển phương tiện $plate sang trạng thái "Tạm ngừng hoạt động"?'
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
              backgroundColor: goingRest
                  ? Colors.red.shade700
                  : Colors.green.shade600,
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(goingRest ? 'Báo nghỉ' : 'Kích hoạt'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _isSendingRest = true);
    final res = await AdminService.updateVehicle(plate, {
      'status': goingRest ? 'inactive' : 'ready',
    });
    if (!mounted) return;
    setState(() => _isSendingRest = false);

    if (res['success'] == true) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            goingRest
                ? 'Đã chuyển $plate sang "Tạm ngừng hoạt động"'
                : 'Đã kích hoạt lại $plate trở lại hoạt động',
          ),
          backgroundColor: goingRest
              ? Colors.red.shade700
              : Colors.green.shade600,
        ),
      );
      setState(() => _isResting = goingRest);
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

  Widget _buildDriverActionFooter(BuildContext context, AppState state) {
    final activeStatus = (_activeFuelRequest?['status'] ?? '')
        .toString()
        .toLowerCase();
    final bool isBroken = _isBrokenDown || state.isVehicleLockedByBreakdown();

    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border(
          top: BorderSide(color: Colors.grey.shade300, width: 1),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.05),
            blurRadius: 6,
            offset: const Offset(0, -2),
          ),
        ],
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Row(
            children: [
              // 1. Nút Báo hỏng -> sau khi Báo hỏng xong sẽ đổi thành nút Chạy lại
              Expanded(
                child: SizedBox(
                  height: 40,
                  child: isBroken
                      ? ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.green.shade700,
                            foregroundColor: Colors.white,
                            elevation: 0,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(4),
                            ),
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          onPressed: _isUpdatingBreakdown
                              ? null
                              : _resumeVehicleFromBreakdown,
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: const [
                                Icon(Icons.play_arrow_rounded, size: 18),
                                SizedBox(width: 4),
                                Text(
                                  'Chạy lại',
                                  style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 12.5,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        )
                      : OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            foregroundColor: Colors.red.shade700,
                            backgroundColor: Colors.red.shade50,
                            side: BorderSide(color: Colors.red.shade400),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(4),
                            ),
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          onPressed: _isUpdatingBreakdown
                              ? null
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
                                },
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: const [
                                Icon(Icons.report_problem_outlined, size: 16),
                                SizedBox(width: 4),
                                Text(
                                  'Báo hỏng',
                                  style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 12.5,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                ),
              ),
              const SizedBox(width: 8),
              // 2. Nút Báo nghỉ
              Expanded(
                child: SizedBox(
                  height: 40,
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: _isResting
                          ? Colors.green.shade800
                          : Colors.blueGrey.shade800,
                      backgroundColor: _isResting
                          ? Colors.green.shade50
                          : Colors.blueGrey.shade50,
                      side: BorderSide(
                        color: _isResting
                            ? Colors.green.shade400
                            : Colors.blueGrey.shade300,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(4),
                      ),
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: _isSendingRest ? null : _toggleVehicleRest,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            _isResting
                                ? Icons.play_circle_outline
                                : Icons.nightlight_outlined,
                            size: 16,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            _isResting ? 'Đang nghỉ' : 'Báo nghỉ',
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 12.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              // 3. Nút Đề xuất đổ dầu
              Expanded(
                child: SizedBox(
                  height: 40,
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.orange.shade800,
                      foregroundColor: Colors.white,
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(4),
                      ),
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () {
                      if (activeStatus == 'approved' &&
                          _activeFuelRequest != null) {
                        _showCompleteFuelRequestDialog(
                          _activeFuelRequest!,
                          state,
                        );
                      } else {
                        _showCreateFuelRequestDialog(
                          state,
                          existingRequest: activeStatus == 'pending'
                              ? _activeFuelRequest
                              : null,
                        );
                      }
                    },
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: const [
                          Icon(Icons.local_gas_station, size: 16),
                          SizedBox(width: 4),
                          Text(
                            'Đề xuất đổ dầu',
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 12.5,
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
                          "Kiểm Tra Xe Đầu Ngày (5 Ảnh Bắt Buộc)",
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
                        : (completed ? "Chờ Điều phối duyệt" : "Chưa chụp 5 ảnh"),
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
                  ? "• Đã hoàn tất 5 ảnh (gầm trước, gầm sau, hông trái, hông phải, táp lô)\n• Số ODO xác nhận: ${state.todayInspection?.confirmedKm.toStringAsFixed(0)} km\n• Điều phối đã Duyệt Nhận Chuyến: xe ĐỦ ĐIỀU KIỆN CHẠY"
                  : (completed
                      ? "• Đã gửi đủ 5 ảnh lên hệ thống, đang chờ Điều phối viên kiểm tra\n• Xe CHƯA đủ điều kiện chạy cho đến khi Điều phối bấm \"Duyệt Nhận Chuyến\""
                      : "Theo quy định: Tài xế chụp đủ 5 ảnh gửi lên Điều phối kiểm tra. Chỉ khi Điều phối bấm \"Duyệt Nhận Chuyến\" xe mới đủ điều kiện chạy."),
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
                        "Xe đang ở trạng thái Báo hỏng. Khi đã khắc phục xong, hãy bấm nút 'Chạy lại' ở thanh dưới cùng để đổi lại trạng thái xe.",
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
                  completed ? "Chụp Lại 5 Ảnh" : "Chụp 5 ảnh ngay",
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
        (trip?.weighSlipPhotoUrl ?? '').trim().isNotEmpty;
    final bool step2Done =
        (trip?.arrivalPhotoUrl ?? '').trim().isNotEmpty;
    final bool step3Done =
        (trip?.deliverySlipPhotoUrl ?? '').trim().isNotEmpty;
    final int completedSteps =
        (step1Done ? 1 : 0) + (step2Done ? 1 : 0) + (step3Done ? 1 : 0);
    final bool allStepsDone = step1Done && step2Done && step3Done;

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

    String badgeText = "BƯỚC $completedSteps/3";
    if (!approved) {
      badgeText = completedInspection ? "CHỜ ĐIỀU PHỐI DUYỆT" : "CHỜ KIỂM TRA XE";
    } else if (!hasAssignedOrder) {
      badgeText = "CHỜ GẮN MÃ LỆNH";
    } else if (allStepsDone) {
      badgeText = "CHỜ XÁC NHẬN";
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

            // 3 Step hành động (hoàn thành bước nào ẩn bước đó đi)
            if (!allStepsDone)
              _buildThreeStepProgressBar(
                step1Done: step1Done,
                step2Done: step2Done,
                step3Done: step3Done,
                isDisabled: stepDisabled,
                onTapStep1: () => captureStep('weigh'),
                onTapStep2: () => captureStep('arrival'),
                onTapStep3: () => captureStep('delivery'),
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
                        "Đã hoàn thành đủ 3/3 bước (Phiếu cân • Đến giao • Phiếu giao). Đang chờ Điều phối xác nhận hoàn thành chuyến.",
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

  Widget _buildThreeStepProgressBar({
    required bool step1Done,
    required bool step2Done,
    required bool step3Done,
    required bool isDisabled,
    required VoidCallback onTapStep1,
    required VoidCallback onTapStep2,
    required VoidCallback onTapStep3,
  }) {
    final List<Map<String, dynamic>> remainingSteps = [
      if (!step1Done)
        {
          'number': 1,
          'label': 'Phiếu cân',
          'onTap': onTapStep1,
        },
      if (!step2Done)
        {
          'number': 2,
          'label': 'Đến giao',
          'onTap': onTapStep2,
        },
      if (!step3Done)
        {
          'number': 3,
          'label': 'Phiếu giao',
          'onTap': onTapStep3,
        },
    ];

    if (remainingSteps.isEmpty) return const SizedBox.shrink();
    final int activeNumber = remainingSteps.first['number'] as int;

    Widget buildStepNode(Map<String, dynamic> step) {
      final int number = step['number'] as int;
      final String label = step['label'] as String;
      final VoidCallback onTap = step['onTap'] as VoidCallback;
      final bool isCurrent = activeNumber == number && !isDisabled;

      final Color cardBg = isDisabled
          ? Colors.grey.shade100
          : (isCurrent ? Colors.blue.shade50 : Colors.white);
      final Color borderCol = isDisabled
          ? Colors.grey.shade300
          : (isCurrent ? Colors.blue.shade600 : Colors.grey.shade300);
      final Color badgeBg = isDisabled
          ? Colors.grey.shade300
          : (isCurrent ? Colors.blue.shade800 : Colors.blueGrey.shade100);
      final Color badgeFg = isDisabled
          ? Colors.grey.shade600
          : (isCurrent ? Colors.white : Colors.blueGrey.shade800);
      final Color textColor = isDisabled
          ? Colors.grey.shade500
          : (isCurrent ? Colors.blue.shade900 : Colors.blueGrey.shade800);

      return Expanded(
        child: Material(
          color: cardBg,
          borderRadius: BorderRadius.circular(4),
          child: InkWell(
            onTap: isDisabled ? null : onTap,
            borderRadius: BorderRadius.circular(4),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(4),
                border: Border.all(
                  color: borderCol,
                  width: isCurrent ? 1.4 : 1,
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 24,
                    height: 24,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: badgeBg,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      '$number',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: badgeFg,
                      ),
                    ),
                  ),
                  const SizedBox(height: 6),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      label,
                      maxLines: 1,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: textColor,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return Row(
      children: [
        for (int i = 0; i < remainingSteps.length; i++) ...[
          if (i > 0) const SizedBox(width: 8),
          buildStepNode(remainingSteps[i]),
        ],
      ],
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

  String _formatOdoKm(double val) {
    final s = val.round().toString();
    final buf = StringBuffer();
    for (int i = 0; i < s.length; i++) {
      if (i > 0 && (s.length - i) % 3 == 0) buf.write('.');
      buf.write(s[i]);
    }
    return buf.toString();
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
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: Colors.blue.shade50,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: Colors.blue.shade200),
        ),
        child: Row(
          children: [
            SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: Colors.blue.shade800,
              ),
            ),
            const SizedBox(width: 10),
            const Expanded(
              child: Text(
                'Đang xử lý ảnh Đồng hồ Taplo...',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      );
    }

    if (aiOdoKm != null && aiOdoKm > 0) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: Colors.blue.shade50,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: Colors.blue.shade300),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              titleLabel,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: Colors.blueGrey.shade800,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '${_formatOdoKm(aiOdoKm)} km',
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.bold,
                color: Colors.blue.shade900,
              ),
            ),
            if (aiAnomalyNote.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                'Lưu ý: $aiAnomalyNote',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: Colors.orange.shade900,
                ),
              ),
            ],
          ],
        ),
      );
    }

    if (photoUrl.isNotEmpty) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: Colors.red.shade50,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: Colors.red.shade300),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              aiErrorText.isNotEmpty
                  ? aiErrorText
                  : 'Ảnh Đồng hồ Taplo chưa rõ số km. Vui lòng chụp lại rõ nét hơn.',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: Colors.red.shade900,
              ),
            ),
            const SizedBox(height: 6),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: Colors.blue.shade800,
                side: BorderSide(color: Colors.blue.shade300),
                minimumSize: const Size(0, 30),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
              onPressed: onRetryAi,
              icon: const Icon(Icons.refresh, size: 14),
              label: const Text('Thử lại', style: TextStyle(fontSize: 11.5)),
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
                aiErrorText = readable
                    ? ''
                    : (aiAnomalyNote.isNotEmpty
                        ? aiAnomalyNote
                        : 'Ảnh Đồng hồ Taplo chưa rõ số km. Vui lòng chụp lại rõ nét hơn.');
              });
            } else {
              setDialogState(() {
                isScanningAi = false;
                aiBeforeOdoKm = null;
                aiErrorText =
                    '${res['message'] ?? 'Không thể xử lý ảnh Đồng hồ Taplo lúc này. Vui lòng thử lại.'}';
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

          final bool canSubmitFuelReq =
              !isSubmitting &&
              !isUploadingPhoto &&
              !isScanningAi &&
              taploPhotoUrl.trim().isNotEmpty &&
              aiBeforeOdoKm != null &&
              aiBeforeOdoKm! > 0;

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
                                      ? 'Chụp Camera Taplo'
                                      : 'Chụp lại Camera Taplo'),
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
                    const SizedBox(height: 12),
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
                                  if (taploPhotoUrl.trim().isEmpty ||
                                      aiBeforeOdoKm == null ||
                                      aiBeforeOdoKm! <= 0) {
                                    setDialogState(() {
                                      errorText =
                                          'Vui lòng chụp ảnh Đồng hồ taplo rõ số km trước khi gửi đề xuất!';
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
                                        beforeOdoKm: aiBeforeOdoKm,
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
  }

  Future<void> _showCompleteFuelRequestDialog(
    Map<String, dynamic> activeReq,
    AppState state,
  ) async {
    final int? reqId = int.tryParse((activeReq['id'] ?? '').toString());
    if (reqId == null) return;
    final String plate = (activeReq['plate_number'] ?? state.selectedPlate)
        .toString();

    final litersCtrl = TextEditingController();
    final noteCtrl = TextEditingController();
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
                aiErrorText = readable
                    ? ''
                    : (aiAnomalyNote.isNotEmpty
                        ? aiAnomalyNote
                        : 'Ảnh Đồng hồ Taplo sau khi đổ chưa rõ số km. Vui lòng chụp lại rõ nét hơn.');
              });
            } else {
              setDialogState(() {
                isScanningAi = false;
                aiAfterOdoKm = null;
                aiErrorText =
                    '${res['message'] ?? 'Không thể xử lý ảnh Đồng hồ Taplo lúc này. Vui lòng thử lại.'}';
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

          final bool canCompleteFuel =
              !isSubmitting &&
              !isUploadingTaplo &&
              !isScanningAi &&
              !isUploadingReceipt &&
              afterTaploUrl.isNotEmpty &&
              aiAfterOdoKm != null &&
              aiAfterOdoKm! > 0 &&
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
                                aiAfterOdoKm != null &&
                                aiAfterOdoKm! > 0)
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
                                      aiAfterOdoKm != null &&
                                      aiAfterOdoKm! > 0)
                                  ? Icons.check_circle
                                  : Icons.speed_outlined,
                              color: (afterTaploUrl.isNotEmpty &&
                                      aiAfterOdoKm != null &&
                                      aiAfterOdoKm! > 0)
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
                                  if (afterTaploUrl.isEmpty ||
                                      aiAfterOdoKm == null ||
                                      aiAfterOdoKm! <= 0 ||
                                      receiptPhotoUrl.isEmpty) {
                                    setDialogState(() {
                                      errorText =
                                          'Bắt buộc chụp đủ 02 ảnh (Đồng hồ taplo rõ số km sau khi đổ + Phiếu nhận dầu)!';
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
                                        afterOdoKm: aiAfterOdoKm,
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
  }
}
