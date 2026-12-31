import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../services/app_state.dart';
import '../services/admin_service.dart';
import '../theme/driver_mobile_theme.dart';
import '../widgets/driver_mobile_components.dart';

class NotificationsScreen extends StatefulWidget {
  const NotificationsScreen({super.key});

  @override
  State<NotificationsScreen> createState() => _NotificationsScreenState();
}

class _NotificationsScreenState extends State<NotificationsScreen> {
  String _filterGroup = 'ALL'; // ALL, UNREAD, ALERT, TRIP, FUEL, REST, INSPECTION
  bool _isLoading = true;
  List<dynamic> _inspections = [];
  List<dynamic> _orders = [];
  List<dynamic> _fuelRequests = [];
  List<dynamic> _breakdowns = [];
  List<dynamic> _restRequests = [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadData();
    });
  }

  Future<void> _loadData() async {
    setState(() => _isLoading = true);
    try {
      final results = await Future.wait([
        AdminService.fetchInspections(),
        AdminService.fetchOrdersOrNull(),
        AdminService.fetchFuelRequests(limit: 50),
        AdminService.fetchBreakdowns(limit: 80),
        AdminService.fetchRestRequests(limit: 50),
      ]);
      if (mounted) {
        final state = context.read<AppState>();
        await state.ensureReadNotificationsLoaded();
        setState(() {
          _inspections = results[0] ?? [];
          _orders = results[1] ?? [];
          _fuelRequests = results[2] ?? [];
          _breakdowns = results[3] ?? [];
          _restRequests = results[4] ?? [];
          _isLoading = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  DateTime _parseTime(dynamic v) {
    if (v == null) return DateTime.fromMillisecondsSinceEpoch(0);
    if (v is DateTime) return v;
    try {
      return DateTime.parse(v.toString());
    } catch (_) {
      return DateTime.fromMillisecondsSinceEpoch(0);
    }
  }

  String _formatTimeAgo(DateTime dt) {
    if (dt.millisecondsSinceEpoch == 0) return '';
    final diff = DateTime.now().difference(dt);
    if (diff.inMinutes < 1) return 'Vừa xong';
    if (diff.inMinutes < 60) return '${diff.inMinutes} phút trước';
    if (diff.inHours < 24) return '${diff.inHours} giờ trước';
    return '${diff.inDays} ngày trước';
  }

  bool _isManagementUser(AppState state) {
    final username = (state.currentUsername ?? '').trim().toLowerCase();
    if (username == 'admin') return true;
    return state.userRoles.any(
      (r) => ['admin', 'manager', 'dispatcher'].contains(r.toLowerCase()),
    );
  }

  bool _matchesDriverScope(
    AppState state, {
    String plate = '',
    dynamic driverId,
    String driverUsername = '',
  }) {
    final myPlate = state.selectedPlate.trim().toUpperCase();
    final itemPlate = plate.trim().toUpperCase();
    if (myPlate.isNotEmpty && itemPlate.isNotEmpty && itemPlate == myPlate) {
      return true;
    }
    final myId = state.currentUserId;
    if (myId != null &&
        driverId != null &&
        int.tryParse(driverId.toString()) == myId) {
      return true;
    }
    final myUsername = (state.currentUsername ?? '').trim().toLowerCase();
    if (myUsername.isNotEmpty &&
        driverUsername.trim().toLowerCase() == myUsername) {
      return true;
    }
    return false;
  }

  List<Map<String, dynamic>> _collectNotifications(AppState state) {
    final reports = <Map<String, dynamic>>[];
    final bool isManager = _isManagementUser(state);

    // 1. Kiểm tra xe 8 ảnh
    for (final item in _inspections) {
      if (item is! Map) continue;
      final plate = (item['plate_number'] ?? 'Chưa rõ xe').toString();
      if (!isManager &&
          !_matchesDriverScope(
            state,
            plate: plate,
            driverId: item['driver_id'],
            driverUsername: (item['driver_username'] ?? '').toString(),
          )) {
        continue;
      }
      final driverName = (item['driver_name'] ?? item['driver_username'] ?? 'Tài xế').toString();
      final flagStatus = (item['flag_status'] ?? 'pending').toString();
      final dt = _parseTime(item['completed_at'] ?? item['created_at']);
      final notifId = 'insp_${item['id']}_$flagStatus';

      String statusLabel = 'Đã gửi đủ 5 ảnh kiểm tra xe (tự động đạt)';
      Color badgeColor = Colors.blue.shade700;
      IconData iconData = Icons.fact_check_rounded;

      if (flagStatus == 'approved') {
        statusLabel = 'Đạt chuẩn rà soát tuần (Đã duyệt)';
        badgeColor = Colors.green.shade700;
        iconData = Icons.check_circle_rounded;
      } else if (flagStatus == 'rejected') {
        statusLabel = 'Yêu cầu chụp lại 5 ảnh kiểm tra xe';
        badgeColor = Colors.red.shade700;
        iconData = Icons.error_rounded;
      }

      reports.add({
        'id': notifId,
        'group': flagStatus == 'rejected' ? 'ALERT' : 'INSPECTION',
        'type': 'INSPECTION',
        'plate': plate,
        'driver_name': driverName,
        'title': statusLabel,
        'description': (item['flag_reason'] ?? '').toString(),
        'time': dt,
        'time_label': _formatTimeAgo(dt),
        'icon': iconData,
        'color': badgeColor,
      });
    }

    // 2. Báo hỏng sự cố
    for (final item in _breakdowns) {
      if (item is! Map) continue;
      final plate = (item['plate_number'] ?? '').toString();
      if (!isManager &&
          !_matchesDriverScope(
            state,
            plate: plate,
            driverId: item['driver_id'],
            driverUsername: (item['driver_username'] ?? '').toString(),
          )) {
        continue;
      }
      final driverName = (item['driver_name'] ?? 'Tài xế').toString();
      final category = (item['category'] ?? 'Sự cố xe').toString();
      final dt = _parseTime(item['created_at']);
      final notifId = 'breakdown_${item['id']}_${item['decision'] ?? 'pending'}';

      reports.add({
        'id': notifId,
        'group': 'ALERT',
        'type': 'BREAKDOWN',
        'plate': plate,
        'driver_name': driverName,
        'breakdown_category': category,
        'breakdown_description': (item['description'] ?? '').toString(),
        'title': 'Báo hỏng xe: $category',
        'description': (item['description'] ?? '').toString(),
        'time': dt,
        'time_label': _formatTimeAgo(dt),
        'icon': Icons.car_crash_rounded,
        'color': Colors.red.shade700,
      });
    }

    // 3. Báo nghỉ
    for (final item in _restRequests) {
      if (item is! Map) continue;
      final plate = (item['plate_number'] ?? '').toString();
      if (!isManager &&
          !_matchesDriverScope(
            state,
            plate: plate,
            driverId: item['driver_id'],
            driverUsername: (item['driver_username'] ?? '').toString(),
          )) {
        continue;
      }
      final driverName = (item['driver_name'] ?? 'Tài xế').toString();
      final status = (item['status'] ?? 'pending').toString();
      final dt = _parseTime(item['created_at']);
      final notifId = 'rest_${item['id']}_$status';

      reports.add({
        'id': notifId,
        'group': 'REST',
        'type': 'REST_REQUEST',
        'plate': plate,
        'driver_name': driverName,
        'title': status == 'approved'
            ? 'Báo nghỉ: Đã được duyệt'
            : (status == 'rejected' ? 'Báo nghỉ: Bị từ chối' : 'Đơn Báo nghỉ mới'),
        'description': (item['reason'] ?? '').toString(),
        'time': dt,
        'time_label': _formatTimeAgo(dt),
        'icon': Icons.event_busy_rounded,
        'color': status == 'approved' ? Colors.green.shade700 : Colors.amber.shade800,
      });
    }

    // 4. Đơn hàng
    for (final item in _orders) {
      if (item is! Map) continue;
      final plate = (item['plate_number'] ?? '').toString();
      if (!isManager &&
          !_matchesDriverScope(
            state,
            plate: plate,
            driverId: item['driver_id'],
            driverUsername: (item['driver_username'] ?? '').toString(),
          )) {
        continue;
      }
      final orderCode = (item['order_code'] ?? item['id'] ?? '').toString();
      final status = (item['status'] ?? '').toString();
      final dt = _parseTime(item['updated_at'] ?? item['created_at']);
      final notifId = 'order_${item['id']}_$status';

      reports.add({
        'id': notifId,
        'group': 'TRIP',
        'type': 'ORDER',
        'plate': plate,
        'driver_name': (item['driver_name'] ?? '').toString(),
        'title': 'Đơn hàng #$orderCode: $status',
        'description': (item['delivery_address'] ?? item['pickup_address'] ?? '').toString(),
        'time': dt,
        'time_label': _formatTimeAgo(dt),
        'icon': Icons.local_shipping_rounded,
        'color': const Color(0xFF1B3358),
      });
    }

    // 5. Đổ dầu
    for (final item in _fuelRequests) {
      if (item is! Map) continue;
      final plate = (item['plate_number'] ?? '').toString();
      if (!isManager &&
          !_matchesDriverScope(
            state,
            plate: plate,
            driverId: item['driver_id'],
            driverUsername: (item['driver_username'] ?? '').toString(),
          )) {
        continue;
      }
      final status = (item['status'] ?? '').toString();
      final dt = _parseTime(item['created_at']);
      final notifId = 'fuel_${item['id']}_$status';

      reports.add({
        'id': notifId,
        'group': 'FUEL',
        'type': 'FUEL',
        'plate': plate,
        'driver_name': (item['driver_name'] ?? '').toString(),
        'title': 'Đề xuất đổ dầu (${item['requested_liters'] ?? 0}L)',
        'description': (item['note'] ?? '').toString(),
        'time': dt,
        'time_label': _formatTimeAgo(dt),
        'icon': Icons.local_gas_station_rounded,
        'color': Colors.teal.shade700,
      });
    }

    reports.sort((a, b) => (b['time'] as DateTime).compareTo(a['time'] as DateTime));
    return reports;
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final notifs = _collectNotifications(state);
    final unreadList = notifs.where((item) => !state.isNotificationRead((item['id'] ?? '').toString())).toList();
    final unreadCount = unreadList.length;

    final filtered = notifs.where((item) {
      if (_filterGroup == 'UNREAD') {
        return !state.isNotificationRead((item['id'] ?? '').toString());
      }
      if (_filterGroup == 'ALERT') return item['group'] == 'ALERT';
      if (_filterGroup == 'TRIP') return item['group'] == 'TRIP';
      if (_filterGroup == 'FUEL') return item['group'] == 'FUEL';
      if (_filterGroup == 'REST') return item['group'] == 'REST';
      if (_filterGroup == 'INSPECTION') return item['group'] == 'INSPECTION';
      return true;
    }).toList();

    return Theme(
      data: DriverMobileTheme.apply(Theme.of(context)),
      child: Scaffold(
        backgroundColor: DriverColors.bg,
        body: Column(
          children: [
            DriverSubScreenHeader(
              title: 'Thông báo',
              eyebrow: unreadCount > 0
                  ? '$unreadCount TIN CHƯA ĐỌC'
                  : 'TẤT CẢ TIN ĐÃ ĐỌC',
              onBack: () => Navigator.of(context).pop(),
              actions: [
                if (unreadCount > 0)
                  TextButton(
                    onPressed: () {
                      final ids = notifs.map((n) => (n['id'] ?? '').toString());
                      state.markAllNotificationsRead(ids);
                    },
                    child: const Text(
                      'Đọc tất cả',
                      style: TextStyle(
                        color: DriverColors.orange,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
              ],
            ),
            Expanded(
              child: _isLoading
                  ? const Center(
                      child: CircularProgressIndicator(color: DriverColors.navy),
                    )
                  : RefreshIndicator(
                      onRefresh: _loadData,
                      child: Column(
                        children: [
                          // Thanh bộ lọc ngang
                  Container(
                    color: Colors.white,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          _buildFilterChip('ALL', 'Tất cả (${notifs.length})'),
                          const SizedBox(width: 8),
                          _buildFilterChip('UNREAD', 'Chưa đọc ($unreadCount)', isWarning: unreadCount > 0),
                          const SizedBox(width: 8),
                          _buildFilterChip('ALERT', 'Sự cố / Cảnh báo', isDanger: true),
                          const SizedBox(width: 8),
                          _buildFilterChip('TRIP', 'Đơn hàng'),
                          const SizedBox(width: 8),
                          _buildFilterChip('FUEL', 'Đổ dầu'),
                          const SizedBox(width: 8),
                          _buildFilterChip('REST', 'Báo nghỉ'),
                          const SizedBox(width: 8),
                          _buildFilterChip('INSPECTION', 'Rà soát xe'),
                        ],
                      ),
                    ),
                  ),
                  const Divider(height: 1, color: Color(0xFFE2E8F0)),

                  // Danh sách thông báo
                  Expanded(
                    child: filtered.isEmpty
                        ? Center(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(
                                  Icons.notifications_off_outlined,
                                  size: 56,
                                  color: Colors.grey.shade400,
                                ),
                                const SizedBox(height: 12),
                                Text(
                                  _filterGroup == 'UNREAD'
                                      ? 'Không có thông báo chưa đọc nào.'
                                      : 'Không có thông báo nào trong mục này.',
                                  style: TextStyle(
                                    color: Colors.grey.shade600,
                                    fontSize: 14.5,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ],
                            ),
                          )
                        : ListView.separated(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            itemCount: filtered.length,
                            separatorBuilder: (ctx, i) => const Divider(
                              height: 1,
                              indent: 62,
                              endIndent: 12,
                              color: Color(0xFFE2E8F0),
                            ),
                            itemBuilder: (ctx, idx) {
                              final item = filtered[idx];
                              final String notifId = (item['id'] ?? '').toString();
                              final bool isRead = state.isNotificationRead(notifId);
                              final Color baseColor = item['color'] ?? const Color(0xFF1B3358);
                              final IconData icon = item['icon'] ?? Icons.notifications_rounded;
                              final String driver = (item['driver_name'] ?? '').toString().trim();
                              final String plate = (item['plate'] ?? '').toString().trim();
                              final String title = (item['title'] ?? '').toString().trim();
                              final String desc = (item['description'] ?? '').toString().trim();
                              final String time = (item['time_label'] ?? '').toString().trim();
                              final bool isAlert = item['group'] == 'ALERT';

                              final String metaLine = [
                                if (plate.isNotEmpty) plate,
                                if (driver.isNotEmpty) driver,
                              ].join(' • ');

                              final Color rowBg = !isRead
                                  ? (isAlert
                                      ? Colors.red.shade50.withValues(alpha: 0.6)
                                      : const Color(0xFFEFF6FF))
                                  : Colors.white;

                              return Material(
                                color: rowBg,
                                child: InkWell(
                                  onTap: () {
                                    if (!isRead) {
                                      state.markNotificationRead(notifId);
                                    }
                                    if (item['type'] == 'BREAKDOWN') {
                                      _showBreakdownDetailDialog(context, item);
                                    } else if (item['type'] == 'REST_REQUEST') {
                                      _showRestRequestDetailDialog(context, item);
                                    }
                                  },
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                                    child: Row(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        // Icon trạng thái
                                        Stack(
                                          clipBehavior: Clip.none,
                                          children: [
                                            Container(
                                              width: 38,
                                              height: 38,
                                              decoration: BoxDecoration(
                                                color: baseColor.withValues(alpha: isRead ? 0.08 : 0.16),
                                                borderRadius: BorderRadius.circular(8),
                                              ),
                                              child: Icon(
                                                icon,
                                                color: isRead ? baseColor.withValues(alpha: 0.65) : baseColor,
                                                size: 20,
                                              ),
                                            ),
                                            if (!isRead)
                                              Positioned(
                                                top: -2,
                                                right: -2,
                                                child: Container(
                                                  width: 8,
                                                  height: 8,
                                                  decoration: BoxDecoration(
                                                    color: isAlert ? Colors.red.shade600 : const Color(0xFFF5A400),
                                                    shape: BoxShape.circle,
                                                    border: Border.all(color: Colors.white, width: 1.5),
                                                  ),
                                                ),
                                              ),
                                          ],
                                        ),
                                        const SizedBox(width: 12),

                                        // Nội dung
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              Row(
                                                children: [
                                                  Expanded(
                                                    child: Text(
                                                      title,
                                                      style: TextStyle(
                                                        fontSize: 14.5,
                                                        fontWeight: isRead ? FontWeight.w500 : FontWeight.w700,
                                                        color: const Color(0xFF0F172A),
                                                      ),
                                                    ),
                                                  ),
                                                  if (time.isNotEmpty)
                                                    Text(
                                                      time,
                                                      style: TextStyle(
                                                        fontSize: 12,
                                                        color: Colors.grey.shade500,
                                                        fontWeight: FontWeight.w400,
                                                      ),
                                                    ),
                                                ],
                                              ),
                                              if (metaLine.isNotEmpty) ...[
                                                const SizedBox(height: 3),
                                                Text(
                                                  metaLine,
                                                  style: TextStyle(
                                                    fontSize: 12.5,
                                                    color: Colors.blueGrey.shade700,
                                                    fontWeight: FontWeight.w600,
                                                  ),
                                                ),
                                              ],
                                              if (desc.isNotEmpty) ...[
                                                const SizedBox(height: 4),
                                                Text(
                                                  desc,
                                                  maxLines: 2,
                                                  overflow: TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 13,
                                                    color: Colors.grey.shade700,
                                                    height: 1.35,
                                                  ),
                                                ),
                                              ],
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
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
        ],
      ),
    ),
  );
  }

  Widget _buildFilterChip(String key, String label, {bool isDanger = false, bool isWarning = false}) {
    final bool isSelected = _filterGroup == key;
    Color activeColor = const Color(0xFF0B1F3A);
    if (isDanger) activeColor = Colors.red.shade700;
    if (isWarning) activeColor = const Color(0xFFF5A400);

    return InkWell(
      onTap: () => setState(() => _filterGroup = key),
      borderRadius: BorderRadius.circular(20),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: isSelected ? activeColor : const Color(0xFFF8FAFC),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: isSelected ? activeColor : const Color(0xFFCBD5E1),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: isSelected ? FontWeight.w600 : FontWeight.w500,
            color: isSelected ? Colors.white : const Color(0xFF334155),
          ),
        ),
      ),
    );
  }

  void _showBreakdownDetailDialog(BuildContext context, Map<String, dynamic> item) {
    final plate = (item['plate'] ?? '').toString();
    final driver = (item['driver_name'] ?? 'Tài xế').toString();
    final category = (item['breakdown_category'] ?? 'Sự cố kỹ thuật').toString();
    final desc = (item['breakdown_description'] ?? item['description'] ?? '').toString().trim();
    final time = (item['time_label'] ?? '').toString();

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Row(
          children: [
            Icon(Icons.car_crash_rounded, color: Colors.red.shade700, size: 24),
            const SizedBox(width: 8),
            const Expanded(
              child: Text(
                'Chi tiết Báo hỏng sự cố',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Xe: $plate • $driver', style: const TextStyle(fontWeight: FontWeight.w600)),
            const SizedBox(height: 6),
            Text('Loại: $category', style: TextStyle(color: Colors.red.shade700, fontWeight: FontWeight.w500)),
            if (desc.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text('Mô tả: $desc'),
            ],
            if (time.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text('Thời gian: $time', style: TextStyle(color: Colors.grey.shade600, fontSize: 12)),
            ],
          ],
        ),
        actions: [
          ElevatedButton(
            onPressed: () => Navigator.of(ctx).pop(),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF0B1F3A),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
            child: const Text('Đóng'),
          ),
        ],
      ),
    );
  }

  void _showRestRequestDetailDialog(BuildContext context, Map<String, dynamic> item) {
    final plate = (item['plate'] ?? '').toString();
    final driver = (item['driver_name'] ?? 'Tài xế').toString();
    final reason = (item['description'] ?? '').toString().trim();
    final time = (item['time_label'] ?? '').toString();

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Row(
          children: [
            Icon(Icons.event_busy_rounded, color: Colors.amber.shade800, size: 24),
            const SizedBox(width: 8),
            const Expanded(
              child: Text(
                'Chi tiết Đơn Báo nghỉ',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Tài xế: $driver • Xe: $plate', style: const TextStyle(fontWeight: FontWeight.w600)),
            if (reason.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text('Lý do: $reason'),
            ],
            if (time.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text('Thời gian: $time', style: TextStyle(color: Colors.grey.shade600, fontSize: 12)),
            ],
          ],
        ),
        actions: [
          ElevatedButton(
            onPressed: () => Navigator.of(ctx).pop(),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF0B1F3A),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
            child: const Text('Đóng'),
          ),
        ],
      ),
    );
  }
}
