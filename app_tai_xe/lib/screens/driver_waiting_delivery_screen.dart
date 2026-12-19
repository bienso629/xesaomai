import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../services/admin_service.dart';
import '../services/app_state.dart';
import '../theme/driver_mobile_theme.dart';
import '../widgets/driver_mobile_components.dart';
import 'slip_capture_screen.dart';

/// Màn hình 05: Đang chờ giao (chuẩn 100% ảnh 05_dang_cho_giao.png).
/// Hiển thị đồng hồ chờ tại khách hàng (đậu quá 1 giờ hiện 8 ô lý do chạm 1 lần),
/// nút ghi âm lý do khác và nút chính "Giao xong • Chụp phiếu".
class DriverWaitingDeliveryScreen extends StatefulWidget {
  final String? destinationShortName;
  final String? arrivedTimeLabel;
  final String? waitedDurationLabel;
  final VoidCallback? onCompleteDelivery;

  const DriverWaitingDeliveryScreen({
    super.key,
    this.destinationShortName,
    this.arrivedTimeLabel,
    this.waitedDurationLabel,
    this.onCompleteDelivery,
  });

  @override
  State<DriverWaitingDeliveryScreen> createState() =>
      _DriverWaitingDeliveryScreenState();
}

class _DriverWaitingDeliveryScreenState
    extends State<DriverWaitingDeliveryScreen> {
  int _selectedReasonIndex = 2; // Mặc định chọn "Silo đầy" giống mockup
  Timer? _clockTimer;

  @override
  void initState() {
    super.initState();
    _clockTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _clockTimer?.cancel();
    super.dispose();
  }

  static const List<String> _waitReasons = [
    'Thủ kho chưa cho vào',
    'Khách không nhận đêm, ngoài giờ',
    'Silo đầy',
    'Xếp hàng sau xe khác',
    'Chưa có người nhận, người ký',
    'Bơm, điện, khí nén trục trặc',
    'Xe đến sớm hơn lịch',
    'Khác: ghi âm 10 giây',
  ];

  String _computeElapsedLabel(DateTime? arrivalTime) {
    if (widget.waitedDurationLabel != null &&
        widget.waitedDurationLabel!.trim().isNotEmpty) {
      return widget.waitedDurationLabel!.trim();
    }
    if (arrivalTime == null) return '1:12';
    final diff = DateTime.now().difference(arrivalTime);
    if (diff.isNegative) return '0:01';
    final hours = diff.inHours;
    final minutes = (diff.inMinutes % 60).toString().padLeft(2, '0');
    return '$hours:$minutes';
  }

  String _formatClock(DateTime? dt) {
    if (widget.arrivedTimeLabel != null &&
        widget.arrivedTimeLabel!.trim().isNotEmpty) {
      return widget.arrivedTimeLabel!.trim();
    }
    if (dt == null) return '10:47';
    final local = dt.toLocal();
    return '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
  }

  Future<void> _handleDeliveryDone(AppState state) async {
    if (widget.onCompleteDelivery != null) {
      widget.onCompleteDelivery!();
      return;
    }
    final trip = state.currentTrip;
    final bool canCaptureStep4 =
        state.isApprovedByDispatcher &&
        !state.isVehicleLockedByBreakdown() &&
        trip?.orderId != null &&
        (trip?.pumpBeforePhotoUrl ?? '').trim().isNotEmpty &&
        (trip?.weighSlipPhotoUrl ?? '').trim().isNotEmpty &&
        (trip?.arrivalPhotoUrl ?? '').trim().isNotEmpty;

    if (canCaptureStep4) {
      final res = await SlipCaptureScreen.show(
        context,
        slipType: 'delivery_slip',
        orderId: trip!.orderId,
        orderCode: trip.orderCode,
        vehiclePlate: state.selectedPlate,
        orderData: trip.rawOrder ?? state.activeOrder,
      );
      if (res != null && mounted) {
        Navigator.of(context).pop(res);
      }
      return;
    }
    showDriverFeatureInProgress(context, 'Giao xong • Chụp phiếu');
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final trip = state.currentTrip;

    final String destShort = (widget.destinationShortName ??
            trip?.destinationName ??
            '')
        .trim()
        .isNotEmpty
        ? (widget.destinationShortName ?? trip!.destinationName).trim()
        : 'VNCN – Mỹ An';
    final String elapsed = _computeElapsedLabel(trip?.arrivalTime);
    final String arrivedClock = _formatClock(trip?.arrivalTime);
    final bool isOverOneHour =
        (widget.waitedDurationLabel != null &&
            widget.waitedDurationLabel!.trim().isNotEmpty) ||
        trip?.arrivalTime == null ||
        DateTime.now().difference(trip!.arrivalTime!) >=
            const Duration(hours: 1);

    return Theme(
      data: DriverMobileTheme.apply(Theme.of(context)),
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light,
        child: Scaffold(
          backgroundColor: DriverColors.bg,
          body: Column(
            children: [
              // Thanh đầu Navy đậm hiển thị đồng hồ "Đã chờ" lớn màu cam chuẩn ảnh 05
              Container(
                width: double.infinity,
                color: DriverColors.navy,
                child: SafeArea(
                  bottom: false,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Material(
                              color: DriverColors.navySoft,
                              borderRadius: BorderRadius.circular(12),
                              child: InkWell(
                                borderRadius: BorderRadius.circular(12),
                                onTap: () => Navigator.of(context).pop(),
                                child: const SizedBox(
                                  width: 40,
                                  height: 40,
                                  child: Icon(
                                    Icons.chevron_left_rounded,
                                    color: Colors.white,
                                    size: 26,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                'Bước 3/4 • $destShort',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: DriverColors.navyMutedText,
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 5,
                              ),
                              decoration: BoxDecoration(
                                color: isOverOneHour
                                    ? DriverColors.orange
                                    : DriverColors.navySoft,
                                borderRadius: BorderRadius.circular(
                                  DriverRadius.chip,
                                ),
                              ),
                              child: Text(
                                isOverOneHour ? 'Quá 1 giờ' : 'Đang chờ',
                                style: TextStyle(
                                  color: isOverOneHour
                                      ? DriverColors.textPrimary
                                      : Colors.white,
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Flexible(
                              flex: 5,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Text(
                                    'Đã chờ',
                                    style: TextStyle(
                                      color: DriverColors.navyMutedText,
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                  FittedBox(
                                    fit: BoxFit.scaleDown,
                                    alignment: Alignment.centerLeft,
                                    child: Text(
                                      elapsed,
                                      style: const TextStyle(
                                        color: DriverColors.orange,
                                        fontSize: 40,
                                        fontWeight: FontWeight.w800,
                                        height: 1.05,
                                        fontFeatures: DriverTypography.tabular,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              flex: 6,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.end,
                                children: [
                                  Text(
                                    'Đến lúc $arrivedClock',
                                    textAlign: TextAlign.right,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 14,
                                      fontWeight: FontWeight.w600,
                                      fontFeatures: DriverTypography.tabular,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  const Text(
                                    'Đang chờ giao hàng',
                                    textAlign: TextAlign.right,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: DriverColors.navyMutedText,
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              Expanded(
                child: LayoutBuilder(
                  builder: (ctx, constraints) {
                    return SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(16, 16, 16, 20),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          minHeight: (constraints.maxHeight - 36).clamp(
                            0.0,
                            double.infinity,
                          ),
                        ),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'Vì sao xe đang chờ? Chạm một ô',
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w800,
                                    color: DriverColors.textPrimary,
                                  ),
                                ),
                                const SizedBox(height: 12),
                                for (int row = 0; row < 4; row++) ...[
                                  IntrinsicHeight(
                                    child: Row(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.stretch,
                                      children: [
                                        Expanded(
                                          child: _buildReasonTile(row * 2),
                                        ),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: _buildReasonTile(row * 2 + 1),
                                        ),
                                      ],
                                    ),
                                  ),
                                  if (row < 3) const SizedBox(height: 10),
                                ],
                                const SizedBox(height: 14),
                                const Text(
                                  'Chờ quá 2 giờ app tự báo nhóm điều phối. Anh không cần gọi.',
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    color: DriverColors.textMuted,
                                    height: 1.4,
                                  ),
                                ),
                              ],
                            ),
                            Padding(
                              padding: const EdgeInsets.only(top: 18),
                              child: SafeArea(
                                top: false,
                                child: DriverPrimaryActionButton(
                                  key: const ValueKey(
                                    'waiting_complete_delivery_btn',
                                  ),
                                  label: 'Giao xong • Chụp phiếu',
                                  icon: Icons.camera_alt_outlined,
                                  minHeight: 64,
                                  onTap: () => _handleDeliveryDone(state),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _handleSelectReason(
    int index,
    String label,
    bool isVoiceTile,
  ) async {
    setState(() => _selectedReasonIndex = index);
    if (isVoiceTile) {
      showDriverFeatureInProgress(context, 'Ghi âm lý do chờ');
      return;
    }

    final state = context.read<AppState>();
    final trip = state.currentTrip;
    final dynamic rawId = trip?.orderId ?? state.activeOrder?['id'];
    final int? orderId = rawId is int ? rawId : int.tryParse((rawId ?? '').toString());

    if (orderId == null || orderId <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text("Đã chọn: $label (chưa có mã đơn online)"),
          backgroundColor: DriverColors.navy,
          duration: const Duration(seconds: 2),
        ),
      );
      return;
    }

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Row(
          children: [
            const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
            ),
            const SizedBox(width: 10),
            Expanded(child: Text("Đang báo điều phối: $label...")),
          ],
        ),
        backgroundColor: DriverColors.navy,
        duration: const Duration(seconds: 1),
      ),
    );

    final res = await AdminService.submitOrderWaitingReason(
      orderId: orderId,
      reason: label,
    );

    if (!mounted) return;
    if (res['success'] == true) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Row(
            children: [
              const Icon(Icons.check_circle_rounded, color: Colors.white, size: 20),
              const SizedBox(width: 10),
              Expanded(child: Text("Đã báo điều phối: $label")),
            ],
          ),
          backgroundColor: const Color(0xFF15803D),
          duration: const Duration(seconds: 3),
        ),
      );
    } else {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(res['message'] ?? "Chưa gửi được lý do chờ"),
          backgroundColor: const Color(0xFFB91C1C),
        ),
      );
    }
  }

  Widget _buildReasonTile(int index) {
    final bool isSelected = _selectedReasonIndex == index;
    final bool isVoiceTile = index == _waitReasons.length - 1;
    final String label = _waitReasons[index];

    return Material(
      key: ValueKey('waiting_reason_$index'),
      color: isSelected ? const Color(0xFFF0F4FA) : DriverColors.card,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => _handleSelectReason(index, label, isVoiceTile),
        child: Container(
          constraints: const BoxConstraints(minHeight: 72),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: isSelected ? DriverColors.navy : DriverColors.border,
              width: isSelected ? 2 : 1,
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              if (isVoiceTile) ...[
                const Icon(
                  Icons.mic_none_rounded,
                  size: 20,
                  color: DriverColors.navy,
                ),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: DriverColors.textPrimary,
                    height: 1.3,
                  ),
                ),
              ),
              if (isSelected && !isVoiceTile) ...[
                const SizedBox(width: 6),
                const Icon(
                  Icons.check_rounded,
                  size: 18,
                  color: DriverColors.navy,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
