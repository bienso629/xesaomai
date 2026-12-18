import 'package:flutter/material.dart';

import '../theme/driver_mobile_theme.dart';
import '../widgets/driver_mobile_components.dart';
import 'driver_feedback_screen.dart';

/// Màn hình 10: Góc anh em (chuẩn 100% ảnh 10_goc_anh_em.png).
/// Gồm thẻ Phúc lợi của tôi, lưới 4 ô (Tâm sự góp ý, Tin tức sinh hoạt, Xin nghỉ, Khảo sát)
/// và bảng Tin mới (Vinh danh tháng + Anh em hỏi, công ty trả lời).
class DriverCommunityScreen extends StatelessWidget {
  /// Callback mở hộp thoại Báo nghỉ thật khi bấm ô "Xin nghỉ" từ Trang chính.
  final VoidCallback? onOpenRestRequest;

  const DriverCommunityScreen({super.key, this.onOpenRestRequest});

  @override
  Widget build(BuildContext context) {
    return Theme(
      data: DriverMobileTheme.apply(Theme.of(context)),
      child: Scaffold(
        backgroundColor: DriverColors.bg,
        body: Column(
          children: [
            DriverSubScreenHeader(
              eyebrow: 'Tâm tư • tin tức • phúc lợi',
              title: 'Góc anh em',
              onBack: () => Navigator.of(context).pop(),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // 1. Thẻ Phúc lợi của tôi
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
                          Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            alignment: WrapAlignment.spaceBetween,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: const [
                              Text(
                                'Phúc lợi của tôi',
                                style: TextStyle(
                                  fontSize: 16.5,
                                  fontWeight: FontWeight.w800,
                                  color: DriverColors.textPrimary,
                                ),
                              ),
                              DriverStatusChip(
                                label: 'Tháng này đạt chuẩn',
                                tone: DriverStatusTone.success,
                                compact: true,
                              ),
                            ],
                          ),
                          const SizedBox(height: 14),
                          _welfareRow(
                            label: 'Chuyến lên app trong ngày',
                            value: '24/25',
                          ),
                          const SizedBox(height: 10),
                          _welfareRow(
                            label: 'Rà soát xe đủ tuần',
                            value: '2/2',
                          ),
                          const SizedBox(height: 10),
                          _welfareRow(
                            label: 'Giữ xe tốt, an toàn',
                            value: 'Đạt',
                            valueColor: DriverColors.success,
                          ),
                          const SizedBox(height: 12),
                          InkWell(
                            key: const ValueKey('community_welfare_detail_btn'),
                            borderRadius: BorderRadius.circular(8),
                            onTap: () => showDriverFeatureInProgress(
                              context,
                              'Tiêu chí phúc lợi & vinh danh',
                            ),
                            child: const Padding(
                              padding: EdgeInsets.symmetric(vertical: 4),
                              child: Text(
                                'Chạm để xem tiêu chí và vinh danh ›',
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: DriverColors.textMuted,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),

                    // 2. Hàng 2 ô trên: Tâm sự, góp ý | Tin tức, sinh hoạt
                    IntrinsicHeight(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(
                            child: _buildGridCard(
                              cardKey: const ValueKey('community_feedback_tile'),
                              icon: Icons.chat_bubble_outline_rounded,
                              title: 'Tâm sự, góp ý',
                              subtitle: 'Gửi thẳng công ty, không qua điều phối',
                              onTap: () {
                                Navigator.of(context).push(
                                  MaterialPageRoute(
                                    builder: (_) => const DriverFeedbackScreen(),
                                  ),
                                );
                              },
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: _buildGridCard(
                              cardKey: const ValueKey('community_news_tile'),
                              icon: Icons.article_outlined,
                              title: 'Tin tức, sinh hoạt',
                              subtitle: '2 tin mới',
                              subtitleColor: DriverColors.danger,
                              subtitleBold: true,
                              showRedDot: true,
                              onTap: () => showDriverFeatureInProgress(
                                context,
                                'Tin tức, sinh hoạt',
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),

                    // 3. Hàng 2 ô dưới: Xin nghỉ | Khảo sát
                    IntrinsicHeight(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(
                            child: _buildGridCard(
                              cardKey: const ValueKey('community_leave_tile'),
                              icon: Icons.calendar_today_outlined,
                              title: 'Xin nghỉ',
                              subtitle: 'Nghỉ phép, việc riêng',
                              onTap: () {
                                if (onOpenRestRequest != null) {
                                  onOpenRestRequest!();
                                } else {
                                  showDriverFeatureInProgress(
                                    context,
                                    'Xin nghỉ phép',
                                  );
                                }
                              },
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: _buildGridCard(
                              cardKey: const ValueKey('community_survey_tile'),
                              icon: Icons.fact_check_outlined,
                              title: 'Khảo sát',
                              subtitle: '1 khảo sát mới, 8 câu',
                              onTap: () => showDriverFeatureInProgress(
                                context,
                                'Khảo sát tài xế',
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),

                    // 4. Thẻ Tin mới (Vinh danh & Hỏi đáp)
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
                            'Tin mới',
                            style: TextStyle(
                              fontSize: 16.5,
                              fontWeight: FontWeight.w800,
                              color: DriverColors.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 12),
                          InkWell(
                            borderRadius: BorderRadius.circular(8),
                            onTap: () => showDriverFeatureInProgress(
                              context,
                              'Bảng vinh danh tháng',
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    const Expanded(
                                      child: Text(
                                        'VINH DANH THÁNG 11',
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w800,
                                          color: DriverColors.warning,
                                          letterSpacing: 0.3,
                                        ),
                                      ),
                                    ),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 3,
                                      ),
                                      decoration: BoxDecoration(
                                        color: DriverColors.dangerBg,
                                        borderRadius: BorderRadius.circular(
                                          DriverRadius.chip,
                                        ),
                                      ),
                                      child: const Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            Icons.favorite_border_rounded,
                                            size: 13,
                                            color: DriverColors.danger,
                                          ),
                                          SizedBox(width: 4),
                                          Text(
                                            '18',
                                            style: TextStyle(
                                              fontSize: 12.5,
                                              fontWeight: FontWeight.w800,
                                              color: DriverColors.danger,
                                              fontFeatures:
                                                  DriverTypography.tabular,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 6),
                                const Text(
                                  'Anh Trần Minh Tuấn, xe 51C-678.90: chuyến nào cũng lên app, xe luôn sạch, chưa lần nào phải nhắc.',
                                  style: TextStyle(
                                    fontSize: 14,
                                    color: DriverColors.textPrimary,
                                    height: 1.42,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const Padding(
                            padding: EdgeInsets.symmetric(vertical: 12),
                            child: Divider(
                              height: 1,
                              color: DriverColors.borderSoft,
                            ),
                          ),
                          InkWell(
                            borderRadius: BorderRadius.circular(8),
                            onTap: () => showDriverFeatureInProgress(
                              context,
                              'Anh em hỏi, công ty trả lời',
                            ),
                            child: const Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'ANH EM HỎI, CÔNG TY TRẢ LỜI',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w800,
                                    color: DriverColors.navy,
                                    letterSpacing: 0.3,
                                  ),
                                ),
                                SizedBox(height: 5),
                                Text(
                                  '3 góp ý tháng 11 đã có trả lời. Chạm để đọc.',
                                  style: TextStyle(
                                    fontSize: 14,
                                    color: DriverColors.textSecondary,
                                    height: 1.4,
                                  ),
                                ),
                              ],
                            ),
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

  Widget _welfareRow({
    required String label,
    required String value,
    Color? valueColor,
  }) {
    return Row(
      children: [
        Container(
          width: 24,
          height: 24,
          decoration: const BoxDecoration(
            color: DriverColors.success,
            shape: BoxShape.circle,
          ),
          alignment: Alignment.center,
          child: const Icon(Icons.check_rounded, size: 15, color: Colors.white),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            label,
            style: const TextStyle(
              fontSize: 14.5,
              color: DriverColors.textPrimary,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
        const SizedBox(width: 8),
        Text(
          value,
          style: TextStyle(
            fontSize: 15.5,
            fontWeight: FontWeight.w800,
            color: valueColor ?? DriverColors.textPrimary,
            fontFeatures: DriverTypography.tabular,
          ),
        ),
      ],
    );
  }

  Widget _buildGridCard({
    required Key cardKey,
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    Color? subtitleColor,
    bool subtitleBold = false,
    bool showRedDot = false,
  }) {
    return Material(
      key: cardKey,
      color: DriverColors.card,
      borderRadius: BorderRadius.circular(DriverRadius.card),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(DriverRadius.card),
            border: Border.all(color: DriverColors.border),
          ),
          child: Stack(
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: const Color(0xFFEDF1F7),
                      borderRadius: BorderRadius.circular(11),
                    ),
                    alignment: Alignment.center,
                    child: Icon(icon, size: 21, color: DriverColors.navy),
                  ),
                  const SizedBox(height: 12),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.w800,
                          color: DriverColors.textPrimary,
                          height: 1.25,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        subtitle,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: subtitleBold
                              ? FontWeight.w800
                              : FontWeight.w500,
                          color: subtitleColor ?? DriverColors.textMuted,
                          height: 1.35,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
              if (showRedDot)
                const Positioned(
                  right: 0,
                  top: 0,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: DriverColors.danger,
                      shape: BoxShape.circle,
                    ),
                    child: SizedBox(width: 9, height: 9),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
