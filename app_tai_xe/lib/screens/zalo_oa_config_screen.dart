import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/admin_service.dart';
import '../services/app_state.dart';
import '../widgets/zalo_oa_group_chat_dialog.dart';

/// Màn hình Cấu hình Kết nối Zalo OA trong nhóm menu "Cấu hình".
/// Chỉ Quản trị viên (admin), Quản lý (manager) và Điều phối viên (dispatcher)
/// mới được truy cập và bật/tắt tính năng kết nối với Zalo OA.
class ZaloOaConfigScreen extends StatefulWidget {
  final Future<Map<String, dynamic>> Function()? fetchStatus;
  final Future<Map<String, dynamic>> Function({required bool enabled})?
      updateConfig;
  final Future<Map<String, dynamic>> Function()? refreshGroups;
  final Future<Map<String, dynamic>> Function()? requestAuthorizeUrl;
  final ZaloChatGroupsFetcher? fetchChatGroups;
  final ZaloGroupMessagesFetcher? fetchGroupMessages;
  final ZaloGroupHistorySyncer? syncGroupMessages;
  final ZaloAllGroupsHistorySyncer? syncAllGroupMessages;
  final Duration? chatAutoPollInterval;

  const ZaloOaConfigScreen({
    super.key,
    this.fetchStatus,
    this.updateConfig,
    this.refreshGroups,
    this.requestAuthorizeUrl,
    this.fetchChatGroups,
    this.fetchGroupMessages,
    this.syncGroupMessages,
    this.syncAllGroupMessages,
    this.chatAutoPollInterval = const Duration(seconds: 5),
  });

  /// Kiểm tra quyền truy cập: chỉ Admin, Quản lý (manager) và Điều phối (dispatcher).
  static bool canAccess(AppState state) {
    final username = (state.currentUsername ?? '').trim().toLowerCase();
    if (username == 'admin') return true;
    return state.userRoles.any(
      (r) => const ['admin', 'manager', 'dispatcher'].contains(r.toLowerCase()),
    );
  }

  @override
  State<ZaloOaConfigScreen> createState() => _ZaloOaConfigScreenState();
}

class _ZaloOaConfigScreenState extends State<ZaloOaConfigScreen> {
  static const Color _zaloBlue = Color(0xFF0068FF);

  bool _loading = true;
  bool _saving = false;
  bool _syncBusy = false;
  String _progressText = '';
  String? _loadError;

  bool _enabled = false;
  bool _configured = false;
  bool _connected = false;
  String _oaId = '';
  String _oaName = '';
  String _authorizedBy = '';
  String _enabledUpdatedBy = '';
  String _enabledUpdatedAt = '';
  int _groupCount = 0;
  int _totalGroupMessages = 0;
  int _linkedCustomerCount = 0;

  Timer? _authTimer;
  int _authPolls = 0;

  Future<Map<String, dynamic>> _callFetchStatus() =>
      (widget.fetchStatus ?? AdminService.fetchZaloOaStatus)();

  Future<Map<String, dynamic>> _callUpdateConfig({required bool enabled}) =>
      (widget.updateConfig ?? AdminService.updateZaloOaConfig)(
        enabled: enabled,
      );

  Future<Map<String, dynamic>> _callRefreshGroups() =>
      (widget.refreshGroups ?? AdminService.refreshZaloOaChatGroups)();

  Future<Map<String, dynamic>> _callRequestAuthorizeUrl() =>
      (widget.requestAuthorizeUrl ?? AdminService.requestZaloOaAuthorizeUrl)();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final state = context.read<AppState>();
      if (ZaloOaConfigScreen.canAccess(state)) {
        _loadStatus();
      } else {
        setState(() => _loading = false);
      }
    });
  }

  @override
  void dispose() {
    _authTimer?.cancel();
    super.dispose();
  }

  void _applyStatusData(Map<String, dynamic> data) {
    _enabled = data['enabled'] == true;
    _configured = data['configured'] == true;
    _connected = data['connected'] == true;
    _oaId = (data['oa_id'] ?? '').toString().trim();
    _authorizedBy = (data['authorized_by'] ?? '').toString().trim();
    _enabledUpdatedBy = (data['enabled_updated_by'] ?? '').toString().trim();
    _enabledUpdatedAt = (data['enabled_updated_at'] ?? '').toString().trim();
    _groupCount = (data['group_count'] as num?)?.toInt() ?? _groupCount;
    _totalGroupMessages =
        (data['total_group_messages'] as num?)?.toInt() ?? _totalGroupMessages;
    _linkedCustomerCount =
        (data['linked_customer_count'] as num?)?.toInt() ??
        _linkedCustomerCount;
  }

  Future<void> _loadStatus() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    final res = await _callFetchStatus();
    if (!mounted) return;
    if (res['ok'] == true && res['data'] is Map) {
      setState(() {
        _applyStatusData(Map<String, dynamic>.from(res['data'] as Map));
        _loading = false;
      });
    } else {
      setState(() {
        _loading = false;
        _loadError = (res['message'] ?? 'Không tải được trạng thái Zalo OA')
            .toString();
      });
    }
  }

  Future<void> _onToggleEnabled(bool nextValue) async {
    if (_saving || _syncBusy) return;
    if (!nextValue) {
      _authTimer?.cancel();
      _authTimer = null;
    }
    setState(() {
      _saving = true;
      _loadError = null;
      _progressText = nextValue
          ? 'Đang bật tính năng kết nối Zalo OA...'
          : 'Đang tắt tính năng kết nối Zalo OA...';
    });

    final res = await _callUpdateConfig(enabled: nextValue);
    if (!mounted) return;

    if (res['ok'] != true || res['data'] is! Map) {
      setState(() {
        _saving = false;
        _progressText = '';
      });
      final msg = (res['message'] ?? '').toString();
      _toast(
        msg.isNotEmpty ? msg : 'Không cập nhật được cấu hình Zalo OA',
        error: true,
      );
      return;
    }

    setState(() {
      _applyStatusData(Map<String, dynamic>.from(res['data'] as Map));
      _saving = false;
      _progressText = '';
    });

    if (!nextValue) {
      _toast('Đã tắt tính năng kết nối Zalo OA');
      return;
    }

    if (!_configured) {
      _toast(
        'Đã bật cấu hình Zalo OA, nhưng máy chủ chưa cấu hình ZALO_APP_ID / ZALO_APP_SECRET',
        error: true,
      );
      return;
    }

    await _syncGroups(allowAuthorize: true);
  }

  Future<void> _syncGroups({required bool allowAuthorize}) async {
    if (!_enabled || _syncBusy) return;
    setState(() {
      _syncBusy = true;
      _progressText = 'Đang kết nối Zalo OA và đồng bộ danh sách nhóm...';
    });

    final res = await _callRefreshGroups();
    if (!mounted) return;

    if (res['ok'] == true && res['data'] is Map) {
      final data = Map<String, dynamic>.from(res['data'] as Map);
      final stats = (data['stats'] as Map?) ?? {};
      final groupCount = (stats['groups'] as num?)?.toInt() ?? 0;
      final linked = (stats['linked_customers'] as num?)?.toInt() ?? 0;
      final oaName = (data['oa_name'] ?? '').toString().trim();
      final oaId = (data['oa_id'] ?? '').toString().trim();
      setState(() {
        _connected = true;
        _groupCount = groupCount;
        _linkedCustomerCount = linked;
        if (oaName.isNotEmpty) _oaName = oaName;
        if (oaId.isNotEmpty) _oaId = oaId;
      });
      _stopSync(
        'Đã kết nối Zalo OA và đồng bộ $groupCount nhóm'
        '${oaName.isNotEmpty ? ' từ "$oaName"' : ''}'
        ' - $linked khách hàng đang gắn nhóm',
      );
      return;
    }

    if (res['status'] == 409 && allowAuthorize) {
      await _promptAndAuthorize();
      return;
    }

    final msg = (res['message'] ?? '').toString();
    _stopSync(
      msg.isNotEmpty ? msg : 'Không lấy được danh sách nhóm Zalo OA',
      error: true,
    );
  }

  Future<void> _promptAndAuthorize() async {
    final agree = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        title: const Text('Kết nối Zalo OA', style: TextStyle(fontSize: 17)),
        content: const Text(
          'Phần mềm chưa được cấp quyền kết nối với Zalo OA.\n\n'
          'Ứng dụng sẽ mở trang Zalo để quản trị viên Zalo OA bấm "Cho phép". '
          'Sau khi cấp quyền xong, quay lại đây, ứng dụng sẽ tự đồng bộ danh sách nhóm Zalo OA.',
          style: TextStyle(fontSize: 13.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Để sau'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: _zaloBlue,
              foregroundColor: Colors.white,
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
            ),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Mở Zalo để cấp quyền'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (agree != true) {
      _stopSync(
        'Đã bật tính năng Zalo OA. Bạn có thể bấm "Đồng bộ danh sách nhóm Zalo OA" để cấp quyền sau.',
      );
      return;
    }

    final res = await _callRequestAuthorizeUrl();
    if (!mounted) return;
    final url = res['ok'] == true && res['data'] is Map
        ? (res['data']['authorize_url'] ?? '').toString()
        : '';
    if (url.isEmpty) {
      _stopSync(
        res['ok'] == true
            ? 'Máy chủ không trả về liên kết cấp quyền'
            : (res['message'] ?? 'Không lấy được liên kết cấp quyền')
                .toString(),
        error: true,
      );
      return;
    }

    bool opened = false;
    try {
      opened = await launchUrl(
        Uri.parse(url),
        mode: LaunchMode.externalApplication,
      );
    } catch (_) {}
    if (!mounted) return;
    if (!opened) {
      _stopSync(
        'Không mở được trình duyệt để cấp quyền Zalo OA',
        error: true,
      );
      return;
    }

    setState(() => _progressText = 'Đang chờ cấp quyền trên Zalo...');
    _authTimer?.cancel();
    _authPolls = 0;
    _authTimer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => _pollAuthorizeStatus(),
    );
  }

  Future<void> _pollAuthorizeStatus() async {
    _authPolls++;
    final st = await _callFetchStatus();
    if (!mounted || _authTimer == null) return;
    final data = st['ok'] == true && st['data'] is Map
        ? Map<String, dynamic>.from(st['data'] as Map)
        : null;
    final connected = data != null && data['connected'] == true;
    if (connected) {
      _authTimer?.cancel();
      _authTimer = null;
      setState(() {
        _applyStatusData(data);
        _syncBusy = false;
        _progressText = '';
      });
      await _syncGroups(allowAuthorize: false);
    } else if (_authPolls >= 150) {
      _stopSync(
        'Hết thời gian chờ cấp quyền Zalo OA. Hãy bấm "Đồng bộ danh sách nhóm Zalo OA" để thử lại.',
        error: true,
      );
    }
  }

  void _stopSync(String message, {bool error = false}) {
    _authTimer?.cancel();
    _authTimer = null;
    if (!mounted) return;
    setState(() {
      _syncBusy = false;
      _progressText = '';
    });
    if (message.isNotEmpty) _toast(message, error: error);
  }

  void _openSavedGroupsChatDialog() {
    ZaloOaGroupChatDialog.show(
      context,
      fetchChatGroups: widget.fetchChatGroups,
      fetchGroupMessages: widget.fetchGroupMessages,
      syncGroupMessages: widget.syncGroupMessages,
      syncAllGroupMessages: widget.syncAllGroupMessages,
      autoPollInterval: widget.chatAutoPollInterval,
    );
  }

  void _toast(String msg, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg),
        backgroundColor: error ? Colors.red.shade700 : Colors.green.shade700,
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  String _formatUpdatedAt(String raw) {
    if (raw.isEmpty) return '--';
    final parsed = DateTime.tryParse(raw)?.toLocal();
    if (parsed == null) return raw;
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(parsed.hour)}:${two(parsed.minute)} '
        '${two(parsed.day)}/${two(parsed.month)}/${parsed.year}';
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    if (!ZaloOaConfigScreen.canAccess(state)) {
      return Center(
        child: Container(
          constraints: const BoxConstraints(maxWidth: 480),
          margin: const EdgeInsets.all(24),
          padding: const EdgeInsets.all(24),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: Colors.red.shade200, width: 1),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.gpp_bad_outlined,
                size: 48,
                color: Colors.red.shade700,
              ),
              const SizedBox(height: 16),
              const Text(
                'Từ Chối Quyền Truy Cập',
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                  color: Colors.red,
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                'Màn hình Cấu hình Zalo OA chỉ dành cho Quản trị viên (Admin), Quản lý (Manager) và Điều phối viên (Dispatcher).',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13,
                  color: Colors.black87,
                  height: 1.4,
                ),
              ),
            ],
          ),
        ),
      );
    }

    final bool busy = _loading || _saving || _syncBusy;

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        // Thẻ giới thiệu phân hệ Zalo OA
        Card(
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(4),
            side: BorderSide(color: _zaloBlue.withValues(alpha: 0.35), width: 1),
          ),
          color: _zaloBlue.withValues(alpha: 0.05),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(
                  Icons.forum_outlined,
                  color: _zaloBlue,
                  size: 28,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Cấu Hình Kết Nối Zalo OA',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.bold,
                          color: Color(0xFF0047B3),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        'Bật hoặc tắt tính năng kết nối giữa phần mềm với Zalo Official Account (Zalo OA) để đồng bộ danh sách nhóm Zalo OA gắn với khách hàng. Chỉ Admin, Quản lý và Điều phối viên được phép cấu hình.',
                        style: TextStyle(
                          fontSize: 13,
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
        ),
        const SizedBox(height: 16),

        if (_loadError != null) ...[
          Container(
            margin: const EdgeInsets.only(bottom: 16),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: Colors.red.shade50,
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: Colors.red.shade200),
            ),
            child: Row(
              children: [
                Icon(Icons.error_outline, color: Colors.red.shade700, size: 18),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _loadError!,
                    style: TextStyle(fontSize: 12.5, color: Colors.red.shade800),
                  ),
                ),
                TextButton(
                  onPressed: _loadStatus,
                  child: const Text('Thử lại'),
                ),
              ],
            ),
          ),
        ],

        // Khối công tắc bật/tắt kết nối Zalo OA
        Card(
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(4),
            side: BorderSide(color: Colors.grey.shade300, width: 1),
          ),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.toggle_on_outlined,
                          size: 20,
                          color: Colors.blueGrey.shade800,
                        ),
                        const SizedBox(width: 8),
                        const Text(
                          'Trạng Thái Kết Nối Zalo OA',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: _enabled
                            ? Colors.green.shade50
                            : Colors.grey.shade100,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(
                          color: _enabled
                              ? Colors.green.shade300
                              : Colors.grey.shade300,
                        ),
                      ),
                      child: Text(
                        _enabled
                            ? (_connected
                                ? 'Đang bật - Đã kết nối'
                                : 'Đang bật - Chưa cấp quyền')
                            : 'Đang tắt',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.bold,
                          color: _enabled
                              ? Colors.green.shade800
                              : Colors.grey.shade700,
                        ),
                      ),
                    ),
                  ],
                ),
                const Divider(height: 24),
                SwitchListTile(
                  key: const ValueKey('zalo_oa_connection_switch'),
                  contentPadding: EdgeInsets.zero,
                  hoverColor: Colors.transparent,
                  activeThumbColor: _zaloBlue,
                  title: const Text(
                    'Kích hoạt kết nối với Zalo OA',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  subtitle: const Text(
                    'Bật để kết nối Zalo OA và đồng bộ danh sách nhóm Zalo OA về phần mềm. Khi đang tắt, hệ thống sẽ ngắt kết nối và không thể gửi tin nhắn lên nhóm Zalo OA.',
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  value: _enabled,
                  onChanged: busy ? null : _onToggleEnabled,
                ),

                if (_loading || _progressText.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.blue.shade50,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: Colors.blue.shade200),
                    ),
                    child: Row(
                      children: [
                        const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: _zaloBlue,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            _progressText.isNotEmpty
                                ? _progressText
                                : 'Đang tải trạng thái kết nối Zalo OA...',
                            style: const TextStyle(
                              fontSize: 12.5,
                              color: Color(0xFF0047B3),
                            ),
                          ),
                        ),
                        if (_authTimer != null)
                          TextButton(
                            onPressed: () =>
                                _stopSync('Đã hủy chờ cấp quyền Zalo OA'),
                            child: const Text('Hủy chờ'),
                          ),
                      ],
                    ),
                  ),
                ],

                const Divider(height: 24),

                // Bảng tóm tắt thông số kết nối
                Wrap(
                  spacing: 12,
                  runSpacing: 12,
                  children: [
                    _infoTile(
                      label: 'Cấu hình máy chủ',
                      value: _configured ? 'Đã cấu hình App OA' : 'Chưa cấu hình',
                      valueColor: _configured
                          ? Colors.green.shade800
                          : Colors.orange.shade800,
                    ),
                    _infoTile(
                      label: 'Phiên cấp quyền OA',
                      value: !_enabled
                          ? (_connected
                              ? 'Đã ngắt kết nối (đã lưu phiên OA)'
                              : 'Đã ngắt kết nối')
                          : (_connected
                              ? (_oaName.isNotEmpty
                                  ? _oaName
                                  : (_oaId.isNotEmpty
                                      ? 'OA ID: $_oaId'
                                      : 'Đã kết nối'))
                              : 'Chưa cấp quyền'),
                      valueColor: (_enabled && _connected)
                          ? Colors.green.shade800
                          : Colors.grey.shade700,
                    ),
                    _infoTile(
                      label: 'Gửi tin nhắn lên nhóm',
                      value: !_enabled
                          ? 'Đang khóa (tắt kết nối Zalo OA)'
                          : 'Khóa gửi tự động đơn hàng',
                      valueColor: !_enabled
                          ? Colors.red.shade700
                          : Colors.amber.shade900,
                    ),
                    _infoTile(
                      key: const ValueKey('zalo_oa_saved_groups_button'),
                      label: 'Nhóm Zalo OA đã lưu',
                      value: '$_groupCount nhóm',
                      valueColor: _zaloBlue,
                      actionHint: _totalGroupMessages > 0
                          ? 'Xem chat nhóm ($_totalGroupMessages tin)'
                          : 'Bấm xem danh sách chat nhóm',
                      trailingIcon: Icons.forum_outlined,
                      onTap: _openSavedGroupsChatDialog,
                    ),
                    _infoTile(
                      label: 'Khách hàng đã gắn nhóm',
                      value: '$_linkedCustomerCount khách hàng',
                      valueColor: Colors.blueGrey.shade800,
                    ),
                    if (_authorizedBy.isNotEmpty)
                      _infoTile(
                        label: 'Cấp quyền bởi',
                        value: _authorizedBy,
                        valueColor: Colors.black87,
                      ),
                    if (_enabledUpdatedBy.isNotEmpty)
                      _infoTile(
                        label: 'Cập nhật cấu hình lần cuối',
                        value:
                            '$_enabledUpdatedBy (${_formatUpdatedAt(_enabledUpdatedAt)})',
                        valueColor: Colors.black87,
                      ),
                  ],
                ),

                const SizedBox(height: 16),

                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  children: [
                    SizedBox(
                      height: 36,
                      child: ElevatedButton.icon(
                        key: const ValueKey('zalo_oa_sync_groups_button'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: _zaloBlue,
                          foregroundColor: Colors.white,
                          elevation: 0,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(4),
                          ),
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                        ),
                        onPressed: (!_enabled || busy)
                            ? null
                            : () => _syncGroups(allowAuthorize: true),
                        icon: const Icon(Icons.sync, size: 16),
                        label: Text(
                          _syncBusy
                              ? 'Đang đồng bộ nhóm...'
                              : 'Đồng bộ danh sách nhóm Zalo OA',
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
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                        ),
                        onPressed: busy ? null : _loadStatus,
                        icon: const Icon(Icons.refresh, size: 16),
                        label: const Text(
                          'Tải lại trạng thái',
                          style: TextStyle(fontSize: 12.5),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),

        // Ghi chú trạng thái chặn gửi tin nhắn nhóm Zalo OA
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: !_enabled ? Colors.red.shade50 : Colors.amber.shade50,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(
              color: !_enabled ? Colors.red.shade200 : Colors.amber.shade300,
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                !_enabled ? Icons.block_outlined : Icons.info_outline,
                size: 18,
                color: !_enabled ? Colors.red.shade700 : Colors.amber.shade900,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  !_enabled
                      ? 'Kết nối Zalo OA đang TẮT: Không thể gửi tin nhắn hay ảnh chứng từ lên nhóm Zalo OA và toàn bộ thao tác gọi API Zalo OA đều bị chặn cho đến khi bật lại công tắc trên.'
                      : 'Kết nối Zalo OA đang BẬT để đồng bộ danh sách nhóm Zalo OA. Khi tắt công tắc trên, hệ thống sẽ lập tức chặn mọi thao tác gửi tin nhắn lên nhóm Zalo OA. (Chức năng tự động gửi ảnh giao hàng lên nhóm hiện vẫn đang khóa theo yêu cầu vận hành.)',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: !_enabled
                        ? Colors.red.shade800
                        : Colors.amber.shade900,
                    height: 1.4,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _infoTile({
    Key? key,
    required String label,
    required String value,
    required Color valueColor,
    String? actionHint,
    IconData? trailingIcon,
    VoidCallback? onTap,
  }) {
    final bool clickable = onTap != null;
    final tileContent = Container(
      constraints: const BoxConstraints(minWidth: 180),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: clickable
            ? _zaloBlue.withValues(alpha: 0.05)
            : Colors.grey.shade50,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(
          color: clickable
              ? _zaloBlue.withValues(alpha: 0.45)
              : Colors.grey.shade200,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                label,
                style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
              ),
              const SizedBox(height: 3),
              Text(
                value,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: valueColor,
                ),
              ),
              if (actionHint != null && actionHint.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  actionHint,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w500,
                    color: _zaloBlue.withValues(alpha: 0.85),
                  ),
                ),
              ],
            ],
          ),
          if (trailingIcon != null) ...[
            const SizedBox(width: 10),
            Icon(trailingIcon, size: 18, color: _zaloBlue),
          ],
        ],
      ),
    );

    if (!clickable) {
      return KeyedSubtree(key: key, child: tileContent);
    }

    return Material(
      key: key,
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(4),
        mouseCursor: SystemMouseCursors.click,
        onTap: onTap,
        child: tileContent,
      ),
    );
  }
}
