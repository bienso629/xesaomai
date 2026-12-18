import 'package:url_launcher/url_launcher.dart';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../config/api_config.dart';
import '../services/app_state.dart';
import '../theme/driver_mobile_theme.dart';
import '../widgets/driver_mobile_components.dart';
import 'camera_inspection_screen.dart';
import 'driver_fuel_history_screen.dart';
import '../services/admin_service.dart';

/// Màn hình Đổ dầu chuyên biệt chuẩn phong cách ảnh 07a_do_dau_ma_qr và 07b_do_dau_bi_khoa.
/// Giữ nguyên toàn bộ nghiệp vụ đề xuất đổ dầu, duyệt mở Mã QR 1 lần và nghiệm thu sau đổ.
class DriverFuelScreen extends StatefulWidget {
  final Map<String, dynamic>? activeFuelRequest;
  final Map<String, dynamic>? latestFuelRequest;
  final Future<Map<String, dynamic>?> Function() onRefreshFuelData;
  final Future<void> Function({Map<String, dynamic>? existingRequest})
      onProposeFuel;
  final Future<void> Function(Map<String, dynamic> activeReq) onCompleteFuel;

  const DriverFuelScreen({
    super.key,
    required this.activeFuelRequest,
    required this.latestFuelRequest,
    required this.onRefreshFuelData,
    required this.onProposeFuel,
    required this.onCompleteFuel,
  });

  @override
  State<DriverFuelScreen> createState() => _DriverFuelScreenState();
}

class _DriverFuelScreenState extends State<DriverFuelScreen> {
  Map<String, dynamic>? _activeReq;
  Map<String, dynamic>? _latestReq;
  bool _isRefreshing = false;

  @override
  void initState() {
    super.initState();
    _activeReq = widget.activeFuelRequest;
    _latestReq = widget.latestFuelRequest;
  }

  @override
  void didUpdateWidget(covariant DriverFuelScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.activeFuelRequest != oldWidget.activeFuelRequest) {
      _activeReq = widget.activeFuelRequest;
    }
    if (widget.latestFuelRequest != oldWidget.latestFuelRequest) {
      _latestReq = widget.latestFuelRequest;
    }
  }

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

  Future<void> _handleRefresh() async {
    if (_isRefreshing) return;
    setState(() => _isRefreshing = true);
    try {
      final result = await widget.onRefreshFuelData();
      if (!mounted) return;
      if (result != null) {
        setState(() {
          _activeReq = result['active_request'] is Map
              ? Map<String, dynamic>.from(result['active_request'] as Map)
              : null;
          _latestReq = result['latest_request'] is Map
              ? Map<String, dynamic>.from(result['latest_request'] as Map)
              : _latestReq;
        });
      }
    } finally {
      if (mounted) setState(() => _isRefreshing = false);
    }
  }

  void _showZoomQrDialog({
    required String qrUrl,
    required String plate,
    required String stationName,
    required String warningText,
  }) {
    showDialog(
      context: context,
      builder: (ctx) {
        final Size screenSize = MediaQuery.of(ctx).size;
        final double targetWidth = math.min(540.0, screenSize.width * 0.94);
        return Theme(
          data: DriverMobileTheme.apply(Theme.of(ctx)),
          child: Dialog(
            backgroundColor: DriverColors.card,
            surfaceTintColor: Colors.transparent,
            constraints: BoxConstraints(minWidth: 290, maxWidth: targetWidth),
            insetPadding: const EdgeInsets.all(14),
            clipBehavior: Clip.antiAlias,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(DriverRadius.card),
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: double.infinity,
                    color: DriverColors.navy,
                    padding: const EdgeInsets.fromLTRB(16, 14, 8, 14),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.qr_code_2_rounded,
                          color: DriverColors.orange,
                          size: 24,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            'Mã QR Cây dầu • $plate',
                            style: const TextStyle(
                              fontWeight: FontWeight.w800,
                              fontSize: 16.5,
                              color: Colors.white,
                            ),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(
                            Icons.close_rounded,
                            color: Colors.white,
                          ),
                          onPressed: () => Navigator.pop(ctx),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(18),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(
                              DriverRadius.card,
                            ),
                            border: Border.all(
                              color: DriverColors.navy,
                              width: 2.2,
                            ),
                          ),
                          child: SizedBox(
                            width: 270,
                            height: 270,
                            child: InteractiveViewer(
                              minScale: 0.8,
                              maxScale: 4.0,
                              child: Image.network(
                                qrUrl,
                                fit: BoxFit.contain,
                                errorBuilder: (_, _, _) => const Center(
                                  child: Icon(
                                    Icons.qr_code_2_rounded,
                                    size: 80,
                                    color: DriverColors.navy,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          plate,
                          style: const TextStyle(
                            fontSize: 24,
                            fontWeight: FontWeight.w800,
                            color: DriverColors.navy,
                            fontFeatures: DriverTypography.tabular,
                          ),
                        ),
                        if (stationName.trim().isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            stationName,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              fontSize: 14,
                              color: DriverColors.textSecondary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                        const SizedBox(height: 12),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: DriverColors.warningBg,
                            borderRadius: BorderRadius.circular(
                              DriverRadius.inner,
                            ),
                            border: Border.all(
                              color: DriverColors.warningBorder,
                            ),
                          ),
                          child: Text(
                            warningText,
                            style: const TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w700,
                              color: DriverColors.warning,
                              height: 1.4,
                            ),
                          ),
                        ),
                        const SizedBox(height: 14),
                        DriverPrimaryActionButton(
                          label: 'Đóng',
                          minHeight: 54,
                          backgroundColor: DriverColors.navy,
                          foregroundColor: Colors.white,
                          onTap: () => Navigator.pop(ctx),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Future<void> _handleCancelActiveFuelRequest(Map<String, dynamic> req) async {
    final reqId = req['id'];
    if (reqId == null) return;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text(
          'Hủy phiên đổ dầu?',
          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18, color: DriverColors.navy),
        ),
        content: const Text(
          'Bạn chưa chụp 3 ảnh sau khi đổ dầu. Nếu hủy, mã QR sẽ bị vô hiệu hóa ngay và trạng thái xe sẽ trở về bình thường.',
          style: TextStyle(fontSize: 14, color: DriverColors.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Đóng', style: TextStyle(color: DriverColors.textSecondary)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: DriverColors.danger,
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Xác nhận hủy'),
          ),
        ],
      ),
    );

    if (confirm != true || !mounted) return;

    final res = await AdminService.cancelFuelRequest(
      reqId is int ? reqId : int.tryParse(reqId.toString()) ?? 0,
      reason: 'Tài xế chủ động hủy phiên đổ dầu trên ứng dụng',
    );

    if (!mounted) return;
    if (res['success'] == true) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Đã hủy phiên đổ dầu thành công.'),
          backgroundColor: DriverColors.navy,
        ),
      );
      await _handleRefresh();
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(res['message']?.toString() ?? 'Không thể hủy phiên đổ dầu'),
          backgroundColor: DriverColors.danger,
        ),
      );
    }
  }

  Future<void> _callDispatcherHotline() async {
    final uri = Uri(scheme: 'tel', path: '02838272727');
    try {
      if (await canLaunchUrl(uri)) {
        await launchUrl(uri);
        return;
      }
    } catch (_) {}
    if (mounted) {
      showDriverFeatureInProgress(
        context,
        'Gọi điều phối: 028.3827.2727 (hoặc liên hệ hotline ca trực)',
      );
    }
  }

  void _openFuelHistory() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => Theme(
          data: DriverMobileTheme.apply(Theme.of(context)),
          child: Scaffold(
            backgroundColor: DriverColors.bg,
            body: Column(
              children: [
                DriverSubScreenHeader(
                  eyebrow: 'Xe ${context.read<AppState>().selectedPlate}',
                  title: 'Lịch sử đổ dầu',
                  onBack: () => Navigator.of(context).pop(),
                ),
                const Expanded(child: DriverFuelHistoryScreen()),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final plate = state.selectedPlate.trim().isEmpty
        ? 'Chưa gán xe'
        : state.selectedPlate.trim();
    final bool isInspectionApproved = state.isApprovedByDispatcher;
    final bool isInspectionSubmitted = state.isInspectionCompleted;
    final bool isInspectionRetakeRequired = state.isInspectionRetakeRequired;
    final bool canCaptureInspection = state.canCaptureWeeklyInspection;
    final String rejectionReason = state.inspectionRejectionReason.trim();
    final bool isBreakdownLocked = state.isVehicleLockedByBreakdown();
    final bool isFuelLocked = !isInspectionApproved || isBreakdownLocked;
    final String status = (_activeReq?['status'] ?? '').toString().toLowerCase();
    final bool isFuelApproved =
        !isFuelLocked && status == 'approved' && _activeReq != null;
    final bool isFuelPending =
        !isFuelLocked && status == 'pending' && _activeReq != null;

    final String stationName =
        (_activeReq?['resolved_gas_station_name'] ??
                _activeReq?['gas_station_name'] ??
                '')
            .toString()
            .trim();
    final String eyebrow = stationName.isNotEmpty
        ? 'Xe $plate • $stationName'
        : 'Xe $plate';

    return Theme(
      data: DriverMobileTheme.apply(Theme.of(context)),
      child: Scaffold(
        backgroundColor: DriverColors.bg,
        body: Column(
          children: [
            DriverSubScreenHeader(
              eyebrow: eyebrow,
              title: 'Đổ dầu',
              onBack: () => Navigator.of(context).pop(),
              actions: [
                Material(
                  color: DriverColors.navySoft,
                  borderRadius: BorderRadius.circular(12),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: _isRefreshing ? null : _handleRefresh,
                    child: SizedBox(
                      width: 44,
                      height: 44,
                      child: _isRefreshing
                          ? const Padding(
                              padding: EdgeInsets.all(11),
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(
                              Icons.refresh_rounded,
                              color: Colors.white,
                              size: 22,
                            ),
                    ),
                  ),
                ),
              ],
            ),
            Expanded(
              child: LayoutBuilder(
                builder: (ctx, constraints) {
                  return RefreshIndicator(
                    color: DriverColors.navy,
                    onRefresh: _handleRefresh,
                    child: SingleChildScrollView(
                      physics: const AlwaysScrollableScrollPhysics(),
                      padding: const EdgeInsets.fromLTRB(16, 16, 16, 20),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          minHeight: math.max(0, constraints.maxHeight - 36),
                        ),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                if (isFuelLocked)
                                  _buildLockedFuelContent(
                                    plate: plate,
                                    isInspectionSubmitted: isInspectionSubmitted,
                                    isInspectionRetakeRequired:
                                        isInspectionRetakeRequired,
                                    rejectionReason: rejectionReason,
                                    isBreakdownLocked: isBreakdownLocked,
                                  )
                                else if (isFuelApproved)
                                  _buildApprovedQrContent(
                                    plate: plate,
                                    stationName: stationName,
                                    isInspectionApproved: isInspectionApproved,
                                  )
                                else if (isFuelPending)
                                  _buildPendingFuelContent(
                                    plate: plate,
                                    stationName: stationName,
                                  )
                                else
                                  _buildReadyToProposeContent(plate: plate),
                              ],
                            ),
                            Padding(
                              padding: const EdgeInsets.only(top: 18),
                              child: SafeArea(
                                top: false,
                                child: _buildBottomActions(
                                  isFuelLocked: isFuelLocked,
                                  isFuelApproved: isFuelApproved,
                                  isFuelPending: isFuelPending,
                                  canCaptureInspection: canCaptureInspection,
                                  isInspectionRetakeRequired:
                                      isInspectionRetakeRequired,
                                  isBreakdownLocked: isBreakdownLocked,
                                ),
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
          ],
        ),
      ),
    );
  }

  /// Giao diện chuẩn 07a_do_dau_ma_qr.png: Mã QR lớn, biển số đậm, thẻ rà soát tuần.
  Widget _buildApprovedQrContent({
    required String plate,
    required String stationName,
    required bool isInspectionApproved,
  }) {
    final activeReq = _activeReq!;
    final bool qrVisible = activeReq['qr_visible'] == true;
    final String qrUrl = _resolveFullImageUrl(
      (activeReq['active_qr_image_url'] ?? '').toString(),
    );
    final String qrWarning = (activeReq['qr_warning'] ??
            'Lưu ý: Mã QR này chỉ có hiệu lực sử dụng cho 01 lần vào cây dầu (theo 01 lần phê duyệt đề xuất).')
        .toString();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
            child: Column(
              children: [
                const DriverStatusChip(
                  label: 'Mã đổ dầu đang hoạt động',
                  tone: DriverStatusTone.success,
                  icon: Icons.check_rounded,
                ),
                const SizedBox(height: 14),
                InkWell(
                  borderRadius: BorderRadius.circular(18),
                  onTap: qrVisible && qrUrl.isNotEmpty
                      ? () => _showZoomQrDialog(
                            qrUrl: qrUrl,
                            plate: plate,
                            stationName: stationName,
                            warningText: qrWarning,
                          )
                      : null,
                  child: Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(
                        color: DriverColors.navy,
                        width: 2.2,
                      ),
                    ),
                    child: SizedBox(
                      width: 184,
                      height: 184,
                      child: (qrVisible && qrUrl.isNotEmpty)
                          ? Image.network(
                              qrUrl,
                              fit: BoxFit.contain,
                              errorBuilder: (_, _, _) => const Center(
                                child: Icon(
                                  Icons.qr_code_2_rounded,
                                  size: 88,
                                  color: DriverColors.navy,
                                ),
                              ),
                            )
                          : const Center(
                              child: Icon(
                                Icons.qr_code_2_rounded,
                                size: 88,
                                color: DriverColors.navy,
                              ),
                            ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  plate,
                  style: const TextStyle(
                    fontSize: 26,
                    fontWeight: FontWeight.w800,
                    color: DriverColors.navy,
                    letterSpacing: 0.5,
                    fontFeatures: DriverTypography.tabular,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  stationName.isNotEmpty
                      ? 'Đưa mã QR này cho nhân viên $stationName quét trước khi bơm. Chạm vào mã để phóng to.'
                      : 'Đưa mã QR này cho nhân viên cây xăng quét trước khi bơm. Chạm vào mã để phóng to.',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 13.5,
                    color: DriverColors.textSecondary,
                    height: 1.38,
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Row(
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: DriverColors.successBg,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  alignment: Alignment.center,
                  child: const Icon(
                    Icons.assignment_turned_in_rounded,
                    color: DriverColors.success,
                    size: 20,
                  ),
                ),
                const SizedBox(width: 12),
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Rà soát xe tuần này',
                        style: TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.w800,
                          color: DriverColors.textPrimary,
                        ),
                      ),
                      SizedBox(height: 2),
                      Text(
                        'Đủ 8 ảnh định kỳ hàng tuần',
                        style: TextStyle(
                          fontSize: 13,
                          color: DriverColors.textMuted,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                DriverStatusChip(
                  label: isInspectionApproved ? 'Đã duyệt' : 'Chờ duyệt',
                  tone: isInspectionApproved
                      ? DriverStatusTone.success
                      : DriverStatusTone.warning,
                  compact: true,
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: DriverColors.warningBg,
            borderRadius: BorderRadius.circular(DriverRadius.inner),
            border: Border.all(color: DriverColors.warningBorder),
          ),
          child: Text(
            qrWarning,
            style: const TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
              color: DriverColors.warning,
              height: 1.4,
            ),
          ),
        ),
      ],
    );
  }

  /// Giao diện chuẩn 07b_do_dau_bi_khoa.png: QR mờ có ổ khóa đỏ + thẻ 2 bước mở khóa.
  Widget _buildLockedFuelContent({
    required String plate,
    required bool isInspectionSubmitted,
    required bool isInspectionRetakeRequired,
    required String rejectionReason,
    required bool isBreakdownLocked,
  }) {
    final String lockDesc = isBreakdownLocked
        ? 'Xe $plate đang ở trạng thái Báo hỏng. Khắc phục xong và chuyển sang "Chạy lại" để mở lại chức năng đổ dầu.'
        : (isInspectionRetakeRequired
              ? 'Điều phối yêu cầu chụp lại 8 ảnh cho xe $plate${rejectionReason.isNotEmpty ? ' ($rejectionReason)' : ''}. Vui lòng chụp lại đủ 8 ảnh và chờ duyệt.'
              : (isInspectionSubmitted
                    ? 'Xe $plate đã gửi đủ 8 ảnh tuần này và đang chờ Điều phối duyệt nhận chuyến. Chỉ được đề xuất đổ dầu sau khi Điều phối bấm Duyệt.'
                    : 'Xe $plate chưa hoàn tất rà soát 8 ảnh tuần này. Chụp đủ 8 ảnh và chờ Điều phối duyệt để mở chức năng đổ dầu.'));

    final String step1Text = isBreakdownLocked
        ? 'Hoàn tất sửa chữa và bấm "Chạy lại" ở Trang chính'
        : (isInspectionRetakeRequired
              ? 'Chụp lại đủ 8 ảnh quanh xe theo yêu cầu Điều phối'
              : (isInspectionSubmitted
                    ? 'Đã gửi đủ 8 ảnh — đang chờ Điều phối duyệt'
                    : 'Chụp đủ 8 ảnh quanh xe, khoảng 2 phút'));

    final String step2Text = isBreakdownLocked
        ? 'Sau khi xe sẵn sàng mới gửi được đề xuất đổ dầu'
        : 'Sau khi Điều phối duyệt 8 ảnh mới mở Đề xuất đổ dầu & Mã QR';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Card(
          margin: EdgeInsets.zero,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(DriverRadius.card),
            side: const BorderSide(
              color: DriverColors.dangerBorder,
              width: 1.5,
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 24, 18, 22),
            child: Column(
              children: [
                SizedBox(
                  width: 170,
                  height: 170,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      const CustomPaint(
                        size: Size(170, 170),
                        painter: _FadedQrPlaceholderPainter(),
                      ),
                      Container(
                        width: 68,
                        height: 68,
                        decoration: BoxDecoration(
                          color: DriverColors.danger,
                          shape: BoxShape.circle,
                          boxShadow: [
                            BoxShadow(
                              color: DriverColors.danger.withValues(
                                alpha: 0.28,
                              ),
                              blurRadius: 16,
                              offset: const Offset(0, 6),
                            ),
                          ],
                        ),
                        alignment: Alignment.center,
                        child: const Icon(
                          Icons.lock_outline_rounded,
                          color: Colors.white,
                          size: 32,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 18),
                const Text(
                  'Mã đổ dầu đang khóa',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 21,
                    fontWeight: FontWeight.w800,
                    color: DriverColors.danger,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  lockDesc,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 14.5,
                    color: DriverColors.textSecondary,
                    height: 1.45,
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        _buildNumberedStepsCard(
          step1: step1Text,
          step2: step2Text,
        ),
      ],
    );
  }

  Widget _buildPendingFuelContent({
    required String plate,
    required String stationName,
  }) {
    final activeReq = _activeReq!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Card(
          margin: EdgeInsets.zero,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(DriverRadius.card),
            side: const BorderSide(color: DriverColors.infoBorder, width: 1.5),
          ),
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              children: [
                const DriverStatusChip(
                  label: 'Đang chờ điều phối duyệt',
                  tone: DriverStatusTone.info,
                  icon: Icons.hourglass_top_rounded,
                ),
                const SizedBox(height: 16),
                Text(
                  plate,
                  style: const TextStyle(
                    fontSize: 26,
                    fontWeight: FontWeight.w800,
                    color: DriverColors.navy,
                    fontFeatures: DriverTypography.tabular,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  'Cây dầu: ${stationName.isNotEmpty ? stationName : 'Theo phân bổ Điều phối'}\nSố Km Taplo: ${activeReq['before_odo_km'] ?? '--'} km',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 15,
                    color: DriverColors.textSecondary,
                    height: 1.5,
                  ),
                ),
                const SizedBox(height: 12),
                const Text(
                  'Mã QR sẽ hiện tự động ngay khi Điều phối bấm Duyệt. Anh chỉ vào bơm dầu khi thấy mã QR.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13.5,
                    color: DriverColors.textMuted,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildReadyToProposeContent({required String plate}) {
    final latestStatus = (_latestReq?['status'] ?? '').toString().toLowerCase();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 22, 18, 20),
            child: Column(
              children: [
                Container(
                  width: 64,
                  height: 64,
                  decoration: BoxDecoration(
                    color: DriverColors.orangeSoftBg,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: DriverColors.warningBorder),
                  ),
                  alignment: Alignment.center,
                  child: const Icon(
                    Icons.local_gas_station_rounded,
                    size: 34,
                    color: DriverColors.warning,
                  ),
                ),
                const SizedBox(height: 14),
                Text(
                  plate,
                  style: const TextStyle(
                    fontSize: 26,
                    fontWeight: FontWeight.w800,
                    color: DriverColors.navy,
                    fontFeatures: DriverTypography.tabular,
                  ),
                ),
                const SizedBox(height: 6),
                const Text(
                  'Chụp ảnh đồng hồ Taplo để gửi Điều phối duyệt mở Mã QR cây dầu 1 lần cho xe.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 14.5,
                    color: DriverColors.textSecondary,
                    height: 1.45,
                  ),
                ),
                if (latestStatus == 'completed' && _latestReq != null) ...[
                  const SizedBox(height: 14),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: DriverColors.successBg,
                      borderRadius: BorderRadius.circular(DriverRadius.inner),
                      border: Border.all(color: DriverColors.successBorder),
                    ),
                    child: Text(
                      'Lượt gần nhất đã nghiệm thu xong tại ${_latestReq!['resolved_gas_station_name'] ?? _latestReq!['gas_station_name'] ?? 'cây dầu'}. Mã QR cũ đã tự động ẩn.',
                      style: const TextStyle(
                        fontSize: 13.5,
                        color: DriverColors.success,
                        fontWeight: FontWeight.w600,
                        height: 1.35,
                      ),
                    ),
                  ),
                ] else if (latestStatus == 'rejected' &&
                    _latestReq != null) ...[
                  const SizedBox(height: 14),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: DriverColors.dangerBg,
                      borderRadius: BorderRadius.circular(DriverRadius.inner),
                      border: Border.all(color: DriverColors.dangerBorder),
                    ),
                    child: Text(
                      'Đề xuất trước bị từ chối${(_latestReq!['approved_note'] ?? '').toString().isNotEmpty ? ': ${_latestReq!['approved_note']}' : '.'}',
                      style: const TextStyle(
                        fontSize: 13.5,
                        color: DriverColors.danger,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        _buildNumberedStepsCard(
          step1:
              'Bước 1 (Trước khi đổ): Chụp ảnh đồng hồ Taplo để Điều phối duyệt mở Mã QR',
          step2:
              'Bước 2 (Sau khi đổ): Chụp đủ 3 ảnh (Taplo sau, Miệng bình dầu đầy, Phiếu dầu) để hoàn tất',
        ),
      ],
    );
  }

  Widget _buildNumberedStepsCard({
    required String step1,
    required String step2,
  }) {
    Widget row(String numText, String text) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            width: 30,
            height: 30,
            decoration: const BoxDecoration(
              color: DriverColors.navy,
              shape: BoxShape.circle,
            ),
            alignment: Alignment.center,
            child: Text(
              numText,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 14,
                fontWeight: FontWeight.w800,
                fontFeatures: DriverTypography.tabular,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: DriverColors.textPrimary,
                height: 1.35,
              ),
            ),
          ),
        ],
      );
    }

    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            row('1', step1),
            const SizedBox(height: 14),
            row('2', step2),
          ],
        ),
      ),
    );
  }

  Widget _buildBottomActions({
    required bool isFuelLocked,
    required bool isFuelApproved,
    required bool isFuelPending,
    required bool canCaptureInspection,
    required bool isInspectionRetakeRequired,
    required bool isBreakdownLocked,
  }) {
    if (isFuelLocked) {
      if (isBreakdownLocked) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DriverSecondaryButton(
              label: 'Xem lịch sử đổ dầu',
              icon: Icons.history_rounded,
              minHeight: 54,
              onTap: _openFuelHistory,
            ),
          ],
        );
      }

      if (!canCaptureInspection) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DriverPrimaryActionButton(
              label: 'Kiểm tra trạng thái duyệt',
              icon: Icons.refresh_rounded,
              minHeight: 64,
              isLoading: _isRefreshing,
              onTap: _handleRefresh,
            ),
            const SizedBox(height: 10),
            DriverSecondaryButton(
              label: 'Xem lịch sử đổ dầu',
              icon: Icons.history_rounded,
              minHeight: 54,
              onTap: _openFuelHistory,
            ),
          ],
        );
      }

      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DriverPrimaryActionButton(
            label: isInspectionRetakeRequired
                ? 'Chụp lại 8 ảnh để mở mã'
                : 'Chụp 8 ảnh để mở mã',
            icon: Icons.camera_alt_rounded,
            minHeight: 64,
            onTap: () async {
              await Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => const CameraInspectionScreen(),
                ),
              );
              await _handleRefresh();
            },
          ),
          const SizedBox(height: 10),
          DriverSecondaryButton(
            label: 'Kiểm tra trạng thái duyệt',
            icon: Icons.refresh_rounded,
            minHeight: 54,
            onTap: _isRefreshing ? null : _handleRefresh,
          ),
        ],
      );
    }

    if (isFuelApproved) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DriverPrimaryActionButton(
            label: 'Chụp 3 ảnh sau khi đổ dầu',
            subtitle: 'Taplo sau • Miệng bình đầy • Phiếu dầu',
            icon: Icons.task_alt_rounded,
            minHeight: 64,
            onTap: () async {
              await widget.onCompleteFuel(_activeReq!);
              await _handleRefresh();
            },
          ),
          const SizedBox(height: 10),
          DriverSecondaryButton(
            label: 'Gặp sự cố khi quét mã: gọi điều phối',
            icon: Icons.phone_in_talk_rounded,
            minHeight: 54,
            onTap: _callDispatcherHotline,
          ),
          const SizedBox(height: 10),
          DriverSecondaryButton(
            label: 'Hủy phiên đổ dầu (Chưa đổ)',
            icon: Icons.cancel_outlined,
            minHeight: 54,
            onTap: () => _handleCancelActiveFuelRequest(_activeReq!),
          ),
        ],
      );
    }

    if (isFuelPending) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DriverPrimaryActionButton(
            label: 'Kiểm tra trạng thái duyệt',
            icon: Icons.refresh_rounded,
            minHeight: 64,
            isLoading: _isRefreshing,
            onTap: _handleRefresh,
          ),
          const SizedBox(height: 10),
          DriverSecondaryButton(
            label: 'Chụp lại ảnh Taplo',
            icon: Icons.camera_alt_outlined,
            minHeight: 54,
            onTap: () async {
              await widget.onProposeFuel(existingRequest: _activeReq);
              await _handleRefresh();
            },
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DriverPrimaryActionButton(
          label: 'Đề xuất đổ dầu (Chụp Taplo)',
          icon: Icons.camera_alt_rounded,
          minHeight: 64,
          onTap: () async {
            await widget.onProposeFuel();
            await _handleRefresh();
          },
        ),
        const SizedBox(height: 10),
        DriverSecondaryButton(
          label: 'Xem lịch sử đổ dầu',
          icon: Icons.history_rounded,
          minHeight: 54,
          onTap: _openFuelHistory,
        ),
      ],
    );
  }
}

/// Vẽ lưới QR mờ làm nền cho trạng thái khóa mã đổ dầu chuẩn ảnh 07b_do_dau_bi_khoa.png.
class _FadedQrPlaceholderPainter extends CustomPainter {
  const _FadedQrPlaceholderPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = const Color(0xFFE2E8F0)
      ..style = PaintingStyle.fill;
    const int n = 11;
    final double cell = size.width / n;

    void drawFinder(int ox, int oy) {
      for (int y = 0; y < 3; y++) {
        for (int x = 0; x < 3; x++) {
          final bool border = x == 0 || y == 0 || x == 2 || y == 2;
          final bool center = x == 1 && y == 1;
          if (border || center) {
            canvas.drawRRect(
              RRect.fromRectAndRadius(
                Rect.fromLTWH(
                  (ox + x) * cell + 1.5,
                  (oy + y) * cell + 1.5,
                  cell - 3,
                  cell - 3,
                ),
                const Radius.circular(3),
              ),
              paint,
            );
          }
        }
      }
    }

    drawFinder(0, 0);
    drawFinder(n - 3, 0);
    drawFinder(0, n - 3);

    for (int y = 0; y < n; y++) {
      for (int x = 0; x < n; x++) {
        final bool inFinder =
            (x < 4 && y < 4) ||
            (x >= n - 4 && y < 4) ||
            (x < 4 && y >= n - 4);
        if (inFinder) continue;
        if ((x * 7 + y * 13) % 3 == 0) {
          canvas.drawRRect(
            RRect.fromRectAndRadius(
              Rect.fromLTWH(
                x * cell + 1.5,
                y * cell + 1.5,
                cell - 3,
                cell - 3,
              ),
              const Radius.circular(3),
            ),
            paint,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
