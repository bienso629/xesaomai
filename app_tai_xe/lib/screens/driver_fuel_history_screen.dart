import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../config/api_config.dart';
import '../services/admin_service.dart';
import '../services/app_state.dart';
import '../theme/driver_mobile_theme.dart';
import '../widgets/center_loading_overlay.dart';

/// Màn hình Lịch sử Đề xuất đổ dầu dành cho Tài xế (App Mobile).
class DriverFuelHistoryScreen extends StatefulWidget {
  const DriverFuelHistoryScreen({super.key});

  @override
  State<DriverFuelHistoryScreen> createState() =>
      _DriverFuelHistoryScreenState();
}

class _DriverFuelHistoryScreenState extends State<DriverFuelHistoryScreen> {
  bool _isLoading = true;
  List<Map<String, dynamic>> _requests = [];
  String _statusFilter = 'all'; // all, active, completed, rejected
  final TextEditingController _searchCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _loadData();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  String _imgUrl(String raw) {
    final t = raw.trim();
    if (t.isEmpty) return '';
    if (t.startsWith('http://') || t.startsWith('https://')) return t;
    return t.startsWith('/') ? '${ApiConfig.host}$t' : '${ApiConfig.host}/$t';
  }

  DateTime? _parseDate(dynamic raw) {
    final s = (raw ?? '').toString().trim();
    if (s.isEmpty) return null;
    try {
      return DateTime.parse(s).toLocal();
    } catch (_) {
      return null;
    }
  }

  String _fmtTime(dynamic raw) {
    final dt = _parseDate(raw);
    if (dt == null) return '--';
    final hh = dt.hour.toString().padLeft(2, '0');
    final mi = dt.minute.toString().padLeft(2, '0');
    final dd = dt.day.toString().padLeft(2, '0');
    final mm = dt.month.toString().padLeft(2, '0');
    return '$hh:$mi • $dd/$mm/${dt.year}';
  }

  String _fmtNum(dynamic raw) {
    if (raw == null) return '--';
    final v = raw is num ? raw.toDouble() : double.tryParse(raw.toString());
    if (v == null) return '--';
    return v == v.roundToDouble() ? v.toInt().toString() : v.toStringAsFixed(1);
  }

  Future<void> _loadData() async {
    if (mounted) setState(() => _isLoading = true);
    try {
      final state = context.read<AppState>();
      final myUserId = state.currentUserId;
      final selectedPlate = state.selectedPlate.trim().toUpperCase();
      final results = await Future.wait([
        AdminService.fetchVehicles(),
        AdminService.fetchFuelRequests(limit: 200),
      ]);
      final myPlates = <String>{};
      if (selectedPlate.isNotEmpty && !selectedPlate.contains('CHƯA')) {
        myPlates.add(selectedPlate);
      }
      for (final raw in results[0]) {
        if (raw is! Map) continue;
        final dId = raw['default_driver_id'] ?? raw['driver_id'];
        final p = (raw['plate_number'] ?? '').toString().trim().toUpperCase();
        if (p.isNotEmpty &&
            myUserId != null &&
            dId != null &&
            dId.toString() == myUserId.toString()) {
          myPlates.add(p);
        }
      }

      final mine = <Map<String, dynamic>>[];
      for (final raw in results[1]) {
        if (raw is! Map) continue;
        final item = Map<String, dynamic>.from(raw);
        final p = (item['plate_number'] ?? '').toString().trim().toUpperCase();
        final dId = item['driver_id'];
        final matchDriver =
            myUserId != null &&
            dId != null &&
            dId.toString() == myUserId.toString();
        final matchPlate = p.isNotEmpty && myPlates.contains(p);
        if (matchDriver || matchPlate) {
          mine.add(item);
        }
      }

      mine.sort((a, b) {
        final dtA = _parseDate(a['requested_at'] ?? a['updated_at']);
        final dtB = _parseDate(b['requested_at'] ?? b['updated_at']);
        if (dtA != null && dtB != null) {
          final c = dtB.compareTo(dtA);
          if (c != 0) return c;
        }
        return (int.tryParse('${b['id']}') ?? 0).compareTo(
          int.tryParse('${a['id']}') ?? 0,
        );
      });

      if (!mounted) return;
      setState(() {
        _requests = mine;
        _isLoading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  List<Map<String, dynamic>> get _filtered {
    final q = _searchCtrl.text.trim().toLowerCase();
    return _requests.where((it) {
      final st = '${it['status'] ?? 'pending'}'.toLowerCase();
      if (_statusFilter == 'active' && st != 'pending' && st != 'approved') {
        return false;
      }
      if (_statusFilter == 'completed' && st != 'completed') return false;
      if (_statusFilter == 'rejected' && st != 'rejected') return false;
      if (q.isEmpty) return true;
      final hay = [
        it['plate_number'],
        it['resolved_gas_station_name'],
        it['gas_station_name'],
        it['request_note'],
        it['approved_note'],
        it['completion_note'],
      ].map((e) => (e ?? '').toString().toLowerCase()).join(' ');
      return hay.contains(q);
    }).toList();
  }

  Color _statusColor(String st) {
    switch (st) {
      case 'completed':
        return Colors.teal.shade700;
      case 'approved':
        return Colors.green.shade700;
      case 'rejected':
        return Colors.red.shade700;
      default:
        return Colors.orange.shade800;
    }
  }

  String _statusLabel(String st) {
    switch (st) {
      case 'completed':
        return 'Hoàn tất';
      case 'approved':
        return 'Đang mở QR';
      case 'rejected':
        return 'Từ chối';
      default:
        return 'Chờ duyệt';
    }
  }

  void _showDetailSheet(Map<String, dynamic> req) {
    final st = '${req['status'] ?? 'pending'}'.toLowerCase();
    final color = _statusColor(st);
    final station =
        '${req['resolved_gas_station_name'] ?? req['gas_station_name'] ?? 'Cây dầu'}';
    final approver = '${req['approved_by_name'] ?? ''}'.trim();
    final beforeUrl = _imgUrl('${req['before_taplo_photo_url'] ?? ''}');
    final afterUrl = _imgUrl('${req['after_taplo_photo_url'] ?? ''}');
    final tankUrl = _imgUrl('${req['fuel_tank_photo_url'] ?? ''}');
    final receiptUrl = _imgUrl('${req['fuel_receipt_photo_url'] ?? ''}');

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(4)),
      ),
      builder: (ctx) => Theme(
        data: DriverMobileTheme.apply(Theme.of(ctx)),
        child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.80,
        maxChildSize: 0.92,
        minChildSize: 0.45,
        builder: (ctx, scrollCtrl) => Column(
          children: [
            Container(
              width: 36,
              height: 4,
              margin: const EdgeInsets.only(top: 10, bottom: 8),
              decoration: BoxDecoration(
                color: Colors.grey.shade300,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 8, 10),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Đề xuất đổ dầu #${req['id'] ?? '--'} • ${req['plate_number'] ?? ''}',
                          style: const TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        Text(
                          station,
                          style: TextStyle(
                            fontSize: 12.5,
                            color: Colors.grey.shade700,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: color.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      _statusLabel(st),
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.bold,
                        color: color,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, size: 20),
                    onPressed: () => Navigator.pop(ctx),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: ListView(
                controller: scrollCtrl,
                padding: const EdgeInsets.all(14),
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: _infoTile(
                          'ODO trước',
                          '${_fmtNum(req['before_odo_km'])} km',
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _infoTile(
                          'ODO sau',
                          '${_fmtNum(req['after_odo_km'])} km',
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _infoTile(
                          'Số lít',
                          '${_fmtNum(req['liters_filled'])} lít',
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.grey.shade50,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: Colors.grey.shade300),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _timeItem(
                          '1. Gửi đề xuất',
                          _fmtTime(req['requested_at']),
                          '${req['request_note'] ?? ''}'.trim(),
                        ),
                        const SizedBox(height: 6),
                        _timeItem(
                          st == 'rejected'
                              ? '2. Từ chối${approver.isNotEmpty ? ' ($approver)' : ''}'
                              : '2. Điều phối duyệt${approver.isNotEmpty ? ' ($approver)' : ''}',
                          _fmtTime(req['approved_at']),
                          '${req['approved_note'] ?? ''}'.trim(),
                        ),
                        const SizedBox(height: 6),
                        _timeItem(
                          '3. Nghiệm thu hoàn tất',
                          _fmtTime(req['completed_at']),
                          '${req['completion_note'] ?? ''}'.trim(),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  _photoCard('1. Ảnh Đồng hồ Taplo trước khi đổ', beforeUrl),
                  if (afterUrl.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    _photoCard('2. Ảnh Đồng hồ Taplo sau khi đổ', afterUrl),
                  ],
                  if (tankUrl.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    _photoCard('3. Ảnh Miệng bình dầu đầy', tankUrl),
                  ],
                  if (receiptUrl.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    _photoCard('4. Ảnh Phiếu dầu', receiptUrl),
                  ],
                ],
              ),
            ),
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 8, 14, 12),
                child: SizedBox(
                  width: double.infinity,
                  height: 40,
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.blue.shade800,
                      foregroundColor: Colors.white,
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                    onPressed: () => Navigator.pop(ctx),
                    child: const Text('Đóng'),
                  ),
                ),
              ),
            ),
          ],
        ),
        ),
      ),
    );
  }

  Widget _infoTile(String label, String val) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
    decoration: BoxDecoration(
      color: Colors.grey.shade50,
      borderRadius: BorderRadius.circular(4),
      border: Border.all(color: Colors.grey.shade300),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
        ),
        const SizedBox(height: 2),
        Text(
          val,
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
        ),
      ],
    ),
  );

  Widget _timeItem(String label, String time, String note) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(
            child: Text(
              label,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ),
          Text(
            time,
            style: TextStyle(fontSize: 11.5, color: Colors.grey.shade700),
          ),
        ],
      ),
      if (note.isNotEmpty)
        Text(
          'Ghi chú: $note',
          style: TextStyle(fontSize: 11.5, color: Colors.blueGrey.shade700),
        ),
    ],
  );

  Widget _photoCard(String title, String url) => Container(
    padding: const EdgeInsets.all(10),
    decoration: BoxDecoration(
      color: Colors.grey.shade50,
      borderRadius: BorderRadius.circular(4),
      border: Border.all(color: Colors.grey.shade300),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 6),
        if (url.isEmpty)
          Text(
            'Chưa có ảnh',
            style: TextStyle(fontSize: 12, color: Colors.grey.shade500),
          )
        else
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: Image.network(
              url,
              height: 180,
              width: double.infinity,
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => const SizedBox(
                height: 80,
                child: Center(child: Icon(Icons.broken_image_outlined)),
              ),
            ),
          ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final list = _filtered;
    final total = _requests.length;
    final activeCnt = _requests
        .where((e) => e['status'] == 'pending' || e['status'] == 'approved')
        .length;
    final doneCnt = _requests.where((e) => e['status'] == 'completed').length;
    final rejCnt = _requests.where((e) => e['status'] == 'rejected').length;
    double totalLiters = 0;
    for (final e in _requests) {
      if (e['status'] == 'completed') {
        final v = e['liters_filled'];
        totalLiters += v is num ? v.toDouble() : (double.tryParse('$v') ?? 0);
      }
    }

    return Theme(
      data: DriverMobileTheme.apply(Theme.of(context)),
      child: Material(
        color: DriverColors.bg,
        child: Column(
          children: [
            Container(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
              decoration: const BoxDecoration(
                color: DriverColors.card,
                border: Border(
                  bottom: BorderSide(color: DriverColors.border, width: 1),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: _tab('all', 'Tất cả', total, DriverColors.navy),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: _tab(
                          'active',
                          'Đang xử lý',
                          activeCnt,
                          DriverColors.warning,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: _tab(
                          'completed',
                          'Hoàn tất',
                          doneCnt,
                          DriverColors.success,
                        ),
                      ),
                      if (rejCnt > 0) ...[
                        const SizedBox(width: 6),
                        Expanded(
                          child: _tab(
                            'rejected',
                            'Từ chối',
                            rejCnt,
                            DriverColors.danger,
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _searchCtrl,
                    onChanged: (_) => setState(() {}),
                    style: const TextStyle(
                      fontSize: 14.5,
                      color: DriverColors.textPrimary,
                    ),
                    decoration: InputDecoration(
                      hintText: 'Tìm cây dầu, biển số, ghi chú...',
                      hintStyle: const TextStyle(
                        fontSize: 13.5,
                        color: DriverColors.textMuted,
                      ),
                      prefixIcon: const Icon(
                        Icons.search_rounded,
                        size: 20,
                        color: DriverColors.textMuted,
                      ),
                      suffixIcon: _searchCtrl.text.isNotEmpty
                          ? IconButton(
                              onPressed: () {
                                _searchCtrl.clear();
                                setState(() {});
                              },
                              icon: const Icon(Icons.close_rounded, size: 18),
                            )
                          : null,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 11,
                      ),
                      filled: true,
                      fillColor: DriverColors.bg,
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(DriverRadius.input),
                        borderSide: const BorderSide(
                          color: DriverColors.border,
                        ),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(DriverRadius.input),
                        borderSide: const BorderSide(
                          color: DriverColors.navy,
                          width: 1.6,
                        ),
                      ),
                    ),
                  ),
                  if (total > 0) ...[
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 12,
                      runSpacing: 4,
                      alignment: WrapAlignment.spaceBetween,
                      children: [
                        Text(
                          'Hiển thị ${list.length} lượt đề xuất',
                          style: const TextStyle(
                            fontSize: 12.5,
                            color: DriverColors.textMuted,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        Text(
                          'Tổng dầu đã nghiệm thu: ${totalLiters.toStringAsFixed(1)} lít',
                          style: const TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            color: DriverColors.navy,
                            fontFeatures: DriverTypography.tabular,
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
            Expanded(
              child: CenterLoadingOverlay(
                isLoading: _isLoading,
                message: 'Đang tải lịch sử đổ dầu...',
                child: _isLoading
                    ? const SizedBox.expand()
                    : RefreshIndicator(
                        color: DriverColors.navy,
                        onRefresh: _loadData,
                        child: list.isEmpty
                            ? ListView(
                                physics: const AlwaysScrollableScrollPhysics(),
                                children: [
                                  SizedBox(
                                    height:
                                        MediaQuery.of(context).size.height *
                                            0.55,
                                    child: const Center(
                                      child: Padding(
                                        padding: EdgeInsets.all(24),
                                        child: Text(
                                          'Chưa có lịch sử đề xuất đổ dầu.',
                                          textAlign: TextAlign.center,
                                          style: TextStyle(
                                            fontSize: 15,
                                            fontWeight: FontWeight.w600,
                                            color: DriverColors.textSecondary,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              )
                            : ListView.separated(
                                physics: const AlwaysScrollableScrollPhysics(),
                                padding: const EdgeInsets.fromLTRB(
                                  14,
                                  12,
                                  14,
                                  24,
                                ),
                                itemCount: list.length,
                                separatorBuilder: (_, _) =>
                                    const SizedBox(height: 12),
                                itemBuilder: (_, i) => _buildCard(list[i]),
                              ),
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tab(String key, String label, int cnt, Color activeColor) {
    final sel = _statusFilter == key;
    return Material(
      color: sel ? activeColor : DriverColors.bg,
      borderRadius: BorderRadius.circular(DriverRadius.inner),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => setState(() => _statusFilter = key),
        child: Container(
          constraints: const BoxConstraints(minHeight: 42),
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(DriverRadius.inner),
            border: Border.all(
              color: sel ? activeColor : DriverColors.border,
              width: sel ? 1.5 : 1,
            ),
          ),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              '$label ($cnt)',
              style: TextStyle(
                fontSize: 13,
                fontWeight: sel ? FontWeight.w800 : FontWeight.w700,
                color: sel ? Colors.white : DriverColors.textPrimary,
                fontFeatures: DriverTypography.tabular,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCard(Map<String, dynamic> it) {
    final st = '${it['status'] ?? 'pending'}'.toLowerCase();
    final color = _statusColor(st);
    final station =
        '${it['resolved_gas_station_name'] ?? it['gas_station_name'] ?? 'Chưa chọn cây dầu'}';
    final int pCnt =
        ('${it['before_taplo_photo_url'] ?? ''}'.trim().isNotEmpty ? 1 : 0) +
        ('${it['after_taplo_photo_url'] ?? ''}'.trim().isNotEmpty ? 1 : 0) +
        ('${it['fuel_tank_photo_url'] ?? ''}'.trim().isNotEmpty ? 1 : 0) +
        ('${it['fuel_receipt_photo_url'] ?? ''}'.trim().isNotEmpty ? 1 : 0);
    final liters = _fmtNum(it['liters_filled']);

    return Material(
      color: DriverColors.card,
      borderRadius: BorderRadius.circular(DriverRadius.card),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => _showDetailSheet(it),
        borderRadius: BorderRadius.circular(DriverRadius.card),
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(DriverRadius.card),
            border: Border.all(color: DriverColors.border, width: 1.2),
          ),
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(width: 5, color: color),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    station,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 15.5,
                                      fontWeight: FontWeight.w800,
                                      color: DriverColors.navy,
                                      height: 1.25,
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    '${_fmtTime(it['requested_at'])} • ${it['plate_number'] ?? ''}',
                                    style: const TextStyle(
                                      fontSize: 12.5,
                                      color: DriverColors.textMuted,
                                      fontWeight: FontWeight.w500,
                                      fontFeatures: DriverTypography.tabular,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: color.withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(
                                  DriverRadius.chip,
                                ),
                                border: Border.all(
                                  color: color.withValues(alpha: 0.35),
                                ),
                              ),
                              child: Text(
                                _statusLabel(st),
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color: color,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                'ODO: ${_fmtNum(it['before_odo_km'])} → ${_fmtNum(it['after_odo_km'])} km${liters != '--' ? ' • $liters lít' : ''}',
                                style: const TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w700,
                                  color: DriverColors.textPrimary,
                                  fontFeatures: DriverTypography.tabular,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 9,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: pCnt == 4
                                    ? DriverColors.successBg
                                    : DriverColors.bg,
                                borderRadius: BorderRadius.circular(
                                  DriverRadius.chip,
                                ),
                                border: Border.all(
                                  color: pCnt == 4
                                      ? DriverColors.successBorder
                                      : DriverColors.border,
                                ),
                              ),
                              child: Text(
                                '$pCnt/4 ảnh',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color: pCnt == 4
                                      ? DriverColors.success
                                      : DriverColors.textSecondary,
                                  fontFeatures: DriverTypography.tabular,
                                ),
                              ),
                            ),
                            const SizedBox(width: 4),
                            const Icon(
                              Icons.chevron_right_rounded,
                              size: 22,
                              color: DriverColors.textMuted,
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
