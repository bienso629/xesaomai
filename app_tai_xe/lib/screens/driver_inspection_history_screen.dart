import 'dart:io';
import 'package:flutter/material.dart';
import '../widgets/center_loading_overlay.dart';
import 'package:provider/provider.dart';
import '../services/admin_service.dart';
import '../services/app_state.dart';
import '../config/api_config.dart';
import '../theme/driver_mobile_theme.dart';

class DriverInspectionHistoryScreen extends StatefulWidget {
  final Future<List<dynamic>> Function({String? plateNumber, String? date})?
      fetchInspectionsOverride;

  const DriverInspectionHistoryScreen({
    super.key,
    this.fetchInspectionsOverride,
  });

  @override
  State<DriverInspectionHistoryScreen> createState() => _DriverInspectionHistoryScreenState();
}

class _DriverInspectionHistoryScreenState extends State<DriverInspectionHistoryScreen> {
  bool _isLoading = true;
  List<dynamic> _inspections = [];
  Map<String, dynamic>? _selectedRecord;
  DateTime? _filterDate;
  final TextEditingController _dateCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _loadHistory();
  }

  @override
  void dispose() {
    _dateCtrl.dispose();
    super.dispose();
  }

  /// [silent] = true khi kéo để làm mới: giữ nguyên danh sách, chỉ hiện vòng xoay của RefreshIndicator.
  Future<void> _loadHistory({bool silent = false}) async {
    if (!silent) setState(() => _isLoading = true);
    final String? dateStr = _filterDate != null
        ? "${_filterDate!.year.toString().padLeft(4, '0')}-${_filterDate!.month.toString().padLeft(2, '0')}-${_filterDate!.day.toString().padLeft(2, '0')}"
        : null;

    final data = await (widget.fetchInspectionsOverride ??
        AdminService.fetchInspections)(date: dateStr);

    if (mounted) {
      final state = context.read<AppState>();
      final myUserId = state.currentUserId;
      final myUsername = state.currentUsername?.trim().toLowerCase() ?? '';

      // Lọc danh sách lượt chụp của chính tài xế đang đăng nhập
      final myInspections = data.where((item) {
        if (item is! Map) return false;
        final driverId = item['driver_id'];
        final driverUsername = (item['driver_username'] ?? '').toString().trim().toLowerCase();
        if (myUserId != null && driverId != null && driverId == myUserId) {
          return true;
        }
        if (myUsername.isNotEmpty && driverUsername == myUsername) {
          return true;
        }
        return false;
      }).toList();

      setState(() {
        _inspections = myInspections;
        if (_inspections.isNotEmpty) {
          // Giữ record đang chọn nếu còn trong list, ngược lại lấy record đầu tiên
          if (_selectedRecord != null) {
            final exists = _inspections.firstWhere((it) => it['id'] == _selectedRecord?['id'], orElse: () => null);
            _selectedRecord = exists != null ? (exists as Map<String, dynamic>) : (_inspections.first as Map<String, dynamic>);
          } else {
            _selectedRecord = _inspections.first as Map<String, dynamic>;
          }
        } else {
          _selectedRecord = null;
        }
        _isLoading = false;
      });
    }
  }

  Widget _buildSafeImage(String url) {
    if (url.startsWith('http://') || url.startsWith('https://')) {
      return Image.network(url, fit: BoxFit.cover, errorBuilder: (ctx, err, stack) => _buildPlaceholderIcon());
    } else {
      final file = File(url);
      if (file.existsSync()) {
        return Image.file(file, fit: BoxFit.cover, errorBuilder: (ctx, err, stack) => _buildPlaceholderIcon());
      }
      final fullUrl = url.startsWith('http') ? url : '${ApiConfig.host}/${url.startsWith('/') ? url.substring(1) : url}';
      return Image.network(fullUrl, fit: BoxFit.cover, errorBuilder: (ctx, err, stack) => _buildPlaceholderIcon());
    }
  }

  Widget _buildPlaceholderIcon() {
    return Container(
      color: Colors.blueGrey.shade50,
      child: Center(child: Icon(Icons.image, size: 36, color: Colors.blueGrey.shade300)),
    );
  }

  void _showFullPhotoDialog(String title, String url) {
    showDialog(
      context: context,
      builder: (ctx) => Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        constraints: const BoxConstraints(maxWidth: 850),
        child: Container(
          width: 850,
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                  IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(ctx)),
                ],
              ),
              const SizedBox(height: 12),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 560),
                child: ClipRRect(borderRadius: BorderRadius.circular(4), child: _buildSafeImage(url)),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildStatusBadge(String? status) {
    String label = "Đang kiểm tra";
    Color bg = DriverColors.warningBg;
    Color fg = DriverColors.warning;
    Color border = DriverColors.warningBorder;

    switch (status) {
      case 'approved':
        label = "Đã Phê Duyệt";
        bg = DriverColors.successBg;
        fg = DriverColors.success;
        border = DriverColors.successBorder;
        break;
      case 'rejected':
        label = "Yêu Cầu Chụp Lại";
        bg = DriverColors.dangerBg;
        fg = DriverColors.danger;
        border = DriverColors.dangerBorder;
        break;
      case 'monitored':
        label = "Theo Dõi Kỹ Thuật";
        bg = DriverColors.infoBg;
        fg = DriverColors.info;
        border = DriverColors.infoBorder;
        break;
      case 'none':
      case 'ignored':
        label = "Hợp Lệ Tự Động";
        bg = DriverColors.successBg;
        fg = DriverColors.success;
        border = DriverColors.successBorder;
        break;
      default:
        label = "Chờ Duyệt";
        bg = DriverColors.warningBg;
        fg = DriverColors.warning;
        border = DriverColors.warningBorder;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(DriverRadius.chip),
        border: Border.all(color: border, width: 1),
      ),
      child: Text(
        label,
        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: fg),
      ),
    );
  }

  Widget _buildPhotoThumbnail(String title, String? url, IconData icon) {
    final bool hasPhoto = url != null && url.isNotEmpty;

    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: DriverColors.surfaceSubtle,
        borderRadius: BorderRadius.circular(DriverRadius.inner),
        border: Border.all(color: DriverColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            color: const Color(0xFFEDF1F7),
            child: Row(
              children: [
                Icon(icon, size: 15, color: DriverColors.navy),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    title,
                    style: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: DriverColors.textPrimary,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: hasPhoto
                ? InkWell(
                    mouseCursor: SystemMouseCursors.click,
                    onTap: () => _showFullPhotoDialog(title, url),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        _buildSafeImage(url),
                        Positioned(
                          right: 6,
                          bottom: 6,
                          child: Container(
                            padding: const EdgeInsets.all(5),
                            decoration: BoxDecoration(
                              color: DriverColors.navy.withValues(alpha: 0.78),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: const Icon(
                              Icons.zoom_in_rounded,
                              size: 16,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ],
                    ),
                  )
                : const Center(
                    child: Padding(
                      padding: EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              Icons.no_photography_outlined,
                              size: 24,
                              color: DriverColors.textMuted,
                            ),
                            SizedBox(height: 3),
                            Text(
                              "Chưa có ảnh",
                              style: TextStyle(
                                fontSize: 12,
                                color: DriverColors.textMuted,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  bool _isRetakeRequested(Map<String, dynamic> record) {
    return (record['flag_status'] ?? '').toString().trim().toLowerCase() ==
        'rejected';
  }

  Widget _buildRejectedHiddenNotice({required bool embedded}) {
    final box = Container(
      key: const Key('driver_inspection_rejected_photos_hidden'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 22),
      decoration: BoxDecoration(
        color: DriverColors.dangerBg,
        borderRadius: BorderRadius.circular(DriverRadius.inner),
        border: Border.all(color: DriverColors.dangerBorder, width: 1.2),
      ),
      child: const Column(
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.hide_image_outlined,
            size: 40,
            color: DriverColors.danger,
          ),
          SizedBox(height: 10),
          Text(
            "5 ảnh chụp chưa đạt yêu cầu",
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 15.5,
              fontWeight: FontWeight.w800,
              color: DriverColors.danger,
            ),
          ),
          SizedBox(height: 6),
          Text(
            "Lượt kiểm tra này bị Yêu cầu chụp lại. Vui lòng chụp lại đủ 5 ảnh mới.",
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13.5,
              color: DriverColors.textSecondary,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
    final padded = Padding(padding: const EdgeInsets.all(14), child: box);
    return embedded ? padded : Expanded(child: padded);
  }

  Widget _buildRecordDetail(Map<String, dynamic> record, {bool embedded = false}) {
    final plate = record['plate_number'] ?? 'Không rõ';
    final date = record['check_date'] ?? 'Không rõ';
    final completedAt = record['completed_at'] ?? '';
    final kmOcr = record['km_ocr'];
    final kmConfirmed = record['km_confirmed'];
    final status = record['flag_status'];
    final reason = record['flag_reason'] ?? '';
    final isRejected = _isRetakeRequested(record);

    return Card(
      elevation: 0,
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      color: DriverColors.card,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(DriverRadius.card),
        side: const BorderSide(color: DriverColors.border, width: 1.2),
      ),
      child: Column(
        mainAxisSize: embedded ? MainAxisSize.min : MainAxisSize.max,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.all(14),
            decoration: const BoxDecoration(
              color: Color(0xFFEDF2F8),
              border: Border(
                bottom: BorderSide(color: DriverColors.borderSoft),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      "Xe: $plate",
                      style: const TextStyle(
                        fontSize: 16.5,
                        fontWeight: FontWeight.w800,
                        color: DriverColors.navy,
                        fontFeatures: DriverTypography.tabular,
                      ),
                    ),
                    _buildStatusBadge(status),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 5,
                      ),
                      decoration: BoxDecoration(
                        color: DriverColors.card,
                        borderRadius: BorderRadius.circular(DriverRadius.chip),
                        border: Border.all(color: DriverColors.border),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.speed_rounded,
                            size: 16,
                            color: DriverColors.navy,
                          ),
                          const SizedBox(width: 5),
                          Text(
                            "ODO: ${kmConfirmed ?? kmOcr ?? '--'} km",
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w800,
                              color: DriverColors.textPrimary,
                              fontFeatures: DriverTypography.tabular,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  "Ngày kiểm tra: $date ${completedAt.toString().length >= 16 ? '• Lúc: ${completedAt.toString().substring(11, 16)}' : ''}",
                  style: const TextStyle(
                    fontSize: 13,
                    color: DriverColors.textSecondary,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
          if (reason.isNotEmpty)
            Container(
              margin: const EdgeInsets.fromLTRB(14, 12, 14, 0),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: DriverColors.warningBg,
                borderRadius: BorderRadius.circular(DriverRadius.inner),
                border: Border.all(color: DriverColors.warningBorder),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(
                    Icons.info_outline_rounded,
                    size: 19,
                    color: DriverColors.warning,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      "Ghi chú điều hành: $reason",
                      style: const TextStyle(
                        fontSize: 13.5,
                        color: DriverColors.warning,
                        fontWeight: FontWeight.w600,
                        height: 1.35,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (isRejected)
            _buildRejectedHiddenNotice(embedded: embedded)
          else
            Builder(
              builder: (_) {
                final grid = Padding(
                  padding: const EdgeInsets.all(14),
                  child: LayoutBuilder(
                    builder: (ctx, constraints) {
                      final isSmall = constraints.maxWidth < 600;
                      return GridView.count(
                        shrinkWrap: embedded,
                        physics: embedded ? const NeverScrollableScrollPhysics() : null,
                        crossAxisCount: isSmall ? 2 : 3,
                        crossAxisSpacing: 10,
                        mainAxisSpacing: 10,
                        childAspectRatio: isSmall ? 1.15 : 1.25,
                        children: [
                          _buildPhotoThumbnail("1. Đầu xe", record['img_front_underbody'], Icons.directions_car_outlined),
                          _buildPhotoThumbnail("2. Hông phải xe", record['img_right_side'], Icons.view_column_outlined),
                          _buildPhotoThumbnail("3. Đuôi Mooc", record['img_rear_underbody'], Icons.rv_hookup_outlined),
                          _buildPhotoThumbnail("4. Hông trái xe", record['img_left_side'], Icons.compare_arrows_outlined),
                          _buildPhotoThumbnail("5. Taplô", record['img_dashboard'], Icons.speed),
                        ],
                      );
                    },
                  ),
                );
                return embedded ? grid : Expanded(child: grid);
              },
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final mediaWidth = MediaQuery.of(context).size.width;
    final isDesktop = mediaWidth >= 1000;

    return Theme(
      data: DriverMobileTheme.apply(Theme.of(context)),
      child: Scaffold(
        backgroundColor: DriverColors.bg,
        body: Column(
          children: [
            // Nội dung hiển thị
            Expanded(
              child: _isLoading
                  ? const CenterLoadingBox(
                      message: 'Đang tải lịch sử kiểm tra xe...',
                    )
                  : _inspections.isEmpty
                  ? RefreshIndicator(
                      color: DriverColors.navy,
                      onRefresh: () => _loadHistory(silent: true),
                      child: LayoutBuilder(
                        builder: (ctx, constraints) => SingleChildScrollView(
                          physics: const AlwaysScrollableScrollPhysics(),
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              minHeight: constraints.maxHeight,
                            ),
                            child: Center(
                              child: Padding(
                                padding: const EdgeInsets.all(24),
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    const Icon(
                                      Icons.history_toggle_off_rounded,
                                      size: 54,
                                      color: DriverColors.textMuted,
                                    ),
                                    const SizedBox(height: 12),
                                    const Text(
                                      "Chưa có dữ liệu hình chụp kiểm tra xe nào.",
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        fontSize: 16,
                                        fontWeight: FontWeight.w800,
                                        color: DriverColors.textPrimary,
                                      ),
                                    ),
                                    const SizedBox(height: 6),
                                    const Text(
                                      "Các bức ảnh chụp bàn giao ca của bạn sẽ được hiển thị lưu trữ tại đây.",
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        fontSize: 14,
                                        color: DriverColors.textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    )
                  : isDesktop
                  ? Padding(
                      padding: const EdgeInsets.all(14),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          // Danh sách các lượt chụp bên trái
                          SizedBox(
                            width: 330,
                            child: Card(
                              elevation: 0,
                              margin: EdgeInsets.zero,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(
                                  DriverRadius.card,
                                ),
                                side: const BorderSide(
                                  color: DriverColors.border,
                                ),
                              ),
                              child: RefreshIndicator(
                                color: DriverColors.navy,
                                onRefresh: () => _loadHistory(silent: true),
                                child: ListView.separated(
                                  physics:
                                      const AlwaysScrollableScrollPhysics(),
                                  itemCount: _inspections.length,
                                  separatorBuilder: (ctx, index) =>
                                      const Divider(
                                        height: 1,
                                        color: DriverColors.borderSoft,
                                      ),
                                  itemBuilder: (ctx, index) {
                                    final item =
                                        _inspections[index]
                                            as Map<String, dynamic>;
                                    final isSelected =
                                        _selectedRecord?['id'] == item['id'];
                                    final plate =
                                        item['plate_number'] ?? 'Không rõ';
                                    final date = item['check_date'] ?? '';
                                    final status = item['flag_status'];

                                    return ListTile(
                                      dense: true,
                                      selected: isSelected,
                                      selectedTileColor: DriverColors.infoBg,
                                      onTap: () {
                                        setState(() {
                                          _selectedRecord = item;
                                        });
                                      },
                                      title: Row(
                                        mainAxisAlignment:
                                            MainAxisAlignment.spaceBetween,
                                        children: [
                                          Expanded(
                                            child: Text(
                                              plate,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontWeight: FontWeight.w800,
                                                fontSize: 14.5,
                                                color: isSelected
                                                    ? DriverColors.navy
                                                    : DriverColors.textPrimary,
                                              ),
                                            ),
                                          ),
                                          const SizedBox(width: 6),
                                          _buildStatusBadge(status),
                                        ],
                                      ),
                                      subtitle: Padding(
                                        padding: const EdgeInsets.only(top: 4),
                                        child: Text(
                                          "Ngày: $date",
                                          style: const TextStyle(
                                            fontSize: 12.5,
                                            color: DriverColors.textMuted,
                                          ),
                                        ),
                                      ),
                                    );
                                  },
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          // Khung chi tiết 5 bức ảnh bên phải
                          Expanded(
                            child: _selectedRecord != null
                                ? _buildRecordDetail(_selectedRecord!)
                                : const SizedBox(),
                          ),
                        ],
                      ),
                    )
                  : RefreshIndicator(
                      color: DriverColors.navy,
                      onRefresh: () => _loadHistory(silent: true),
                      child: ListView.builder(
                        physics: const AlwaysScrollableScrollPhysics(),
                        padding: const EdgeInsets.all(14),
                        itemCount: _inspections.length,
                        itemBuilder: (ctx, index) {
                          final item =
                              _inspections[index] as Map<String, dynamic>;
                          return Container(
                            margin: const EdgeInsets.only(bottom: 14),
                            child: _buildRecordDetail(item, embedded: true),
                          );
                        },
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
