import 'breakdown_dialog.dart';
import '../widgets/realtime_header_notification_bell.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/app_state.dart';
import '../config/api_config.dart';
import '../services/auth_service.dart';
import '../services/notification_helper.dart';
import '../theme/driver_mobile_theme.dart';
import '../widgets/driver_mobile_components.dart';
import 'map_screen.dart';
import 'dispatch_supervisor_screen.dart';
import 'vehicle_inspection_screen.dart';
import 'driver_community_screen.dart';
import 'driver_income_screen.dart';
import 'driver_inspection_history_screen.dart';
import 'driver_schedule_screen.dart';
import 'driver_orders_screen.dart';
import 'driver_fuel_history_screen.dart';
import 'profile_screen.dart';

enum DesktopSidebarMode { iconOnly, expanded, hidden }

class MainNavigationScreen extends StatefulWidget {
  const MainNavigationScreen({super.key});

  static const List<String> sidebarBreakpoints = ['wide', 'medium', 'compact'];

  static String sidebarBreakpointForWidth(double width) {
    if (width >= 1440) return 'wide';
    if (width >= 1024) return 'medium';
    return 'compact';
  }

  static DesktopSidebarMode defaultSidebarModeForWidth(double width) {
    if (width >= 1440) return DesktopSidebarMode.expanded;
    if (width >= 1024) return DesktopSidebarMode.iconOnly;
    return DesktopSidebarMode.hidden;
  }

  static String sidebarPrefKeyForBreakpoint(String breakpoint) =>
      'desktop_sidebar_mode_$breakpoint';

  @override
  State<MainNavigationScreen> createState() => _MainNavigationScreenState();
}

class _MainNavigationScreenState extends State<MainNavigationScreen>
    with WidgetsBindingObserver {
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  int _currentRoot =
      2; // 0: GPS (Dispatcher/Manager), 1: Inspection Review, 2: Management, 3: Driver Photo History, 4: Driver Schedule
  int _activeManagementTab = 0;
  DesktopSidebarMode _desktopSidebarMode = DesktopSidebarMode.iconOnly;
  String? _activeSidebarBreakpoint;
  final Map<String, DesktopSidebarMode> _savedSidebarModes = {};
  final Set<String> _userOverrodeBreakpoints = {};
  int _vehicleFilteredCount = 0;
  int _vehicleTotalCount = 0;
  int _orderFilteredCount = 0;
  int _orderTotalCount = 0;
  int _userFilteredCount = 0;
  int _gasStationFilteredCount = 0;
  int _gasStationTotalCount = 0;
  int _customerFilteredCount = 0;
  int _customerTotalCount = 0;
  int _locationFilteredCount = 0;
  int _locationTotalCount = 0;
  int _odoFilteredCount = 0;
  int _odoTotalCount = 0;
  int _carrierFilteredCount = 0;
  int _carrierTotalCount = 0;
  int _userTotalCount = 0;
  // Đồng bộ trạng thái duyệt của Điều phối định kỳ: xe chỉ "Đủ điều kiện chạy" khi server trả approved
  Timer? _approvalSyncTimer;

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _approvalSyncTimer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState lifecycle) {
    // Màn Lịch trình xe (_currentRoot == 4) tự xử lý sync offline + refresh khi resume
    if (lifecycle == AppLifecycleState.resumed &&
        mounted &&
        _currentRoot != 4) {
      unawaited(context.read<AppState>().syncOfflineDeliveryQueue(force: true));
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncSidebarModeWithWidth(MediaQuery.sizeOf(context).width);
  }

  DesktopSidebarMode? _parseSidebarMode(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    for (final mode in DesktopSidebarMode.values) {
      if (mode.name == raw) return mode;
    }
    return null;
  }

  void _syncSidebarModeWithWidth(double width) {
    if (width < 768) {
      return;
    }
    final breakpoint = MainNavigationScreen.sidebarBreakpointForWidth(width);
    if (_activeSidebarBreakpoint == breakpoint) {
      return;
    }
    _activeSidebarBreakpoint = breakpoint;
    _desktopSidebarMode =
        _savedSidebarModes[breakpoint] ??
        MainNavigationScreen.defaultSidebarModeForWidth(width);
  }

  Future<void> _loadSavedSidebarModes() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final loaded = <String, DesktopSidebarMode>{};
      for (final bp in MainNavigationScreen.sidebarBreakpoints) {
        final mode = _parseSidebarMode(
          prefs.getString(MainNavigationScreen.sidebarPrefKeyForBreakpoint(bp)),
        );
        if (mode != null) {
          loaded[bp] = mode;
        }
      }
      if (!mounted || loaded.isEmpty) return;

      for (final entry in loaded.entries) {
        if (!_userOverrodeBreakpoints.contains(entry.key)) {
          _savedSidebarModes[entry.key] = entry.value;
        }
      }

      final activeBp = _activeSidebarBreakpoint;
      if (activeBp != null &&
          !_userOverrodeBreakpoints.contains(activeBp) &&
          _savedSidebarModes.containsKey(activeBp)) {
        final savedMode = _savedSidebarModes[activeBp]!;
        if (_desktopSidebarMode != savedMode) {
          setState(() {
            _desktopSidebarMode = savedMode;
          });
        }
      }
    } catch (_) {}
  }

  Future<void> _persistSidebarMode(
    String breakpoint,
    DesktopSidebarMode mode,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        MainNavigationScreen.sidebarPrefKeyForBreakpoint(breakpoint),
        mode.name,
      );
    } catch (_) {}
  }

  void _setDesktopSidebarMode(DesktopSidebarMode mode) {
    final breakpoint =
        _activeSidebarBreakpoint ??
        MainNavigationScreen.sidebarBreakpointForWidth(
          MediaQuery.sizeOf(context).width,
        );
    _activeSidebarBreakpoint = breakpoint;
    _userOverrodeBreakpoints.add(breakpoint);
    _savedSidebarModes[breakpoint] = mode;
    if (_desktopSidebarMode != mode) {
      setState(() {
        _desktopSidebarMode = mode;
      });
    }
    unawaited(_persistSidebarMode(breakpoint, mode));
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_loadSavedSidebarModes());
    final state = context.read<AppState>();
    final isDriver =
        state.userRoles.any((r) => r.toLowerCase() == 'driver') &&
        state.currentUsername != 'admin' &&
        !state.userRoles.any(
          (r) => ['admin', 'manager', 'dispatcher'].contains(r.toLowerCase()),
        );

    final hasManagementAccess =
        state.currentUsername == 'admin' ||
        state.userRoles.any(
          (r) => ['admin', 'manager', 'dispatcher'].contains(r.toLowerCase()),
        );

    if (isDriver || !hasManagementAccess) {
      // Tài xế / Kỹ thuật / Cây dầu: vào thẳng màn Lịch trình xe quản lý,
      // không nhìn thấy và không truy cập được các màn hình quản lý hệ thống
      _currentRoot = 4;
    } else {
      // Quản lý / Điều phối / Admin vào Tổng quan & Báo cáo
      _currentRoot = 2;
      _activeManagementTab = 0;
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      NotificationHelper.requestNotificationPermission();
      if (mounted) {
        if (isDriver || !hasManagementAccess) {
          state.setRole(UserRole.driver);
        } else {
          state.setRole(UserRole.manager);
        }
        // Màn Lịch trình xe (_currentRoot == 4) tự đồng bộ song song khi khởi tạo để tránh bắn trùng
        if (_currentRoot != 4) {
          state.refreshInspectionApprovalStatus();
        }
      }
    });

    // Đồng bộ định kỳ 30 giây/lần để bắt kịp lúc Điều phối bấm "Duyệt Nhận Chuyến"
    _approvalSyncTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted && _currentRoot != 4) {
        context.read<AppState>().refreshInspectionApprovalStatus();
      }
    });
  }

  final List<String> _managementTitles = const [
    "Tổng Quan & Báo Cáo Tuân Thủ",
    "Quản Lý Đơn Hàng Vận Tải",
    "Quản Lý Đội Xe & Phương Tiện",
    "Quản Lý Tài Khoản",
    "Cây Dầu & Đối Soát Nhiên Liệu",
    "Danh Mục Sản Phẩm & Vật Liệu",
    "Cấu Hình Vai Trò & Quyền",
    "Cấu Hình Nhắc Nhở & Kịch Bản Nền",
    "Cấu Hình Proxy AI & Trợ Lý Thông Minh",
    "Quản Lý Khách Hàng",
    "Điểm Nhận / Giao Hàng",
    "Cấu Hình Kết Nối Zalo OA",
    "Lịch Sử ODO & Định Mức Vận Hành",
    "Download Hình ảnh",
    "Quản Lý Đơn Vị Vận Chuyển",
  ];

  String _getAppTitle() {
    if (_currentRoot == 0) return "Bản Đồ Giám Sát GPS";
    if (_currentRoot == 1) return "Kiểm Tra Xe";
    if (_currentRoot == 3) return "Hình Chụp Xe";
    if (_currentRoot == 4) return "Lịch Trình Xe";
    if (_currentRoot == 5) return "Đơn Hàng Xe Vận Chuyển";
    if (_currentRoot == 6) return "Lịch Sử Đề Xuất Đổ Dầu";
    if (_activeManagementTab >= 0 &&
        _activeManagementTab < _managementTitles.length) {
      return _managementTitles[_activeManagementTab];
    }
    return _managementTitles[0];
  }

  Widget _buildAppBarTitle() {
    final title = _getAppTitle();
    final isOrdersTab = _currentRoot == 2 && _activeManagementTab == 1;
    final isVehiclesTab = _currentRoot == 2 && _activeManagementTab == 2;
    final isUsersTab = _currentRoot == 2 && _activeManagementTab == 3;
    final isGasStationsTab = _currentRoot == 2 && _activeManagementTab == 4;
    final isCustomersTab = _currentRoot == 2 && _activeManagementTab == 9;
    final isLocationsTab = _currentRoot == 2 && _activeManagementTab == 10;
    final isOdoTab = _currentRoot == 2 && _activeManagementTab == 12;
    final isCarriersTab = _currentRoot == 2 && _activeManagementTab == 14;

    String? countLabel;
    if (isOrdersTab && _orderTotalCount > 0) {
      countLabel = _orderFilteredCount == _orderTotalCount
          ? "$_orderTotalCount đơn hàng"
          : "$_orderFilteredCount/$_orderTotalCount đơn hàng";
    } else if (isVehiclesTab && _vehicleTotalCount > 0) {
      countLabel = _vehicleFilteredCount == _vehicleTotalCount
          ? "$_vehicleTotalCount phương tiện"
          : "$_vehicleFilteredCount/$_vehicleTotalCount phương tiện";
    } else if (isUsersTab && _userTotalCount > 0) {
      countLabel = _userFilteredCount == _userTotalCount
          ? "$_userTotalCount tài khoản"
          : "$_userFilteredCount/$_userTotalCount tài khoản";
    } else if (isGasStationsTab && _gasStationTotalCount > 0) {
      countLabel = _gasStationFilteredCount == _gasStationTotalCount
          ? "$_gasStationTotalCount trạm dầu"
          : "$_gasStationFilteredCount/$_gasStationTotalCount trạm dầu";
    } else if (isCustomersTab && _customerTotalCount > 0) {
      countLabel = _customerFilteredCount == _customerTotalCount
          ? "$_customerTotalCount khách hàng"
          : "$_customerFilteredCount/$_customerTotalCount khách hàng";
    } else if (isLocationsTab && _locationTotalCount > 0) {
      countLabel = _locationFilteredCount == _locationTotalCount
          ? "$_locationTotalCount điểm"
          : "$_locationFilteredCount/$_locationTotalCount điểm";
    } else if (isOdoTab && _odoTotalCount > 0) {
      countLabel = _odoFilteredCount == _odoTotalCount
          ? "$_odoTotalCount mốc ODO"
          : "$_odoFilteredCount/$_odoTotalCount mốc ODO";
    } else if (isCarriersTab && _carrierTotalCount > 0) {
      countLabel = _carrierFilteredCount == _carrierTotalCount
          ? "$_carrierTotalCount đơn vị"
          : "$_carrierFilteredCount/$_carrierTotalCount đơn vị";
    }

    if (countLabel == null) {
      return Text(
        title,
        style: TextStyle(
          fontWeight: FontWeight.bold,
          fontSize: 16,
          color: Colors.blueGrey.shade900,
        ),
      );
    }

    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Text(
          title,
          style: TextStyle(
            fontWeight: FontWeight.bold,
            fontSize: 16,
            color: Colors.blueGrey.shade900,
          ),
        ),
        const SizedBox(width: 10),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
          decoration: BoxDecoration(
            color: Colors.blue.shade50,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: Colors.blue.shade200),
          ),
          child: Text(
            countLabel,
            style: TextStyle(
              color: Colors.blue.shade800,
              fontWeight: FontWeight.bold,
              fontSize: 12,
            ),
          ),
        ),
      ],
    );
  }

  void _onSelectRoot(int rootIndex) {
    final state = context.read<AppState>();
    setState(() {
      _currentRoot = rootIndex;
      if (rootIndex == 1 ||
          rootIndex == 3 ||
          rootIndex == 4 ||
          rootIndex == 5 ||
          rootIndex == 6) {
        state.setRole(UserRole.driver);
      } else if (rootIndex == 2) {
        state.setRole(UserRole.manager);
      }
    });
    if (_scaffoldKey.currentState?.isDrawerOpen ?? false) {
      Navigator.of(context).pop();
    }
  }

  void _onSelectManagementTab(int tabIndex) {
    final state = context.read<AppState>();
    final hasManagementAccess =
        state.currentUsername == 'admin' ||
        state.userRoles.any(
          (r) => ['admin', 'manager', 'dispatcher'].contains(r.toLowerCase()),
        );
    if (!hasManagementAccess) {
      return;
    }
    final canManageUsers =
        state.currentUsername == 'admin' ||
        state.userRoles.any(
          (r) => ['admin', 'manager'].contains(r.toLowerCase()),
        );
    // Đội xe & Tài xế (2): Điều phối, Quản lý, Admin
    // Quản lý Tài khoản (3), Cây dầu & Đối soát (4), Sản phẩm & Vật liệu (5):
    // chỉ Admin và Quản lý / Giám đốc (manager)
    final canViewFleet =
        state.currentUsername == 'admin' ||
        state.userRoles.any(
          (r) => ['admin', 'manager', 'dispatcher'].contains(r.toLowerCase()),
        );
    if (tabIndex == 2 && !canViewFleet) {
      return;
    }
    if (const [3, 4, 5, 13].contains(tabIndex) && !canManageUsers) {
      return;
    }
    setState(() {
      _currentRoot = 2;
      _activeManagementTab = tabIndex;
      state.setRole(UserRole.manager);
    });
    if (_scaffoldKey.currentState?.isDrawerOpen ?? false) {
      Navigator.of(context).pop();
    }
  }

  void _onLogout() async {
    await AuthService.logout();
    if (!mounted) return;
    // Dùng named route '/login' để khớp với cơ chế chặn điều hướng lặp
    // khi phiên hết hạn (xem AuthService.handleUnauthorizedResponse).
    Navigator.of(context).pushReplacementNamed('/login');
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final media = MediaQuery.of(context);
    final width = media.size.width;
    // Mobile: màn hình hẹp (< 768px), Tablet/iPad/Desktop: >= 768px luôn ưu tiên ghim sidebar cố định
    final isMobile = width < 768;

    final bool isSidebarHidden =
        _desktopSidebarMode == DesktopSidebarMode.hidden;
    final bool isSidebarCompact =
        !isMobile && _desktopSidebarMode == DesktopSidebarMode.iconOnly;

    final sidebarContent = _buildSidebarContent(
      state,
      isMobile: isMobile,
      isCompact: isSidebarCompact,
    );

    if (!isMobile) {
      // Bố cục Desktop / iPad / Tablet: Sidebar hỗ trợ 3 chế độ (chỉ icon, đầy đủ, ẩn)
      return Scaffold(
        key: _scaffoldKey,
        body: Row(
          children: [
            if (!isSidebarHidden)
              SizedBox(
                width: isSidebarCompact ? 68 : (width >= 1200 ? 300 : 270),
                child: Container(
                  decoration: const BoxDecoration(
                    color: Color(
                      0xFF10172A,
                    ), // Màu Slate đậm hơn Header (0xFF1E293B / BlueGrey 900)
                    border: Border(
                      right: BorderSide(
                        color: Color(0xFF1E293B),
                        width: 1,
                      ), // Viền tối đồng bộ màu, không còn vệt trắng
                    ),
                  ),
                  child: sidebarContent,
                ),
              ),
            Expanded(
              child: Scaffold(
                appBar: (_currentRoot == 0 || _currentRoot == 4)
                    ? null
                    : AppBar(
                        elevation: 0,
                        scrolledUnderElevation: 0,
                        leading: isSidebarHidden
                            ? Center(
                                child: _buildSidebarModeMenuButton(
                                  isDark: false,
                                ),
                              )
                            : null,
                        title: _buildAppBarTitle(),
                        actions: const [RealtimeHeaderNotificationBell(), SizedBox(width: 8)],
                        backgroundColor:
                            Colors.transparent, // Không dùng màu background
                        foregroundColor: Colors.blueGrey.shade900,
                        automaticallyImplyLeading: false,
                        bottom: PreferredSize(
                          preferredSize: const Size.fromHeight(1),
                          child: Container(
                            color: Colors.grey.shade300,
                            height: 1,
                          ),
                        ),
                      ),
                body: SafeArea(
                  top: _currentRoot == 0,
                  bottom: false,
                  child: _buildCurrentBody(isMobile: false),
                ),
              ),
            ),
          ],
        ),
      );
    }

    // Bố cục Mobile: Dùng Drawer phủ đè
    final bool isDriverMobile =
        state.currentUsername != 'admin' &&
        !state.userRoles.any(
          (r) => ['admin', 'manager', 'dispatcher'].contains(r.toLowerCase()),
        );

    if (isDriverMobile) {
      final plate = state.selectedPlate.trim();
      final driverName =
          (state.currentFullName ?? state.currentUsername ?? 'Tài xế').trim();
      final bool isHome = _currentRoot == 4;
      final bool isLockedByBreakdown = state.isVehicleLockedByBreakdown();
      final int pendingSyncCount = state.pendingDeliverySyncCount;
      final bool isSyncingOffline = state.isSyncingOfflineDeliveryQueue;
      final String mobileSyncText = pendingSyncCount > 0
          ? (isSyncingOffline
                ? 'Đang gửi $pendingSyncCount ảnh...'
                : 'Chờ gửi $pendingSyncCount ảnh')
          : (isLockedByBreakdown ? 'Đang báo hỏng' : 'Đã gửi hết');
      final Color mobileSyncDot = pendingSyncCount > 0
          ? DriverColors.orange
          : (isLockedByBreakdown
                ? const Color(0xFFF87171)
                : const Color(0xFF22C55E));

      return Theme(
        data: DriverMobileTheme.apply(Theme.of(context)),
        child: Scaffold(
          key: _scaffoldKey,
          backgroundColor: DriverColors.bg,
          drawer: Drawer(
            width: width * 0.85,
            backgroundColor: DriverColors.navy,
            elevation: 0,
            child: sidebarContent,
          ),
          body: Column(
            children: [
              if (isHome)
                DriverHomeHeader(
                  driverName: driverName,
                  plateNumber: plate,
                  syncText: mobileSyncText,
                  syncDotColor: mobileSyncDot,
                  onTapLogo: () => _scaffoldKey.currentState?.openDrawer(),
                  trailingBell: const RealtimeHeaderNotificationBell(
                    onDarkHeader: true,
                  ),
                )
              else
                DriverSubScreenHeader(
                  eyebrow: plate.isNotEmpty
                      ? 'Xe $plate • $driverName'
                      : driverName,
                  title: _getAppTitle(),
                  onBack: () => _onSelectRoot(4),
                  leadingIcon: Icons.chevron_left_rounded,
                  leadingTooltip: 'Quay lại Trang chính',
                  actions: [
                    const RealtimeHeaderNotificationBell(onDarkHeader: true),
                  ],
                ),
              Expanded(child: _buildCurrentBody(isMobile: true)),
            ],
          ),
        ),
      );
    }

    return Scaffold(
      key: _scaffoldKey,
      appBar: _currentRoot == 0
          ? null
          : AppBar(
              elevation: 0,
              scrolledUnderElevation: 0,
              leading: IconButton(
                icon: Icon(Icons.menu, color: Colors.blueGrey.shade900),
                tooltip: "Mở menu chức năng",
                onPressed: () {
                  _scaffoldKey.currentState?.openDrawer();
                },
              ),
              title: _buildAppBarTitle(),
              actions: const [RealtimeHeaderNotificationBell(), SizedBox(width: 8)],
              backgroundColor: Colors.transparent, // Không dùng màu background
              foregroundColor: Colors.blueGrey.shade900,
              bottom: PreferredSize(
                preferredSize: const Size.fromHeight(1),
                child: Container(color: Colors.grey.shade300, height: 1),
              ),
            ),
      drawer: Drawer(
        width: width * 0.85,
        backgroundColor: Colors.white,
        elevation: 0,
        child: sidebarContent,
      ),
      body: SafeArea(
        top: _currentRoot == 0,
        bottom: false,
        child: _buildCurrentBody(isMobile: true),
      ),
    );
  }

  // Xây dựng avatar tài khoản trong sidebar, kèm nút Edit nhỏ chồng góc dưới-phải
  Widget _buildSidebarAvatar(AppState state, {double size = 44}) {
    final url = (state.currentAvatarUrl ?? '').trim();
    final hasUrl = url.isNotEmpty;
    final fullUrl = hasUrl
        ? (url.startsWith('http://') || url.startsWith('https://')
            ? url
            : '${ApiConfig.host}${url.startsWith('/') ? '' : '/'}$url')
        : url;
    final name = (state.currentFullName ?? state.currentUsername ?? '?').trim();
    final parts = name.split(RegExp(r'\s+')).where((p) => p.isNotEmpty).toList();
    final initials = parts.isEmpty
        ? '?'
        : parts.length == 1
            ? parts.first.substring(0, 1).toUpperCase()
            : (parts.first.substring(0, 1) + parts.last.substring(0, 1)).toUpperCase();
    final innerSize = size - 2;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: Colors.white24, width: 1.5),
          ),
          child: CircleAvatar(
            radius: innerSize / 2,
            backgroundColor: Colors.blue.shade700,
            child: ClipOval(
              child: hasUrl
                  ? Image.network(
                      fullUrl,
                      width: innerSize,
                      height: innerSize,
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) => Container(
                        width: innerSize,
                        height: innerSize,
                        color: Colors.blue.shade700,
                        alignment: Alignment.center,
                        child: Text(
                          initials,
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: size >= 42 ? 15 : 13,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    )
                  : Container(
                      width: innerSize,
                      height: innerSize,
                      alignment: Alignment.center,
                      child: Text(
                        initials,
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: size >= 42 ? 15 : 13,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
            ),
          ),
        ),
        // Nút Edit nhỏ bên dưới avatar
        Positioned(
          right: -4,
          bottom: -4,
          child: Container(
            padding: const EdgeInsets.all(2.5),
            decoration: const BoxDecoration(
              color: Color(0xFF0F172A),
              shape: BoxShape.circle,
            ),
            child: Container(
              padding: const EdgeInsets.all(2.5),
              decoration: BoxDecoration(
                color: Colors.blue.shade800,
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white, width: 1),
              ),
              child: const Icon(Icons.edit, size: 9, color: Colors.white),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildSidebarModeMenuButton({required bool isDark}) {
    final IconData triggerIcon =
        _desktopSidebarMode == DesktopSidebarMode.expanded
        ? Icons.menu_open
        : (_desktopSidebarMode == DesktopSidebarMode.iconOnly
              ? Icons.view_sidebar_outlined
              : Icons.menu);
    final Color fgColor = isDark ? Colors.white70 : Colors.blueGrey.shade900;
    final Color popupBg = isDark ? const Color(0xFF1E293B) : Colors.white;
    final Color borderColor = isDark
        ? const Color(0xFF334155)
        : Colors.grey.shade300;
    final Color textColor = isDark ? Colors.white : Colors.blueGrey.shade900;
    final Color mutedColor = isDark ? Colors.white54 : Colors.blueGrey.shade500;
    final Color activeColor = isDark ? Colors.amber : Colors.blue.shade800;

    PopupMenuItem<DesktopSidebarMode> buildModeItem({
      required DesktopSidebarMode mode,
      required IconData icon,
      required String label,
    }) {
      final bool isActive = _desktopSidebarMode == mode;
      return PopupMenuItem<DesktopSidebarMode>(
        value: mode,
        height: 38,
        child: Row(
          children: [
            Icon(icon, size: 18, color: isActive ? activeColor : mutedColor),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: isActive ? FontWeight.bold : FontWeight.w500,
                  color: isActive ? activeColor : textColor,
                ),
              ),
            ),
            if (isActive) Icon(Icons.check, size: 16, color: activeColor),
          ],
        ),
      );
    }

    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(4),
      child: PopupMenuButton<DesktopSidebarMode>(
        tooltip: "Chế độ hiển thị thanh điều hướng",
        padding: EdgeInsets.zero,
        color: popupBg,
        elevation: 6,
        offset: isDark ? const Offset(44, 0) : const Offset(0, 40),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(4),
          side: BorderSide(color: borderColor, width: 1),
        ),
        constraints: const BoxConstraints(minWidth: 168),
        onSelected: (mode) {
          _setDesktopSidebarMode(mode);
        },
        itemBuilder: (context) => [
          buildModeItem(
            mode: DesktopSidebarMode.iconOnly,
            icon: Icons.view_sidebar_outlined,
            label: "Chỉ icon",
          ),
          buildModeItem(
            mode: DesktopSidebarMode.expanded,
            icon: Icons.menu_open,
            label: "Đầy đủ",
          ),
          buildModeItem(
            mode: DesktopSidebarMode.hidden,
            icon: Icons.visibility_off_outlined,
            label: "Ẩn",
          ),
        ],
        child: SizedBox(
          width: 36,
          height: 36,
          child: Center(child: Icon(triggerIcon, color: fgColor, size: 22)),
        ),
      ),
    );
  }

  Widget _buildSidebarContent(
    AppState state, {
    bool isMobile = false,
    bool isCompact = false,
  }) {
    final avatarWidget = GestureDetector(
      onTap: () {
        Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const ProfileScreen()),
        );
      },
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: _buildSidebarAvatar(state, size: isCompact ? 38 : 44),
      ),
    );

    return Container(
      color: const Color(
        0xFF0F172A,
      ), // Nền Sidebar tối đậm Slate 900 (đậm hơn Header 0xFF1E293B)
      child: SafeArea(
        top: isMobile,
        bottom: isMobile,
        child: Column(
          children: [
            Container(
              width: double.infinity,
              padding: isCompact
                  ? const EdgeInsets.fromLTRB(8, 16, 8, 12)
                  : const EdgeInsets.fromLTRB(16, 20, 12, 16),
              decoration: const BoxDecoration(
                color: Color(0xFF0F172A),
                border: Border(
                  bottom: BorderSide(
                    color: Color(0xFF1E293B),
                    width: 1,
                  ), // Đường kẻ tối tiệp màu, không viền trắng
                ),
              ),
              child: isCompact
                  ? Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Tooltip(
                          message:
                              "${state.currentFullName ?? 'Người dùng'} (@${state.currentUsername ?? 'admin'})",
                          child: avatarWidget,
                        ),
                        const SizedBox(height: 10),
                        _buildSidebarModeMenuButton(isDark: true),
                      ],
                    )
                  : Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        // Avatar tài khoản + nút Edit nhỏ bên dưới, bấm mở Hồ sơ cá nhân
                        avatarWidget,
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                state.currentFullName ?? "Người dùng",
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 14.5,
                                  fontWeight: FontWeight.bold,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              const SizedBox(height: 2),
                              Text(
                                "@${state.currentUsername ?? 'admin'}",
                                style: const TextStyle(
                                  color: Colors.white54,
                                  fontSize: 12,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          ),
                        ),
                        if (!isMobile)
                          _buildSidebarModeMenuButton(isDark: true),
                      ],
                    ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.symmetric(vertical: 8),
                children: [
                  if (state.currentUsername == 'admin' ||
                      state.userRoles.any(
                        (r) => [
                          'admin',
                          'manager',
                          'dispatcher',
                        ].contains(r.toLowerCase()),
                      )) ...[
                    _buildSectionHeader(
                      "ĐIỀU HÀNH & TÀI XẾ",
                      isCompact: isCompact,
                    ),
                    _buildDrawerItem(
                      isSelected: _currentRoot == 0,
                      icon: Icons.map_outlined,
                      activeIcon: Icons.map,
                      title: "Bản đồ Giám sát GPS",
                      subtitle: "Theo dõi vị trí xe thời gian thực",
                      isCompact: isCompact,
                      onTap: () => _onSelectRoot(0),
                    ),
                    _buildDrawerItem(
                      isSelected: _currentRoot == 1,
                      icon: Icons.checklist_rtl_outlined,
                      activeIcon: Icons.checklist_rtl,
                      title: "Kiểm tra xe",
                      subtitle: "Kiểm tra chất lượng xe qua ảnh giao ca",
                      isCompact: isCompact,
                      onTap: () => _onSelectRoot(1),
                    ),
                    _buildDrawerItem(
                      isSelected: _currentRoot == 2 && _activeManagementTab == 1,
                      icon: Icons.assignment_outlined,
                      activeIcon: Icons.assignment,
                      title: "Đơn hàng vận tải",
                      subtitle: "Danh sách đơn, tuyến đường giao",
                      isCompact: isCompact,
                      onTap: () => _onSelectManagementTab(1),
                    ),
                    _buildDrawerItem(
                      isSelected:
                          _currentRoot == 2 && _activeManagementTab == 12,
                      icon: Icons.speed_outlined,
                      activeIcon: Icons.speed,
                      title: "Lịch sử ODO & Định mức",
                      subtitle: "Chuỗi Km OCR, ảnh taplo & định mức",
                      isCompact: isCompact,
                      onTap: () => _onSelectManagementTab(12),
                    ),
                    Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: isCompact ? 12.0 : 16.0,
                        vertical: 6.0,
                      ),
                      child: const Divider(color: Color(0xFF1E293B), height: 1),
                    ),
                  ],
                  if (state.currentUsername != 'admin' &&
                      !state.userRoles.any(
                        (r) => [
                          'admin',
                          'manager',
                          'dispatcher',
                        ].contains(r.toLowerCase()),
                      )) ...[
                    _buildSectionHeader(
                      "CHỨC NĂNG TÀI XẾ",
                      isCompact: isCompact,
                    ),
                    _buildDrawerItem(
                      isSelected: _currentRoot == 4,
                      icon: Icons.home_outlined,
                      activeIcon: Icons.home,
                      title: "Trang chính (Lịch trình)",
                      subtitle: "Theo dõi chuyến đi & mốc giờ xe",
                      isCompact: isCompact,
                      onTap: () => _onSelectRoot(4),
                    ),
                    _buildDrawerItem(
                      isSelected: _currentRoot == 5,
                      icon: Icons.local_shipping_outlined,
                      activeIcon: Icons.local_shipping,
                      title: "Đơn hàng vận tải",
                      subtitle: "Danh sách đơn & chứng từ 4 bước",
                      isCompact: isCompact,
                      onTap: () => _onSelectRoot(5),
                    ),
                    _buildDrawerItem(
                      isSelected: _currentRoot == 6,
                      icon: Icons.local_gas_station_outlined,
                      activeIcon: Icons.local_gas_station,
                      title: "Lịch sử đổ dầu",
                      subtitle: "Các lần đề xuất và nghiệm thu đổ dầu",
                      isCompact: isCompact,
                      onTap: () => _onSelectRoot(6),
                    ),
                    _buildDrawerItem(
                      isSelected: _currentRoot == 3,
                      icon: Icons.photo_library_outlined,
                      activeIcon: Icons.photo_library,
                      title: "Hình chụp xe (Rà soát)",
                      subtitle: "Xem lại ảnh rà soát xe định kỳ",
                      isCompact: isCompact,
                      onTap: () => _onSelectRoot(3),
                    ),
                    _buildDrawerItem(
                      isSelected: false,
                      icon: Icons.credit_card_outlined,
                      activeIcon: Icons.credit_card,
                      title: "Thu nhập & Phiếu lương",
                      subtitle: "Tạm tính tháng này & phiếu lương",
                      isCompact: isCompact,
                      onTap: () {
                        if (_scaffoldKey.currentState?.isDrawerOpen ?? false) {
                          Navigator.of(context).pop();
                        }
                        Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => const DriverIncomeScreen(),
                          ),
                        );
                      },
                    ),
                    _buildDrawerItem(
                      isSelected: false,
                      icon: Icons.favorite_border_rounded,
                      activeIcon: Icons.favorite_rounded,
                      title: "Góc anh em",
                      subtitle: "Tâm sự góp ý, phúc lợi & tin tức",
                      isCompact: isCompact,
                      onTap: () {
                        if (_scaffoldKey.currentState?.isDrawerOpen ?? false) {
                          Navigator.of(context).pop();
                        }
                        Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => const DriverCommunityScreen(),
                          ),
                        );
                      },
                    ),
                    Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: isCompact ? 12.0 : 16.0,
                        vertical: 6.0,
                      ),
                      child: const Divider(color: Color(0xFF1E293B), height: 1),
                    ),
                    _buildSectionHeader(
                      "NGHIỆP VỤ & SỰ CỐ",
                      isCompact: isCompact,
                    ),
                    _buildDrawerItem(
                      isSelected: false,
                      icon: Icons.warning_amber_rounded,
                      activeIcon: Icons.warning_rounded,
                      title: "Báo hỏng xe đột xuất",
                      subtitle: "Gửi báo hỏng sự cố & chụp hiện trường",
                      isCompact: isCompact,
                      onTap: () {
                        if (_scaffoldKey.currentState?.isDrawerOpen ?? false) {
                          Navigator.of(context).pop();
                        }
                        showDialog(
                          context: context,
                          barrierDismissible: false,
                          builder: (ctx) => const BreakdownDialog(),
                        );
                      },
                    ),
                    _buildDrawerItem(
                      isSelected: false,
                      icon: Icons.event_busy_outlined,
                      activeIcon: Icons.event_busy,
                      title: "Yêu cầu Báo nghỉ",
                      subtitle: "Gửi đề xuất xin nghỉ hoặc cập nhật lịch nghỉ",
                      isCompact: isCompact,
                      onTap: () {
                        if (_scaffoldKey.currentState?.isDrawerOpen ?? false) {
                          Navigator.of(context).pop();
                        }
                        _onSelectRoot(4);
                      },
                    ),
                    Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: isCompact ? 12.0 : 16.0,
                        vertical: 6.0,
                      ),
                      child: const Divider(color: Color(0xFF1E293B), height: 1),
                    ),
                  ],
                  if (state.currentUsername == 'admin' ||
                      state.userRoles.any(
                        (r) => [
                          'admin',
                          'manager',
                          'dispatcher',
                        ].contains(r.toLowerCase()),
                      )) ...[
                    _buildSectionHeader(
                      "HỆ THỐNG QUẢN TRỊ DỰ ÁN",
                      isCompact: isCompact,
                    ),
                    _buildDrawerItem(
                      isSelected: _currentRoot == 2 && _activeManagementTab == 0,
                      icon: Icons.dashboard_outlined,
                      activeIcon: Icons.dashboard,
                      title: "Tổng quan & Báo cáo",
                      subtitle: "Chỉ số vận hành, tỷ lệ tuân thủ",
                      isCompact: isCompact,
                      onTap: () => _onSelectManagementTab(0),
                    ),
                    // Khách hàng: Điều phối, Quản lý / Giám đốc, Admin
                    _buildDrawerItem(
                      isSelected: _currentRoot == 2 && _activeManagementTab == 9,
                      icon: Icons.groups_outlined,
                      activeIcon: Icons.groups,
                      title: "Khách hàng",
                      subtitle: "Danh sách khách hàng, liên hệ",
                      isCompact: isCompact,
                      onTap: () => _onSelectManagementTab(9),
                    ),
                    // Điểm nhận / giao: Điều phối, Quản lý / Giám đốc, Admin
                    _buildDrawerItem(
                      isSelected: _currentRoot == 2 && _activeManagementTab == 10,
                      icon: Icons.place_outlined,
                      activeIcon: Icons.place,
                      title: "Điểm nhận / giao",
                      subtitle: "Kho, cảng, danh mục điểm VietMap",
                      isCompact: isCompact,
                      onTap: () => _onSelectManagementTab(10),
                    ),
                  ],
                  // Đội xe & Tài xế: Điều phối, Quản lý, Admin
                  // (Điều phối cần đổi trạng thái xe: Báo nghỉ thay cho Tài xế)
                  if (state.currentUsername == 'admin' ||
                      state.userRoles.any(
                        (r) => ['admin', 'manager', 'dispatcher'].contains(
                          r.toLowerCase(),
                        ),
                      )) ...[
                    _buildDrawerItem(
                      isSelected: _currentRoot == 2 && _activeManagementTab == 2,
                      icon: Icons.directions_car_outlined,
                      activeIcon: Icons.directions_car,
                      title: "Đội xe & Tài xế",
                      subtitle: "Xe nội bộ, xe thuê ngoài, phân bổ",
                      isCompact: isCompact,
                      onTap: () => _onSelectManagementTab(2),
                    ),
                    _buildDrawerItem(
                      isSelected: _currentRoot == 2 && _activeManagementTab == 14,
                      icon: Icons.local_shipping_outlined,
                      activeIcon: Icons.local_shipping,
                      title: "Đơn vị vận chuyển",
                      subtitle: "Đối tác thuê ngoài & nhóm Zalo OA",
                      isCompact: isCompact,
                      onTap: () => _onSelectManagementTab(14),
                    ),
                  ],
                  // Chỉ Admin và Quản lý / Giám đốc (manager) được thấy các mục dưới
                  if (state.currentUsername == 'admin' ||
                      state.userRoles.any(
                        (r) => ['admin', 'manager'].contains(r.toLowerCase()),
                      )) ...[
                    _buildDrawerItem(
                      isSelected: _currentRoot == 2 && _activeManagementTab == 4,
                      icon: Icons.ev_station_outlined,
                      activeIcon: Icons.ev_station,
                      title: "Cây dầu & Đối soát",
                      subtitle: "Định mức tiêu hao, công nợ cấp phát",
                      isCompact: isCompact,
                      onTap: () => _onSelectManagementTab(4),
                    ),
                    _buildDrawerItem(
                      isSelected: _currentRoot == 2 && _activeManagementTab == 5,
                      icon: Icons.inventory_2_outlined,
                      activeIcon: Icons.inventory_2,
                      title: "Sản phẩm & Vật liệu",
                      subtitle: "Xi măng rời, xi măng bao, phụ gia",
                      isCompact: isCompact,
                      onTap: () => _onSelectManagementTab(5),
                    ),
                    _buildDrawerItem(
                      isSelected:
                          _currentRoot == 2 && _activeManagementTab == 3,
                      icon: Icons.people_outline,
                      activeIcon: Icons.people,
                      title: "Quản lý Tài khoản",
                      subtitle: "Danh sách nhân viên, thông tin tài xế",
                      isCompact: isCompact,
                      onTap: () => _onSelectManagementTab(3),
                    ),
                  ],
                  if (state.currentUsername == 'admin' ||
                      state.userRoles.any(
                        (r) => [
                          'admin',
                          'manager',
                          'dispatcher',
                        ].contains(r.toLowerCase()),
                      )) ...[
                    _buildConfigExpansionGroup(state, isCompact: isCompact),
                  ],
                ],
              ),
            ),
            Container(
              width: double.infinity,
              padding: isCompact
                  ? const EdgeInsets.symmetric(horizontal: 10, vertical: 12)
                  : const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              decoration: const BoxDecoration(
                border: Border(
                  top: BorderSide(color: Color(0xFF1E293B), width: 1),
                ),
              ),
              child: isCompact
                  ? Center(
                      child: Tooltip(
                        message: "Đăng xuất tài khoản",
                        child: SizedBox(
                          width: 44,
                          height: 42,
                          child: OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.red.shade300,
                              side: BorderSide(
                                color: Colors.red.shade400.withValues(
                                  alpha: 0.5,
                                ),
                              ),
                              padding: EdgeInsets.zero,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                            onPressed: _onLogout,
                            child: const Icon(Icons.exit_to_app, size: 20),
                          ),
                        ),
                      ),
                    )
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(top: 2, bottom: 2),
                          child: Text(
                            "Công ty CP TM Xi Măng Sao Mai",
                            style: TextStyle(
                              color: Colors.amber.shade300,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              letterSpacing: 0.2,
                            ),
                            textAlign: TextAlign.center,
                          ),
                        ),
                        const Padding(
                          padding: EdgeInsets.only(bottom: 12),
                          child: Text(
                            "Phiên bản hệ thống: v2.15.0",
                            style: TextStyle(
                              fontSize: 11,
                              color: Colors.white38,
                            ),
                            textAlign: TextAlign.center,
                          ),
                        ),
                        SizedBox(
                          width: double.infinity,
                          height: 42,
                          child: OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.red.shade300,
                              side: BorderSide(
                                color: Colors.red.shade400.withValues(
                                  alpha: 0.5,
                                ),
                              ),
                              padding: const EdgeInsets.symmetric(
                                vertical: 0,
                                horizontal: 12,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                            icon: const Icon(Icons.exit_to_app, size: 20),
                            label: const Text(
                              "Đăng xuất tài khoản",
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 13,
                              ),
                            ),
                            onPressed: _onLogout,
                          ),
                        ),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCurrentBody({bool isMobile = false}) {
    if (_currentRoot == 0) {
      final state = context.watch<AppState>();
      final roles = state.userRoles.map((r) => r.toLowerCase()).toList();
      final username = (state.currentUsername ?? '').trim().toLowerCase();
      final hasPermission =
          username == 'admin' ||
          roles.contains('admin') ||
          roles.contains('manager') ||
          roles.contains('dispatcher');

      if (!hasPermission) {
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
                  "Từ Chối Quyền Truy Cập",
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    color: Colors.red,
                  ),
                ),
                const SizedBox(height: 8),
                const Text(
                  "Bản đồ Giám sát GPS toàn đội xe chỉ dành cho Điều phối viên và Quản lý hệ thống.",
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

      return MapScreen(
        onOpenDrawer: isMobile
            ? () => _scaffoldKey.currentState?.openDrawer()
            : null,
        onToggleDesktopSidebar: !isMobile
            ? () {
                _setDesktopSidebarMode(
                  _desktopSidebarMode == DesktopSidebarMode.hidden
                      ? DesktopSidebarMode.iconOnly
                      : DesktopSidebarMode.hidden,
                );
              }
            : null,
        isDesktopSidebarCollapsed:
            _desktopSidebarMode == DesktopSidebarMode.hidden,
      );
    } else if (_currentRoot == 1) {
      final state = context.watch<AppState>();
      final roles = state.userRoles.map((r) => r.toLowerCase()).toList();
      final username = (state.currentUsername ?? '').trim().toLowerCase();
      final hasPermission =
          username == 'admin' ||
          roles.contains('admin') ||
          roles.contains('manager') ||
          roles.contains('dispatcher');

      if (!hasPermission) {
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
                  "Từ Chối Quyền Truy Cập",
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    color: Colors.red,
                  ),
                ),
                const SizedBox(height: 8),
                const Text(
                  "Màn hình Kiểm tra xe chỉ dành riêng cho Điều phối viên và Quản lý hệ thống.",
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
      return const VehicleInspectionReviewScreen();
    } else if (_currentRoot == 3) {
      final state = context.watch<AppState>();
      final isDriver =
          state.currentUsername != 'admin' &&
          !state.userRoles.any(
            (r) => ['admin', 'manager', 'dispatcher'].contains(r.toLowerCase()),
          );

      if (!isDriver) {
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
                  "Từ Chối Quyền Truy Cập",
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    color: Colors.red,
                  ),
                ),
                const SizedBox(height: 8),
                const Text(
                  "Màn hình Hình chụp xe chỉ dành riêng cho Tài xế.",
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
      return const DriverInspectionHistoryScreen();
    } else if (_currentRoot == 4) {
      return DriverScheduleScreen(
        embeddedInHomeHeader: isMobile,
        onOpenOrders: () => _onSelectRoot(5),
        onTapHeaderLogo:
            (!isMobile && _desktopSidebarMode == DesktopSidebarMode.hidden)
            ? () => _setDesktopSidebarMode(DesktopSidebarMode.iconOnly)
            : null,
        headerTrailingBell: !isMobile
            ? const RealtimeHeaderNotificationBell(onDarkHeader: true)
            : null,
      );
    } else if (_currentRoot == 5) {
      return const DriverOrdersScreen();
    } else if (_currentRoot == 6) {
      return const DriverFuelHistoryScreen();
    } else {
      final state = context.watch<AppState>();
      final hasManagementAccess =
          state.currentUsername == 'admin' ||
          state.userRoles.any(
            (r) => ['admin', 'manager', 'dispatcher'].contains(r.toLowerCase()),
          );
      if (!hasManagementAccess) {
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
                  "Từ Chối Quyền Truy Cập",
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    color: Colors.red,
                  ),
                ),
                const SizedBox(height: 8),
                const Text(
                  "Các màn hình quản lý (Đơn hàng vận tải, Đội xe & Tài xế, Cây dầu & Đối soát, Sản phẩm & Vật liệu) chỉ dành cho Điều phối viên, Quản lý và Quản trị viên.",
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
      return DispatchSupervisorScreen(
        activeTab: _activeManagementTab,
        onTabChanged: (index) {
          _onSelectManagementTab(index);
        },
        onOpenInspectionScreen: () {
          _onSelectRoot(1);
        },
        onCustomerCountChanged: (filtered, total) {
          if (_customerFilteredCount != filtered ||
              _customerTotalCount != total) {
            setState(() {
              _customerFilteredCount = filtered;
              _customerTotalCount = total;
            });
          }
        },
        onLocationCountChanged: (filtered, total) {
          if (_locationFilteredCount != filtered ||
              _locationTotalCount != total) {
            setState(() {
              _locationFilteredCount = filtered;
              _locationTotalCount = total;
            });
          }
        },
        onOdoCountChanged: (filtered, total) {
          if (_odoFilteredCount != filtered || _odoTotalCount != total) {
            setState(() {
              _odoFilteredCount = filtered;
              _odoTotalCount = total;
            });
          }
        },
        onCarrierCountChanged: (filtered, total) {
          if (_carrierFilteredCount != filtered ||
              _carrierTotalCount != total) {
            setState(() {
              _carrierFilteredCount = filtered;
              _carrierTotalCount = total;
            });
          }
        },
        onVehicleCountChanged: (filtered, total) {
          if (_vehicleFilteredCount != filtered ||
              _vehicleTotalCount != total) {
            setState(() {
              _vehicleFilteredCount = filtered;
              _vehicleTotalCount = total;
            });
          }
        },
        onOrderCountChanged: (filtered, total) {
          if (_orderFilteredCount != filtered || _orderTotalCount != total) {
            setState(() {
              _orderFilteredCount = filtered;
              _orderTotalCount = total;
            });
          }
        },
        onUserCountChanged: (filtered, total) {
          if (_userFilteredCount != filtered || _userTotalCount != total) {
            setState(() {
              _userFilteredCount = filtered;
              _userTotalCount = total;
            });
          }
        },
        onGasStationCountChanged: (filtered, total) {
          if (_gasStationFilteredCount != filtered ||
              _gasStationTotalCount != total) {
            setState(() {
              _gasStationFilteredCount = filtered;
              _gasStationTotalCount = total;
            });
          }
        },
      );
    }
  }

  Widget _buildSectionHeader(String title, {bool isCompact = false}) {
    if (isCompact) {
      return const SizedBox(height: 2);
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Text(
        title,
        style: const TextStyle(
          color: Colors.blueGrey,
          fontSize: 11,
          fontWeight: FontWeight.bold,
          letterSpacing: 0.8,
        ),
      ),
    );
  }

  Widget _buildDrawerItem({
    required bool isSelected,
    required IconData icon,
    required IconData activeIcon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    bool isCompact = false,
  }) {
    if (isCompact) {
      return Semantics(
        label: title,
        button: true,
        selected: isSelected,
        child: Tooltip(
          message: title,
          waitDuration: const Duration(milliseconds: 250),
          child: Container(
            margin: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
            decoration: BoxDecoration(
              color: isSelected ? const Color(0xFF1E293B) : Colors.transparent,
              borderRadius: BorderRadius.circular(4),
              border: isSelected
                  ? Border.all(
                      color: Colors.amber.withValues(alpha: 0.35),
                      width: 1,
                    )
                  : null,
            ),
            child: Material(
              color: Colors.transparent,
              borderRadius: BorderRadius.circular(4),
              child: InkWell(
                borderRadius: BorderRadius.circular(4),
                onTap: onTap,
                child: SizedBox(
                  height: 42,
                  child: Center(
                    child: Icon(
                      isSelected ? activeIcon : icon,
                      color: isSelected
                          ? Colors.amber
                          : Colors.blueGrey.shade400,
                      size: 22,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 1.5),
      decoration: BoxDecoration(
        color: isSelected ? const Color(0xFF1E293B) : Colors.transparent,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(4),
        child: ListTile(
          dense: true,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
          leading: Icon(
            isSelected ? activeIcon : icon,
            color: isSelected ? Colors.amber : Colors.blueGrey.shade400,
            size: 22,
          ),
          title: Text(
            title,
            style: TextStyle(
              fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
              color: isSelected ? Colors.white : Colors.white70,
              fontSize: 13.5,
            ),
          ),
          subtitle: Text(
            subtitle,
            style: TextStyle(
              fontSize: 11,
              color: isSelected ? Colors.amber.shade200 : Colors.white38,
            ),
          ),
          selected: isSelected,
          onTap: onTap,
        ),
      ),
    );
  }

  Widget _buildConfigExpansionGroup(AppState state, {bool isCompact = false}) {
    final bool isChildSelected =
        _currentRoot == 2 &&
        (_activeManagementTab == 7 ||
            _activeManagementTab == 6 ||
            _activeManagementTab == 8 ||
            _activeManagementTab == 11 ||
            _activeManagementTab == 13);
    final lowerRoles = state.userRoles.map((r) => r.toLowerCase()).toSet();
    final bool isAdmin =
        (state.currentUsername ?? '').trim().toLowerCase() == 'admin' ||
        lowerRoles.contains('admin');
    final bool isManagerOrAdmin = isAdmin || lowerRoles.contains('manager');
    final bool canManageZaloOa =
        isManagerOrAdmin || lowerRoles.contains('dispatcher');

    if (isCompact) {
      PopupMenuItem<int> buildSubMenuPopupItem({
        required int tabIndex,
        required IconData icon,
        required IconData activeIcon,
        required String title,
      }) {
        final bool isSelected =
            _currentRoot == 2 && _activeManagementTab == tabIndex;
        return PopupMenuItem<int>(
          value: tabIndex,
          height: 40,
          child: Row(
            children: [
              Icon(
                isSelected ? activeIcon : icon,
                size: 18,
                color: isSelected ? Colors.amber : Colors.blueGrey.shade300,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                    color: isSelected ? Colors.amber : Colors.white,
                  ),
                ),
              ),
            ],
          ),
        );
      }

      return Semantics(
        label: "Cấu hình",
        button: true,
        selected: isChildSelected,
        child: Container(
          margin: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
          decoration: BoxDecoration(
            color: isChildSelected
                ? const Color(0xFF162032)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(4),
            border: isChildSelected
                ? Border.all(
                    color: Colors.amber.withValues(alpha: 0.35),
                    width: 1,
                  )
                : null,
          ),
          child: Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(4),
            child: PopupMenuButton<int>(
              tooltip: "Cấu hình",
              padding: EdgeInsets.zero,
              color: const Color(0xFF172338),
              elevation: 6,
              offset: const Offset(56, 0),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
                side: const BorderSide(color: Color(0xFF23324D), width: 1),
              ),
              constraints: const BoxConstraints(minWidth: 230),
              onSelected: _onSelectManagementTab,
              itemBuilder: (context) => [
                buildSubMenuPopupItem(
                  tabIndex: 7,
                  icon: Icons.notifications_active_outlined,
                  activeIcon: Icons.notifications_active,
                  title: "Cấu hình Nhắc nhở nền",
                ),
                if (canManageZaloOa)
                  buildSubMenuPopupItem(
                    tabIndex: 11,
                    icon: Icons.forum_outlined,
                    activeIcon: Icons.forum,
                    title: "Cấu hình Zalo OA",
                  ),
                if (isAdmin)
                  buildSubMenuPopupItem(
                    tabIndex: 6,
                    icon: Icons.verified_user_outlined,
                    activeIcon: Icons.verified_user,
                    title: "Cấu hình Vai trò & Quyền",
                  ),
                if (isManagerOrAdmin)
                  buildSubMenuPopupItem(
                    tabIndex: 8,
                    icon: Icons.psychology_outlined,
                    activeIcon: Icons.psychology,
                    title: "Cấu hình Proxy AI",
                  ),
                if (isManagerOrAdmin)
                  buildSubMenuPopupItem(
                    tabIndex: 13,
                    icon: Icons.download_for_offline_outlined,
                    activeIcon: Icons.download_for_offline,
                    title: "Download Hình ảnh",
                  ),
              ],
              child: SizedBox(
                height: 42,
                child: Center(
                  child: Icon(
                    isChildSelected ? Icons.settings : Icons.settings_outlined,
                    color: isChildSelected
                        ? Colors.amber
                        : Colors.blueGrey.shade400,
                    size: 22,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 1.5),
      decoration: BoxDecoration(
        color: isChildSelected ? const Color(0xFF162032) : Colors.transparent,
        borderRadius: BorderRadius.circular(4),
        border: isChildSelected
            ? Border.all(color: Colors.amber.withValues(alpha: 0.3), width: 1)
            : null,
      ),
      child: Theme(
        data: Theme.of(context).copyWith(
          dividerColor: Colors.transparent,
          hoverColor: Colors.transparent,
        ),
        child: ExpansionTile(
          initiallyExpanded: isChildSelected,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
          collapsedShape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(4),
          ),
          tilePadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 0),
          childrenPadding: EdgeInsets.zero,
          leading: Icon(
            isChildSelected ? Icons.settings : Icons.settings_outlined,
            color: isChildSelected ? Colors.amber : Colors.blueGrey.shade400,
            size: 22,
          ),
          title: Text(
            "Cấu hình",
            style: TextStyle(
              fontWeight: isChildSelected ? FontWeight.bold : FontWeight.w500,
              color: isChildSelected ? Colors.white : Colors.white70,
              fontSize: 13.5,
            ),
          ),
          subtitle: Text(
            "Cấu hình hệ thống vận tải",
            style: TextStyle(
              fontSize: 11,
              color: isChildSelected ? Colors.amber.shade200 : Colors.white38,
            ),
          ),
          iconColor: Colors.amber,
          collapsedIconColor: Colors.blueGrey.shade400,
          children: [
            Container(
              margin: const EdgeInsets.fromLTRB(0, 2, 0, 4),
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
              decoration: BoxDecoration(
                color: const Color(0xFF172338),
                borderRadius: BorderRadius.circular(4),
                border: Border.all(
                  color: const Color(0xFF23324D),
                  width: 1,
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _buildSubConfigItem(
                    isSelected: _currentRoot == 2 && _activeManagementTab == 7,
                    icon: Icons.notifications_active_outlined,
                    activeIcon: Icons.notifications_active,
                    title: "Cấu hình Nhắc nhở nền",
                    subtitle: "GPS, chờ xả bồn, kịch bản",
                    onTap: () => _onSelectManagementTab(7),
                  ),
                  if (canManageZaloOa)
                    _buildSubConfigItem(
                      isSelected:
                          _currentRoot == 2 && _activeManagementTab == 11,
                      icon: Icons.forum_outlined,
                      activeIcon: Icons.forum,
                      title: "Cấu hình Zalo OA",
                      subtitle: "Bật/tắt kết nối, nhóm Zalo OA",
                      onTap: () => _onSelectManagementTab(11),
                    ),
                  if (isAdmin)
                    _buildSubConfigItem(
                      isSelected:
                          _currentRoot == 2 && _activeManagementTab == 6,
                      icon: Icons.verified_user_outlined,
                      activeIcon: Icons.verified_user,
                      title: "Cấu hình Vai trò & Quyền",
                      subtitle: "Nhóm vai trò, Dynamic RBAC",
                      onTap: () => _onSelectManagementTab(6),
                    ),
                  if (isManagerOrAdmin)
                    _buildSubConfigItem(
                      isSelected:
                          _currentRoot == 2 && _activeManagementTab == 8,
                      icon: Icons.psychology_outlined,
                      activeIcon: Icons.psychology,
                      title: "Cấu hình Proxy AI",
                      subtitle: "OpenAI Proxy, Vision, Voice",
                      onTap: () => _onSelectManagementTab(8),
                    ),
                  if (isManagerOrAdmin)
                    _buildSubConfigItem(
                      isSelected:
                          _currentRoot == 2 && _activeManagementTab == 13,
                      icon: Icons.download_for_offline_outlined,
                      activeIcon: Icons.download_for_offline,
                      title: "Download Hình ảnh",
                      subtitle: "Tải ảnh tài xế về máy local",
                      onTap: () => _onSelectManagementTab(13),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSubConfigItem({
    required bool isSelected,
    required IconData icon,
    required IconData activeIcon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 0, vertical: 1.5),
      decoration: BoxDecoration(
        color: isSelected ? const Color(0xFF24344F) : Colors.transparent,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(4),
        child: ListTile(
          dense: true,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 12,
            vertical: 0,
          ),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
          leading: Icon(
            isSelected ? activeIcon : icon,
            color: isSelected ? Colors.amber : Colors.blueGrey.shade400,
            size: 22,
          ),
          title: Text(
            title,
            style: TextStyle(
              fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
              color: isSelected ? Colors.white : Colors.white70,
              fontSize: 13.5,
            ),
          ),
          subtitle: Text(
            subtitle,
            style: TextStyle(
              fontSize: 11,
              color: isSelected ? Colors.amber.shade200 : Colors.white38,
            ),
          ),
          selected: isSelected,
          onTap: onTap,
        ),
      ),
    );
  }
}
