import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/admin_service.dart';

typedef ZaloChatGroupsFetcher = Future<Map<String, dynamic>> Function();
typedef ZaloGroupMessagesFetcher =
    Future<Map<String, dynamic>> Function(
      String groupId, {
      int limit,
      int? beforeId,
      int? afterId,
      String? search,
    });
typedef ZaloGroupHistorySyncer =
    Future<Map<String, dynamic>> Function(
      String groupId, {
      int maxMessages,
    });
typedef ZaloAllGroupsHistorySyncer =
    Future<Map<String, dynamic>> Function({int maxMessagesPerGroup});
typedef ZaloMessageSlipVerifier =
    Future<Map<String, dynamic>> Function(
      String groupId,
      int messageId, {
      bool force,
    });
typedef ZaloGroupSlipsVerifier =
    Future<Map<String, dynamic>> Function(
      String groupId, {
      int limit,
      bool force,
    });

/// Hộp thoại theo dõi danh sách nhóm Zalo OA đã lưu và luồng tin nhắn của từng nhóm.
/// Tự động ưu tiên chọn trước nhóm test ("TEST GỬI ẢNH") nếu có để tiện kiểm tra,
/// đồng thời hỗ trợ đồng bộ lịch sử tin nhắn cũ từ Zalo OA (/v3.0/oa/group/conversation),
/// kiểm tra phiếu cân / phiếu giao hợp lệ để tự động chốt Hoàn thành đơn hàng
/// và theo dõi realtime mọi nhóm qua webhook.
class ZaloOaGroupChatDialog extends StatefulWidget {
  final ZaloChatGroupsFetcher? fetchChatGroups;
  final ZaloGroupMessagesFetcher? fetchGroupMessages;
  final ZaloGroupHistorySyncer? syncGroupMessages;
  final ZaloAllGroupsHistorySyncer? syncAllGroupMessages;
  final ZaloMessageSlipVerifier? verifyMessageSlip;
  final ZaloGroupSlipsVerifier? verifyGroupSlips;
  final String? initialGroupId;
  final Duration? autoPollInterval;

  const ZaloOaGroupChatDialog({
    super.key,
    this.fetchChatGroups,
    this.fetchGroupMessages,
    this.syncGroupMessages,
    this.syncAllGroupMessages,
    this.verifyMessageSlip,
    this.verifyGroupSlips,
    this.initialGroupId,
    this.autoPollInterval = const Duration(seconds: 5),
  });

  static Future<void> show(
    BuildContext context, {
    ZaloChatGroupsFetcher? fetchChatGroups,
    ZaloGroupMessagesFetcher? fetchGroupMessages,
    ZaloGroupHistorySyncer? syncGroupMessages,
    ZaloAllGroupsHistorySyncer? syncAllGroupMessages,
    ZaloMessageSlipVerifier? verifyMessageSlip,
    ZaloGroupSlipsVerifier? verifyGroupSlips,
    String? initialGroupId,
    Duration? autoPollInterval = const Duration(seconds: 5),
  }) {
    return showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (_) => ZaloOaGroupChatDialog(
        fetchChatGroups: fetchChatGroups,
        fetchGroupMessages: fetchGroupMessages,
        syncGroupMessages: syncGroupMessages,
        syncAllGroupMessages: syncAllGroupMessages,
        verifyMessageSlip: verifyMessageSlip,
        verifyGroupSlips: verifyGroupSlips,
        initialGroupId: initialGroupId,
        autoPollInterval: autoPollInterval,
      ),
    );
  }

  @override
  State<ZaloOaGroupChatDialog> createState() => _ZaloOaGroupChatDialogState();
}

enum _GroupFilterMode { all, withMessages, testOnly }

class _ZaloOaGroupChatDialogState extends State<ZaloOaGroupChatDialog> {
  static const Color _zaloBlue = Color(0xFF0068FF);
  static const int _pageSize = 50;

  final TextEditingController _groupSearchCtrl = TextEditingController();
  final TextEditingController _msgSearchCtrl = TextEditingController();
  final ScrollController _msgScrollCtrl = ScrollController();

  Timer? _pollTimer;
  Timer? _msgSearchDebounce;

  bool _loadingGroups = true;
  bool _loadingMessages = false;
  bool _loadingOlder = false;
  bool _syncingGroupHistory = false;
  bool _syncingAllHistory = false;
  bool _verifyingGroupSlips = false;
  final Set<int> _verifyingMessageIds = <int>{};
  bool _autoRefresh = true;
  bool _mobileShowChat = false;

  String? _groupsError;
  String? _messagesError;
  String? _syncBannerText;
  String _syncBannerKind = 'info'; // 'success' | 'permission' | 'error' | 'info'

  List<Map<String, dynamic>> _groups = [];
  Map<String, dynamic>? _selectedGroup;
  List<Map<String, dynamic>> _messages = [];
  bool _hasMore = false;
  int _totalMessagesInGroup = 0;
  int _totalMessagesAllGroups = 0;

  String _groupKeyword = '';
  String _msgKeyword = '';
  _GroupFilterMode _filterMode = _GroupFilterMode.all;

  ZaloChatGroupsFetcher get _fetchGroupsFn =>
      widget.fetchChatGroups ?? AdminService.fetchZaloOaChatGroups;

  ZaloGroupMessagesFetcher get _fetchMessagesFn =>
      widget.fetchGroupMessages ?? AdminService.fetchZaloOaGroupMessages;

  ZaloGroupHistorySyncer get _syncGroupHistoryFn =>
      widget.syncGroupMessages ?? AdminService.syncZaloOaGroupMessages;

  ZaloAllGroupsHistorySyncer get _syncAllHistoryFn =>
      widget.syncAllGroupMessages ?? AdminService.syncAllZaloOaGroupMessages;

  ZaloMessageSlipVerifier get _verifyMessageSlipFn =>
      widget.verifyMessageSlip ?? AdminService.verifyZaloOaGroupMessageSlip;

  ZaloGroupSlipsVerifier get _verifyGroupSlipsFn =>
      widget.verifyGroupSlips ?? AdminService.verifyZaloOaGroupSlips;

  @override
  void initState() {
    super.initState();
    _loadGroups(selectDefault: true);
    _startPollingIfNeeded();
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _msgSearchDebounce?.cancel();
    _groupSearchCtrl.dispose();
    _msgSearchCtrl.dispose();
    _msgScrollCtrl.dispose();
    super.dispose();
  }

  void _startPollingIfNeeded() {
    _pollTimer?.cancel();
    _pollTimer = null;
    final interval = widget.autoPollInterval;
    if (!_autoRefresh || interval == null || interval <= Duration.zero) {
      return;
    }
    _pollTimer = Timer.periodic(interval, (_) {
      if (!mounted || !_autoRefresh) return;
      _pollLatestSilently();
    });
  }

  Future<void> _pollLatestSilently() async {
    if (_loadingGroups || _loadingMessages) return;
    final groupsRes = await _fetchGroupsFn();
    if (!mounted) return;
    if (groupsRes['ok'] == true && groupsRes['data'] is Map) {
      final data = Map<String, dynamic>.from(groupsRes['data'] as Map);
      final parsed = _parseGroupsList(data['groups']);
      final totalAll = (data['total_messages'] as num?)?.toInt() ??
          parsed.fold<int>(
            0,
            (sum, g) => sum + ((g['message_count'] as num?)?.toInt() ?? 0),
          );
      setState(() {
        _groups = parsed;
        _totalMessagesAllGroups = totalAll;
        if (_selectedGroup != null) {
          final selId = (_selectedGroup!['group_id'] ?? '').toString();
          final updated = parsed.where(
            (g) => (g['group_id'] ?? '').toString() == selId,
          );
          if (updated.isNotEmpty) {
            _selectedGroup = updated.first;
          }
        }
      });
    }

    final sel = _selectedGroup;
    if (sel == null) return;
    final gid = (sel['group_id'] ?? '').toString().trim();
    if (gid.isEmpty) return;

    final int? lastId = _messages.isNotEmpty
        ? (_messages.last['id'] as num?)?.toInt()
        : null;
    final msgRes = await _fetchMessagesFn(
      gid,
      limit: _pageSize,
      afterId: lastId,
      search: _msgKeyword.isEmpty ? null : _msgKeyword,
    );
    if (!mounted) return;
    if (msgRes['ok'] == true && msgRes['data'] is Map) {
      final data = Map<String, dynamic>.from(msgRes['data'] as Map);
      final incoming = _parseMapList(data['messages']);
      final total = (data['total'] as num?)?.toInt() ?? _totalMessagesInGroup;
      if (incoming.isNotEmpty) {
        final existingIds = _messages
            .map((m) => (m['id'] as num?)?.toInt())
            .whereType<int>()
            .toSet();
        final fresh = incoming.where((m) {
          final id = (m['id'] as num?)?.toInt();
          return id == null || !existingIds.contains(id);
        }).toList();
        if (fresh.isNotEmpty) {
          final shouldScrollBottom = _isNearBottom();
          setState(() {
            _messages = [..._messages, ...fresh];
            _totalMessagesInGroup = total;
          });
          if (shouldScrollBottom) {
            _scrollToBottom();
          }
        }
      } else if (total != _totalMessagesInGroup) {
        setState(() => _totalMessagesInGroup = total);
      }
    }
  }

  bool _isNearBottom() {
    if (!_msgScrollCtrl.hasClients) return true;
    final pos = _msgScrollCtrl.position;
    return (pos.maxScrollExtent - pos.pixels) <= 120;
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_msgScrollCtrl.hasClients) return;
      _msgScrollCtrl.jumpTo(_msgScrollCtrl.position.maxScrollExtent);
    });
  }

  List<Map<String, dynamic>> _parseMapList(dynamic raw) {
    if (raw is! List) return [];
    return raw
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  List<Map<String, dynamic>> _parseGroupsList(dynamic raw) =>
      _parseMapList(raw);

  Future<void> _loadGroups({bool selectDefault = false}) async {
    setState(() {
      _loadingGroups = true;
      _groupsError = null;
    });
    final res = await _fetchGroupsFn();
    if (!mounted) return;
    if (res['ok'] == true && res['data'] is Map) {
      final data = Map<String, dynamic>.from(res['data'] as Map);
      final groups = _parseGroupsList(data['groups']);
      final totalAll = (data['total_messages'] as num?)?.toInt() ??
          groups.fold<int>(
            0,
            (sum, g) => sum + ((g['message_count'] as num?)?.toInt() ?? 0),
          );

      Map<String, dynamic>? nextSelected = _selectedGroup;
      if (nextSelected != null) {
        final curId = (nextSelected['group_id'] ?? '').toString();
        final match = groups.where(
          (g) => (g['group_id'] ?? '').toString() == curId,
        );
        nextSelected = match.isNotEmpty ? match.first : null;
      }
      if (nextSelected == null && selectDefault && groups.isNotEmpty) {
        final wantedId = (widget.initialGroupId ?? '').trim();
        if (wantedId.isNotEmpty) {
          final byInit = groups.where(
            (g) => (g['group_id'] ?? '').toString() == wantedId,
          );
          if (byInit.isNotEmpty) nextSelected = byInit.first;
        }
        nextSelected ??= groups.firstWhere(
          (g) => g['is_test_group'] == true,
          orElse: () => groups.first,
        );
      }

      setState(() {
        _groups = groups;
        _selectedGroup = nextSelected;
        _totalMessagesAllGroups = totalAll;
        _loadingGroups = false;
      });

      if (nextSelected != null) {
        await _loadMessages(nextSelected);
      }
    } else {
      setState(() {
        _loadingGroups = false;
        _groupsError = (res['message'] ?? 'Không tải được danh sách nhóm Zalo OA')
            .toString();
      });
    }
  }

  Future<void> _loadMessages(
    Map<String, dynamic> group, {
    bool resetSearch = false,
  }) async {
    final gid = (group['group_id'] ?? '').toString().trim();
    if (gid.isEmpty) return;
    if (resetSearch) {
      _msgSearchCtrl.clear();
      _msgKeyword = '';
    }
    setState(() {
      _selectedGroup = group;
      _loadingMessages = true;
      _messagesError = null;
    });
    final res = await _fetchMessagesFn(
      gid,
      limit: _pageSize,
      search: _msgKeyword.isEmpty ? null : _msgKeyword,
    );
    if (!mounted) return;
    if ((_selectedGroup?['group_id'] ?? '').toString().trim() != gid) {
      return;
    }
    if (res['ok'] == true && res['data'] is Map) {
      final data = Map<String, dynamic>.from(res['data'] as Map);
      final msgs = _parseMapList(data['messages']);
      setState(() {
        _messages = msgs;
        _hasMore = data['has_more'] == true;
        _totalMessagesInGroup = (data['total'] as num?)?.toInt() ?? msgs.length;
        _loadingMessages = false;
      });
      _scrollToBottom();
    } else {
      setState(() {
        _loadingMessages = false;
        _messagesError =
            (res['message'] ?? 'Không tải được lịch sử tin nhắn nhóm')
                .toString();
      });
    }
  }

  Future<void> _syncSelectedGroupHistory() async {
    final sel = _selectedGroup;
    if (sel == null || _syncingGroupHistory || _syncingAllHistory) return;
    final gid = (sel['group_id'] ?? '').toString().trim();
    if (gid.isEmpty) return;

    setState(() {
      _syncingGroupHistory = true;
      _syncBannerText = null;
    });

    final res = await _syncGroupHistoryFn(gid, maxMessages: 200);
    if (!mounted) return;

    if (res['ok'] == true && res['data'] is Map) {
      final data = Map<String, dynamic>.from(res['data'] as Map);
      final msg =
          (data['message'] ?? 'Đã đồng bộ lịch sử tin nhắn từ Zalo OA.')
              .toString();
      setState(() {
        _syncingGroupHistory = false;
        _syncBannerKind = 'success';
        _syncBannerText = msg;
      });
      await _loadGroups();
      return;
    }

    final statusCode = (res['status'] as num?)?.toInt() ?? 0;
    final errMsg = (res['message'] ?? '').toString().trim();
    setState(() {
      _syncingGroupHistory = false;
      _syncBannerKind = statusCode == 424 ? 'permission' : 'error';
      _syncBannerText = errMsg.isNotEmpty
          ? errMsg
          : 'Không đồng bộ được lịch sử tin nhắn cũ từ Zalo OA.';
    });
  }

  Future<void> _syncAllGroupsHistory() async {
    if (_syncingAllHistory || _syncingGroupHistory) return;
    setState(() {
      _syncingAllHistory = true;
      _syncBannerText = null;
    });

    final res = await _syncAllHistoryFn(maxMessagesPerGroup: 100);
    if (!mounted) return;

    if (res['ok'] == true && res['data'] is Map) {
      final data = Map<String, dynamic>.from(res['data'] as Map);
      final msg =
          (data['message'] ??
                  'Đã đồng bộ lịch sử tin nhắn cũ cho toàn bộ nhóm Zalo OA.')
              .toString();
      setState(() {
        _syncingAllHistory = false;
        _syncBannerKind = 'success';
        _syncBannerText = msg;
      });
      await _loadGroups();
      return;
    }

    final statusCode = (res['status'] as num?)?.toInt() ?? 0;
    final errMsg = (res['message'] ?? '').toString().trim();
    setState(() {
      _syncingAllHistory = false;
      _syncBannerKind = statusCode == 424 ? 'permission' : 'error';
      _syncBannerText = errMsg.isNotEmpty
          ? errMsg
          : 'Không đồng bộ được lịch sử tin nhắn cũ từ Zalo OA.';
    });
  }

  Future<void> _verifySelectedGroupSlips() async {
    final sel = _selectedGroup;
    if (sel == null || _verifyingGroupSlips) return;
    final gid = (sel['group_id'] ?? '').toString().trim();
    if (gid.isEmpty) return;

    setState(() {
      _verifyingGroupSlips = true;
      _syncBannerText = null;
    });

    final res = await _verifyGroupSlipsFn(gid, limit: 10, force: false);
    if (!mounted) return;

    if (res['ok'] == true && res['data'] is Map) {
      final data = Map<String, dynamic>.from(res['data'] as Map);
      final msg =
          (data['message'] ?? 'Đã kiểm tra xong ảnh phiếu trong nhóm.')
              .toString();
      setState(() {
        _verifyingGroupSlips = false;
        _syncBannerKind = 'success';
        _syncBannerText = msg;
      });
      await _loadMessages(sel);
      return;
    }

    final errMsg = (res['message'] ?? '').toString().trim();
    setState(() {
      _verifyingGroupSlips = false;
      _syncBannerKind = 'error';
      _syncBannerText = errMsg.isNotEmpty
          ? errMsg
          : 'Không thể kiểm tra phiếu cân / phiếu giao trong nhóm này.';
    });
  }

  Future<void> _verifySingleMessageSlip(int messageId) async {
    final sel = _selectedGroup;
    if (sel == null || _verifyingMessageIds.contains(messageId)) return;
    final gid = (sel['group_id'] ?? '').toString().trim();
    if (gid.isEmpty) return;

    setState(() {
      _verifyingMessageIds.add(messageId);
      _syncBannerText = null;
    });

    final res = await _verifyMessageSlipFn(gid, messageId, force: true);
    if (!mounted) return;

    setState(() => _verifyingMessageIds.remove(messageId));

    if (res['ok'] == true && res['data'] is Map) {
      final data = Map<String, dynamic>.from(res['data'] as Map);
      final checkSt = (data['slip_check_status'] ?? '').toString();
      final summary = (data['summary'] ?? '').toString().trim();
      setState(() {
        _syncBannerKind =
            (checkSt == 'completed_order' || checkSt == 'already_completed')
                ? 'success'
                : (checkSt == 'unmatched' ? 'permission' : 'error');
        _syncBannerText = summary.isNotEmpty
            ? summary
            : 'Đã hoàn tất kiểm tra ảnh phiếu.';
      });
      await _loadMessages(sel);
      return;
    }

    final errMsg = (res['message'] ?? '').toString().trim();
    setState(() {
      _syncBannerKind = 'error';
      _syncBannerText = errMsg.isNotEmpty
          ? errMsg
          : 'Lỗi khi kiểm tra phiếu cân / phiếu giao.';
    });
  }

  Future<void> _loadOlderMessages() async {
    final sel = _selectedGroup;
    if (sel == null || _loadingOlder || !_hasMore || _messages.isEmpty) return;
    final gid = (sel['group_id'] ?? '').toString().trim();
    final firstId = (_messages.first['id'] as num?)?.toInt();
    if (gid.isEmpty || firstId == null) return;

    setState(() => _loadingOlder = true);
    final res = await _fetchMessagesFn(
      gid,
      limit: _pageSize,
      beforeId: firstId,
      search: _msgKeyword.isEmpty ? null : _msgKeyword,
    );
    if (!mounted) return;
    if (res['ok'] == true && res['data'] is Map) {
      final data = Map<String, dynamic>.from(res['data'] as Map);
      final older = _parseMapList(data['messages']);
      setState(() {
        _messages = [...older, ..._messages];
        _hasMore = data['has_more'] == true;
        _loadingOlder = false;
      });
    } else {
      setState(() => _loadingOlder = false);
    }
  }

  List<Map<String, dynamic>> get _filteredGroups {
    final kw = _groupKeyword.trim().toLowerCase();
    return _groups.where((g) {
      if (_filterMode == _GroupFilterMode.withMessages) {
        if (((g['message_count'] as num?)?.toInt() ?? 0) <= 0) return false;
      } else if (_filterMode == _GroupFilterMode.testOnly) {
        if (g['is_test_group'] != true) return false;
      }
      if (kw.isEmpty) return true;
      final name = (g['name'] ?? '').toString().toLowerCase();
      final gid = (g['group_id'] ?? '').toString().toLowerCase();
      final lastMsg = (g['last_message_text'] ?? '').toString().toLowerCase();
      final lastSender =
          (g['last_message_sender'] ?? '').toString().toLowerCase();
      return name.contains(kw) ||
          gid.contains(kw) ||
          lastMsg.contains(kw) ||
          lastSender.contains(kw);
    }).toList();
  }

  String _displayGroupName(Map<String, dynamic> g) {
    final name = (g['name'] ?? '').toString().trim();
    if (name.isNotEmpty) return name;
    return 'Nhóm ${(g['group_id'] ?? '').toString()}';
  }

  String _shortGroupTime(Map<String, dynamic> g) {
    final vn = (g['last_message_at_vn'] ?? '').toString().trim();
    if (vn.length >= 16) {
      // "HH:mm dd/MM/yyyy" -> hiển thị gọn "HH:mm dd/MM"
      return '${vn.substring(0, 5)} ${vn.substring(6, 11)}';
    }
    return vn;
  }

  String _dateBucketOf(Map<String, dynamic> msg) {
    final vn = (msg['sent_at_vn'] ?? '').toString().trim();
    if (vn.length >= 16) {
      return vn.substring(6, 16); // dd/MM/yyyy
    }
    return '';
  }

  Future<void> _openExternalUrl(String rawUrl) async {
    final url = rawUrl.trim();
    if (url.isEmpty) return;
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {}
  }

  void _openImagePreview(String url, String title) {
    showDialog<void>(
      context: context,
      builder: (ctx) {
        final screen = MediaQuery.sizeOf(ctx);
        final maxW = (screen.width - 48).clamp(320.0, 960.0);
        final maxH = (screen.height - 48).clamp(360.0, 760.0);
        return Theme(
          data: Theme.of(ctx).copyWith(
            dialogTheme: Theme.of(ctx).dialogTheme.copyWith(
              constraints: BoxConstraints(maxWidth: maxW, maxHeight: maxH),
            ),
          ),
          child: Dialog(
            backgroundColor: const Color(0xFF0F172A),
            insetPadding: const EdgeInsets.all(24),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(4),
            ),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxW, maxHeight: maxH),
              child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                decoration: const BoxDecoration(
                  color: Color(0xFF1E293B),
                  borderRadius: BorderRadius.vertical(top: Radius.circular(4)),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.image_outlined,
                      size: 18,
                      color: Colors.white70,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        title,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () => _openExternalUrl(url),
                      icon: const Icon(
                        Icons.open_in_new,
                        size: 15,
                        color: Colors.lightBlueAccent,
                      ),
                      label: const Text(
                        'Mở gốc',
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.lightBlueAccent,
                        ),
                      ),
                    ),
                    IconButton(
                      onPressed: () => Navigator.of(ctx).pop(),
                      icon: const Icon(
                        Icons.close,
                        size: 18,
                        color: Colors.white70,
                      ),
                      tooltip: 'Đóng',
                    ),
                  ],
                ),
              ),
              Flexible(
                child: InteractiveViewer(
                  minScale: 0.5,
                  maxScale: 4.0,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Image.network(
                      url,
                      fit: BoxFit.contain,
                      errorBuilder: (_, _, _) => const Padding(
                        padding: EdgeInsets.all(32),
                        child: Text(
                          'Không tải được ảnh xem trước. Bấm "Mở gốc" để xem trên trình duyệt.',
                          style: TextStyle(color: Colors.white70, fontSize: 13),
                          textAlign: TextAlign.center,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final screenSize = MediaQuery.sizeOf(context);
    final double dialogWidth = (screenSize.width - 32).clamp(320.0, 1400.0);
    final double dialogHeight = (screenSize.height - 32).clamp(460.0, 880.0);
    final baseTheme = Theme.of(context);

    // Ghi đè DialogTheme mặc định (maxWidth: 480 trong main.dart) để dialog mở rộng
    // đủ không gian hiển thị 2 cột: danh sách nhóm bên trái, nội dung chat bên phải.
    return Theme(
      data: baseTheme.copyWith(
        dialogTheme: baseTheme.dialogTheme.copyWith(
          constraints: BoxConstraints(
            minWidth: dialogWidth,
            maxWidth: dialogWidth,
            minHeight: dialogHeight,
            maxHeight: dialogHeight,
          ),
        ),
      ),
      child: Dialog(
        key: const ValueKey('zalo_oa_group_chat_dialog'),
        insetPadding: const EdgeInsets.all(16),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        clipBehavior: Clip.antiAlias,
        child: SizedBox(
          width: dialogWidth,
          height: dialogHeight,
          child: Column(
            children: [
              _buildDialogHeader(),
              const Divider(height: 1, thickness: 1),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final bool isWide = constraints.maxWidth >= 640;
                    if (isWide) {
                      final double leftWidth =
                          (constraints.maxWidth * 0.28).clamp(300.0, 380.0);
                      return Row(
                        children: [
                          SizedBox(
                            key: const ValueKey('zalo_chat_groups_pane'),
                            width: leftWidth,
                            child: _buildGroupListPane(false),
                          ),
                          VerticalDivider(
                            width: 1,
                            thickness: 1,
                            color: Colors.grey.shade300,
                          ),
                          Expanded(
                            key: const ValueKey('zalo_chat_detail_pane'),
                            child: _buildChatDetailPane(false),
                          ),
                        ],
                      );
                    }
                    if (_mobileShowChat && _selectedGroup != null) {
                      return KeyedSubtree(
                        key: const ValueKey('zalo_chat_detail_pane'),
                        child: _buildChatDetailPane(true),
                      );
                    }
                    return KeyedSubtree(
                      key: const ValueKey('zalo_chat_groups_pane'),
                      child: _buildGroupListPane(true),
                    );
                  },
                ),
              ),
              const Divider(height: 1, thickness: 1),
              _buildDialogFooter(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDialogHeader() {
    final titleSection = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            color: _zaloBlue.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: _zaloBlue.withValues(alpha: 0.25)),
          ),
          child: const Icon(
            Icons.forum_outlined,
            color: _zaloBlue,
            size: 18,
          ),
        ),
        const SizedBox(width: 10),
        Flexible(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'Theo Dõi Tin Nhắn Nhóm Zalo OA',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.bold,
                  color: Colors.black87,
                ),
              ),
              Text(
                '${_groups.length} nhóm đã lưu · $_totalMessagesAllGroups tin nhắn đã ghi nhận',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, color: Colors.grey.shade600),
              ),
            ],
          ),
        ),
      ],
    );

    final actionsWrap = Wrap(
      spacing: 8,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        InkWell(
          borderRadius: BorderRadius.circular(4),
          mouseCursor: SystemMouseCursors.click,
          onTap: () {
            setState(() => _autoRefresh = !_autoRefresh);
            _startPollingIfNeeded();
          },
          child: Container(
            height: 32,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(
              color: _autoRefresh
                  ? Colors.green.shade50
                  : Colors.grey.shade100,
              borderRadius: BorderRadius.circular(4),
              border: Border.all(
                color: _autoRefresh
                    ? Colors.green.shade300
                    : Colors.grey.shade300,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  _autoRefresh
                      ? Icons.radio_button_checked
                      : Icons.pause_circle_outline,
                  size: 14,
                  color: _autoRefresh
                      ? Colors.green.shade700
                      : Colors.grey.shade600,
                ),
                const SizedBox(width: 5),
                Text(
                  _autoRefresh ? 'Tự cập nhật (5s)' : 'Tạm dừng',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: _autoRefresh
                        ? Colors.green.shade800
                        : Colors.grey.shade700,
                  ),
                ),
              ],
            ),
          ),
        ),
        SizedBox(
          height: 32,
          child: OutlinedButton.icon(
            key: const ValueKey('zalo_chat_sync_all_button'),
            style: OutlinedButton.styleFrom(
              foregroundColor: _zaloBlue,
              side: BorderSide(color: _zaloBlue.withValues(alpha: 0.45)),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 10),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed:
                (_loadingGroups || _syncingAllHistory || _syncingGroupHistory)
                    ? null
                    : _syncAllGroupsHistory,
            icon: _syncingAllHistory
                ? const SizedBox(
                    width: 13,
                    height: 13,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: _zaloBlue,
                    ),
                  )
                : const Icon(Icons.cloud_download_outlined, size: 15),
            label: Text(
              _syncingAllHistory ? 'Đang đồng bộ...' : 'Đồng bộ tất cả',
              style: const TextStyle(fontSize: 12),
            ),
          ),
        ),
        SizedBox(
          height: 32,
          child: OutlinedButton.icon(
            key: const ValueKey('zalo_chat_dialog_refresh_button'),
            style: OutlinedButton.styleFrom(
              foregroundColor: Colors.blueGrey.shade800,
              side: BorderSide(color: Colors.grey.shade300),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 10),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: _loadingGroups ? null : () => _loadGroups(),
            icon: const Icon(Icons.refresh, size: 15),
            label: const Text('Làm mới', style: TextStyle(fontSize: 12)),
          ),
        ),
        IconButton(
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
          onPressed: () => Navigator.of(context).pop(),
          icon: const Icon(Icons.close, size: 20),
          tooltip: 'Đóng hộp thoại',
        ),
      ],
    );

    return Container(
      color: Colors.white,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth >= 920) {
            return Row(
              children: [
                Expanded(child: titleSection),
                const SizedBox(width: 12),
                actionsWrap,
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(child: titleSection),
                  IconButton(
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 32,
                      minHeight: 32,
                    ),
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close, size: 20),
                    tooltip: 'Đóng hộp thoại',
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  InkWell(
                    borderRadius: BorderRadius.circular(4),
                    mouseCursor: SystemMouseCursors.click,
                    onTap: () {
                      setState(() => _autoRefresh = !_autoRefresh);
                      _startPollingIfNeeded();
                    },
                    child: Container(
                      height: 32,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      decoration: BoxDecoration(
                        color: _autoRefresh
                            ? Colors.green.shade50
                            : Colors.grey.shade100,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(
                          color: _autoRefresh
                              ? Colors.green.shade300
                              : Colors.grey.shade300,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            _autoRefresh
                                ? Icons.radio_button_checked
                                : Icons.pause_circle_outline,
                            size: 14,
                            color: _autoRefresh
                                ? Colors.green.shade700
                                : Colors.grey.shade600,
                          ),
                          const SizedBox(width: 5),
                          Text(
                            _autoRefresh ? 'Tự cập nhật (5s)' : 'Tạm dừng',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: _autoRefresh
                                  ? Colors.green.shade800
                                  : Colors.grey.shade700,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  SizedBox(
                    height: 32,
                    child: OutlinedButton.icon(
                      key: const ValueKey('zalo_chat_sync_all_button'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: _zaloBlue,
                        side: BorderSide(
                          color: _zaloBlue.withValues(alpha: 0.45),
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(4),
                        ),
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed:
                          (_loadingGroups ||
                                  _syncingAllHistory ||
                                  _syncingGroupHistory)
                              ? null
                              : _syncAllGroupsHistory,
                      icon: _syncingAllHistory
                          ? const SizedBox(
                              width: 13,
                              height: 13,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: _zaloBlue,
                              ),
                            )
                          : const Icon(Icons.cloud_download_outlined, size: 15),
                      label: Text(
                        _syncingAllHistory
                            ? 'Đang đồng bộ...'
                            : 'Đồng bộ tất cả',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                  ),
                  SizedBox(
                    height: 32,
                    child: OutlinedButton.icon(
                      key: const ValueKey('zalo_chat_dialog_refresh_button'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.blueGrey.shade800,
                        side: BorderSide(color: Colors.grey.shade300),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(4),
                        ),
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: _loadingGroups ? null : () => _loadGroups(),
                      icon: const Icon(Icons.refresh, size: 15),
                      label: const Text(
                        'Làm mới',
                        style: TextStyle(fontSize: 12),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildGroupListPane(bool isNarrow) {
    final filtered = _filteredGroups;
    final withMsgCount = _groups
        .where((g) => ((g['message_count'] as num?)?.toInt() ?? 0) > 0)
        .length;
    final hasTestGroup = _groups.any((g) => g['is_test_group'] == true);

    return Container(
      color: Colors.grey.shade50,
      child: Column(
        children: [
          Container(
            color: Colors.white,
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  height: 36,
                  child: TextField(
                    key: const ValueKey('zalo_chat_group_search_input'),
                    controller: _groupSearchCtrl,
                    style: const TextStyle(fontSize: 12.5),
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: 'Tìm tên nhóm, ID hoặc nội dung...',
                      hintStyle: TextStyle(
                        fontSize: 12,
                        color: Colors.grey.shade500,
                      ),
                      prefixIcon: const Icon(Icons.search, size: 17),
                      prefixIconConstraints: const BoxConstraints(
                        minWidth: 34,
                        minHeight: 36,
                        maxHeight: 36,
                      ),
                      suffixIcon: _groupKeyword.isNotEmpty
                          ? IconButton(
                              icon: const Icon(Icons.clear, size: 15),
                              onPressed: () {
                                _groupSearchCtrl.clear();
                                setState(() => _groupKeyword = '');
                              },
                            )
                          : null,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(4),
                        borderSide: BorderSide(color: Colors.grey.shade300),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(4),
                        borderSide: BorderSide(color: Colors.grey.shade300),
                      ),
                    ),
                    onChanged: (v) => setState(() => _groupKeyword = v),
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    _buildFilterChip(
                      label: 'Tất cả (${_groups.length})',
                      selected: _filterMode == _GroupFilterMode.all,
                      onTap: () =>
                          setState(() => _filterMode = _GroupFilterMode.all),
                    ),
                    _buildFilterChip(
                      label: 'Có tin nhắn ($withMsgCount)',
                      selected: _filterMode == _GroupFilterMode.withMessages,
                      onTap: () => setState(
                        () => _filterMode = _GroupFilterMode.withMessages,
                      ),
                    ),
                    if (hasTestGroup)
                      _buildFilterChip(
                        label: 'Nhóm test',
                        selected: _filterMode == _GroupFilterMode.testOnly,
                        onTap: () => setState(
                          () => _filterMode = _GroupFilterMode.testOnly,
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
          Divider(height: 1, thickness: 1, color: Colors.grey.shade200),
          Expanded(
            child: _loadingGroups
                ? const Center(
                    child: CircularProgressIndicator(
                      strokeWidth: 2.5,
                      color: _zaloBlue,
                    ),
                  )
                : _groupsError != null
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.error_outline,
                                color: Colors.red.shade700,
                                size: 28,
                              ),
                              const SizedBox(height: 8),
                              Text(
                                _groupsError!,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: Colors.red.shade800,
                                ),
                              ),
                              const SizedBox(height: 10),
                              OutlinedButton(
                                onPressed: () =>
                                    _loadGroups(selectDefault: true),
                                child: const Text('Thử lại'),
                              ),
                            ],
                          ),
                        ),
                      )
                    : filtered.isEmpty
                        ? Center(
                            child: Padding(
                              padding: const EdgeInsets.all(20),
                              child: Text(
                                'Không có nhóm Zalo OA nào phù hợp bộ lọc.',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: Colors.grey.shade600,
                                ),
                              ),
                            ),
                          )
                        : ListView.separated(
                            itemCount: filtered.length,
                            separatorBuilder: (_, _) => Divider(
                              height: 1,
                              color: Colors.grey.shade200,
                            ),
                            itemBuilder: (_, idx) {
                              final g = filtered[idx];
                              final gid = (g['group_id'] ?? '').toString();
                              final isSelected =
                                  (_selectedGroup?['group_id'] ?? '')
                                      .toString() ==
                                  gid;
                              return _buildGroupListItem(
                                g,
                                isSelected: isSelected,
                                onTap: () {
                                  if (isNarrow) {
                                    setState(() => _mobileShowChat = true);
                                  }
                                  _loadMessages(g, resetSearch: true);
                                },
                              );
                            },
                          ),
          ),
        ],
      ),
    );
  }

  Widget _buildFilterChip({
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(4),
      mouseCursor: SystemMouseCursors.click,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: selected ? _zaloBlue : Colors.grey.shade100,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(
            color: selected ? _zaloBlue : Colors.grey.shade300,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: selected ? Colors.white : Colors.blueGrey.shade800,
          ),
        ),
      ),
    );
  }

  Widget _buildGroupListItem(
    Map<String, dynamic> g, {
    required bool isSelected,
    required VoidCallback onTap,
  }) {
    final name = _displayGroupName(g);
    final gid = (g['group_id'] ?? '').toString();
    final isTest = g['is_test_group'] == true;
    final msgCount = (g['message_count'] as num?)?.toInt() ?? 0;
    final memberCount = (g['member_count'] as num?)?.toInt() ?? 0;
    final custCount = (g['customer_count'] as num?)?.toInt() ?? 0;
    final lastText = (g['last_message_text'] ?? '').toString().trim();
    final lastSender = (g['last_message_sender'] ?? '').toString().trim();
    final shortTime = _shortGroupTime(g);

    final String previewLine = lastText.isNotEmpty
        ? (lastSender.isNotEmpty ? '$lastSender: $lastText' : lastText)
        : 'Chưa có tin nhắn nào được ghi nhận';

    return Material(
      color: isSelected ? _zaloBlue.withValues(alpha: 0.1) : Colors.white,
      child: InkWell(
        key: ValueKey('zalo_group_item_$gid'),
        mouseCursor: SystemMouseCursors.click,
        onTap: onTap,
        child: Container(
          decoration: BoxDecoration(
            border: Border(
              left: BorderSide(
                width: 3,
                color: isSelected ? _zaloBlue : Colors.transparent,
              ),
            ),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 36,
                height: 36,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: isTest
                      ? Colors.amber.shade100
                      : _zaloBlue.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(
                    color: isTest
                        ? Colors.amber.shade400
                        : _zaloBlue.withValues(alpha: 0.25),
                  ),
                ),
                child: Icon(
                  isTest ? Icons.science_outlined : Icons.groups_outlined,
                  size: 18,
                  color: isTest ? Colors.amber.shade900 : _zaloBlue,
                ),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            name,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: isSelected || msgCount > 0
                                  ? FontWeight.bold
                                  : FontWeight.w600,
                              color: Colors.black87,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (isTest) ...[
                          const SizedBox(width: 4),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.amber.shade100,
                              borderRadius: BorderRadius.circular(4),
                              border: Border.all(color: Colors.amber.shade400),
                            ),
                            child: Text(
                              'TEST',
                              style: TextStyle(
                                fontSize: 9.5,
                                fontWeight: FontWeight.bold,
                                color: Colors.amber.shade900,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      previewLine,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: lastText.isNotEmpty
                            ? Colors.blueGrey.shade700
                            : Colors.grey.shade500,
                        fontStyle: lastText.isEmpty
                            ? FontStyle.italic
                            : FontStyle.normal,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '$memberCount TV${custCount > 0 ? ' · $custCount KH' : ''}',
                            style: TextStyle(
                              fontSize: 10.5,
                              color: Colors.grey.shade600,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: 4),
                        if (shortTime.isNotEmpty) ...[
                          Text(
                            shortTime,
                            style: TextStyle(
                              fontSize: 10.5,
                              color: Colors.grey.shade600,
                            ),
                          ),
                          const SizedBox(width: 6),
                        ],
                        if (msgCount > 0)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: _zaloBlue,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              '$msgCount',
                              style: const TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                                color: Colors.white,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildChatDetailPane(bool isNarrow) {
    final sel = _selectedGroup;
    if (sel == null) {
      return Center(
        child: Text(
          'Chọn một nhóm Zalo OA ở danh sách bên trái để xem lịch sử tin nhắn.',
          style: TextStyle(fontSize: 13, color: Colors.grey.shade600),
        ),
      );
    }

    final gid = (sel['group_id'] ?? '').toString();
    final name = _displayGroupName(sel);
    final isTest = sel['is_test_group'] == true;
    final memberCount = (sel['member_count'] as num?)?.toInt() ?? 0;
    final customers = _parseMapList(sel['customers']);

    return Container(
      color: const Color(0xFFF3F5F8),
      child: Column(
        children: [
          Container(
            color: Colors.white,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                LayoutBuilder(
                  builder: (context, headerConstraints) {
                    final groupInfoWidget = Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.bold,
                                color: Colors.black87,
                              ),
                            ),
                            if (isTest)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.amber.shade100,
                                  borderRadius: BorderRadius.circular(4),
                                  border: Border.all(
                                    color: Colors.amber.shade400,
                                  ),
                                ),
                                child: Text(
                                  'Nhóm test theo dõi',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.bold,
                                    color: Colors.amber.shade900,
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'ID: $gid · $memberCount thành viên · $_totalMessagesInGroup tin nhắn',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: Colors.grey.shade600,
                          ),
                        ),
                      ],
                    );

                    final verifySlipsBtnWidget = SizedBox(
                      height: 36,
                      child: OutlinedButton.icon(
                        key: const ValueKey('zalo_chat_verify_slips_button'),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: Colors.green.shade800,
                          side: BorderSide(color: Colors.green.shade400),
                          backgroundColor: Colors.green.shade50,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(4),
                          ),
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed:
                            (_verifyingGroupSlips ||
                                    _syncingGroupHistory ||
                                    _syncingAllHistory)
                                ? null
                                : _verifySelectedGroupSlips,
                        icon: _verifyingGroupSlips
                            ? SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.green.shade800,
                                ),
                              )
                            : const Icon(Icons.fact_check_outlined, size: 16),
                        label: Text(
                          _verifyingGroupSlips
                              ? 'Đang kiểm tra...'
                              : 'Kiểm tra phiếu',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    );

                    final syncBtnWidget = SizedBox(
                      height: 36,
                      child: ElevatedButton.icon(
                        key: const ValueKey('zalo_chat_sync_history_button'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: _zaloBlue,
                          foregroundColor: Colors.white,
                          elevation: 0,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(4),
                          ),
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed:
                            (_syncingGroupHistory || _syncingAllHistory)
                                ? null
                                : _syncSelectedGroupHistory,
                        icon: _syncingGroupHistory
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : const Icon(
                                Icons.cloud_download_outlined,
                                size: 16,
                              ),
                        label: Text(
                          _syncingGroupHistory
                              ? 'Đang kéo tin cũ...'
                              : 'Đồng bộ tin cũ',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    );

                    final searchFieldWidget = SizedBox(
                      width: 210,
                      height: 36,
                      child: TextField(
                        key: const ValueKey('zalo_chat_message_search_input'),
                        controller: _msgSearchCtrl,
                        style: const TextStyle(fontSize: 12),
                        decoration: InputDecoration(
                          isDense: true,
                          hintText: 'Tìm tin nhắn / người gửi...',
                          hintStyle: TextStyle(
                            fontSize: 11.5,
                            color: Colors.grey.shade500,
                          ),
                          prefixIcon: const Icon(Icons.search, size: 16),
                          prefixIconConstraints: const BoxConstraints(
                            minWidth: 32,
                            minHeight: 36,
                            maxHeight: 36,
                          ),
                          suffixIcon: _msgKeyword.isNotEmpty
                              ? IconButton(
                                  icon: const Icon(Icons.clear, size: 14),
                                  onPressed: () {
                                    _msgSearchCtrl.clear();
                                    setState(() => _msgKeyword = '');
                                    _loadMessages(sel);
                                  },
                                )
                              : null,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 8,
                          ),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(4),
                            borderSide: BorderSide(color: Colors.grey.shade300),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(4),
                            borderSide: BorderSide(color: Colors.grey.shade300),
                          ),
                        ),
                        onChanged: (v) {
                          setState(() => _msgKeyword = v);
                          _msgSearchDebounce?.cancel();
                          _msgSearchDebounce = Timer(
                            const Duration(milliseconds: 350),
                            () {
                              if (mounted && _selectedGroup != null) {
                                _loadMessages(_selectedGroup!);
                              }
                            },
                          );
                        },
                      ),
                    );

                    if (headerConstraints.maxWidth >= 820) {
                      return Row(
                        children: [
                          if (isNarrow) ...[
                            IconButton(
                              onPressed: () =>
                                  setState(() => _mobileShowChat = false),
                              icon: const Icon(Icons.arrow_back, size: 18),
                              tooltip: 'Quay lại danh sách nhóm',
                            ),
                            const SizedBox(width: 4),
                          ],
                          Expanded(child: groupInfoWidget),
                          const SizedBox(width: 8),
                          verifySlipsBtnWidget,
                          const SizedBox(width: 8),
                          syncBtnWidget,
                          const SizedBox(width: 8),
                          searchFieldWidget,
                        ],
                      );
                    }

                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            if (isNarrow) ...[
                              IconButton(
                                onPressed: () =>
                                    setState(() => _mobileShowChat = false),
                                icon: const Icon(Icons.arrow_back, size: 18),
                                tooltip: 'Quay lại danh sách nhóm',
                              ),
                              const SizedBox(width: 4),
                            ],
                            Expanded(child: groupInfoWidget),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            verifySlipsBtnWidget,
                            syncBtnWidget,
                            searchFieldWidget,
                          ],
                        ),
                      ],
                    );
                  },
                ),
                if (customers.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: customers.take(6).map((c) {
                      final label = (c['name'] ?? c['code'] ?? '').toString();
                      return Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.blue.shade50,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: Colors.blue.shade200),
                        ),
                        child: Text(
                          'KH: $label',
                          style: TextStyle(
                            fontSize: 10.5,
                            color: Colors.blue.shade900,
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                ],
              ],
            ),
          ),
          Divider(height: 1, thickness: 1, color: Colors.grey.shade300),
          if (_syncBannerText != null && _syncBannerText!.isNotEmpty)
            _buildSyncBanner(),
          Expanded(
            child: _loadingMessages
                ? const Center(
                    child: CircularProgressIndicator(
                      strokeWidth: 2.5,
                      color: _zaloBlue,
                    ),
                  )
                : _messagesError != null
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(20),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.error_outline,
                                color: Colors.red.shade700,
                                size: 30,
                              ),
                              const SizedBox(height: 8),
                              Text(
                                _messagesError!,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: Colors.red.shade800,
                                ),
                              ),
                              const SizedBox(height: 10),
                              OutlinedButton(
                                onPressed: () => _loadMessages(sel),
                                child: const Text('Thử lại'),
                              ),
                            ],
                          ),
                        ),
                      )
                    : _messages.isEmpty
                        ? Center(
                            child: Container(
                              constraints: const BoxConstraints(maxWidth: 440),
                              padding: const EdgeInsets.all(20),
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.circular(4),
                                border: Border.all(color: Colors.grey.shade300),
                              ),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.mark_chat_read_outlined,
                                    size: 36,
                                    color: _zaloBlue.withValues(alpha: 0.7),
                                  ),
                                  const SizedBox(height: 10),
                                  Text(
                                    _msgKeyword.isNotEmpty
                                        ? 'Không tìm thấy tin nhắn khớp từ khóa "$_msgKeyword".'
                                        : 'Chưa có tin nhắn nào được ghi nhận trong nhóm "$name".',
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                      color: Colors.black87,
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    'Hệ thống đang lắng nghe trực tiếp sự kiện Webhook Zalo OA. Mọi tin nhắn văn bản, hình ảnh, tệp tin mới gửi vào nhóm này sẽ tự động xuất hiện tại đây.',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: Colors.grey.shade600,
                                      height: 1.4,
                                    ),
                                  ),
                                  const SizedBox(height: 12),
                                  Wrap(
                                    spacing: 8,
                                    runSpacing: 8,
                                    alignment: WrapAlignment.center,
                                    children: [
                                      SizedBox(
                                        height: 32,
                                        child: ElevatedButton.icon(
                                          style: ElevatedButton.styleFrom(
                                            backgroundColor: _zaloBlue,
                                            foregroundColor: Colors.white,
                                            elevation: 0,
                                            shape: RoundedRectangleBorder(
                                              borderRadius:
                                                  BorderRadius.circular(4),
                                            ),
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 12,
                                            ),
                                          ),
                                          onPressed:
                                              (_syncingGroupHistory ||
                                                      _syncingAllHistory)
                                                  ? null
                                                  : _syncSelectedGroupHistory,
                                          icon: const Icon(
                                            Icons.cloud_download_outlined,
                                            size: 15,
                                          ),
                                          label: const Text(
                                            'Đồng bộ tin cũ từ Zalo OA',
                                            style: TextStyle(fontSize: 12),
                                          ),
                                        ),
                                      ),
                                      SizedBox(
                                        height: 32,
                                        child: OutlinedButton.icon(
                                          onPressed: () => _loadMessages(sel),
                                          icon: const Icon(
                                            Icons.refresh,
                                            size: 15,
                                          ),
                                          label: const Text(
                                            'Kiểm tra ngay',
                                            style: TextStyle(fontSize: 12),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          )
                        : ListView.builder(
                            controller: _msgScrollCtrl,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 12,
                            ),
                            itemCount: _messages.length + (_hasMore ? 1 : 0),
                            itemBuilder: (_, idx) {
                              if (_hasMore && idx == 0) {
                                return Padding(
                                  padding: const EdgeInsets.only(bottom: 12),
                                  child: Center(
                                    child: SizedBox(
                                      height: 32,
                                      child: OutlinedButton.icon(
                                        onPressed: _loadingOlder
                                            ? null
                                            : _loadOlderMessages,
                                        icon: _loadingOlder
                                            ? const SizedBox(
                                                width: 14,
                                                height: 14,
                                                child:
                                                    CircularProgressIndicator(
                                                      strokeWidth: 2,
                                                    ),
                                              )
                                            : const Icon(
                                                Icons.history,
                                                size: 15,
                                              ),
                                        label: Text(
                                          _loadingOlder
                                              ? 'Đang tải tin cũ...'
                                              : 'Tải thêm tin nhắn cũ hơn',
                                          style: const TextStyle(fontSize: 12),
                                        ),
                                      ),
                                    ),
                                  ),
                                );
                              }
                              final msgIdx = _hasMore ? idx - 1 : idx;
                              final msg = _messages[msgIdx];
                              final prevDate = msgIdx > 0
                                  ? _dateBucketOf(_messages[msgIdx - 1])
                                  : '';
                              final curDate = _dateBucketOf(msg);
                              final showDateHeader =
                                  curDate.isNotEmpty && curDate != prevDate;

                              return Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  if (showDateHeader)
                                    Padding(
                                      padding: const EdgeInsets.symmetric(
                                        vertical: 8,
                                      ),
                                      child: Center(
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 10,
                                            vertical: 3,
                                          ),
                                          decoration: BoxDecoration(
                                            color: Colors.blueGrey.shade100,
                                            borderRadius: BorderRadius.circular(
                                              4,
                                            ),
                                          ),
                                          child: Text(
                                            curDate,
                                            style: TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w600,
                                              color: Colors.blueGrey.shade800,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  _buildMessageItem(msg),
                                ],
                              );
                            },
                          ),
          ),
        ],
      ),
    );
  }

  Widget _buildSyncBanner() {
    final bool isSuccess = _syncBannerKind == 'success';
    final bool isPermission = _syncBannerKind == 'permission';
    final Color bg = isSuccess
        ? Colors.green.shade50
        : isPermission
            ? Colors.amber.shade50
            : Colors.red.shade50;
    final Color border = isSuccess
        ? Colors.green.shade300
        : isPermission
            ? Colors.amber.shade400
            : Colors.red.shade300;
    final Color fg = isSuccess
        ? Colors.green.shade900
        : isPermission
            ? Colors.amber.shade900
            : Colors.red.shade900;
    final IconData icon = isSuccess
        ? Icons.check_circle_outline
        : isPermission
            ? Icons.lock_outline
            : Icons.error_outline;

    return Container(
      key: const ValueKey('zalo_chat_sync_banner'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: bg,
        border: Border(bottom: BorderSide(color: border)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 17, color: fg),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: SelectableText(
              _syncBannerText ?? '',
              style: TextStyle(fontSize: 12, color: fg, height: 1.4),
            ),
          ),
          IconButton(
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
            icon: Icon(Icons.close, size: 16, color: fg),
            tooltip: 'Đóng thông báo',
            onPressed: () => setState(() => _syncBannerText = null),
          ),
        ],
      ),
    );
  }

  Widget _buildMessageItem(Map<String, dynamic> msg) {
    final direction = (msg['direction'] ?? 'incoming').toString();
    final senderName = (msg['sender_name'] ?? 'Thành viên').toString();
    final msgType = (msg['msg_type'] ?? 'text').toString();
    final text = (msg['text_content'] ?? '').toString();
    final sentAtVn = (msg['sent_at_vn'] ?? '').toString();
    final attachments = _parseMapList(msg['attachments']);

    if (direction == 'system') {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: Colors.grey.shade200,
              borderRadius: BorderRadius.circular(4),
            ),
            child: Text(
              '${text.isNotEmpty ? text : 'Sự kiện nhóm'}${sentAtVn.isNotEmpty ? ' · $sentAtVn' : ''}',
              style: TextStyle(fontSize: 11.5, color: Colors.grey.shade700),
            ),
          ),
        ),
      );
    }

    final bool isOutgoing = direction == 'outgoing';
    return Align(
      alignment: isOutgoing ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 680),
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: isOutgoing ? const Color(0xFFEAF3FF) : Colors.white,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(
            color: isOutgoing
                ? _zaloBlue.withValues(alpha: 0.35)
                : Colors.grey.shade300,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  isOutgoing
                      ? Icons.verified_outlined
                      : Icons.person_outline,
                  size: 14,
                  color: isOutgoing ? _zaloBlue : Colors.blueGrey.shade700,
                ),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    senderName,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                      color: isOutgoing
                          ? const Color(0xFF0047B3)
                          : Colors.black87,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (isOutgoing) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: _zaloBlue.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: const Text(
                      'OA gửi',
                      style: TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.bold,
                        color: Color(0xFF0047B3),
                      ),
                    ),
                  ),
                ],
                const SizedBox(width: 10),
                Text(
                  sentAtVn,
                  style: TextStyle(fontSize: 10.5, color: Colors.grey.shade600),
                ),
              ],
            ),
            if (text.isNotEmpty) ...[
              const SizedBox(height: 6),
              SelectableText(
                text,
                style: const TextStyle(
                  fontSize: 13,
                  color: Colors.black87,
                  height: 1.4,
                ),
              ),
              if (!isOutgoing && msg['order_request'] is Map)
                _buildDetectedOrderRequestStrip(
                  Map<String, dynamic>.from(msg['order_request'] as Map),
                ),
            ],
            if (attachments.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: attachments
                    .map((att) => _buildAttachmentWidget(att, senderName))
                    .toList(),
              ),
              if (!isOutgoing) _buildSlipVerificationFooter(msg, attachments),
            ] else if (text.isEmpty) ...[
              const SizedBox(height: 4),
              Text(
                '[$msgType]',
                style: TextStyle(
                  fontSize: 12,
                  fontStyle: FontStyle.italic,
                  color: Colors.grey.shade600,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildDetectedOrderRequestStrip(Map<String, dynamic> req) {
    final int? vehCnt = (req['vehicle_count'] as num?)?.toInt();
    final double? perTons = (req['tonnage_per_vehicle'] as num?)?.toDouble();
    final double? totTons = (req['total_tonnage'] as num?)?.toDouble();
    final String prod = (req['product_hint'] ?? '').toString().trim();
    final String plate = (req['vehicle_plate_hint'] ?? '').toString().trim();
    final String status = (req['status'] ?? 'pending').toString().trim();

    String fmtNum(double v) =>
        (v - v.roundToDouble()).abs() < 0.01 ? '${v.round()}' : v.toStringAsFixed(2);

    final parts = <String>[];
    if (vehCnt != null && vehCnt > 0) parts.add('$vehCnt xe');
    if (perTons != null && perTons > 0) parts.add('${fmtNum(perTons)} tấn/xe');
    if (totTons != null &&
        totTons > 0 &&
        (vehCnt == null || vehCnt > 1 || perTons == null)) {
      parts.add('Tổng ${fmtNum(totTons)} tấn');
    }
    if (prod.isNotEmpty) parts.add(prod);
    if (plate.isNotEmpty) parts.add('Xe: $plate');
    if (parts.isEmpty) return const SizedBox.shrink();

    final bool isOrdered = status == 'ordered';
    final bool isIgnored = status == 'ignored';
    final Color bg = isOrdered
        ? Colors.green.shade50
        : (isIgnored ? Colors.grey.shade100 : Colors.blue.shade50);
    final Color border = isOrdered
        ? Colors.green.shade300
        : (isIgnored ? Colors.grey.shade300 : Colors.blue.shade300);
    final Color fg = isOrdered
        ? Colors.green.shade900
        : (isIgnored ? Colors.grey.shade700 : Colors.blue.shade900);
    final String statusLabel = isOrdered
        ? 'Đã lên đơn'
        : (isIgnored ? 'Đã bỏ qua' : 'Chờ lên đơn');

    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: border),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.local_shipping_outlined, size: 14, color: fg),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  'Yêu cầu đặt chuyến: ${parts.join(' · ')}',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.bold,
                    color: fg,
                  ),
                ),
              ),
            ],
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: border),
            ),
            child: Text(
              statusLabel,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: fg,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSlipVerificationFooter(
    Map<String, dynamic> msg,
    List<Map<String, dynamic>> attachments,
  ) {
    final bool hasImageAtt = attachments.any((att) {
      final t = (att['type'] ?? '').toString().toLowerCase();
      final u = (att['url'] ?? att['thumbnail'] ?? '').toString().trim();
      return (t == 'image' || t == 'photo') && u.isNotEmpty;
    });
    final int? msgId = (msg['id'] as num?)?.toInt();
    if (!hasImageAtt || msgId == null) return const SizedBox.shrink();

    final checkStatus = (msg['slip_check_status'] ?? '').toString().trim();
    final orderCode = (msg['slip_check_order_code'] ?? '').toString().trim();
    final summary = (msg['slip_check_summary'] ?? '').toString().trim();
    final bool isChecking = _verifyingMessageIds.contains(msgId);

    if (checkStatus.isEmpty) {
      return Padding(
        padding: const EdgeInsets.only(top: 6),
        child: SizedBox(
          height: 30,
          child: OutlinedButton.icon(
            key: ValueKey('zalo_verify_msg_btn_$msgId'),
            style: OutlinedButton.styleFrom(
              foregroundColor: Colors.green.shade800,
              side: BorderSide(color: Colors.green.shade300),
              backgroundColor: Colors.green.shade50,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: const Size(0, 30),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
            ),
            onPressed: isChecking ? null : () => _verifySingleMessageSlip(msgId),
            icon: isChecking
                ? SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.green.shade800,
                    ),
                  )
                : const Icon(Icons.fact_check_outlined, size: 14),
            label: Text(
              isChecking ? 'Đang kiểm tra phiếu...' : 'Kiểm tra phiếu & chốt đơn',
              style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
            ),
          ),
        ),
      );
    }

    final bool isCompleted = checkStatus == 'completed_order';
    final bool isAlready = checkStatus == 'already_completed';
    final bool isUnmatched = checkStatus == 'unmatched';
    final Color bg = (isCompleted || isAlready)
        ? Colors.green.shade50
        : isUnmatched
            ? Colors.amber.shade50
            : Colors.red.shade50;
    final Color border = (isCompleted || isAlready)
        ? Colors.green.shade300
        : isUnmatched
            ? Colors.amber.shade300
            : Colors.red.shade300;
    final Color fg = (isCompleted || isAlready)
        ? Colors.green.shade900
        : isUnmatched
            ? Colors.amber.shade900
            : Colors.red.shade900;
    final IconData icon = (isCompleted || isAlready)
        ? Icons.verified_outlined
        : isUnmatched
            ? Icons.warning_amber_rounded
            : Icons.cancel_outlined;
    final String title = isCompleted
        ? 'Phiếu hợp lệ -> Đã chuyển đơn ${orderCode.isNotEmpty ? orderCode : ''} sang Hoàn thành'
        : isAlready
            ? 'Phiếu hợp lệ · Đơn ${orderCode.isNotEmpty ? orderCode : ''} đã Hoàn thành'
            : isUnmatched
                ? 'Phiếu chưa khớp đơn hàng'
                : 'Phiếu chưa đạt / không hợp lệ';

    return Container(
      key: ValueKey('zalo_slip_status_$msgId'),
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 14, color: fg),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.bold,
                    color: fg,
                  ),
                ),
              ),
              if (!isCompleted && !isAlready) ...[
                const SizedBox(width: 6),
                InkWell(
                  mouseCursor: SystemMouseCursors.click,
                  onTap: isChecking ? null : () => _verifySingleMessageSlip(msgId),
                  child: Text(
                    isChecking ? 'Đang kiểm tra...' : 'Kiểm tra lại',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: fg,
                      decoration: TextDecoration.underline,
                    ),
                  ),
                ),
              ],
            ],
          ),
          if (summary.isNotEmpty) ...[
            const SizedBox(height: 3),
            Text(
              summary,
              style: TextStyle(
                fontSize: 11,
                color: fg.withValues(alpha: 0.9),
                height: 1.35,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildAttachmentWidget(Map<String, dynamic> att, String senderName) {
    final type = (att['type'] ?? 'other').toString().toLowerCase();
    final url = (att['url'] ?? '').toString().trim();
    final thumb = (att['thumbnail'] ?? '').toString().trim();
    final previewUrl = thumb.isNotEmpty ? thumb : url;
    final name = (att['name'] ?? '').toString().trim();
    final size = (att['size'] ?? '').toString().trim();

    if ((type == 'image' || type == 'sticker' || type == 'gif') &&
        previewUrl.isNotEmpty) {
      return InkWell(
        borderRadius: BorderRadius.circular(4),
        mouseCursor: SystemMouseCursors.click,
        onTap: () => _openImagePreview(
          url.isNotEmpty ? url : previewUrl,
          'Ảnh từ $senderName',
        ),
        child: Container(
          constraints: const BoxConstraints(maxWidth: 260, maxHeight: 200),
          decoration: BoxDecoration(
            color: Colors.grey.shade100,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: Colors.grey.shade300),
          ),
          clipBehavior: Clip.antiAlias,
          child: Image.network(
            previewUrl,
            fit: BoxFit.cover,
            errorBuilder: (_, _, _) => Padding(
              padding: const EdgeInsets.all(10),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.image_outlined, size: 16, color: _zaloBlue),
                  const SizedBox(width: 6),
                  Text(
                    type == 'sticker' ? 'Sticker' : 'Xem ảnh đính kèm',
                    style: const TextStyle(fontSize: 12, color: _zaloBlue),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    if (type == 'location' && att['lat'] != null && att['lng'] != null) {
      final lat = att['lat'];
      final lng = att['lng'];
      return InkWell(
        borderRadius: BorderRadius.circular(4),
        mouseCursor: SystemMouseCursors.click,
        onTap: () => _openExternalUrl(
          'https://www.google.com/maps/search/?api=1&query=$lat,$lng',
        ),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: Colors.green.shade50,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: Colors.green.shade200),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.location_on_outlined,
                  size: 16, color: Colors.green.shade800),
              const SizedBox(width: 6),
              Text(
                'Vị trí: $lat, $lng',
                style: TextStyle(
                  fontSize: 12,
                  color: Colors.green.shade900,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      );
    }

    final IconData icon = type == 'file'
        ? Icons.attach_file
        : type == 'video'
            ? Icons.videocam_outlined
            : type == 'audio'
                ? Icons.mic_none_outlined
                : Icons.link;
    final String label = name.isNotEmpty
        ? '$name${size.isNotEmpty ? ' ($size)' : ''}'
        : (url.isNotEmpty ? url : 'Tệp đính kèm ($type)');

    return InkWell(
      borderRadius: BorderRadius.circular(4),
      mouseCursor: url.isNotEmpty
          ? SystemMouseCursors.click
          : SystemMouseCursors.basic,
      onTap: url.isNotEmpty ? () => _openExternalUrl(url) : null,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: Colors.grey.shade100,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: Colors.grey.shade300),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 15, color: _zaloBlue),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                label,
                style: const TextStyle(
                  fontSize: 12,
                  color: Color(0xFF0047B3),
                  decoration: TextDecoration.underline,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDialogFooter() {
    return Container(
      color: Colors.white,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          Icon(
            Icons.webhook_outlined,
            size: 15,
            color: Colors.blueGrey.shade600,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              'Ghi nhận tin nhắn nhóm Zalo OA theo thời gian thực qua Webhook (ưu tiên hiển thị nhóm TEST GỬI ẢNH trước).',
              style: TextStyle(fontSize: 11.5, color: Colors.grey.shade600),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 10),
          SizedBox(
            height: 32,
            child: OutlinedButton(
              style: OutlinedButton.styleFrom(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Đóng', style: TextStyle(fontSize: 12)),
            ),
          ),
        ],
      ),
    );
  }
}
