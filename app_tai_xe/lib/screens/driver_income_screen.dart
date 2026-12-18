import 'package:flutter/material.dart';

import '../theme/driver_mobile_theme.dart';
import '../widgets/driver_mobile_components.dart';
import 'driver_payslip_screen.dart';

/// Màn hình 08: Thu nhập trong tháng (chuẩn 100% ảnh 08_thu_nhap_trong_thang.png).
/// Hiển thị tạm tính thu nhập hôm nay, trong tháng, dầu tháng này, cảnh báo chuyến thiếu ảnh,
/// danh sách chuyến gần đây và nút mở Phiếu lương tháng (Màn 09).
class DriverIncomeScreen extends StatelessWidget {
  final int? todayTripsCount;

  const DriverIncomeScreen({super.key, this.todayTripsCount});

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final int currentMonth = now.month;
    final int prevMonth = currentMonth == 1 ? 12 : currentMonth - 1;
    final int displayTodayTrips =
        (todayTripsCount != null && todayTripsCount! > 0)
            ? todayTripsCount!
            : 1;

    return Theme(
      data: DriverMobileTheme.apply(Theme.of(context)),
      child: Scaffold(
        backgroundColor: DriverColors.bg,
        body: Column(
          children: [
            DriverSubScreenHeader(
              eyebrow: 'Tạm tính theo chuyến đủ 4 ảnh',
              title: 'Thu nhập',
              onBack: () => Navigator.of(context).pop(),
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
                              // 1. Hai thẻ chỉ số ngang: Hôm nay | Tháng hiện tại
                              IntrinsicHeight(
                                child: Row(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    Expanded(
                                      child: _buildMetricCard(
                                        label: 'Hôm nay',
                                        amount: '650.000 đ',
                                        subtitle:
                                            '$displayTodayTrips chuyến đủ ảnh',
                                      ),
                                    ),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: _buildMetricCard(
                                        label: 'Tháng $currentMonth',
                                        amount: '14.300.000 đ',
                                        subtitle: '22 chuyến đủ ảnh',
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 12),

                              // 2. Thẻ Dầu tháng này
                              Material(
                                key: const ValueKey('income_fuel_card'),
                                color: DriverColors.card,
                                borderRadius: BorderRadius.circular(
                                  DriverRadius.card,
                                ),
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(
                                  onTap: () => showDriverFeatureInProgress(
                                    context,
                                    'Chi tiết dầu tháng này',
                                  ),
                                  child: Container(
                                    padding: const EdgeInsets.all(14),
                                    decoration: BoxDecoration(
                                      borderRadius: BorderRadius.circular(
                                        DriverRadius.card,
                                      ),
                                      border: Border.all(
                                        color: DriverColors.border,
                                      ),
                                    ),
                                    child: Row(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.center,
                                      children: [
                                        Container(
                                          width: 44,
                                          height: 44,
                                          decoration: BoxDecoration(
                                            color: DriverColors.successBg,
                                            borderRadius: BorderRadius.circular(
                                              12,
                                            ),
                                          ),
                                          alignment: Alignment.center,
                                          child: const Icon(
                                            Icons.local_gas_station_outlined,
                                            color: DriverColors.success,
                                            size: 22,
                                          ),
                                        ),
                                        const SizedBox(width: 12),
                                        const Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                'Dầu tháng này',
                                                style: TextStyle(
                                                  fontSize: 15.5,
                                                  fontWeight: FontWeight.w800,
                                                  color:
                                                      DriverColors.textPrimary,
                                                ),
                                              ),
                                              SizedBox(height: 2),
                                              Text(
                                                'Chạm để xem chi tiết',
                                                style: TextStyle(
                                                  fontSize: 13,
                                                  color: DriverColors.textMuted,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.end,
                                          children: const [
                                            DriverStatusChip(
                                              label: 'Dư 45 lít',
                                              tone: DriverStatusTone.success,
                                              compact: true,
                                            ),
                                            SizedBox(height: 4),
                                            Text(
                                              '+810.000 đ',
                                              style: TextStyle(
                                                fontSize: 14.5,
                                                fontWeight: FontWeight.w800,
                                                color: DriverColors.success,
                                                fontFeatures:
                                                    DriverTypography.tabular,
                                              ),
                                            ),
                                          ],
                                        ),
                                        const SizedBox(width: 4),
                                        const Icon(
                                          Icons.chevron_right_rounded,
                                          size: 20,
                                          color: DriverColors.textMuted,
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 12),

                              // 3. Banner cảnh báo chuyến chưa đủ 4 ảnh + nút Bổ sung
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 14,
                                  vertical: 12,
                                ),
                                decoration: BoxDecoration(
                                  color: DriverColors.warningBg,
                                  borderRadius: BorderRadius.circular(14),
                                  border: Border.all(
                                    color: DriverColors.warningBorder,
                                  ),
                                ),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.center,
                                  children: [
                                    const Icon(
                                      Icons.warning_amber_rounded,
                                      size: 22,
                                      color: DriverColors.warning,
                                    ),
                                    const SizedBox(width: 10),
                                    const Expanded(
                                      child: Text(
                                        '2 chuyến chưa đủ 4 ảnh nên chưa tính. Cuối tháng công ty xét.',
                                        style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w700,
                                          color: DriverColors.warning,
                                          height: 1.35,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    InkWell(
                                      key: const ValueKey(
                                        'income_supplement_btn',
                                      ),
                                      onTap: () => showDriverFeatureInProgress(
                                        context,
                                        'Bổ sung ảnh chuyến thiếu',
                                      ),
                                      borderRadius: BorderRadius.circular(8),
                                      child: const Padding(
                                        padding: EdgeInsets.symmetric(
                                          horizontal: 6,
                                          vertical: 6,
                                        ),
                                        child: Text(
                                          'Bổ sung',
                                          style: TextStyle(
                                            fontSize: 13.5,
                                            fontWeight: FontWeight.w800,
                                            color: DriverColors.warning,
                                            decoration:
                                                TextDecoration.underline,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 12),

                              // 4. Danh sách Chuyến gần đây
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
                                      'Chuyến gần đây',
                                      style: TextStyle(
                                        fontSize: 16,
                                        fontWeight: FontWeight.w800,
                                        color: DriverColors.textPrimary,
                                      ),
                                    ),
                                    const SizedBox(height: 12),
                                    _buildTripRow(
                                      context: context,
                                      title: 'VNCN – Mỹ An',
                                      subtitle: '13/12 • 34,52 tấn',
                                      amount: '650.000 đ',
                                    ),
                                    const Padding(
                                      padding: EdgeInsets.symmetric(
                                        vertical: 10,
                                      ),
                                      child: Divider(
                                        height: 1,
                                        color: DriverColors.borderSoft,
                                      ),
                                    ),
                                    _buildTripRow(
                                      context: context,
                                      title: 'Thành An 96',
                                      subtitle: '12/12 • thiếu ảnh giao',
                                      isMissingPhoto: true,
                                    ),
                                    const Padding(
                                      padding: EdgeInsets.symmetric(
                                        vertical: 10,
                                      ),
                                      child: Divider(
                                        height: 1,
                                        color: DriverColors.borderSoft,
                                      ),
                                    ),
                                    _buildTripRow(
                                      context: context,
                                      title: 'VNCN – Mỹ An',
                                      subtitle: '12/12 • 34,10 tấn',
                                      amount: '650.000 đ',
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),

                          // 5. Nút mở Phiếu lương tháng trước
                          Padding(
                            padding: const EdgeInsets.only(top: 18),
                            child: SafeArea(
                              top: false,
                              child: Material(
                                key: const ValueKey('income_open_payslip_btn'),
                                color: DriverColors.card,
                                borderRadius: BorderRadius.circular(
                                  DriverRadius.button,
                                ),
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(
                                  onTap: () {
                                    Navigator.of(context).push(
                                      MaterialPageRoute(
                                        builder: (_) => DriverPayslipScreen(
                                          monthNumber: prevMonth,
                                        ),
                                      ),
                                    );
                                  },
                                  child: Container(
                                    width: double.infinity,
                                    constraints: const BoxConstraints(
                                      minHeight: 56,
                                    ),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 16,
                                      vertical: 12,
                                    ),
                                    decoration: BoxDecoration(
                                      borderRadius: BorderRadius.circular(
                                        DriverRadius.button,
                                      ),
                                      border: Border.all(
                                        color: DriverColors.border,
                                        width: 1.8,
                                      ),
                                    ),
                                    child: Row(
                                      mainAxisAlignment:
                                          MainAxisAlignment.center,
                                      children: [
                                        Flexible(
                                          child: Text(
                                            'Xem phiếu lương tháng $prevMonth',
                                            textAlign: TextAlign.center,
                                            style: const TextStyle(
                                              fontSize: 15.5,
                                              fontWeight: FontWeight.w800,
                                              color: DriverColors.textPrimary,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        const Icon(
                                          Icons.chevron_right_rounded,
                                          size: 22,
                                          color: DriverColors.textPrimary,
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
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

  Widget _buildMetricCard({
    required String label,
    required String amount,
    required String subtitle,
  }) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: DriverColors.card,
        borderRadius: BorderRadius.circular(DriverRadius.card),
        border: Border.all(color: DriverColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: const TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: DriverColors.textMuted,
            ),
          ),
          const SizedBox(height: 6),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              amount,
              style: const TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.w800,
                color: DriverColors.textPrimary,
                fontFeatures: DriverTypography.tabular,
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            subtitle,
            style: const TextStyle(
              fontSize: 12.5,
              color: DriverColors.textMuted,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTripRow({
    required BuildContext context,
    required String title,
    required String subtitle,
    String? amount,
    bool isMissingPhoto = false,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: () => showDriverFeatureInProgress(
        context,
        'Chi tiết thu nhập chuyến $title',
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                    color: DriverColors.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight:
                        isMissingPhoto ? FontWeight.w700 : FontWeight.w500,
                    color: isMissingPhoto
                        ? DriverColors.warning
                        : DriverColors.textMuted,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          if (isMissingPhoto)
            const DriverStatusChip(
              label: 'Chưa tính',
              tone: DriverStatusTone.warning,
              compact: true,
            )
          else
            Text(
              amount ?? '',
              style: const TextStyle(
                fontSize: 15.5,
                fontWeight: FontWeight.w800,
                color: DriverColors.textPrimary,
                fontFeatures: DriverTypography.tabular,
              ),
            ),
        ],
      ),
    );
  }
}
