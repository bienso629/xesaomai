import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/app_state.dart';
import '../theme/driver_mobile_theme.dart';
import '../widgets/driver_mobile_components.dart';
import 'slip_capture_screen.dart';

/// Màn hình 04: Xe vào vùng khách (chuẩn 100% ảnh 04_xe_vao_vung_khach.png).
/// Hiển thị khi xe vào vùng điểm giao (Bước 3/4): đầu trang màu cam nổi bật,
/// thông tin điểm giao, giờ nhận hàng, người nhận, nút gọi điện và nút chụp ảnh cổng khách.
class DriverArrivedZoneScreen extends StatelessWidget {
  final String? arrivedTimeLabel;
  final String? destinationName;
  final String? destinationSubtitle;
  final String? receiveHoursLabel;
  final String? receiverName;
  final String? receiverPhone;
  final VoidCallback? onCaptureGatePhoto;

  const DriverArrivedZoneScreen({
    super.key,
    this.arrivedTimeLabel,
    this.destinationName,
    this.destinationSubtitle,
    this.receiveHoursLabel,
    this.receiverName,
    this.receiverPhone,
    this.onCaptureGatePhoto,
  });

  String _formatClockNow() {
    final now = DateTime.now();
    return '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
  }

  Future<void> _handleCallReceiver(BuildContext context, String phone) async {
    final cleaned = phone.replaceAll(RegExp(r'[^0-9+]'), '');
    if (cleaned.isEmpty) {
      showDriverFeatureInProgress(context, 'Gọi người nhận hàng');
      return;
    }
    final uri = Uri(scheme: 'tel', path: cleaned);
    try {
      if (await canLaunchUrl(uri)) {
        await launchUrl(uri);
        return;
      }
    } catch (_) {}
    if (context.mounted) {
      showDriverFeatureInProgress(context, 'Gọi người nhận hàng');
    }
  }

  Future<void> _handleCapture(BuildContext context, AppState state) async {
    if (onCaptureGatePhoto != null) {
      onCaptureGatePhoto!();
      return;
    }
    final trip = state.currentTrip;
    if (state.isApprovedByDispatcher &&
        !state.isVehicleLockedByBreakdown() &&
        trip?.orderId != null) {
      final res = await SlipCaptureScreen.show(
        context,
        slipType: 'arrival_photo',
        orderId: trip!.orderId,
        orderCode: trip.orderCode,
        vehiclePlate: state.selectedPlate,
        orderData: trip.rawOrder ?? state.activeOrder,
      );
      if (res != null && context.mounted) {
        Navigator.of(context).pop(res);
      }
      return;
    }
    showDriverFeatureInProgress(context, 'Chụp ảnh cổng khách');
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final trip = state.currentTrip;
    final raw = trip?.rawOrder ?? state.activeOrder;

    final String displayTime = (arrivedTimeLabel ?? '').trim().isNotEmpty
        ? arrivedTimeLabel!.trim()
        : _formatClockNow();
    final String displayDestination =
        (destinationName ?? trip?.destinationName ?? '').trim().isNotEmpty
            ? (destinationName ?? trip!.destinationName).trim()
            : 'VNCN – Mỹ An, Cao Lãnh';
    final String displaySub = (destinationSubtitle ??
            raw?['delivery_location_note'] ??
            raw?['notes'] ??
            '')
        .toString()
        .trim();
    final String finalSub = displaySub.isNotEmpty
        ? displaySub
        : 'Trạm trộn công trường, cổng số 2';
    final String displayHours = (receiveHoursLabel ?? '').trim().isNotEmpty
        ? receiveHoursLabel!.trim()
        : '06:00 – 22:00';
    final String displayReceiver = (receiverName ??
            raw?['receiver_name'] ??
            raw?['customer_contact'] ??
            '')
        .toString()
        .trim();
    final String finalReceiver = displayReceiver.isNotEmpty
        ? displayReceiver
        : 'Anh Hùng (Thủ kho)';
    final String resolvedPhone = (receiverPhone ??
            raw?['receiver_phone'] ??
            raw?['customer_phone'] ??
            '')
        .toString()
        .trim();

    return Theme(
      data: DriverMobileTheme.apply(Theme.of(context)),
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.dark,
        child: Scaffold(
          backgroundColor: DriverColors.bg,
          body: Column(
            children: [
              // Thanh đầu màu cam nổi bật chuẩn 04_xe_vao_vung_khach.png
              Container(
                width: double.infinity,
                color: DriverColors.orange,
                child: SafeArea(
                  bottom: false,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 18),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Flexible(
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 5,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.black.withValues(alpha: 0.12),
                                  borderRadius: BorderRadius.circular(
                                    DriverRadius.chip,
                                  ),
                                ),
                                child: const Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      Icons.location_on_outlined,
                                      size: 15,
                                      color: DriverColors.textPrimary,
                                    ),
                                    SizedBox(width: 5),
                                    Flexible(
                                      child: Text(
                                        'Bước 3/4 • Vào vùng điểm giao',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w800,
                                          color: DriverColors.textPrimary,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Material(
                              color: Colors.black.withValues(alpha: 0.10),
                              borderRadius: BorderRadius.circular(12),
                              child: InkWell(
                                borderRadius: BorderRadius.circular(12),
                                onTap: () => Navigator.of(context).pop(),
                                child: const SizedBox(
                                  width: 40,
                                  height: 40,
                                  child: Icon(
                                    Icons.close_rounded,
                                    color: DriverColors.textPrimary,
                                    size: 22,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        const Text(
                          'Xe đã đến khách',
                          style: TextStyle(
                            fontSize: 27,
                            fontWeight: FontWeight.w800,
                            color: DriverColors.textPrimary,
                            height: 1.15,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'Giờ đến $displayTime đã ghi theo định vị xe. Anh chụp ảnh cổng hoặc silo của khách.',
                          style: const TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w600,
                            color: DriverColors.textPrimary,
                            height: 1.4,
                          ),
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
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Container(
                                  padding: const EdgeInsets.all(16),
                                  decoration: BoxDecoration(
                                    color: DriverColors.card,
                                    borderRadius: BorderRadius.circular(
                                      DriverRadius.card,
                                    ),
                                    border: Border.all(
                                      color: DriverColors.border,
                                    ),
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      Text(
                                        displayDestination,
                                        style: const TextStyle(
                                          fontSize: 20,
                                          fontWeight: FontWeight.w800,
                                          color: DriverColors.textPrimary,
                                          height: 1.25,
                                        ),
                                      ),
                                      const SizedBox(height: 4),
                                      Text(
                                        finalSub,
                                        style: const TextStyle(
                                          fontSize: 14.5,
                                          color: DriverColors.textMuted,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                      const SizedBox(height: 14),
                                      Container(
                                        padding: const EdgeInsets.all(12),
                                        decoration: BoxDecoration(
                                          color: DriverColors.surfaceSubtle,
                                          borderRadius: BorderRadius.circular(
                                            DriverRadius.inner,
                                          ),
                                          border: Border.all(
                                            color: DriverColors.borderSoft,
                                          ),
                                        ),
                                        child: Row(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Expanded(
                                              child: Column(
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.start,
                                                children: [
                                                  const Text(
                                                    'Giờ nhận hàng',
                                                    style: TextStyle(
                                                      fontSize: 12.5,
                                                      color: DriverColors
                                                          .textMuted,
                                                    ),
                                                  ),
                                                  const SizedBox(height: 3),
                                                  Text(
                                                    displayHours,
                                                    style: const TextStyle(
                                                      fontSize: 15,
                                                      fontWeight:
                                                          FontWeight.w800,
                                                      color: DriverColors
                                                          .textPrimary,
                                                      fontFeatures:
                                                          DriverTypography
                                                              .tabular,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                            const SizedBox(width: 10),
                                            Expanded(
                                              child: Column(
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.end,
                                                children: [
                                                  const Text(
                                                    'Người nhận',
                                                    style: TextStyle(
                                                      fontSize: 12.5,
                                                      color: DriverColors
                                                          .textMuted,
                                                    ),
                                                  ),
                                                  const SizedBox(height: 3),
                                                  Text(
                                                    finalReceiver,
                                                    textAlign: TextAlign.right,
                                                    style: const TextStyle(
                                                      fontSize: 15,
                                                      fontWeight:
                                                          FontWeight.w800,
                                                      color: DriverColors
                                                          .textPrimary,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(height: 14),
                                      DriverSecondaryButton(
                                        key: const ValueKey(
                                          'arrived_call_receiver_btn',
                                        ),
                                        label: 'Gọi người nhận hàng',
                                        icon: Icons.phone_outlined,
                                        minHeight: 52,
                                        onTap: () => _handleCallReceiver(
                                          context,
                                          resolvedPhone,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(height: 14),
                                const Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Padding(
                                      padding: EdgeInsets.only(top: 2),
                                      child: Icon(
                                        Icons.access_time_rounded,
                                        size: 18,
                                        color: DriverColors.textMuted,
                                      ),
                                    ),
                                    SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        'Chụp trễ không làm sai giờ đến. Sau 5 phút chưa chụp app sẽ nhắc lại.',
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          color: DriverColors.textMuted,
                                          height: 1.4,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),

                            Padding(
                              padding: const EdgeInsets.only(top: 20),
                              child: SafeArea(
                                top: false,
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    DriverPrimaryActionButton(
                                      key: const ValueKey(
                                        'arrived_capture_gate_btn',
                                      ),
                                      label: 'Chụp ảnh cổng khách',
                                      icon: Icons.camera_alt_outlined,
                                      minHeight: 64,
                                      onTap: () =>
                                          _handleCapture(context, state),
                                    ),
                                    const SizedBox(height: 10),
                                    Center(
                                      child: TextButton(
                                        key: const ValueKey(
                                          'arrived_not_there_btn',
                                        ),
                                        onPressed: () =>
                                            showDriverFeatureInProgress(
                                              context,
                                              'Báo chưa tới nơi',
                                            ),
                                        child: const Text(
                                          'Chưa tới nơi',
                                          style: TextStyle(
                                            fontSize: 15.5,
                                            fontWeight: FontWeight.w700,
                                            color: DriverColors.textPrimary,
                                            decoration:
                                                TextDecoration.underline,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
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
}
