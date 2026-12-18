import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../config/api_config.dart';
import '../services/admin_service.dart';
import '../services/app_state.dart';
import '../widgets/center_loading_overlay.dart';
import '../widgets/virtualized_load_more_table.dart';

/// Màn hình & Dialog tra cứu Lịch sử Đề xuất đổ dầu của Tài xế
/// dành cho Admin, Quản lý và Điều phối viên.
class FuelRequestHistoryScreen extends StatefulWidget {
  final String? initialPlate;
  final String? initialDriverName;
  final void Function(int filtered, int total)? onCountChanged;
  final VoidCallback? onDataMutated;
  final bool? isAdminOverride;
  final Future<List<dynamic>> Function()? loadRequestsOverride;
  final Future<List<dynamic>> Function()? loadGasStationsOverride;
  final Future<Map<String, dynamic>> Function(
    int requestId,
    Map<String, dynamic> payload,
  )?
  updateRequestOverride;

  const FuelRequestHistoryScreen({
    super.key,
    this.initialPlate,
    this.initialDriverName,
    this.onCountChanged,
    this.onDataMutated,
    this.isAdminOverride,
    this.loadRequestsOverride,
    this.loadGasStationsOverride,
    this.updateRequestOverride,
  });

  static Future<void> showModal(
    BuildContext context, {
    String? initialPlate,
    String? initialDriverName,
    VoidCallback? onDataMutated,
  }) {
    return showDialog(
      context: context,
      builder: (ctx) {
        final size = MediaQuery.of(ctx).size;
        final double w = math.min(1260.0, size.width * 0.96);
        final double h = size.height * 0.90;
        final String title =
            initialPlate != null && initialPlate.trim().isNotEmpty
            ? 'Lịch Sử Đề Xuất Đổ Dầu - Xe ${initialPlate.trim()}${initialDriverName != null && initialDriverName.trim().isNotEmpty ? ' (${initialDriverName.trim()})' : ''}'
            : 'Lịch Sử Đề Xuất Đổ Dầu & Duyệt Mở Mã QR 1 Lần';
        return Dialog(
          backgroundColor: Colors.white,
          surfaceTintColor: Colors.white,
          constraints: BoxConstraints(minWidth: 320, maxWidth: w, maxHeight: h),
          insetPadding: const EdgeInsets.all(16),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
          child: SizedBox(
            width: w,
            height: h,
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 12, 10, 10),
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: Colors.orange.shade50,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Icon(
                          Icons.local_gas_station,
                          color: Colors.orange.shade800,
                          size: 20,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          title,
                          style: const TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.bold,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close, size: 20),
                        tooltip: 'Đóng',
                        onPressed: () => Navigator.pop(ctx),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: FuelRequestHistoryScreen(
                    initialPlate: initialPlate,
                    initialDriverName: initialDriverName,
                    onDataMutated: onDataMutated,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  State<FuelRequestHistoryScreen> createState() =>
      _FuelRequestHistoryScreenState();
}

class _FuelRequestHistoryScreenState extends State<FuelRequestHistoryScreen> {
  bool _isLoading = true;
  List<Map<String, dynamic>> _requests = [];
  String _statusFilter = 'ALL';
  String _searchQuery = '';
  String? _plateScope;
  DateTime? _startDate;
  DateTime? _endDate;
  int _currentPage = 1;
  static const int _pageSize = 30;
  final TextEditingController _searchCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _plateScope = widget.initialPlate?.trim().isNotEmpty == true
        ? widget.initialPlate!.trim()
        : null;
    _loadRequests();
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

  String _fmtDateTime(dynamic raw) {
    final dt = _parseDate(raw);
    if (dt == null) return '--';
    final hh = dt.hour.toString().padLeft(2, '0');
    final mi = dt.minute.toString().padLeft(2, '0');
    final dd = dt.day.toString().padLeft(2, '0');
    final mm = dt.month.toString().padLeft(2, '0');
    return '$hh:$mi • $dd/$mm/${dt.year}';
  }

  String _fmtDate(DateTime dt) =>
      '${dt.day.toString().padLeft(2, '0')}/${dt.month.toString().padLeft(2, '0')}/${dt.year}';

  String _fmtNum(dynamic raw) {
    if (raw == null) return '--';
    final v = raw is num ? raw.toDouble() : double.tryParse(raw.toString());
    if (v == null) return '--';
    return v == v.roundToDouble() ? v.toInt().toString() : v.toStringAsFixed(1);
  }

  bool _isAdminUser(BuildContext context) {
    if (widget.isAdminOverride != null) return widget.isAdminOverride!;
    try {
      final state = Provider.of<AppState>(context, listen: false);
      final username = (state.currentUsername ?? '').trim().toLowerCase();
      final roles = state.userRoles
          .map((r) => r.trim().toLowerCase())
          .toList();
      return username == 'admin' || roles.contains('admin');
    } catch (_) {
      return false;
    }
  }

  Future<void> _loadRequests() async {
    if (mounted) setState(() => _isLoading = true);
    try {
      final raw = widget.loadRequestsOverride != null
          ? await widget.loadRequestsOverride!()
          : await AdminService.fetchFuelRequests(
              plateNumber: _plateScope,
              limit: 500,
            );
      final list = raw
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
      list.sort((a, b) {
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
        _requests = list;
        _isLoading = false;
      });
      _notifyCount();
    } catch (_) {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  List<Map<String, dynamic>> get _filtered {
    final q = _searchQuery.trim().toLowerCase();
    return _requests.where((item) {
      final st = (item['status'] ?? 'pending').toString().toLowerCase();
      if (_statusFilter != 'ALL' && st != _statusFilter) return false;
      if (_startDate != null || _endDate != null) {
        final dt = _parseDate(item['requested_at'] ?? item['updated_at']);
        if (dt == null) return false;
        if (_startDate != null &&
            dt.isBefore(
              DateTime(_startDate!.year, _startDate!.month, _startDate!.day),
            )) {
          return false;
        }
        if (_endDate != null &&
            dt.isAfter(
              DateTime(
                _endDate!.year,
                _endDate!.month,
                _endDate!.day,
                23,
                59,
                59,
              ),
            )) {
          return false;
        }
      }
      if (q.isEmpty) return true;
      final hay = [
        item['plate_number'],
        item['resolved_driver_name'],
        item['driver_name'],
        item['driver_phone'],
        item['resolved_gas_station_name'],
        item['gas_station_name'],
        item['request_note'],
        item['approved_note'],
        item['completion_note'],
        item['approved_by_name'],
      ].map((e) => (e ?? '').toString().toLowerCase()).join(' ');
      return hay.contains(q);
    }).toList();
  }

  void _notifyCount() {
    if (widget.onCountChanged == null) return;
    final f = _filtered.length;
    final t = _requests.length;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onCountChanged?.call(f, t);
    });
  }

  Future<void> _pickDate({required bool isStart}) async {
    final picked = await showDatePicker(
      context: context,
      initialDate: isStart
          ? (_startDate ?? DateTime.now())
          : (_endDate ?? _startDate ?? DateTime.now()),
      firstDate: DateTime(2020),
      lastDate: DateTime(2035),
      helpText: isStart ? 'CHỌN TỪ NGÀY' : 'CHỌN ĐẾN NGÀY',
      cancelText: 'HỦY',
      confirmText: 'CHỌN',
    );
    if (picked == null) return;
    setState(() {
      if (isStart) {
        _startDate = picked;
        if (_endDate != null && _endDate!.isBefore(picked)) _endDate = picked;
      } else {
        _endDate = picked;
        if (_startDate != null && _startDate!.isAfter(picked)) {
          _startDate = picked;
        }
      }
      _currentPage = 1;
    });
    _notifyCount();
  }

  Future<void> _review(Map<String, dynamic> req, {required bool approve}) async {
    final int? reqId = int.tryParse('${req['id'] ?? ''}');
    if (reqId == null) return;
    final plate = '${req['plate_number'] ?? 'N/A'}';
    final noteCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        title: Text(
          approve
              ? 'Duyệt đề xuất đổ dầu - Xe $plate'
              : 'Từ chối đề xuất đổ dầu - Xe $plate',
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
        ),
        content: SizedBox(
          width: 400,
          child: TextField(
            controller: noteCtrl,
            maxLines: 2,
            decoration: InputDecoration(
              labelText: approve ? 'Ghi chú duyệt (Tùy chọn)' : 'Lý do từ chối',
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(4),
              ),
            ),
          ),
        ),
        actions: [
          OutlinedButton(
            style: OutlinedButton.styleFrom(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
            ),
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Hủy'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: approve
                  ? Colors.green.shade700
                  : Colors.red.shade700,
              foregroundColor: Colors.white,
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(approve ? 'Duyệt (OK)' : 'Từ chối'),
          ),
        ],
      ),
    );
    final noteText = noteCtrl.text.trim();
    noteCtrl.dispose();
    if (ok != true) return;

    final res = await AdminService.reviewFuelRequest(
      reqId,
      action: approve ? 'approve' : 'reject',
      note: noteText.isNotEmpty ? noteText : null,
    );
    if (!mounted) return;
    if (res['success'] == true) {
      await _loadRequests();
      widget.onDataMutated?.call();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: approve
              ? Colors.green.shade700
              : Colors.orange.shade800,
          content: Text(
            approve
                ? 'Đã duyệt đề xuất đổ dầu xe $plate và mở Mã QR 1 lần.'
                : 'Đã từ chối đề xuất đổ dầu xe $plate.',
          ),
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.red.shade700,
          content: Text('${res['message'] ?? 'Không thể xử lý đề xuất'}'),
        ),
      );
    }
  }

  Future<void> _revokeQr(Map<String, dynamic> req) async {
    final int? reqId = int.tryParse('${req['id'] ?? ''}');
    if (reqId == null) return;
    final plate = '${req['plate_number'] ?? 'N/A'}';
    final reasonCtrl = TextEditingController(text: 'Ảnh không rõ ràng / nghi ngờ sai lệch');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        title: Text(
          'Thu hồi Mã QR - Xe $plate (#$reqId)',
          style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: Colors.deepOrange.shade800),
        ),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Mã QR trên app tài xế sẽ lập tức bị đóng và thu hồi. Tài xế sẽ không thể dùng mã này để đổ dầu.',
                style: TextStyle(fontSize: 12.5, color: Colors.black87),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: reasonCtrl,
                maxLines: 2,
                decoration: InputDecoration(
                  labelText: 'Lý do thu hồi *',
                  hintText: 'Nhập lý do thu hồi mã QR...',
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          OutlinedButton(
            style: OutlinedButton.styleFrom(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
            ),
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Hủy'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.deepOrange.shade800,
              foregroundColor: Colors.white,
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
            ),
            onPressed: () {
              if (reasonCtrl.text.trim().isEmpty) return;
              Navigator.pop(ctx, true);
            },
            child: const Text('Thu hồi Mã QR'),
          ),
        ],
      ),
    );
    final reasonText = reasonCtrl.text.trim();
    reasonCtrl.dispose();
    if (ok != true) return;

    final res = await AdminService.cancelFuelRequest(
      reqId,
      reason: reasonText.isNotEmpty ? reasonText : 'Thu hồi mã QR do nghi ngờ sai lệch',
    );
    if (!mounted) return;
    if (res['success'] == true) {
      await _loadRequests();
      widget.onDataMutated?.call();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.deepOrange.shade800,
          content: Text('Đã thu hồi Mã QR xe $plate (#$reqId).'),
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.red.shade700,
          content: Text('${res['message'] ?? 'Không thể thu hồi Mã QR'}'),
        ),
      );
    }
  }

  void _showDetail(Map<String, dynamic> initialReq) {
    Map<String, dynamic> req = Map<String, dynamic>.from(initialReq);
    bool isScanningAi = false;
    String? aiActionError;

    showDialog(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (dialogCtx, setDialogState) {
            final size = MediaQuery.of(dialogCtx).size;
            final int? reqId = int.tryParse('${req['id'] ?? ''}');
            final plate = '${req['plate_number'] ?? 'N/A'}';
            final drv =
                '${req['resolved_driver_name'] ?? req['driver_name'] ?? '--'}';
            final station =
                '${req['resolved_gas_station_name'] ?? req['gas_station_name'] ?? '--'}';
            final status = '${req['status'] ?? 'pending'}'.toLowerCase();
            final approver = '${req['approved_by_name'] ?? ''}'.trim();
            final beforeUrl = _imgUrl('${req['before_taplo_photo_url'] ?? ''}');
            final afterUrl = _imgUrl('${req['after_taplo_photo_url'] ?? ''}');
            final tankUrl = _imgUrl('${req['fuel_tank_photo_url'] ?? ''}');
            final receiptUrl = _imgUrl(
              '${req['fuel_receipt_photo_url'] ?? ''}',
            );

            final aiStatus = '${req['ai_ocr_status'] ?? ''}'
                .trim()
                .toLowerCase();
            final aiBefore = _fmtNum(req['ai_before_odo_km']);
            final aiAfter = _fmtNum(req['ai_after_odo_km']);
            final aiLiters = _fmtNum(req['ai_liters_filled']);
            final aiSummary = '${req['ai_summary'] ?? ''}'.trim();
            final bool aiAnomaly = req['ai_anomaly_flag'] == true;
            final aiAnomalyNote = '${req['ai_anomaly_note'] ?? ''}'.trim();
            final double? aiConfRaw = req['ai_confidence'] is num
                ? (req['ai_confidence'] as num).toDouble()
                : double.tryParse('${req['ai_confidence'] ?? ''}');
            final String aiConfLabel = aiConfRaw != null
                ? '${(aiConfRaw * 100).clamp(0, 100).toStringAsFixed(0)}%'
                : '--';

            Color aiBg = Colors.indigo.shade50;
            Color aiBorder = Colors.indigo.shade200;
            Color aiFg = Colors.indigo.shade900;
            String aiStatusText = 'Chưa quét AI';
            if (isScanningAi || aiStatus == 'processing') {
              aiBg = Colors.blue.shade50;
              aiBorder = Colors.blue.shade200;
              aiFg = Colors.blue.shade900;
              aiStatusText = 'Đang đọc ảnh bằng AGY CLI...';
            } else if (aiStatus == 'done') {
              aiBg = aiAnomaly ? Colors.red.shade50 : Colors.teal.shade50;
              aiBorder = aiAnomaly ? Colors.red.shade200 : Colors.teal.shade200;
              aiFg = aiAnomaly ? Colors.red.shade900 : Colors.teal.shade900;
              aiStatusText = aiAnomaly
                  ? 'AI phát hiện chênh lệch / bất thường'
                  : 'AI đã đọc xong (Độ tin cậy: $aiConfLabel)';
            } else if (aiStatus == 'error') {
              aiBg = Colors.orange.shade50;
              aiBorder = Colors.orange.shade300;
              aiFg = Colors.orange.shade900;
              aiStatusText = 'Lỗi AI OCR';
            }

            Future<void> triggerAiOcr({bool forceOverwrite = false}) async {
              if (reqId == null || isScanningAi) return;
              setDialogState(() {
                isScanningAi = true;
                aiActionError = null;
              });
              final res = await AdminService.triggerFuelRequestAiOcr(
                reqId,
                stage: 'all',
                forceOverwrite: forceOverwrite,
              );
              if (!dialogCtx.mounted) return;
              if (res['success'] == true) {
                final updated = res['data'];
                setDialogState(() {
                  isScanningAi = false;
                  if (updated is Map) {
                    req = Map<String, dynamic>.from(updated);
                  }
                });
                await _loadRequests();
                widget.onDataMutated?.call();
                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    backgroundColor: Colors.teal.shade700,
                    content: Text(
                      'AI (AGY CLI) đã đọc xong chứng từ đề xuất #$reqId - Xe $plate.',
                    ),
                  ),
                );
              } else {
                setDialogState(() {
                  isScanningAi = false;
                  aiActionError =
                      '${res['message'] ?? 'Không thể chạy AI OCR lúc này'}';
                });
              }
            }

            return Dialog(
              backgroundColor: Colors.white,
              surfaceTintColor: Colors.white,
              constraints: BoxConstraints(
                minWidth: 320,
                maxWidth: math.min(920.0, size.width * 0.95),
                maxHeight: size.height * 0.92,
              ),
              insetPadding: const EdgeInsets.all(16),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Đề xuất đổ dầu #${req['id'] ?? '--'} - Xe $plate ($drv)',
                                style: const TextStyle(
                                  fontSize: 15.5,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              Text(
                                'Cây dầu: $station • ODO: ${_fmtNum(req['before_odo_km'])} -> ${_fmtNum(req['after_odo_km'])} km • Số lít: ${_fmtNum(req['liters_filled'])} lít',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: Colors.grey.shade700,
                                ),
                              ),
                            ],
                          ),
                        ),
                        _badge(status),
                        IconButton(
                          icon: const Icon(Icons.close, size: 20),
                          onPressed: () => Navigator.pop(ctx),
                        ),
                      ],
                    ),
                    const Divider(height: 18),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Colors.grey.shade50,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: Colors.grey.shade300),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _stepRow(
                            '1. Gửi đề xuất',
                            _fmtDateTime(req['requested_at']),
                            '${req['request_note'] ?? ''}'.trim(),
                          ),
                          const SizedBox(height: 4),
                          _stepRow(
                            status == 'rejected'
                                ? '2. Từ chối${approver.isNotEmpty ? ' ($approver)' : ''}'
                                : '2. Duyệt mở QR${approver.isNotEmpty ? ' ($approver)' : ''}',
                            _fmtDateTime(req['approved_at']),
                            '${req['approved_note'] ?? ''}'.trim(),
                          ),
                          const SizedBox(height: 4),
                          if (status == 'cancelled') ...[
                            _stepRow(
                              '3. Thu hồi / Hủy phiên${req['cancelled_by_name'] != null ? ' (${req['cancelled_by_name']})' : ''}',
                              _fmtDateTime(req['cancelled_at']),
                              '${req['cancel_reason'] ?? ''}'.trim(),
                            ),
                          ] else if (status == 'expired') ...[
                            _stepRow(
                              '3. Quá hạn mở QR',
                              _fmtDateTime(req['updated_at']),
                              'Hết hạn 45 phút, hệ thống tự động thu hồi QR.',
                            ),
                          ] else ...[
                            _stepRow(
                              '3. Nghiệm thu hoàn tất',
                              _fmtDateTime(req['completed_at']),
                              '${req['completion_note'] ?? ''}'.trim(),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: 10),
                    // Khối AI OCR (AGY CLI) đọc ảnh & đối soát số liệu tự động
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: aiBg,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: aiBorder),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(
                                Icons.smart_toy_outlined,
                                size: 16,
                                color: aiFg,
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  'AI OCR (AGY CLI): $aiStatusText',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.bold,
                                    color: aiFg,
                                  ),
                                ),
                              ),
                              OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: Colors.indigo.shade800,
                                  backgroundColor: Colors.white,
                                  side: BorderSide(
                                    color: Colors.indigo.shade300,
                                  ),
                                  minimumSize: const Size(0, 32),
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                  ),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                ),
                                icon: isScanningAi
                                    ? SizedBox(
                                        width: 13,
                                        height: 13,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                          color: Colors.indigo.shade800,
                                        ),
                                      )
                                    : const Icon(
                                        Icons.document_scanner_outlined,
                                        size: 14,
                                      ),
                                label: Text(
                                  isScanningAi
                                      ? 'Đang quét...'
                                      : 'Quét AI đọc ảnh',
                                  style: const TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                onPressed: isScanningAi
                                    ? null
                                    : () => triggerAiOcr(forceOverwrite: false),
                              ),
                            ],
                          ),
                          if (aiBefore != '--' ||
                              aiAfter != '--' ||
                              aiLiters != '--') ...[
                            const SizedBox(height: 6),
                            Text(
                              'Số liệu AI đọc từ ảnh: ODO trước $aiBefore km • ODO sau $aiAfter km • Số lít: $aiLiters lít',
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: Colors.black87,
                              ),
                            ),
                          ],
                          if (aiSummary.isNotEmpty) ...[
                            const SizedBox(height: 4),
                            Text(
                              'Nhận xét AI: $aiSummary',
                              style: TextStyle(
                                fontSize: 12,
                                color: Colors.blueGrey.shade800,
                              ),
                            ),
                          ],
                          if (aiAnomaly && aiAnomalyNote.isNotEmpty) ...[
                            const SizedBox(height: 6),
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 6,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.circular(4),
                                border: Border.all(color: Colors.red.shade300),
                              ),
                              child: Text(
                                'Cảnh báo đối soát: $aiAnomalyNote',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: Colors.red.shade900,
                                ),
                              ),
                            ),
                          ],
                          if (aiActionError != null) ...[
                            const SizedBox(height: 6),
                            Text(
                              aiActionError!,
                              style: TextStyle(
                                fontSize: 12,
                                color: Colors.red.shade800,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: _photoBox('1. Taplo trước đổ', beforeUrl),
                        ),
                        const SizedBox(width: 8),
                        Expanded(child: _photoBox('2. Taplo sau đổ', afterUrl)),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: _photoBox('3. Miệng bình dầu đầy', tankUrl),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _photoBox('4. Phiếu dầu', receiptUrl),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        if (status == 'pending') ...[
                          OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.red.shade700,
                              side: BorderSide(color: Colors.red.shade300),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                            onPressed: () {
                              Navigator.pop(ctx);
                              _review(req, approve: false);
                            },
                            child: const Text('Từ chối'),
                          ),
                          const SizedBox(width: 8),
                          ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: Colors.green.shade700,
                              foregroundColor: Colors.white,
                              elevation: 0,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                            onPressed: () {
                              Navigator.pop(ctx);
                              _review(req, approve: true);
                            },
                            child: const Text('Duyệt (OK)'),
                          ),
                          const SizedBox(width: 8),
                        ] else if (status == 'approved') ...[
                          ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: Colors.deepOrange.shade800,
                              foregroundColor: Colors.white,
                              elevation: 0,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                            icon: const Icon(Icons.block_rounded, size: 16),
                            label: const Text('Thu hồi Mã QR'),
                            onPressed: () {
                              Navigator.pop(ctx);
                              _revokeQr(req);
                            },
                          ),
                          const SizedBox(width: 8),
                        ],
                        if (_isAdminUser(context)) ...[
                          OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.blue.shade800,
                              side: BorderSide(color: Colors.blue.shade300),
                              minimumSize: const Size(0, 36),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                            icon: const Icon(Icons.edit, size: 15),
                            label: const Text(
                              'Sửa thông tin',
                              style: TextStyle(fontWeight: FontWeight.w600),
                            ),
                            onPressed: () async {
                              final updated = await _showEditDialog(req);
                              if (updated != null && dialogCtx.mounted) {
                                setDialogState(() {
                                  req = updated;
                                });
                              }
                            },
                          ),
                          const SizedBox(width: 8),
                        ],
                        ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.blue.shade800,
                            foregroundColor: Colors.white,
                            elevation: 0,
                            minimumSize: const Size(64, 36),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          onPressed: () => Navigator.pop(ctx),
                          child: const Text('Đóng'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  /// Hộp thoại chỉnh sửa thông tin đề xuất đổ dầu (CHỈ dành riêng cho Admin).
  Future<Map<String, dynamic>?> _showEditDialog(
    Map<String, dynamic> initialReq,
  ) async {
    if (!_isAdminUser(context)) return null;
    final int? reqId = int.tryParse('${initialReq['id'] ?? ''}');
    if (reqId == null) return null;

    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => _FuelRequestAdminEditDialog(
        requestId: reqId,
        initialReq: initialReq,
        beforePhotoUrl: _imgUrl('${initialReq['before_taplo_photo_url'] ?? ''}'),
        afterPhotoUrl: _imgUrl('${initialReq['after_taplo_photo_url'] ?? ''}'),
        tankPhotoUrl: _imgUrl('${initialReq['fuel_tank_photo_url'] ?? ''}'),
        receiptPhotoUrl: _imgUrl(
          '${initialReq['fuel_receipt_photo_url'] ?? ''}',
        ),
        requestedAtLabel: _fmtDateTime(initialReq['requested_at']),
        photoBoxBuilder: _photoBox,
        loadGasStations: () async {
          try {
            final raw = widget.loadGasStationsOverride != null
                ? await widget.loadGasStationsOverride!()
                : await AdminService.fetchGasStations();
            return raw
                .whereType<Map>()
                .map((e) => Map<String, dynamic>.from(e))
                .toList();
          } catch (_) {
            return const [];
          }
        },
        onSubmit: (payload) {
          if (widget.updateRequestOverride != null) {
            return widget.updateRequestOverride!(reqId, payload);
          }
          return AdminService.updateFuelRequest(reqId, payload: payload);
        },
      ),
    );

    if (result != null && mounted) {
      await _loadRequests();
      widget.onDataMutated?.call();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: Colors.green.shade700,
            content: Text(
              'Đã cập nhật thông tin yêu cầu đổ dầu #$reqId (xe ${result['plate_number'] ?? initialReq['plate_number'] ?? ''}).',
            ),
          ),
        );
      }
    }
    return result;
  }

  Widget _stepRow(String label, String time, String note) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              label,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
            Text(
              time,
              style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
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
  }

  Widget _photoBox(String title, String url) {
    return Container(
      padding: const EdgeInsets.all(8),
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
            style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 6),
          SizedBox(
            width: double.infinity,
            height: 190,
            child: url.isEmpty
                ? Center(
                    child: Text(
                      'Chưa có ảnh',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: Colors.grey.shade500,
                      ),
                    ),
                  )
                : InteractiveViewer(
                    child: Image.network(
                      url,
                      fit: BoxFit.contain,
                      errorBuilder: (_, _, _) => const Center(
                        child: Icon(Icons.broken_image_outlined, size: 30),
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _badge(String st) {
    String label = 'Chờ duyệt';
    Color bg = Colors.orange.shade50;
    Color fg = Colors.orange.shade900;
    if (st == 'approved') {
      label = 'Đang mở QR';
      bg = Colors.green.shade50;
      fg = Colors.green.shade900;
    } else if (st == 'completed') {
      label = 'Đã hoàn tất';
      bg = Colors.teal.shade50;
      fg = Colors.teal.shade900;
    } else if (st == 'rejected') {
      label = 'Đã từ chối';
      bg = Colors.red.shade50;
      fg = Colors.red.shade800;
    } else if (st == 'cancelled') {
      label = 'Đã thu hồi / Hủy';
      bg = Colors.deepOrange.shade50;
      fg = Colors.deepOrange.shade900;
    } else if (st == 'expired') {
      label = 'Quá hạn QR';
      bg = Colors.grey.shade100;
      fg = Colors.grey.shade800;
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: fg),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final filtered = _filtered;
    final total = filtered.length;
    final visibleCount = math.min(total, _currentPage * _pageSize);
    final hasMore = visibleCount < total;

    final pendingCnt = filtered.where((e) => e['status'] == 'pending').length;
    final approvedCnt = filtered.where((e) => e['status'] == 'approved').length;
    final doneCnt = filtered.where((e) => e['status'] == 'completed').length;
    double litersSum = 0;
    for (final e in filtered) {
      final v = e['liters_filled'];
      litersSum += v is num ? v.toDouble() : (double.tryParse('$v') ?? 0);
    }

    Widget buildPlateChip() => Container(
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: Colors.blue.shade50,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: Colors.blue.shade200),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.directions_car, size: 15, color: Colors.blue.shade800),
          const SizedBox(width: 6),
          Text(
            'Xe: $_plateScope',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.bold,
              color: Colors.blue.shade900,
            ),
          ),
          const SizedBox(width: 6),
          InkWell(
            onTap: () {
              setState(() {
                _plateScope = null;
                _currentPage = 1;
              });
              _loadRequests();
            },
            child: Icon(Icons.close, size: 15, color: Colors.blue.shade800),
          ),
        ],
      ),
    );

    Widget buildSearchField() => SizedBox(
      height: 36,
      child: TextField(
        controller: _searchCtrl,
        style: const TextStyle(fontSize: 12.5),
        textAlignVertical: TextAlignVertical.center,
        onChanged: (v) {
          setState(() {
            _searchQuery = v;
            _currentPage = 1;
          });
          _notifyCount();
        },
        decoration: InputDecoration(
          isDense: true,
          constraints: const BoxConstraints(minHeight: 36, maxHeight: 36),
          hintText: 'Tìm biển số, tài xế, cây dầu, ghi chú...',
          hintStyle: const TextStyle(fontSize: 12.5),
          prefixIcon: const Icon(Icons.search, size: 16),
          prefixIconConstraints: const BoxConstraints(
            minWidth: 34,
            minHeight: 36,
            maxHeight: 36,
          ),
          suffixIcon: _searchQuery.isNotEmpty
              ? IconButton(
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 32,
                    minHeight: 36,
                    maxHeight: 36,
                  ),
                  icon: const Icon(Icons.clear, size: 15),
                  onPressed: () {
                    _searchCtrl.clear();
                    setState(() {
                      _searchQuery = '';
                      _currentPage = 1;
                    });
                    _notifyCount();
                  },
                )
              : null,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: 0,
          ),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(4)),
        ),
      ),
    );

    Widget buildStatusDropdown() => SizedBox(
      height: 36,
      child: DropdownButtonFormField<String>(
        initialValue: _statusFilter,
        isExpanded: true,
        isDense: true,
        iconSize: 18,
        style: const TextStyle(
          fontSize: 12.5,
          color: Colors.black87,
          fontFamily: 'Nunito',
        ),
        decoration: InputDecoration(
          isDense: true,
          constraints: const BoxConstraints(minHeight: 36, maxHeight: 36),
          prefixIcon: const Icon(Icons.filter_alt_outlined, size: 17),
          prefixIconConstraints: const BoxConstraints(
            minWidth: 34,
            minHeight: 36,
            maxHeight: 36,
          ),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: 0,
          ),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(4)),
        ),
        items: const [
          DropdownMenuItem(value: 'ALL', child: Text('Tất cả trạng thái')),
          DropdownMenuItem(value: 'pending', child: Text('Chờ duyệt')),
          DropdownMenuItem(value: 'approved', child: Text('Đang mở QR')),
          DropdownMenuItem(value: 'completed', child: Text('Đã hoàn tất')),
          DropdownMenuItem(value: 'rejected', child: Text('Đã từ chối')),
        ],
        onChanged: (v) {
          if (v != null) {
            setState(() {
              _statusFilter = v;
              _currentPage = 1;
            });
            _notifyCount();
          }
        },
      ),
    );

    Widget buildDateBtn({required bool isStart}) {
      final dt = isStart ? _startDate : _endDate;
      return SizedBox(
        height: 36,
        child: OutlinedButton.icon(
          style: OutlinedButton.styleFrom(
            foregroundColor: dt != null ? Colors.blue.shade800 : Colors.black87,
            side: BorderSide(
              color: dt != null ? Colors.blue.shade400 : Colors.grey.shade400,
            ),
            minimumSize: const Size(0, 36),
            fixedSize: const Size.fromHeight(36),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(4),
            ),
          ),
          icon: Icon(
            isStart ? Icons.calendar_today : Icons.event,
            size: 14,
          ),
          label: Text(
            dt != null
                ? '${isStart ? 'Từ' : 'Đến'}: ${_fmtDate(dt)}'
                : (isStart ? 'Từ ngày' : 'Đến ngày'),
            style: const TextStyle(fontSize: 12.5),
          ),
          onPressed: () => _pickDate(isStart: isStart),
        ),
      );
    }

    Widget buildReloadBtn() => SizedBox(
      height: 36,
      child: OutlinedButton.icon(
        style: OutlinedButton.styleFrom(
          foregroundColor: Colors.blue.shade800,
          side: BorderSide(color: Colors.blue.shade300),
          minimumSize: const Size(0, 36),
          fixedSize: const Size.fromHeight(36),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        ),
        icon: const Icon(Icons.refresh, size: 15),
        label: const Text(
          'Tải lại',
          style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
        ),
        onPressed: _loadRequests,
      ),
    );

    return Container(
      color: Colors.white,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: LayoutBuilder(
              builder: (ctx, c) {
                final bool isWide = c.maxWidth >= 820;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (isWide)
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          if (_plateScope != null) ...[
                            buildPlateChip(),
                            const SizedBox(width: 10),
                          ],
                          Expanded(flex: 3, child: buildSearchField()),
                          const SizedBox(width: 10),
                          Expanded(flex: 2, child: buildStatusDropdown()),
                          const SizedBox(width: 10),
                          buildDateBtn(isStart: true),
                          const SizedBox(width: 8),
                          buildDateBtn(isStart: false),
                          if (_startDate != null || _endDate != null) ...[
                            const SizedBox(width: 4),
                            SizedBox(
                              height: 36,
                              child: TextButton(
                                style: TextButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                ),
                                onPressed: () {
                                  setState(() {
                                    _startDate = null;
                                    _endDate = null;
                                    _currentPage = 1;
                                  });
                                  _notifyCount();
                                },
                                child: Text(
                                  'Xóa ngày',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: Colors.red.shade700,
                                  ),
                                ),
                              ),
                            ),
                          ],
                          const SizedBox(width: 10),
                          buildReloadBtn(),
                        ],
                      )
                    else
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (_plateScope != null) buildPlateChip(),
                          SizedBox(width: 260, child: buildSearchField()),
                          SizedBox(width: 190, child: buildStatusDropdown()),
                          buildDateBtn(isStart: true),
                          buildDateBtn(isStart: false),
                          if (_startDate != null || _endDate != null)
                            TextButton(
                              onPressed: () {
                                setState(() {
                                  _startDate = null;
                                  _endDate = null;
                                  _currentPage = 1;
                                });
                                _notifyCount();
                              },
                              child: Text(
                                'Xóa ngày',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Colors.red.shade700,
                                ),
                              ),
                            ),
                          buildReloadBtn(),
                        ],
                      ),
                    const SizedBox(height: 10),
                    if (isWide)
                      Row(
                        children: [
                          Expanded(
                            child: _chip(
                              'Tổng: $total lượt',
                              Colors.blueGrey.shade800,
                              Colors.grey.shade100,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: _chip(
                              'Chờ duyệt: $pendingCnt',
                              Colors.orange.shade900,
                              Colors.orange.shade50,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: _chip(
                              'Đang mở QR: $approvedCnt',
                              Colors.green.shade900,
                              Colors.green.shade50,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: _chip(
                              'Hoàn tất: $doneCnt',
                              Colors.teal.shade900,
                              Colors.teal.shade50,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: _chip(
                              'Tổng dầu: ${litersSum.toStringAsFixed(1)} lít',
                              Colors.blue.shade900,
                              Colors.blue.shade50,
                            ),
                          ),
                        ],
                      )
                    else
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          _chip('Tổng: $total lượt', Colors.blueGrey.shade800, Colors.grey.shade100),
                          _chip('Chờ duyệt: $pendingCnt', Colors.orange.shade900, Colors.orange.shade50),
                          _chip('Đang mở QR: $approvedCnt', Colors.green.shade900, Colors.green.shade50),
                          _chip('Hoàn tất: $doneCnt', Colors.teal.shade900, Colors.teal.shade50),
                          _chip('Tổng dầu: ${litersSum.toStringAsFixed(1)} lít', Colors.blue.shade900, Colors.blue.shade50),
                        ],
                      ),
                  ],
                );
              },
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: CenterLoadingOverlay(
              isLoading: _isLoading,
              message: 'Đang tải lịch sử đề xuất đổ dầu...',
              child: _isLoading
                  ? const SizedBox.expand()
                  : filtered.isEmpty
                  ? Center(
                      child: Text(
                        _plateScope != null
                            ? 'Xe $_plateScope chưa có lịch sử đề xuất đổ dầu nào.'
                            : 'Chưa có dữ liệu lịch sử đề xuất đổ dầu.',
                        style: TextStyle(
                          fontSize: 13.5,
                          color: Colors.grey.shade600,
                        ),
                      ),
                    )
                  : VirtualizedDataTable(
                      headingRowHeight: 44,
                      rowHeight: 68,
                      horizontalMargin: 16,
                      columnSpacing: 16,
                      minTableWidth: 1120,
                      columnFlexes: const [15, 11, 13, 14, 15, 11, 15, 20],
                      hasMore: hasMore,
                      onLoadMore: () {
                        if (visibleCount < total) {
                          setState(() => _currentPage++);
                        }
                      },
                      columns: const [
                        DataColumn(label: Text('Thời gian đề xuất', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5))),
                        DataColumn(label: Text('Biển số xe', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5))),
                        DataColumn(label: Text('Tài xế', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5))),
                        DataColumn(label: Text('Cây dầu', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5))),
                        DataColumn(label: Text('ODO & Số lít', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5))),
                        DataColumn(label: Text('Ảnh chứng từ', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5))),
                        DataColumn(label: Text('Trạng thái & Người duyệt', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5))),
                        DataColumn(label: Text('Thao tác', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5))),
                      ],
                      itemCount: visibleCount,
                      rowBuilder: (i) {
                        final it = filtered[i];
                        final st = '${it['status'] ?? 'pending'}'.toLowerCase();
                        final approver = '${it['approved_by_name'] ?? ''}'.trim();
                        final int pCnt =
                            ('${it['before_taplo_photo_url'] ?? ''}'.trim().isNotEmpty ? 1 : 0) +
                            ('${it['after_taplo_photo_url'] ?? ''}'.trim().isNotEmpty ? 1 : 0) +
                            ('${it['fuel_tank_photo_url'] ?? ''}'.trim().isNotEmpty ? 1 : 0) +
                            ('${it['fuel_receipt_photo_url'] ?? ''}'.trim().isNotEmpty ? 1 : 0);
                        final liters = _fmtNum(it['liters_filled']);
                        final aiSt = '${it['ai_ocr_status'] ?? ''}'
                            .trim()
                            .toLowerCase();
                        final bool aiAlert =
                            it['ai_anomaly_flag'] == true;
                        final rowPlate =
                            '${it['plate_number'] ?? 'N/A'}';
                        final rowDriver =
                            '${it['resolved_driver_name'] ?? it['driver_name'] ?? ''}'
                                .trim();
                        return DataRow(
                          color: WidgetStateProperty.all(
                            i.isEven ? Colors.white : Colors.grey.shade50,
                          ),
                          cells: [
                            DataCell(Text(_fmtDateTime(it['requested_at']), style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600), overflow: TextOverflow.ellipsis)),
                            DataCell(Text(rowPlate, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold), overflow: TextOverflow.ellipsis)),
                            DataCell(Text(rowDriver.isNotEmpty ? rowDriver : '--', style: const TextStyle(fontSize: 12.5), overflow: TextOverflow.ellipsis)),
                            DataCell(Text('${it['resolved_gas_station_name'] ?? it['gas_station_name'] ?? '--'}', style: const TextStyle(fontSize: 12.5), overflow: TextOverflow.ellipsis)),
                            DataCell(
                              Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text('${_fmtNum(it['before_odo_km'])} -> ${_fmtNum(it['after_odo_km'])} km', style: const TextStyle(fontSize: 12), overflow: TextOverflow.ellipsis),
                                  if (liters != '--')
                                    Text('$liters lít', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold, color: Colors.orange.shade900), overflow: TextOverflow.ellipsis),
                                  if (aiAlert)
                                    Text('AI cảnh báo lệch', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.bold, color: Colors.red.shade700), overflow: TextOverflow.ellipsis),
                                ],
                              ),
                            ),
                            DataCell(
                              InkWell(
                                onTap: () => _showDetail(it),
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '$pCnt/4 ảnh',
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: Colors.blue.shade800,
                                        fontWeight: FontWeight.w600,
                                        decoration: TextDecoration.underline,
                                      ),
                                    ),
                                    if (aiSt == 'done')
                                      Text(
                                        'AI đã đọc',
                                        style: TextStyle(
                                          fontSize: 10.5,
                                          fontWeight: FontWeight.w600,
                                          color: aiAlert ? Colors.red.shade700 : Colors.teal.shade700,
                                        ),
                                      )
                                    else if (aiSt == 'processing')
                                      Text(
                                        'AI đang đọc...',
                                        style: TextStyle(
                                          fontSize: 10.5,
                                          color: Colors.indigo.shade700,
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                            DataCell(
                              Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  _badge(st),
                                  if (approver.isNotEmpty)
                                    Text('Bởi: $approver', style: TextStyle(fontSize: 11, color: Colors.grey.shade600), overflow: TextOverflow.ellipsis),
                                ],
                              ),
                            ),
                            DataCell(
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  OutlinedButton(
                                    style: OutlinedButton.styleFrom(
                                      minimumSize: const Size(0, 32),
                                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                      padding: const EdgeInsets.symmetric(horizontal: 8),
                                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                                    ),
                                    onPressed: () => _showDetail(it),
                                    child: const Text('Chi tiết', style: TextStyle(fontSize: 11.5)),
                                  ),
                                  if (_isAdminUser(context)) ...[
                                    const SizedBox(width: 6),
                                    OutlinedButton.icon(
                                      style: OutlinedButton.styleFrom(
                                        foregroundColor: Colors.blue.shade800,
                                        side: BorderSide(
                                          color: Colors.blue.shade300,
                                        ),
                                        minimumSize: const Size(0, 32),
                                        tapTargetSize:
                                            MaterialTapTargetSize.shrinkWrap,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                        ),
                                        shape: RoundedRectangleBorder(
                                          borderRadius: BorderRadius.circular(4),
                                        ),
                                      ),
                                      icon: const Icon(Icons.edit, size: 13.5),
                                      label: const Text(
                                        'Sửa',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                      onPressed: () => _showEditDialog(it),
                                    ),
                                  ],
                                  if (st == 'pending') ...[
                                    const SizedBox(width: 6),
                                    ElevatedButton(
                                      style: ElevatedButton.styleFrom(
                                        backgroundColor: Colors.green.shade700,
                                        foregroundColor: Colors.white,
                                        elevation: 0,
                                        minimumSize: const Size(0, 32),
                                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                        padding: const EdgeInsets.symmetric(horizontal: 8),
                                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                                      ),
                                      onPressed: () => _review(it, approve: true),
                                      child: const Text('Duyệt', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold)),
                                    ),
                                  ] else if (st == 'approved') ...[
                                    const SizedBox(width: 6),
                                    ElevatedButton(
                                      style: ElevatedButton.styleFrom(
                                        backgroundColor: Colors.deepOrange.shade800,
                                        foregroundColor: Colors.white,
                                        elevation: 0,
                                        minimumSize: const Size(0, 32),
                                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                        padding: const EdgeInsets.symmetric(horizontal: 8),
                                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                                      ),
                                      onPressed: () => _revokeQr(it),
                                      child: const Text('Thu hồi QR', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold)),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ],
                        );
                      },
                    ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _chip(String text, Color fg, Color bg) => Container(
    alignment: Alignment.center,
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    decoration: BoxDecoration(
      color: bg,
      borderRadius: BorderRadius.circular(4),
      border: Border.all(color: fg.withValues(alpha: 0.2)),
    ),
    child: Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: fg),
    ),
  );
}

class _FuelRequestAdminEditDialog extends StatefulWidget {
  final int requestId;
  final Map<String, dynamic> initialReq;
  final String beforePhotoUrl;
  final String afterPhotoUrl;
  final String tankPhotoUrl;
  final String receiptPhotoUrl;
  final String requestedAtLabel;
  final Widget Function(String title, String url) photoBoxBuilder;
  final Future<List<Map<String, dynamic>>> Function() loadGasStations;
  final Future<Map<String, dynamic>> Function(Map<String, dynamic> payload)
  onSubmit;

  const _FuelRequestAdminEditDialog({
    required this.requestId,
    required this.initialReq,
    required this.beforePhotoUrl,
    required this.afterPhotoUrl,
    this.tankPhotoUrl = '',
    required this.receiptPhotoUrl,
    required this.requestedAtLabel,
    required this.photoBoxBuilder,
    required this.loadGasStations,
    required this.onSubmit,
  });

  @override
  State<_FuelRequestAdminEditDialog> createState() =>
      _FuelRequestAdminEditDialogState();
}

class _FuelRequestAdminEditDialogState
    extends State<_FuelRequestAdminEditDialog> {
  late final TextEditingController _plateCtrl;
  late final TextEditingController _beforeOdoCtrl;
  late final TextEditingController _afterOdoCtrl;
  late final TextEditingController _litersCtrl;
  late final TextEditingController _requestNoteCtrl;
  late final TextEditingController _approvedNoteCtrl;
  late final TextEditingController _completionNoteCtrl;
  late final TextEditingController _reasonCtrl;

  late String _selectedStatus;
  int? _selectedStationId;
  late final String _initialStationName;
  late final bool _hadAiAnomaly;
  late bool _clearAiAnomaly;
  bool _isSaving = false;
  bool _isLoadingStations = true;
  String? _formError;
  List<Map<String, dynamic>> _stations = [];

  static String _numText(dynamic raw) {
    if (raw == null) return '';
    final v = raw is num ? raw.toDouble() : double.tryParse(raw.toString());
    if (v == null) return '';
    return v == v.roundToDouble() ? v.toInt().toString() : v.toString();
  }

  @override
  void initState() {
    super.initState();
    final req = widget.initialReq;
    _plateCtrl = TextEditingController(
      text: '${req['plate_number'] ?? ''}'.trim(),
    );
    _beforeOdoCtrl = TextEditingController(
      text: _numText(req['before_odo_km']),
    );
    _afterOdoCtrl = TextEditingController(text: _numText(req['after_odo_km']));
    _litersCtrl = TextEditingController(text: _numText(req['liters_filled']));
    _requestNoteCtrl = TextEditingController(
      text: '${req['request_note'] ?? ''}'.trim(),
    );
    _approvedNoteCtrl = TextEditingController(
      text: '${req['approved_note'] ?? ''}'.trim(),
    );
    _completionNoteCtrl = TextEditingController(
      text: '${req['completion_note'] ?? ''}'.trim(),
    );
    _reasonCtrl = TextEditingController();

    final rawSt = '${req['status'] ?? 'pending'}'.trim().toLowerCase();
    _selectedStatus =
        const ['pending', 'approved', 'completed', 'rejected'].contains(rawSt)
        ? rawSt
        : 'pending';
    _selectedStationId = int.tryParse('${req['gas_station_id'] ?? ''}');
    _initialStationName =
        '${req['resolved_gas_station_name'] ?? req['gas_station_name'] ?? ''}'
            .trim();
    _hadAiAnomaly = req['ai_anomaly_flag'] == true;
    _clearAiAnomaly = _hadAiAnomaly;

    _fetchStations();
  }

  Future<void> _fetchStations() async {
    final loaded = await widget.loadGasStations();
    if (!mounted) return;
    setState(() {
      _stations = loaded;
      _isLoadingStations = false;
      if (_selectedStationId != null &&
          !_stations.any(
            (s) => int.tryParse('${s['id'] ?? ''}') == _selectedStationId,
          )) {
        _selectedStationId = null;
      }
    });
  }

  @override
  void dispose() {
    _plateCtrl.dispose();
    _beforeOdoCtrl.dispose();
    _afterOdoCtrl.dispose();
    _litersCtrl.dispose();
    _requestNoteCtrl.dispose();
    _approvedNoteCtrl.dispose();
    _completionNoteCtrl.dispose();
    _reasonCtrl.dispose();
    super.dispose();
  }

  double? _parseOptNumber(String raw, String fieldLabel) {
    final cleaned = raw.trim().replaceAll(',', '.');
    if (cleaned.isEmpty) return null;
    final parsed = double.tryParse(cleaned);
    if (parsed == null || parsed < 0) {
      throw FormatException('$fieldLabel phải là số không âm hợp lệ.');
    }
    return parsed;
  }

  Future<void> _submitEdit() async {
    if (_isSaving) return;
    final plateVal = _plateCtrl.text.trim();
    if (plateVal.isEmpty) {
      setState(() => _formError = 'Biển số xe không được để trống.');
      return;
    }
    double? beforeOdo;
    double? afterOdo;
    double? liters;
    try {
      beforeOdo = _parseOptNumber(_beforeOdoCtrl.text, 'ODO trước khi đổ');
      afterOdo = _parseOptNumber(_afterOdoCtrl.text, 'ODO sau khi đổ');
      liters = _parseOptNumber(_litersCtrl.text, 'Số lít dầu');
    } on FormatException catch (e) {
      setState(() => _formError = e.message);
      return;
    }
    if (beforeOdo != null &&
        afterOdo != null &&
        beforeOdo > 0 &&
        afterOdo > 0 &&
        afterOdo < beforeOdo) {
      setState(
        () => _formError = 'ODO sau khi đổ không thể nhỏ hơn ODO trước khi đổ.',
      );
      return;
    }

    setState(() {
      _isSaving = true;
      _formError = null;
    });

    final payload = <String, dynamic>{
      'plate_number': plateVal,
      'before_odo_km': beforeOdo,
      'after_odo_km': afterOdo,
      'liters_filled': liters,
      'status': _selectedStatus,
      'request_note': _requestNoteCtrl.text.trim(),
      'approved_note': _approvedNoteCtrl.text.trim(),
      'completion_note': _completionNoteCtrl.text.trim(),
      'gas_station_id': ?_selectedStationId,
      if (_hadAiAnomaly) 'clear_ai_anomaly': _clearAiAnomaly,
      if (_reasonCtrl.text.trim().isNotEmpty)
        'edit_reason': _reasonCtrl.text.trim(),
    };

    final res = await widget.onSubmit(payload);
    if (!mounted) return;
    if (res['success'] == true) {
      final updated = res['data'] is Map
          ? Map<String, dynamic>.from(res['data'] as Map)
          : <String, dynamic>{...widget.initialReq, ...payload};
      Navigator.pop(context, updated);
    } else {
      setState(() {
        _isSaving = false;
        _formError = '${res['message'] ?? 'Không thể cập nhật đề xuất đổ dầu.'}';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    final drvName =
        '${widget.initialReq['resolved_driver_name'] ?? widget.initialReq['driver_name'] ?? '--'}';
    final hasAnyPhoto =
        widget.beforePhotoUrl.isNotEmpty ||
        widget.afterPhotoUrl.isNotEmpty ||
        widget.tankPhotoUrl.isNotEmpty ||
        widget.receiptPhotoUrl.isNotEmpty;

    return Dialog(
      backgroundColor: Colors.white,
      surfaceTintColor: Colors.white,
      constraints: BoxConstraints(
        minWidth: 340,
        maxWidth: math.min(760.0, size.width * 0.94),
        maxHeight: size.height * 0.92,
      ),
      insetPadding: const EdgeInsets.all(16),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 14, 12, 12),
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: Colors.blue.shade50,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Icon(
                    Icons.edit_note,
                    color: Colors.blue.shade800,
                    size: 20,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              'Chỉnh sửa yêu cầu đổ dầu #${widget.requestId}',
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.bold,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.red.shade50,
                              borderRadius: BorderRadius.circular(4),
                              border: Border.all(color: Colors.red.shade200),
                            ),
                            child: Text(
                              'Chỉ Admin',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.bold,
                                color: Colors.red.shade800,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        'Tài xế: $drvName • Thời gian đề xuất: ${widget.requestedAtLabel}',
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.grey.shade700,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close, size: 20),
                  tooltip: 'Đóng',
                  onPressed: _isSaving ? null : () => Navigator.pop(context),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (hasAnyPhoto) ...[
                    Text(
                      'Ảnh chứng từ đối chiếu nhanh (bấm vào ảnh để phóng to):',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: Colors.blueGrey.shade700,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: widget.photoBoxBuilder(
                            '1. Taplo trước đổ',
                            widget.beforePhotoUrl,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: widget.photoBoxBuilder(
                            '2. Taplo sau đổ',
                            widget.afterPhotoUrl,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: widget.photoBoxBuilder(
                            '3. Miệng bình dầu đầy',
                            widget.tankPhotoUrl,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: widget.photoBoxBuilder(
                            '4. Phiếu dầu',
                            widget.receiptPhotoUrl,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                  ],
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _plateCtrl,
                          decoration: const InputDecoration(
                            labelText: 'Biển số xe *',
                            hintText: 'VD: 50E-477.23',
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: DropdownButtonFormField<String>(
                          initialValue: _selectedStatus,
                          isExpanded: true,
                          decoration: const InputDecoration(
                            labelText: 'Trạng thái đề xuất',
                          ),
                          items: const [
                            DropdownMenuItem(
                              value: 'pending',
                              child: Text('Chờ duyệt'),
                            ),
                            DropdownMenuItem(
                              value: 'approved',
                              child: Text('Đang mở QR'),
                            ),
                            DropdownMenuItem(
                              value: 'completed',
                              child: Text('Đã hoàn tất'),
                            ),
                            DropdownMenuItem(
                              value: 'rejected',
                              child: Text('Đã từ chối'),
                            ),
                          ],
                          onChanged: _isSaving
                              ? null
                              : (val) {
                                  if (val != null) {
                                    setState(() => _selectedStatus = val);
                                  }
                                },
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Builder(
                    builder: (context) {
                      final seenStationIds = <int>{};
                      final stationItems = <DropdownMenuItem<int?>>[
                        DropdownMenuItem<int?>(
                          value: null,
                          child: Text(
                            _initialStationName.isNotEmpty
                                ? 'Giữ nguyên ($_initialStationName)'
                                : 'Không chọn cây dầu trong danh mục',
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ];
                      for (final s in _stations) {
                        final sid = int.tryParse('${s['id'] ?? ''}');
                        if (sid == null || !seenStationIds.add(sid)) continue;
                        final sname = '${s['name'] ?? '--'}';
                        stationItems.add(
                          DropdownMenuItem<int?>(
                            value: sid,
                            child: Text(sname, overflow: TextOverflow.ellipsis),
                          ),
                        );
                      }
                      final effectiveStationId =
                          (_selectedStationId != null &&
                              seenStationIds.contains(_selectedStationId))
                          ? _selectedStationId
                          : null;
                      return DropdownButtonFormField<int?>(
                        key: ValueKey(
                          'gs_dropdown_${stationItems.length}_$effectiveStationId',
                        ),
                        initialValue: effectiveStationId,
                        isExpanded: true,
                        decoration: InputDecoration(
                          labelText: 'Cây dầu',
                          helperText: _isLoadingStations
                              ? 'Đang tải danh mục cây dầu...'
                              : null,
                        ),
                        items: stationItems,
                        onChanged: _isSaving
                            ? null
                            : (val) => setState(() => _selectedStationId = val),
                      );
                    },
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _beforeOdoCtrl,
                          keyboardType: const TextInputType.numberWithOptions(
                            decimal: true,
                          ),
                          decoration: const InputDecoration(
                            labelText: 'ODO trước khi đổ (km)',
                            hintText: 'VD: 123456',
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: TextField(
                          controller: _afterOdoCtrl,
                          keyboardType: const TextInputType.numberWithOptions(
                            decimal: true,
                          ),
                          decoration: const InputDecoration(
                            labelText: 'ODO sau khi đổ (km)',
                            hintText: 'VD: 123789',
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: TextField(
                          controller: _litersCtrl,
                          keyboardType: const TextInputType.numberWithOptions(
                            decimal: true,
                          ),
                          decoration: const InputDecoration(
                            labelText: 'Số lít dầu thực đổ (lít)',
                            hintText: 'VD: 185.5',
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _requestNoteCtrl,
                    maxLines: 2,
                    decoration: const InputDecoration(
                      labelText: 'Ghi chú đề xuất của tài xế',
                    ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _approvedNoteCtrl,
                          maxLines: 2,
                          decoration: const InputDecoration(
                            labelText: 'Ghi chú phê duyệt',
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: TextField(
                          controller: _completionNoteCtrl,
                          maxLines: 2,
                          decoration: const InputDecoration(
                            labelText: 'Ghi chú nghiệm thu',
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (_hadAiAnomaly) ...[
                    const SizedBox(height: 10),
                    Material(
                      color: Colors.orange.shade50,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(4),
                        side: BorderSide(color: Colors.orange.shade200),
                      ),
                      child: CheckboxListTile(
                        value: _clearAiAnomaly,
                        hoverColor: Colors.transparent,
                        dense: true,
                        controlAffinity: ListTileControlAffinity.leading,
                        title: const Text(
                          'Xác nhận số liệu đã đối chiếu đúng và gỡ cờ "AI cảnh báo lệch"',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        subtitle:
                            '${widget.initialReq['ai_anomaly_note'] ?? ''}'
                                .trim()
                                .isNotEmpty
                            ? Text(
                                'Cảnh báo hiện tại: ${widget.initialReq['ai_anomaly_note']}',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: Colors.red.shade800,
                                ),
                              )
                            : null,
                        onChanged: _isSaving
                            ? null
                            : (v) =>
                                setState(() => _clearAiAnomaly = v ?? true),
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  TextField(
                    controller: _reasonCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Lý do chỉnh sửa (tùy chọn - lưu nhật ký)',
                      hintText:
                          'VD: Cập nhật lại đúng số lít và ODO theo ảnh phiếu nhận dầu',
                    ),
                  ),
                  if (_formError != null) ...[
                    const SizedBox(height: 10),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.red.shade50,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: Colors.red.shade200),
                      ),
                      child: Text(
                        _formError!,
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.red.shade800,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(72, 36),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                  onPressed: _isSaving ? null : () => Navigator.pop(context),
                  child: const Text('Hủy'),
                ),
                const SizedBox(width: 10),
                ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.blue.shade800,
                    foregroundColor: Colors.white,
                    elevation: 0,
                    minimumSize: const Size(120, 36),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                  icon: _isSaving
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : const Icon(Icons.save_outlined, size: 16),
                  label: Text(
                    _isSaving ? 'Đang lưu...' : 'Lưu thay đổi',
                    style: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  onPressed: _isSaving ? null : _submitEdit,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
