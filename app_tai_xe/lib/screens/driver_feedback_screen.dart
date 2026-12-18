import 'package:flutter/material.dart';

import '../theme/driver_mobile_theme.dart';
import '../widgets/driver_mobile_components.dart';

/// Màn hình 11: Tâm sự, góp ý (chuẩn 100% ảnh 11_tam_su_gop_y.png).
/// Gửi thẳng phòng HCNS (không qua điều phối): chọn 1 chủ đề, khung giữ để nói,
/// chụp ảnh kèm, gõ chữ thêm, công tắc gửi không ghi tên và nút gửi tâm sự, góp ý.
class DriverFeedbackScreen extends StatefulWidget {
  final String initialTopic;

  const DriverFeedbackScreen({super.key, this.initialTopic = 'Khách chờ giao'});

  @override
  State<DriverFeedbackScreen> createState() => _DriverFeedbackScreenState();
}

class _DriverFeedbackScreenState extends State<DriverFeedbackScreen> {
  static const List<String> _topics = [
    'Lương thưởng',
    'Dầu',
    'Điều phối giao chuyến',
    'Khách chờ giao',
    'Xe sửa chữa',
    'Gia đình, sức khỏe',
    'Khác',
  ];

  late String _selectedTopic;
  bool _sendAnonymously = true;

  @override
  void initState() {
    super.initState();
    _selectedTopic = _topics.contains(widget.initialTopic)
        ? widget.initialTopic
        : 'Khách chờ giao';
  }

  @override
  Widget build(BuildContext context) {
    return Theme(
      data: DriverMobileTheme.apply(Theme.of(context)),
      child: Scaffold(
        backgroundColor: DriverColors.bg,
        body: Column(
          children: [
            DriverSubScreenHeader(
              eyebrow: 'Góc anh em • Gửi thẳng phòng HCNS',
              title: 'Tâm sự, góp ý',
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
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                'Chọn chủ đề (chạm một lần)',
                                style: TextStyle(
                                  fontSize: 15.5,
                                  fontWeight: FontWeight.w800,
                                  color: DriverColors.textPrimary,
                                ),
                              ),
                              const SizedBox(height: 10),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: _topics.map((topic) {
                                  final bool selected =
                                      _selectedTopic == topic;
                                  return Material(
                                    color: selected
                                        ? DriverColors.navy
                                        : DriverColors.card,
                                    borderRadius: BorderRadius.circular(
                                      DriverRadius.chip,
                                    ),
                                    clipBehavior: Clip.antiAlias,
                                    child: InkWell(
                                      onTap: () => setState(
                                        () => _selectedTopic = topic,
                                      ),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 14,
                                          vertical: 9,
                                        ),
                                        decoration: BoxDecoration(
                                          borderRadius: BorderRadius.circular(
                                            DriverRadius.chip,
                                          ),
                                          border: Border.all(
                                            color: selected
                                                ? DriverColors.navy
                                                : DriverColors.border,
                                          ),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            if (selected) ...[
                                              const Icon(
                                                Icons.check_rounded,
                                                size: 16,
                                                color: DriverColors.orange,
                                              ),
                                              const SizedBox(width: 6),
                                            ],
                                            Flexible(
                                              child: Text(
                                                topic,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 14,
                                                  fontWeight: FontWeight.w700,
                                                  color: selected
                                                      ? Colors.white
                                                      : DriverColors
                                                            .textPrimary,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  );
                                }).toList(),
                              ),
                              const SizedBox(height: 14),

                              // Thẻ ghi âm + 2 nút phụ
                              Container(
                                padding: const EdgeInsets.all(14),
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
                                    Material(
                                      key: const ValueKey(
                                        'feedback_hold_to_speak_btn',
                                      ),
                                      color: const Color(0xFFEEF3F8),
                                      borderRadius: BorderRadius.circular(14),
                                      clipBehavior: Clip.antiAlias,
                                      child: InkWell(
                                        onTap: () =>
                                            showDriverFeatureInProgress(
                                              context,
                                              'Ghi âm góp ý',
                                            ),
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 16,
                                            vertical: 20,
                                          ),
                                          decoration: BoxDecoration(
                                            borderRadius: BorderRadius.circular(
                                              14,
                                            ),
                                            border: Border.all(
                                              color: DriverColors.navy,
                                              width: 1.8,
                                            ),
                                          ),
                                          child: Column(
                                            children: [
                                              Container(
                                                width: 72,
                                                height: 72,
                                                decoration: BoxDecoration(
                                                  color: DriverColors.navy
                                                      .withValues(alpha: 0.14),
                                                  shape: BoxShape.circle,
                                                ),
                                                alignment: Alignment.center,
                                                child: Container(
                                                  width: 58,
                                                  height: 58,
                                                  decoration:
                                                      const BoxDecoration(
                                                        color:
                                                            DriverColors.navy,
                                                        shape: BoxShape.circle,
                                                      ),
                                                  alignment: Alignment.center,
                                                  child: const Icon(
                                                    Icons.mic_none_rounded,
                                                    size: 30,
                                                    color: DriverColors.orange,
                                                  ),
                                                ),
                                              ),
                                              const SizedBox(height: 10),
                                              const Text(
                                                'Giữ để nói',
                                                style: TextStyle(
                                                  fontSize: 17,
                                                  fontWeight: FontWeight.w800,
                                                  color:
                                                      DriverColors.textPrimary,
                                                ),
                                              ),
                                              const SizedBox(height: 3),
                                              const Text(
                                                'Tối đa 2 phút • Không cần gõ chữ',
                                                textAlign: TextAlign.center,
                                                style: TextStyle(
                                                  fontSize: 13,
                                                  color: DriverColors.textMuted,
                                                  fontWeight: FontWeight.w500,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: 12),
                                    Row(
                                      children: [
                                        Expanded(
                                          child: _smallActionBtn(
                                            key: const ValueKey(
                                              'feedback_attach_photo_btn',
                                            ),
                                            icon: Icons.camera_alt_outlined,
                                            label: 'Chụp ảnh kèm',
                                            onTap: () =>
                                                showDriverFeatureInProgress(
                                                  context,
                                                  'Chụp ảnh kèm góp ý',
                                                ),
                                          ),
                                        ),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: _smallActionBtn(
                                            key: const ValueKey(
                                              'feedback_type_text_btn',
                                            ),
                                            icon: Icons.keyboard_alt_outlined,
                                            label: 'Gõ chữ thêm',
                                            onTap: () =>
                                                showDriverFeatureInProgress(
                                                  context,
                                                  'Gõ nội dung góp ý',
                                                ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 12),

                              // Công tắc Gửi không ghi tên
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 14,
                                  vertical: 12,
                                ),
                                decoration: BoxDecoration(
                                  color: DriverColors.card,
                                  borderRadius: BorderRadius.circular(
                                    DriverRadius.card,
                                  ),
                                  border: Border.all(
                                    color: DriverColors.border,
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    const Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            'Gửi không ghi tên',
                                            style: TextStyle(
                                              fontSize: 15.5,
                                              fontWeight: FontWeight.w800,
                                              color: DriverColors.textPrimary,
                                            ),
                                          ),
                                          SizedBox(height: 2),
                                          Text(
                                            'Văn phòng không thấy tên, biển số, số điện thoại',
                                            style: TextStyle(
                                              fontSize: 13,
                                              color: DriverColors.textMuted,
                                              height: 1.35,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    Switch(
                                      key: const ValueKey(
                                        'feedback_anonymous_switch',
                                      ),
                                      value: _sendAnonymously,
                                      activeThumbColor: Colors.white,
                                      activeTrackColor: DriverColors.success,
                                      onChanged: (v) => setState(
                                        () => _sendAnonymously = v,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 12),

                              // Khung thông tin bảo mật HCNS
                              Container(
                                padding: const EdgeInsets.all(14),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFEEF3F8),
                                  borderRadius: BorderRadius.circular(14),
                                  border: Border.all(
                                    color: DriverColors.border,
                                  ),
                                ),
                                child: const Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Padding(
                                      padding: EdgeInsets.only(top: 1),
                                      child: Icon(
                                        Icons.shield_outlined,
                                        size: 20,
                                        color: DriverColors.navy,
                                      ),
                                    ),
                                    SizedBox(width: 10),
                                    Expanded(
                                      child: Text(
                                        'Phòng HCNS nhận trực tiếp (điều phối không xem). Công ty trả lời trong 3 ngày làm việc.',
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w600,
                                          color: DriverColors.textPrimary,
                                          height: 1.38,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),

                          // Nút gửi chính
                          Padding(
                            padding: const EdgeInsets.only(top: 18),
                            child: SafeArea(
                              top: false,
                              child: DriverPrimaryActionButton(
                                key: const ValueKey('feedback_submit_btn'),
                                label: 'Gửi tâm sự, góp ý',
                                icon: Icons.send_outlined,
                                minHeight: 62,
                                onTap: () => showDriverFeatureInProgress(
                                  context,
                                  'Gửi tâm sự, góp ý',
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

  Widget _smallActionBtn({
    required Key key,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return Material(
      key: key,
      color: DriverColors.card,
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 48),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: DriverColors.border, width: 1.4),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 18, color: DriverColors.navy),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: DriverColors.textPrimary,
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
