import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../services/app_state.dart';
import '../theme/driver_mobile_theme.dart';
import '../widgets/driver_mobile_components.dart';
import 'driver_feedback_screen.dart';

/// Màn hình 09: Phiếu lương tháng (chuẩn 100% ảnh 09_phieu_luong_thang.png).
/// Hiển thị Còn lãnh, các dòng Cộng và Trừ cùng 2 nút "Đã xem, đồng ý" và "Có ý kiến: gửi góp ý".
class DriverPayslipScreen extends StatelessWidget {
  final int? monthNumber;

  const DriverPayslipScreen({super.key, this.monthNumber});

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final String plate = state.selectedPlate.trim().isNotEmpty
        ? state.selectedPlate.trim()
        : '51C-123.45';
    final int nowMonth = DateTime.now().month;
    final int displayMonth =
        monthNumber ?? (nowMonth == 1 ? 12 : nowMonth - 1);

    return Theme(
      data: DriverMobileTheme.apply(Theme.of(context)),
      child: Scaffold(
        backgroundColor: DriverColors.bg,
        body: Column(
          children: [
            DriverSubScreenHeader(
              eyebrow: 'Xe $plate • 38 chuyến đủ ảnh',
              title: 'Phiếu lương tháng $displayMonth',
              onBack: () => Navigator.of(context).pop(),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // 1. Thẻ Còn lãnh lớn
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: DriverColors.card,
                        borderRadius: BorderRadius.circular(DriverRadius.card),
                        border: Border.all(color: DriverColors.border),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Còn lãnh',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: DriverColors.textMuted,
                            ),
                          ),
                          const SizedBox(height: 6),
                          const FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Text(
                              '35.360.000 đ',
                              style: TextStyle(
                                fontSize: 34,
                                fontWeight: FontWeight.w800,
                                color: DriverColors.textPrimary,
                                height: 1.12,
                                fontFeatures: DriverTypography.tabular,
                              ),
                            ),
                          ),
                          const SizedBox(height: 8),
                          const Text(
                            'Chưa gồm 2 chuyến thiếu ảnh, cuối tháng công ty xét',
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w700,
                              color: DriverColors.warning,
                              height: 1.35,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),

                    // 2. Thẻ Cộng
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: DriverColors.card,
                        borderRadius: BorderRadius.circular(DriverRadius.card),
                        border: Border.all(color: DriverColors.border),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Cộng',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w800,
                              color: DriverColors.success,
                            ),
                          ),
                          const SizedBox(height: 10),
                          _lineItem(
                            label: 'Lương chuyến • 38 chuyến',
                            value: '36.400.000',
                          ),
                          _divider(),
                          _lineItem(label: 'Ăn ca', value: '4.200.000'),
                          _divider(),
                          _lineItem(
                            label: 'Khoán rửa xe, vá vỏ',
                            value: '1.800.000',
                          ),
                          _divider(),
                          _lineItem(
                            label: 'Dầu dư • 45 lít',
                            value: '+810.000',
                            valueColor: DriverColors.success,
                          ),
                          _divider(),
                          _lineItem(label: 'Vé và chi khác', value: '120.000'),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),

                    // 3. Thẻ Trừ
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: DriverColors.card,
                        borderRadius: BorderRadius.circular(DriverRadius.card),
                        border: Border.all(color: DriverColors.border),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Trừ',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w800,
                              color: DriverColors.danger,
                            ),
                          ),
                          const SizedBox(height: 10),
                          _lineItem(label: 'Ứng chi phí', value: '5.000.000'),
                          _divider(),
                          _lineItem(label: 'Bảo hiểm', value: '1.050.000'),
                          _divider(),
                          _lineItem(label: 'Trừ khác', value: '100.000'),
                          _divider(),
                          _lineItem(
                            label: 'Công ty giữ 5% lương chuyến',
                            value: '1.820.000',
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 18),

                    // 4. Hai nút hành động đáy
                    SafeArea(
                      top: false,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          DriverPrimaryActionButton(
                            key: const ValueKey('payslip_agree_btn'),
                            label: 'Đã xem, đồng ý',
                            icon: Icons.check_rounded,
                            minHeight: 62,
                            onTap: () => showDriverFeatureInProgress(
                              context,
                              'Xác nhận phiếu lương',
                            ),
                          ),
                          const SizedBox(height: 10),
                          DriverSecondaryButton(
                            key: const ValueKey('payslip_feedback_btn'),
                            label: 'Có ý kiến: gửi góp ý',
                            minHeight: 54,
                            onTap: () {
                              Navigator.of(context).push(
                                MaterialPageRoute(
                                  builder: (_) => const DriverFeedbackScreen(
                                    initialTopic: 'Lương thưởng',
                                  ),
                                ),
                              );
                            },
                          ),
                        ],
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
  }

  Widget _divider() {
    return const Padding(
      padding: EdgeInsets.symmetric(vertical: 9),
      child: Divider(height: 1, color: DriverColors.borderSoft),
    );
  }

  Widget _lineItem({
    required String label,
    required String value,
    Color? valueColor,
  }) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          child: Text(
            label,
            style: const TextStyle(
              fontSize: 14.5,
              color: DriverColors.textSecondary,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Text(
          value,
          textAlign: TextAlign.right,
          style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w800,
            color: valueColor ?? DriverColors.textPrimary,
            fontFeatures: DriverTypography.tabular,
          ),
        ),
      ],
    );
  }
}
