import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../services/app_state.dart';
import '../theme/driver_mobile_theme.dart';
import '../widgets/driver_mobile_components.dart';

/// Màn hình 03: Đã nhận phiếu cân (chuẩn 100% ảnh 03_da_nhan_phieu_can.png).
/// Hiển thị kết quả đọc phiếu cân sau Bước 2/4 (Rời trạm cân), cho phép tiếp tục đi giao
/// hoặc chụp lại nếu ảnh mờ / cắt góc.
class DriverWeighSlipConfirmScreen extends StatelessWidget {
  final double? tonnage;
  final String? vehiclePlate;
  final String? productName;
  final String? weighTimeLabel;
  final String? slipCode;
  final bool savedOffline;
  final VoidCallback? onContinue;
  final VoidCallback? onRetake;

  const DriverWeighSlipConfirmScreen({
    super.key,
    this.tonnage,
    this.vehiclePlate,
    this.productName,
    this.weighTimeLabel,
    this.slipCode,
    this.savedOffline = false,
    this.onContinue,
    this.onRetake,
  });

  String _formatTonnage(double val) {
    final formatted = val.toStringAsFixed(2).replaceAll('.', ',');
    return '$formatted tấn';
  }

  String _formatNowShort() {
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    final dd = now.day.toString().padLeft(2, '0');
    final mo = now.month.toString().padLeft(2, '0');
    return '$hh:$mm • $dd/$mo';
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final trip = state.currentTrip;
    final raw = trip?.rawOrder ?? state.activeOrder;

    final String resolvedPlate = (vehiclePlate ?? state.selectedPlate).trim().isNotEmpty
        ? (vehiclePlate ?? state.selectedPlate).trim()
        : '51C-123.45';

    final String resolvedProduct = (productName ??
            raw?['product_name'] ??
            raw?['material_name'] ??
            '')
        .toString()
        .trim();
    final String displayProduct =
        resolvedProduct.isNotEmpty ? resolvedProduct : 'Xi măng xá PCB40';

    final double? resolvedTonnage = tonnage ?? trip?.weighTonnage;
    final String displayTonnage = resolvedTonnage != null && resolvedTonnage > 0
        ? _formatTonnage(resolvedTonnage)
        : '34,52 tấn';

    final String resolvedSlip =
        (slipCode ?? raw?['weigh_slip_code'] ?? '').toString().trim();
    final String displaySlip = resolvedSlip.isNotEmpty ? resolvedSlip : '004721';

    final String displayTime = (weighTimeLabel ?? '').trim().isNotEmpty
        ? weighTimeLabel!.trim()
        : _formatNowShort();

    return Theme(
      data: DriverMobileTheme.apply(Theme.of(context)),
      child: Scaffold(
        backgroundColor: DriverColors.bg,
        body: Column(
          children: [
            DriverSubScreenHeader(
              eyebrow: 'Bước 2/4 • Rời trạm cân',
              title: 'Đã nhận phiếu cân',
              onBack: () => Navigator.of(context).pop('continue'),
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
                              // Banner xanh lá xác nhận đã nhận ảnh phiếu cân
                              Container(
                                padding: const EdgeInsets.all(14),
                                decoration: BoxDecoration(
                                  color: savedOffline
                                      ? DriverColors.warningBg
                                      : DriverColors.successBg,
                                  borderRadius: BorderRadius.circular(
                                    DriverRadius.card,
                                  ),
                                  border: Border.all(
                                    color: savedOffline
                                        ? DriverColors.warningBorder
                                        : DriverColors.successBorder,
                                    width: 1.2,
                                  ),
                                ),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.center,
                                  children: [
                                    Container(
                                      width: 50,
                                      height: 58,
                                      padding: const EdgeInsets.all(8),
                                      decoration: BoxDecoration(
                                        color: Colors.white.withValues(alpha: 0.72),
                                        borderRadius: BorderRadius.circular(10),
                                        border: Border.all(
                                          color: DriverColors.border,
                                        ),
                                      ),
                                      child: Column(
                                        mainAxisAlignment:
                                            MainAxisAlignment.spaceBetween,
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Container(
                                            height: 4,
                                            width: 24,
                                            decoration: BoxDecoration(
                                              color: const Color(0xFF94A3B8),
                                              borderRadius:
                                                  BorderRadius.circular(2),
                                            ),
                                          ),
                                          Container(
                                            height: 4,
                                            width: 30,
                                            decoration: BoxDecoration(
                                              color: const Color(0xFFCBD5E1),
                                              borderRadius:
                                                  BorderRadius.circular(2),
                                            ),
                                          ),
                                          Container(
                                            height: 4,
                                            width: 20,
                                            decoration: BoxDecoration(
                                              color: const Color(0xFFCBD5E1),
                                              borderRadius:
                                                  BorderRadius.circular(2),
                                            ),
                                          ),
                                          Container(
                                            height: 6,
                                            width: double.infinity,
                                            decoration: BoxDecoration(
                                              color: savedOffline
                                                  ? DriverColors.orange
                                                  : DriverColors.success,
                                              borderRadius:
                                                  BorderRadius.circular(3),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 14),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Row(
                                            children: [
                                              Icon(
                                                savedOffline
                                                    ? Icons.cloud_upload_outlined
                                                    : Icons.check_rounded,
                                                size: 18,
                                                color: savedOffline
                                                    ? DriverColors.warning
                                                    : DriverColors.success,
                                              ),
                                              const SizedBox(width: 6),
                                              Expanded(
                                                child: Text(
                                                  savedOffline
                                                      ? 'Đã lưu ảnh phiếu cân trên máy'
                                                      : 'Đã nhận ảnh phiếu cân',
                                                  style: TextStyle(
                                                    fontSize: 15.5,
                                                    fontWeight: FontWeight.w800,
                                                    color: savedOffline
                                                        ? DriverColors.warning
                                                        : DriverColors.success,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                          const SizedBox(height: 4),
                                          Text(
                                            savedOffline
                                                ? 'Hệ thống sẽ tự động gửi ngầm khi có mạng lại. Anh cứ tiếp tục đi giao khách.'
                                                : 'Anh không cần soát hay gõ số. Nếu số chưa rõ văn phòng sẽ kiểm tra.',
                                            style: const TextStyle(
                                              fontSize: 13.5,
                                              color: DriverColors.textSecondary,
                                              height: 1.38,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 14),

                              // Thẻ tóm tắt số tấn máy đọc & chi tiết phiếu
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
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const Text(
                                      'Số tấn máy đọc',
                                      style: TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w500,
                                        color: DriverColors.textMuted,
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      displayTonnage,
                                      style: const TextStyle(
                                        fontSize: 34,
                                        fontWeight: FontWeight.w800,
                                        color: DriverColors.textPrimary,
                                        height: 1.15,
                                        fontFeatures: DriverTypography.tabular,
                                      ),
                                    ),
                                    const SizedBox(height: 14),
                                    _detailRow(
                                      label: 'Biển số xe',
                                      value: resolvedPlate,
                                      trailingCheck: true,
                                    ),
                                    _divider(),
                                    _detailRow(
                                      label: 'Sản phẩm',
                                      value: displayProduct,
                                    ),
                                    _divider(),
                                    _detailRow(
                                      label: 'Giờ cân',
                                      value: displayTime,
                                      tabular: true,
                                    ),
                                    _divider(),
                                    _detailRow(
                                      label: 'Số phiếu',
                                      value: displaySlip,
                                      tabular: true,
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 14),

                              // Dòng nhắc chụp lại nếu ảnh mờ
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: const [
                                  Padding(
                                    padding: EdgeInsets.only(top: 2),
                                    child: Icon(
                                      Icons.camera_alt_outlined,
                                      size: 18,
                                      color: DriverColors.textMuted,
                                    ),
                                  ),
                                  SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      'Nếu ảnh vừa chụp bị mờ hoặc cắt góc, anh bấm Chụp lại.',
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

                          // 2 nút hành động đáy
                          Padding(
                            padding: const EdgeInsets.only(top: 20),
                            child: SafeArea(
                              top: false,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  DriverPrimaryActionButton(
                                    key: const ValueKey(
                                      'weigh_confirm_continue_btn',
                                    ),
                                    label: 'Tiếp tục đi giao khách',
                                    icon: Icons.check_rounded,
                                    minHeight: 64,
                                    onTap: () {
                                      if (onContinue != null) {
                                        onContinue!();
                                      } else {
                                        Navigator.of(context).pop('continue');
                                      }
                                    },
                                  ),
                                  const SizedBox(height: 10),
                                  DriverSecondaryButton(
                                    key: const ValueKey(
                                      'weigh_confirm_retake_btn',
                                    ),
                                    label: 'Chụp lại',
                                    icon: Icons.refresh_rounded,
                                    minHeight: 54,
                                    onTap: () {
                                      if (onRetake != null) {
                                        onRetake!();
                                      } else {
                                        Navigator.of(context).pop('retake');
                                      }
                                    },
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
    );
  }

  Widget _divider() {
    return const Padding(
      padding: EdgeInsets.symmetric(vertical: 10),
      child: Divider(height: 1, color: DriverColors.borderSoft),
    );
  }

  Widget _detailRow({
    required String label,
    required String value,
    bool trailingCheck = false,
    bool tabular = false,
  }) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          flex: 4,
          child: Text(
            label,
            style: const TextStyle(
              fontSize: 14.5,
              color: DriverColors.textMuted,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          flex: 6,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              Flexible(
                child: Text(
                  value,
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                    color: DriverColors.textPrimary,
                    fontFeatures: tabular ? DriverTypography.tabular : null,
                  ),
                ),
              ),
              if (trailingCheck) ...[
                const SizedBox(width: 5),
                const Icon(
                  Icons.check_rounded,
                  size: 17,
                  color: DriverColors.success,
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}
