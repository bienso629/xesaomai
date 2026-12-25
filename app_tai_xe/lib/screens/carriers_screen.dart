import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../services/admin_service.dart';
import '../services/app_state.dart';
import '../widgets/center_loading_overlay.dart';

/// Màn hình Quản lý Đơn vị vận chuyển (xe thuê ngoài).
/// Mỗi đơn vị vận chuyển có thể liên kết với 1 hoặc nhiều nhóm Zalo OA.
class CarriersScreen extends StatefulWidget {
  final void Function(int filtered, int total)? onCountChanged;
  final VoidCallback? onDataChanged;
  final Future<List<dynamic>> Function()? fetchCarriers;
  final Future<List<dynamic>> Function()? fetchZaloGroups;
  final Future<Map<String, dynamic>> Function()? syncZaloGroups;
  final Future<Map<String, dynamic>> Function({
    int? id,
    required Map<String, dynamic> data,
  })? saveCarrier;
  final Future<Map<String, dynamic>> Function(int id)? deleteCarrier;

  const CarriersScreen({
    super.key,
    this.onCountChanged,
    this.onDataChanged,
    this.fetchCarriers,
    this.fetchZaloGroups,
    this.syncZaloGroups,
    this.saveCarrier,
    this.deleteCarrier,
  });

  /// Điều phối viên, Quản lý và Admin được xem & quản lý danh mục ĐVVC.
  static bool canAccess(AppState state) {
    final u = (state.currentUsername ?? '').trim().toLowerCase();
    return u == 'admin' ||
        state.userRoles.any(
          (r) => const ['admin', 'manager', 'dispatcher'].contains(
            r.toLowerCase(),
          ),
        );
  }

  /// Chỉ Admin và Quản lý được phép xóa Đơn vị vận chuyển.
  static bool canDelete(AppState state) {
    final u = (state.currentUsername ?? '').trim().toLowerCase();
    return u == 'admin' ||
        state.userRoles.any(
          (r) => const ['admin', 'manager'].contains(r.toLowerCase()),
        );
  }

  @override
  State<CarriersScreen> createState() => _CarriersScreenState();
}

class _CarriersScreenState extends State<CarriersScreen> {
  final TextEditingController _searchCtrl = TextEditingController();
  bool _loading = true;
  String _query = '';
  String _statusFilter = 'ALL'; // ALL | ACTIVE | INACTIVE | NO_ZALO
  int _currentPage = 1;
  int _pageSize = 10;
  List<Map<String, dynamic>> _carriers = [];
  List<Map<String, dynamic>> _zaloGroups = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  void _toast(String msg, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        backgroundColor: error ? Colors.red.shade700 : Colors.green.shade700,
        content: Text(msg),
      ),
    );
  }

  Future<void> _load({bool useModal = false}) async {
    Future<void> doFetch() async {
      final results = await Future.wait([
        (widget.fetchCarriers ?? AdminService.fetchCarriers)(),
        (widget.fetchZaloGroups ?? AdminService.fetchCarrierZaloGroups)(),
      ]);
      if (!mounted) return;
      setState(() {
        _carriers = results[0]
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
        _zaloGroups = results[1]
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
        _loading = false;
      });
    }

    if (useModal) {
      await runWithLoadingDialog(
        context,
        doFetch,
        message: 'Đang tải danh sách đơn vị vận chuyển...',
      );
    } else {
      setState(() => _loading = true);
      await doFetch();
    }
  }

  List<Map<String, dynamic>> _zaloGroupsOf(Map<String, dynamic> c) {
    final raw = c['zalo_groups'];
    if (raw is List) {
      return raw
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
    }
    return const [];
  }

  List<Map<String, dynamic>> _filteredCarriers() {
    final q = _query.trim().toLowerCase();
    return _carriers.where((c) {
      final active = c['is_active'] != false;
      final groups = _zaloGroupsOf(c);
      if (_statusFilter == 'ACTIVE' && !active) return false;
      if (_statusFilter == 'INACTIVE' && active) return false;
      if (_statusFilter == 'NO_ZALO' && groups.isNotEmpty) return false;

      if (q.isEmpty) return true;
      final haystack = [
        c['code'],
        c['name'],
        c['contact_person'],
        c['phone'],
        c['email'],
        c['tax_code'],
        ...groups.map((g) => '${g['group_name'] ?? ''} ${g['group_id'] ?? ''}'),
      ].map((v) => (v ?? '').toString().toLowerCase()).join(' ');
      return haystack.contains(q);
    }).toList();
  }

  Future<void> _showForm({Map<String, dynamic>? carrier}) async {
    final saved = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _CarrierFormDialog(
        carrier: carrier,
        availableZaloGroups: _zaloGroups,
        syncZaloGroups:
            widget.syncZaloGroups ?? AdminService.refreshZaloOaChatGroups,
        fetchZaloGroups:
            widget.fetchZaloGroups ?? AdminService.fetchCarrierZaloGroups,
        onZaloGroupsUpdated: (updated) {
          if (mounted) setState(() => _zaloGroups = updated);
        },
        saveCarrier: widget.saveCarrier ?? AdminService.saveCarrier,
        onToast: _toast,
      ),
    );
    if (saved == true && mounted) {
      await _load(useModal: true);
      widget.onDataChanged?.call();
    }
  }

  Future<void> _confirmDelete(Map<String, dynamic> carrier) async {
    final state = context.read<AppState>();
    if (!CarriersScreen.canDelete(state)) {
      _toast(
        'Chỉ Quản trị viên (admin) và Quản lý mới có quyền xóa đơn vị vận chuyển.',
        error: true,
      );
      return;
    }
    final id = carrier['id'] is int
        ? carrier['id'] as int
        : int.tryParse('${carrier['id']}');
    if (id == null) return;
    final name = (carrier['name'] ?? 'N/A').toString();

    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        title: const Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: Colors.red),
            SizedBox(width: 8),
            Text(
              'Xác nhận xóa đơn vị vận chuyển',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
          ],
        ),
        content: Text(
          "Bạn có chắc chắn muốn xóa đơn vị vận chuyển '$name' khỏi danh mục không?\n\nLiên kết nhóm Zalo OA của đơn vị này sẽ bị gỡ. Các đơn hàng cũ vẫn giữ nguyên tên đơn vị.",
          style: const TextStyle(fontSize: 13, height: 1.4),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(false),
            child: const Text('Hủy'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.red.shade700,
              foregroundColor: Colors.white,
              minimumSize: const Size(96, 36),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
            ),
            onPressed: () => Navigator.of(dialogCtx).pop(true),
            child: const Text('Xóa đơn vị'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    final res = await runWithLoadingDialog(
      context,
      () => (widget.deleteCarrier ?? AdminService.deleteCarrier)(id),
      message: 'Đang xóa đơn vị vận chuyển...',
    );
    if (!mounted) return;
    if (res['success'] == true) {
      _toast("Đã xóa đơn vị vận chuyển '$name'");
      await _load(useModal: true);
      widget.onDataChanged?.call();
    } else {
      _toast((res['message'] ?? 'Không xóa được đơn vị vận chuyển').toString(),
          error: true);
    }
  }

  Widget _toolbarButton({
    required IconData icon,
    required String label,
    required Color color,
    bool filled = false,
    VoidCallback? onPressed,
  }) {
    if (filled) {
      return SizedBox(
        height: 36,
        child: ElevatedButton.icon(
          style: ElevatedButton.styleFrom(
            backgroundColor: color,
            foregroundColor: Colors.white,
            elevation: 0,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            minimumSize: const Size(64, 36),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(4),
            ),
          ),
          icon: Icon(icon, size: 16),
          label: Text(
            label,
            style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
          ),
          onPressed: onPressed,
        ),
      );
    }
    return SizedBox(
      height: 36,
      child: OutlinedButton.icon(
        style: OutlinedButton.styleFrom(
          foregroundColor: color,
          side: BorderSide(color: color.withValues(alpha: 0.45)),
          padding: const EdgeInsets.symmetric(horizontal: 12),
          minimumSize: const Size(0, 36),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(4),
          ),
        ),
        icon: Icon(icon, size: 16),
        label: Text(
          label,
          style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
        ),
        onPressed: onPressed,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final canDelete = CarriersScreen.canDelete(state);
    final filtered = _filteredCarriers();
    final totalAll = _carriers.length;
    final totalFiltered = filtered.length;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onCountChanged?.call(totalFiltered, totalAll);
    });

    final totalPages =
        totalFiltered == 0 ? 1 : (totalFiltered + _pageSize - 1) ~/ _pageSize;
    final validPage = _currentPage.clamp(1, totalPages);
    final startIndex = totalFiltered == 0 ? 0 : (validPage - 1) * _pageSize;
    final endIndex = (startIndex + _pageSize).clamp(0, totalFiltered);
    final pageItems =
        totalFiltered == 0 ? <Map<String, dynamic>>[] : filtered.sublist(startIndex, endIndex);

    return Column(
      children: [
        // Thanh công cụ tìm kiếm / lọc / thao tác (chuẩn cao 36px, bo góc 4px)
        Container(
          color: Colors.white,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Row(
            children: [
              Expanded(
                flex: 4,
                child: SizedBox(
                  height: 36,
                  child: TextField(
                    controller: _searchCtrl,
                    style: const TextStyle(fontSize: 12.5),
                    onChanged: (v) {
                      setState(() {
                        _query = v;
                        _currentPage = 1;
                      });
                    },
                    decoration: InputDecoration(
                      isDense: true,
                      hintText:
                          'Tìm mã, tên đơn vị, người liên hệ, SĐT hoặc tên/ID nhóm Zalo OA...',
                      prefixIcon: const Icon(Icons.search, size: 17),
                      prefixIconConstraints: const BoxConstraints(
                        minWidth: 34,
                        minHeight: 36,
                        maxHeight: 36,
                      ),
                      constraints: const BoxConstraints(
                        minHeight: 36,
                        maxHeight: 36,
                      ),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 0,
                      ),
                      suffixIcon: _query.isNotEmpty
                          ? IconButton(
                              icon: const Icon(Icons.clear, size: 15),
                              tooltip: 'Xóa tìm kiếm',
                              onPressed: () {
                                _searchCtrl.clear();
                                setState(() {
                                  _query = '';
                                  _currentPage = 1;
                                });
                              },
                            )
                          : null,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                flex: 2,
                child: SizedBox(
                  height: 36,
                  child: DropdownButtonFormField<String>(
                    initialValue: _statusFilter,
                    isExpanded: true,
                    isDense: true,
                    iconSize: 18,
                    style: const TextStyle(
                      fontSize: 12.5,
                      color: Colors.black87,
                    ),
                    decoration: const InputDecoration(
                      isDense: true,
                      constraints: BoxConstraints(minHeight: 36, maxHeight: 36),
                      prefixIcon: Icon(Icons.filter_alt_outlined, size: 17),
                      prefixIconConstraints: BoxConstraints(
                        minWidth: 34,
                        minHeight: 36,
                        maxHeight: 36,
                      ),
                      contentPadding: EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 0,
                      ),
                    ),
                    items: const [
                      DropdownMenuItem(value: 'ALL', child: Text('Tất cả')),
                      DropdownMenuItem(value: 'ACTIVE', child: Text('Đang hoạt động')),
                      DropdownMenuItem(value: 'INACTIVE', child: Text('Tạm ngưng')),
                      DropdownMenuItem(value: 'NO_ZALO', child: Text('Chưa gắn Zalo OA')),
                    ],
                    onChanged: (val) {
                      if (val != null) {
                        setState(() {
                          _statusFilter = val;
                          _currentPage = 1;
                        });
                      }
                    },
                  ),
                ),
              ),
              const SizedBox(width: 10),
              _toolbarButton(
                icon: Icons.refresh,
                label: 'Làm mới',
                color: Colors.blueGrey.shade700,
                onPressed: _loading ? null : () => _load(useModal: true),
              ),
              const SizedBox(width: 10),
              _toolbarButton(
                icon: Icons.add_business_outlined,
                label: 'Thêm đơn vị',
                color: Colors.blue.shade800,
                filled: true,
                onPressed: () => _showForm(),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        // Bảng dữ liệu
        Expanded(
          child: CenterLoadingOverlay(
            isLoading: _loading,
            message: 'Đang tải danh sách đơn vị vận chuyển...',
            child: _loading
                ? const SizedBox.expand()
                : pageItems.isEmpty
                    ? _buildEmpty()
                    : _buildTable(pageItems, canDelete: canDelete),
          ),
        ),
        // Thanh phân trang đáy chuẩn QUY_TAC_STYLE_APP.md
        _buildPaginationBar(
          startIndex: startIndex,
          endIndex: endIndex,
          totalItems: totalFiltered,
          currentPage: validPage,
          totalPages: totalPages,
        ),
      ],
    );
  }

  Widget _buildEmpty() {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.local_shipping_outlined,
            size: 48,
            color: Colors.grey.shade400,
          ),
          const SizedBox(height: 10),
          Text(
            _query.trim().isNotEmpty || _statusFilter != 'ALL'
                ? 'Không tìm thấy đơn vị vận chuyển phù hợp bộ lọc.'
                : 'Chưa có đơn vị vận chuyển nào.',
            style: TextStyle(fontSize: 13.5, color: Colors.grey.shade600),
          ),
        ],
      ),
    );
  }

  Widget _buildTable(
    List<Map<String, dynamic>> items, {
    required bool canDelete,
  }) {
    return Container(
      color: Colors.grey.shade50,
      width: double.infinity,
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(14),
        child: Container(
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: Colors.grey.shade300),
          ),
          child: LayoutBuilder(
            builder: (context, constraints) => SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: ConstrainedBox(
                constraints: BoxConstraints(minWidth: constraints.maxWidth),
                child: DataTable(
                  headingRowHeight: 42,
                  dataRowMinHeight: 54,
                  dataRowMaxHeight: double.infinity,
                  horizontalMargin: 14,
                  columnSpacing: 16,
                  headingRowColor: WidgetStateProperty.all(Colors.grey.shade100),
                  columns: const [
                    DataColumn(
                      label: Text(
                        'Đơn vị vận chuyển',
                        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5),
                      ),
                    ),
                    DataColumn(
                      label: Text(
                        'Liên hệ',
                        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5),
                      ),
                    ),
                    DataColumn(
                      label: Text(
                        'Nhóm Zalo OA liên kết',
                        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5),
                      ),
                    ),
                    DataColumn(
                      numeric: true,
                      label: Text(
                        'Số đơn',
                        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5),
                      ),
                    ),
                    DataColumn(
                      label: Text(
                        'Trạng thái',
                        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5),
                      ),
                    ),
                    DataColumn(
                      label: Text(
                        'Thao tác',
                        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5),
                      ),
                    ),
                  ],
                  rows: items.map((c) {
                    final active = c['is_active'] != false;
                    final code = (c['code'] ?? '').toString().trim();
                    final name = (c['name'] ?? '').toString().trim();
                    final contactPerson = (c['contact_person'] ?? '').toString().trim();
                    final phone = (c['phone'] ?? '').toString().trim();
                    final email = (c['email'] ?? '').toString().trim();
                    final taxCode = (c['tax_code'] ?? '').toString().trim();
                    final orderCount = (c['order_count'] as num?)?.toInt() ?? 0;
                    final groups = _zaloGroupsOf(c);

                    return DataRow(
                      cells: [
                        DataCell(
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  name,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 13,
                                    color: Color(0xFF0F172A),
                                  ),
                                ),
                                if (code.isNotEmpty || taxCode.isNotEmpty)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 2),
                                    child: Text(
                                      [
                                        if (code.isNotEmpty) 'Mã: $code',
                                        if (taxCode.isNotEmpty) 'MST: $taxCode',
                                      ].join(' | '),
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: Colors.grey.shade600,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                        DataCell(
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (contactPerson.isNotEmpty)
                                  Text(
                                    contactPerson,
                                    style: const TextStyle(fontSize: 12.5),
                                  ),
                                if (phone.isNotEmpty)
                                  Text(
                                    phone,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: Colors.blue.shade800,
                                    ),
                                  ),
                                if (email.isNotEmpty)
                                  Text(
                                    email,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: Colors.grey.shade600,
                                    ),
                                  ),
                                if (contactPerson.isEmpty &&
                                    phone.isEmpty &&
                                    email.isEmpty)
                                  Text(
                                    'Chưa cập nhật',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: Colors.grey.shade400,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                        DataCell(
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 360),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 8),
                              child: groups.isEmpty
                                  ? Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 3,
                                      ),
                                      decoration: BoxDecoration(
                                        color: Colors.orange.shade50,
                                        borderRadius: BorderRadius.circular(4),
                                        border: Border.all(
                                          color: Colors.orange.shade200,
                                        ),
                                      ),
                                      child: Text(
                                        'Chưa gắn nhóm Zalo OA',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: Colors.orange.shade900,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    )
                                  : Wrap(
                                      spacing: 6,
                                      runSpacing: 6,
                                      children: groups.map((g) {
                                        final gid = (g['group_id'] ?? '').toString();
                                        final gname = (g['group_name'] ?? gid).toString();
                                        return Tooltip(
                                          message: 'Group ID: $gid',
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 8,
                                              vertical: 3,
                                            ),
                                            decoration: BoxDecoration(
                                              color: const Color(0xFFEBF5FF),
                                              borderRadius: BorderRadius.circular(4),
                                              border: Border.all(
                                                color: const Color(0xFF93C5FD),
                                              ),
                                            ),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                const Icon(
                                                  Icons.forum_outlined,
                                                  size: 12.5,
                                                  color: Color(0xFF0068FF),
                                                ),
                                                const SizedBox(width: 4),
                                                Text(
                                                  gname,
                                                  style: const TextStyle(
                                                    fontSize: 11.5,
                                                    color: Color(0xFF1E3A8A),
                                                    fontWeight: FontWeight.w600,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        );
                                      }).toList(),
                                    ),
                            ),
                          ),
                        ),
                        DataCell(
                          Text(
                            '$orderCount',
                            style: const TextStyle(
                              fontWeight: FontWeight.w600,
                              fontSize: 12.5,
                            ),
                          ),
                        ),
                        DataCell(
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: active
                                  ? Colors.green.shade50
                                  : Colors.grey.shade200,
                              borderRadius: BorderRadius.circular(4),
                              border: Border.all(
                                color: active
                                    ? Colors.green.shade300
                                    : Colors.grey.shade400,
                              ),
                            ),
                            child: Text(
                              active ? 'Hoạt động' : 'Tạm ngưng',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: active
                                    ? Colors.green.shade800
                                    : Colors.grey.shade700,
                              ),
                            ),
                          ),
                        ),
                        DataCell(
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              OutlinedButton.icon(
                                key: ValueKey('carrier_edit_${c['id']}'),
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: Colors.blue.shade800,
                                  side: BorderSide(color: Colors.blue.shade300),
                                  padding: const EdgeInsets.symmetric(horizontal: 8),
                                  minimumSize: const Size(0, 32),
                                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                ),
                                icon: const Icon(Icons.edit, size: 13),
                                label: const Text(
                                  'Sửa',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                onPressed: () => _showForm(carrier: c),
                              ),
                              if (canDelete) ...[
                                const SizedBox(width: 6),
                                OutlinedButton.icon(
                                  key: ValueKey('carrier_delete_${c['id']}'),
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: Colors.red.shade700,
                                    side: BorderSide(color: Colors.red.shade300),
                                    padding: const EdgeInsets.symmetric(horizontal: 8),
                                    minimumSize: const Size(0, 32),
                                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                  ),
                                  icon: const Icon(Icons.delete_outline, size: 13),
                                  label: const Text(
                                    'Xóa',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  onPressed: () => _confirmDelete(c),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    );
                  }).toList(),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPaginationBar({
    required int startIndex,
    required int endIndex,
    required int totalItems,
    required int currentPage,
    required int totalPages,
  }) {
    final displayStart = totalItems == 0 ? 0 : startIndex + 1;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border(top: BorderSide(color: Colors.grey.shade300, width: 1)),
      ),
      child: Row(
        children: [
          Text(
            'Hiển thị $displayStart - $endIndex trên tổng số $totalItems bản ghi',
            style: TextStyle(fontSize: 12.5, color: Colors.grey.shade700),
          ),
          const Spacer(),
          const Text('Số dòng:', style: TextStyle(fontSize: 12)),
          const SizedBox(width: 8),
          SizedBox(
            height: 32,
            width: 72,
            child: DropdownButtonFormField<int>(
              initialValue: _pageSize,
              isDense: true,
              decoration: const InputDecoration(
                isDense: true,
                contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              ),
              items: const [5, 10, 20, 50]
                  .map(
                    (n) => DropdownMenuItem<int>(
                      value: n,
                      child: Text('$n', style: const TextStyle(fontSize: 12)),
                    ),
                  )
                  .toList(),
              onChanged: (val) {
                if (val != null) {
                  setState(() {
                    _pageSize = val;
                    _currentPage = 1;
                  });
                }
              },
            ),
          ),
          const SizedBox(width: 12),
          IconButton(
            icon: const Icon(Icons.first_page, size: 18),
            onPressed: currentPage > 1
                ? () => setState(() => _currentPage = 1)
                : null,
          ),
          IconButton(
            icon: const Icon(Icons.chevron_left, size: 18),
            onPressed: currentPage > 1
                ? () => setState(() => _currentPage = currentPage - 1)
                : null,
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: Colors.blue.shade50,
              borderRadius: BorderRadius.circular(4),
            ),
            child: Text(
              'Trang $currentPage / $totalPages',
              style: TextStyle(
                color: Colors.blue.shade800,
                fontWeight: FontWeight.bold,
                fontSize: 12,
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.chevron_right, size: 18),
            onPressed: currentPage < totalPages
                ? () => setState(() => _currentPage = currentPage + 1)
                : null,
          ),
          IconButton(
            icon: const Icon(Icons.last_page, size: 18),
            onPressed: currentPage < totalPages
                ? () => setState(() => _currentPage = totalPages)
                : null,
          ),
        ],
      ),
    );
  }
}

class _CarrierFormDialog extends StatefulWidget {
  final Map<String, dynamic>? carrier;
  final List<Map<String, dynamic>> availableZaloGroups;
  final Future<Map<String, dynamic>> Function() syncZaloGroups;
  final Future<List<dynamic>> Function() fetchZaloGroups;
  final ValueChanged<List<Map<String, dynamic>>> onZaloGroupsUpdated;
  final Future<Map<String, dynamic>> Function({
    int? id,
    required Map<String, dynamic> data,
  }) saveCarrier;
  final void Function(String msg, {bool error}) onToast;

  const _CarrierFormDialog({
    this.carrier,
    required this.availableZaloGroups,
    required this.syncZaloGroups,
    required this.fetchZaloGroups,
    required this.onZaloGroupsUpdated,
    required this.saveCarrier,
    required this.onToast,
  });

  @override
  State<_CarrierFormDialog> createState() => _CarrierFormDialogState();
}

class _CarrierFormDialogState extends State<_CarrierFormDialog> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _codeCtrl;
  late final TextEditingController _nameCtrl;
  late final TextEditingController _contactCtrl;
  late final TextEditingController _phoneCtrl;
  late final TextEditingController _emailCtrl;
  late final TextEditingController _taxCtrl;
  late final TextEditingController _addressCtrl;
  late final TextEditingController _noteCtrl;
  final TextEditingController _groupSearchCtrl = TextEditingController();

  late bool _isActive;
  late List<Map<String, dynamic>> _availableGroups;
  final Map<String, String> _selectedGroups = {}; // group_id -> group_name
  String _groupQuery = '';
  bool _saving = false;
  bool _syncingGroups = false;

  bool get _isEdit => widget.carrier != null;

  String _v(String key) => (widget.carrier?[key] ?? '').toString().trim();

  @override
  void initState() {
    super.initState();
    _codeCtrl = TextEditingController(text: _isEdit ? _v('code') : '');
    _nameCtrl = TextEditingController(text: _isEdit ? _v('name') : '');
    _contactCtrl = TextEditingController(text: _isEdit ? _v('contact_person') : '');
    _phoneCtrl = TextEditingController(text: _isEdit ? _v('phone') : '');
    _emailCtrl = TextEditingController(text: _isEdit ? _v('email') : '');
    _taxCtrl = TextEditingController(text: _isEdit ? _v('tax_code') : '');
    _addressCtrl = TextEditingController(text: _isEdit ? _v('address') : '');
    _noteCtrl = TextEditingController(text: _isEdit ? _v('note') : '');
    _isActive = !_isEdit || widget.carrier!['is_active'] != false;
    _availableGroups = widget.availableZaloGroups
        .map((e) => Map<String, dynamic>.from(e))
        .toList();

    final rawGroups = widget.carrier?['zalo_groups'];
    if (rawGroups is List) {
      for (final g in rawGroups) {
        if (g is Map) {
          final gid = (g['group_id'] ?? '').toString().trim();
          final gname = (g['group_name'] ?? gid).toString().trim();
          if (gid.isNotEmpty) {
            _selectedGroups[gid] = gname.isNotEmpty ? gname : gid;
          }
        }
      }
    }
  }

  @override
  void dispose() {
    for (final c in [
      _codeCtrl,
      _nameCtrl,
      _contactCtrl,
      _phoneCtrl,
      _emailCtrl,
      _taxCtrl,
      _addressCtrl,
      _noteCtrl,
      _groupSearchCtrl,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _syncZaloGroupsFromOa() async {
    if (_saving || _syncingGroups) return;
    setState(() => _syncingGroups = true);
    try {
      final result = await runWithLoadingDialog<(Map<String, dynamic>, List<dynamic>?)>(
        context,
        () async {
          final syncRes = await widget.syncZaloGroups();
          final ok = syncRes['ok'] == true || syncRes['success'] == true;
          if (!ok) {
            return (syncRes, null);
          }
          final freshGroups = await widget.fetchZaloGroups();
          return (syncRes, freshGroups);
        },
        message: 'Đang đồng bộ danh sách nhóm Zalo OA...',
      );
      if (!mounted) return;
      final syncRes = result.$1;
      final freshRaw = result.$2;
      if (freshRaw != null) {
        final fresh = freshRaw
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
        setState(() {
          _availableGroups = fresh;
          final liveMap = <String, String>{
            for (final g in fresh)
              if ((g['group_id'] ?? '').toString().trim().isNotEmpty)
                (g['group_id'] ?? '').toString().trim():
                    (g['name'] ?? g['group_id'] ?? '').toString().trim(),
          };
          for (final gid in _selectedGroups.keys.toList()) {
            if (liveMap.containsKey(gid) && liveMap[gid]!.isNotEmpty) {
              _selectedGroups[gid] = liveMap[gid]!;
            }
          }
        });
        widget.onZaloGroupsUpdated(fresh);
        widget.onToast('Đã đồng bộ ${fresh.length} nhóm Zalo OA');
      } else {
        widget.onToast(
          (syncRes['message'] ?? 'Không đồng bộ được danh sách nhóm Zalo OA')
              .toString(),
          error: true,
        );
      }
    } catch (e) {
      if (!mounted) return;
      widget.onToast('Lỗi đồng bộ nhóm Zalo OA: $e', error: true);
    } finally {
      if (mounted) setState(() => _syncingGroups = false);
    }
  }

  Future<void> _submit() async {
    if (_saving) return;
    if (!_formKey.currentState!.validate()) return;
    setState(() => _saving = true);

    final id = _isEdit
        ? (widget.carrier!['id'] is int
            ? widget.carrier!['id'] as int
            : int.tryParse('${widget.carrier!['id']}'))
        : null;
    final payload = <String, dynamic>{
      'code': _codeCtrl.text.trim(),
      'name': _nameCtrl.text.trim(),
      'contact_person': _contactCtrl.text.trim(),
      'phone': _phoneCtrl.text.trim(),
      'email': _emailCtrl.text.trim(),
      'tax_code': _taxCtrl.text.trim(),
      'address': _addressCtrl.text.trim(),
      'note': _noteCtrl.text.trim(),
      'is_active': _isActive,
      'zalo_groups': _selectedGroups.entries
          .map((e) => {'group_id': e.key, 'group_name': e.value})
          .toList(),
    };

    try {
      final res = await runWithLoadingDialog(
        context,
        () => widget.saveCarrier(id: id, data: payload),
        message: _isEdit
            ? 'Đang lưu thay đổi đơn vị vận chuyển...'
            : 'Đang thêm đơn vị vận chuyển...',
      );
      if (!mounted) return;
      if (res['success'] == true) {
        Navigator.of(context).pop(true);
        widget.onToast(
          _isEdit
              ? 'Đã cập nhật đơn vị vận chuyển'
              : 'Đã thêm đơn vị vận chuyển mới',
        );
      } else {
        setState(() => _saving = false);
        widget.onToast(
          (res['message'] ?? 'Không lưu được đơn vị vận chuyển').toString(),
          error: true,
        );
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      widget.onToast('Lỗi: $e', error: true);
    }
  }

  List<Map<String, dynamic>> _filteredAvailableGroups() {
    final q = _groupQuery.trim().toLowerCase();
    return _availableGroups.where((g) {
      if (q.isEmpty) return true;
      final gid = (g['group_id'] ?? '').toString().toLowerCase();
      final name = (g['name'] ?? '').toString().toLowerCase();
      return gid.contains(q) || name.contains(q);
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    final available = _filteredAvailableGroups();
    return PopScope(
      canPop: !_saving,
      child: AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        title: Row(
          children: [
            Icon(
              Icons.local_shipping_outlined,
              color: Colors.blue.shade800,
              size: 20,
            ),
            const SizedBox(width: 8),
            Text(
              _isEdit
                  ? 'Sửa đơn vị vận chuyển: ${_v('name')}'
                  : 'Thêm đơn vị vận chuyển mới',
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
          ],
        ),
        content: SizedBox(
          width: 680,
          child: SingleChildScrollView(
            child: Form(
              key: _formKey,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        flex: 1,
                        child: TextFormField(
                          controller: _codeCtrl,
                          decoration: const InputDecoration(
                            labelText: 'Mã đơn vị',
                            prefixIcon: Icon(Icons.tag, size: 17),
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        flex: 2,
                        child: TextFormField(
                          controller: _nameCtrl,
                          decoration: const InputDecoration(
                            labelText: 'Tên đơn vị vận chuyển *',
                            prefixIcon: Icon(Icons.business_outlined, size: 17),
                          ),
                          validator: (v) => (v == null || v.trim().isEmpty)
                              ? 'Vui lòng nhập tên đơn vị vận chuyển'
                              : null,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: TextFormField(
                          controller: _contactCtrl,
                          decoration: const InputDecoration(
                            labelText: 'Người liên hệ',
                            prefixIcon: Icon(Icons.person_outline, size: 17),
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: TextFormField(
                          controller: _phoneCtrl,
                          decoration: const InputDecoration(
                            labelText: 'Số điện thoại',
                            prefixIcon: Icon(Icons.phone_outlined, size: 17),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: TextFormField(
                          controller: _emailCtrl,
                          decoration: const InputDecoration(
                            labelText: 'Email',
                            prefixIcon: Icon(Icons.email_outlined, size: 17),
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: TextFormField(
                          controller: _taxCtrl,
                          decoration: const InputDecoration(
                            labelText: 'Mã số thuế',
                            prefixIcon: Icon(Icons.receipt_long_outlined, size: 17),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  TextFormField(
                    controller: _addressCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Địa chỉ',
                      prefixIcon: Icon(Icons.location_on_outlined, size: 17),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextFormField(
                    controller: _noteCtrl,
                    maxLines: 2,
                    decoration: const InputDecoration(
                      labelText: 'Ghi chú',
                      prefixIcon: Icon(Icons.notes_outlined, size: 17),
                    ),
                  ),
                  const SizedBox(height: 6),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    hoverColor: Colors.transparent,
                    activeThumbColor: Colors.green.shade600,
                    title: const Text(
                      'Đang hoạt động',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                    ),
                    value: _isActive,
                    onChanged: _saving
                        ? null
                        : (v) => setState(() => _isActive = v),
                  ),
                  const Divider(height: 18),
                  // Khu vực liên kết 1 hoặc nhiều nhóm Zalo OA (chỉ chọn từ danh sách đã đồng bộ)
                  Row(
                    children: [
                      const Icon(
                        Icons.forum_outlined,
                        size: 17,
                        color: Color(0xFF0068FF),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          'Nhóm Zalo OA liên kết (${_selectedGroups.length})',
                          style: const TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.bold,
                            color: Color(0xFF0F172A),
                          ),
                        ),
                      ),
                      SizedBox(
                        height: 32,
                        child: OutlinedButton.icon(
                          key: const ValueKey('carrier_sync_zalo_groups_button'),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: const Color(0xFF0068FF),
                            side: const BorderSide(color: Color(0xFF93C5FD)),
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            minimumSize: const Size(0, 32),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          icon: const Icon(Icons.sync, size: 15),
                          label: const Text(
                            'Đồng bộ nhóm Zalo OA',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          onPressed: (_saving || _syncingGroups)
                              ? null
                              : _syncZaloGroupsFromOa,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  if (_selectedGroups.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: _selectedGroups.entries.map((e) {
                          return Chip(
                            backgroundColor: const Color(0xFFEBF5FF),
                            side: const BorderSide(color: Color(0xFF93C5FD)),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(4),
                            ),
                            label: Text(
                              '${e.value} (${e.key})',
                              style: const TextStyle(
                                fontSize: 11.5,
                                color: Color(0xFF1E3A8A),
                              ),
                            ),
                            deleteIcon: const Icon(Icons.close, size: 15),
                            onDeleted: _saving
                                ? null
                                : () => setState(
                                      () => _selectedGroups.remove(e.key),
                                    ),
                          );
                        }).toList(),
                      ),
                    ),
                  SizedBox(
                    height: 36,
                    child: TextField(
                      controller: _groupSearchCtrl,
                      style: const TextStyle(fontSize: 12.5),
                      onChanged: (v) => setState(() => _groupQuery = v),
                      decoration: const InputDecoration(
                        isDense: true,
                        hintText: 'Tìm nhanh nhóm Zalo OA theo tên hoặc Group ID...',
                        prefixIcon: Icon(Icons.search, size: 16),
                        prefixIconConstraints: BoxConstraints(
                          minWidth: 34,
                          minHeight: 36,
                          maxHeight: 36,
                        ),
                        constraints: BoxConstraints(minHeight: 36, maxHeight: 36),
                        contentPadding: EdgeInsets.symmetric(horizontal: 10),
                      ),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Container(
                    height: 185,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: Colors.grey.shade300),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Material(
                      color: Colors.grey.shade50,
                      child: available.isEmpty
                          ? Center(
                              child: Text(
                                'Không có nhóm Zalo OA phù hợp. Bấm "Đồng bộ nhóm Zalo OA" để tải về từ Zalo OA.',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: Colors.grey.shade600,
                                ),
                              ),
                            )
                          : ListView.builder(
                              itemCount: available.length,
                              itemBuilder: (_, idx) {
                                final g = available[idx];
                                final gid = (g['group_id'] ?? '').toString().trim();
                                final gname = (g['name'] ?? gid).toString().trim();
                                final memberCnt = g['member_count'];
                                final checked = _selectedGroups.containsKey(gid);
                                return CheckboxListTile(
                                  dense: true,
                                  hoverColor: Colors.transparent,
                                  controlAffinity: ListTileControlAffinity.leading,
                                  activeColor: Colors.blue.shade800,
                                  value: checked,
                                  title: Text(
                                    gname,
                                    style: const TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  subtitle: Text(
                                    memberCnt != null
                                        ? 'ID: $gid | $memberCnt thành viên'
                                        : 'ID: $gid',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: Colors.grey.shade600,
                                    ),
                                  ),
                                  onChanged: _saving
                                      ? null
                                      : (val) {
                                          setState(() {
                                            if (val == true) {
                                              _selectedGroups[gid] =
                                                  gname.isNotEmpty ? gname : gid;
                                            } else {
                                              _selectedGroups.remove(gid);
                                            }
                                          });
                                        },
                                );
                              },
                            ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: _saving ? null : () => Navigator.of(context).pop(false),
            child: const Text('Hủy'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.blue.shade800,
              foregroundColor: Colors.white,
              minimumSize: const Size(110, 36),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
            ),
            onPressed: _saving ? null : _submit,
            child: Text(_isEdit ? 'Lưu thay đổi' : 'Thêm đơn vị'),
          ),
        ],
      ),
    );
  }
}
