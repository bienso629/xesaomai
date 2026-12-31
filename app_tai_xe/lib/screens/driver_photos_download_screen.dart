import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';

import '../services/admin_service.dart';
import '../services/app_state.dart';

/// Màn hình "Download Hình ảnh" trong nhóm menu "Cấu hình".
/// Chỉ Quản trị viên (admin) và Quản lý (manager) được phép truy cập.
class DriverPhotosDownloadScreen extends StatefulWidget {
  final Future<Map<String, dynamic>> Function({
    required String category,
    String? dateFrom,
    String? dateTo,
    String? plateNumber,
    List<String>? orderSteps,
  })? fetchSummary;

  final Future<String?> Function(String suggestedFileName)? pickSavePath;

  final Future<Map<String, dynamic>> Function({
    required String savePath,
    required String category,
    String? dateFrom,
    String? dateTo,
    String? plateNumber,
    List<String>? orderSteps,
    void Function(int receivedBytes, int totalBytes)? onProgress,
    void Function(http.Client client)? onClientCreated,
    bool Function()? isCancelled,
  })? downloadZipToFile;

  const DriverPhotosDownloadScreen({
    super.key,
    this.fetchSummary,
    this.pickSavePath,
    this.downloadZipToFile,
  });

  /// Chọn đường dẫn không ghi đè trong thư mục [dir].
  @visibleForTesting
  static String resolveUniqueFilePath(Directory dir, String fileName) {
    final sep = Platform.pathSeparator;
    final cleanName = fileName.trim().toLowerCase().endsWith('.zip')
        ? fileName.trim()
        : '${fileName.trim()}.zip';
    final initialPath = '${dir.path}$sep$cleanName';
    if (!File(initialPath).existsSync()) {
      return initialPath;
    }
    final dotIdx = cleanName.lastIndexOf('.');
    final stem = dotIdx > 0 ? cleanName.substring(0, dotIdx) : cleanName;
    final ext = dotIdx > 0 ? cleanName.substring(dotIdx) : '';
    int index = 2;
    while (true) {
      final candidate = '${dir.path}$sep${stem}_$index$ext';
      if (!File(candidate).existsSync()) {
        return candidate;
      }
      index++;
    }
  }

  /// Kiểm tra quyền truy cập: chỉ Admin và Quản lý (manager).
  static bool canAccess(AppState state) {
    final username = (state.currentUsername ?? '').trim().toLowerCase();
    if (username == 'admin') return true;
    return state.userRoles.any(
      (r) => const ['admin', 'manager'].contains(r.toLowerCase()),
    );
  }

  @override
  State<DriverPhotosDownloadScreen> createState() =>
      _DriverPhotosDownloadScreenState();
}

class _DriverPhotosDownloadScreenState
    extends State<DriverPhotosDownloadScreen> {
  static const List<Map<String, String>> _categoryOptions = [
    {'value': 'all', 'label': 'Tất cả hình ảnh tài xế'},
    {'value': 'inspection', 'label': 'Kiểm tra xe (5 ảnh / tuần)'},
    {'value': 'order', 'label': 'Đơn hàng (B1-B4 & sự cố)'},
    {'value': 'fuel', 'label': 'Đổ dầu (Taplo, phiếu, bình dầu)'},
    {'value': 'breakdown', 'label': 'Báo hỏng xe'},
    {'value': 'other', 'label': 'Cấp dầu / Chứng từ / ODO thủ công'},
  ];

  static const List<Map<String, String>> _orderStepOptions = [
    {'value': 'b1', 'label': 'B1 - Vào nhà máy'},
    {'value': 'b2', 'label': 'B2 - Phiếu cân'},
    {'value': 'b3', 'label': 'B3 - Đến công trình'},
    {'value': 'b4', 'label': 'B4 - Giao hàng'},
  ];

  final TextEditingController _plateCtrl = TextEditingController();
  final DateFormat _isoFmt = DateFormat('yyyy-MM-dd');
  final DateFormat _vnFmt = DateFormat('dd/MM/yyyy');

  String _category = 'all';
  final Set<String> _selectedOrderSteps = <String>{};
  DateTime? _dateFrom;
  DateTime? _dateTo;

  bool _loadingSummary = false;
  bool _downloading = false;
  bool _cancelRequested = false;
  http.Client? _activeClient;

  String? _summaryError;
  Map<String, dynamic>? _summaryData;
  int _receivedBytes = 0;
  int _totalBytes = 0;
  String? _lastSavedPath;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final state = context.read<AppState>();
      if (DriverPhotosDownloadScreen.canAccess(state)) {
        _loadSummary();
      }
    });
  }

  @override
  void dispose() {
    _cancelRequested = true;
    _activeClient?.close();
    _plateCtrl.dispose();
    super.dispose();
  }

  String? get _dateFromIso =>
      _dateFrom != null ? _isoFmt.format(_dateFrom!) : null;
  String? get _dateToIso => _dateTo != null ? _isoFmt.format(_dateTo!) : null;
  String? get _plateQuery {
    final v = _plateCtrl.text.trim();
    return v.isEmpty ? null : v;
  }

  List<String>? get _activeOrderSteps {
    if (_category != 'order' || _selectedOrderSteps.isEmpty) return null;
    return _orderStepOptions
        .map((opt) => opt['value']!)
        .where(_selectedOrderSteps.contains)
        .toList();
  }

  Future<void> _loadSummary() async {
    setState(() {
      _loadingSummary = true;
      _summaryError = null;
    });
    final fn = widget.fetchSummary ?? AdminService.fetchDriverPhotosExportSummary;
    final res = await fn(
      category: _category,
      dateFrom: _dateFromIso,
      dateTo: _dateToIso,
      plateNumber: _plateQuery,
      orderSteps: _activeOrderSteps,
    );
    if (!mounted) return;
    if (res['ok'] == true && res['data'] is Map) {
      setState(() {
        _summaryData = Map<String, dynamic>.from(res['data'] as Map);
        _loadingSummary = false;
      });
    } else {
      setState(() {
        _summaryData = null;
        _summaryError = (res['message'] ?? 'Không tải được thống kê hình ảnh.')
            .toString();
        _loadingSummary = false;
      });
    }
  }

  void _applyDatePreset(String preset) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    setState(() {
      switch (preset) {
        case 'today':
          _dateFrom = today;
          _dateTo = today;
          break;
        case '7d':
          _dateFrom = today.subtract(const Duration(days: 6));
          _dateTo = today;
          break;
        case '30d':
          _dateFrom = today.subtract(const Duration(days: 29));
          _dateTo = today;
          break;
        case 'month':
          _dateFrom = DateTime(today.year, today.month, 1);
          _dateTo = today;
          break;
        default:
          _dateFrom = null;
          _dateTo = null;
      }
    });
    _loadSummary();
  }

  Future<void> _pickDate({required bool isFrom}) async {
    final now = DateTime.now();
    final initial = isFrom
        ? (_dateFrom ?? _dateTo ?? now)
        : (_dateTo ?? _dateFrom ?? now);
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2024, 1, 1),
      lastDate: DateTime(now.year + 1, 12, 31),
    );
    if (picked == null || !mounted) return;
    setState(() {
      if (isFrom) {
        _dateFrom = picked;
        if (_dateTo != null && _dateTo!.isBefore(picked)) {
          _dateTo = picked;
        }
      } else {
        _dateTo = picked;
        if (_dateFrom != null && _dateFrom!.isAfter(picked)) {
          _dateFrom = picked;
        }
      }
    });
    _loadSummary();
  }

  String _buildSuggestedFilename() {
    final parts = <String>['Hinh_Anh_Tai_Xe'];
    if (_category != 'all') {
      parts.add(_category);
    }
    final steps = _activeOrderSteps;
    if (steps != null && steps.isNotEmpty) {
      parts.add(steps.join('_'));
    }
    final plate = _plateQuery;
    if (plate != null) {
      parts.add(
        plate.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9._-]+'), '_'),
      );
    }
    if (_dateFromIso != null && _dateToIso != null) {
      parts.add('${_dateFromIso}_den_$_dateToIso');
    } else if (_dateFromIso != null) {
      parts.add('tu_$_dateFromIso');
    } else if (_dateToIso != null) {
      parts.add('den_$_dateToIso');
    } else {
      parts.add(DateFormat('yyyyMMdd_HHmm').format(DateTime.now()));
    }
    return '${parts.join('_')}.zip';
  }

  Future<Directory> _resolvePlatformDownloadsDir() async {
    if (!kIsWeb && Platform.isAndroid) {
      final publicDownload = Directory('/storage/emulated/0/Download');
      try {
        if (await publicDownload.exists()) {
          final probe = File(
            '${publicDownload.path}${Platform.pathSeparator}.saomai_write_probe',
          );
          await probe.writeAsString('', flush: true);
          await probe.delete();
          return publicDownload;
        }
      } catch (_) {}
      final dl = await getDownloadsDirectory();
      if (dl != null) return dl;
      final ext = await getExternalStorageDirectory();
      if (ext != null) return ext;
      return getApplicationDocumentsDirectory();
    }

    final dl = await getDownloadsDirectory();
    if (dl != null) return dl;

    if (!kIsWeb) {
      if (Platform.isWindows) {
        final profile = (Platform.environment['USERPROFILE'] ?? '').trim();
        if (profile.isNotEmpty) {
          return Directory('$profile${Platform.pathSeparator}Downloads');
        }
      } else if (Platform.isLinux || Platform.isMacOS) {
        final home = (Platform.environment['HOME'] ?? '').trim();
        if (home.isNotEmpty) {
          return Directory('$home${Platform.pathSeparator}Downloads');
        }
      }
    }

    return getApplicationDocumentsDirectory();
  }

  Future<String?> _resolveSavePath(String suggestedName) async {
    if (widget.pickSavePath != null) {
      return widget.pickSavePath!(suggestedName);
    }
    final downloadsDir = await _resolvePlatformDownloadsDir();
    if (!await downloadsDir.exists()) {
      await downloadsDir.create(recursive: true);
    }
    return DriverPhotosDownloadScreen.resolveUniqueFilePath(
      downloadsDir,
      suggestedName,
    );
  }

  Future<void> _startDownload() async {
    if (_downloading) return;
    final totalFiles = (_summaryData?['total_files'] as num?)?.toInt() ?? 0;
    if (_summaryData != null && totalFiles == 0) {
      _showSnack(
        'Không có hình ảnh nào khớp với bộ lọc hiện tại để tải xuống.',
        isError: true,
      );
      return;
    }

    final suggested = _buildSuggestedFilename();
    String? savePath;
    try {
      savePath = await _resolveSavePath(suggested);
    } catch (e) {
      if (mounted) {
        _showSnack(
          'Không xác định được thư mục Download của thiết bị: $e',
          isError: true,
        );
      }
      return;
    }
    if (!mounted) return;
    if (savePath == null || savePath.trim().isEmpty) {
      _showSnack('Đã hủy thao tác tải xuống.');
      return;
    }

    setState(() {
      _downloading = true;
      _cancelRequested = false;
      _receivedBytes = 0;
      _totalBytes = (_summaryData?['total_bytes'] as num?)?.toInt() ?? 0;
      _lastSavedPath = null;
    });

    final dlFn =
        widget.downloadZipToFile ?? AdminService.downloadDriverPhotosZipToFile;
    final res = await dlFn(
      savePath: savePath,
      category: _category,
      dateFrom: _dateFromIso,
      dateTo: _dateToIso,
      plateNumber: _plateQuery,
      orderSteps: _activeOrderSteps,
      onClientCreated: (client) {
        _activeClient = client;
      },
      isCancelled: () => _cancelRequested,
      onProgress: (received, total) {
        if (!mounted) return;
        setState(() {
          _receivedBytes = received;
          if (total > 0) _totalBytes = total;
        });
      },
    );

    _activeClient = null;
    if (!mounted) return;

    setState(() {
      _downloading = false;
    });

    if (res['ok'] == true) {
      final path = (res['saved_path'] ?? savePath).toString();
      final count = (res['photo_count'] as num?)?.toInt() ?? totalFiles;
      final sizeBytes =
          (res['received_bytes'] as num?)?.toInt() ?? _receivedBytes;
      setState(() {
        _lastSavedPath = path;
      });
      _showSnack(
        'Đã tải $count ảnh (${_formatBytes(sizeBytes)}) về: $path',
      );
      return;
    }

    if (res['cancelled'] == true) {
      _showSnack('Đã hủy tải gói hình ảnh.');
      return;
    }

    _showSnack(
      (res['message'] ?? 'Không tải được gói hình ảnh tài xế.').toString(),
      isError: true,
    );
  }

  void _cancelDownload() {
    if (!_downloading) return;
    setState(() {
      _cancelRequested = true;
    });
    _activeClient?.close();
  }

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB'];
    double value = bytes.toDouble();
    int unitIdx = 0;
    while (value >= 1024 && unitIdx < units.length - 1) {
      value /= 1024;
      unitIdx++;
    }
    return '${value.toStringAsFixed(unitIdx == 0 ? 0 : 2)} ${units[unitIdx]}';
  }

  void _showSnack(String message, {bool isError = false}) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: isError ? Colors.red.shade700 : Colors.green.shade700,
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    if (!DriverPhotosDownloadScreen.canAccess(state)) {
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
                Icons.lock_outline,
                size: 44,
                color: Colors.red.shade700,
              ),
              const SizedBox(height: 12),
              const Text(
                'Không có quyền truy cập',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              const Text(
                'Chức năng Download Hình ảnh tài xế chỉ dành cho Quản trị viên (Admin) và Quản lý.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: Colors.black87),
              ),
            ],
          ),
        ),
      );
    }

    final totalFiles = (_summaryData?['total_files'] as num?)?.toInt() ?? 0;
    final totalBytes = (_summaryData?['total_bytes'] as num?)?.toInt() ?? 0;
    final missingFiles =
        (_summaryData?['missing_file_count'] as num?)?.toInt() ?? 0;
    final categories = (_summaryData?['categories'] as List<dynamic>?)
            ?.whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList() ??
        const <Map<String, dynamic>>[];

    final double? progressValue =
        (_downloading && _totalBytes > 0)
            ? (_receivedBytes / _totalBytes).clamp(0.0, 1.0)
            : null;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1040),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Tiêu đề giới thiệu
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.blue.shade50,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.blue.shade200),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.download_for_offline_outlined,
                      size: 24,
                      color: Colors.blue.shade800,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Download Hình ảnh đã chụp của tài xế về máy local',
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.bold,
                              color: Colors.blue.shade900,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            'Đóng gói thành tệp .zip phân thư mục theo loại nghiệp vụ / ngày / biển số kèm tệp danh mục manifest.csv. Tự động bỏ qua ảnh QR cây dầu và bản sao watermark Zalo OA. Chỉ dành cho Admin và Quản lý.',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: Colors.blueGrey.shade800,
                              height: 1.4,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),

              // Khối bộ lọc
              Card(
                elevation: 0,
                margin: EdgeInsets.zero,
                color: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                  side: BorderSide(color: Colors.grey.shade300),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Bộ lọc gói hình ảnh',
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Wrap(
                        spacing: 12,
                        runSpacing: 12,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Container(
                            key: const ValueKey('driver_photos_category'),
                            width: 270,
                            height: 36,
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(4),
                              border: Border.all(
                                color: _downloading
                                    ? Colors.grey.shade300
                                    : Colors.grey.shade400,
                              ),
                            ),
                            child: DropdownButtonHideUnderline(
                              child: DropdownButton<String>(
                                value: _category,
                                isExpanded: true,
                                isDense: true,
                                style: const TextStyle(
                                  fontSize: 12.5,
                                  color: Colors.black87,
                                ),
                                icon: Icon(
                                  Icons.arrow_drop_down,
                                  size: 20,
                                  color: _downloading
                                      ? Colors.grey.shade400
                                      : Colors.blueGrey.shade700,
                                ),
                                items: _categoryOptions
                                    .map(
                                      (opt) => DropdownMenuItem<String>(
                                        value: opt['value'],
                                        child: Text(
                                          opt['label'] ?? '',
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                    )
                                    .toList(),
                                onChanged: _downloading
                                    ? null
                                    : (val) {
                                        if (val == null) return;
                                        setState(() {
                                          _category = val;
                                          if (_category != 'order') {
                                            _selectedOrderSteps.clear();
                                          }
                                        });
                                        _loadSummary();
                                      },
                              ),
                            ),
                          ),
                          SizedBox(
                            width: 170,
                            height: 36,
                            child: TextField(
                              key: const ValueKey('driver_photos_plate'),
                              controller: _plateCtrl,
                              enabled: !_downloading,
                              style: const TextStyle(fontSize: 12.5),
                              decoration: const InputDecoration(
                                hintText: 'Biển số (tùy chọn)',
                                isDense: true,
                                prefixIcon: Icon(Icons.directions_car, size: 16),
                                prefixIconConstraints: BoxConstraints(
                                  minWidth: 34,
                                  minHeight: 36,
                                  maxHeight: 36,
                                ),
                                contentPadding: EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 8,
                                ),
                                border: OutlineInputBorder(
                                  borderRadius:
                                      BorderRadius.all(Radius.circular(4)),
                                ),
                              ),
                              onSubmitted: (_) => _loadSummary(),
                            ),
                          ),
                          SizedBox(
                            height: 36,
                            child: OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                foregroundColor: Colors.blueGrey.shade800,
                                side: BorderSide(color: Colors.grey.shade400),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 10),
                              ),
                              onPressed:
                                  _downloading ? null : () => _pickDate(isFrom: true),
                              icon: const Icon(Icons.date_range, size: 16),
                              label: Text(
                                _dateFrom != null
                                    ? 'Từ: ${_vnFmt.format(_dateFrom!)}'
                                    : 'Từ ngày',
                                style: const TextStyle(fontSize: 12.5),
                              ),
                            ),
                          ),
                          SizedBox(
                            height: 36,
                            child: OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                foregroundColor: Colors.blueGrey.shade800,
                                side: BorderSide(color: Colors.grey.shade400),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 10),
                              ),
                              onPressed:
                                  _downloading ? null : () => _pickDate(isFrom: false),
                              icon: const Icon(Icons.event, size: 16),
                              label: Text(
                                _dateTo != null
                                    ? 'Đến: ${_vnFmt.format(_dateTo!)}'
                                    : 'Đến ngày',
                                style: const TextStyle(fontSize: 12.5),
                              ),
                            ),
                          ),
                          SizedBox(
                            height: 36,
                            child: OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                foregroundColor: Colors.blue.shade800,
                                side: BorderSide(color: Colors.blue.shade300),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 12),
                              ),
                              onPressed: (_loadingSummary || _downloading)
                                  ? null
                                  : _loadSummary,
                              icon: const Icon(Icons.refresh, size: 16),
                              label: const Text(
                                'Cập nhật thống kê',
                                style: TextStyle(fontSize: 12.5),
                              ),
                            ),
                          ),
                        ],
                      ),
                      if (_category == 'order') ...[
                        const SizedBox(height: 12),
                        Container(
                          key: const ValueKey('driver_photos_order_steps'),
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.grey.shade50,
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(color: Colors.grey.shade300),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Wrap(
                                spacing: 8,
                                runSpacing: 6,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Text(
                                    'Chọn bước đơn hàng (tùy chọn):',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: Colors.blueGrey.shade900,
                                    ),
                                  ),
                                  Text(
                                    _selectedOrderSteps.isEmpty
                                        ? 'Không chọn bước nào: tải toàn bộ (B1-B4 & sự cố)'
                                        : 'Đang lọc ${_selectedOrderSteps.length} bước đã chọn',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: Colors.grey.shade600,
                                    ),
                                  ),
                                  if (_selectedOrderSteps.isNotEmpty)
                                    SizedBox(
                                      height: 26,
                                      child: TextButton(
                                        key: const ValueKey(
                                          'driver_photos_clear_order_steps',
                                        ),
                                        style: TextButton.styleFrom(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                          ),
                                          minimumSize: const Size(0, 26),
                                          tapTargetSize:
                                              MaterialTapTargetSize.shrinkWrap,
                                          shape: RoundedRectangleBorder(
                                            borderRadius:
                                                BorderRadius.circular(4),
                                          ),
                                        ),
                                        onPressed: _downloading
                                            ? null
                                            : () {
                                                setState(
                                                  _selectedOrderSteps.clear,
                                                );
                                                _loadSummary();
                                              },
                                        child: const Text(
                                          'Bỏ chọn',
                                          style: TextStyle(fontSize: 11.5),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                              const SizedBox(height: 8),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: _orderStepOptions
                                    .map(_buildOrderStepCheckbox)
                                    .toList(),
                              ),
                            ],
                          ),
                        ),
                      ],
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          _buildPresetButton('Tất cả', 'all'),
                          _buildPresetButton('Hôm nay', 'today'),
                          _buildPresetButton('7 ngày qua', '7d'),
                          _buildPresetButton('30 ngày qua', '30d'),
                          _buildPresetButton('Tháng này', 'month'),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),

              // Khối thống kê + nút Download
              Card(
                elevation: 0,
                margin: EdgeInsets.zero,
                color: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                  side: BorderSide(color: Colors.grey.shade300),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 12,
                        runSpacing: 10,
                        children: [
                          _statTile(
                            'Số lượng ảnh',
                            _loadingSummary
                                ? 'Đang tính...'
                                : '$totalFiles ảnh',
                            Colors.blue.shade800,
                          ),
                          _statTile(
                            'Dung lượng gốc dự kiến',
                            _loadingSummary
                                ? 'Đang tính...'
                                : _formatBytes(totalBytes),
                            Colors.blueGrey.shade900,
                          ),
                          if (missingFiles > 0)
                            _statTile(
                              'Thiếu tệp trên đĩa',
                              '$missingFiles tham chiếu',
                              Colors.amber.shade900,
                            ),
                        ],
                      ),

                      if (_summaryError != null) ...[
                        const SizedBox(height: 12),
                        Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: Colors.red.shade50,
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(color: Colors.red.shade200),
                          ),
                          child: Text(
                            _summaryError!,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: Colors.red.shade800,
                            ),
                          ),
                        ),
                      ],

                      if (categories.isNotEmpty) ...[
                        const Divider(height: 24),
                        const Text(
                          'Phân bổ theo nhóm ảnh',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Container(
                          width: double.infinity,
                          decoration: BoxDecoration(
                            border: Border.all(color: Colors.grey.shade300),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Table(
                            columnWidths: const {
                              0: FlexColumnWidth(3),
                              1: FlexColumnWidth(1.2),
                              2: FlexColumnWidth(1.4),
                            },
                            border: TableBorder(
                              horizontalInside: BorderSide(
                                color: Colors.grey.shade200,
                              ),
                            ),
                            children: [
                              TableRow(
                                decoration: BoxDecoration(
                                  color: Colors.grey.shade100,
                                ),
                                children: const [
                                  _TableCell('Nhóm hình ảnh', isHeader: true),
                                  _TableCell('Số ảnh', isHeader: true),
                                  _TableCell('Dung lượng', isHeader: true),
                                ],
                              ),
                              for (final cat in categories)
                                TableRow(
                                  children: [
                                    _TableCell(
                                      (cat['label'] ?? cat['category'] ?? '')
                                          .toString(),
                                    ),
                                    _TableCell(
                                      '${(cat['count'] as num?)?.toInt() ?? 0}',
                                    ),
                                    _TableCell(
                                      _formatBytes(
                                        (cat['size_bytes'] as num?)?.toInt() ??
                                            0,
                                      ),
                                    ),
                                  ],
                                ),
                            ],
                          ),
                        ),
                      ],

                      const SizedBox(height: 16),
                      Wrap(
                        spacing: 10,
                        runSpacing: 8,
                        children: [
                          SizedBox(
                            height: 36,
                            child: ElevatedButton.icon(
                              key: const ValueKey(
                                'driver_photos_download_button',
                              ),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: Colors.blue.shade800,
                                foregroundColor: Colors.white,
                                elevation: 0,
                                minimumSize: const Size(64, 36),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                ),
                              ),
                              onPressed: (_downloading || _loadingSummary)
                                  ? null
                                  : _startDownload,
                              icon: _downloading
                                  ? const SizedBox(
                                      width: 15,
                                      height: 15,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: Colors.white,
                                      ),
                                    )
                                  : const Icon(Icons.download, size: 17),
                              label: Text(
                                _downloading
                                    ? 'Đang tải về máy...'
                                    : 'Download Hình ảnh',
                                style: const TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ),
                          if (_downloading)
                            SizedBox(
                              height: 36,
                              child: OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: Colors.red.shade700,
                                  side: BorderSide(
                                    color: Colors.red.shade300,
                                  ),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                  ),
                                ),
                                onPressed: _cancelDownload,
                                icon: const Icon(Icons.close, size: 16),
                                label: const Text(
                                  'Hủy tải',
                                  style: TextStyle(fontSize: 12.5),
                                ),
                              ),
                            ),
                        ],
                      ),

                      if (_downloading) ...[
                        const SizedBox(height: 14),
                        LinearProgressIndicator(
                          value: progressValue,
                          minHeight: 8,
                          borderRadius: BorderRadius.circular(4),
                          backgroundColor: Colors.grey.shade200,
                          color: Colors.blue.shade800,
                        ),
                        const SizedBox(height: 6),
                        Text(
                          _totalBytes > 0
                              ? 'Đã tải ${_formatBytes(_receivedBytes)} / ${_formatBytes(_totalBytes)} (${((progressValue ?? 0) * 100).toStringAsFixed(1)}%)'
                              : 'Đang đóng gói và tải dữ liệu: ${_formatBytes(_receivedBytes)}...',
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.blueGrey.shade700,
                          ),
                        ),
                      ],

                      if (_lastSavedPath != null) ...[
                        const SizedBox(height: 12),
                        Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: Colors.green.shade50,
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(color: Colors.green.shade200),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                Icons.check_circle_outline,
                                size: 18,
                                color: Colors.green.shade700,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'Tệp đã lưu tại: $_lastSavedPath',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    color: Colors.green.shade900,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildOrderStepCheckbox(Map<String, String> opt) {
    final step = opt['value']!;
    final label = opt['label']!;
    final checked = _selectedOrderSteps.contains(step);
    return MouseRegion(
      cursor:
          _downloading ? SystemMouseCursors.basic : SystemMouseCursors.click,
      child: InkWell(
        key: ValueKey('driver_photos_step_$step'),
        hoverColor: Colors.transparent,
        borderRadius: BorderRadius.circular(4),
        onTap: _downloading
            ? null
            : () {
                setState(() {
                  if (checked) {
                    _selectedOrderSteps.remove(step);
                  } else {
                    _selectedOrderSteps.add(step);
                  }
                });
                _loadSummary();
              },
        child: Container(
          height: 32,
          padding: const EdgeInsets.only(left: 4, right: 10),
          decoration: BoxDecoration(
            color: checked ? Colors.blue.shade50 : Colors.white,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(
              color: checked ? Colors.blue.shade600 : Colors.grey.shade300,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 28,
                height: 28,
                child: Checkbox(
                  value: checked,
                  hoverColor: Colors.transparent,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(3),
                  ),
                  activeColor: Colors.blue.shade800,
                  onChanged: _downloading
                      ? null
                      : (val) {
                          setState(() {
                            if (val == true) {
                              _selectedOrderSteps.add(step);
                            } else {
                              _selectedOrderSteps.remove(step);
                            }
                          });
                          _loadSummary();
                        },
                ),
              ),
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: checked ? FontWeight.w600 : FontWeight.normal,
                  color: checked ? Colors.blue.shade900 : Colors.black87,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPresetButton(String label, String preset) {
    return SizedBox(
      height: 30,
      child: OutlinedButton(
        style: OutlinedButton.styleFrom(
          foregroundColor: Colors.blueGrey.shade800,
          side: BorderSide(color: Colors.grey.shade300),
          minimumSize: const Size(0, 30),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(4),
          ),
        ),
        onPressed: _downloading ? null : () => _applyDatePreset(preset),
        child: Text(label, style: const TextStyle(fontSize: 11.5)),
      ),
    );
  }

  Widget _statTile(String label, String value, Color valueColor) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.grey.shade50,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: Colors.grey.shade300),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.bold,
              color: valueColor,
            ),
          ),
        ],
      ),
    );
  }
}

class _TableCell extends StatelessWidget {
  final String text;
  final bool isHeader;

  const _TableCell(this.text, {this.isHeader = false});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12.5,
          fontWeight: isHeader ? FontWeight.bold : FontWeight.normal,
          color: isHeader ? Colors.blueGrey.shade900 : Colors.black87,
        ),
      ),
    );
  }
}
