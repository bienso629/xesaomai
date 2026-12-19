import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/app_state.dart';
import '../theme/driver_mobile_theme.dart';
import '../widgets/driver_mobile_components.dart';
import 'slip_capture_screen.dart';

/// Màn hình 04: Xe vào vùng khách (chuẩn 100% ảnh 04_xe_vao_vung_khach.png & tài liệu C4).
/// Hiển thị khi xe vào vùng điểm giao (Bước 3/4): đầu trang màu cam nổi bật,
/// 3 thông tin chính: Giờ nhận hàng, Người nhận, Số điện thoại người nhận hàng;
/// Sau 5 phút không chụp được thì app sẽ nhắc Tài xế chụp lại.
class DriverArrivedZoneScreen extends StatefulWidget {
  final String? arrivedTimeLabel;
  final String? destinationName;
  final String? destinationSubtitle;
  final String? receiveHoursLabel;
  final String? receiverName;
  final String? receiverPhone;
  final VoidCallback? onCaptureGatePhoto;
  final Duration reminderDuration;

  const DriverArrivedZoneScreen({
    super.key,
    this.arrivedTimeLabel,
    this.destinationName,
    this.destinationSubtitle,
    this.receiveHoursLabel,
    this.receiverName,
    this.receiverPhone,
    this.onCaptureGatePhoto,
    this.reminderDuration = const Duration(minutes: 5),
  });

  @override
  State<DriverArrivedZoneScreen> createState() => _DriverArrivedZoneScreenState();
}

class _DriverArrivedZoneScreenState extends State<DriverArrivedZoneScreen> {
  Timer? _reminderTimer;
  Timer? _countdownTimer;
  int _secondsElapsed = 0;
  bool _hasReminded = false;

  @override
  void initState() {
    super.initState();
    _startReminderTimers();
  }

  void _startReminderTimers() {
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      setState(() {
        _secondsElapsed++;
      });
    });

    _reminderTimer = Timer(widget.reminderDuration, _triggerReminderPrompt);
  }

  void _triggerReminderPrompt() {
    if (!mounted || _hasReminded) return;
    setState(() {
      _hasReminded = true;
    });

    // Rung cảnh báo nhẹ trên thiết bị
    HapticFeedback.heavyImpact().catchError((_) {});

    // Hiện thông báo nổi nhắc tài xế chụp ảnh cổng khách ngay
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        backgroundColor: Colors.deepOrange.shade800,
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 10),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        content: const Row(
          children: [
            Icon(Icons.alarm_on_rounded, color: Colors.white, size: 24),
            SizedBox(width: 12),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Đã quá 5 phút vào vùng!',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 14.5,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  SizedBox(height: 2),
                  Text(
                    'Vui lòng chụp ảnh cổng/silo khách để xác nhận giờ đến.',
                    style: TextStyle(color: Colors.white, fontSize: 13),
                  ),
                ],
              ),
            ),
          ],
        ),
        action: SnackBarAction(
          label: 'Chụp ngay',
          textColor: Colors.amberAccent,
          onPressed: () {
            final appState = Provider.of<AppState>(context, listen: false);
            _handleCapture(context, appState);
          },
        ),
      ),
    );
  }

  @override
  void dispose() {
    _reminderTimer?.cancel();
    _countdownTimer?.cancel();
    super.dispose();
  }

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
      showDriverFeatureInProgress(context, 'Gọi người nhận hàng: $cleaned');
    }
  }

  Future<void> _handleCapture(BuildContext context, AppState state) async {
    if (widget.onCaptureGatePhoto != null) {
      widget.onCaptureGatePhoto!();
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

    final String displayTime = (widget.arrivedTimeLabel ?? '').trim().isNotEmpty
        ? widget.arrivedTimeLabel!.trim()
        : _formatClockNow();
    final String displayDestination =
        (widget.destinationName ?? trip?.destinationName ?? '').trim().isNotEmpty
            ? (widget.destinationName ?? trip!.destinationName).trim()
            : 'VNCN – Mỹ An, Cao Lãnh';
    final String displaySub = (widget.destinationSubtitle ??
            raw?['delivery_location_note'] ??
            raw?['customer_name'] ??
            raw?['notes'] ??
            '')
        .toString()
        .trim();
    final String finalSub = displaySub.isNotEmpty
        ? displaySub
        : (raw != null
              ? 'Mã lệnh ${trip?.orderCode ?? ''}'
              : 'Trạm trộn công trường, cổng số 2');
    final String rawHours = (widget.receiveHoursLabel ??
            raw?['delivery_hours'] ??
            raw?['resolved_delivery_hours'] ??
            '')
        .toString()
        .trim();
    final String displayHours = rawHours.isNotEmpty ? rawHours : '06:00 – 22:00';

    final String displayReceiver = (widget.receiverName ??
            raw?['receiver_name'] ??
            raw?['resolved_receiver_name'] ??
            raw?['customer_contact'] ??
            '')
        .toString()
        .trim();
    final String finalReceiver = displayReceiver.isNotEmpty
        ? displayReceiver
        : 'Anh Hùng (Thủ kho)';

    final String rawPhone = (widget.receiverPhone ??
            raw?['receiver_phone'] ??
            raw?['resolved_receiver_phone'] ??
            raw?['customer_phone'] ??
            '')
        .toString()
        .trim();
    final String resolvedPhone = rawPhone.isNotEmpty ? rawPhone : '0913.884.219';

    final int reminderLimitSeconds = widget.reminderDuration.inSeconds;
    final bool isOverdue = _secondsElapsed >= reminderLimitSeconds;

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
                                      // 3 thông tin chính: Giờ nhận hàng | Người nhận | SĐT người nhận
                                      Container(
                                        padding: const EdgeInsets.all(14),
                                        decoration: BoxDecoration(
                                          color: DriverColors.surfaceSubtle,
                                          borderRadius: BorderRadius.circular(
                                            DriverRadius.inner,
                                          ),
                                          border: Border.all(
                                            color: DriverColors.borderSoft,
                                          ),
                                        ),
                                        child: Column(
                                          children: [
                                            Row(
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
                                            const SizedBox(height: 12),
                                            const Divider(height: 1, color: DriverColors.borderSoft),
                                            const SizedBox(height: 12),
                                            Row(
                                              mainAxisAlignment:
                                                  MainAxisAlignment.spaceBetween,
                                              children: [
                                                const Expanded(
                                                  child: Text(
                                                    'Số điện thoại người nhận',
                                                    style: TextStyle(
                                                      fontSize: 12.5,
                                                      color: DriverColors.textMuted,
                                                      fontWeight: FontWeight.w500,
                                                    ),
                                                  ),
                                                ),
                                                const SizedBox(width: 8),
                                                Text(
                                                  resolvedPhone,
                                                  style: const TextStyle(
                                                    fontSize: 15.5,
                                                    fontWeight: FontWeight.w800,
                                                    color: DriverColors.warning,
                                                    fontFeatures: DriverTypography.tabular,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(height: 14),
                                      DriverSecondaryButton(
                                        key: const ValueKey(
                                          'arrived_call_receiver_btn',
                                        ),
                                        label: 'Gọi người nhận hàng ($resolvedPhone)',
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
                                // Banner cảnh báo nếu quá 5 phút chưa chụp
                                if (isOverdue)
                                  Container(
                                    margin: const EdgeInsets.only(bottom: 12),
                                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                                    decoration: BoxDecoration(
                                      color: Colors.amber.shade50,
                                      borderRadius: BorderRadius.circular(10),
                                      border: Border.all(color: Colors.orange.shade300),
                                    ),
                                    child: Row(
                                      children: [
                                        Icon(Icons.warning_amber_rounded, color: Colors.deepOrange.shade800, size: 20),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: Text(
                                            'Đã quá 5 phút kể từ lúc vào vùng. Bấm nút cam bên dưới chụp ảnh ngay!',
                                            style: TextStyle(
                                              fontSize: 13.5,
                                              fontWeight: FontWeight.w700,
                                              color: Colors.deepOrange.shade900,
                                              height: 1.3,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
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
