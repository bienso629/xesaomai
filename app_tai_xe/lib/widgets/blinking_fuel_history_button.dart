import 'package:flutter/material.dart';

/// Chuẩn hóa biển số xe để đối chiếu chính xác giữa danh sách phương tiện
/// và danh sách đề xuất đổ dầu (bỏ dấu gạch ngang, dấu chấm, khoảng trắng).
String normalizeFuelPlateKey(String raw) {
  return raw.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
}

/// Đếm số đề xuất đổ dầu đang ở trạng thái chờ duyệt (`pending`) theo từng biển số xe.
Map<String, int> countPendingFuelRequestsByPlate(
  Iterable<dynamic> fuelRequests,
) {
  final counts = <String, int>{};
  for (final item in fuelRequests) {
    if (item is! Map) continue;
    final status = (item['status'] ?? '').toString().trim().toLowerCase();
    if (status != 'pending') continue;
    final key = normalizeFuelPlateKey((item['plate_number'] ?? '').toString());
    if (key.isEmpty) continue;
    counts[key] = (counts[key] ?? 0) + 1;
  }
  return counts;
}

/// Nút "Lịch sử dầu" trong bảng Quản lý Đội xe & Phương tiện.
/// - Bình thường (`pendingCount == 0`): nút viền cam chuẩn bảng dữ liệu (`height: 32`, `rounded-sm`).
/// - Khi xe đang có đề xuất đổ dầu chờ duyệt (`pendingCount > 0`): nhấp nháy (blink)
///   đỏ-cam nổi bật kèm số lượng đề xuất để Admin/Quản lý nhận diện ngay lập tức.
class BlinkingFuelHistoryButton extends StatefulWidget {
  final String plateNumber;
  final int pendingCount;
  final VoidCallback onPressed;

  const BlinkingFuelHistoryButton({
    super.key,
    required this.plateNumber,
    required this.pendingCount,
    required this.onPressed,
  });

  @override
  State<BlinkingFuelHistoryButton> createState() =>
      _BlinkingFuelHistoryButtonState();
}

class _BlinkingFuelHistoryButtonState extends State<BlinkingFuelHistoryButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _pulse;

  bool get _hasPending => widget.pendingCount > 0;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 650),
    );
    _pulse = CurvedAnimation(
      parent: _controller,
      curve: Curves.easeInOut,
    );
    if (_hasPending) {
      _controller.repeat(reverse: true);
    }
  }

  @override
  void didUpdateWidget(covariant BlinkingFuelHistoryButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    final hadPending = oldWidget.pendingCount > 0;
    if (_hasPending && !hadPending) {
      _controller.repeat(reverse: true);
    } else if (!_hasPending && hadPending) {
      _controller.stop();
      _controller.reset();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_hasPending) {
      return OutlinedButton.icon(
        style: OutlinedButton.styleFrom(
          foregroundColor: Colors.orange.shade900,
          side: BorderSide(color: Colors.orange.shade300),
          padding: const EdgeInsets.symmetric(horizontal: 8),
          minimumSize: const Size(0, 32),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(4),
          ),
        ),
        icon: const Icon(
          Icons.local_gas_station_outlined,
          size: 14,
        ),
        label: const Text(
          "Lịch sử dầu",
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.bold,
          ),
        ),
        onPressed: widget.onPressed,
      );
    }

    final badgeText =
        widget.pendingCount > 9 ? '9+' : '${widget.pendingCount}';

    return Tooltip(
      message:
          "Xe ${widget.plateNumber} đang có ${widget.pendingCount} yêu cầu đổ dầu chờ duyệt — Bấm để xem và duyệt",
      child: AnimatedBuilder(
        animation: _pulse,
        builder: (context, _) {
          final t = _pulse.value;
          final bgColor = Color.lerp(
            Colors.red.shade600,
            Colors.amber.shade100,
            t,
          )!;
          final fgColor = Color.lerp(
            Colors.white,
            Colors.red.shade900,
            t,
          )!;
          final borderColor = Color.lerp(
            Colors.red.shade800,
            Colors.deepOrange.shade600,
            t,
          )!;
          final badgeBg = Color.lerp(
            Colors.white,
            Colors.red.shade700,
            t,
          )!;
          final badgeFg = Color.lerp(
            Colors.red.shade700,
            Colors.white,
            t,
          )!;
          final glowAlpha = (1.0 - t) * 0.45;

          return DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(4),
              boxShadow: glowAlpha > 0.02
                  ? [
                      BoxShadow(
                        color: Colors.red.shade500.withValues(alpha: glowAlpha),
                        blurRadius: 8,
                        spreadRadius: 0.8,
                      ),
                    ]
                  : const [],
            ),
            child: OutlinedButton(
              style: OutlinedButton.styleFrom(
                backgroundColor: bgColor,
                foregroundColor: fgColor,
                side: BorderSide(color: borderColor, width: 1.4),
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: const Size(0, 32),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
              onPressed: widget.onPressed,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.local_gas_station,
                    size: 14,
                    color: fgColor,
                  ),
                  const SizedBox(width: 5),
                  Text(
                    "Lịch sử dầu",
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.bold,
                      color: fgColor,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: badgeBg,
                      borderRadius: BorderRadius.circular(3),
                    ),
                    child: Text(
                      badgeText,
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                        color: badgeFg,
                        height: 1.1,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
