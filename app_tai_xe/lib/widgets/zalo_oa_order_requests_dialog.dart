import 'dart:async';

import 'package:flutter/material.dart';

import '../services/admin_service.dart';
import 'zalo_oa_group_chat_dialog.dart';

typedef ZaloOrderRequestsFetcher = Future<Map<String, dynamic>> Function({
  String status,
  String? groupId,
  String? search,
  int limit,
  int offset,
});

typedef ZaloOrderRequestsScanner = Future<Map<String, dynamic>> Function({
  int days,
  bool reparseExisting,
});

typedef ZaloOrderRequestUpdater = Future<Map<String, dynamic>> Function(
  int requestId,
  Map<String, dynamic> body,
);

typedef ZaloOrderCreateFromRequestCallback = Future<Map<String, dynamic>?>
    Function(Map<String, dynamic> prefill);

/// Hộp thoại dành cho Điều phối viên và Quản lý xem danh sách yêu cầu đặt chuyến
/// (số lượng xe, số tấn, sản phẩm, biển số xe khách) được hệ thống tự động đọc
/// từ tin nhắn các nhóm khách hàng trên Zalo OA (Phụ lục 01 Mục 3 & Mục 9).
///
/// Tuân thủ đầy đủ QUY_TAC_STYLE_APP.md: bo góc 4px, thanh công cụ 36px,
/// nút nội dòng 30-32px, thanh phân trang chuẩn cố định ở chân hộp thoại.
class ZaloOaOrderRequestsDialog extends StatefulWidget {
  final ZaloOrderRequestsFetcher? fetchOrderRequests;
  final ZaloOrderRequestsScanner? scanOrderRequests;
  final ZaloAllGroupsHistorySyncer? syncAllGroupMessages;
  final ZaloOrderRequestUpdater? updateOrderRequest;
  final ZaloOrderCreateFromRequestCallback? onCreateOrderFromRequest;
  final ValueChanged<int>? onPendingCountChanged;

  const ZaloOaOrderRequestsDialog({
    super.key,
    this.fetchOrderRequests,
    this.scanOrderRequests,
    this.syncAllGroupMessages,
    this.updateOrderRequest,
    this.onCreateOrderFromRequest,
    this.onPendingCountChanged,
  });

  static Future<void> show(
    BuildContext context, {
    ZaloOrderRequestsFetcher? fetchOrderRequests,
    ZaloOrderRequestsScanner? scanOrderRequests,
    ZaloAllGroupsHistorySyncer? syncAllGroupMessages,
    ZaloOrderRequestUpdater? updateOrderRequest,
    ZaloOrderCreateFromRequestCallback? onCreateOrderFromRequest,
    ValueChanged<int>? onPendingCountChanged,
  }) {
    return showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (_) => ZaloOaOrderRequestsDialog(
        fetchOrderRequests: fetchOrderRequests,
        scanOrderRequests: scanOrderRequests,
        syncAllGroupMessages: syncAllGroupMessages,
        updateOrderRequest: updateOrderRequest,
        onCreateOrderFromRequest: onCreateOrderFromRequest,
        onPendingCountChanged: onPendingCountChanged,
      ),
    );
  }

  @override
  State<ZaloOaOrderRequestsDialog> createState() =>
      _ZaloOaOrderRequestsDialogState();
}

class _ZaloOaOrderRequestsDialogState extends State<ZaloOaOrderRequestsDialog> {
  static const Color _zaloBlue = Color(0xFF0068FF);

  final TextEditingController _searchCtrl = TextEditingController();
  Timer? _searchDebounce;

  String _statusFilter = 'pending'; // pending | ordered | ignored | all
  String? _selectedGroupId;
  String _searchKeyword = '';
  int _rowsPerPage = 10;
  int _currentPage = 1;

  bool _loading = true;
  bool _scanning = false;
  final Set<int> _updatingIds = <int>{};
  String? _errorMessage;
  String? _bannerMessage;
  bool _bannerIsError = false;

  List<Map<String, dynamic>> _items = [];
  List<Map<String, dynamic>> _groups = [];
  int _total = 0;
  int _pendingCount = 0;
  int _orderedCount = 0;
  int _ignoredCount = 0;

  ZaloOrderRequestsFetcher get _fetchFn =>
      widget.fetchOrderRequests ??
      ({
        String status = 'pending',
        String? groupId,
        String? search,
        int limit = 10,
        int offset = 0,
      }) =>
          AdminService.fetchZaloOaOrderRequests(
            status: status,
            groupId: groupId,
            search: search,
            limit: limit,
            offset: offset,
          );

  ZaloOrderRequestsScanner get _scanFn =>
      widget.scanOrderRequests ?? AdminService.scanZaloOaOrderRequests;

  ZaloAllGroupsHistorySyncer get _syncAllFn =>
      widget.syncAllGroupMessages ?? AdminService.syncAllZaloOaGroupMessages;

  ZaloOrderRequestUpdater get _updateFn =>
      widget.updateOrderRequest ?? AdminService.updateZaloOaOrderRequest;

  @override
  void initState() {
    super.initState();
    _loadRequests();
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  List<Map<String, dynamic>> _parseMapList(dynamic raw) {
    if (raw is! List) return [];
    return raw
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  Future<void> _loadRequests({bool resetPage = false}) async {
    if (resetPage) _currentPage = 1;
    setState(() {
      _loading = true;
      _errorMessage = null;
    });

    final offset = (_currentPage - 1) * _rowsPerPage;
    final res = await _fetchFn(
      status: _statusFilter,
      groupId: _selectedGroupId,
      search: _searchKeyword.isEmpty ? null : _searchKeyword,
      limit: _rowsPerPage,
      offset: offset,
    );

    if (!mounted) return;
    if (res['ok'] == true && res['data'] is Map) {
      final data = Map<String, dynamic>.from(res['data'] as Map);
      final pending = (data['pending_count'] as num?)?.toInt() ?? 0;
      widget.onPendingCountChanged?.call(pending);
      setState(() {
        _items = _parseMapList(data['items']);
        _groups = _parseMapList(data['groups']);
        _total = (data['total'] as num?)?.toInt() ?? _items.length;
        _pendingCount = pending;
        _orderedCount = (data['ordered_count'] as num?)?.toInt() ?? 0;
        _ignoredCount = (data['ignored_count'] as num?)?.toInt() ?? 0;
        _loading = false;
      });
    } else {
      setState(() {
        _loading = false;
        _errorMessage = (res['message'] ?? 'Không tải được yêu cầu Zalo OA')
            .toString();
      });
    }
  }

  Future<void> _onSyncAndScanPressed() async {
    if (_scanning) return;
    setState(() {
      _scanning = true;
      _bannerMessage = null;
    });

    String syncNote = '';
    try {
      final syncRes = await _syncAllFn(maxMessagesPerGroup: 50);
      if (syncRes['ok'] == true && syncRes['data'] is Map) {
        final d = Map<String, dynamic>.from(syncRes['data'] as Map);
        final saved = (d['total_saved'] as num?)?.toInt() ?? 0;
        if (saved > 0) {
          syncNote = 'Đã kéo $saved tin nhắn từ Zalo OA. ';
        }
      }
    } catch (_) {
      // Nếu token OA tạm hết hạn hoặc offline thì vẫn quét lại kho tin nhắn đã lưu trong CSDL
    }

    final scanRes = await _scanFn(days: 30, reparseExisting: false);
    if (!mounted) return;
    setState(() => _scanning = false);

    if (scanRes['ok'] == true && scanRes['data'] is Map) {
      final d = Map<String, dynamic>.from(scanRes['data'] as Map);
      final msg = (d['message'] ?? 'Đã quét xong tin nhắn nhóm Zalo OA.')
          .toString();
      setState(() {
        _bannerIsError = false;
        _bannerMessage = '$syncNote$msg';
      });
      await _loadRequests(resetPage: true);
    } else {
      setState(() {
        _bannerIsError = true;
        _bannerMessage =
            (scanRes['message'] ?? 'Lỗi khi quét tin nhắn nhóm Zalo OA.')
                .toString();
      });
    }
  }

  Future<void> _updateStatus(int reqId, String newStatus) async {
    if (_updatingIds.contains(reqId)) return;
    setState(() => _updatingIds.add(reqId));
    final res = await _updateFn(reqId, {'status': newStatus});
    if (!mounted) return;
    setState(() => _updatingIds.remove(reqId));

    if (res['ok'] == true) {
      await _loadRequests();
    } else {
      setState(() {
        _bannerIsError = true;
        _bannerMessage =
            (res['message'] ?? 'Không cập nhật được trạng thái yêu cầu.')
                .toString();
      });
    }
  }

  Future<void> _changeCustomerForRequest(
    int reqId,
    String customerCode,
  ) async {
    setState(() => _updatingIds.add(reqId));
    final res = await _updateFn(reqId, {'customer_code': customerCode});
    if (!mounted) return;
    setState(() => _updatingIds.remove(reqId));
    if (res['ok'] == true) {
      await _loadRequests();
    }
  }

  Future<void> _handleCreateOrderTap(Map<String, dynamic> item) async {
    final cb = widget.onCreateOrderFromRequest;
    if (cb == null) return;

    final int? reqId = (item['id'] as num?)?.toInt();
    final double? perVehTons = (item['tonnage_per_vehicle'] as num?)?.toDouble();
    final double? totalTons = (item['total_tonnage'] as num?)?.toDouble();
    final int vehCount = (item['vehicle_count'] as num?)?.toInt() ?? 1;

    double? prefillTons = perVehTons;
    if (prefillTons == null && totalTons != null) {
      prefillTons = vehCount > 1
          ? double.parse((totalTons / vehCount).toStringAsFixed(2))
          : totalTons;
    }

    final prefill = <String, dynamic>{
      'zalo_order_request_id': reqId,
      'group_id': (item['group_id'] ?? '').toString(),
      'group_name': (item['group_name'] ?? '').toString(),
      'customer_code': (item['customer_code'] ?? '').toString(),
      'customer_name': (item['customer_name'] ?? '').toString(),
      'product_id': (item['matched_product_id'] as num?)?.toInt(),
      'product_detail': (item['product_hint'] ?? '').toString(),
      'cargo_weight_tons': prefillTons,
      'transport_type': (item['transport_type_hint'] ?? 'INTERNAL').toString(),
      'vehicle_plate': (item['vehicle_plate_hint'] ?? '').toString(),
      'vehicle_count': vehCount,
      'created_orders_count': (item['created_orders_count'] as num?)?.toInt() ?? 0,
      'clean_text': (item['clean_text'] ?? '').toString(),
      'sender_name': (item['sender_name'] ?? '').toString(),
      'message_sent_at_vn': (item['message_sent_at_vn'] ?? '').toString(),
    };

    final createdOrder = await cb(prefill);
    if (!mounted) return;
    if (createdOrder != null) {
      await _loadRequests();
    }
  }

  String _fmtTons(dynamic v) {
    final d = (v as num?)?.toDouble();
    if (d == null || d <= 0) return '';
    if ((d - d.roundToDouble()).abs() < 0.01) {
      return '${d.round()}';
    }
    return d.toStringAsFixed(2);
  }

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final dialogWidth = (mq.size.width * 0.92).clamp(360.0, 1140.0);
    final dialogHeight = (mq.size.height * 0.88).clamp(420.0, 820.0);

    final totalPages =
        _total <= 0 ? 1 : ((_total + _rowsPerPage - 1) ~/ _rowsPerPage);
    final startIdx = _total == 0 ? 0 : ((_currentPage - 1) * _rowsPerPage) + 1;
    final endIdx =
        _total == 0 ? 0 : (startIdx + _items.length - 1).clamp(startIdx, _total);

    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
      backgroundColor: Colors.white,
      child: SizedBox(
        width: dialogWidth,
        height: dialogHeight,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildHeader(context),
            Divider(height: 1, thickness: 1, color: Colors.grey.shade300),
            _buildToolbar(),
            Divider(height: 1, thickness: 1, color: Colors.grey.shade300),
            if (_bannerMessage != null && _bannerMessage!.isNotEmpty)
              _buildBanner(),
            Expanded(child: _buildBody()),
            _buildPaginationBar(
              startIdx: startIdx,
              endIdx: endIdx,
              totalPages: totalPages,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      color: Colors.grey.shade50,
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(7),
            decoration: BoxDecoration(
              color: _zaloBlue.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: _zaloBlue.withValues(alpha: 0.3)),
            ),
            child: const Icon(
              Icons.mark_unread_chat_alt_outlined,
              size: 19,
              color: _zaloBlue,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Yêu cầu đặt chuyến của khách hàng từ nhóm Zalo OA',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.bold,
                    color: Colors.black87,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  'Hệ thống tự động đọc số lượng xe, số tấn và mặt hàng theo mã nhóm Zalo OA của từng khách hàng',
                  style: TextStyle(fontSize: 11.5, color: Colors.grey.shade600),
                ),
              ],
            ),
          ),
          SizedBox(
            height: 32,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: _zaloBlue,
                side: BorderSide(color: _zaloBlue.withValues(alpha: 0.45)),
                minimumSize: const Size(0, 32),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
              icon: const Icon(Icons.forum_outlined, size: 15),
              label: const Text(
                'Mở hội thoại nhóm',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
              ),
              onPressed: () => ZaloOaGroupChatDialog.show(
                context,
                initialGroupId: _selectedGroupId,
              ),
            ),
          ),
          const SizedBox(width: 8),
          IconButton(
            tooltip: 'Đóng',
            onPressed: () => Navigator.of(context).pop(),
            icon: const Icon(Icons.close, size: 20),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusTabButton({
    required String value,
    required String label,
    int? count,
    required Color activeColor,
  }) {
    final bool selected = _statusFilter == value;
    return SizedBox(
      height: 36,
      child: OutlinedButton(
        key: ValueKey('zalo_req_tab_$value'),
        style: OutlinedButton.styleFrom(
          backgroundColor:
              selected ? activeColor.withValues(alpha: 0.1) : Colors.white,
          foregroundColor: selected ? activeColor : Colors.grey.shade700,
          side: BorderSide(
            color: selected ? activeColor : Colors.grey.shade300,
            width: selected ? 1.2 : 1.0,
          ),
          minimumSize: const Size(0, 36),
          fixedSize: const Size.fromHeight(36),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        ),
        onPressed: () {
          if (_statusFilter == value) return;
          setState(() => _statusFilter = value);
          _loadRequests(resetPage: true);
        },
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: selected ? FontWeight.bold : FontWeight.w600,
              ),
            ),
            if (count != null) ...[
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                  color: selected ? activeColor : Colors.grey.shade200,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  '$count',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.bold,
                    color: selected ? Colors.white : Colors.grey.shade800,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildToolbar() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      color: Colors.white,
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          _buildStatusTabButton(
            value: 'pending',
            label: 'Chờ lên đơn',
            count: _pendingCount,
            activeColor: Colors.orange.shade800,
          ),
          _buildStatusTabButton(
            value: 'ordered',
            label: 'Đã lên đơn',
            count: _orderedCount,
            activeColor: Colors.green.shade700,
          ),
          _buildStatusTabButton(
            value: 'ignored',
            label: 'Đã bỏ qua',
            count: _ignoredCount,
            activeColor: Colors.blueGrey.shade700,
          ),
          _buildStatusTabButton(
            value: 'all',
            label: 'Tất cả',
            activeColor: Colors.blue.shade800,
          ),
          if (_groups.isNotEmpty)
            SizedBox(
              width: 210,
              height: 36,
              child: DropdownButtonFormField<String?>(
                key: ValueKey('zalo_req_group_dd_${_selectedGroupId ?? 'all'}'),
                initialValue:
                    _groups.any((g) => g['group_id'] == _selectedGroupId)
                        ? _selectedGroupId
                        : null,
                isDense: true,
                isExpanded: true,
                decoration: InputDecoration(
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
                hint: const Text(
                  'Tất cả nhóm Zalo',
                  style: TextStyle(fontSize: 12.5),
                  overflow: TextOverflow.ellipsis,
                ),
                items: [
                  const DropdownMenuItem<String?>(
                    value: null,
                    child: Text(
                      'Tất cả nhóm Zalo',
                      style: TextStyle(fontSize: 12.5),
                    ),
                  ),
                  ..._groups.map((g) {
                    final gid = (g['group_id'] ?? '').toString();
                    final gname = (g['name'] ?? gid).toString();
                    return DropdownMenuItem<String?>(
                      value: gid,
                      child: Text(
                        gname,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12.5),
                      ),
                    );
                  }),
                ],
                onChanged: (val) {
                  setState(() => _selectedGroupId = val);
                  _loadRequests(resetPage: true);
                },
              ),
            ),
          SizedBox(
            width: 240,
            height: 36,
            child: TextField(
              key: const ValueKey('zalo_req_search_input'),
              controller: _searchCtrl,
              style: const TextStyle(fontSize: 12.5),
              decoration: InputDecoration(
                hintText: 'Tìm nhóm, khách hàng, biển số...',
                hintStyle: TextStyle(fontSize: 12, color: Colors.grey.shade500),
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                prefixIcon: const Icon(Icons.search, size: 16),
                prefixIconConstraints: const BoxConstraints(
                  minWidth: 34,
                  minHeight: 36,
                  maxHeight: 36,
                ),
                suffixIcon: _searchKeyword.isNotEmpty
                    ? IconButton(
                        padding: EdgeInsets.zero,
                        icon: const Icon(Icons.clear, size: 15),
                        onPressed: () {
                          _searchCtrl.clear();
                          setState(() => _searchKeyword = '');
                          _loadRequests(resetPage: true);
                        },
                      )
                    : null,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
              onChanged: (val) {
                _searchDebounce?.cancel();
                _searchDebounce = Timer(const Duration(milliseconds: 300), () {
                  if (!mounted) return;
                  setState(() => _searchKeyword = val.trim());
                  _loadRequests(resetPage: true);
                });
              },
            ),
          ),
          SizedBox(
            height: 36,
            child: ElevatedButton.icon(
              key: const ValueKey('zalo_req_scan_btn'),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.blue.shade800,
                foregroundColor: Colors.white,
                minimumSize: const Size(64, 36),
                fixedSize: const Size.fromHeight(36),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
              onPressed: _scanning ? null : _onSyncAndScanPressed,
              icon: _scanning
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(Icons.sync, size: 16),
              label: Text(
                _scanning ? 'Đang quét...' : 'Quét tin mới',
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBanner() {
    final bg = _bannerIsError ? Colors.red.shade50 : Colors.green.shade50;
    final border = _bannerIsError ? Colors.red.shade300 : Colors.green.shade300;
    final fg = _bannerIsError ? Colors.red.shade900 : Colors.green.shade900;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      decoration: BoxDecoration(
        color: bg,
        border: Border(bottom: BorderSide(color: border)),
      ),
      child: Row(
        children: [
          Icon(
            _bannerIsError ? Icons.error_outline : Icons.check_circle_outline,
            size: 16,
            color: fg,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _bannerMessage ?? '',
              style: TextStyle(fontSize: 12, color: fg),
            ),
          ),
          IconButton(
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
            icon: Icon(Icons.close, size: 15, color: fg),
            onPressed: () => setState(() => _bannerMessage = null),
          ),
        ],
      ),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2.5));
    }
    if (_errorMessage != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.error_outline, size: 36, color: Colors.red.shade700),
              const SizedBox(height: 8),
              Text(
                _errorMessage!,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: Colors.red.shade800),
              ),
              const SizedBox(height: 12),
              SizedBox(
                height: 36,
                child: ElevatedButton.icon(
                  onPressed: _loadRequests,
                  icon: const Icon(Icons.refresh, size: 16),
                  label: const Text('Thử lại'),
                ),
              ),
            ],
          ),
        ),
      );
    }
    if (_items.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.inbox_outlined,
              size: 44,
              color: Colors.grey.shade400,
            ),
            const SizedBox(height: 10),
            Text(
              _statusFilter == 'pending'
                  ? 'Hiện không có yêu cầu đặt chuyến Zalo OA nào đang chờ xử lý.'
                  : 'Không có bản ghi nào khớp điều kiện lọc.',
              style: TextStyle(fontSize: 13.5, color: Colors.grey.shade600),
            ),
          ],
        ),
      );
    }

    return Container(
      color: Colors.grey.shade50,
      child: ListView.separated(
        padding: const EdgeInsets.all(12),
        itemCount: _items.length,
        separatorBuilder: (context, index) => const SizedBox(height: 8),
        itemBuilder: (context, idx) => _buildRequestCard(_items[idx]),
      ),
    );
  }

  Widget _buildMetricTag({
    required IconData icon,
    required String text,
    required Color bg,
    required Color border,
    required Color fg,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13.5, color: fg),
          const SizedBox(width: 4),
          Text(
            text,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.bold,
              color: fg,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRequestCard(Map<String, dynamic> item) {
    final int reqId = (item['id'] as num?)?.toInt() ?? 0;
    final String groupId = (item['group_id'] ?? '').toString();
    final String groupName = (item['group_name'] ?? groupId).toString();
    final String custCode = (item['customer_code'] ?? '').toString();
    final String custName = (item['customer_name'] ?? '').toString();
    final List<Map<String, dynamic>> groupCustomers =
        _parseMapList(item['group_customers']);
    final String senderName = (item['sender_name'] ?? 'Khách hàng').toString();
    final String sentAtVn = (item['message_sent_at_vn'] ?? '').toString();
    final String cleanText = (item['clean_text'] ?? '').toString();
    final int? vehicleCount = (item['vehicle_count'] as num?)?.toInt();
    final int? codeCount = (item['code_count'] as num?)?.toInt();
    final String perVehTons = _fmtTons(item['tonnage_per_vehicle']);
    final String totalTons = _fmtTons(item['total_tonnage']);
    final String productHint = (item['product_hint'] ?? '').toString();
    final String plateHint = (item['vehicle_plate_hint'] ?? '').toString();
    final String deliveryDateVn = (item['delivery_date_vn'] ?? '').toString();
    final String scheduleNote = (item['schedule_note'] ?? '').toString();
    final String status = (item['status'] ?? 'pending').toString();
    final List<Map<String, dynamic>> createdOrders =
        _parseMapList(item['created_orders']);
    final int createdCnt = createdOrders.length;
    final int targetCnt = (vehicleCount != null && vehicleCount > 0)
        ? vehicleCount
        : 1;
    final bool isUpdating = _updatingIds.contains(reqId);

    return Container(
      key: ValueKey('zalo_order_req_card_$reqId'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(
          color: status == 'pending'
              ? Colors.blue.shade200
              : Colors.grey.shade300,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Dòng 1: Tên nhóm Zalo + Khách hàng + Thời gian + Trạng thái
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              InkWell(
                borderRadius: BorderRadius.circular(4),
                onTap: () => ZaloOaGroupChatDialog.show(
                  context,
                  initialGroupId: groupId,
                ),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: _zaloBlue.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(
                      color: _zaloBlue.withValues(alpha: 0.3),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.groups_outlined, size: 14, color: _zaloBlue),
                      const SizedBox(width: 5),
                      Text(
                        groupName,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: Color(0xFF0047B3),
                        ),
                      ),
                      const SizedBox(width: 4),
                      const Icon(Icons.open_in_new, size: 12, color: _zaloBlue),
                    ],
                  ),
                ),
              ),
              if (groupCustomers.length > 1)
                SizedBox(
                  height: 28,
                  child: DropdownButtonHideUnderline(
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      decoration: BoxDecoration(
                        color: Colors.grey.shade100,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: Colors.grey.shade300),
                      ),
                      child: DropdownButton<String>(
                        value: groupCustomers.any((c) => c['code'] == custCode)
                            ? custCode
                            : groupCustomers.first['code']?.toString(),
                        isDense: true,
                        style: const TextStyle(
                          fontSize: 11.5,
                          color: Colors.black87,
                          fontWeight: FontWeight.w600,
                        ),
                        items: groupCustomers.map((c) {
                          final cc = (c['code'] ?? '').toString();
                          final cp = (c['product_code'] ?? '').toString();
                          return DropdownMenuItem<String>(
                            value: cc,
                            child: Text(
                              cp.isNotEmpty ? 'KH: $cc ($cp)' : 'KH: $cc',
                            ),
                          );
                        }).toList(),
                        onChanged: isUpdating
                            ? null
                            : (val) {
                                if (val != null && val != custCode) {
                                  _changeCustomerForRequest(reqId, val);
                                }
                              },
                      ),
                    ),
                  ),
                )
              else if (custCode.isNotEmpty || custName.isNotEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.grey.shade100,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: Colors.grey.shade300),
                  ),
                  child: Text(
                    'KH: ${custCode.isNotEmpty ? custCode : custName}',
                    style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: Colors.black87,
                    ),
                  ),
                )
              else
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.amber.shade50,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: Colors.amber.shade300),
                  ),
                  child: Text(
                    'Chưa gắn mã KH cho nhóm này',
                    style: TextStyle(
                      fontSize: 11,
                      color: Colors.amber.shade900,
                    ),
                  ),
                ),
              Text(
                'Người gửi: $senderName${sentAtVn.isNotEmpty ? ' · $sentAtVn' : ''}',
                style: TextStyle(fontSize: 11.5, color: Colors.grey.shade600),
              ),
            ],
          ),
          const SizedBox(height: 8),

          // Dòng 2: Các nhãn SỐ XE / SỐ TẤN / HÀNG HÓA / BIỂN SỐ / NGÀY GIAO đã bóc tách tự động
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              if (vehicleCount != null && vehicleCount > 0)
                _buildMetricTag(
                  icon: Icons.local_shipping_outlined,
                  text: codeCount != null && codeCount == vehicleCount
                      ? '$vehicleCount chuyến ($codeCount mã)'
                      : 'Số lượng: $vehicleCount xe',
                  bg: Colors.blue.shade50,
                  border: Colors.blue.shade300,
                  fg: Colors.blue.shade900,
                ),
              if (perVehTons.isNotEmpty)
                _buildMetricTag(
                  icon: Icons.scale_outlined,
                  text: '$perVehTons tấn/xe',
                  bg: Colors.teal.shade50,
                  border: Colors.teal.shade300,
                  fg: Colors.teal.shade900,
                ),
              if (totalTons.isNotEmpty &&
                  (vehicleCount == null || vehicleCount > 1 || perVehTons.isEmpty))
                _buildMetricTag(
                  icon: Icons.summarize_outlined,
                  text: 'Tổng: $totalTons tấn',
                  bg: Colors.indigo.shade50,
                  border: Colors.indigo.shade200,
                  fg: Colors.indigo.shade900,
                ),
              if (productHint.isNotEmpty)
                _buildMetricTag(
                  icon: Icons.inventory_2_outlined,
                  text: productHint,
                  bg: Colors.purple.shade50,
                  border: Colors.purple.shade200,
                  fg: Colors.purple.shade900,
                ),
              if (plateHint.isNotEmpty)
                _buildMetricTag(
                  icon: Icons.badge_outlined,
                  text: 'Xe khách: $plateHint',
                  bg: Colors.orange.shade50,
                  border: Colors.orange.shade300,
                  fg: Colors.orange.shade900,
                ),
              if (deliveryDateVn.isNotEmpty)
                _buildMetricTag(
                  icon: Icons.event_outlined,
                  text: 'Ngày giao: $deliveryDateVn',
                  bg: Colors.grey.shade100,
                  border: Colors.grey.shade300,
                  fg: Colors.grey.shade800,
                ),
            ],
          ),
          const SizedBox(height: 8),

          // Dòng 3: Nội dung nguyên văn tin nhắn khách hàng & các đơn đã tạo
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.grey.shade50,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: Colors.grey.shade200),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SelectableText(
                        cleanText,
                        style: const TextStyle(
                          fontSize: 12.5,
                          color: Colors.black87,
                          height: 1.38,
                        ),
                      ),
                      if (scheduleNote.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          scheduleNote,
                          style: TextStyle(
                            fontSize: 11,
                            color: Colors.blueGrey.shade700,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                      if (createdOrders.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          children: createdOrders.map((ord) {
                            final oc = (ord['order_code'] ?? '').toString();
                            final vp = (ord['vehicle_plate'] ?? '').toString();
                            return Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.green.shade50,
                                borderRadius: BorderRadius.circular(4),
                                border: Border.all(color: Colors.green.shade300),
                              ),
                              child: Text(
                                'Đã tạo đơn: $oc${vp.isNotEmpty ? ' ($vp)' : ''}',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: Colors.green.shade900,
                                ),
                              ),
                            );
                          }).toList(),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 12),

              // Cột nút thao tác nội dòng (cao 30-32px chuẩn QUY_TAC_STYLE_APP.md)
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  if (widget.onCreateOrderFromRequest != null &&
                      status != 'ignored')
                    SizedBox(
                      height: 32,
                      child: ElevatedButton.icon(
                        key: ValueKey('zalo_req_create_order_btn_$reqId'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.blue.shade800,
                          foregroundColor: Colors.white,
                          minimumSize: const Size(0, 32),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                        icon: const Icon(Icons.add_shopping_cart, size: 14),
                        label: Text(
                          createdCnt > 0 && createdCnt < targetCnt
                              ? 'Lên đơn tiếp ($createdCnt/$targetCnt)'
                              : (status == 'ordered' ? 'Tạo thêm đơn' : 'Lên đơn ngay'),
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        onPressed: isUpdating
                            ? null
                            : () => _handleCreateOrderTap(item),
                      ),
                    ),
                  const SizedBox(height: 6),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (status == 'pending') ...[
                        SizedBox(
                          height: 30,
                          child: OutlinedButton(
                            key: ValueKey('zalo_req_mark_done_btn_$reqId'),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.green.shade700,
                              side: BorderSide(color: Colors.green.shade300),
                              minimumSize: const Size(0, 30),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              padding: const EdgeInsets.symmetric(horizontal: 8),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                            onPressed: isUpdating
                                ? null
                                : () => _updateStatus(reqId, 'ordered'),
                            child: const Text(
                              'Đã xử lý',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        SizedBox(
                          height: 30,
                          child: OutlinedButton(
                            key: ValueKey('zalo_req_ignore_btn_$reqId'),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.grey.shade700,
                              side: BorderSide(color: Colors.grey.shade300),
                              minimumSize: const Size(0, 30),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              padding: const EdgeInsets.symmetric(horizontal: 8),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                            onPressed: isUpdating
                                ? null
                                : () => _updateStatus(reqId, 'ignored'),
                            child: const Text(
                              'Bỏ qua',
                              style: TextStyle(fontSize: 11.5),
                            ),
                          ),
                        ),
                      ] else ...[
                        SizedBox(
                          height: 30,
                          child: OutlinedButton(
                            key: ValueKey('zalo_req_restore_btn_$reqId'),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.orange.shade800,
                              side: BorderSide(color: Colors.orange.shade300),
                              minimumSize: const Size(0, 30),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              padding: const EdgeInsets.symmetric(horizontal: 8),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                            onPressed: isUpdating
                                ? null
                                : () => _updateStatus(reqId, 'pending'),
                            child: const Text(
                              'Đưa về chờ xử lý',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildPaginationBar({
    required int startIdx,
    required int endIdx,
    required int totalPages,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border(top: BorderSide(color: Colors.grey.shade300, width: 1)),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            'Hiển thị $startIdx - $endIdx trên tổng số $_total bản ghi',
            style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
          ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                height: 32,
                child: DropdownButtonHideUnderline(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    decoration: BoxDecoration(
                      border: Border.all(color: Colors.grey.shade300),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: DropdownButton<int>(
                      value: _rowsPerPage,
                      isDense: true,
                      style: const TextStyle(
                        fontSize: 12,
                        color: Colors.black87,
                      ),
                      items: const [5, 10, 20, 50]
                          .map(
                            (n) => DropdownMenuItem<int>(
                              value: n,
                              child: Text('$n dòng/trang'),
                            ),
                          )
                          .toList(),
                      onChanged: (val) {
                        if (val == null || val == _rowsPerPage) return;
                        setState(() => _rowsPerPage = val);
                        _loadRequests(resetPage: true);
                      },
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.first_page, size: 18),
                tooltip: 'Trang đầu',
                onPressed: _currentPage > 1
                    ? () {
                        setState(() => _currentPage = 1);
                        _loadRequests();
                      }
                    : null,
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.chevron_left, size: 18),
                tooltip: 'Trang trước',
                onPressed: _currentPage > 1
                    ? () {
                        setState(() => _currentPage--);
                        _loadRequests();
                      }
                    : null,
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  color: Colors.blue.shade50,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  'Trang $_currentPage / $totalPages',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                    color: Colors.blue.shade800,
                  ),
                ),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.chevron_right, size: 18),
                tooltip: 'Trang sau',
                onPressed: _currentPage < totalPages
                    ? () {
                        setState(() => _currentPage++);
                        _loadRequests();
                      }
                    : null,
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.last_page, size: 18),
                tooltip: 'Trang cuối',
                onPressed: _currentPage < totalPages
                    ? () {
                        setState(() => _currentPage = totalPages);
                        _loadRequests();
                      }
                    : null,
              ),
            ],
          ),
        ],
      ),
    );
  }
}
