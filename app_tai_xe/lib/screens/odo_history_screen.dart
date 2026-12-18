import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../config/api_config.dart';
import '../services/admin_service.dart';
import '../services/app_state.dart';
import '../widgets/center_loading_overlay.dart';
import '../widgets/virtualized_load_more_table.dart';

/// Màn hình T7: Tra cứu Lịch sử ODO (Km đồng hồ Taplo OCR & Ảnh gốc đối chứng)
/// và Đối chiếu Định mức Vận hành (Nhiên liệu L/100km, Chu kỳ Bảo dưỡng & Thay lốp).
class OdoHistoryScreen extends StatefulWidget {
  final String? initialPlate;
  final void Function(int filtered, int total)? onCountChanged;

  /// Điểm neo kiểm thử (null trong production -> gọi AdminService thật).
  final Future<Map<String, dynamic>> Function({
    String? plateNumber,
    String? sourceType,
    String? dateFrom,
    String? dateTo,
    String? search,
    bool onlyAnomaly,
  })? fetchOdoHistory;

  final Future<Map<String, dynamic>> Function({
    required String plateNumber,
    required double fuelNormLPer100km,
    required double oilChangeCycleKm,
    required double tireChangeCycleKm,
    double? lastOilChangeKm,
    double? lastTireChangeKm,
    String? note,
  })? updateVehicleOdoNorm;

  final Future<Map<String, dynamic>> Function({
    required String plateNumber,
    required String sourceType,
    required double odoKm,
    double? kmOcr,
    double? litersFilled,
    String? orderCode,
    String? photoUrl,
    String? note,
  })? createManualOdoRecord;

  final Future<Map<String, dynamic>> Function({
    String? plateNumber,
    String? sourceType,
    String? dateFrom,
    String? dateTo,
    String? search,
    bool onlyAnomaly,
  })? exportOdoHistoryExcel;

  final Future<String?> Function(String filename, Uint8List bytes)?
  saveExcelFile;

  final Future<Map<String, dynamic>> Function({
    int? historyId,
    required String sourceType,
    int? sourceId,
    required String plateNumber,
    String? photoUrl,
    String? orderCode,
    String? recordedAt,
    String? recordedBy,
    String? note,
    String? extraPhotoUrl,
    double? litersFilled,
    bool overwriteConfirmed,
    double? applyOdoKm,
  })? reocrOdoRecord;

  const OdoHistoryScreen({
    super.key,
    this.initialPlate,
    this.onCountChanged,
    this.fetchOdoHistory,
    this.updateVehicleOdoNorm,
    this.createManualOdoRecord,
    this.exportOdoHistoryExcel,
    this.saveExcelFile,
    this.reocrOdoRecord,
  });

  /// Quyền truy cập: Admin, Quản lý (manager) và Điều phối (dispatcher).
  static bool canAccess(AppState state) {
    final username = (state.currentUsername ?? '').trim().toLowerCase();
    if (username == 'admin') return true;
    return state.userRoles.any(
      (r) => const ['admin', 'manager', 'dispatcher'].contains(r.toLowerCase()),
    );
  }

  @override
  State<OdoHistoryScreen> createState() => _OdoHistoryScreenState();
}

class _OdoHistoryScreenState extends State<OdoHistoryScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  final TextEditingController _searchCtrl = TextEditingController();
  final NumberFormat _kmFmt = NumberFormat('#,##0.##', 'vi_VN');

  bool _isLoading = true;
  bool _isExporting = false;
  String? _loadError;
  final Set<String> _reocrBusyUids = <String>{};

  List<Map<String, dynamic>> _items = [];
  List<Map<String, dynamic>> _vehicleNorms = [];
  Map<String, dynamic> _summary = {};
  List<String> _plates = [];
  List<Map<String, String>> _sourceTypes = const [
    {'code': 'ALL', 'label': 'Tất cả nghiệp vụ'},
    {'code': 'inspection', 'label': 'Kiểm tra xe tuần (8 ảnh Thứ Bảy)'},
    {'code': 'order_pump_slip_before', 'label': 'Giao hàng - B1. Vào nhà máy'},
    {'code': 'order_arrival_photo', 'label': 'Giao hàng - B3. Đến công trình'},
    {'code': 'fuel_before', 'label': 'Đổ dầu - Trước khi đổ'},
    {'code': 'fuel_after', 'label': 'Đổ dầu - Sau khi đổ'},
    {'code': 'maintenance', 'label': 'Thay nhớt / Bảo dưỡng định kỳ'},
    {'code': 'tire', 'label': 'Thay lốp'},
    {'code': 'manual_odo', 'label': 'Ghi nhận ODO chuẩn hóa'},
  ];

  // Bộ lọc
  String _selectedPlate = 'ALL';
  String _selectedSourceType = 'ALL';
  DateTime? _dateFrom;
  DateTime? _dateTo;
  String _searchQuery = '';
  bool _onlyAnomaly = false;

  // Tải thêm cuộn vô hạn (VirtualizedDataTable)
  int _historyPage = 1;
  static const int _historyPageSize = 30;
  int _normsPage = 1;
  static const int _normsPageSize = 30;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    _tabController.addListener(() {
      if (mounted) setState(() {});
    });
    if (widget.initialPlate != null && widget.initialPlate!.trim().isNotEmpty) {
      _selectedPlate = widget.initialPlate!.trim().toUpperCase();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _loadData();
    });
  }

  @override
  void dispose() {
    _tabController.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  String _formatDateIso(DateTime dt) =>
      '${dt.year.toString().padLeft(4, '0')}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';

  String _formatDateVn(DateTime dt) =>
      '${dt.day.toString().padLeft(2, '0')}/${dt.month.toString().padLeft(2, '0')}/${dt.year}';

  String _formatDateTimeVn(dynamic raw) {
    final s = (raw ?? '').toString().trim();
    if (s.isEmpty) return '--';
    try {
      final dt = DateTime.parse(s).toLocal();
      final hh = dt.hour.toString().padLeft(2, '0');
      final mi = dt.minute.toString().padLeft(2, '0');
      final dd = dt.day.toString().padLeft(2, '0');
      final mm = dt.month.toString().padLeft(2, '0');
      return '$hh:$mi  $dd/$mm/${dt.year}';
    } catch (_) {
      return s;
    }
  }

  String _formatKm(dynamic raw, {String suffix = ' km'}) {
    if (raw == null) return '--';
    final v = raw is num ? raw.toDouble() : double.tryParse(raw.toString());
    if (v == null) return '--';
    return '${_kmFmt.format(v)}$suffix';
  }

  String _resolveImgUrl(dynamic raw) {
    final t = (raw ?? '').toString().trim();
    if (t.isEmpty) return '';
    if (t.startsWith('http://') || t.startsWith('https://')) return t;
    return t.startsWith('/') ? '${ApiConfig.host}$t' : '${ApiConfig.host}/$t';
  }

  Future<void> _loadData() async {
    if (mounted) {
      setState(() {
        _isLoading = true;
        _loadError = null;
      });
    }
    final fetcher = widget.fetchOdoHistory ?? AdminService.fetchOdoHistory;
    final res = await fetcher(
      plateNumber: _selectedPlate == 'ALL' ? null : _selectedPlate,
      sourceType: _selectedSourceType == 'ALL' ? null : _selectedSourceType,
      dateFrom: _dateFrom != null ? _formatDateIso(_dateFrom!) : null,
      dateTo: _dateTo != null ? _formatDateIso(_dateTo!) : null,
      search: _searchQuery.trim().isEmpty ? null : _searchQuery.trim(),
      onlyAnomaly: _onlyAnomaly,
    );
    if (!mounted) return;
    if (res['ok'] == true && res['data'] is Map) {
      final data = Map<String, dynamic>.from(res['data'] as Map);
      final rawItems = (data['items'] is List) ? (data['items'] as List) : [];
      final rawNorms = (data['vehicle_norms'] is List)
          ? (data['vehicle_norms'] as List)
          : [];
      final rawPlates = (data['plates'] is List)
          ? (data['plates'] as List)
          : [];
      final rawTypes = (data['source_types'] is List)
          ? (data['source_types'] as List)
          : [];

      final parsedPlates = rawPlates
          .map((e) => e.toString().trim().toUpperCase())
          .where((e) => e.isNotEmpty)
          .toSet()
          .toList()
        ..sort();
      if (_selectedPlate != 'ALL' && !parsedPlates.contains(_selectedPlate)) {
        parsedPlates.insert(0, _selectedPlate);
      }

      final parsedTypes = rawTypes
          .whereType<Map>()
          .map(
            (m) => {
              'code': (m['code'] ?? '').toString(),
              'label': (m['label'] ?? '').toString(),
            },
          )
          .where((m) => (m['code'] ?? '').isNotEmpty)
          .toList();

      final items = rawItems
          .whereType<Map>()
          .map((m) => Map<String, dynamic>.from(m))
          .toList();
      final norms = rawNorms
          .whereType<Map>()
          .map((m) => Map<String, dynamic>.from(m))
          .toList();

      setState(() {
        _items = items;
        _vehicleNorms = norms;
        _summary = data['summary'] is Map
            ? Map<String, dynamic>.from(data['summary'] as Map)
            : {};
        _plates = parsedPlates;
        if (parsedTypes.isNotEmpty) _sourceTypes = parsedTypes;
        _historyPage = 1;
        _normsPage = 1;
        _isLoading = false;
      });
      widget.onCountChanged?.call(items.length, items.length);
    } else {
      setState(() {
        _loadError =
            (res['message'] ?? 'Không tải được dữ liệu lịch sử ODO').toString();
        _isLoading = false;
      });
    }
  }

  Future<void> _pickDate({required bool isFrom}) async {
    final picked = await showDatePicker(
      context: context,
      initialDate: isFrom
          ? (_dateFrom ?? DateTime.now())
          : (_dateTo ?? _dateFrom ?? DateTime.now()),
      firstDate: DateTime(2020),
      lastDate: DateTime(2035),
      helpText: isFrom ? 'CHỌN TỪ NGÀY' : 'CHỌN ĐẾN NGÀY',
      cancelText: 'HỦY',
      confirmText: 'CHỌN',
    );
    if (picked == null) return;
    setState(() {
      if (isFrom) {
        _dateFrom = picked;
        if (_dateTo != null && _dateTo!.isBefore(picked)) _dateTo = picked;
      } else {
        _dateTo = picked;
        if (_dateFrom != null && _dateFrom!.isAfter(picked)) _dateFrom = picked;
      }
      _historyPage = 1;
      _normsPage = 1;
    });
    await _loadData();
  }

  void _clearFilters() {
    setState(() {
      _selectedPlate = 'ALL';
      _selectedSourceType = 'ALL';
      _dateFrom = null;
      _dateTo = null;
      _searchQuery = '';
      _searchCtrl.clear();
      _onlyAnomaly = false;
      _historyPage = 1;
      _normsPage = 1;
    });
    _loadData();
  }

  Future<void> _exportExcel() async {
    if (_isExporting) return;
    setState(() => _isExporting = true);
    try {
      final exporter =
          widget.exportOdoHistoryExcel ?? AdminService.exportOdoHistoryExcel;
      final res = await exporter(
        plateNumber: _selectedPlate == 'ALL' ? null : _selectedPlate,
        sourceType: _selectedSourceType == 'ALL' ? null : _selectedSourceType,
        dateFrom: _dateFrom != null ? _formatDateIso(_dateFrom!) : null,
        dateTo: _dateTo != null ? _formatDateIso(_dateTo!) : null,
        search: _searchQuery.trim().isEmpty ? null : _searchQuery.trim(),
        onlyAnomaly: _onlyAnomaly,
      );
      if (!mounted) return;
      if (res['ok'] != true || res['bytes'] is! Uint8List) {
        _showSnack(
          (res['message'] ?? 'Không xuất được báo cáo Excel ODO').toString(),
          isError: true,
        );
        return;
      }
      final bytes = res['bytes'] as Uint8List;
      final filename = (res['filename'] ?? 'Lich_Su_ODO_Dinh_Muc.xlsx')
          .toString();

      String? savedPath;
      if (widget.saveExcelFile != null) {
        savedPath = await widget.saveExcelFile!(filename, bytes);
      } else {
        savedPath = await FilePicker.platform.saveFile(
          dialogTitle: 'Lưu báo cáo Lịch sử ODO & Định mức',
          fileName: filename,
          type: FileType.custom,
          allowedExtensions: const ['xlsx'],
          bytes: bytes,
        );
      }
      if (!mounted) return;
      if (savedPath == null || savedPath.trim().isEmpty) {
        _showSnack('Đã hủy thao tác lưu file Excel.');
        return;
      }
      _showSnack('Đã xuất báo cáo Excel ODO thành công: $filename');
    } catch (e) {
      if (mounted) {
        _showSnack('Lỗi xuất file Excel ODO: $e', isError: true);
      }
    } finally {
      if (mounted) setState(() => _isExporting = false);
    }
  }

  void _showSnack(String msg, {bool isError = false}) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(msg),
        backgroundColor: isError ? Colors.red.shade700 : Colors.green.shade700,
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 56),
      ),
    );
  }

  int? _asInt(dynamic raw) {
    if (raw == null) return null;
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    return int.tryParse(raw.toString());
  }

  double? _asDouble(dynamic raw) {
    if (raw == null) return null;
    if (raw is num) return raw.toDouble();
    return double.tryParse(raw.toString());
  }

  Future<Map<String, dynamic>> _callReocrApi(
    Map<String, dynamic> item, {
    bool overwriteConfirmed = false,
    double? applyOdoKm,
  }) async {
    final fn = widget.reocrOdoRecord ?? AdminService.reocrOdoHistoryRecord;
    return fn(
      historyId: _asInt(item['id']),
      sourceType: (item['source_type'] ?? 'manual_odo').toString(),
      sourceId: _asInt(item['source_id']),
      plateNumber: (item['plate_number'] ?? '').toString(),
      photoUrl: (item['photo_url'] ?? '').toString(),
      orderCode: (item['order_code'] ?? '').toString().trim().isEmpty
          ? null
          : item['order_code'].toString(),
      recordedAt: (item['recorded_at'] ?? '').toString().trim().isEmpty
          ? null
          : item['recorded_at'].toString(),
      recordedBy: (item['recorded_by'] ?? item['driver_name'] ?? '')
          .toString()
          .trim()
          .isEmpty
          ? null
          : (item['recorded_by'] ?? item['driver_name']).toString(),
      note: (item['note'] ?? '').toString().trim().isEmpty
          ? null
          : item['note'].toString(),
      extraPhotoUrl: (item['extra_photo_url'] ?? '').toString().trim().isEmpty
          ? null
          : item['extra_photo_url'].toString(),
      litersFilled: _asDouble(item['liters_filled']),
      overwriteConfirmed: overwriteConfirmed,
      applyOdoKm: applyOdoKm,
    );
  }

  Map<String, dynamic>? _findMatchingLoadedItem(
    Map<String, dynamic> original, {
    int? historyId,
  }) {
    final st = (original['source_type'] ?? '').toString();
    final sid = _asInt(original['source_id']);
    final uid = (original['uid'] ?? '').toString();
    for (final it in _items) {
      if (historyId != null && _asInt(it['id']) == historyId) return it;
      if (sid != null &&
          (it['source_type'] ?? '').toString() == st &&
          _asInt(it['source_id']) == sid) {
        return it;
      }
      if (uid.isNotEmpty && (it['uid'] ?? '').toString() == uid) return it;
    }
    return null;
  }

  Future<void> _reocrFromRow(Map<String, dynamic> item) async {
    final uid = (item['uid'] ?? '').toString();
    final photoUrl = (item['photo_url'] ?? '').toString().trim();
    if (photoUrl.isEmpty || _reocrBusyUids.contains(uid)) return;
    setState(() => _reocrBusyUids.add(uid));
    try {
      final res = await _callReocrApi(item);
      if (!mounted) return;
      if (res['ok'] == true && res['readable'] == true) {
        final msg = (res['message'] ?? 'AI đã đọc xong chỉ số ODO.').toString();
        _showSnack(msg);
        await _loadData();
      } else {
        final msg =
            (res['message'] ?? 'AI chưa đọc được chỉ số ODO trên ảnh này.')
                .toString();
        _showSnack(msg, isError: true);
      }
    } finally {
      if (mounted) {
        setState(() => _reocrBusyUids.remove(uid));
      }
    }
  }

  Future<void> _showPhotoEvidenceDialog(Map<String, dynamic> item) async {
    Map<String, dynamic> current = Map<String, dynamic>.from(item);
    bool isScanningAi = false;
    bool isApplyingKm = false;
    Map<String, dynamic>? aiResult;
    String? aiError;

    await showDialog<void>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setDlgState) {
            final mainUrl = _resolveImgUrl(current['photo_url']);
            final extraUrl = _resolveImgUrl(current['extra_photo_url']);
            final isAnom = current['anomaly_flag'] == true;
            final currentOdo = _asDouble(current['odo_km']);
            final aiReadKm = aiResult != null
                ? _asDouble(aiResult!['ai_odo_km'])
                : null;
            final canApplyAiKm =
                aiResult != null &&
                aiResult!['readable'] == true &&
                aiReadKm != null &&
                aiReadKm > 0 &&
                (currentOdo == null || (currentOdo - aiReadKm).abs() >= 0.5);

            Future<void> runAiReocr({double? applyOdoKm}) async {
              if (isScanningAi || isApplyingKm) return;
              setDlgState(() {
                if (applyOdoKm != null) {
                  isApplyingKm = true;
                } else {
                  isScanningAi = true;
                }
                aiError = null;
              });
              final res = await _callReocrApi(
                current,
                overwriteConfirmed: applyOdoKm != null,
                applyOdoKm: applyOdoKm,
              );
              if (!mounted) return;
              if (res['ok'] == true) {
                final newHistoryId = _asInt(res['history_id']);
                final updatedItem = Map<String, dynamic>.from(current);
                if (res['readable'] == true) {
                  if (res['odo_km'] != null) {
                    updatedItem['odo_km'] = res['odo_km'];
                  }
                  if (res['km_ocr'] != null) {
                    updatedItem['km_ocr'] = res['km_ocr'];
                  } else if (res['ai_odo_km'] != null) {
                    updatedItem['km_ocr'] = res['ai_odo_km'];
                  }
                  if (newHistoryId != null) {
                    updatedItem['id'] = newHistoryId;
                  }
                  if (res.containsKey('anomaly')) {
                    updatedItem['anomaly_flag'] = res['anomaly'] == true;
                  }
                  if (res.containsKey('anomaly_note')) {
                    final noteStr = (res['anomaly_note'] ?? '').toString().trim();
                    updatedItem['anomaly_note'] = noteStr.isEmpty ? null : noteStr;
                  }
                }
                if (ctx.mounted) {
                  setDlgState(() {
                    current = updatedItem;
                    aiResult = res;
                    isScanningAi = false;
                    isApplyingKm = false;
                  });
                }
                if (res['updated'] == true) {
                  await _loadData();
                  if (mounted && ctx.mounted) {
                    final refreshed = _findMatchingLoadedItem(
                      updatedItem,
                      historyId: newHistoryId,
                    );
                    if (refreshed != null) {
                      setDlgState(() {
                        current = Map<String, dynamic>.from(refreshed);
                      });
                    }
                  }
                }
              } else {
                if (ctx.mounted) {
                  setDlgState(() {
                    aiError =
                        (res['message'] ?? 'Không thể chạy AI đọc lại chỉ số ODO.')
                            .toString();
                    isScanningAi = false;
                    isApplyingKm = false;
                  });
                }
              }
            }

            final aiConfidence = aiResult != null
                ? _asDouble(aiResult!['confidence'])
                : null;
            final aiRawText = (aiResult?['raw_text'] ?? '').toString().trim();
            final aiSummary = (aiResult?['summary'] ?? '').toString().trim();
            final aiMessage = (aiResult?['message'] ?? '').toString().trim();

            return Dialog(
              backgroundColor: Colors.white,
              surfaceTintColor: Colors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: 860,
                  maxHeight: 720,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 12,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.grey.shade50,
                        border: Border(
                          bottom: BorderSide(color: Colors.grey.shade300),
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.speed,
                            color: isAnom
                                ? Colors.red.shade700
                                : Colors.blue.shade800,
                            size: 20,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Đối chứng Ảnh gốc Taplo & Chỉ số ODO - Xe ${current['plate_number'] ?? ''}',
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.bold,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.close, size: 20),
                            onPressed: (isScanningAi || isApplyingKm)
                                ? null
                                : () => Navigator.of(ctx).pop(),
                          ),
                        ],
                      ),
                    ),
                    Flexible(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Wrap(
                              spacing: 12,
                              runSpacing: 8,
                              children: [
                                _detailInfoChip(
                                  'Nghiệp vụ',
                                  (current['source_label'] ?? '--').toString(),
                                ),
                                _detailInfoChip(
                                  'Thời gian',
                                  _formatDateTimeVn(current['recorded_at']),
                                ),
                                _detailInfoChip(
                                  'Km xác nhận (ODO)',
                                  _formatKm(current['odo_km']),
                                  highlight: true,
                                ),
                                _detailInfoChip(
                                  'Km AI OCR',
                                  _formatKm(current['km_ocr']),
                                ),
                                _detailInfoChip(
                                  'Biến thiên Km',
                                  current['delta_km'] != null
                                      ? '${(current['delta_km'] as num) >= 0 ? '+' : ''}${_formatKm(current['delta_km'])}'
                                      : '--',
                                ),
                                if (current['liters_filled'] != null)
                                  _detailInfoChip(
                                    'Số lít dầu',
                                    '${_kmFmt.format(current['liters_filled'])} L',
                                  ),
                                if ((current['order_code'] ?? '')
                                    .toString()
                                    .isNotEmpty)
                                  _detailInfoChip(
                                    'Mã đơn',
                                    current['order_code'].toString(),
                                  ),
                                _detailInfoChip(
                                  'Người thực hiện',
                                  (current['driver_name'] ??
                                          current['recorded_by'] ??
                                          '--')
                                      .toString(),
                                ),
                              ],
                            ),
                            if (isScanningAi) ...[
                              const SizedBox(height: 12),
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 10,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.indigo.shade50,
                                  borderRadius: BorderRadius.circular(4),
                                  border: Border.all(
                                    color: Colors.indigo.shade200,
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: Colors.indigo.shade800,
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Text(
                                        'AI đang phân tích ảnh đồng hồ Taplo để đọc lại chỉ số ODO...',
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w600,
                                          color: Colors.indigo.shade900,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                            if (aiError != null) ...[
                              const SizedBox(height: 12),
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: Colors.red.shade50,
                                  borderRadius: BorderRadius.circular(4),
                                  border: Border.all(
                                    color: Colors.red.shade300,
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      Icons.error_outline,
                                      color: Colors.red.shade700,
                                      size: 18,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        aiError!,
                                        style: TextStyle(
                                          color: Colors.red.shade800,
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                            if (aiResult != null) ...[
                              const SizedBox(height: 12),
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: aiResult!['readable'] == true
                                      ? Colors.green.shade50
                                      : Colors.orange.shade50,
                                  borderRadius: BorderRadius.circular(4),
                                  border: Border.all(
                                    color: aiResult!['readable'] == true
                                        ? Colors.green.shade300
                                        : Colors.orange.shade300,
                                  ),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Icon(
                                          aiResult!['readable'] == true
                                              ? Icons.check_circle_outline
                                              : Icons.warning_amber_rounded,
                                          size: 18,
                                          color: aiResult!['readable'] == true
                                              ? Colors.green.shade800
                                              : Colors.orange.shade900,
                                        ),
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: Text(
                                            aiResult!['readable'] == true
                                                ? 'AI đọc được ODO: ${_formatKm(aiReadKm)}'
                                                    '${aiConfidence != null ? ' (độ tin cậy ${(aiConfidence * 100).clamp(0, 100).toStringAsFixed(0)}%)' : ''}'
                                                    '${aiRawText.isNotEmpty ? ' · Chuỗi gốc: $aiRawText' : ''}'
                                                : 'AI chưa đọc rõ chỉ số ODO trên ảnh này',
                                            style: TextStyle(
                                              fontSize: 12.5,
                                              fontWeight: FontWeight.bold,
                                              color: aiResult!['readable'] == true
                                                  ? Colors.green.shade900
                                                  : Colors.orange.shade900,
                                            ),
                                          ),
                                        ),
                                        if (canApplyAiKm) ...[
                                          const SizedBox(width: 8),
                                          OutlinedButton.icon(
                                            key: const Key(
                                              'odo_dialog_apply_ai_km_button',
                                            ),
                                            style: OutlinedButton.styleFrom(
                                              backgroundColor: Colors.white,
                                              foregroundColor:
                                                  Colors.blue.shade800,
                                              side: BorderSide(
                                                color: Colors.blue.shade400,
                                              ),
                                              minimumSize: const Size(0, 32),
                                              fixedSize: const Size.fromHeight(
                                                32,
                                              ),
                                              tapTargetSize:
                                                  MaterialTapTargetSize
                                                      .shrinkWrap,
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 10,
                                                  ),
                                              shape: RoundedRectangleBorder(
                                                borderRadius:
                                                    BorderRadius.circular(4),
                                              ),
                                            ),
                                            icon: isApplyingKm
                                                ? SizedBox(
                                                    width: 12,
                                                    height: 12,
                                                    child:
                                                        CircularProgressIndicator(
                                                          strokeWidth: 2,
                                                          color: Colors
                                                              .blue
                                                              .shade800,
                                                        ),
                                                  )
                                                : const Icon(
                                                    Icons.done_all,
                                                    size: 14,
                                                  ),
                                            label: Text(
                                              isApplyingKm
                                                  ? 'Đang lưu...'
                                                  : 'Áp dụng làm Km xác nhận',
                                              style: const TextStyle(
                                                fontSize: 11.5,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                            onPressed: isApplyingKm
                                                ? null
                                                : () => runAiReocr(
                                                    applyOdoKm: aiReadKm,
                                                  ),
                                          ),
                                        ],
                                      ],
                                    ),
                                    if (aiMessage.isNotEmpty) ...[
                                      const SizedBox(height: 4),
                                      Text(
                                        aiMessage,
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: aiResult!['readable'] == true
                                              ? Colors.green.shade900
                                              : Colors.orange.shade900,
                                        ),
                                      ),
                                    ],
                                    if (aiSummary.isNotEmpty &&
                                        aiSummary != aiMessage) ...[
                                      const SizedBox(height: 4),
                                      Text(
                                        'Nhận xét AI: $aiSummary',
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: Colors.blueGrey.shade800,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ],
                            if (isAnom) ...[
                              const SizedBox(height: 12),
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: Colors.red.shade50,
                                  borderRadius: BorderRadius.circular(4),
                                  border: Border.all(
                                    color: Colors.red.shade300,
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      Icons.warning_amber_rounded,
                                      color: Colors.red.shade700,
                                      size: 18,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        'Cảnh báo bất thường ODO: ${current['anomaly_note'] ?? 'Kiểm tra lại chỉ số đồng hồ'}',
                                        style: TextStyle(
                                          color: Colors.red.shade800,
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                            if ((current['note'] ?? '')
                                .toString()
                                .isNotEmpty) ...[
                              const SizedBox(height: 10),
                              Text(
                                'Ghi chú: ${current['note']}',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: Colors.blueGrey.shade700,
                                ),
                              ),
                            ],
                            const SizedBox(height: 14),
                            const Text(
                              'Ảnh đồng hồ Taplo đối chứng (kéo/cuộn để phóng to):',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            const SizedBox(height: 8),
                            Container(
                              width: double.infinity,
                              height: 320,
                              decoration: BoxDecoration(
                                color: Colors.grey.shade100,
                                borderRadius: BorderRadius.circular(4),
                                border: Border.all(color: Colors.grey.shade300),
                              ),
                              child: mainUrl.isEmpty
                                  ? const Center(
                                      child: Text(
                                        'Bản ghi này chưa có ảnh đồng hồ Taplo đính kèm.',
                                        style: TextStyle(color: Colors.black54),
                                      ),
                                    )
                                  : InteractiveViewer(
                                      minScale: 0.8,
                                      maxScale: 5.0,
                                      child: Image.network(
                                        mainUrl,
                                        fit: BoxFit.contain,
                                        errorBuilder: (_, _, _) => const Center(
                                          child: Text(
                                            'Không tải được ảnh đối chứng từ máy chủ.',
                                            style: TextStyle(color: Colors.red),
                                          ),
                                        ),
                                      ),
                                    ),
                            ),
                            if (extraUrl.isNotEmpty) ...[
                              const SizedBox(height: 14),
                              const Text(
                                'Ảnh chứng từ kèm theo (Phiếu dầu / Biên bản nghiệm thu):',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              const SizedBox(height: 8),
                              Container(
                                width: double.infinity,
                                height: 240,
                                decoration: BoxDecoration(
                                  color: Colors.grey.shade100,
                                  borderRadius: BorderRadius.circular(4),
                                  border: Border.all(
                                    color: Colors.grey.shade300,
                                  ),
                                ),
                                child: InteractiveViewer(
                                  minScale: 0.8,
                                  maxScale: 5.0,
                                  child: Image.network(
                                    extraUrl,
                                    fit: BoxFit.contain,
                                    errorBuilder: (_, _, _) => const Center(
                                      child: Text(
                                        'Không tải được ảnh chứng từ kèm theo.',
                                        style: TextStyle(color: Colors.red),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        border: Border(
                          top: BorderSide(color: Colors.grey.shade300),
                        ),
                      ),
                      child: Row(
                        children: [
                          if (mainUrl.isNotEmpty)
                            OutlinedButton.icon(
                              key: const Key('odo_dialog_ai_reocr_button'),
                              style: OutlinedButton.styleFrom(
                                backgroundColor: Colors.indigo.shade50,
                                foregroundColor: Colors.indigo.shade800,
                                side: BorderSide(
                                  color: Colors.indigo.shade300,
                                ),
                                minimumSize: const Size(0, 36),
                                fixedSize: const Size.fromHeight(36),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                              icon: isScanningAi
                                  ? SizedBox(
                                      width: 14,
                                      height: 14,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: Colors.indigo.shade800,
                                      ),
                                    )
                                  : const Icon(
                                      Icons.document_scanner_outlined,
                                      size: 16,
                                    ),
                              label: Text(
                                isScanningAi
                                    ? 'AI đang đọc ODO...'
                                    : 'AI đọc lại ODO',
                                style: const TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              onPressed: (isScanningAi || isApplyingKm)
                                  ? null
                                  : () => runAiReocr(),
                            ),
                          const Spacer(),
                          ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: Colors.blue.shade800,
                              foregroundColor: Colors.white,
                              elevation: 0,
                              minimumSize: const Size(80, 36),
                              fixedSize: const Size.fromHeight(36),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                            onPressed: (isScanningAi || isApplyingKm)
                                ? null
                                : () => Navigator.of(ctx).pop(),
                            child: const Text('Đóng'),
                          ),
                        ],
                      ),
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

  Widget _detailInfoChip(String label, String value, {bool highlight = false}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: highlight ? Colors.blue.shade50 : Colors.grey.shade100,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(
          color: highlight ? Colors.blue.shade300 : Colors.grey.shade300,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: TextStyle(fontSize: 10.5, color: Colors.blueGrey.shade600),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.bold,
              color: highlight ? Colors.blue.shade900 : Colors.black87,
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _showEditNormDialog(Map<String, dynamic> row) async {
    final plate = (row['plate_number'] ?? '').toString();
    final fuelCtrl = TextEditingController(
      text: (row['fuel_norm_l_per_100km'] ?? 32).toString(),
    );
    final oilCycleCtrl = TextEditingController(
      text: (row['oil_change_cycle_km'] ?? 10000).toString(),
    );
    final tireCycleCtrl = TextEditingController(
      text: (row['tire_change_cycle_km'] ?? 60000).toString(),
    );
    final lastOilCtrl = TextEditingController(
      text: row['last_oil_change_km'] != null
          ? row['last_oil_change_km'].toString()
          : '',
    );
    final lastTireCtrl = TextEditingController(
      text: row['last_tire_change_km'] != null
          ? row['last_tire_change_km'].toString()
          : '',
    );
    final noteCtrl = TextEditingController(
      text: (row['norm_note'] ?? '').toString(),
    );
    bool saving = false;

    await showDialog<void>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setDlgState) {
            return AlertDialog(
              backgroundColor: Colors.white,
              surfaceTintColor: Colors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
              title: Text(
                'Cấu hình Định mức Vận hành - Xe $plate',
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.bold,
                ),
              ),
              content: SizedBox(
                width: 460,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      TextField(
                        key: const Key('norm_fuel_input'),
                        controller: fuelCtrl,
                        keyboardType: const TextInputType.numberWithOptions(
                          decimal: true,
                        ),
                        decoration: const InputDecoration(
                          labelText: 'Định mức nhiên liệu (Lít / 100 km)',
                          isDense: true,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.all(Radius.circular(4)),
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              key: const Key('norm_oil_cycle_input'),
                              controller: oilCycleCtrl,
                              keyboardType:
                                  const TextInputType.numberWithOptions(
                                    decimal: true,
                                  ),
                              decoration: const InputDecoration(
                                labelText: 'Chu kỳ thay nhớt (Km)',
                                isDense: true,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.all(
                                    Radius.circular(4),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: TextField(
                              key: const Key('norm_last_oil_input'),
                              controller: lastOilCtrl,
                              keyboardType:
                                  const TextInputType.numberWithOptions(
                                    decimal: true,
                                  ),
                              decoration: const InputDecoration(
                                labelText: 'Mốc thay nhớt gần nhất (Km)',
                                isDense: true,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.all(
                                    Radius.circular(4),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              key: const Key('norm_tire_cycle_input'),
                              controller: tireCycleCtrl,
                              keyboardType:
                                  const TextInputType.numberWithOptions(
                                    decimal: true,
                                  ),
                              decoration: const InputDecoration(
                                labelText: 'Chu kỳ thay lốp (Km)',
                                isDense: true,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.all(
                                    Radius.circular(4),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: TextField(
                              key: const Key('norm_last_tire_input'),
                              controller: lastTireCtrl,
                              keyboardType:
                                  const TextInputType.numberWithOptions(
                                    decimal: true,
                                  ),
                              decoration: const InputDecoration(
                                labelText: 'Mốc thay lốp gần nhất (Km)',
                                isDense: true,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.all(
                                    Radius.circular(4),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: noteCtrl,
                        maxLines: 2,
                        decoration: const InputDecoration(
                          labelText: 'Ghi chú định mức / vật tư',
                          isDense: true,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.all(Radius.circular(4)),
                          ),
                        ),
                      ),
                    ],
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
                  onPressed: saving ? null : () => Navigator.of(ctx).pop(),
                  child: const Text('Hủy'),
                ),
                ElevatedButton(
                  key: const Key('norm_save_button'),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.blue.shade800,
                    foregroundColor: Colors.white,
                    elevation: 0,
                    minimumSize: const Size(100, 36),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                  onPressed: saving
                      ? null
                      : () async {
                          final fuel = double.tryParse(fuelCtrl.text.trim());
                          final oilCycle = double.tryParse(
                            oilCycleCtrl.text.trim(),
                          );
                          final tireCycle = double.tryParse(
                            tireCycleCtrl.text.trim(),
                          );
                          if (fuel == null ||
                              fuel <= 0 ||
                              oilCycle == null ||
                              oilCycle <= 0 ||
                              tireCycle == null ||
                              tireCycle <= 0) {
                            _showSnack(
                              'Định mức nhiên liệu và chu kỳ Km phải là số dương hợp lệ.',
                              isError: true,
                            );
                            return;
                          }
                          final lastOil = lastOilCtrl.text.trim().isEmpty
                              ? null
                              : double.tryParse(lastOilCtrl.text.trim());
                          final lastTire = lastTireCtrl.text.trim().isEmpty
                              ? null
                              : double.tryParse(lastTireCtrl.text.trim());
                          setDlgState(() => saving = true);
                          final updater =
                              widget.updateVehicleOdoNorm ??
                              AdminService.updateVehicleOdoNorm;
                          final res = await updater(
                            plateNumber: plate,
                            fuelNormLPer100km: fuel,
                            oilChangeCycleKm: oilCycle,
                            tireChangeCycleKm: tireCycle,
                            lastOilChangeKm: lastOil,
                            lastTireChangeKm: lastTire,
                            note: noteCtrl.text.trim(),
                          );
                          if (!mounted) return;
                          setDlgState(() => saving = false);
                          if (res['ok'] == true) {
                            if (ctx.mounted) Navigator.of(ctx).pop();
                            _showSnack(
                              'Đã cập nhật định mức vận hành cho xe $plate.',
                            );
                            await _loadData();
                          } else {
                            _showSnack(
                              (res['message'] ?? 'Không lưu được định mức')
                                  .toString(),
                              isError: true,
                            );
                          }
                        },
                  child: Text(saving ? 'Đang lưu...' : 'Lưu định mức'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _showCreateManualOdoDialog() async {
    String selectedPlate = _selectedPlate != 'ALL'
        ? _selectedPlate
        : (_plates.isNotEmpty ? _plates.first : '');
    final plateCtrl = TextEditingController(text: selectedPlate);
    String sourceType = 'maintenance_after';
    final odoCtrl = TextEditingController();
    final ocrCtrl = TextEditingController();
    final noteCtrl = TextEditingController();
    bool saving = false;

    const manualTypes = [
      {'code': 'maintenance_after', 'label': 'Thay nhớt / Bảo dưỡng - Nghiệm thu'},
      {'code': 'tire_after', 'label': 'Thay lốp - Nghiệm thu'},
      {'code': 'manual_odo', 'label': 'Ghi nhận ODO chuẩn hóa'},
      {'code': 'fuel_after', 'label': 'Đổ dầu - Sau khi đổ'},
    ];

    await showDialog<void>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setDlgState) {
            return AlertDialog(
              backgroundColor: Colors.white,
              surfaceTintColor: Colors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
              title: const Text(
                'Ghi nhận mốc ODO / Bảo dưỡng / Thay lốp',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
              ),
              content: SizedBox(
                width: 440,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_plates.isNotEmpty)
                        DropdownButtonFormField<String>(
                          initialValue: _plates.contains(selectedPlate)
                              ? selectedPlate
                              : _plates.first,
                          isExpanded: true,
                          decoration: const InputDecoration(
                            labelText: 'Biển số xe',
                            isDense: true,
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.all(
                                Radius.circular(4),
                              ),
                            ),
                          ),
                          items: _plates
                              .map(
                                (p) => DropdownMenuItem<String>(
                                  value: p,
                                  child: Text(p),
                                ),
                              )
                              .toList(),
                          onChanged: (v) {
                            if (v != null) {
                              setDlgState(() {
                                selectedPlate = v;
                                plateCtrl.text = v;
                              });
                            }
                          },
                        )
                      else
                        TextField(
                          controller: plateCtrl,
                          decoration: const InputDecoration(
                            labelText: 'Biển số xe (VD: 50H-449.66)',
                            isDense: true,
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.all(
                                Radius.circular(4),
                              ),
                            ),
                          ),
                        ),
                      const SizedBox(height: 12),
                      DropdownButtonFormField<String>(
                        initialValue: sourceType,
                        isExpanded: true,
                        decoration: const InputDecoration(
                          labelText: 'Loại nghiệp vụ',
                          isDense: true,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.all(Radius.circular(4)),
                          ),
                        ),
                        items: manualTypes
                            .map(
                              (t) => DropdownMenuItem<String>(
                                value: t['code'],
                                child: Text(t['label'] ?? ''),
                              ),
                            )
                            .toList(),
                        onChanged: (v) {
                          if (v != null) setDlgState(() => sourceType = v);
                        },
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: odoCtrl,
                              keyboardType:
                                  const TextInputType.numberWithOptions(
                                    decimal: true,
                                  ),
                              decoration: const InputDecoration(
                                labelText: 'Chỉ số Km ODO (*)',
                                isDense: true,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.all(
                                    Radius.circular(4),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: TextField(
                              controller: ocrCtrl,
                              keyboardType:
                                  const TextInputType.numberWithOptions(
                                    decimal: true,
                                  ),
                              decoration: const InputDecoration(
                                labelText: 'Chỉ số Km OCR (nếu có)',
                                isDense: true,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.all(
                                    Radius.circular(4),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: noteCtrl,
                        maxLines: 2,
                        decoration: const InputDecoration(
                          labelText: 'Ghi chú (VD: Thay 2 lốp sau seri ...)',
                          isDense: true,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.all(Radius.circular(4)),
                          ),
                        ),
                      ),
                    ],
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
                  onPressed: saving ? null : () => Navigator.of(ctx).pop(),
                  child: const Text('Hủy'),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.blue.shade800,
                    foregroundColor: Colors.white,
                    elevation: 0,
                    minimumSize: const Size(100, 36),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                  onPressed: saving
                      ? null
                      : () async {
                          final plate = plateCtrl.text.trim().toUpperCase();
                          final odo = double.tryParse(odoCtrl.text.trim());
                          final ocr = ocrCtrl.text.trim().isEmpty
                              ? null
                              : double.tryParse(ocrCtrl.text.trim());
                          if (plate.isEmpty || odo == null || odo <= 0) {
                            _showSnack(
                              'Vui lòng nhập Biển số xe và Chỉ số Km ODO hợp lệ.',
                              isError: true,
                            );
                            return;
                          }
                          setDlgState(() => saving = true);
                          final creator =
                              widget.createManualOdoRecord ??
                              AdminService.createManualOdoRecord;
                          final res = await creator(
                            plateNumber: plate,
                            sourceType: sourceType,
                            odoKm: odo,
                            kmOcr: ocr,
                            note: noteCtrl.text.trim(),
                          );
                          if (!mounted) return;
                          setDlgState(() => saving = false);
                          if (res['ok'] == true) {
                            if (ctx.mounted) Navigator.of(ctx).pop();
                            _showSnack('Đã ghi nhận mốc ODO cho xe $plate.');
                            await _loadData();
                          } else {
                            _showSnack(
                              (res['message'] ?? 'Không ghi nhận được mốc ODO')
                                  .toString(),
                              isError: true,
                            );
                          }
                        },
                  child: Text(saving ? 'Đang lưu...' : 'Ghi nhận'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Color _sourceBadgeBg(String sourceType) {
    switch (sourceType) {
      case 'inspection':
        return Colors.blue.shade50;
      case 'order_pump_slip_before':
      case 'order_arrival_photo':
        return Colors.indigo.shade50;
      case 'fuel_before':
      case 'fuel_after':
        return Colors.orange.shade50;
      case 'maintenance_before':
      case 'maintenance_after':
        return Colors.teal.shade50;
      case 'tire_before':
      case 'tire_after':
        return Colors.purple.shade50;
      default:
        return Colors.grey.shade100;
    }
  }

  Color _sourceBadgeFg(String sourceType) {
    switch (sourceType) {
      case 'inspection':
        return Colors.blue.shade800;
      case 'order_pump_slip_before':
      case 'order_arrival_photo':
        return Colors.indigo.shade800;
      case 'fuel_before':
      case 'fuel_after':
        return Colors.orange.shade900;
      case 'maintenance_before':
      case 'maintenance_after':
        return Colors.teal.shade800;
      case 'tire_before':
      case 'tire_after':
        return Colors.purple.shade800;
      default:
        return Colors.blueGrey.shade800;
    }
  }

  Widget _buildStatusTag(String text, Color bg, Color fg) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: fg.withValues(alpha: 0.3)),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: fg,
        ),
        overflow: TextOverflow.ellipsis,
      ),
    );
  }

  Widget _toolbarButton({
    Key? key,
    required IconData icon,
    required String label,
    required VoidCallback? onPressed,
    required Color color,
    bool filled = false,
    bool busy = false,
    Color? backgroundColor,
  }) {
    final shape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(4));
    final iconWidget = busy
        ? SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: filled ? Colors.white : color,
            ),
          )
        : Icon(icon, size: 15);
    final labelWidget = Text(
      label,
      style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12.5),
    );
    return SizedBox(
      height: 36,
      child: filled
          ? ElevatedButton.icon(
              key: key,
              style: ElevatedButton.styleFrom(
                backgroundColor: color,
                foregroundColor: Colors.white,
                elevation: 0,
                minimumSize: const Size(0, 36),
                fixedSize: const Size.fromHeight(36),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                shape: shape,
              ),
              icon: iconWidget,
              label: labelWidget,
              onPressed: onPressed,
            )
          : OutlinedButton.icon(
              key: key,
              style: OutlinedButton.styleFrom(
                backgroundColor: backgroundColor ?? Colors.white,
                foregroundColor: color,
                side: BorderSide(color: color.withValues(alpha: 0.45)),
                minimumSize: const Size(0, 36),
                fixedSize: const Size.fromHeight(36),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                shape: shape,
              ),
              icon: iconWidget,
              label: labelWidget,
              onPressed: onPressed,
            ),
    );
  }

  Widget _summaryChip({
    required String text,
    required Color fg,
    required Color bg,
    VoidCallback? onTap,
  }) {
    final chip = Container(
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
    if (onTap == null) return chip;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(4),
        child: chip,
      ),
    );
  }

  Widget _buildToolbarAndSummary() {
    final hasActiveFilters =
        _selectedPlate != 'ALL' ||
        _selectedSourceType != 'ALL' ||
        _dateFrom != null ||
        _dateTo != null ||
        _searchQuery.trim().isNotEmpty ||
        _onlyAnomaly;

    final totalRecords = (_summary['total_records'] ?? _items.length);
    final vehicleCount = (_summary['vehicle_count'] ?? 0);
    final totalDistance = _summary['total_distance_km'] ?? 0;
    final totalLiters = _summary['total_liters_filled'] ?? 0;
    final anomalyCount = (_summary['anomaly_count'] ?? 0) as num;
    final overFuel = (_summary['over_fuel_norm_count'] ?? 0) as num;
    final overdueOil = (_summary['overdue_oil_count'] ?? 0) as num;
    final overdueTire = (_summary['overdue_tire_count'] ?? 0) as num;
    final totalNormAlerts = overFuel + overdueOil + overdueTire;

    Widget buildSearchField() => SizedBox(
      height: 36,
      child: TextField(
        key: const Key('odo_search_input'),
        controller: _searchCtrl,
        style: const TextStyle(fontSize: 12.5),
        textAlignVertical: TextAlignVertical.center,
        onSubmitted: (v) {
          setState(() => _searchQuery = v);
          _loadData();
        },
        onChanged: (v) => setState(() => _searchQuery = v),
        decoration: InputDecoration(
          isDense: true,
          constraints: const BoxConstraints(minHeight: 36, maxHeight: 36),
          hintText: 'Tìm biển số, tài xế, mã đơn...',
          hintStyle: const TextStyle(fontSize: 12.5),
          prefixIcon: const Icon(Icons.search, size: 17),
          prefixIconConstraints: const BoxConstraints(
            minWidth: 34,
            minHeight: 36,
            maxHeight: 36,
          ),
          suffixIcon: _searchQuery.isNotEmpty
              ? IconButton(
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 34,
                    minHeight: 36,
                    maxHeight: 36,
                  ),
                  icon: const Icon(Icons.clear, size: 15),
                  onPressed: () {
                    _searchCtrl.clear();
                    setState(() => _searchQuery = '');
                    _loadData();
                  },
                )
              : null,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: 0,
          ),
        ),
      ),
    );

    Widget buildPlateDropdown() => SizedBox(
      height: 36,
      child: DropdownButtonFormField<String>(
        key: const Key('odo_plate_dropdown'),
        initialValue: _selectedPlate,
        isExpanded: true,
        isDense: true,
        iconSize: 18,
        style: const TextStyle(
          fontSize: 12.5,
          color: Colors.black87,
          fontFamily: 'Nunito',
        ),
        decoration: const InputDecoration(
          isDense: true,
          constraints: BoxConstraints(minHeight: 36, maxHeight: 36),
          prefixIcon: Icon(Icons.directions_car_outlined, size: 16),
          prefixIconConstraints: BoxConstraints(
            minWidth: 34,
            minHeight: 36,
            maxHeight: 36,
          ),
          contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 0),
        ),
        items: [
          const DropdownMenuItem<String>(
            value: 'ALL',
            child: Text('Tất cả biển số', overflow: TextOverflow.ellipsis),
          ),
          ..._plates.map(
            (p) => DropdownMenuItem<String>(
              value: p,
              child: Text(p, overflow: TextOverflow.ellipsis),
            ),
          ),
        ],
        onChanged: (v) {
          if (v == null) return;
          setState(() => _selectedPlate = v);
          _loadData();
        },
      ),
    );

    Widget buildSourceTypeDropdown() => SizedBox(
      height: 36,
      child: DropdownButtonFormField<String>(
        key: const Key('odo_source_type_dropdown'),
        initialValue: _sourceTypes.any((t) => t['code'] == _selectedSourceType)
            ? _selectedSourceType
            : 'ALL',
        isExpanded: true,
        isDense: true,
        iconSize: 18,
        style: const TextStyle(
          fontSize: 12.5,
          color: Colors.black87,
          fontFamily: 'Nunito',
        ),
        decoration: const InputDecoration(
          isDense: true,
          constraints: BoxConstraints(minHeight: 36, maxHeight: 36),
          prefixIcon: Icon(Icons.filter_alt_outlined, size: 16),
          prefixIconConstraints: BoxConstraints(
            minWidth: 34,
            minHeight: 36,
            maxHeight: 36,
          ),
          contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 0),
        ),
        items: _sourceTypes
            .map(
              (t) => DropdownMenuItem<String>(
                value: t['code'],
                child: Text(t['label'] ?? '', overflow: TextOverflow.ellipsis),
              ),
            )
            .toList(),
        onChanged: (v) {
          if (v == null) return;
          setState(() => _selectedSourceType = v);
          _loadData();
        },
      ),
    );

    Widget buildDateBtn({required bool isFrom}) {
      final dt = isFrom ? _dateFrom : _dateTo;
      return SizedBox(
        height: 36,
        child: OutlinedButton.icon(
          style: OutlinedButton.styleFrom(
            backgroundColor: Colors.white,
            foregroundColor: dt != null ? Colors.blue.shade800 : Colors.black87,
            side: BorderSide(
              color: dt != null ? Colors.blue.shade400 : Colors.grey.shade400,
            ),
            minimumSize: const Size(0, 36),
            fixedSize: const Size.fromHeight(36),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(4),
            ),
          ),
          icon: Icon(
            isFrom ? Icons.calendar_today : Icons.event,
            size: 14,
          ),
          label: Text(
            dt != null
                ? '${isFrom ? 'Từ' : 'Đến'}: ${_formatDateVn(dt)}'
                : (isFrom ? 'Từ ngày' : 'Đến ngày'),
            style: const TextStyle(fontSize: 12.5),
          ),
          onPressed: () => _pickDate(isFrom: isFrom),
        ),
      );
    }

    Widget buildAnomalyBtn() => _toolbarButton(
      key: const Key('odo_anomaly_filter_button'),
      icon: Icons.warning_amber_rounded,
      label: 'Chỉ bất thường',
      color: _onlyAnomaly ? Colors.red.shade700 : Colors.orange.shade800,
      backgroundColor: _onlyAnomaly ? Colors.red.shade50 : Colors.white,
      onPressed: () {
        setState(() => _onlyAnomaly = !_onlyAnomaly);
        _loadData();
      },
    );

    Widget buildClearBtn() => _toolbarButton(
      icon: Icons.restart_alt,
      label: 'Xóa lọc',
      color: Colors.red.shade700,
      onPressed: _clearFilters,
    );

    Widget buildExportBtn() => _toolbarButton(
      key: const Key('odo_export_excel_button'),
      icon: Icons.download_outlined,
      label: _isExporting ? 'Đang xuất...' : 'Xuất Excel',
      color: const Color(0xFF2E7D32),
      busy: _isExporting,
      onPressed: _isExporting ? null : _exportExcel,
    );

    Widget buildManualBtn() => _toolbarButton(
      key: const Key('odo_add_manual_button'),
      icon: Icons.add_circle_outline,
      label: 'Ghi mốc ODO',
      color: Colors.blue.shade800,
      filled: true,
      onPressed: _showCreateManualOdoDialog,
    );

    Widget buildReloadBtn() => _toolbarButton(
      icon: Icons.refresh,
      label: 'Tải lại',
      color: Colors.blue.shade800,
      onPressed: _loadData,
    );

    final summaryChips = [
      _summaryChip(
        text: 'Tổng: $totalRecords mốc ODO ($vehicleCount xe)',
        fg: Colors.blueGrey.shade800,
        bg: Colors.grey.shade100,
        onTap: () => _tabController.animateTo(0),
      ),
      _summaryChip(
        text:
            'Quãng đường: ${_formatKm(totalDistance)} · Dầu: ${_formatKm(totalLiters, suffix: ' L')}',
        fg: Colors.blue.shade900,
        bg: Colors.blue.shade50,
        onTap: () => _tabController.animateTo(1),
      ),
      _summaryChip(
        text: 'Bất thường ODO: $anomalyCount bản ghi',
        fg: anomalyCount > 0 ? Colors.red.shade800 : Colors.green.shade800,
        bg: anomalyCount > 0 ? Colors.red.shade50 : Colors.green.shade50,
        onTap: () {
          setState(() => _onlyAnomaly = !_onlyAnomaly);
          _tabController.animateTo(0);
          _loadData();
        },
      ),
      _summaryChip(
        text:
            'Cảnh báo định mức: $totalNormAlerts xe (Dầu: $overFuel · Nhớt: $overdueOil · Lốp: $overdueTire)',
        fg: totalNormAlerts > 0
            ? Colors.orange.shade900
            : Colors.teal.shade800,
        bg: totalNormAlerts > 0 ? Colors.orange.shade50 : Colors.teal.shade50,
        onTap: () => _tabController.animateTo(1),
      ),
    ];

    return Container(
      color: Colors.white,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final isWide = constraints.maxWidth >= 1120;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (isWide)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(flex: 3, child: buildSearchField()),
                    const SizedBox(width: 8),
                    Expanded(flex: 2, child: buildPlateDropdown()),
                    const SizedBox(width: 8),
                    Expanded(flex: 2, child: buildSourceTypeDropdown()),
                    const SizedBox(width: 8),
                    buildDateBtn(isFrom: true),
                    const SizedBox(width: 6),
                    buildDateBtn(isFrom: false),
                    const SizedBox(width: 6),
                    buildAnomalyBtn(),
                    if (hasActiveFilters) ...[
                      const SizedBox(width: 6),
                      buildClearBtn(),
                    ],
                    const SizedBox(width: 8),
                    buildExportBtn(),
                    const SizedBox(width: 8),
                    buildManualBtn(),
                    const SizedBox(width: 8),
                    buildReloadBtn(),
                  ],
                )
              else
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    SizedBox(width: 230, child: buildSearchField()),
                    SizedBox(width: 170, child: buildPlateDropdown()),
                    SizedBox(width: 215, child: buildSourceTypeDropdown()),
                    buildDateBtn(isFrom: true),
                    buildDateBtn(isFrom: false),
                    buildAnomalyBtn(),
                    if (hasActiveFilters) buildClearBtn(),
                    buildExportBtn(),
                    buildManualBtn(),
                    buildReloadBtn(),
                  ],
                ),
              const SizedBox(height: 10),
              if (constraints.maxWidth >= 820)
                Row(
                  children: [
                    for (int i = 0; i < summaryChips.length; i++) ...[
                      Expanded(child: summaryChips[i]),
                      if (i < summaryChips.length - 1) const SizedBox(width: 8),
                    ],
                  ],
                )
              else
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: summaryChips,
                ),
            ],
          );
        },
      ),
    );
  }

  DataColumn _col(String label, {bool numeric = false}) => DataColumn(
    numeric: numeric,
    label: Text(
      label,
      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
    ),
  );

  Widget _buildHistoryTab() {
    if (_items.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.speed, size: 48, color: Colors.grey.shade400),
            const SizedBox(height: 12),
            Text(
              'Chưa có bản ghi lịch sử ODO nào khớp bộ lọc hiện tại.',
              style: TextStyle(
                fontSize: 14,
                color: Colors.grey.shade600,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      );
    }

    final totalItems = _items.length;
    final totalPages = (totalItems / _historyPageSize).ceil().clamp(1, 99999);
    final validPage = _historyPage.clamp(1, totalPages);
    final endIndex = (validPage * _historyPageSize).clamp(0, totalItems);
    final visibleItems = _items.sublist(0, endIndex);

    return VirtualizedDataTable(
      headingRowHeight: 44,
      rowHeight: 68,
      horizontalMargin: 16,
      columnSpacing: 16,
      minTableWidth: 1220,
      fixedColumnWidths: const [
        44,
        null,
        null,
        null,
        null,
        null,
        null,
        null,
        null,
      ],
      columnFlexes: const [1, 13, 12, 18, 13, 11, 10, 10, 18],
      hasMore: endIndex < totalItems,
      onLoadMore: () {
        if (validPage < totalPages) {
          setState(() => _historyPage = validPage + 1);
        }
      },
      onRowTap: (idx) => _showPhotoEvidenceDialog(visibleItems[idx]),
      columns: [
        _col('#'),
        _col('Biển số xe'),
        _col('Thời gian'),
        _col('Loại nghiệp vụ'),
        _col('Tài xế / Tham chiếu'),
        _col('Chỉ số Km (ODO)', numeric: true),
        _col('Km AI OCR', numeric: true),
        _col('Biến thiên Km', numeric: true),
        _col('Ảnh gốc đối chứng'),
      ],
      itemCount: visibleItems.length,
      rowBuilder: (idx) {
        final item = visibleItems[idx];
        final isAnom = item['anomaly_flag'] == true;
        final st = (item['source_type'] ?? '').toString();
        final delta = item['delta_km'] is num
            ? (item['delta_km'] as num).toDouble()
            : null;
        final kmDiffOcr = item['km_diff_ocr'] is num
            ? (item['km_diff_ocr'] as num).toDouble()
            : null;
        final photoUrl = _resolveImgUrl(item['photo_url']);

        return DataRow(
          color: WidgetStateProperty.all(
            isAnom
                ? Colors.red.shade50
                : (idx.isEven ? Colors.white : Colors.grey.shade50),
          ),
          cells: [
            DataCell(
              Text(
                '${idx + 1}',
                style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
              ),
            ),
            DataCell(
              Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    (item['plate_number'] ?? '').toString(),
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 12.5,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                  if ((item['vehicle_type'] ?? '').toString().isNotEmpty)
                    Text(
                      item['vehicle_type'].toString(),
                      style: TextStyle(
                        fontSize: 11,
                        color: Colors.grey.shade600,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                ],
              ),
            ),
            DataCell(
              Text(
                _formatDateTimeVn(item['recorded_at']),
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            DataCell(
              Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildStatusTag(
                    (item['source_label'] ?? st).toString(),
                    _sourceBadgeBg(st),
                    _sourceBadgeFg(st),
                  ),
                  if (isAnom) ...[
                    const SizedBox(height: 3),
                    Text(
                      (item['anomaly_note'] ?? 'Bất thường ODO').toString(),
                      style: TextStyle(
                        fontSize: 10.5,
                        color: Colors.red.shade800,
                        fontWeight: FontWeight.w600,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ],
              ),
            ),
            DataCell(
              Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    (item['driver_name'] ?? item['recorded_by'] ?? '--')
                        .toString(),
                    style: const TextStyle(fontSize: 12.5),
                    overflow: TextOverflow.ellipsis,
                  ),
                  if ((item['order_code'] ?? '').toString().isNotEmpty)
                    Text(
                      'Đơn: ${item['order_code']}',
                      style: TextStyle(
                        fontSize: 11,
                        color: Colors.blue.shade800,
                      ),
                      overflow: TextOverflow.ellipsis,
                    )
                  else if (item['liters_filled'] != null)
                    Text(
                      'Đổ dầu: ${_kmFmt.format(item['liters_filled'])} L',
                      style: TextStyle(
                        fontSize: 11,
                        color: Colors.orange.shade900,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                ],
              ),
            ),
            DataCell(
              Text(
                item['odo_km'] != null
                    ? _formatKm(item['odo_km'])
                    : 'Chưa có số Km',
                style: TextStyle(
                  fontWeight: item['odo_km'] != null
                      ? FontWeight.bold
                      : FontWeight.w500,
                  fontSize: 12.5,
                  color: item['odo_km'] == null
                      ? Colors.orange.shade800
                      : (isAnom ? Colors.red.shade800 : Colors.blue.shade900),
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            DataCell(
              Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    _formatKm(item['km_ocr']),
                    style: const TextStyle(fontSize: 12),
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (kmDiffOcr != null && kmDiffOcr.abs() > 20)
                    Text(
                      'Lệch ${kmDiffOcr > 0 ? '+' : ''}${_kmFmt.format(kmDiffOcr)} km',
                      style: TextStyle(
                        fontSize: 10.5,
                        color: Colors.red.shade700,
                        fontWeight: FontWeight.bold,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                ],
              ),
            ),
            DataCell(
              Text(
                delta == null
                    ? '--'
                    : '${delta >= 0 ? '+' : ''}${_formatKm(delta)}',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: delta == null
                      ? Colors.black45
                      : (delta < 0
                            ? Colors.red.shade700
                            : Colors.green.shade700),
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            DataCell(
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (photoUrl.isNotEmpty) ...[
                    MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: GestureDetector(
                        onTap: () => _showPhotoEvidenceDialog(item),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: Container(
                            width: 44,
                            height: 30,
                            color: Colors.grey.shade200,
                            child: Image.network(
                              photoUrl,
                              fit: BoxFit.cover,
                              errorBuilder: (_, _, _) => Icon(
                                Icons.broken_image_outlined,
                                size: 15,
                                color: Colors.grey.shade500,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                  OutlinedButton.icon(
                    key: Key('odo_photo_btn_${item['uid']}'),
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(0, 32),
                      fixedSize: const Size.fromHeight(32),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      side: BorderSide(
                        color: photoUrl.isNotEmpty
                            ? Colors.blue.shade300
                            : Colors.grey.shade400,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                    icon: Icon(
                      photoUrl.isNotEmpty
                          ? Icons.photo_outlined
                          : Icons.info_outline,
                      size: 14,
                      color: photoUrl.isNotEmpty
                          ? Colors.blue.shade800
                          : Colors.blueGrey,
                    ),
                    label: Text(
                      photoUrl.isNotEmpty ? 'Xem ảnh' : 'Chi tiết',
                      style: const TextStyle(fontSize: 11.5),
                    ),
                    onPressed: () => _showPhotoEvidenceDialog(item),
                  ),
                  if (photoUrl.isNotEmpty) ...[
                    const SizedBox(width: 6),
                    Tooltip(
                      message: 'AI đọc lại ODO từ ảnh',
                      child: SizedBox(
                        width: 32,
                        height: 32,
                        child: OutlinedButton(
                          key: Key('odo_row_ai_reocr_btn_${item['uid']}'),
                          style: OutlinedButton.styleFrom(
                            backgroundColor: Colors.indigo.shade50,
                            foregroundColor: Colors.indigo.shade800,
                            side: BorderSide(color: Colors.indigo.shade300),
                            minimumSize: const Size(32, 32),
                            fixedSize: const Size(32, 32),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            padding: EdgeInsets.zero,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          onPressed:
                              _reocrBusyUids.contains(
                                (item['uid'] ?? '').toString(),
                              )
                              ? null
                              : () => _reocrFromRow(item),
                          child:
                              _reocrBusyUids.contains(
                                (item['uid'] ?? '').toString(),
                              )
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
                                  size: 15,
                                ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildCycleCell({
    required String status,
    required dynamic lastKm,
    required dynamic nextKm,
    required dynamic cycleKm,
    required dynamic remainKm,
    required dynamic progressPct,
  }) {
    Color fg = Colors.blueGrey.shade700;
    Color bg = Colors.grey.shade100;
    String label = 'Chưa đặt mốc';
    if (status == 'overdue') {
      fg = Colors.red.shade800;
      bg = Colors.red.shade50;
      label = 'Quá hạn';
    } else if (status == 'due_soon') {
      fg = Colors.orange.shade900;
      bg = Colors.orange.shade50;
      label = 'Sắp đến hạn';
    } else if (status == 'ok') {
      fg = Colors.green.shade800;
      bg = Colors.green.shade50;
      label = 'Trong chu kỳ';
    }

    final pct = (progressPct is num)
        ? (progressPct.toDouble() / 100.0).clamp(0.0, 1.0)
        : 0.0;

    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            _buildStatusTag(label, bg, fg),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                remainKm != null
                    ? ((remainKm as num) <= 0
                          ? 'Vượt ${_formatKm(remainKm.abs())}'
                          : 'Còn ${_formatKm(remainKm)}')
                    : 'Chu kỳ ${_formatKm(cycleKm)}',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: fg,
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        if (lastKm != null && nextKm != null) ...[
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: pct,
              minHeight: 5,
              backgroundColor: Colors.grey.shade200,
              valueColor: AlwaysStoppedAnimation<Color>(fg),
            ),
          ),
          const SizedBox(height: 3),
          Text(
            'Mốc ${_formatKm(lastKm, suffix: '')} -> ${_formatKm(nextKm)}',
            style: TextStyle(fontSize: 10.5, color: Colors.grey.shade600),
            overflow: TextOverflow.ellipsis,
          ),
        ] else
          Text(
            'Chưa đặt mốc ODO gốc',
            style: TextStyle(fontSize: 10.5, color: Colors.grey.shade500),
            overflow: TextOverflow.ellipsis,
          ),
      ],
    );
  }

  Widget _buildNormsTab() {
    if (_vehicleNorms.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.directions_car_outlined, size: 48, color: Colors.grey.shade400),
            const SizedBox(height: 12),
            Text(
              'Chưa có dữ liệu phương tiện để đối chiếu định mức.',
              style: TextStyle(
                fontSize: 14,
                color: Colors.grey.shade600,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      );
    }

    final totalItems = _vehicleNorms.length;
    final totalPages = (totalItems / _normsPageSize).ceil().clamp(1, 99999);
    final validPage = _normsPage.clamp(1, totalPages);
    final endIndex = (validPage * _normsPageSize).clamp(0, totalItems);
    final visibleRows = _vehicleNorms.sublist(0, endIndex);

    return VirtualizedDataTable(
      headingRowHeight: 44,
      rowHeight: 72,
      horizontalMargin: 16,
      columnSpacing: 16,
      minTableWidth: 1180,
      columnFlexes: const [16, 13, 22, 20, 20, 15],
      hasMore: endIndex < totalItems,
      onLoadMore: () {
        if (validPage < totalPages) {
          setState(() => _normsPage = validPage + 1);
        }
      },
      onRowTap: (idx) => _showEditNormDialog(visibleRows[idx]),
      columns: [
        _col('Biển số xe'),
        _col('ODO mới nhất', numeric: true),
        _col('Định mức nhiên liệu (L/100km)'),
        _col('Chu kỳ thay nhớt / bảo dưỡng'),
        _col('Chu kỳ thay lốp'),
        _col('Thao tác'),
      ],
      itemCount: visibleRows.length,
      rowBuilder: (idx) {
        final v = visibleRows[idx];
        final plate = (v['plate_number'] ?? '').toString();
        final fuelStatus = (v['fuel_status'] ?? 'no_data').toString();
        Color fuelFg = Colors.blueGrey.shade700;
        Color fuelBg = Colors.grey.shade100;
        String fuelLabel = 'Chưa đủ dữ liệu';
        if (fuelStatus == 'over_norm') {
          fuelFg = Colors.red.shade800;
          fuelBg = Colors.red.shade50;
          fuelLabel = 'Vượt định mức';
        } else if (fuelStatus == 'warning') {
          fuelFg = Colors.orange.shade900;
          fuelBg = Colors.orange.shade50;
          fuelLabel = 'Cảnh báo (+5%)';
        } else if (fuelStatus == 'ok') {
          fuelFg = Colors.green.shade800;
          fuelBg = Colors.green.shade50;
          fuelLabel = 'Đạt định mức';
        }

        return DataRow(
          color: WidgetStateProperty.all(
            idx.isEven ? Colors.white : Colors.grey.shade50,
          ),
          cells: [
            DataCell(
              Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    plate,
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 12.5,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    [v['vehicle_type'], v['driver_name']]
                        .where((e) => (e ?? '').toString().trim().isNotEmpty)
                        .join(' · '),
                    style: TextStyle(
                      fontSize: 11,
                      color: Colors.grey.shade600,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            DataCell(
              Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    _formatKm(v['latest_odo_km']),
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 12.5,
                      color: Colors.blue.shade900,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    'Kỳ: ${_formatKm(v['total_distance_km'])} (${v['record_count'] ?? 0} mốc)',
                    style: TextStyle(
                      fontSize: 10.5,
                      color: Colors.grey.shade600,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            DataCell(
              Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      _buildStatusTag(fuelLabel, fuelBg, fuelFg),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          v['actual_l_per_100km'] != null
                              ? '${_kmFmt.format(v['actual_l_per_100km'])} / ${_kmFmt.format(v['fuel_norm_l_per_100km'])} L'
                              : 'ĐM: ${_kmFmt.format(v['fuel_norm_l_per_100km'])} L',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.bold,
                            color: fuelFg,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    'Đổ dầu: ${_formatKm(v['total_liters_filled'], suffix: ' L')} · Chạy: ${_formatKm(v['total_distance_km'])}',
                    style: TextStyle(
                      fontSize: 10.5,
                      color: Colors.grey.shade600,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            DataCell(
              _buildCycleCell(
                status: (v['oil_status'] ?? 'unset').toString(),
                lastKm: v['last_oil_change_km'],
                nextKm: v['next_oil_change_km'],
                cycleKm: v['oil_change_cycle_km'],
                remainKm: v['km_to_next_oil_change'],
                progressPct: v['oil_progress_pct'],
              ),
            ),
            DataCell(
              _buildCycleCell(
                status: (v['tire_status'] ?? 'unset').toString(),
                lastKm: v['last_tire_change_km'],
                nextKm: v['next_tire_change_km'],
                cycleKm: v['tire_change_cycle_km'],
                remainKm: v['km_to_next_tire_change'],
                progressPct: v['tire_progress_pct'],
              ),
            ),
            DataCell(
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  OutlinedButton(
                    key: Key('odo_norm_edit_$plate'),
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(0, 32),
                      fixedSize: const Size.fromHeight(32),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                    onPressed: () => _showEditNormDialog(v),
                    child: const Text(
                      'Định mức',
                      style: TextStyle(fontSize: 11.5),
                    ),
                  ),
                  const SizedBox(width: 6),
                  OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.blue.shade800,
                      side: BorderSide(color: Colors.blue.shade300),
                      minimumSize: const Size(0, 32),
                      fixedSize: const Size.fromHeight(32),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                    onPressed: () {
                      setState(() {
                        _selectedPlate = plate;
                        _historyPage = 1;
                      });
                      _tabController.animateTo(0);
                      _loadData();
                    },
                    child: const Text(
                      'Chuỗi ODO',
                      style: TextStyle(fontSize: 11.5),
                    ),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppState>();
    if (!OdoHistoryScreen.canAccess(appState)) {
      return Center(
        child: Container(
          constraints: const BoxConstraints(maxWidth: 460),
          margin: const EdgeInsets.all(24),
          padding: const EdgeInsets.all(24),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: Colors.red.shade200),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.gpp_bad_outlined,
                size: 46,
                color: Colors.red.shade700,
              ),
              const SizedBox(height: 12),
              const Text(
                'Từ chối quyền truy cập',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                  color: Colors.red,
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                'Màn hình tra cứu Lịch sử ODO và Đối chiếu Định mức chỉ dành cho Quản trị viên, Quản lý và Điều phối viên.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: Colors.black87),
              ),
            ],
          ),
        ),
      );
    }

    return Container(
      color: Colors.white,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildToolbarAndSummary(),
          const Divider(height: 1),
          Expanded(
            child: CenterLoadingOverlay(
              isLoading: _isLoading,
              message: 'Đang tải lịch sử ODO & định mức vận hành...',
              child: _isLoading
                  ? const SizedBox.expand()
                  : _loadError != null
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.error_outline,
                              size: 40,
                              color: Colors.red.shade700,
                            ),
                            const SizedBox(height: 8),
                            Text(
                              _loadError!,
                              textAlign: TextAlign.center,
                              style: TextStyle(color: Colors.red.shade800),
                            ),
                            const SizedBox(height: 12),
                            ElevatedButton(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: Colors.blue.shade800,
                                foregroundColor: Colors.white,
                                elevation: 0,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                              onPressed: _loadData,
                              child: const Text('Thử lại'),
                            ),
                          ],
                        ),
                      ),
                    )
                  : TabBarView(
                      controller: _tabController,
                      children: [_buildHistoryTab(), _buildNormsTab()],
                    ),
            ),
          ),
          // Thanh điều hướng Tab phụ đặt cố định ở đáy (QUY_TAC_STYLE_APP.md mục 3.1)
          Container(
            height: 44,
            decoration: BoxDecoration(
              color: Colors.white,
              border: Border(
                top: BorderSide(color: Colors.grey.shade300, width: 1),
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.05),
                  blurRadius: 6,
                  offset: const Offset(0, -2),
                ),
              ],
            ),
            child: TabBar(
              controller: _tabController,
              labelColor: Colors.blue.shade800,
              unselectedLabelColor: Colors.blueGrey.shade600,
              indicatorColor: Colors.blue.shade800,
              indicatorWeight: 2.5,
              labelStyle: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.bold,
              ),
              tabs: [
                Tab(
                  key: const Key('odo_tab_history'),
                  text: 'Chuỗi Lịch sử ODO (${_items.length})',
                ),
                Tab(
                  key: const Key('odo_tab_norms'),
                  text: 'Đối chiếu Định mức (${_vehicleNorms.length} xe)',
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
