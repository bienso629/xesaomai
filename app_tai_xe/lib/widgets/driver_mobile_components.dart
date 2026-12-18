import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/driver_mobile_theme.dart';

enum DriverStatusTone { success, warning, danger, info, navy, neutral }

/// Thông báo thống nhất khi người dùng bấm vào nút chức năng mới đang trong quá trình hoàn thiện.
void showDriverFeatureInProgress(BuildContext context, [String? featureLabel]) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  messenger.hideCurrentSnackBar();
  final String text = (featureLabel != null && featureLabel.trim().isNotEmpty)
      ? '${featureLabel.trim()}: Chức năng này đang hoàn thiện.'
      : 'Chức năng này đang hoàn thiện.';
  messenger.showSnackBar(
    SnackBar(
      backgroundColor: DriverColors.navy,
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      duration: const Duration(seconds: 2),
      content: Text(
        text,
        style: const TextStyle(
          fontFamily: DriverTypography.fontFamily,
          color: Colors.white,
          fontSize: 14,
          fontWeight: FontWeight.w600,
        ),
      ),
    ),
  );
}

/// Nhãn trạng thái dạng viên thuốc (pill) với độ tương phản cao, luôn rõ chữ
/// ngoài trời nắng và an toàn khi phóng chữ 1.3x.
class DriverStatusChip extends StatelessWidget {
  final String label;
  final DriverStatusTone tone;
  final IconData? icon;
  final bool compact;

  const DriverStatusChip({
    super.key,
    required this.label,
    this.tone = DriverStatusTone.neutral,
    this.icon,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) {
    final (Color bg, Color fg, Color border) = switch (tone) {
      DriverStatusTone.success => (
        DriverColors.successBg,
        DriverColors.success,
        DriverColors.successBorder,
      ),
      DriverStatusTone.warning => (
        DriverColors.warningBg,
        DriverColors.warning,
        DriverColors.warningBorder,
      ),
      DriverStatusTone.danger => (
        DriverColors.dangerBg,
        DriverColors.danger,
        DriverColors.dangerBorder,
      ),
      DriverStatusTone.info => (
        DriverColors.infoBg,
        DriverColors.info,
        DriverColors.infoBorder,
      ),
      DriverStatusTone.navy => (
        DriverColors.navy,
        Colors.white,
        DriverColors.navySoft,
      ),
      DriverStatusTone.neutral => (
        const Color(0xFFEDF1F7),
        DriverColors.navy,
        Colors.transparent,
      ),
    };

    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 10 : 12,
        vertical: compact ? 4 : 6,
      ),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(DriverRadius.chip),
        border: Border.all(color: border, width: 1),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: compact ? 13 : 15, color: fg),
            const SizedBox(width: 5),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: DriverTypography.fontFamily,
                color: fg,
                fontSize: compact ? 12 : 12.5,
                fontWeight: FontWeight.w700,
                height: 1.15,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Nút hành động chính cỡ lớn (cao tối thiểu 64px) màu cam hổ phách #F5A400,
/// chữ đen đậm #111827, tự giãn chiều cao khi phóng chữ 1.3x.
class DriverPrimaryActionButton extends StatelessWidget {
  final String label;
  final String? subtitle;
  final IconData? icon;
  final VoidCallback? onTap;
  final bool isLoading;
  final double minHeight;
  final Color? backgroundColor;
  final Color? foregroundColor;
  final Color? borderColor;
  final Widget? trailing;

  const DriverPrimaryActionButton({
    super.key,
    required this.label,
    this.subtitle,
    this.icon,
    required this.onTap,
    this.isLoading = false,
    this.minHeight = 64,
    this.backgroundColor,
    this.foregroundColor,
    this.borderColor,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    final bool enabled = onTap != null && !isLoading;
    final Color bg = enabled
        ? (backgroundColor ?? DriverColors.orange)
        : const Color(0xFFE5E9F0);
    final Color fg = enabled
        ? (foregroundColor ?? DriverColors.textPrimary)
        : DriverColors.textMuted;

    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(DriverRadius.button),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: enabled ? onTap : null,
        splashColor: fg.withValues(alpha: 0.14),
        highlightColor: fg.withValues(alpha: 0.08),
        child: Container(
          width: double.infinity,
          constraints: BoxConstraints(minHeight: minHeight),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(DriverRadius.button),
            border: borderColor != null
                ? Border.all(color: borderColor!, width: 1.5)
                : null,
          ),
          child: Row(
            mainAxisAlignment: trailing == null
                ? MainAxisAlignment.center
                : MainAxisAlignment.start,
            children: [
              if (isLoading) ...[
                SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(
                    strokeWidth: 2.5,
                    color: fg,
                  ),
                ),
                const SizedBox(width: 10),
              ] else if (icon != null) ...[
                Icon(icon, color: fg, size: 24),
                const SizedBox(width: 10),
              ],
              if (subtitle != null && subtitle!.trim().isNotEmpty)
                Flexible(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: trailing == null
                        ? CrossAxisAlignment.center
                        : CrossAxisAlignment.start,
                    children: [
                      Text(
                        label,
                        textAlign: trailing == null
                            ? TextAlign.center
                            : TextAlign.start,
                        style: TextStyle(
                          fontFamily: DriverTypography.fontFamily,
                          color: fg,
                          fontSize: 16.5,
                          fontWeight: FontWeight.w800,
                          height: 1.22,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle!,
                        textAlign: trailing == null
                            ? TextAlign.center
                            : TextAlign.start,
                        style: TextStyle(
                          fontFamily: DriverTypography.fontFamily,
                          color: fg.withValues(alpha: 0.78),
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          height: 1.2,
                        ),
                      ),
                    ],
                  ),
                )
              else if (trailing != null)
                Expanded(
                  child: Text(
                    label,
                    style: TextStyle(
                      fontFamily: DriverTypography.fontFamily,
                      color: fg,
                      fontSize: 16.5,
                      fontWeight: FontWeight.w800,
                      height: 1.25,
                    ),
                  ),
                )
              else
                Flexible(
                  child: Text(
                    label,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontFamily: DriverTypography.fontFamily,
                      color: fg,
                      fontSize: 16.5,
                      fontWeight: FontWeight.w800,
                      height: 1.25,
                    ),
                  ),
                ),
              if (trailing != null) ...[
                const SizedBox(width: 8),
                trailing!,
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Nút phụ nền trắng, viền dày 2px, cao tối thiểu 54px, phù hợp bấm nhanh trên xe.
class DriverSecondaryButton extends StatelessWidget {
  final String label;
  final IconData? icon;
  final VoidCallback? onTap;
  final double minHeight;
  final Color? borderColor;
  final Color? foregroundColor;
  final Color? backgroundColor;

  const DriverSecondaryButton({
    super.key,
    required this.label,
    this.icon,
    required this.onTap,
    this.minHeight = 54,
    this.borderColor,
    this.foregroundColor,
    this.backgroundColor,
  });

  @override
  Widget build(BuildContext context) {
    final bool enabled = onTap != null;
    final Color fg = enabled
        ? (foregroundColor ?? DriverColors.textPrimary)
        : DriverColors.textMuted;
    final Color bd = enabled
        ? (borderColor ?? DriverColors.border)
        : DriverColors.borderSoft;

    return Material(
      color: backgroundColor ?? DriverColors.card,
      borderRadius: BorderRadius.circular(DriverRadius.button),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          width: double.infinity,
          constraints: BoxConstraints(minHeight: minHeight),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(DriverRadius.button),
            border: Border.all(color: bd, width: 2),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 20, color: fg),
                const SizedBox(width: 8),
              ],
              Flexible(
                child: Text(
                  label,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontFamily: DriverTypography.fontFamily,
                    color: fg,
                    fontSize: 15.5,
                    fontWeight: FontWeight.w700,
                    height: 1.25,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Thanh tiến trình 4 bước ngang của chuyến hàng:
/// 1. Nhà máy -> 2. Trạm cân -> 3. Đến khách -> 4. Giao xong.
/// Thiết kế gọn, rõ nét, không tràn ngang ở 360dp + phóng chữ 1.3x.
class DriverTripStepper extends StatelessWidget {
  /// Số bước hoàn thành (0..4).
  final int completedSteps;

  /// Nhãn giờ tương ứng từng bước (tối đa 4 phần tử, có thể null).
  final List<String?>? stepTimeLabels;

  const DriverTripStepper({
    super.key,
    required this.completedSteps,
    this.stepTimeLabels,
  });

  static const List<String> _labels = [
    'Nhà máy',
    'Trạm cân',
    'Đến khách',
    'Giao xong',
  ];

  @override
  Widget build(BuildContext context) {
    final int clampedDone = completedSteps.clamp(0, 4);
    final int activeStep = clampedDone < 4 ? clampedDone + 1 : 5;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // Hàng vòng tròn + đường nối nằm cân tâm theo chiều ngang
        Row(
          children: List.generate(4, (index) {
            final int stepNum = index + 1;
            final bool isDone = stepNum <= clampedDone;
            final bool isCurrent = stepNum == activeStep;
            final bool leftDone = stepNum <= clampedDone + 1;
            final bool rightDone = stepNum <= clampedDone;

            return Expanded(
              child: Row(
                children: [
                  Expanded(
                    child: index == 0
                        ? const SizedBox.shrink()
                        : Container(
                            height: 3,
                            color: leftDone
                                ? DriverColors.success
                                : DriverColors.border,
                          ),
                  ),
                  _buildCircle(
                    stepNum: stepNum,
                    isDone: isDone,
                    isCurrent: isCurrent,
                  ),
                  Expanded(
                    child: index == 3
                        ? const SizedBox.shrink()
                        : Container(
                            height: 3,
                            color: rightDone
                                ? DriverColors.success
                                : DriverColors.border,
                          ),
                  ),
                ],
              ),
            );
          }),
        ),
        const SizedBox(height: 8),
        // Hàng nhãn tên bước + giờ/trạng thái
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: List.generate(4, (index) {
            final int stepNum = index + 1;
            final bool isDone = stepNum <= clampedDone;
            final bool isCurrent = stepNum == activeStep;
            final String? timeText =
                (stepTimeLabels != null && index < stepTimeLabels!.length)
                    ? stepTimeLabels![index]
                    : null;

            return Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _labels[index],
                      textAlign: TextAlign.center,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: DriverTypography.fontFamily,
                        fontSize: 12,
                        fontWeight: (isCurrent || isDone)
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: isDone
                            ? DriverColors.success
                            : (isCurrent
                                  ? DriverColors.textPrimary
                                  : DriverColors.textMuted),
                        height: 1.2,
                      ),
                    ),
                    const SizedBox(height: 2),
                    if (isDone &&
                        timeText != null &&
                        timeText.trim().isNotEmpty)
                      Text(
                        timeText.trim(),
                        textAlign: TextAlign.center,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontFamily: DriverTypography.fontFamily,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: DriverColors.textMuted,
                          fontFeatures: DriverTypography.tabular,
                        ),
                      )
                    else if (isCurrent)
                      const Text(
                        'Đang làm',
                        textAlign: TextAlign.center,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: DriverTypography.fontFamily,
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: DriverColors.warning,
                        ),
                      ),
                  ],
                ),
              ),
            );
          }),
        ),
      ],
    );
  }

  Widget _buildCircle({
    required int stepNum,
    required bool isDone,
    required bool isCurrent,
  }) {
    if (isDone) {
      return Container(
        width: 30,
        height: 30,
        decoration: const BoxDecoration(
          color: DriverColors.success,
          shape: BoxShape.circle,
        ),
        alignment: Alignment.center,
        child: const Icon(Icons.check_rounded, color: Colors.white, size: 18),
      );
    }

    if (isCurrent) {
      return Container(
        width: 34,
        height: 34,
        decoration: BoxDecoration(
          color: DriverColors.orange,
          shape: BoxShape.circle,
          boxShadow: [
            BoxShadow(
              color: DriverColors.orange.withValues(alpha: 0.35),
              blurRadius: 0,
              spreadRadius: 4,
            ),
          ],
        ),
        alignment: Alignment.center,
        child: Text(
          '$stepNum',
          style: const TextStyle(
            fontFamily: DriverTypography.fontFamily,
            color: DriverColors.textPrimary,
            fontSize: 14,
            fontWeight: FontWeight.w800,
            fontFeatures: DriverTypography.tabular,
          ),
        ),
      );
    }

    return Container(
      width: 30,
      height: 30,
      decoration: BoxDecoration(
        color: DriverColors.surfaceSubtle,
        shape: BoxShape.circle,
        border: Border.all(color: DriverColors.border, width: 1.8),
      ),
      alignment: Alignment.center,
      child: Text(
        '$stepNum',
        style: const TextStyle(
          fontFamily: DriverTypography.fontFamily,
          color: DriverColors.textMuted,
          fontSize: 13,
          fontWeight: FontWeight.w700,
          fontFeatures: DriverTypography.tabular,
        ),
      ),
    );
  }
}

/// Thẻ nhận diện tài xế nền xanh Navy đậm #0B1F3A dùng trên đầu trang Tài xế.
class DriverIdentityBanner extends StatelessWidget {
  final String driverName;
  final String plateNumber;
  final String statusLabel;
  final DriverStatusTone statusTone;
  final String? syncHint;

  const DriverIdentityBanner({
    super.key,
    required this.driverName,
    required this.plateNumber,
    required this.statusLabel,
    this.statusTone = DriverStatusTone.success,
    this.syncHint,
  });

  @override
  Widget build(BuildContext context) {
    final displayName = driverName.trim().isEmpty ? 'Tài xế' : driverName.trim();
    final displayPlate = plateNumber.trim().isEmpty
        ? 'Chưa gán xe'
        : plateNumber.trim();

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: DriverColors.navy,
        borderRadius: BorderRadius.circular(DriverRadius.card),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            width: 50,
            height: 44,
            padding: const EdgeInsets.all(4),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Image.asset(
              'assets/images/saomai_logo.png',
              fit: BoxFit.contain,
              errorBuilder: (_, _, _) => const Icon(
                Icons.local_shipping_rounded,
                color: DriverColors.navy,
                size: 26,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  'Xin chào',
                  style: TextStyle(
                    fontFamily: DriverTypography.fontFamily,
                    color: DriverColors.navyMutedText,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 1),
                Text(
                  displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: DriverTypography.fontFamily,
                    color: Colors.white,
                    fontSize: 17,
                    fontWeight: FontWeight.w800,
                    height: 1.2,
                  ),
                ),
                const SizedBox(height: 7),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        displayPlate,
                        style: DriverTypography.plateBadge,
                      ),
                    ),
                    DriverStatusChip(
                      label: statusLabel,
                      tone: statusTone,
                      compact: true,
                    ),
                  ],
                ),
                if (syncHint != null && syncHint!.trim().isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 7,
                        height: 7,
                        decoration: const BoxDecoration(
                          color: Color(0xFF4ADE80),
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          syncHint!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontFamily: DriverTypography.fontFamily,
                            color: DriverColors.navyMutedText,
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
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
    );
  }
}

/// Khung ngắm cam nét đứt + 4 góc bo dày cho màn hình Camera trong ứng dụng.
class DriverCameraFrameOverlay extends StatelessWidget {
  final Color frameColor;
  final double borderRadius;

  const DriverCameraFrameOverlay({
    super.key,
    this.frameColor = DriverColors.orange,
    this.borderRadius = 18,
  });

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: CustomPaint(
        painter: _DashedCornerFramePainter(
          color: frameColor,
          radius: borderRadius,
        ),
        child: const SizedBox.expand(),
      ),
    );
  }
}

class _DashedCornerFramePainter extends CustomPainter {
  final Color color;
  final double radius;

  const _DashedCornerFramePainter({
    required this.color,
    required this.radius,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;

    final rect = Rect.fromLTWH(3, 3, size.width - 6, size.height - 6);
    final rrect = RRect.fromRectAndRadius(rect, Radius.circular(radius));

    // 1. Ánh sáng phát quang viền (Soft Glow) giúp khung ngắm mịn và nổi trên nền tối
    final glowPaint = Paint()
      ..color = color.withValues(alpha: 0.18)
      ..strokeWidth = 6.0
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4.0)
      ..style = PaintingStyle.stroke;
    canvas.drawRRect(rrect, glowPaint);

    // 2. Viền nét đứt mảnh tinh xảo, bo góc mượt mà
    final dashPaint = Paint()
      ..color = color.withValues(alpha: 0.78)
      ..strokeWidth = 1.8
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;

    final path = Path()..addRRect(rrect);
    const double dashLength = 8.0;
    const double gapLength = 6.0;

    for (final metric in path.computeMetrics()) {
      double distance = 0;
      while (distance < metric.length) {
        final double next = (distance + dashLength).clamp(0, metric.length);
        canvas.drawPath(metric.extractPath(distance, next), dashPaint);
        distance += dashLength + gapLength;
      }
    }

    // 3. 4 góc bo dày mượt (Smooth Rounded Corner Brackets) vẽ theo đúng cung bo tròn RRect
    final cornerGlow = Paint()
      ..color = color.withValues(alpha: 0.35)
      ..strokeWidth = 6.0
      ..strokeCap = StrokeCap.round
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3.0)
      ..style = PaintingStyle.stroke;

    final cornerPaint = Paint()
      ..color = color
      ..strokeWidth = 3.5
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = PaintingStyle.stroke;

    const double arm = 28.0;
    final double l = rect.left;
    final double t = rect.top;
    final double r = rect.right;
    final double b = rect.bottom;
    final double rad = radius;

    // Góc Trên - Trái
    final tlPath = Path()
      ..moveTo(l, t + rad + arm)
      ..lineTo(l, t + rad)
      ..arcToPoint(Offset(l + rad, t), radius: Radius.circular(rad))
      ..lineTo(l + rad + arm, t);
    canvas.drawPath(tlPath, cornerGlow);
    canvas.drawPath(tlPath, cornerPaint);

    // Góc Trên - Phải
    final trPath = Path()
      ..moveTo(r - rad - arm, t)
      ..lineTo(r - rad, t)
      ..arcToPoint(Offset(r, t + rad), radius: Radius.circular(rad))
      ..lineTo(r, t + rad + arm);
    canvas.drawPath(trPath, cornerGlow);
    canvas.drawPath(trPath, cornerPaint);

    // Góc Dưới - Phải
    final brPath = Path()
      ..moveTo(r, b - rad - arm)
      ..lineTo(r, b - rad)
      ..arcToPoint(Offset(r - rad, b), radius: Radius.circular(rad))
      ..lineTo(r - rad - arm, b);
    canvas.drawPath(brPath, cornerGlow);
    canvas.drawPath(brPath, cornerPaint);

    // Góc Dưới - Trái
    final blPath = Path()
      ..moveTo(l + rad + arm, b)
      ..lineTo(l + rad, b)
      ..arcToPoint(Offset(l, b - rad), radius: Radius.circular(rad))
      ..lineTo(l, b - rad - arm);
    canvas.drawPath(blPath, cornerGlow);
    canvas.drawPath(blPath, cornerPaint);
  }

  @override
  bool shouldRepaint(covariant _DashedCornerFramePainter oldDelegate) {
    return oldDelegate.color != color || oldDelegate.radius != radius;
  }
}

/// Header trang chính toàn chiều ngang nền xanh Navy #0B1F3A chuẩn 100% ảnh 01_trang_chinh.
class DriverHomeHeader extends StatelessWidget {
  final String driverName;
  final String plateNumber;
  final String syncText;
  final Color syncDotColor;
  final Widget? trailingBell;
  final VoidCallback? onTapLogo;

  const DriverHomeHeader({
    super.key,
    required this.driverName,
    required this.plateNumber,
    this.syncText = 'Đã gửi hết',
    this.syncDotColor = const Color(0xFF22C55E),
    this.trailingBell,
    this.onTapLogo,
  });

  @override
  Widget build(BuildContext context) {
    final displayName = driverName.trim().isEmpty ? 'Tài xế' : driverName.trim();
    final displayPlate = plateNumber.trim().isEmpty
        ? 'Chưa gán xe'
        : plateNumber.trim();

    final logoWidget = Material(
      color: Colors.white,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTapLogo,
        child: Container(
          width: 54,
          height: 46,
          padding: const EdgeInsets.all(4),
          alignment: Alignment.center,
          child: Image.asset(
            'assets/images/saomai_logo.png',
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) => const Icon(
              Icons.local_shipping_rounded,
              color: DriverColors.navy,
              size: 26,
            ),
          ),
        ),
      ),
    );

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Container(
        key: const Key('driver_home_navy_header'),
        width: double.infinity,
        color: DriverColors.navy,
        child: SafeArea(
          bottom: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                if (onTapLogo != null)
                  Tooltip(message: 'Mở menu tài xế', child: logoWidget)
                else
                  logoWidget,
                const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text(
                      'Xin chào',
                      style: TextStyle(
                        fontFamily: DriverTypography.fontFamily,
                        color: DriverColors.navyMutedText,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        height: 1.2,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontFamily: DriverTypography.fontFamily,
                        color: Colors.white,
                        fontSize: 18.5,
                        fontWeight: FontWeight.w800,
                        height: 1.2,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        displayPlate,
                        style: const TextStyle(
                          fontFamily: DriverTypography.fontFamily,
                          fontSize: 13.5,
                          fontWeight: FontWeight.w800,
                          color: DriverColors.navy,
                          letterSpacing: 0.4,
                          fontFeatures: DriverTypography.tabular,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                mainAxisSize: MainAxisSize.min,
                children: [
                  ?trailingBell,
                  const SizedBox(height: 6),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: syncDotColor,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        syncText,
                        style: const TextStyle(
                          fontFamily: DriverTypography.fontFamily,
                          color: DriverColors.navyMutedText,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
      ),
    );
  }
}

/// Header trang con toàn chiều ngang nền xanh Navy #0B1F3A chuẩn ảnh 02, 03, 06, 07a, 07b.
class DriverSubScreenHeader extends StatelessWidget {
  final String eyebrow;
  final String title;
  final VoidCallback? onBack;
  final IconData leadingIcon;
  final String leadingTooltip;
  final List<Widget>? actions;
  final Widget? bottom;

  const DriverSubScreenHeader({
    super.key,
    required this.eyebrow,
    required this.title,
    this.onBack,
    this.leadingIcon = Icons.chevron_left_rounded,
    this.leadingTooltip = 'Quay lại',
    this.actions,
    this.bottom,
  });

  @override
  Widget build(BuildContext context) {
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Container(
        width: double.infinity,
        color: DriverColors.navy,
        child: SafeArea(
          bottom: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    if (onBack != null) ...[
                      Material(
                        color: DriverColors.navySoft,
                        borderRadius: BorderRadius.circular(14),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(14),
                          onTap: onBack,
                          child: Tooltip(
                            message: leadingTooltip,
                            child: SizedBox(
                              width: 46,
                              height: 46,
                              child: Icon(
                                leadingIcon,
                                color: Colors.white,
                                size: 28,
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                    ],
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (eyebrow.trim().isNotEmpty)
                            Text(
                              eyebrow,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontFamily: DriverTypography.fontFamily,
                                color: DriverColors.navyMutedText,
                                fontSize: 13,
                                fontWeight: FontWeight.w500,
                                height: 1.25,
                              ),
                            ),
                          Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontFamily: DriverTypography.fontFamily,
                              color: Colors.white,
                              fontSize: 20,
                              fontWeight: FontWeight.w800,
                              height: 1.2,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (actions != null && actions!.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      ...actions!,
                    ],
                  ],
                ),
                if (bottom != null) ...[
                  const SizedBox(height: 12),
                  bottom!,
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Khung thẻ viền nét đứt bo 16 (dùng cho ô ảnh chưa chụp như mục "5. Táp-lô" trong ảnh 06).
class DriverDashedCard extends StatelessWidget {
  final Widget child;
  final Color borderColor;
  final Color backgroundColor;
  final double borderRadius;
  final VoidCallback? onTap;

  const DriverDashedCard({
    super.key,
    required this.child,
    this.borderColor = DriverColors.border,
    this.backgroundColor = DriverColors.card,
    this.borderRadius = DriverRadius.card,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      foregroundPainter: _SimpleDashedRectPainter(
        color: borderColor,
        radius: borderRadius,
      ),
      child: Material(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(borderRadius),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: child,
        ),
      ),
    );
  }
}

class _SimpleDashedRectPainter extends CustomPainter {
  final Color color;
  final double radius;

  const _SimpleDashedRectPainter({
    required this.color,
    required this.radius,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    final rect = Rect.fromLTWH(1, 1, size.width - 2, size.height - 2);
    final rrect = RRect.fromRectAndRadius(rect, Radius.circular(radius));
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.6
      ..style = PaintingStyle.stroke;

    final path = Path()..addRRect(rrect);
    const double dash = 6;
    const double gap = 5;
    for (final metric in path.computeMetrics()) {
      double d = 0;
      while (d < metric.length) {
        final next = (d + dash).clamp(0.0, metric.length);
        canvas.drawPath(metric.extractPath(d, next), paint);
        d += dash + gap;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _SimpleDashedRectPainter oldDelegate) {
    return oldDelegate.color != color || oldDelegate.radius != radius;
  }
}
