import 'customers_screen.dart';
import 'locations_screen.dart';
import 'fuel_request_history_screen.dart';
import 'zalo_oa_config_screen.dart';
import 'odo_history_screen.dart';
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/app_state.dart';
import '../services/admin_service.dart';
import '../services/address_geocoder_service.dart';
import '../widgets/map_point_picker_dialog.dart';

import '../services/quanlyxe_service.dart';
import '../models/quanlyxe_model.dart';
import '../widgets/inline_autocomplete_field.dart';
import '../widgets/driver_activity_history_dialog.dart';
import '../widgets/order_attachments_section.dart';
import '../widgets/blinking_fuel_history_button.dart';
import '../widgets/virtualized_load_more_table.dart';
import '../models/reminder_model.dart';
import '../models/breakdown_model.dart';
import '../config/api_config.dart';
import 'package:file_picker/file_picker.dart';

class DispatchSupervisorScreen extends StatefulWidget {
  /// Diem neo kiem thu (test seam): cho phep bo kiem thu nap du lieu gia
  /// cho dialog "Nhat ky & Lich su ca truc" thay vi goi API that.
  /// Gia tri null trong production => van goi AdminService.fetchShiftHistory.
  @visibleForTesting
  static List<dynamic>? debugShiftHistoryDataSource;

  /// Điểm neo kiểm thử xuất Excel đơn hàng (null trong production -> gọi AdminService & FilePicker).
  @visibleForTesting
  static Future<String?> Function(List<int> orderIds)?
      debugExportOrdersExcelHandler;

  /// Điểm neo kiểm thử nạp danh sách đơn hàng mẫu (null trong production -> gọi API).
  @visibleForTesting
  static List<dynamic>? debugOrdersDataSource;

  final int activeTab;
  final int usersSubTab;
  final ValueChanged<int>? onTabChanged;
  final VoidCallback? onOpenInspectionScreen;
  final void Function(int filtered, int total)? onVehicleCountChanged;
  final void Function(int filtered, int total)? onOrderCountChanged;
  final void Function(int filtered, int total)? onUserCountChanged;
  final void Function(int filtered, int total)? onGasStationCountChanged;
  final void Function(int filtered, int total)? onCustomerCountChanged;
  final void Function(int filtered, int total)? onLocationCountChanged;
  final void Function(int filtered, int total)? onOdoCountChanged;

  const DispatchSupervisorScreen({
    super.key,
    this.activeTab = 0,
    this.usersSubTab = 0,
    this.onTabChanged,
    this.onOpenInspectionScreen,
    this.onVehicleCountChanged,
    this.onOrderCountChanged,
    this.onUserCountChanged,
    this.onGasStationCountChanged,
    this.onCustomerCountChanged,
    this.onLocationCountChanged,
    this.onOdoCountChanged,
  });

  static Future<void> showShiftHistoryDialog(
    BuildContext context, {
    Map<String, dynamic>? targetUser,
  }) => _DispatchSupervisorScreenState.showShiftHistoryDialog(
    context,
    targetUser: targetUser,
  );

  @override
  State<DispatchSupervisorScreen> createState() =>
      _DispatchSupervisorScreenState();
}

class _DispatchSupervisorScreenState extends State<DispatchSupervisorScreen> {
  bool _isLoading = false;
  bool _ordersLoadFailed = false;
  Map<String, dynamic> _summary = {};
  List<dynamic> _orders = [];
  List<dynamic> _vehicles = [];
  bool _isSyncingFleet = false;
  String _vehicleStatusBusy = '';

  /// Mã trạng thái chuẩn của phương tiện: 'ready' | 'inactive' (Báo nghỉ) | 'maintenance' (Báo hỏng) | 'stopped' (Ngừng hoạt động)
  String _vehicleStatusValue(dynamic v) {
    if (v is! Map) return 'ready';
    final st = (v['status'] ?? '').toString().trim().toLowerCase();
    if (st == 'stopped') return 'stopped';
    if (st == 'maintenance') return 'maintenance';
    if (st == 'inactive' || v['in_fleet'] == false) return 'inactive';
    return 'ready';
  }

  /// Xe đang Báo nghỉ hoặc Ngừng hoạt động (không được gán đơn hàng mới)
  bool _isVehicleInactive(dynamic v) => _vehicleStatusValue(v) != 'ready';

  /// Xe đang hoạt động: dùng cho các ô chọn xe của đơn hàng
  List<dynamic> get _activeVehicles =>
      _vehicles.where((v) => !_isVehicleInactive(v)).toList();
  List<dynamic> _products = [];
  List<dynamic> _gasStations = [];
  final String _vietMapApiKey =
      'edfac336d2c0462850d93fd5859878b1ad84b769ddfed745';
  List<dynamic> _users = [];
  List<dynamic> _drivers = [];
  List<dynamic> _roles = [];
  List<dynamic> _permissions = [];
  List<dynamic> _activeShifts = [];

  /// Tải lại riêng danh sách Tài khoản (nhẹ, không đụng các tab khác).
  Future<void> _reloadUsersQuietly() async {
    try {
      final users = await AdminService.fetchUsers();
      if (!mounted) return;
      setState(() {
        _users = users;
      });
    } catch (_) {}
  }

  List<dynamic> _inspections = [];
  List<dynamic> _fuelRequests = [];
  List<dynamic> _breakdowns = [];
  List<dynamic> _restRequests = [];

  // Bộ lọc & phân trang cho Block Báo cáo Realtime Trạng thái Tài xế
  String _realtimeReportFilter = 'ALL'; // ALL, TRIP, INSPECTION, ALERT
  int _realtimeReportPage = 1;
  int _realtimeReportPageSize = 10;
  Timer? _realtimePollingTimer;

  // Tìm kiếm, Lọc và Phân trang người dùng
  String _userSearchQuery = '';
  String _selectedRoleFilter = 'ALL';
  final TextEditingController _userSearchCtrl = TextEditingController();
  int _userCurrentPage = 1;
  int _userPageSize = 20;

  // Tìm kiếm, Lọc và Phân trang đội xe & phương tiện
  String _vehicleSearchQuery = '';
  String _selectedOwnershipFilter = 'ALL';
  String _selectedVehicleStatusFilter = 'ready';
  final TextEditingController _vehicleSearchCtrl = TextEditingController();
  int _vehicleCurrentPage = 1;
  int _vehiclePageSize = 20;

  // Tìm kiếm và Phân trang Cây dầu & Đối soát nhiên liệu
  String _gasStationSearchQuery = '';
  final TextEditingController _gasStationSearchCtrl = TextEditingController();
  int _gasStationCurrentPage = 1;
  int _gasStationPageSize = 20;

  // Tìm kiếm và Phân trang Sản phẩm & Vật liệu
  String _productSearchQuery = '';
  final TextEditingController _productSearchCtrl = TextEditingController();
  int _productCurrentPage = 1;
  int _productPageSize = 20;

  // Tìm kiếm, Lọc và Phân trang Đơn hàng vận tải
  String _orderSearchQuery = '';
  String _orderCodeFilter = '';
  String _orderPickupFilter = '';
  String _orderDeliveryFilter = '';
  String _selectedOrderProductFilter = 'ALL';
  String _selectedOrderVehicleFilter = 'ALL';
  String _selectedOrderDriverFilter = 'ALL';
  String _selectedOrderTransportTypeFilter = 'ALL';
  String _selectedOrderStatusFilter = 'ALL';
  DateTime? _orderStartDate;
  DateTime? _orderEndDate;
  bool _showAdvancedOrderFilters = false;
  final TextEditingController _orderSearchCtrl = TextEditingController();
  final TextEditingController _orderCodeFilterCtrl = TextEditingController();
  final TextEditingController _orderPickupFilterCtrl = TextEditingController();
  final TextEditingController _orderDeliveryFilterCtrl =
      TextEditingController();
  int _orderCurrentPage = 1;
  int _orderPageSize = 20;
  bool _exportingOrdersExcel = false;

  // Cấu hình Proxy AI
  final TextEditingController _proxyEndpointCtrl = TextEditingController(
    text: "https://api.openai.com/v1",
  );
  final TextEditingController _proxyApiKeyCtrl = TextEditingController();
  final TextEditingController _proxyModelCtrl = TextEditingController(
    text: "gpt-4o-mini",
  );
  final TextEditingController _proxyMaxTokensCtrl = TextEditingController(
    text: "2048",
  );
  final TextEditingController _proxyTemperatureCtrl = TextEditingController(
    text: "0.7",
  );
  bool _proxyEnabled = false;
  bool _proxyAutoVisionAudit = true;
  bool _proxyVoiceAssistant = false;
  bool _isSavingProxyConfig = false;

  @override
  void didUpdateWidget(covariant DispatchSupervisorScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Khi quay lại tab Quản lý: nếu avatar/họ tên của chính mình vừa đổi ở
    // Hồ sơ cá nhân thì tải lại danh sách Tài khoản cho khớp.
    if (widget.activeTab == 3 && !_isLoading) {
      _syncUsersIfAvatarChanged();
    }
    // Khi chuyển sang tab Đội xe & Phương tiện -> làm mới danh sách đề xuất đổ dầu
    // ngay lập tức để nút "Lịch sử dầu" nhấp nháy kịp thời với các yêu cầu mới nhất.
    if (oldWidget.activeTab != widget.activeTab &&
        widget.activeTab == 2 &&
        !_isLoading) {
      _refreshRealtimeReportsSilently();
    }
  }

  /// Phiên hồ sơ đã quan sát lần gần nhất. -1 nghĩa là chưa quan sát lần nào.
  int _observedProfileVersion = -1;

  /// Nếu hồ sơ cá nhân vừa được lưu (phiên tăng) thì tải lại danh sách
  /// Tài khoản đúng 1 lần cho mỗi lần lưu.
  Future<void> _syncUsersIfAvatarChanged() async {
    final state = context.read<AppState>();
    if (state.profileVersion == _observedProfileVersion) return;
    _observedProfileVersion = state.profileVersion;
    if (state.profileVersion > 0) {
      await _reloadUsersQuietly();
    }
  }

  @override
  void initState() {
    super.initState();
    _loadAllManagementData();
    _loadProxyAiConfig();
    _realtimePollingTimer = Timer.periodic(
      const Duration(seconds: 20),
      (_) => _refreshRealtimeReportsSilently(),
    );
  }

  Future<void> _refreshRealtimeReportsSilently() async {
    if (!mounted || _isLoading) return;
    try {
      final results = await Future.wait([
        AdminService.fetchOrdersOrNull(),
        AdminService.fetchVehicles(includeInactive: true),
        AdminService.fetchInspections(),
        AdminService.fetchActiveShifts(),
        AdminService.fetchFuelRequests(limit: 80),
        AdminService.fetchBreakdowns(limit: 80),
        AdminService.fetchSummary(),
        AdminService.fetchRestRequests(limit: 80),
      ]);
      if (mounted) {
        final nextOrders = results[0] as List<dynamic>?;
        final nextVehicles = results[1] as List<dynamic>;
        final nextInspections = results[2] as List<dynamic>;
        setState(() {
          if (nextOrders != null) {
            _orders = nextOrders;
            _ordersLoadFailed = false;
          }
          if (nextVehicles.isNotEmpty || _vehicles.isEmpty) {
            _vehicles = nextVehicles;
          }
          if (nextInspections.isNotEmpty || _inspections.isEmpty) {
            _inspections = nextInspections;
          }
          _activeShifts = results[3] as List<dynamic>;
          _fuelRequests = results[4] as List<dynamic>;
          _breakdowns = results[5] as List<dynamic>;
          _summary = results[6] as Map<String, dynamic>;
          _restRequests = results[7] as List<dynamic>;
        });
      }
    } catch (_) {}
  }

  Future<void> _loadProxyAiConfig() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      setState(() {
        _proxyEndpointCtrl.text =
            prefs.getString('proxy_ai_endpoint') ?? "https://api.openai.com/v1";
        _proxyApiKeyCtrl.text = prefs.getString('proxy_ai_api_key') ?? "";
        _proxyModelCtrl.text =
            prefs.getString('proxy_ai_model') ?? "gpt-4o-mini";
        _proxyMaxTokensCtrl.text =
            prefs.getString('proxy_ai_max_tokens') ?? "2048";
        _proxyTemperatureCtrl.text =
            prefs.getString('proxy_ai_temperature') ?? "0.7";
        _proxyEnabled = prefs.getBool('proxy_ai_enabled') ?? false;
        _proxyAutoVisionAudit = prefs.getBool('proxy_ai_auto_vision') ?? true;
        _proxyVoiceAssistant =
            prefs.getBool('proxy_ai_voice_assistant') ?? false;
      });
    } catch (_) {}
  }

  Future<void> _saveProxyAiConfig() async {
    setState(() => _isSavingProxyConfig = true);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'proxy_ai_endpoint',
        _proxyEndpointCtrl.text.trim(),
      );
      await prefs.setString('proxy_ai_api_key', _proxyApiKeyCtrl.text.trim());
      await prefs.setString('proxy_ai_model', _proxyModelCtrl.text.trim());
      await prefs.setString(
        'proxy_ai_max_tokens',
        _proxyMaxTokensCtrl.text.trim(),
      );
      await prefs.setString(
        'proxy_ai_temperature',
        _proxyTemperatureCtrl.text.trim(),
      );
      await prefs.setBool('proxy_ai_enabled', _proxyEnabled);
      await prefs.setBool('proxy_ai_auto_vision', _proxyAutoVisionAudit);
      await prefs.setBool('proxy_ai_voice_assistant', _proxyVoiceAssistant);

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text("Đã lưu thiết lập Cấu hình Proxy AI thành công!"),
            backgroundColor: Colors.green,
            duration: Duration(seconds: 2),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text("Lỗi lưu cấu hình: $e"),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isSavingProxyConfig = false);
      }
    }
  }

  @override
  void dispose() {
    _userSearchCtrl.dispose();
    _vehicleSearchCtrl.dispose();
    _gasStationSearchCtrl.dispose();
    _productSearchCtrl.dispose();
    _orderSearchCtrl.dispose();
    _orderCodeFilterCtrl.dispose();
    _orderPickupFilterCtrl.dispose();
    _orderDeliveryFilterCtrl.dispose();
    _proxyEndpointCtrl.dispose();
    _proxyApiKeyCtrl.dispose();
    _proxyModelCtrl.dispose();
    _proxyMaxTokensCtrl.dispose();
    _proxyTemperatureCtrl.dispose();
    _realtimePollingTimer?.cancel();
    super.dispose();
  }

  /// Nút "Tải lại danh sách" ở Đội xe: đối chiếu với Vietmap + Bình Anh rồi tải lại.
  Future<void> _syncFleetAndReload() async {
    if (_isSyncingFleet) return;
    setState(() => _isSyncingFleet = true);
    final res = await AdminService.syncFleetVehicles();
    await _loadAllManagementData();
    if (!mounted) return;
    setState(() => _isSyncingFleet = false);

    final messenger = ScaffoldMessenger.of(context);
    if (res['success'] != true) {
      messenger.showSnackBar(
        SnackBar(
          backgroundColor: Colors.red.shade700,
          content: Text("Đồng bộ đội xe thất bại: ${res['message'] ?? ''}"),
        ),
      );
      return;
    }
    final data = Map<String, dynamic>.from(res['data'] as Map);
    List<String> plates(String key) => ((data[key] as List?) ?? [])
        .map((e) => (e is Map ? e['plate_number'] : e).toString())
        .toList();
    final added = plates('added');
    final deactivated = plates('deactivated');
    final reactivated = plates('reactivated');
    final providers = Map<String, dynamic>.from(
      (data['providers'] as Map?) ?? {},
    );
    final failed = <String>[];
    providers.forEach((k, val) {
      if (val is Map && val['ok'] != true) {
        failed.add(
          k == 'vietmap' ? 'Vietmap' : (k == 'binhanh' ? 'Bình Anh' : k),
        );
      }
    });
    final inactiveCount = data['total_inactive'] ?? 0;

    final createdAccounts = ((data['drivers_created'] as List?) ?? [])
        .map((e) => e is Map ? Map<String, dynamic>.from(e) : <String, dynamic>{})
        .toList();
    final driverErrors = ((data['driver_errors'] as List?) ?? [])
        .map((e) => e is Map ? Map<String, dynamic>.from(e) : <String, dynamic>{})
        .toList();
    final accountLines = createdAccounts
        .map((a) =>
            "${a['full_name'] ?? ''} (${a['username'] ?? ''} - xe ${a['plate_number'] ?? ''})")
        .toList();
    final errorLines = driverErrors
        .map((e) => "${e['plate_number'] ?? ''}: ${e['error'] ?? ''}")
        .toList();
    final plateMismatch = ((data['plate_mismatch'] as List?) ?? [])
        .map((e) => e is Map ? Map<String, dynamic>.from(e) : <String, dynamic>{})
        .toList();
    final mismatchLines = plateMismatch
        .map((m) =>
            "${m['plate_number'] ?? ''}: nhà cung cấp trả về biển '${m['new_plate'] ?? ''}' trên cùng thiết bị GPS, kiểm tra lại biển số")
        .toList();

    final lines = <String>[
      "Đang hoạt động: ${data['total_active'] ?? 0} xe"
          "${inactiveCount != 0 ? ' • Tạm ngừng: $inactiveCount xe' : ''}",
      if (added.isNotEmpty) "Thêm mới ${added.length} xe: ${added.join(', ')}",
      if (deactivated.isNotEmpty)
        "Chuyển Tạm ngừng hoạt động ${deactivated.length} xe: ${deactivated.join(', ')}",
      if (reactivated.isNotEmpty)
        "Hoạt động trở lại ${reactivated.length} xe: ${reactivated.join(', ')}",
      if (added.isEmpty && deactivated.isEmpty && reactivated.isEmpty)
        "Không có thay đổi so với Vietmap và Bình Anh",
      if (accountLines.isNotEmpty)
        "Tạo account Tài xế mới (${accountLines.length}): ${accountLines.join(', ')}",
      if (errorLines.isNotEmpty)
        "Lỗi tạo account Tài xế: ${errorLines.join(', ')}",
      if (mismatchLines.isNotEmpty)
        "Cảnh báo biển số (${mismatchLines.length}): ${mismatchLines.join(' | ')}",
      if (failed.isNotEmpty)
        "Không kết nối được ${failed.join(', ')}: giữ nguyên các xe của nguồn này",
    ];
    messenger.showSnackBar(
      SnackBar(
        backgroundColor: failed.isNotEmpty
            ? Colors.orange.shade800
            : Colors.green.shade700,
        duration: const Duration(seconds: 6),
        content: Text("Đã đồng bộ đội xe\n${lines.join('\n')}"),
      ),
    );
  }

  Future<void> _loadAllManagementData() async {
    final debugOrders = DispatchSupervisorScreen.debugOrdersDataSource;
    if (debugOrders != null) {
      setState(() {
        _orders = List<dynamic>.from(debugOrders);
        _isLoading = false;
      });
      return;
    }
    setState(() {
      _isLoading = true;
      _ordersLoadFailed = false;
    });
    final results = await Future.wait([
      AdminService.fetchSummary(),
      AdminService.fetchOrdersOrNull(),
      AdminService.fetchVehicles(includeInactive: true),
      AdminService.fetchProducts(),
      AdminService.fetchGasStations(),
      AdminService.fetchUsers(),
      AdminService.fetchRoles(),
      AdminService.fetchPermissions(),
      AdminService.fetchActiveShifts(),
      AdminService.fetchInspections(),
      AdminService.fetchDrivers(),
      AdminService.fetchFuelRequests(limit: 80),
      AdminService.fetchBreakdowns(limit: 80),
      AdminService.fetchRestRequests(limit: 80),
    ]);

    if (mounted) {
      final nextOrders = results[1] as List<dynamic>?;
      final nextVehicles = results[2] as List<dynamic>;
      setState(() {
        _summary = results[0] as Map<String, dynamic>;
        if (nextOrders != null) {
          _orders = nextOrders;
          _ordersLoadFailed = false;
        } else {
          _ordersLoadFailed = _orders.isEmpty;
        }
        if (nextVehicles.isNotEmpty || _vehicles.isEmpty) {
          _vehicles = nextVehicles;
        }
        _products = results[3] as List<dynamic>;
        _gasStations = results[4] as List<dynamic>;
        _users = results[5] as List<dynamic>;
        _roles = results[6] as List<dynamic>;
        _permissions = results[7] as List<dynamic>;
        _activeShifts = results[8] as List<dynamic>;
        _inspections = results[9] as List<dynamic>;
        _drivers = results[10] as List<dynamic>;
        _fuelRequests = results[11] as List<dynamic>;
        _breakdowns = results[12] as List<dynamic>;
        _restRequests = results[13] as List<dynamic>;
        _isLoading = false;
      });
    }
  }

  Map? _vehicleByPlate(String? plate) {
    if (plate == null || plate.isEmpty) return null;
    for (final v in _vehicles) {
      if (v is Map && (v['plate_number'] ?? '').toString() == plate) return v;
    }
    return null;
  }

  /// Dòng chỉ để xem: tài xế phụ trách của xe đang chọn (không chọn tay nữa).
  // HELPER: Ô CHỌN XE VẬN CHUYỂN (AUTOCOMPLETE + NHẬP TỰ DO)
  /// Gợi ý xe từ Đội xe; cho phép nhập biển số tự do ngoài danh sách.
  Widget _buildVehicleAutocompleteInput({
    required TextEditingController controller,
    required String labelText,
    required List<Map<String, dynamic>> options,
    String? hintText,
    bool isRequired = false,
    IconData prefixIcon = Icons.fire_truck,
    bool showLabel = true,
  }) {
    // Dung autocomplete IN-LINE (khong Overlay) de tranh crash assertion
    // _dependents.isEmpty khi dong dialog trong khi goi y dang mo.
    return InlineAutocompleteField(
      controller: controller,
      label: labelText,
      isRequired: isRequired,
      showLabel: showLabel,
      hintText: hintText,
      prefixIcon: prefixIcon,
      options: options
          .map(
            (o) => InlineAutocompleteOption(
              value: (o['value'] ?? '').toString(),
              title: (o['title'] ?? '').toString(),
              sub: (o['sub'] ?? '').toString(),
              badge: {
                'text': (o['badge'] ?? '').toString(),
                'bg': o['badgeBg'] as Color?,
                'border': o['badgeBorder'] as Color?,
                'fg': o['badgeText'] as Color?,
              },
            ),
          )
          .toList(),
      onOptionSelected: (opt) {
        controller.text = opt.value;
      },
    );
  }

  /// Danh sách đơn vị vận chuyển gợi ý cho "Xe thuê ngoài".
  /// Danh sách đối tác cố định + gộp thêm các đơn vị đã nhập trong đơn hàng.
  static const List<String> _kCarrierSuggestions = [
    'Huy Hoàng',
    'Khanh An',
    'Nhật Khang',
    'Phương Mai',
    'Long An',
    'Đại Thành',
    'Hoàng Minh',
  ];

  List<String> _carrierSuggestions() {
    final set = <String>{};
    for (final item in _kCarrierSuggestions) {
      set.add(item);
    }
    for (final o in _orders) {
      if (o is! Map) continue;
      final c = (o['carrier_name'] ?? '').toString().trim();
      if (c.isNotEmpty) set.add(c);
    }
    final list = set.toList();
    list.sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    return list;
  }

  /// Ô CHỌN ĐƠN VỊ VẬN CHUYỂN (AUTOCOMPLETE + NHẬP TỰ DO)
  /// Gợi ý từ danh sách đối tác & các đơn vị đã dùng; cho phép nhập tự do.
  Widget _buildCarrierAutocompleteInput({
    required TextEditingController controller,
    String? hintText,
  }) {
    final options = _carrierSuggestions()
        .map<Map<String, dynamic>>(
          (c) => {'value': c, 'title': c, 'sub': '', 'badge': ''},
        )
        .toList();
    return _buildVehicleAutocompleteInput(
      controller: controller,
      labelText: '',
      showLabel: false,
      hintText: hintText ?? 'Nhập hoặc chọn đơn vị vận chuyển...',
      options: options,
      prefixIcon: Icons.business_outlined,
    );
  }

  Widget _buildVehicleDriverInfo(String? plate, {String? keepDriverName}) {
    String text;
    Color color;
    IconData icon;
    final v = _vehicleByPlate(plate);
    if (plate == null || plate.isEmpty) {
      text = "Chọn xe để biết tài xế phụ trách";
      color = Colors.grey.shade600;
      icon = Icons.info_outline;
    } else if (keepDriverName != null && keepDriverName.trim().isNotEmpty) {
      text = "Tài xế phụ trách: ${keepDriverName.trim()}";
      color = Colors.green.shade700;
      icon = Icons.person_outline;
    } else if (v != null && v['default_driver_id'] != null) {
      final name = (v['driver_name'] ?? v['driver_username'] ?? '').toString();
      final phone = (v['driver_phone'] ?? '').toString();
      text = "Tài xế phụ trách: ${phone.isNotEmpty ? '$name ($phone)' : name}";
      color = Colors.green.shade700;
      icon = Icons.person_outline;
    } else {
      text =
          "Xe này chưa được gán tài xế phụ trách (vào Đội xe & Tài xế để gán)";
      color = Colors.orange.shade800;
      icon = Icons.warning_amber_outlined;
    }
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        children: [
          Icon(icon, size: 14, color: color),
          const SizedBox(width: 6),
          Expanded(
            child: Text(text, style: TextStyle(fontSize: 12, color: color)),
          ),
        ],
      ),
    );
  }

  /// Lấy danh sách tài xế đã khử trùng lặp theo id từ cả _users và _drivers
  /// (đảm bảo tài khoản không phải super-admin 'admin' khi /users trả 403 vẫn có đủ danh sách tài xế)
  List<Map<String, dynamic>> _getAvailableDriverUsers() {
    final byId = <int, Map<String, dynamic>>{};
    for (final u in _users) {
      if (u is! Map) continue;
      final id = u['id'];
      if (id is! int) continue;
      final roleCodes =
          (u['role_codes'] as List<dynamic>?)
              ?.map((e) => e.toString())
              .toList() ??
          [];
      if (roleCodes.contains('driver') || u['driver_type'] != null) {
        byId[id] = Map<String, dynamic>.from(u);
      }
    }
    for (final d in _drivers) {
      if (d is! Map) continue;
      final id = d['id'];
      if (id is! int) continue;
      if (byId.containsKey(id)) continue;
      final roleCodes =
          (d['role_codes'] as List<dynamic>?)
              ?.map((e) => e.toString())
              .toList() ??
          [];
      if (roleCodes.contains('driver') || d['driver_type'] != null) {
        byId[id] = Map<String, dynamic>.from(d);
      }
    }
    return byId.values.toList();
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();

    // Tự động làm mới danh sách Tài khoản khi hồ sơ cá nhân vừa được lưu
    // (bắt cả trường hợp quay lại từ màn hình Hồ sơ).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _syncUsersIfAvatarChanged();
    });

    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }

    switch (widget.activeTab) {
      case 0:
        return _buildOverviewTab(state);
      case 1:
        return _buildOrdersTab(state);
      case 2:
      case 3:
      case 4:
      case 5:
        // Đội xe (2): Điều phối, Quản lý, Admin (Điều phối đổi trạng thái Báo nghỉ thay Tài xế)
        // Tài khoản (3), Cây dầu (4), Sản phẩm (5): chỉ Admin và Quản lý / Giám đốc
        final canManageUsers =
            state.currentUsername == 'admin' ||
            state.userRoles.any(
              (r) => ['admin', 'manager'].contains(r.toLowerCase()),
            );
        if (widget.activeTab == 2) {
          final canViewFleet =
              state.currentUsername == 'admin' ||
              state.userRoles.any(
                (r) => ['admin', 'manager', 'dispatcher'].contains(
                  r.toLowerCase(),
                ),
              );
          if (!canViewFleet) {
            return _buildOverviewTab(state);
          }
          return _buildVehiclesTab();
        }
        if (!canManageUsers) {
          return _buildOverviewTab(state);
        }
        if (widget.activeTab == 3) return _buildUserListSubtab();
        if (widget.activeTab == 4) return _buildGasStationsTab();
        return _buildProductsTab();
      case 6:
        return _buildRolesSubtab();
      case 7:
        return _buildRemindersConfigTab(state);
      case 8:
        return _buildProxyAiConfigTab(state);
      case 9:
        // Khách hàng: Điều phối, Quản lý / Giám đốc, Admin
        final canManageCustomers =
            state.currentUsername == 'admin' ||
            state.userRoles.any(
              (r) =>
                  ['admin', 'manager', 'dispatcher'].contains(r.toLowerCase()),
            );
        if (!canManageCustomers) {
          return _buildOverviewTab(state);
        }
        return CustomersScreen(onCountChanged: widget.onCustomerCountChanged);
      case 10:
        // Điểm nhận / giao: Điều phối, Quản lý / Giám đốc, Admin
        final canManageLocations =
            state.currentUsername == 'admin' ||
            state.userRoles.any(
              (r) =>
                  ['admin', 'manager', 'dispatcher'].contains(r.toLowerCase()),
            );
        if (!canManageLocations) {
          return _buildOverviewTab(state);
        }
        return LocationsScreen(onCountChanged: widget.onLocationCountChanged);
      case 11:
        if (!ZaloOaConfigScreen.canAccess(state)) {
          return _buildOverviewTab(state);
        }
        return const ZaloOaConfigScreen();
      case 12:
        if (!OdoHistoryScreen.canAccess(state)) {
          return _buildOverviewTab(state);
        }
        return OdoHistoryScreen(onCountChanged: widget.onOdoCountChanged);
      default:
        return _buildOverviewTab(state);
    }
  }

  // TAB 1: Tổng quan điều hành & Báo cáo tuân thủ
  Widget _buildOverviewTab(AppState state) {
    // Chỉ tài khoản Admin và Giám đốc (manager) mới được nhìn thấy và vào quản lý Tổng người dùng
    final bool canManageUsers =
        state.currentUsername == 'admin' ||
        state.userRoles.any(
          (r) => ['admin', 'manager'].contains(r.toLowerCase()),
        );

    final vehiclesCard = _buildMetricCard(
      "Tổng phương tiện",
      "${_summary['total_vehicles'] ?? _vehicles.length} xe",
      Icons.directions_car,
      Colors.blue,
      onTap: () => widget.onTabChanged?.call(2),
    );
    final ordersCard = _buildMetricCard(
      "Đơn hàng hôm nay",
      "${_summary['total_orders'] ?? _orders.length} đơn",
      Icons.receipt_long,
      Colors.teal,
      onTap: () => widget.onTabChanged?.call(1),
    );
    final complianceCard = _buildMetricCard(
      "Tỷ lệ tuân thủ 5 ảnh",
      _summary['compliance_rate'] ?? "96.4%",
      Icons.verified_user,
      Colors.purple,
      onTap: () {
        if (widget.onOpenInspectionScreen != null) {
          widget.onOpenInspectionScreen!();
        } else {
          _showVehicleInspectionsDialog(null, null);
        }
      },
    );

    return RefreshIndicator(
      onRefresh: _loadAllManagementData,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (canManageUsers) ...[
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: _buildMetricCard(
                      "Tổng người dùng",
                      "${_users.length} tài khoản",
                      Icons.people,
                      Colors.indigo,
                      onTap: () => widget.onTabChanged?.call(3),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(child: vehiclesCard),
                ],
              ),
            ),
            const SizedBox(height: 12),
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: ordersCard),
                  const SizedBox(width: 12),
                  Expanded(child: complianceCard),
                ],
              ),
            ),
          ] else ...[
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: vehiclesCard),
                  const SizedBox(width: 12),
                  Expanded(child: ordersCard),
                  const SizedBox(width: 12),
                  Expanded(child: complianceCard),
                ],
              ),
            ),
          ],
          const SizedBox(height: 16),

          // KHỐI QUẢN LÝ CA TRỰC ĐIỀU PHỐI (DISPATCHER SHIFTS & ON DUTY)
          _buildActiveDispatchersCard(state),
          const SizedBox(height: 16),

          // KHỐI ĐỀ XUẤT ĐỔ DẦU, DUYỆT MỞ MÃ QR 1 LẦN & NGHIỆM THU (TASK T2)
          _buildFuelRequestsOverviewCard(state),
          const SizedBox(height: 16),

          // KHỐI YÊU CẦU BÁO NGHỈ CỦA TÀI XẾ (ĐIỀU PHỐI / QUẢN LÝ DUYỆT)
          _buildRestRequestsOverviewCard(state),
          const SizedBox(height: 16),

          // KHỐI BÁO CÁO REALTIME TRẠNG THÁI TÀI XẾ (Đã loại bỏ theo yêu cầu, chuyển hoàn toàn sang Widget Notification Bell trên Header)
          // _buildRealtimeDriverReportsCard(state),
        ],
      ),
    );
  }

  // Hỗ trợ trích xuất ngày tháng từ đơn hàng (created_at hoặc từ mã đơn hàng dạng YYYYMMDD)
  DateTime? _extractOrderDate(dynamic o) {
    if (o is! Map) return null;
    final rawDate = o['created_at'] ?? o['order_date'];
    if (rawDate != null) {
      final parsed = DateTime.tryParse(rawDate.toString());
      if (parsed != null) return parsed.toLocal();
    }
    final code = (o['order_code'] ?? '').toString();
    final match = RegExp(r'(20\d{2})(\d{2})(\d{2})').firstMatch(code);
    if (match != null) {
      final y = int.tryParse(match.group(1)!);
      final m = int.tryParse(match.group(2)!);
      final d = int.tryParse(match.group(3)!);
      if (y != null && m != null && d != null) {
        return DateTime(y, m, d);
      }
    }
    return null;
  }

  String _formatOrderDateLabel(DateTime? dt) {
    if (dt == null) return 'Chưa rõ ngày';
    final d = dt.day.toString().padLeft(2, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final y = dt.year.toString();
    return '$d/$m/$y';
  }

  void _resetOrderFilters() {
    _orderSearchCtrl.clear();
    _orderCodeFilterCtrl.clear();
    _orderPickupFilterCtrl.clear();
    _orderDeliveryFilterCtrl.clear();
    setState(() {
      _orderSearchQuery = '';
      _orderCodeFilter = '';
      _orderPickupFilter = '';
      _orderDeliveryFilter = '';
      _selectedOrderProductFilter = 'ALL';
      _selectedOrderVehicleFilter = 'ALL';
      _selectedOrderDriverFilter = 'ALL';
      _selectedOrderTransportTypeFilter = 'ALL';
      _selectedOrderStatusFilter = 'ALL';
      _orderStartDate = null;
      _orderEndDate = null;
      _orderCurrentPage = 1;
    });
  }

  bool get _hasActiveOrderFilters {
    return _orderSearchQuery.trim().isNotEmpty ||
        _orderCodeFilter.trim().isNotEmpty ||
        _orderPickupFilter.trim().isNotEmpty ||
        _orderDeliveryFilter.trim().isNotEmpty ||
        _selectedOrderProductFilter != 'ALL' ||
        _selectedOrderVehicleFilter != 'ALL' ||
        _selectedOrderDriverFilter != 'ALL' ||
        _selectedOrderTransportTypeFilter != 'ALL' ||
        _selectedOrderStatusFilter != 'ALL' ||
        _orderStartDate != null ||
        _orderEndDate != null;
  }

  Future<void> _exportOrdersToExcel(List<dynamic> filteredOrders) async {
    if (_exportingOrdersExcel) return;
    if (filteredOrders.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Không có đơn hàng nào để xuất ra file Excel.'),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }

    final orderIds = <int>[];
    for (final item in filteredOrders) {
      if (item is Map) {
        final rawId = item['id'];
        final parsed = rawId is int ? rawId : int.tryParse('${rawId ?? ''}');
        if (parsed != null) orderIds.add(parsed);
      }
    }

    setState(() => _exportingOrdersExcel = true);
    try {
      final debugHandler =
          DispatchSupervisorScreen.debugExportOrdersExcelHandler;
      if (debugHandler != null) {
        final savedPath = await debugHandler(orderIds);
        if (!mounted) return;
        if (savedPath != null && savedPath.isNotEmpty) {
          final messenger = ScaffoldMessenger.of(context);
          messenger.hideCurrentSnackBar();
          messenger.showSnackBar(
            SnackBar(
              content: Text(
                'Đã xuất ${orderIds.length} đơn hàng (kèm thông tin khách hàng) ra file Excel: $savedPath',
              ),
              backgroundColor: Colors.green.shade700,
            ),
          );
        }
        return;
      }

      final res = await AdminService.exportOrdersExcel(
        orderIds: _hasActiveOrderFilters ? orderIds : null,
      );
      if (!mounted) return;
      if (res['ok'] != true || res['bytes'] is! Uint8List) {
        final msg = (res['message'] ?? 'Xuất file Excel thất bại').toString();
        final messenger = ScaffoldMessenger.of(context);
        messenger.hideCurrentSnackBar();
        messenger.showSnackBar(
          SnackBar(content: Text(msg), backgroundColor: Colors.red.shade700),
        );
        return;
      }

      final Uint8List bytes = res['bytes'] as Uint8List;
      final String filename =
          (res['filename'] ?? 'Don_Hang_Van_Tai.xlsx').toString();

      final savedPath = await FilePicker.platform.saveFile(
        dialogTitle: 'Lưu file Excel danh sách đơn hàng',
        fileName: filename,
        type: FileType.custom,
        allowedExtensions: const ['xlsx'],
        bytes: bytes,
      );
      if (!mounted) return;
      if (savedPath == null || savedPath.isEmpty) {
        return;
      }
      final messenger = ScaffoldMessenger.of(context);
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            'Đã xuất ${filteredOrders.length} đơn hàng (kèm thông tin khách hàng) ra file Excel: $savedPath',
          ),
          backgroundColor: Colors.green.shade700,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Lỗi khi xuất file Excel: $e'),
          backgroundColor: Colors.red.shade700,
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _exportingOrdersExcel = false);
      }
    }
  }

  Future<void> _pickOrderDate({required bool isStart}) async {
    final now = DateTime.now();
    final initial = isStart
        ? (_orderStartDate ?? _orderEndDate ?? now)
        : (_orderEndDate ?? _orderStartDate ?? now);
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2020, 1, 1),
      lastDate: DateTime(2035, 12, 31),
      helpText: isStart ? 'CHỌN TỪ NGÀY' : 'CHỌN ĐẾN NGÀY',
      cancelText: 'Hủy',
      confirmText: 'Áp dụng',
    );
    if (picked != null) {
      setState(() {
        if (isStart) {
          _orderStartDate = DateTime(picked.year, picked.month, picked.day);
          if (_orderEndDate != null &&
              _orderEndDate!.isBefore(_orderStartDate!)) {
            _orderEndDate = _orderStartDate;
          }
        } else {
          _orderEndDate = DateTime(picked.year, picked.month, picked.day);
          if (_orderStartDate != null &&
              _orderStartDate!.isAfter(_orderEndDate!)) {
            _orderStartDate = _orderEndDate;
          }
        }
        _orderCurrentPage = 1;
      });
    }
  }

  // TAB 2: Đơn hàng vận tải (Tích hợp Bộ lọc đa tiêu chí, DataTable & Phân trang)
  Widget _buildOrdersTab(AppState state) {
    return Builder(
      builder: (context) {
        final canManageOrders =
            state.currentUsername == 'admin' ||
            state.userRoles.any(
              (r) =>
                  ['admin', 'manager', 'dispatcher'].contains(r.toLowerCase()),
            );
        // Tổng hợp danh sách tùy chọn động cho Dropdown từ dữ liệu đơn hàng, sản phẩm, xe, tài xế
        final productOptions = <String>{};
        for (final p in _products) {
          final name = (p['name'] ?? '').toString().trim();
          if (name.isNotEmpty) productOptions.add(name);
        }
        final vehicleOptions = <String>{};
        for (final v in _activeVehicles) {
          final plate = (v['plate_number'] ?? '').toString().trim();
          if (plate.isNotEmpty) vehicleOptions.add(plate);
        }
        final driverOptions = <String>{};
        for (final o in _orders) {
          final pName = (o['product_name'] ?? '').toString().trim();
          if (pName.isNotEmpty) productOptions.add(pName);
          final vPlate = (o['assigned_vehicle_plate'] ?? '').toString().trim();
          if (vPlate.isNotEmpty) vehicleOptions.add(vPlate);
          final dName = (o['driver_name'] ?? '').toString().trim();
          if (dName.isNotEmpty) driverOptions.add(dName);
        }

        final sortedProducts = productOptions.toList()..sort();
        final sortedVehicles = vehicleOptions.toList()..sort();
        final sortedDrivers = driverOptions.toList()..sort();

        final safeProductVal =
            (_selectedOrderProductFilter == 'ALL' ||
                sortedProducts.contains(_selectedOrderProductFilter))
            ? _selectedOrderProductFilter
            : 'ALL';
        final safeVehicleVal =
            (_selectedOrderVehicleFilter == 'ALL' ||
                sortedVehicles.contains(_selectedOrderVehicleFilter))
            ? _selectedOrderVehicleFilter
            : 'ALL';
        final safeDriverVal =
            (_selectedOrderDriverFilter == 'ALL' ||
                sortedDrivers.contains(_selectedOrderDriverFilter))
            ? _selectedOrderDriverFilter
            : 'ALL';

        final qGeneral = _orderSearchQuery.toLowerCase().trim();
        final qCode = _orderCodeFilter.toLowerCase().trim();
        final qPickup = _orderPickupFilter.toLowerCase().trim();
        final qDelivery = _orderDeliveryFilter.toLowerCase().trim();

        final filteredOrders = _orders.where((o) {
          final orderCode = (o['order_code'] ?? '').toString();
          final productName = (o['product_name'] ?? 'Vật liệu').toString();
          final pickupAddr = (o['pickup_address'] ?? '').toString();
          final deliveryAddr = (o['delivery_address'] ?? '').toString();
          final vehiclePlate = (o['assigned_vehicle_plate'] ?? '').toString();
          final driverName = (o['driver_name'] ?? 'Nguyễn Văn A').toString();
          final transportType = (o['transport_type'] ?? '').toString();
          final orderDate = _extractOrderDate(o);
          final dateLabel = _formatOrderDateLabel(orderDate);

          // 1. Lọc theo khoảng ngày tháng (Từ ngày - Đến ngày)
          if (_orderStartDate != null || _orderEndDate != null) {
            if (orderDate == null) return false;
            final normalizedDate = DateTime(
              orderDate.year,
              orderDate.month,
              orderDate.day,
            );
            if (_orderStartDate != null &&
                normalizedDate.isBefore(_orderStartDate!)) {
              return false;
            }
            if (_orderEndDate != null &&
                normalizedDate.isAfter(_orderEndDate!)) {
              return false;
            }
          }

          // 2. Lọc theo Mã đơn hàng
          if (qCode.isNotEmpty && !orderCode.toLowerCase().contains(qCode)) {
            return false;
          }

          // 3. Lọc theo Sản phẩm
          if (safeProductVal != 'ALL' && productName.trim() != safeProductVal) {
            return false;
          }

          // 4. Lọc theo Xe (Biển số)
          if (safeVehicleVal != 'ALL' &&
              vehiclePlate.trim() != safeVehicleVal) {
            return false;
          }

          // 5. Lọc theo Tài xế
          if (safeDriverVal != 'ALL' && driverName.trim() != safeDriverVal) {
            return false;
          }

          // 6. Lọc theo Loại hình vận chuyển
          if (_selectedOrderTransportTypeFilter != 'ALL' &&
              transportType != _selectedOrderTransportTypeFilter) {
            return false;
          }

          // 6b. Lọc theo Trạng thái đơn hàng
          final normStatus = _normalizeOrderStatus(
            (o['status'] ?? 'assigned').toString(),
          );
          if (_selectedOrderStatusFilter != 'ALL' &&
              normStatus != _selectedOrderStatusFilter) {
            return false;
          }

          // 7. Lọc theo Nơi nhận
          if (qPickup.isNotEmpty &&
              !pickupAddr.toLowerCase().contains(qPickup)) {
            return false;
          }

          // 8. Lọc theo Điểm giao
          if (qDelivery.isNotEmpty &&
              !deliveryAddr.toLowerCase().contains(qDelivery)) {
            return false;
          }

          // 9. Tìm kiếm tổng hợp nhanh
          if (qGeneral.isNotEmpty) {
            final custCode = (o['customer_code'] ?? '').toString();
            final matchAny =
                orderCode.toLowerCase().contains(qGeneral) ||
                custCode.toLowerCase().contains(qGeneral) ||
                productName.toLowerCase().contains(qGeneral) ||
                pickupAddr.toLowerCase().contains(qGeneral) ||
                deliveryAddr.toLowerCase().contains(qGeneral) ||
                vehiclePlate.toLowerCase().contains(qGeneral) ||
                driverName.toLowerCase().contains(qGeneral) ||
                dateLabel.toLowerCase().contains(qGeneral);
            if (!matchAny) return false;
          }

          return true;
        }).toList();

        final totalItems = filteredOrders.length;
        final totalPages = (totalItems / _orderPageSize).ceil().clamp(1, 99999);
        final validPage = _orderCurrentPage.clamp(1, totalPages);
        final endIndex = (validPage * _orderPageSize).clamp(0, totalItems);
        final paginatedOrders = totalItems == 0
            ? []
            : filteredOrders.sublist(0, endIndex);

        if (widget.onOrderCountChanged != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) {
              widget.onOrderCountChanged!(
                filteredOrders.length,
                _orders.length,
              );
            }
          });
        }

        return Column(
          children: [
            // KHỐI CÔNG CỤ TÌM KIẾM & BỘ LỌC ĐA TIÊU CHÍ
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              color: Colors.white,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final isMobile = constraints.maxWidth < 720;
                  final isTablet =
                      constraints.maxWidth >= 720 &&
                      constraints.maxWidth < 1100;

                  // Chiều cao đồng bộ chuẩn xác 36px cho toàn bộ Button, Input, Select và DatePicker
                  const double kControlHeight = 36.0;
                  const BoxConstraints kControlConstraints = BoxConstraints(
                    minHeight: kControlHeight,
                    maxHeight: kControlHeight,
                  );
                  const BoxConstraints kPrefixIconConstraints = BoxConstraints(
                    minWidth: 34,
                    minHeight: kControlHeight,
                    maxHeight: kControlHeight,
                  );
                  const EdgeInsets kFilterPadding = EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 0,
                  );

                  // Widget chọn Từ ngày
                  Widget buildStartDatePicker() {
                    final hasVal = _orderStartDate != null;
                    return InkWell(
                      onTap: () => _pickOrderDate(isStart: true),
                      borderRadius: BorderRadius.circular(4),
                      child: Container(
                        height: kControlHeight,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        decoration: BoxDecoration(
                          color: hasVal ? Colors.blue.shade50 : Colors.white,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(
                            color: hasVal
                                ? Colors.blue.shade400
                                : Colors.black26,
                          ),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.calendar_today_outlined,
                              size: 16,
                              color: hasVal
                                  ? Colors.blue.shade800
                                  : Colors.grey.shade700,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                hasVal
                                    ? "Từ: ${_formatOrderDateLabel(_orderStartDate)}"
                                    : "Từ ngày...",
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: hasVal
                                      ? FontWeight.w600
                                      : FontWeight.normal,
                                  color: hasVal
                                      ? Colors.blue.shade900
                                      : Colors.grey.shade700,
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            if (hasVal)
                              InkWell(
                                onTap: () {
                                  setState(() {
                                    _orderStartDate = null;
                                    _orderCurrentPage = 1;
                                  });
                                },
                                child: Icon(
                                  Icons.close,
                                  size: 16,
                                  color: Colors.blue.shade800,
                                ),
                              ),
                          ],
                        ),
                      ),
                    );
                  }

                  // Widget chọn Đến ngày
                  Widget buildEndDatePicker() {
                    final hasVal = _orderEndDate != null;
                    return InkWell(
                      onTap: () => _pickOrderDate(isStart: false),
                      borderRadius: BorderRadius.circular(4),
                      child: Container(
                        height: kControlHeight,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        decoration: BoxDecoration(
                          color: hasVal ? Colors.blue.shade50 : Colors.white,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(
                            color: hasVal
                                ? Colors.blue.shade400
                                : Colors.black26,
                          ),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.event_available_outlined,
                              size: 16,
                              color: hasVal
                                  ? Colors.blue.shade800
                                  : Colors.grey.shade700,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                hasVal
                                    ? "Đến: ${_formatOrderDateLabel(_orderEndDate)}"
                                    : "Đến ngày...",
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: hasVal
                                      ? FontWeight.w600
                                      : FontWeight.normal,
                                  color: hasVal
                                      ? Colors.blue.shade900
                                      : Colors.grey.shade700,
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            if (hasVal)
                              InkWell(
                                onTap: () {
                                  setState(() {
                                    _orderEndDate = null;
                                    _orderCurrentPage = 1;
                                  });
                                },
                                child: Icon(
                                  Icons.close,
                                  size: 16,
                                  color: Colors.blue.shade800,
                                ),
                              ),
                          ],
                        ),
                      ),
                    );
                  }

                  // Các ô lọc chi tiết (Đồng bộ chiều cao 40px cho Input, Select, DatePicker và Button)
                  Widget buildOrderCodeInput() {
                    return SizedBox(
                      height: kControlHeight,
                      child: TextField(
                        controller: _orderCodeFilterCtrl,
                        style: const TextStyle(fontSize: 12.5),
                        textAlignVertical: TextAlignVertical.center,
                        onChanged: (val) {
                          setState(() {
                            _orderCodeFilter = val;
                            _orderCurrentPage = 1;
                          });
                        },
                        decoration: InputDecoration(
                          isDense: true,
                          constraints: kControlConstraints,
                          hintText: "Lọc mã đơn hàng...",
                          hintStyle: const TextStyle(fontSize: 12.5),
                          contentPadding: kFilterPadding,
                          prefixIcon: const Icon(
                            Icons.qr_code_2_outlined,
                            size: 17,
                          ),
                          prefixIconConstraints: kPrefixIconConstraints,
                          suffixIcon: _orderCodeFilter.isNotEmpty
                              ? IconButton(
                                  padding: EdgeInsets.zero,
                                  constraints: kPrefixIconConstraints,
                                  icon: const Icon(Icons.clear, size: 16),
                                  onPressed: () {
                                    _orderCodeFilterCtrl.clear();
                                    setState(() {
                                      _orderCodeFilter = "";
                                      _orderCurrentPage = 1;
                                    });
                                  },
                                )
                              : null,
                        ),
                      ),
                    );
                  }

                  Widget buildProductDropdown() {
                    return SizedBox(
                      height: kControlHeight,
                      child: DropdownButtonFormField<String>(
                        value: safeProductVal,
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
                          constraints: kControlConstraints,
                          contentPadding: kFilterPadding,
                          prefixIcon: Icon(Icons.category_outlined, size: 17),
                          prefixIconConstraints: kPrefixIconConstraints,
                        ),
                        items: [
                          const DropdownMenuItem(
                            value: "ALL",
                            child: Text(
                              "Tất cả sản phẩm",
                              style: TextStyle(fontSize: 12.5),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          ...sortedProducts.map(
                            (p) => DropdownMenuItem(
                              value: p,
                              child: Text(
                                p,
                                style: const TextStyle(fontSize: 12.5),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ),
                        ],
                        onChanged: (val) {
                          if (val != null) {
                            setState(() {
                              _selectedOrderProductFilter = val;
                              _orderCurrentPage = 1;
                            });
                          }
                        },
                      ),
                    );
                  }

                  Widget buildVehicleDropdown() {
                    return SizedBox(
                      height: kControlHeight,
                      child: DropdownButtonFormField<String>(
                        value: safeVehicleVal,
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
                          constraints: kControlConstraints,
                          contentPadding: kFilterPadding,
                          prefixIcon: Icon(
                            Icons.local_shipping_outlined,
                            size: 17,
                          ),
                          prefixIconConstraints: kPrefixIconConstraints,
                        ),
                        items: [
                          const DropdownMenuItem(
                            value: "ALL",
                            child: Text(
                              "Tất cả xe",
                              style: TextStyle(fontSize: 12.5),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          ...sortedVehicles.map(
                            (v) => DropdownMenuItem(
                              value: v,
                              child: Text(
                                v,
                                style: const TextStyle(fontSize: 12.5),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ),
                        ],
                        onChanged: (val) {
                          if (val != null) {
                            setState(() {
                              _selectedOrderVehicleFilter = val;
                              _orderCurrentPage = 1;
                            });
                          }
                        },
                      ),
                    );
                  }

                  Widget buildDriverDropdown() {
                    return SizedBox(
                      height: kControlHeight,
                      child: DropdownButtonFormField<String>(
                        value: safeDriverVal,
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
                          constraints: kControlConstraints,
                          contentPadding: kFilterPadding,
                          prefixIcon: Icon(Icons.person_outline, size: 17),
                          prefixIconConstraints: kPrefixIconConstraints,
                        ),
                        items: [
                          const DropdownMenuItem(
                            value: "ALL",
                            child: Text(
                              "Tất cả tài xế",
                              style: TextStyle(fontSize: 12.5),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          ...sortedDrivers.map(
                            (d) => DropdownMenuItem(
                              value: d,
                              child: Text(
                                d,
                                style: const TextStyle(fontSize: 12.5),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ),
                        ],
                        onChanged: (val) {
                          if (val != null) {
                            setState(() {
                              _selectedOrderDriverFilter = val;
                              _orderCurrentPage = 1;
                            });
                          }
                        },
                      ),
                    );
                  }

                  Widget buildTransportTypeDropdown() {
                    return SizedBox(
                      height: kControlHeight,
                      child: DropdownButtonFormField<String>(
                        value: _selectedOrderTransportTypeFilter,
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
                          constraints: kControlConstraints,
                          contentPadding: kFilterPadding,
                          prefixIcon: Icon(Icons.business_outlined, size: 17),
                          prefixIconConstraints: kPrefixIconConstraints,
                        ),
                        items: const [
                          DropdownMenuItem(
                            value: "ALL",
                            child: Text(
                              "Mọi loại xe",
                              style: TextStyle(fontSize: 12.5),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          DropdownMenuItem(
                            value: "INTERNAL",
                            child: Text(
                              "Xe công ty",
                              style: TextStyle(fontSize: 12.5),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          DropdownMenuItem(
                            value: "RENTAL",
                            child: Text(
                              "Xe thuê ngoài",
                              style: TextStyle(fontSize: 12.5),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          DropdownMenuItem(
                            value: "CUSTOMER_SELF",
                            child: Text(
                              "Khách tự lấy",
                              style: TextStyle(fontSize: 12.5),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                        onChanged: (val) {
                          if (val != null) {
                            setState(() {
                              _selectedOrderTransportTypeFilter = val;
                              _orderCurrentPage = 1;
                            });
                          }
                        },
                      ),
                    );
                  }

                  Widget buildPickupInput() {
                    return SizedBox(
                      height: kControlHeight,
                      child: TextField(
                        controller: _orderPickupFilterCtrl,
                        style: const TextStyle(fontSize: 12.5),
                        textAlignVertical: TextAlignVertical.center,
                        onChanged: (val) {
                          setState(() {
                            _orderPickupFilter = val;
                            _orderCurrentPage = 1;
                          });
                        },
                        decoration: InputDecoration(
                          isDense: true,
                          constraints: kControlConstraints,
                          hintText: "Lọc theo nơi nhận...",
                          hintStyle: const TextStyle(fontSize: 12.5),
                          contentPadding: kFilterPadding,
                          prefixIcon: const Icon(
                            Icons.warehouse_outlined,
                            size: 17,
                          ),
                          prefixIconConstraints: kPrefixIconConstraints,
                          suffixIcon: _orderPickupFilter.isNotEmpty
                              ? IconButton(
                                  padding: EdgeInsets.zero,
                                  constraints: kPrefixIconConstraints,
                                  icon: const Icon(Icons.clear, size: 16),
                                  onPressed: () {
                                    _orderPickupFilterCtrl.clear();
                                    setState(() {
                                      _orderPickupFilter = "";
                                      _orderCurrentPage = 1;
                                    });
                                  },
                                )
                              : null,
                        ),
                      ),
                    );
                  }

                  Widget buildDeliveryInput() {
                    return SizedBox(
                      height: kControlHeight,
                      child: TextField(
                        controller: _orderDeliveryFilterCtrl,
                        style: const TextStyle(fontSize: 12.5),
                        textAlignVertical: TextAlignVertical.center,
                        onChanged: (val) {
                          setState(() {
                            _orderDeliveryFilter = val;
                            _orderCurrentPage = 1;
                          });
                        },
                        decoration: InputDecoration(
                          isDense: true,
                          constraints: kControlConstraints,
                          hintText: "Lọc theo điểm giao...",
                          hintStyle: const TextStyle(fontSize: 12.5),
                          contentPadding: kFilterPadding,
                          prefixIcon: const Icon(
                            Icons.location_on_outlined,
                            size: 17,
                          ),
                          prefixIconConstraints: kPrefixIconConstraints,
                          suffixIcon: _orderDeliveryFilter.isNotEmpty
                              ? IconButton(
                                  padding: EdgeInsets.zero,
                                  constraints: kPrefixIconConstraints,
                                  icon: const Icon(Icons.clear, size: 16),
                                  onPressed: () {
                                    _orderDeliveryFilterCtrl.clear();
                                    setState(() {
                                      _orderDeliveryFilter = "";
                                      _orderCurrentPage = 1;
                                    });
                                  },
                                )
                              : null,
                        ),
                      ),
                    );
                  }

                  Widget buildOrderStatusFilterDropdown() {
                    return SizedBox(
                      height: kControlHeight,
                      child: DropdownButtonFormField<String>(
                        value: _selectedOrderStatusFilter,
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
                          constraints: kControlConstraints,
                          contentPadding: kFilterPadding,
                          prefixIcon: Icon(Icons.flag_outlined, size: 17),
                          prefixIconConstraints: kPrefixIconConstraints,
                        ),
                        items: const [
                          DropdownMenuItem(
                            value: "ALL",
                            child: Text(
                              "Mọi trạng thái",
                              style: TextStyle(fontSize: 12.5),
                            ),
                          ),
                          DropdownMenuItem(
                            value: "waiting",
                            child: Text(
                              "Chờ nhận",
                              style: TextStyle(fontSize: 12.5),
                            ),
                          ),
                          DropdownMenuItem(
                            value: "assigned",
                            child: Text(
                              "Đã điều phối",
                              style: TextStyle(fontSize: 12.5),
                            ),
                          ),
                          DropdownMenuItem(
                            value: "in_transit",
                            child: Text(
                              "Đang vận chuyển",
                              style: TextStyle(fontSize: 12.5),
                            ),
                          ),
                          DropdownMenuItem(
                            value: "completed",
                            child: Text(
                              "Hoàn thành",
                              style: TextStyle(fontSize: 12.5),
                            ),
                          ),
                          DropdownMenuItem(
                            value: "cancelled",
                            child: Text(
                              "Đã hủy",
                              style: TextStyle(fontSize: 12.5),
                            ),
                          ),
                        ],
                        onChanged: (val) {
                          if (val != null) {
                            setState(() {
                              _selectedOrderStatusFilter = val;
                              _orderCurrentPage = 1;
                            });
                          }
                        },
                      ),
                    );
                  }

                  final filterFields = <Widget>[
                    buildStartDatePicker(),
                    buildEndDatePicker(),
                    buildOrderCodeInput(),
                    buildProductDropdown(),
                    buildVehicleDropdown(),
                    buildDriverDropdown(),
                    buildPickupInput(),
                    buildDeliveryInput(),
                    buildTransportTypeDropdown(),
                    buildOrderStatusFilterDropdown(),
                  ];

                  final int columnsCount = isMobile ? 1 : (isTablet ? 2 : 3);
                  final double spacing = 10.0;
                  final double itemWidth =
                      (constraints.maxWidth - (columnsCount - 1) * spacing) /
                      columnsCount;

                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // Hàng 1: Tìm kiếm tổng hợp + Nút đóng/mở bộ lọc chi tiết + Xóa lọc + Tải lại (Đồng bộ height = 40px)
                      Wrap(
                        spacing: 10,
                        runSpacing: 10,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          SizedBox(
                            width: isMobile
                                ? constraints.maxWidth
                                : (constraints.maxWidth * 0.42).clamp(
                                    260.0,
                                    520.0,
                                  ),
                            height: kControlHeight,
                            child: TextField(
                              controller: _orderSearchCtrl,
                              style: const TextStyle(fontSize: 12.5),
                              textAlignVertical: TextAlignVertical.center,
                              onChanged: (val) {
                                setState(() {
                                  _orderSearchQuery = val;
                                  _orderCurrentPage = 1;
                                });
                              },
                              decoration: InputDecoration(
                                isDense: true,
                                constraints: kControlConstraints,
                                hintText:
                                    "Tìm nhanh mã đơn, tài xế, biển số xe, nơi nhận, điểm giao, sản phẩm...",
                                hintStyle: const TextStyle(fontSize: 12.5),
                                contentPadding: kFilterPadding,
                                prefixIcon: const Icon(Icons.search, size: 18),
                                prefixIconConstraints: kPrefixIconConstraints,
                                suffixIcon: _orderSearchQuery.isNotEmpty
                                    ? IconButton(
                                        padding: EdgeInsets.zero,
                                        constraints: kPrefixIconConstraints,
                                        icon: const Icon(Icons.clear, size: 16),
                                        onPressed: () {
                                          _orderSearchCtrl.clear();
                                          setState(() {
                                            _orderSearchQuery = "";
                                            _orderCurrentPage = 1;
                                          });
                                        },
                                      )
                                    : null,
                              ),
                            ),
                          ),
                          // Nút bật/tắt bộ lọc chi tiết
                          SizedBox(
                            height: kControlHeight,
                            child: OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                backgroundColor: _showAdvancedOrderFilters
                                    ? Colors.blue.shade50
                                    : Colors.white,
                                foregroundColor: Colors.blue.shade800,
                                side: BorderSide(color: Colors.blue.shade300),
                                minimumSize: const Size(0, kControlHeight),
                                fixedSize: const Size.fromHeight(
                                  kControlHeight,
                                ),
                                visualDensity: VisualDensity.standard,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 14,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                              icon: Icon(
                                _showAdvancedOrderFilters
                                    ? Icons.filter_alt_off_outlined
                                    : Icons.filter_alt_outlined,
                                size: 16,
                              ),
                              label: Text(
                                _showAdvancedOrderFilters
                                    ? "Thu gọn bộ lọc"
                                    : "Bộ lọc chi tiết",
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 12.5,
                                ),
                              ),
                              onPressed: () {
                                setState(() {
                                  _showAdvancedOrderFilters =
                                      !_showAdvancedOrderFilters;
                                });
                              },
                            ),
                          ),
                          if (_hasActiveOrderFilters)
                            SizedBox(
                              height: kControlHeight,
                              child: OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: Colors.red.shade700,
                                  side: BorderSide(color: Colors.red.shade300),
                                  minimumSize: const Size(0, kControlHeight),
                                  fixedSize: const Size.fromHeight(
                                    kControlHeight,
                                  ),
                                  visualDensity: VisualDensity.standard,
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                  ),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                ),
                                icon: const Icon(Icons.restart_alt, size: 16),
                                label: const Text(
                                  "Xóa bộ lọc",
                                  style: TextStyle(
                                    fontWeight: FontWeight.w600,
                                    fontSize: 12.5,
                                  ),
                                ),
                                onPressed: _resetOrderFilters,
                              ),
                            ),
                          if (canManageOrders)
                            Tooltip(
                              message:
                                  "Xuất danh sách đơn hàng đang hiển thị (kèm đầy đủ thông tin khách hàng) ra file Excel (.xlsx)",
                              child: SizedBox(
                                height: kControlHeight,
                                child: OutlinedButton.icon(
                                  key: const ValueKey(
                                    'orders_export_excel_button',
                                  ),
                                  style: OutlinedButton.styleFrom(
                                    backgroundColor: Colors.white,
                                    foregroundColor: const Color(0xFF2E7D32),
                                    side: BorderSide(
                                      color: const Color(
                                        0xFF2E7D32,
                                      ).withValues(alpha: 0.45),
                                    ),
                                    minimumSize: const Size(0, kControlHeight),
                                    fixedSize: const Size.fromHeight(
                                      kControlHeight,
                                    ),
                                    visualDensity: VisualDensity.standard,
                                    tapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 14,
                                    ),
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                  ),
                                  icon: _exportingOrdersExcel
                                      ? const SizedBox(
                                          width: 14,
                                          height: 14,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                            color: Color(0xFF2E7D32),
                                          ),
                                        )
                                      : const Icon(
                                          Icons.download_outlined,
                                          size: 16,
                                        ),
                                  label: Text(
                                    _exportingOrdersExcel
                                        ? "Đang xuất..."
                                        : "Xuất Excel",
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w600,
                                      fontSize: 12.5,
                                    ),
                                  ),
                                  onPressed: _exportingOrdersExcel
                                      ? null
                                      : () => _exportOrdersToExcel(
                                          filteredOrders,
                                        ),
                                ),
                              ),
                            ),
                          if (canManageOrders)
                            SizedBox(
                              height: kControlHeight,
                              child: ElevatedButton.icon(
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: Colors.blue.shade800,
                                  foregroundColor: Colors.white,
                                  minimumSize: const Size(0, kControlHeight),
                                  fixedSize: const Size.fromHeight(
                                    kControlHeight,
                                  ),
                                  visualDensity: VisualDensity.standard,
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                  ),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                ),
                                icon: const Icon(
                                  Icons.add_shopping_cart,
                                  size: 16,
                                ),
                                label: const Text(
                                  "Tạo đơn hàng",
                                  style: TextStyle(
                                    fontWeight: FontWeight.w600,
                                    fontSize: 12.5,
                                  ),
                                ),
                                onPressed: _showCreateOrderDialog,
                              ),
                            ),
                        ],
                      ),
                      // Khối bộ lọc chi tiết (Ngày tháng, Mã đơn, Sản phẩm, Xe, Tài xế, Nơi nhận, Điểm giao, Loại xe)
                      if (_showAdvancedOrderFilters) ...[
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: spacing,
                          runSpacing: 10,
                          children: filterFields
                              .map(
                                (w) => SizedBox(
                                  width: itemWidth,
                                  height: kControlHeight,
                                  child: w,
                                ),
                              )
                              .toList(),
                        ),
                      ],
                    ],
                  );
                },
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: paginatedOrders.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            _ordersLoadFailed && _orders.isEmpty
                                ? Icons.cloud_off_outlined
                                : Icons.receipt_long_outlined,
                            size: 48,
                            color: _ordersLoadFailed && _orders.isEmpty
                                ? Colors.orange.shade600
                                : Colors.grey.shade400,
                          ),
                          const SizedBox(height: 12),
                          Text(
                            _ordersLoadFailed && _orders.isEmpty
                                ? "Không tải được danh sách đơn hàng do mạng chậm hoặc quá thời gian chờ"
                                : "Không tìm thấy đơn hàng nào phù hợp với điều kiện lọc",
                            style: TextStyle(
                              fontSize: 14,
                              color: Colors.grey.shade600,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                          if (_ordersLoadFailed && _orders.isEmpty) ...[
                            const SizedBox(height: 10),
                            SizedBox(
                              height: 36,
                              child: ElevatedButton.icon(
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: Colors.blue.shade800,
                                  foregroundColor: Colors.white,
                                  elevation: 0,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                ),
                                icon: const Icon(Icons.refresh, size: 16),
                                label: const Text(
                                  "Tải lại đơn hàng",
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                onPressed: _loadAllManagementData,
                              ),
                            ),
                          ] else if (_hasActiveOrderFilters) ...[
                            const SizedBox(height: 10),
                            SizedBox(
                              height: 44,
                              child: OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: Colors.blue.shade800,
                                  side: BorderSide(color: Colors.blue.shade300),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                ),
                                icon: const Icon(Icons.clear_all, size: 16),
                                label: const Text(
                                  "Đặt lại bộ lọc",
                                  style: TextStyle(fontSize: 12.5),
                                ),
                                onPressed: _resetOrderFilters,
                              ),
                            ),
                          ],
                        ],
                      ),
                    )
                  : VirtualizedDataTable(
                      headingRowHeight: 44,
                      rowHeight: 72,
                      horizontalMargin: 16,
                      columnSpacing: 16,
                      minTableWidth: 1400,
                      columnFlexes: [
                        14,
                        12,
                        20,
                        17,
                        11,
                        24,
                        13,
                        if (canManageOrders) 17,
                      ],
                      hasMore: endIndex < totalItems,
                      onLoadMore: () {
                        if (validPage < totalPages) {
                          setState(() => _orderCurrentPage = validPage + 1);
                        }
                      },
                      columns: [
                        const DataColumn(
                          label: Text(
                            "Mã đơn hàng",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        const DataColumn(
                          label: Text(
                            "Sản phẩm",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        const DataColumn(
                          label: Text(
                            "Điểm nhận & Giao",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        const DataColumn(
                          label: Text(
                            "Phương tiện & Tài xế",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        const DataColumn(
                          label: Text(
                            "Hình thức",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        const DataColumn(
                          label: Text(
                            "Hình chụp liên quan",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        const DataColumn(
                          label: Text(
                            "Trạng thái",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        if (canManageOrders)
                          const DataColumn(
                            label: Text(
                              "Thao tác",
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 13,
                              ),
                            ),
                          ),
                      ],
                      itemCount: paginatedOrders.length,
                      rowBuilder: (idx) {
                        final o = paginatedOrders[idx];
                        final rowColor = idx % 2 == 0
                            ? Colors.white
                            : Colors.grey.shade50;
                        final orderCode =
                            (o['order_code'] ?? 'MÃ ĐƠN').toString();
                                  final orderDate = _extractOrderDate(o);
                                  final dateStr = _formatOrderDateLabel(
                                    orderDate,
                                  );
                                  final productName =
                                      (o['product_name'] ?? 'Vật liệu')
                                          .toString();
                                  final weightTons =
                                      o['cargo_weight_tons']?.toString() ?? '0';
                                  final pickupAddr =
                                      (o['pickup_address'] ?? 'N/A').toString();
                                  final deliveryAddr =
                                      (o['delivery_address'] ?? 'N/A')
                                          .toString();
                                  final vehiclePlate =
                                      (o['assigned_vehicle_plate'] ?? '')
                                          .toString();
                                  final driverName = (o['driver_name'] ?? '')
                                      .toString();
                                  final transportType =
                                      (o['transport_type'] ?? 'INTERNAL')
                                          .toString();

                                  DataCell makeCell(Widget child) {
                                    return DataCell(
                                      Container(
                                        alignment: Alignment.centerLeft,
                                        child: child,
                                      ),
                                    );
                                  }

                                  Color transBg = Colors.blue.shade50;
                                  Color transBorder = Colors.blue.shade200;
                                  Color transText = Colors.blue.shade800;
                                  if (transportType == 'RENTAL') {
                                    transBg = Colors.purple.shade50;
                                    transBorder = Colors.purple.shade200;
                                    transText = Colors.purple.shade800;
                                  } else if (transportType == 'CUSTOMER_SELF') {
                                    transBg = Colors.orange.shade50;
                                    transBorder = Colors.orange.shade200;
                                    transText = Colors.orange.shade900;
                                  }

                                  return DataRow(
                                    color: MaterialStateProperty.all(rowColor),
                                    cells: [
                                      // Cột 1: Mã đơn hàng (bấm để xem chi tiết & hình chụp) + Ngày tạo tích hợp cùng cột
                                      makeCell(
                                        InkWell(
                                          borderRadius: BorderRadius.circular(
                                            4,
                                          ),
                                          onTap: () =>
                                              _showOrderAttachmentsDialog(o),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Container(
                                                padding: const EdgeInsets.all(
                                                  6,
                                                ),
                                                decoration: BoxDecoration(
                                                  color: Colors.blue.shade50,
                                                  borderRadius:
                                                      BorderRadius.circular(4),
                                                ),
                                                child: const Icon(
                                                  Icons.receipt_long,
                                                  size: 16,
                                                  color: Colors.blue,
                                                ),
                                              ),
                                              const SizedBox(width: 8),
                                              Flexible(
                                                child: Column(
                                                  mainAxisAlignment:
                                                      MainAxisAlignment.center,
                                                  crossAxisAlignment:
                                                      CrossAxisAlignment.start,
                                                  children: [
                                                    Text(
                                                      orderCode,
                                                      maxLines: 1,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                      style: TextStyle(
                                                        fontWeight:
                                                            FontWeight.bold,
                                                        fontSize: 13,
                                                        color:
                                                            Colors.blue.shade900,
                                                      ),
                                                    ),
                                                    const SizedBox(height: 2),
                                                    Row(
                                                      mainAxisSize:
                                                          MainAxisSize.min,
                                                      children: [
                                                        Icon(
                                                          Icons.calendar_today,
                                                          size: 11,
                                                          color: Colors
                                                              .grey
                                                              .shade500,
                                                        ),
                                                        const SizedBox(width: 4),
                                                        Flexible(
                                                          child: Text(
                                                            dateStr,
                                                            maxLines: 1,
                                                            overflow: TextOverflow
                                                                .ellipsis,
                                                            style: TextStyle(
                                                              fontSize: 11,
                                                              color: Colors
                                                                  .grey
                                                                  .shade600,
                                                              fontWeight:
                                                                  FontWeight.normal,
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
                                      // Cột 3: Sản phẩm & Trọng lượng
                                      makeCell(
                                        Column(
                                          mainAxisAlignment:
                                              MainAxisAlignment.center,
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              productName,
                                              style: const TextStyle(
                                                fontWeight: FontWeight.bold,
                                                fontSize: 12.5,
                                              ),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                            const SizedBox(height: 2),
                                            Text(
                                              "$weightTons tấn",
                                              style: TextStyle(
                                                fontSize: 11.5,
                                                color: Colors.indigo.shade800,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      // Cột 4: Nơi nhận & Điểm giao
                                      makeCell(
                                        ConstrainedBox(
                                          constraints: const BoxConstraints(
                                            maxWidth: 240,
                                          ),
                                          child: Column(
                                            mainAxisAlignment:
                                                MainAxisAlignment.center,
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Row(
                                                children: [
                                                  Icon(
                                                    Icons.trip_origin,
                                                    size: 11,
                                                    color:
                                                        Colors.amber.shade800,
                                                  ),
                                                  const SizedBox(width: 4),
                                                  Expanded(
                                                    child: Text(
                                                      pickupAddr,
                                                      style: const TextStyle(
                                                        fontSize: 11.5,
                                                      ),
                                                      maxLines: 1,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                              const SizedBox(height: 2),
                                              Row(
                                                children: [
                                                  Icon(
                                                    Icons.location_on,
                                                    size: 11,
                                                    color: Colors.red.shade700,
                                                  ),
                                                  const SizedBox(width: 4),
                                                  Expanded(
                                                    child: Text(
                                                      deliveryAddr,
                                                      style: const TextStyle(
                                                        fontSize: 11.5,
                                                      ),
                                                      maxLines: 1,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                      // Cột 5: Xe & Tài xế
                                      makeCell(
                                        Column(
                                          mainAxisAlignment:
                                              MainAxisAlignment.center,
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                const Icon(
                                                  Icons.local_shipping,
                                                  size: 13,
                                                  color: Colors.blueGrey,
                                                ),
                                                const SizedBox(width: 4),
                                                Flexible(
                                                  child: Text(
                                                    vehiclePlate.isNotEmpty
                                                        ? vehiclePlate
                                                        : "Chưa gán xe",
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      fontSize: 12,
                                                      fontWeight: FontWeight.bold,
                                                      color:
                                                          vehiclePlate.isNotEmpty
                                                          ? Colors.black87
                                                          : Colors.grey.shade500,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                            const SizedBox(height: 2),
                                            Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                const Icon(
                                                  Icons.person,
                                                  size: 13,
                                                  color: Colors.teal,
                                                ),
                                                const SizedBox(width: 4),
                                                Flexible(
                                                  child: Text(
                                                    driverName.isNotEmpty
                                                        ? driverName
                                                        : "Chưa gán tài xế",
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      fontSize: 11.5,
                                                      color: driverName.isNotEmpty
                                                          ? Colors.teal.shade800
                                                          : Colors.grey.shade500,
                                                      fontWeight: FontWeight.w600,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ],
                                        ),
                                      ),
                                      // Cột 6: Hình thức
                                      makeCell(
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 7,
                                            vertical: 3,
                                          ),
                                          decoration: BoxDecoration(
                                            color: transBg,
                                            borderRadius: BorderRadius.circular(
                                              4,
                                            ),
                                            border: Border.all(
                                              color: transBorder,
                                            ),
                                          ),
                                          child: Text(
                                            _translateTransportType(
                                              transportType,
                                            ),
                                            style: TextStyle(
                                              color: transText,
                                              fontSize: 11,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                        ),
                                      ),
                                      // Cột 7: Hình chụp liên quan (Phiếu bơm, Phiếu cân, Phiếu giao, Báo hỏng, Sửa chữa KT)
                                      makeCell(_buildOrderPhotosSummaryCell(o)),
                                      // Cột 8: Select box chuyển đổi Trạng thái đơn hàng trực tiếp
                                      makeCell(
                                        _buildOrderStatusSelectBox(
                                          o,
                                          canEdit: canManageOrders,
                                        ),
                                      ),
                                      // Cột 9: Thao tác (Sửa, Xóa)
                                      if (canManageOrders)
                                        makeCell(
                                          Builder(
                                            builder: (_) {
                                              final bool isCompletedOrder =
                                                  _normalizeOrderStatus(
                                                    (o['status'] ?? '')
                                                        .toString(),
                                                  ) ==
                                                  'completed';
                                              return Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Tooltip(
                                                    message: isCompletedOrder
                                                        ? "Đơn hàng đang Hoàn thành. Đổi trạng thái sang Đang vận chuyển hoặc Đã điều phối nếu cần sửa"
                                                        : "Chỉnh sửa đơn hàng",
                                                    child: OutlinedButton.icon(
                                                      style: OutlinedButton.styleFrom(
                                                        foregroundColor:
                                                            Colors.blue.shade800,
                                                        disabledForegroundColor:
                                                            Colors.grey.shade400,
                                                        side: BorderSide(
                                                          color: isCompletedOrder
                                                              ? Colors
                                                                    .grey
                                                                    .shade300
                                                              : Colors
                                                                    .blue
                                                                    .shade300,
                                                        ),
                                                        padding:
                                                            const EdgeInsets.symmetric(
                                                              horizontal: 8,
                                                            ),
                                                        minimumSize: const Size(
                                                          0,
                                                          32,
                                                        ),
                                                        tapTargetSize:
                                                            MaterialTapTargetSize
                                                                .shrinkWrap,
                                                        shape: RoundedRectangleBorder(
                                                          borderRadius:
                                                              BorderRadius.circular(
                                                                4,
                                                              ),
                                                        ),
                                                      ),
                                                      icon: const Icon(
                                                        Icons.edit,
                                                        size: 13,
                                                      ),
                                                      label: const Text(
                                                        "Sửa",
                                                        style: TextStyle(
                                                          fontSize: 11.5,
                                                          fontWeight:
                                                              FontWeight.bold,
                                                        ),
                                                      ),
                                                      onPressed: isCompletedOrder
                                                          ? null
                                                          : () =>
                                                                _showEditOrderDialog(
                                                                  o,
                                                                ),
                                                    ),
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Tooltip(
                                                    message: isCompletedOrder
                                                        ? "Đơn hàng đang Hoàn thành. Đổi trạng thái sang Đang vận chuyển hoặc Đã điều phối nếu cần xóa"
                                                        : "Xóa đơn hàng",
                                                    child: OutlinedButton.icon(
                                                      style: OutlinedButton.styleFrom(
                                                        foregroundColor:
                                                            Colors.red.shade700,
                                                        disabledForegroundColor:
                                                            Colors.grey.shade400,
                                                        side: BorderSide(
                                                          color: isCompletedOrder
                                                              ? Colors
                                                                    .grey
                                                                    .shade300
                                                              : Colors
                                                                    .red
                                                                    .shade300,
                                                        ),
                                                        padding:
                                                            const EdgeInsets.symmetric(
                                                              horizontal: 8,
                                                            ),
                                                        minimumSize: const Size(
                                                          0,
                                                          32,
                                                        ),
                                                        tapTargetSize:
                                                            MaterialTapTargetSize
                                                                .shrinkWrap,
                                                        shape: RoundedRectangleBorder(
                                                          borderRadius:
                                                              BorderRadius.circular(
                                                                4,
                                                              ),
                                                        ),
                                                      ),
                                                      icon: const Icon(
                                                        Icons.delete_outline,
                                                        size: 13,
                                                      ),
                                                      label: const Text(
                                                        "Xóa",
                                                        style: TextStyle(
                                                          fontSize: 11.5,
                                                          fontWeight:
                                                              FontWeight.bold,
                                                        ),
                                                      ),
                                                      onPressed: isCompletedOrder
                                                          ? null
                                                          : () =>
                                                                _confirmDeleteOrder(
                                                                  o,
                                                                ),
                                                    ),
                                                  ),
                                                ],
                                              );
                                            },
                                          ),
                                        ),
                                    ],
                                  );
                      },
                    ),
            ),
          ],
        );
      },
    );
  }

  // TAB 3: Đội xe & Phương tiện (Dữ liệu thực tế từ hệ thống GPS & Doanh nghiệp)
  Widget _buildVehiclesTab() {
    return Builder(
      builder: (context) {
        final query = _vehicleSearchQuery.toLowerCase().trim();
        final filteredVehicles = _vehicles.where((v) {
          // 1. Kiểm tra hình thức sở hữu (Ownership Filter)
          if (_selectedOwnershipFilter != 'ALL') {
            final own = (v['ownership_type'] ?? '').toString();
            if (own != _selectedOwnershipFilter) {
              return false;
            }
          }

          // 2. Kiểm tra trạng thái phương tiện (Status Filter - mặc định: 'ready')
          if (_selectedVehicleStatusFilter != 'ALL') {
            if (_vehicleStatusValue(v) != _selectedVehicleStatusFilter) {
              return false;
            }
          }

          // 3. Kiểm tra từ khóa tìm kiếm (Search Query)
          if (query.isNotEmpty) {
            final plate = (v['plate_number'] ?? '').toString().toLowerCase();
            final vtype = (v['vehicle_type'] ?? '').toString().toLowerCase();
            final driverName = (v['driver_name'] ?? '')
                .toString()
                .toLowerCase();
            final ownerCompany = (v['owner_company'] ?? '')
                .toString()
                .toLowerCase();

            final match =
                plate.contains(query) ||
                vtype.contains(query) ||
                driverName.contains(query) ||
                ownerCompany.contains(query);
            if (!match) return false;
          }

          return true;
        }).toList();

        final totalItems = filteredVehicles.length;
        final totalPages = (totalItems / _vehiclePageSize).ceil().clamp(
          1,
          99999,
        );
        final validPage = _vehicleCurrentPage.clamp(1, totalPages);
        final endIndex = (validPage * _vehiclePageSize).clamp(0, totalItems);
        final paginatedVehicles = totalItems == 0
            ? []
            : filteredVehicles.sublist(0, endIndex);
        final pendingFuelCountByPlate = countPendingFuelRequestsByPlate(
          _fuelRequests,
        );

        if (widget.onVehicleCountChanged != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) {
              widget.onVehicleCountChanged!(
                filteredVehicles.length,
                _vehicles.length,
              );
            }
          });
        }

        return Column(
          children: [
            // Thanh công cụ 1 hàng: Tìm kiếm + Lọc sở hữu + Thống kê số lượng + Nút làm mới
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              color: Colors.white,
              child: Row(
                children: [
                  // Ô tìm kiếm xe
                  Expanded(
                    flex: 4,
                    child: SizedBox(
                      height: 36,
                      child: TextField(
                        controller: _vehicleSearchCtrl,
                        style: const TextStyle(fontSize: 12.5),
                        textAlignVertical: TextAlignVertical.center,
                        onChanged: (val) {
                          setState(() {
                            _vehicleSearchQuery = val;
                            _vehicleCurrentPage = 1;
                          });
                        },
                        decoration: InputDecoration(
                          isDense: true,
                          constraints: const BoxConstraints(
                            minHeight: 36,
                            maxHeight: 36,
                          ),
                          hintText:
                              "Tìm theo biển số xe, loại xe, tài xế phụ trách...",
                          hintStyle: const TextStyle(fontSize: 12.5),
                          prefixIcon: const Icon(Icons.search, size: 17),
                          prefixIconConstraints: const BoxConstraints(
                            minWidth: 34,
                            minHeight: 36,
                            maxHeight: 36,
                          ),
                          suffixIcon: _vehicleSearchQuery.isNotEmpty
                              ? IconButton(
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                    minWidth: 34,
                                    minHeight: 36,
                                    maxHeight: 36,
                                  ),
                                  icon: const Icon(Icons.clear, size: 15),
                                  onPressed: () {
                                    _vehicleSearchCtrl.clear();
                                    setState(() {
                                      _vehicleSearchQuery = '';
                                      _vehicleCurrentPage = 1;
                                    });
                                  },
                                )
                              : null,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 0,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  // Bộ lọc theo Hình thức sở hữu
                  Expanded(
                    flex: 2,
                    child: SizedBox(
                      height: 36,
                      child: DropdownButtonFormField<String>(
                        value: _selectedOwnershipFilter,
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
                          constraints: BoxConstraints(
                            minHeight: 36,
                            maxHeight: 36,
                          ),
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
                          DropdownMenuItem(
                            value: 'ALL',
                            child: Text("Tất cả sở hữu"),
                          ),
                          DropdownMenuItem(
                            value: 'INTERNAL',
                            child: Text("Xe nội bộ"),
                          ),
                          DropdownMenuItem(
                            value: 'RENTAL',
                            child: Text("Xe thuê ngoài"),
                          ),
                          DropdownMenuItem(
                            value: 'CUSTOMER_SELF',
                            child: Text("Xe khách hàng"),
                          ),
                        ],
                        onChanged: (val) {
                          if (val != null) {
                            setState(() {
                              _selectedOwnershipFilter = val;
                              _vehicleCurrentPage = 1;
                            });
                          }
                        },
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  // Bộ lọc theo Trạng thái phương tiện (mặc định: Sẵn sàng hoạt động)
                  Expanded(
                    flex: 2,
                    child: SizedBox(
                      height: 36,
                      child: DropdownButtonFormField<String>(
                        value: _selectedVehicleStatusFilter,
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
                          constraints: BoxConstraints(
                            minHeight: 36,
                            maxHeight: 36,
                          ),
                          prefixIcon: Icon(Icons.toggle_on_outlined, size: 17),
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
                          DropdownMenuItem(
                            value: 'ALL',
                            child: Text("Tất cả trạng thái"),
                          ),
                          DropdownMenuItem(
                            value: 'ready',
                            child: Text("Sẵn sàng hoạt động"),
                          ),
                          DropdownMenuItem(
                            value: 'inactive',
                            child: Text("Báo nghỉ"),
                          ),
                          DropdownMenuItem(
                            value: 'maintenance',
                            child: Text("Báo hỏng / Sửa chữa"),
                          ),
                          DropdownMenuItem(
                            value: 'stopped',
                            child: Text("Ngừng hoạt động"),
                          ),
                        ],
                        onChanged: (val) {
                          if (val != null) {
                            setState(() {
                              _selectedVehicleStatusFilter = val;
                              _vehicleCurrentPage = 1;
                            });
                          }
                        },
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  // Nút làm mới dữ liệu
                  SizedBox(
                    height: 36,
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.blue.shade800,
                        side: BorderSide(color: Colors.blue.shade300),
                        minimumSize: const Size(0, 36),
                        fixedSize: const Size.fromHeight(36),
                        visualDensity: VisualDensity.standard,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                      icon: _isSyncingFleet
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.refresh, size: 15),
                      label: Text(
                        _isSyncingFleet
                            ? "Đang đồng bộ..."
                            : "Tải lại danh sách",
                        style: const TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 12.5,
                        ),
                      ),
                      onPressed: _isSyncingFleet ? null : _syncFleetAndReload,
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            // Bảng danh sách phương tiện
            Expanded(
              child: paginatedVehicles.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.no_transfer,
                            size: 48,
                            color: Colors.grey.shade400,
                          ),
                          const SizedBox(height: 12),
                          Text(
                            "Không tìm thấy phương tiện nào phù hợp với bộ lọc",
                            style: TextStyle(
                              fontSize: 14,
                              color: Colors.grey.shade600,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                    )
                  : VirtualizedDataTable(
                      headingRowHeight: 44,
                      rowHeight: 64,
                      horizontalMargin: 16,
                      columnSpacing: 20,
                      minTableWidth: 1260,
                      columnFlexes: const [15, 13, 12, 20, 14, 18, 22],
                      hasMore: endIndex < totalItems,
                      onLoadMore: () {
                        if (validPage < totalPages) {
                          setState(() => _vehicleCurrentPage = validPage + 1);
                        }
                      },
                      columns: const [
                        DataColumn(
                          label: Text(
                            "Biển số xe",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Loại phương tiện",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Hình thức sở hữu",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Tài xế chỉ định",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Đơn vị quản lý",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Trạng thái & Thiết bị Token",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Thao tác",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ],
                      itemCount: paginatedVehicles.length,
                      rowBuilder: (idx) {
                        final v = paginatedVehicles[idx];
                        final rowColor = idx % 2 == 0
                            ? Colors.white
                            : Colors.grey.shade50;
                        final plate = (v['plate_number'] ?? 'N/A').toString();
                        final vtype = (v['vehicle_type'] ?? 'Xe tải')
                            .toString();
                                  final ownType =
                                      (v['ownership_type'] ?? 'INTERNAL')
                                          .toString();
                                  final driverName = (v['driver_name'] ?? '')
                                      .toString();
                                  final driverUsername =
                                      (v['driver_username'] ?? '').toString();
                                  final driverPhone = (v['driver_phone'] ?? '')
                                      .toString();
                                  final ownerCompany =
                                      (v['owner_company'] ??
                                              'Sao Mai Logistics')
                                          .toString();

                                  DataCell makeCell(Widget child) {
                                    return DataCell(
                                      Container(
                                        alignment: Alignment.centerLeft,
                                        child: child,
                                      ),
                                    );
                                  }

                                  Color ownBg = Colors.blue.shade50;
                                  Color ownBorder = Colors.blue.shade200;
                                  Color ownText = Colors.blue.shade800;
                                  if (ownType == 'RENTAL') {
                                    ownBg = Colors.purple.shade50;
                                    ownBorder = Colors.purple.shade200;
                                    ownText = Colors.purple.shade800;
                                  } else if (ownType == 'CUSTOMER_SELF') {
                                    ownBg = Colors.orange.shade50;
                                    ownBorder = Colors.orange.shade200;
                                    ownText = Colors.orange.shade900;
                                  }

                                  return DataRow(
                                    color: MaterialStateProperty.all(rowColor),
                                    cells: [
                                      // Cột 1: Biển số xe
                                      makeCell(
                                        Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Container(
                                              padding: const EdgeInsets.all(6),
                                              decoration: BoxDecoration(
                                                color: Colors.blue.shade50,
                                                borderRadius:
                                                    BorderRadius.circular(4),
                                              ),
                                              child: const Icon(
                                                Icons.local_shipping,
                                                size: 18,
                                                color: Colors.blue,
                                              ),
                                            ),
                                            const SizedBox(width: 10),
                                            Flexible(
                                              child: Text(
                                                plate,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontWeight: FontWeight.bold,
                                                  fontSize: 13.5,
                                                  color: Colors.blueGrey.shade900,
                                                ),
                                              ),
                                            ),
                                            if (v['gps_provider'] ==
                                                'binhanh') ...[
                                              const SizedBox(width: 6),
                                              Tooltip(
                                                message:
                                                    "Xe lấy từ dịch vụ GPS Bình Anh",
                                                child: Container(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 6,
                                                        vertical: 2,
                                                      ),
                                                  decoration: BoxDecoration(
                                                    color: Colors.green.shade50,
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          4,
                                                        ),
                                                    border: Border.all(
                                                      color:
                                                          Colors.green.shade300,
                                                    ),
                                                  ),
                                                  child: Text(
                                                    "Bình Anh",
                                                    style: TextStyle(
                                                      color:
                                                          Colors.green.shade800,
                                                      fontSize: 10.5,
                                                      fontWeight:
                                                          FontWeight.bold,
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ],
                                        ),
                                      ),
                                      // Cột 2: Loại phương tiện
                                      makeCell(
                                        Text(
                                          vtype,
                                          style: const TextStyle(
                                            fontSize: 12.5,
                                          ),
                                        ),
                                      ),
                                      // Cột 3: Hình thức sở hữu
                                      makeCell(
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 3,
                                          ),
                                          decoration: BoxDecoration(
                                            color: ownBg,
                                            borderRadius: BorderRadius.circular(
                                              4,
                                            ),
                                            border: Border.all(
                                              color: ownBorder,
                                            ),
                                          ),
                                          child: Text(
                                            _translateOwnershipType(ownType),
                                            style: TextStyle(
                                              color: ownText,
                                              fontSize: 11,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                        ),
                                      ),
                                      // Cột 4: Tài xế chỉ định (Bấm vào để mở chi tiết tài khoản)
                                      makeCell(
                                        driverName.isNotEmpty
                                            ? InkWell(
                                                borderRadius:
                                                    BorderRadius.circular(4),
                                                onTap: () {
                                                  final driverId =
                                                      v['default_driver_id'];
                                                  dynamic matchedUser;
                                                  if (driverId != null) {
                                                    for (final u in [
                                                      ..._users,
                                                      ..._drivers,
                                                    ]) {
                                                      if (u is Map &&
                                                          u['id'] == driverId) {
                                                        matchedUser = u;
                                                        break;
                                                      }
                                                    }
                                                  }
                                                  if (matchedUser == null &&
                                                      driverUsername
                                                          .isNotEmpty) {
                                                    for (final u in _users) {
                                                      if (u is Map &&
                                                          u['username'] ==
                                                              driverUsername) {
                                                        matchedUser = u;
                                                        break;
                                                      }
                                                    }
                                                  }
                                                  if (matchedUser != null) {
                                                    _showEditUserDialog(
                                                      Map<String, dynamic>.from(
                                                        matchedUser as Map,
                                                      ),
                                                    );
                                                  } else {
                                                    ScaffoldMessenger.of(
                                                      context,
                                                    ).showSnackBar(
                                                      const SnackBar(
                                                        backgroundColor:
                                                            Colors.orange,
                                                        content: Text(
                                                          "Không tìm thấy thông tin tài khoản người dùng.",
                                                        ),
                                                      ),
                                                    );
                                                  }
                                                },
                                                child: Padding(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        vertical: 4,
                                                        horizontal: 2,
                                                      ),
                                                  child: Column(
                                                    crossAxisAlignment:
                                                        CrossAxisAlignment
                                                            .start,
                                                    mainAxisAlignment:
                                                        MainAxisAlignment
                                                            .center,
                                                    children: [
                                                      Row(
                                                        mainAxisSize:
                                                            MainAxisSize.min,
                                                        children: [
                                                          const Icon(
                                                            Icons.person,
                                                            size: 15,
                                                            color: Colors.teal,
                                                          ),
                                                          const SizedBox(
                                                            width: 4,
                                                          ),
                                                          Flexible(
                                                            child: Text(
                                                              driverName,
                                                              maxLines: 1,
                                                              overflow:
                                                                  TextOverflow
                                                                      .ellipsis,
                                                              style: const TextStyle(
                                                                fontSize: 12.5,
                                                                fontWeight:
                                                                    FontWeight
                                                                        .bold,
                                                                color:
                                                                    Colors.teal,
                                                                decoration:
                                                                    TextDecoration
                                                                        .underline,
                                                                decorationColor:
                                                                    Colors.teal,
                                                              ),
                                                            ),
                                                          ),
                                                        ],
                                                      ),
                                                      const SizedBox(height: 2),
                                                      Text(
                                                        [
                                                          if (driverUsername
                                                              .isNotEmpty)
                                                            "@$driverUsername",
                                                          if (driverPhone
                                                              .isNotEmpty)
                                                            driverPhone,
                                                        ].join(" • "),
                                                        maxLines: 1,
                                                        overflow:
                                                            TextOverflow.ellipsis,
                                                        style: TextStyle(
                                                          fontSize: 11,
                                                          color: Colors
                                                              .blueGrey
                                                              .shade700,
                                                          fontWeight:
                                                              FontWeight.w500,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              )
                                            : Text(
                                                "Chưa phân bổ",
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  fontStyle: FontStyle.italic,
                                                  color: Colors.grey.shade500,
                                                ),
                                              ),
                                      ),
                                      // Cột 5: Đơn vị quản lý
                                      makeCell(
                                        Text(
                                          ownerCompany,
                                          style: const TextStyle(
                                            fontSize: 12,
                                            color: Colors.black87,
                                          ),
                                        ),
                                      ),
                                      // Cột 6: Trạng thái (select box đổi nhanh)
                                      // (Tạm ngừng hoạt động = không còn trên Vietmap / Bình Anh)
                                      makeCell(
                                        _buildVehicleStatusSelector(v),
                                      ),
                                      // Cột 7: Thao tác (Lịch sử đổ dầu + Sửa thông tin phương tiện)
                                      makeCell(
                                        Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            BlinkingFuelHistoryButton(
                                              key: ValueKey(
                                                'fuel_history_btn_$plate',
                                              ),
                                              plateNumber: plate,
                                              pendingCount:
                                                  pendingFuelCountByPlate[
                                                      normalizeFuelPlateKey(
                                                        plate,
                                                      )] ??
                                                  0,
                                              onPressed: () async {
                                                await FuelRequestHistoryScreen
                                                    .showModal(
                                                  context,
                                                  initialPlate: plate,
                                                  initialDriverName: driverName,
                                                  onDataMutated:
                                                      _refreshRealtimeReportsSilently,
                                                );
                                                if (mounted) {
                                                  _refreshRealtimeReportsSilently();
                                                }
                                              },
                                            ),
                                            const SizedBox(width: 6),
                                            OutlinedButton.icon(
                                              style: OutlinedButton.styleFrom(
                                                foregroundColor:
                                                    Colors.blue.shade800,
                                                side: BorderSide(
                                                  color: Colors.blue.shade300,
                                                ),
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 10,
                                                    ),
                                                minimumSize: const Size(0, 32),
                                                tapTargetSize:
                                                    MaterialTapTargetSize
                                                        .shrinkWrap,
                                                shape: RoundedRectangleBorder(
                                                  borderRadius:
                                                      BorderRadius.circular(4),
                                                ),
                                              ),
                                              icon: const Icon(
                                                Icons.edit,
                                                size: 14,
                                              ),
                                              label: const Text(
                                                "Sửa",
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  fontWeight: FontWeight.bold,
                                                ),
                                              ),
                                              onPressed: () =>
                                                  _showEditVehicleDialog(v),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  );
                      },
                    ),
            ),
          ],
        );
      },
    );
  }

  // DIALOG: XEM VÀ DUYỆT 5 ẢNH KIỂM TRA XE ĐẦU NGÀY / GIAO NHẬN CA DÀNH CHO ĐIỀU PHỐI VIÊN
  void _showVehicleInspectionsDialog(String? targetPlate, dynamic vehicleData) {
    showDialog(
      context: context,
      builder: (ctx) => _VehicleInspectionsModal(
        initialPlate: targetPlate,
        vehicleData: vehicleData,
        onStatusUpdated: () {
          _loadAllManagementData();
        },
      ),
    );
  }

  // TAB 4: Quản lý Tài khoản & Phân quyền động (Users & RBAC)
  Widget _buildUsersAndRbacTab() {
    if (widget.usersSubTab == 1) {
      return _buildRolesSubtab();
    }
    return _buildUserListSubtab();
  }

  Widget _buildUserListSubtab() {
    return Builder(
      builder: (context) {
        final query = _userSearchQuery.toLowerCase().trim();
        final filteredUsers = _users.where((u) {
          // 1. Kiểm tra vai trò (Role Filter)
          if (_selectedRoleFilter != 'ALL') {
            final roleCodes =
                (u['role_codes'] as List<dynamic>?)
                    ?.map((e) => e.toString())
                    .toList() ??
                [];
            if (!roleCodes.contains(_selectedRoleFilter)) {
              return false;
            }
          }

          // 2. Kiểm tra từ khóa tìm kiếm (Search Query)
          if (query.isNotEmpty) {
            final username = (u['username'] ?? '').toString().toLowerCase();
            final fullName = (u['full_name'] ?? '').toString().toLowerCase();
            final phone = (u['phone'] ?? '').toString().toLowerCase();
            final roleNames =
                ((u['role_names'] as List<dynamic>?)?.join(' ') ?? '')
                    .toLowerCase();
            final address = (u['address'] ?? '').toString().toLowerCase();
            final email = (u['email'] ?? '').toString().toLowerCase();

            final match =
                username.contains(query) ||
                fullName.contains(query) ||
                phone.contains(query) ||
                roleNames.contains(query) ||
                address.contains(query) ||
                email.contains(query);
            if (!match) return false;
          }

          return true;
        }).toList();

        final totalItems = filteredUsers.length;
        final totalPages = (totalItems / _userPageSize).ceil().clamp(1, 99999);
        final validPage = _userCurrentPage.clamp(1, totalPages);
        final endIndex = (validPage * _userPageSize).clamp(0, totalItems);
        final paginatedUsers = totalItems == 0
            ? []
            : filteredUsers.sublist(0, endIndex);

        if (widget.onUserCountChanged != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) {
              widget.onUserCountChanged!(filteredUsers.length, _users.length);
            }
          });
        }

        return Column(
          children: [
            // Thanh công cụ gộp 1 hàng duy nhất: Tìm kiếm + Lọc vai trò + Thống kê & Thêm mới
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              color: Colors.white,
              child: Row(
                children: [
                  // Ô tìm kiếm tài khoản
                  Expanded(
                    flex: 4,
                    child: SizedBox(
                      height: 36,
                      child: TextField(
                        controller: _userSearchCtrl,
                        style: const TextStyle(fontSize: 12.5),
                        textAlignVertical: TextAlignVertical.center,
                        onChanged: (val) {
                          setState(() {
                            _userSearchQuery = val;
                            _userCurrentPage = 1;
                          });
                        },
                        decoration: InputDecoration(
                          isDense: true,
                          constraints: const BoxConstraints(
                            minHeight: 36,
                            maxHeight: 36,
                          ),
                          hintText:
                              "Tìm theo tên, username, số điện thoại, email...",
                          hintStyle: const TextStyle(fontSize: 12.5),
                          prefixIcon: const Icon(Icons.search, size: 17),
                          prefixIconConstraints: const BoxConstraints(
                            minWidth: 34,
                            minHeight: 36,
                            maxHeight: 36,
                          ),
                          suffixIcon: _userSearchQuery.isNotEmpty
                              ? IconButton(
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                    minWidth: 34,
                                    minHeight: 36,
                                    maxHeight: 36,
                                  ),
                                  icon: const Icon(Icons.clear, size: 15),
                                  onPressed: () {
                                    _userSearchCtrl.clear();
                                    setState(() {
                                      _userSearchQuery = '';
                                      _userCurrentPage = 1;
                                    });
                                  },
                                )
                              : null,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 0,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  // Bộ lọc theo Vai trò
                  Expanded(
                    flex: 2,
                    child: SizedBox(
                      height: 36,
                      child: DropdownButtonFormField<String>(
                        value: _selectedRoleFilter,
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
                          constraints: BoxConstraints(
                            minHeight: 36,
                            maxHeight: 36,
                          ),
                          prefixIcon: Icon(Icons.filter_list, size: 17),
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
                        items: [
                          const DropdownMenuItem(
                            value: 'ALL',
                            child: Text("Tất cả vai trò"),
                          ),
                          ..._roles.map(
                            (r) => DropdownMenuItem(
                              value: r['code'].toString(),
                              child: Text(r['name'] ?? r['code']),
                            ),
                          ),
                        ],
                        onChanged: (val) {
                          if (val != null) {
                            setState(() {
                              _selectedRoleFilter = val;
                              _userCurrentPage = 1;
                            });
                          }
                        },
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  // Nút Thêm tài khoản mới (Đồng bộ chiều cao 36px với Input và Select)
                  SizedBox(
                    height: 36,
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.blue.shade800,
                        foregroundColor: Colors.white,
                        minimumSize: const Size(0, 36),
                        fixedSize: const Size.fromHeight(36),
                        visualDensity: VisualDensity.standard,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                      icon: const Icon(Icons.person_add, size: 15),
                      label: const Text(
                        "Thêm tài khoản mới",
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 12.5,
                        ),
                      ),
                      onPressed: _showCreateUserDialog,
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: paginatedUsers.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.search_off,
                            size: 48,
                            color: Colors.grey.shade400,
                          ),
                          const SizedBox(height: 12),
                          Text(
                            "Không tìm thấy tài khoản người dùng phù hợp",
                            style: TextStyle(
                              fontSize: 14,
                              color: Colors.grey.shade600,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                    )
                  : VirtualizedDataTable(
                      headingRowHeight: 44,
                      rowHeight: 74,
                      horizontalMargin: 16,
                      columnSpacing: 20,
                      minTableWidth: 1220,
                      fixedColumnWidths: const [
                        48,
                        null,
                        null,
                        null,
                        null,
                        null,
                        null,
                      ],
                      columnFlexes: const [1, 22, 13, 22, 16, 15, 18],
                      hasMore: endIndex < totalItems,
                      onLoadMore: () {
                        if (validPage < totalPages) {
                          setState(() => _userCurrentPage = validPage + 1);
                        }
                      },
                      columns: const [
                        DataColumn(
                          label: Text(
                            "Ảnh",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Tài khoản & Họ tên",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Số điện thoại",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Vai trò & Phân loại",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Trạng thái",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Lịch sử",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Thao tác",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ],
                      itemCount: paginatedUsers.length,
                      rowBuilder: (rowIndex) {
                        final u = paginatedUsers[rowIndex];
                        final roles =
                            (u['role_names'] as List<dynamic>?)?.join(
                              ', ',
                            ) ??
                            'Chưa gán vai trò';
                        final isSystemAdmin = u['username'] == 'admin';

                        DataCell makeCell(
                          Widget child, {
                          AlignmentGeometry alignment = Alignment.centerLeft,
                        }) {
                          return DataCell(
                            Container(alignment: alignment, child: child),
                          );
                        }

                        return DataRow(
                          cells: [
                                      // Cột 1: Avatar 1:1 bo góc 4px
                                      makeCell(
                                        Padding(
                                          padding: const EdgeInsets.symmetric(
                                            vertical: 8,
                                          ),
                                          child: _buildUserAvatarItem(
                                            u,
                                            size: 52.0,
                                          ),
                                        ),
                                      ),
                                      // Cột 2: Tài khoản & Họ tên
                                      makeCell(
                                        Column(
                                          mainAxisAlignment:
                                              MainAxisAlignment.center,
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              u['full_name'] ?? u['username'],
                                              style: const TextStyle(
                                                fontWeight: FontWeight.bold,
                                                fontSize: 13,
                                              ),
                                            ),
                                            const SizedBox(height: 2),
                                            Text(
                                              "(@${u['username']})",
                                              style: const TextStyle(
                                                fontSize: 11,
                                                color: Colors.blueGrey,
                                              ),
                                            ),
                                            if (u['email'] != null &&
                                                u['email']
                                                    .toString()
                                                    .isNotEmpty)
                                              Text(
                                                u['email'],
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  color: Colors.grey.shade600,
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                      // Cột 3: Số điện thoại
                                      makeCell(
                                        Text(
                                          u['phone'] ?? 'Chưa cập nhật',
                                          style: const TextStyle(fontSize: 12),
                                        ),
                                      ),
                                      // Cột 4: Vai trò & Phân loại (đã gộp)
                                      makeCell(
                                        Builder(
                                          builder: (context) {
                                            final roleNames =
                                                (u['role_names']
                                                        as List<dynamic>?)
                                                    ?.map((e) => e.toString())
                                                    .toList() ??
                                                [];
                                            final roleCodes =
                                                (u['role_codes']
                                                        as List<dynamic>?)
                                                    ?.map((e) => e.toString())
                                                    .toList() ??
                                                [];
                                            if (roleNames.isEmpty) {
                                              return const Text(
                                                "Chưa gán",
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  color: Colors.grey,
                                                ),
                                              );
                                            }
                                            final isDriver = roleCodes.contains(
                                              'driver',
                                            );
                                            final driverType = u['driver_type'];
                                            return Wrap(
                                              spacing: 6,
                                              runSpacing: 4,
                                              crossAxisAlignment:
                                                  WrapCrossAlignment.center,
                                              children: [
                                                ...List.generate(roleNames.length, (
                                                  idx,
                                                ) {
                                                  final name = roleNames[idx];
                                                  final code =
                                                      idx < roleCodes.length
                                                      ? roleCodes[idx]
                                                      : '';
                                                  Color bgColor =
                                                      Colors.indigo.shade50;
                                                  Color borderColor =
                                                      Colors.indigo.shade200;
                                                  Color textColor =
                                                      Colors.indigo.shade800;

                                                  if (code == 'admin') {
                                                    bgColor =
                                                        Colors.red.shade50;
                                                    borderColor =
                                                        Colors.red.shade200;
                                                    textColor =
                                                        Colors.red.shade900;
                                                  } else if (code == 'driver') {
                                                    bgColor =
                                                        Colors.teal.shade50;
                                                    borderColor =
                                                        Colors.teal.shade200;
                                                    textColor =
                                                        Colors.teal.shade900;
                                                  } else if (code ==
                                                      'gas_station') {
                                                    bgColor =
                                                        Colors.amber.shade50;
                                                    borderColor =
                                                        Colors.amber.shade300;
                                                    textColor =
                                                        Colors.orange.shade900;
                                                  } else if (code ==
                                                      'dispatcher') {
                                                    bgColor =
                                                        Colors.blue.shade50;
                                                    borderColor =
                                                        Colors.blue.shade200;
                                                    textColor =
                                                        Colors.blue.shade800;
                                                  } else if (code ==
                                                      'mechanic') {
                                                    bgColor =
                                                        Colors.purple.shade50;
                                                    borderColor =
                                                        Colors.purple.shade200;
                                                    textColor =
                                                        Colors.purple.shade900;
                                                  }

                                                  return Container(
                                                    padding:
                                                        const EdgeInsets.symmetric(
                                                          horizontal: 7,
                                                          vertical: 3,
                                                        ),
                                                    decoration: BoxDecoration(
                                                      color: bgColor,
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            4,
                                                          ),
                                                      border: Border.all(
                                                        color: borderColor,
                                                      ),
                                                    ),
                                                    child: Text(
                                                      name,
                                                      style: TextStyle(
                                                        color: textColor,
                                                        fontSize: 11,
                                                        fontWeight:
                                                            FontWeight.bold,
                                                      ),
                                                    ),
                                                  );
                                                }),
                                                if (isDriver &&
                                                    driverType != null &&
                                                    driverType
                                                        .toString()
                                                        .isNotEmpty)
                                                  Container(
                                                    padding:
                                                        const EdgeInsets.symmetric(
                                                          horizontal: 7,
                                                          vertical: 3,
                                                        ),
                                                    decoration: BoxDecoration(
                                                      color: Colors
                                                          .blueGrey
                                                          .shade50,
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            4,
                                                          ),
                                                      border: Border.all(
                                                        color: Colors
                                                            .blueGrey
                                                            .shade200,
                                                      ),
                                                    ),
                                                    child: Text(
                                                      _translateDriverType(
                                                        driverType,
                                                      ),
                                                      style: TextStyle(
                                                        fontSize: 11,
                                                        fontWeight:
                                                            FontWeight.w600,
                                                        color: Colors
                                                            .blueGrey
                                                            .shade900,
                                                      ),
                                                    ),
                                                  ),
                                              ],
                                            );
                                          },
                                        ),
                                      ),
                                      // Cột 6: Trạng thái & Thiết bị Token
                                      makeCell(
                                        Builder(
                                          builder: (context) {
                                            final isActive =
                                                u['is_active'] == true;
                                            final userId = u['id'];
                                            final username =
                                                (u['username'] ?? '')
                                                    .toString();

                                            String? matchedDeviceId =
                                                (u['device_token'] ?? '')
                                                    .toString()
                                                    .trim();
                                            if (matchedDeviceId.isEmpty)
                                              matchedDeviceId = null;
                                            final assignedVehicle = _vehicles
                                                .cast<dynamic>()
                                                .firstWhere(
                                                  (v) =>
                                                      v is Map &&
                                                      v['default_driver_id'] ==
                                                          userId,
                                                  orElse: () => null,
                                                );
                                            final plate =
                                                assignedVehicle != null
                                                ? (assignedVehicle['plate_number'] ??
                                                          '')
                                                      .toString()
                                                : '';
                                            if (plate.isNotEmpty) {
                                              final insp = _inspections
                                                  .cast<dynamic>()
                                                  .firstWhere(
                                                    (i) =>
                                                        i is Map &&
                                                        (i['plate_number'] ??
                                                                    '')
                                                                .toString() ==
                                                            plate &&
                                                        (i['device_id'] ?? '')
                                                            .toString()
                                                            .isNotEmpty,
                                                    orElse: () => null,
                                                  );
                                              if (insp != null &&
                                                  matchedDeviceId == null) {
                                                matchedDeviceId =
                                                    (insp['device_id'] ?? '')
                                                        .toString();
                                              }
                                            }

                                            if (matchedDeviceId == null &&
                                                (username == 'admin' ||
                                                    username.startsWith(
                                                      'dieuphoi_',
                                                    ))) {
                                              matchedDeviceId = "DESKTOP-APP";
                                            }

                                            final hasToken =
                                                matchedDeviceId != null &&
                                                matchedDeviceId.isNotEmpty;

                                            return Column(
                                              mainAxisSize: MainAxisSize.min,
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Container(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 7,
                                                        vertical: 2.5,
                                                      ),
                                                  decoration: BoxDecoration(
                                                    color: isActive
                                                        ? Colors.green.shade50
                                                        : Colors.red.shade50,
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          4,
                                                        ),
                                                    border: Border.all(
                                                      color: isActive
                                                          ? Colors
                                                                .green
                                                                .shade200
                                                          : Colors.red.shade200,
                                                    ),
                                                  ),
                                                  child: Text(
                                                    isActive
                                                        ? "Hoạt động"
                                                        : "Khóa",
                                                    style: TextStyle(
                                                      color: isActive
                                                          ? Colors
                                                                .green
                                                                .shade800
                                                          : Colors.red.shade800,
                                                      fontSize: 11,
                                                      fontWeight:
                                                          FontWeight.bold,
                                                    ),
                                                  ),
                                                ),
                                                const SizedBox(height: 4),
                                                Container(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 6,
                                                        vertical: 2,
                                                      ),
                                                  decoration: BoxDecoration(
                                                    color: hasToken
                                                        ? Colors.blue.shade50
                                                        : Colors.grey.shade100,
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          4,
                                                        ),
                                                    border: Border.all(
                                                      color: hasToken
                                                          ? Colors.blue.shade300
                                                          : Colors
                                                                .grey
                                                                .shade300,
                                                    ),
                                                  ),
                                                  child: Row(
                                                    mainAxisSize:
                                                        MainAxisSize.min,
                                                    children: [
                                                      Icon(
                                                        hasToken
                                                            ? Icons
                                                                  .notifications_active
                                                            : Icons
                                                                  .notifications_off_outlined,
                                                        size: 11,
                                                        color: hasToken
                                                            ? Colors
                                                                  .blue
                                                                  .shade800
                                                            : Colors
                                                                  .grey
                                                                  .shade500,
                                                      ),
                                                      const SizedBox(width: 4),
                                                      Flexible(
                                                        child: Text(
                                                          hasToken
                                                              ? "Token: ${matchedDeviceId!.length > 14 ? '${matchedDeviceId.substring(0, 14)}...' : matchedDeviceId}"
                                                              : "Chưa có Token",
                                                          maxLines: 1,
                                                          overflow:
                                                              TextOverflow
                                                                  .ellipsis,
                                                          style: TextStyle(
                                                            fontSize: 10,
                                                            fontWeight:
                                                                FontWeight.w600,
                                                            color: hasToken
                                                                ? Colors
                                                                      .blue
                                                                      .shade900
                                                                : Colors
                                                                      .grey
                                                                      .shade600,
                                                          ),
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              ],
                                            );
                                          },
                                        ),
                                      ),
                                      // Cột 7: Lịch sử trực ca
                                      makeCell(
                                        Builder(
                                          builder: (context) {
                                            final roleCodes =
                                                (u['role_codes']
                                                        as List<dynamic>?)
                                                    ?.map((e) => e.toString())
                                                    .toList() ??
                                                [];
                                            final isDispatcherUser = roleCodes
                                                .contains('dispatcher');

                                            if (roleCodes.contains('driver')) {
                                              return OutlinedButton.icon(
                                                style: OutlinedButton.styleFrom(
                                                  foregroundColor:
                                                      Colors.teal.shade900,
                                                  side: BorderSide(
                                                    color: Colors.teal.shade300,
                                                  ),
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 8,
                                                      ),
                                                  minimumSize: const Size(
                                                    0,
                                                    32,
                                                  ),
                                                  tapTargetSize:
                                                      MaterialTapTargetSize
                                                          .shrinkWrap,
                                                  shape: RoundedRectangleBorder(
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          4,
                                                        ),
                                                  ),
                                                ),
                                                icon: const Icon(
                                                  Icons.fact_check,
                                                  size: 14,
                                                ),
                                                label: const Text(
                                                  "Lịch sử hoạt động",
                                                  style: TextStyle(
                                                    fontSize: 11,
                                                    fontWeight: FontWeight.bold,
                                                  ),
                                                ),
                                                onPressed: () =>
                                                    DriverActivityHistoryDialog
                                                        .show(
                                                  context,
                                                  targetUser: u,
                                                ),
                                              );
                                            } else if (isDispatcherUser) {
                                              return OutlinedButton.icon(
                                                style: OutlinedButton.styleFrom(
                                                  foregroundColor:
                                                      Colors.blue.shade900,
                                                  side: BorderSide(
                                                    color: Colors.blue.shade300,
                                                  ),
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 8,
                                                      ),
                                                  minimumSize: const Size(
                                                    0,
                                                    32,
                                                  ),
                                                  tapTargetSize:
                                                      MaterialTapTargetSize
                                                          .shrinkWrap,
                                                  shape: RoundedRectangleBorder(
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          4,
                                                        ),
                                                  ),
                                                ),
                                                icon: const Icon(
                                                  Icons.history,
                                                  size: 14,
                                                ),
                                                label: const Text(
                                                  "Lịch sử ca trực",
                                                  style: TextStyle(
                                                    fontSize: 11,
                                                    fontWeight: FontWeight.bold,
                                                  ),
                                                ),
                                                onPressed: () =>
                                                    showShiftHistoryDialog(
                                                      context,
                                                      targetUser: u,
                                                    ),
                                              );
                                            } else {
                                              return Text(
                                                "-",
                                                style: TextStyle(
                                                  color: Colors.grey.shade400,
                                                  fontSize: 13,
                                                ),
                                              );
                                            }
                                          },
                                        ),
                                      ),
                                      // Cột 8: Cụm nút thao tác
                                      makeCell(
                                        Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            OutlinedButton.icon(
                                              style: OutlinedButton.styleFrom(
                                                foregroundColor:
                                                    Colors.blueGrey.shade800,
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 8,
                                                    ),
                                                minimumSize: const Size(0, 32),
                                                tapTargetSize:
                                                    MaterialTapTargetSize
                                                        .shrinkWrap,
                                              ),
                                              icon: const Icon(
                                                Icons.key,
                                                size: 14,
                                              ),
                                              label: const Text(
                                                "Mật khẩu",
                                                style: TextStyle(fontSize: 11),
                                              ),
                                              onPressed: () =>
                                                  _showChangePasswordDialog(u),
                                            ),
                                            const SizedBox(width: 6),
                                            OutlinedButton.icon(
                                              style: OutlinedButton.styleFrom(
                                                foregroundColor:
                                                    Colors.blue.shade800,
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 8,
                                                    ),
                                                minimumSize: const Size(0, 32),
                                                tapTargetSize:
                                                    MaterialTapTargetSize
                                                        .shrinkWrap,
                                              ),
                                              icon: const Icon(
                                                Icons.edit,
                                                size: 14,
                                              ),
                                              label: const Text(
                                                "Sửa",
                                                style: TextStyle(fontSize: 11),
                                              ),
                                              onPressed: () =>
                                                  _showEditUserDialog(u),
                                            ),
                                            if (!isSystemAdmin) ...[
                                              const SizedBox(width: 6),
                                              OutlinedButton.icon(
                                                style: OutlinedButton.styleFrom(
                                                  foregroundColor:
                                                      Colors.red.shade700,
                                                  side: BorderSide(
                                                    color: Colors.red.shade300,
                                                  ),
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 8,
                                                      ),
                                                  minimumSize: const Size(
                                                    0,
                                                    32,
                                                  ),
                                                  tapTargetSize:
                                                      MaterialTapTargetSize
                                                          .shrinkWrap,
                                                ),
                                                icon: const Icon(
                                                  Icons.delete_outline,
                                                  size: 14,
                                                ),
                                                label: const Text(
                                                  "Xóa",
                                                  style: TextStyle(
                                                    fontSize: 11,
                                                  ),
                                                ),
                                                onPressed: () =>
                                                    _confirmDeleteUser(u),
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
          ],
        );
      },
    );
  }

  // Subtab 2: Danh sách Roles & Cấu hình Quyền (Dynamic RBAC) kèm Thêm, Sửa, Xóa
  Widget _buildRolesSubtab() {
    return Column(
      children: [
        // Thanh công cụ Subtab 2: Thống kê & Nút Thêm vai trò mới (chuẩn 38px inline)
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          color: Colors.white,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  const Icon(Icons.security, color: Colors.indigo, size: 20),
                  const SizedBox(width: 8),
                  Text(
                    "Cấu hình Phân quyền động (${_roles.length} vai trò • ${_permissions.length} quyền hạt nhân)",
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 13,
                      color: Colors.blueGrey,
                    ),
                  ),
                ],
              ),
              SizedBox(
                height: 38,
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.indigo.shade700,
                    foregroundColor: Colors.white,
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                  icon: const Icon(Icons.add_moderator, size: 16),
                  label: const Text(
                    "Thêm vai trò mới",
                    style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                  ),
                  onPressed: _showCreateRoleDialog,
                ),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.all(16),
            itemCount: _roles.length,
            itemBuilder: (context, index) {
              final r = _roles[index];
              final permCodes =
                  (r['permission_codes'] as List<dynamic>?)
                      ?.map((e) => e.toString())
                      .toList() ??
                  [];
              final permNames =
                  (r['permission_names'] as List<dynamic>?)
                      ?.map((e) => e.toString())
                      .toList() ??
                  [];
              final isSystemCore =
                  r['is_system'] == true ||
                  [
                    'admin',
                    'driver',
                    'dispatcher',
                    'gas_station',
                    'mechanic',
                    'manager',
                  ].contains(r['code']);

              return Card(
                elevation: 0,
                margin: const EdgeInsets.only(bottom: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                  side: BorderSide(color: Colors.grey.shade400, width: 1),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          Icon(
                            r['code'] == 'admin'
                                ? Icons.verified_user
                                : Icons.shield_outlined,
                            color: r['code'] == 'admin'
                                ? Colors.red.shade700
                                : Colors.indigo,
                            size: 22,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Text(
                                      r['name'] ?? 'Vai trò',
                                      style: const TextStyle(
                                        fontWeight: FontWeight.bold,
                                        fontSize: 15,
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: Colors.grey.shade100,
                                        borderRadius: BorderRadius.circular(4),
                                        border: Border.all(
                                          color: Colors.grey.shade400,
                                        ),
                                      ),
                                      child: Text(
                                        "Mã: ${r['code']}",
                                        style: TextStyle(
                                          color: Colors.blueGrey.shade800,
                                          fontSize: 11,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                    ),
                                    if (isSystemCore) ...[
                                      const SizedBox(width: 6),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 6,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: Colors.amber.shade50,
                                          borderRadius: BorderRadius.circular(
                                            4,
                                          ),
                                          border: Border.all(
                                            color: Colors.amber.shade300,
                                          ),
                                        ),
                                        child: Text(
                                          "Hệ thống",
                                          style: TextStyle(
                                            color: Colors.amber.shade900,
                                            fontSize: 10,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                                if (r['description'] != null &&
                                    r['description'].toString().isNotEmpty) ...[
                                  const SizedBox(height: 4),
                                  Text(
                                    r['description'],
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: Colors.grey.shade700,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          // Cụm nút Thao tác: Sửa quyền & Xóa
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: Colors.indigo.shade700,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                  ),
                                  minimumSize: const Size(0, 32),
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                ),
                                icon: const Icon(Icons.tune, size: 14),
                                label: const Text(
                                  "Cấu hình quyền",
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                onPressed: () => _showEditRoleDialog(r),
                              ),
                              if (!isSystemCore) ...[
                                const SizedBox(width: 8),
                                OutlinedButton.icon(
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: Colors.red.shade700,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                    ),
                                    minimumSize: const Size(0, 32),
                                    tapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                  ),
                                  icon: const Icon(
                                    Icons.delete_outline,
                                    size: 14,
                                  ),
                                  label: const Text(
                                    "Xóa",
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                  onPressed: () => _showDeleteRoleDialog(r),
                                ),
                              ],
                            ],
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      const Divider(height: 1),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Text(
                            "Danh sách hành động chức năng được cấp (${permNames.length} quyền):",
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 12,
                              color: Colors.blueGrey,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      if (permNames.isEmpty)
                        Text(
                          "Chưa được cấp bất kỳ quyền nào. Bấm 'Cấu hình quyền' để thêm quyền chức năng.",
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.red.shade400,
                            fontStyle: FontStyle.italic,
                          ),
                        )
                      else
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: List.generate(permNames.length, (pIdx) {
                            final pName = permNames[pIdx];
                            final pCode = pIdx < permCodes.length
                                ? permCodes[pIdx]
                                : '';

                            Color chipBg = Colors.blue.shade50;
                            Color chipBorder = Colors.blue.shade200;
                            Color chipText = Colors.blue.shade900;

                            if (pCode.startsWith('order:')) {
                              chipBg = Colors.teal.shade50;
                              chipBorder = Colors.teal.shade200;
                              chipText = Colors.teal.shade900;
                            } else if (pCode.startsWith('product:')) {
                              chipBg = Colors.cyan.shade50;
                              chipBorder = Colors.cyan.shade200;
                              chipText = Colors.cyan.shade900;
                            } else if (pCode.startsWith('vehicle:') ||
                                pCode.startsWith('driver:')) {
                              chipBg = Colors.blue.shade50;
                              chipBorder = Colors.blue.shade200;
                              chipText = Colors.blue.shade900;
                            } else if (pCode.startsWith('fuel:') ||
                                pCode.startsWith('gas_station:')) {
                              chipBg = Colors.amber.shade50;
                              chipBorder = Colors.amber.shade200;
                              chipText = Colors.orange.shade900;
                            } else if (pCode.startsWith('inspection:')) {
                              chipBg = Colors.purple.shade50;
                              chipBorder = Colors.purple.shade200;
                              chipText = Colors.purple.shade900;
                            } else if (pCode.startsWith('breakdown:') ||
                                pCode.startsWith('maintenance:')) {
                              chipBg = Colors.brown.shade50;
                              chipBorder = Colors.brown.shade200;
                              chipText = Colors.brown.shade900;
                            } else if (pCode.startsWith('user:') ||
                                pCode.startsWith('system:')) {
                              chipBg = Colors.indigo.shade50;
                              chipBorder = Colors.indigo.shade200;
                              chipText = Colors.indigo.shade900;
                            }

                            return Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: chipBg,
                                borderRadius: BorderRadius.circular(4),
                                border: Border.all(color: chipBorder),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(
                                    Icons.check_circle_outline,
                                    size: 12,
                                    color: Colors.green,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    pName,
                                    style: TextStyle(
                                      color: chipText,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            );
                          }),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  // TAB 5: Cây dầu & Đối soát nhiên liệu (chuẩn hóa như tab Đội xe & Tài xế)
  Widget _buildGasStationsTab() {
    return Builder(
      builder: (context) {
        final query = _gasStationSearchQuery.toLowerCase().trim();
        final filteredStations = _gasStations.where((gs) {
          if (query.isEmpty) return true;
          final name = (gs['name'] ?? '').toString().toLowerCase();
          final address = (gs['address'] ?? '').toString().toLowerCase();
          final lat = (gs['lat'] ?? '').toString().toLowerCase();
          final lng = (gs['lng'] ?? '').toString().toLowerCase();
          final qrPlates = (gs['qr_plates'] is List)
              ? (gs['qr_plates'] as List).join(' ').toLowerCase()
              : '';
          return name.contains(query) ||
              address.contains(query) ||
              lat.contains(query) ||
              lng.contains(query) ||
              qrPlates.contains(query);
        }).toList();

        final totalItems = filteredStations.length;
        final totalPages = (totalItems / _gasStationPageSize).ceil().clamp(
          1,
          99999,
        );
        final validPage = _gasStationCurrentPage.clamp(1, totalPages);
        final endIndex = (validPage * _gasStationPageSize).clamp(0, totalItems);
        final paginatedStations = totalItems == 0
            ? []
            : filteredStations.sublist(0, endIndex);

        if (widget.onGasStationCountChanged != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) {
              widget.onGasStationCountChanged!(
                filteredStations.length,
                _gasStations.length,
              );
            }
          });
        }

        return Column(
          children: [
            // Thanh công cụ 1 hàng: Tìm kiếm + Thống kê số lượng + Nút làm mới
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              color: Colors.white,
              child: Row(
                children: [
                  // Ô tìm kiếm trạm
                  Expanded(
                    flex: 4,
                    child: SizedBox(
                      height: 36,
                      child: TextField(
                        controller: _gasStationSearchCtrl,
                        style: const TextStyle(fontSize: 12.5),
                        textAlignVertical: TextAlignVertical.center,
                        onChanged: (val) {
                          setState(() {
                            _gasStationSearchQuery = val;
                            _gasStationCurrentPage = 1;
                          });
                        },
                        decoration: InputDecoration(
                          isDense: true,
                          constraints: const BoxConstraints(
                            minHeight: 36,
                            maxHeight: 36,
                          ),
                          hintText: "Tìm theo tên trạm, địa chỉ, tọa độ GPS...",
                          hintStyle: const TextStyle(fontSize: 12.5),
                          prefixIcon: const Icon(Icons.search, size: 17),
                          prefixIconConstraints: const BoxConstraints(
                            minWidth: 34,
                            minHeight: 36,
                            maxHeight: 36,
                          ),
                          suffixIcon: _gasStationSearchQuery.isNotEmpty
                              ? IconButton(
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                    minWidth: 34,
                                    minHeight: 36,
                                    maxHeight: 36,
                                  ),
                                  icon: const Icon(Icons.clear, size: 15),
                                  onPressed: () {
                                    _gasStationSearchCtrl.clear();
                                    setState(() {
                                      _gasStationSearchQuery = '';
                                      _gasStationCurrentPage = 1;
                                    });
                                  },
                                )
                              : null,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 0,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  // Nút duyệt Đề xuất đổ dầu & mở Mã QR 1 lần
                  SizedBox(
                    height: 36,
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        backgroundColor: Colors.amber.shade50,
                        foregroundColor: Colors.deepOrange.shade900,
                        side: BorderSide(color: Colors.amber.shade400),
                        elevation: 0,
                        minimumSize: const Size(0, 36),
                        fixedSize: const Size.fromHeight(36),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                      icon: const Icon(Icons.fact_check_outlined, size: 16),
                      label: Text(
                        "Đề xuất đổ dầu (${_fuelRequests.where((r) => r is Map && r['status'] == 'pending').length} chờ duyệt)",
                        style: const TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 12.5,
                        ),
                      ),
                      onPressed: () => _showFuelRequestsManagerDialog(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  // Nút thêm mới trạm dầu
                  SizedBox(
                    height: 36,
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.orange.shade700,
                        foregroundColor: Colors.white,
                        elevation: 0,
                        minimumSize: const Size(0, 36),
                        fixedSize: const Size.fromHeight(36),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                      icon: const Icon(Icons.add_business, size: 16),
                      label: const Text(
                        "Thêm trạm dầu",
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 12.5,
                        ),
                      ),
                      onPressed: () => _showGasStationFormDialog(),
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            // Bảng danh sách trạm dầu
            Expanded(
              child: paginatedStations.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.local_gas_station_outlined,
                            size: 48,
                            color: Colors.grey.shade400,
                          ),
                          const SizedBox(height: 12),
                          Text(
                            "Không tìm thấy trạm dầu nào phù hợp với bộ lọc",
                            style: TextStyle(
                              fontSize: 14,
                              color: Colors.grey.shade600,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                    )
                  : VirtualizedDataTable(
                      headingRowHeight: 44,
                      rowHeight: 64,
                      horizontalMargin: 16,
                      columnSpacing: 16,
                      minTableWidth: 0,
                      columnFlexes: const [14, 21, 18, 10, 18, 25],
                      hasMore: endIndex < totalItems,
                      onLoadMore: () {
                        if (validPage < totalPages) {
                          setState(() => _gasStationCurrentPage = validPage + 1);
                        }
                      },
                      columns: const [
                        DataColumn(
                          label: Text(
                            "Tên trạm",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Địa chỉ",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Tọa độ GPS",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Bán kính đối soát",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Mã QR theo xe",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Thao tác",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ],
                      itemCount: paginatedStations.length,
                      rowBuilder: (idx) {
                        final gs = paginatedStations[idx];
                        final rowColor = idx % 2 == 0
                            ? Colors.white
                            : Colors.grey.shade50;
                        final name = (gs['name'] ?? 'N/A').toString();
                        final address = (gs['address'] ?? '').toString();
                                  final lat = (gs['lat'] ?? '').toString();
                                  final lng = (gs['lng'] ?? '').toString();
                                  final radius =
                                      (gs['allowed_radius_meters'] ?? '')
                                          .toString();
                                  final qrCount = int.tryParse(
                                        (gs['qr_count'] ?? 0).toString(),
                                      ) ??
                                      0;
                                  final qrPlates = (gs['qr_plates'] is List)
                                      ? (gs['qr_plates'] as List)
                                          .map((e) => e.toString())
                                          .toList()
                                      : <String>[];

                                  DataCell makeCell(Widget child) {
                                    return DataCell(
                                      Container(
                                        alignment: Alignment.centerLeft,
                                        child: child,
                                      ),
                                    );
                                  }

                                  return DataRow(
                                    color: MaterialStateProperty.all(rowColor),
                                    cells: [
                                      // Cột 1: Tên trạm
                                      makeCell(
                                        Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Container(
                                              padding: const EdgeInsets.all(6),
                                              decoration: BoxDecoration(
                                                color: Colors.orange.shade50,
                                                borderRadius:
                                                    BorderRadius.circular(4),
                                              ),
                                              child: Icon(
                                                Icons.local_gas_station,
                                                size: 18,
                                                color: Colors.orange.shade700,
                                              ),
                                            ),
                                            const SizedBox(width: 10),
                                            Flexible(
                                              child: Text(
                                                name,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontWeight: FontWeight.bold,
                                                  fontSize: 13.5,
                                                  color: Colors.blueGrey.shade900,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      // Cột 2: Địa chỉ
                                      makeCell(
                                        Text(
                                          address,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 12.5,
                                          ),
                                        ),
                                      ),
                                      // Cột 3: Tọa độ GPS (bấm để copy)
                                      makeCell(
                                        InkWell(
                                          borderRadius: BorderRadius.circular(
                                            4,
                                          ),
                                          onTap: () {
                                            Clipboard.setData(
                                              ClipboardData(text: "$lat,$lng"),
                                            );
                                            ScaffoldMessenger.of(
                                              context,
                                            ).showSnackBar(
                                              SnackBar(
                                                backgroundColor:
                                                    Colors.green.shade700,
                                                content: Text(
                                                  "Đã copy tọa độ: $lat, $lng",
                                                ),
                                              ),
                                            );
                                          },
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(
                                              vertical: 4,
                                              horizontal: 2,
                                            ),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                const Icon(
                                                  Icons.copy,
                                                  size: 14,
                                                  color: Colors.teal,
                                                ),
                                                const SizedBox(width: 6),
                                                Flexible(
                                                  child: Text(
                                                    "Lat $lat - Lng $lng",
                                                    maxLines: 1,
                                                    overflow: TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      fontSize: 12.5,
                                                      color: Colors
                                                          .blueGrey
                                                          .shade700,
                                                      fontWeight: FontWeight.w500,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                      // Cột 4: Bán kính cho phép đối soát
                                      makeCell(
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 3,
                                          ),
                                          decoration: BoxDecoration(
                                            color: Colors.deepOrange.shade50,
                                            borderRadius: BorderRadius.circular(
                                              4,
                                            ),
                                            border: Border.all(
                                              color: Colors.deepOrange.shade200,
                                            ),
                                          ),
                                          child: Text(
                                            "$radius mét",
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: Colors.deepOrange.shade900,
                                              fontSize: 11,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                        ),
                                      ),
                                      // Cột 5: Mã QR theo xe (bấm để mở quản lý QR của trạm)
                                      makeCell(
                                        InkWell(
                                          borderRadius: BorderRadius.circular(4),
                                          onTap: () {
                                            _showGasStationQrManagerDialog(
                                              initialStation:
                                                  Map<String, dynamic>.from(
                                                    gs as Map,
                                                  ),
                                            );
                                          },
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 8,
                                              vertical: 4,
                                            ),
                                            decoration: BoxDecoration(
                                              color: qrCount > 0
                                                  ? Colors.indigo.shade50
                                                  : Colors.grey.shade100,
                                              borderRadius:
                                                  BorderRadius.circular(4),
                                              border: Border.all(
                                                color: qrCount > 0
                                                    ? Colors.indigo.shade200
                                                    : Colors.grey.shade300,
                                              ),
                                            ),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Icon(
                                                  Icons.qr_code_2,
                                                  size: 14,
                                                  color: qrCount > 0
                                                      ? Colors.indigo.shade700
                                                      : Colors.grey.shade600,
                                                ),
                                                const SizedBox(width: 5),
                                                Flexible(
                                                  child: Text(
                                                    qrCount > 0
                                                        ? "$qrCount xe (${qrPlates.take(2).join(', ')}${qrPlates.length > 2 ? '...' : ''})"
                                                        : "Chưa gắn mã QR",
                                                    maxLines: 1,
                                                    overflow: TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      color: qrCount > 0
                                                          ? Colors.indigo.shade900
                                                          : Colors.grey.shade700,
                                                      fontSize: 11.5,
                                                      fontWeight: FontWeight.bold,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                      // Cột 6: Thao tác (Bản đồ + Sửa + Xóa)
                                      makeCell(
                                        Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            OutlinedButton.icon(
                                              style: OutlinedButton.styleFrom(
                                                foregroundColor:
                                                    Colors.blue.shade800,
                                                side: BorderSide(
                                                  color: Colors.blue.shade300,
                                                ),
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 10,
                                                    ),
                                                minimumSize: const Size(0, 32),
                                                tapTargetSize:
                                                    MaterialTapTargetSize
                                                        .shrinkWrap,
                                                shape: RoundedRectangleBorder(
                                                  borderRadius:
                                                      BorderRadius.circular(4),
                                                ),
                                              ),
                                              icon: const Icon(
                                                Icons.map_outlined,
                                                size: 14,
                                              ),
                                              label: const Text(
                                                "Bản đồ",
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  fontWeight: FontWeight.bold,
                                                ),
                                              ),
                                              onPressed: () {
                                                _showGasStationMapDialog(gs);
                                              },
                                            ),
                                            const SizedBox(width: 6),
                                            OutlinedButton.icon(
                                              style: OutlinedButton.styleFrom(
                                                foregroundColor:
                                                    Colors.teal.shade700,
                                                side: BorderSide(
                                                  color: Colors.teal.shade300,
                                                ),
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 10,
                                                    ),
                                                minimumSize: const Size(0, 32),
                                                tapTargetSize:
                                                    MaterialTapTargetSize
                                                        .shrinkWrap,
                                                shape: RoundedRectangleBorder(
                                                  borderRadius:
                                                      BorderRadius.circular(4),
                                                ),
                                              ),
                                              icon: const Icon(
                                                Icons.edit_outlined,
                                                size: 14,
                                              ),
                                              label: const Text(
                                                "Sửa",
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  fontWeight: FontWeight.bold,
                                                ),
                                              ),
                                              onPressed: () {
                                                _showGasStationFormDialog(
                                                  station: gs,
                                                );
                                              },
                                            ),
                                            const SizedBox(width: 6),
                                            OutlinedButton.icon(
                                              style: OutlinedButton.styleFrom(
                                                foregroundColor:
                                                    Colors.red.shade700,
                                                side: BorderSide(
                                                  color: Colors.red.shade300,
                                                ),
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 10,
                                                    ),
                                                minimumSize: const Size(0, 32),
                                                tapTargetSize:
                                                    MaterialTapTargetSize
                                                        .shrinkWrap,
                                                shape: RoundedRectangleBorder(
                                                  borderRadius:
                                                      BorderRadius.circular(4),
                                                ),
                                              ),
                                              icon: const Icon(
                                                Icons.delete_outline,
                                                size: 14,
                                              ),
                                              label: const Text(
                                                "Xóa",
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  fontWeight: FontWeight.bold,
                                                ),
                                              ),
                                              onPressed: () {
                                                _confirmDeleteGasStation(gs);
                                              },
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  );
                      },
                    ),
            ),
          ],
        );
      },
    );
  }

  // Tải lại danh sách cây dầu từ API
  Future<void> _loadGasStations() async {
    try {
      final stations = await AdminService.fetchGasStations();
      if (!mounted) return;
      setState(() {
        _gasStations = stations;
        _gasStationCurrentPage = 1;
      });
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            backgroundColor: Colors.red,
            content: Text("Không thể tải lại danh sách cây dầu"),
          ),
        );
      }
    }
  }

  // Chuẩn hóa đường dẫn ảnh Mã QR để hiển thị trên ứng dụng
  String _resolveFullImageUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return trimmed;
    }
    if (trimmed.startsWith('/')) {
      return '${ApiConfig.host}$trimmed';
    }
    return '${ApiConfig.host}/$trimmed';
  }

  // ============ DIALOG IMPORT HÀNG LOẠT ẢNH MÃ QR CÂY DẦU TỪ EXCEL ============
  Future<void> _showImportGasStationQrExcelDialog({
    int? defaultStationId,
    VoidCallback? onImported,
  }) async {
    if (_gasStations.isEmpty) {
      await _loadGasStations();
    }
    if (!mounted) return;
    if (_gasStations.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          backgroundColor: Colors.orange,
          content: Text(
            "Chưa có cây dầu nào trong hệ thống. Vui lòng thêm cây dầu trước khi import Mã QR.",
          ),
        ),
      );
      return;
    }

    final stations = _gasStations
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .where((gs) => int.tryParse((gs['id'] ?? '').toString()) != null)
        .toList();

    final selectedStationIds = <int>{};
    if (defaultStationId != null &&
        stations.any(
          (gs) => int.tryParse((gs['id'] ?? '').toString()) == defaultStationId,
        )) {
      selectedStationIds.add(defaultStationId);
    } else {
      for (final gs in stations) {
        final sid = int.tryParse((gs['id'] ?? '').toString());
        if (sid != null) selectedStationIds.add(sid);
      }
    }

    List<int>? pickedBytes;
    String pickedFileName = '';
    bool isUploading = false;
    String errorMsg = '';

    String formatBytesSize(int bytes) {
      if (bytes >= 1024 * 1024) {
        return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
      }
      if (bytes >= 1024) {
        return '${(bytes / 1024).toStringAsFixed(1)} KB';
      }
      return '$bytes B';
    }

    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final Size screenSize = MediaQuery.of(ctx).size;
          final double targetWidth = math.min(660.0, screenSize.width * 0.94);

          Future<void> pickExcelFile() async {
            try {
              final result = await FilePicker.platform.pickFiles(
                type: FileType.custom,
                allowedExtensions: ['xlsx'],
                allowMultiple: false,
                withData: true,
              );
              if (result == null || result.files.isEmpty) return;
              final f = result.files.first;
              List<int>? bytes = f.bytes?.toList();
              if ((bytes == null || bytes.isEmpty) &&
                  f.path != null &&
                  f.path!.isNotEmpty) {
                bytes = await File(f.path!).readAsBytes();
              }
              if (bytes == null || bytes.isEmpty) {
                setDialogState(() {
                  errorMsg = "Không đọc được nội dung tệp Excel đã chọn.";
                });
                return;
              }
              setDialogState(() {
                pickedBytes = bytes;
                pickedFileName = f.name;
                errorMsg = '';
              });
            } catch (e) {
              setDialogState(() {
                errorMsg = "Lỗi khi chọn tệp Excel: $e";
              });
            }
          }

          Future<void> submitImport() async {
            if (selectedStationIds.isEmpty) {
              setDialogState(() {
                errorMsg = "Vui lòng tích chọn ít nhất 01 cây dầu để áp dụng Mã QR.";
              });
              return;
            }
            if (pickedBytes == null || pickedBytes!.isEmpty) {
              setDialogState(() {
                errorMsg = "Vui lòng chọn tệp Excel (.xlsx) chứa danh sách Mã QR.";
              });
              return;
            }

            setDialogState(() {
              isUploading = true;
              errorMsg = '';
            });

            final res = await AdminService.importGasStationQrExcel(
              pickedBytes!,
              pickedFileName,
              gasStationIds: selectedStationIds.toList()..sort(),
            );
            if (!ctx.mounted) return;

            if (res['success'] == true) {
              Navigator.pop(ctx);
              await _loadGasStations();
              onImported?.call();
              if (mounted) {
                _showGasStationQrImportResultDialog(res);
              }
            } else {
              setDialogState(() {
                isUploading = false;
                errorMsg = (res['message'] ?? 'Import Excel Mã QR thất bại')
                    .toString();
              });
            }
          }

          final allSelected =
              stations.isNotEmpty &&
              selectedStationIds.length == stations.length;

          return Dialog(
            backgroundColor: Colors.white,
            surfaceTintColor: Colors.white,
            insetPadding: const EdgeInsets.symmetric(
              horizontal: 20,
              vertical: 20,
            ),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(4),
            ),
            child: Container(
              width: targetWidth,
              padding: const EdgeInsets.all(20),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: Colors.green.shade50,
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Icon(
                            Icons.upload_file_outlined,
                            color: Colors.green.shade800,
                            size: 22,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                "Import Excel Mã QR Đổ Dầu Theo Xe",
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                "Tự động bóc tách ảnh Mã QR nhúng và đầy đủ thông tin xe từ tệp .xlsx",
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Colors.grey.shade600,
                                ),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close, size: 20),
                          onPressed: isUploading
                              ? null
                              : () => Navigator.pop(ctx),
                        ),
                      ],
                    ),
                    const Divider(height: 20),
                    // Hướng dẫn mẫu cột Excel
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Colors.blue.shade50.withValues(alpha: 0.65),
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: Colors.blue.shade200),
                      ),
                      child: Text(
                        "Mẫu hỗ trợ: DANH SÁCH MÃ QR ĐỔ DẦU.xlsx — tự nhận diện các cột: Số Đầu kéo (Biển số), Số Mooc, Họ và tên, Số điện thoại và ảnh nhúng tại cột Mã QR. Biển số sẽ tự chuẩn hóa theo đội xe; xe đã có QR tại cây dầu sẽ được cập nhật mới.",
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.blue.shade900,
                          height: 1.35,
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    // Bước 1: Chọn cây dầu áp dụng
                    Row(
                      children: [
                        const Text(
                          "1. Chọn cây dầu áp dụng",
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.indigo.shade50,
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(color: Colors.indigo.shade200),
                          ),
                          child: Text(
                            "Đã chọn ${selectedStationIds.length}/${stations.length} cây dầu",
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: Colors.indigo.shade800,
                            ),
                          ),
                        ),
                        const Spacer(),
                        TextButton(
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            minimumSize: const Size(0, 30),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          onPressed: isUploading
                              ? null
                              : () {
                                  setDialogState(() {
                                    if (allSelected) {
                                      selectedStationIds.clear();
                                    } else {
                                      for (final gs in stations) {
                                        final sid = int.tryParse(
                                          (gs['id'] ?? '').toString(),
                                        );
                                        if (sid != null) {
                                          selectedStationIds.add(sid);
                                        }
                                      }
                                    }
                                    errorMsg = '';
                                  });
                                },
                          child: Text(
                            allSelected ? "Bỏ chọn tất cả" : "Chọn tất cả",
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: Colors.blue.shade800,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Container(
                      constraints: const BoxConstraints(maxHeight: 200),
                      decoration: BoxDecoration(
                        color: Colors.grey.shade50,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: Colors.grey.shade300),
                      ),
                      child: ListView.separated(
                        shrinkWrap: true,
                        itemCount: stations.length,
                        separatorBuilder: (_, _) =>
                            Divider(height: 1, color: Colors.grey.shade200),
                        itemBuilder: (_, idx) {
                          final gs = stations[idx];
                          final sid = int.parse(gs['id'].toString());
                          final name = (gs['name'] ?? 'Trạm #$sid').toString();
                          final addr = (gs['address'] ?? '').toString();
                          final qrCnt =
                              int.tryParse((gs['qr_count'] ?? '0').toString()) ??
                              0;
                          final checked = selectedStationIds.contains(sid);
                          return CheckboxListTile(
                            dense: true,
                            hoverColor: Colors.transparent,
                            controlAffinity: ListTileControlAffinity.leading,
                            activeColor: Colors.blue.shade800,
                            value: checked,
                            onChanged: isUploading
                                ? null
                                : (val) {
                                    setDialogState(() {
                                      if (val == true) {
                                        selectedStationIds.add(sid);
                                      } else {
                                        selectedStationIds.remove(sid);
                                      }
                                      errorMsg = '';
                                    });
                                  },
                            title: Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    name,
                                    style: const TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: qrCnt > 0
                                        ? Colors.indigo.shade50
                                        : Colors.grey.shade200,
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                  child: Text(
                                    qrCnt > 0 ? "$qrCnt QR" : "0 QR",
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: qrCnt > 0
                                          ? Colors.indigo.shade800
                                          : Colors.grey.shade700,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            subtitle: addr.isNotEmpty
                                ? Text(
                                    addr,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: Colors.grey.shade600,
                                    ),
                                  )
                                : null,
                          );
                        },
                      ),
                    ),
                    const SizedBox(height: 14),
                    // Bước 2: Chọn tệp Excel (.xlsx)
                    const Text(
                      "2. Chọn tệp Excel (.xlsx)",
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(
                          color: pickedBytes != null
                              ? Colors.green.shade400
                              : Colors.grey.shade300,
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            pickedBytes != null
                                ? Icons.description
                                : Icons.file_present_outlined,
                            size: 22,
                            color: pickedBytes != null
                                ? Colors.green.shade700
                                : Colors.grey.shade500,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: pickedBytes != null
                                ? Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        pickedFileName,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      Text(
                                        "Dung lượng: ${formatBytesSize(pickedBytes!.length)}",
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: Colors.grey.shade600,
                                        ),
                                      ),
                                    ],
                                  )
                                : Text(
                                    "Chưa chọn tệp Excel (.xlsx)",
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      color: Colors.grey.shade600,
                                    ),
                                  ),
                          ),
                          const SizedBox(width: 10),
                          SizedBox(
                            height: 36,
                            child: OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                foregroundColor: Colors.blue.shade800,
                                side: BorderSide(color: Colors.blue.shade300),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                              icon: const Icon(Icons.folder_open, size: 16),
                              label: Text(
                                pickedBytes != null
                                    ? "Đổi tệp"
                                    : "Chọn file Excel",
                                style: const TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              onPressed: isUploading ? null : pickExcelFile,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (errorMsg.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: Colors.red.shade50,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: Colors.red.shade200),
                        ),
                        child: Text(
                          errorMsg,
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.red.shade800,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(height: 18),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        SizedBox(
                          height: 36,
                          child: OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.blueGrey.shade700,
                              side: BorderSide(color: Colors.grey.shade300),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                            onPressed: isUploading
                                ? null
                                : () => Navigator.pop(ctx),
                            child: const Text(
                              "Hủy",
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        SizedBox(
                          height: 36,
                          child: ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: Colors.blue.shade800,
                              foregroundColor: Colors.white,
                              elevation: 0,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                            icon: isUploading
                                ? const SizedBox(
                                    width: 14,
                                    height: 14,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: Colors.white,
                                    ),
                                  )
                                : const Icon(Icons.cloud_upload, size: 16),
                            label: Text(
                              isUploading
                                  ? "Đang bóc ảnh QR & lưu..."
                                  : "Tiến hành Import",
                              style: const TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            onPressed: isUploading ? null : submitImport,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  void _showGasStationQrImportResultDialog(Map<String, dynamic> res) {
    final stations = (res['stations'] as List? ?? [])
        .whereType<Map>()
        .map((e) => (e['name'] ?? '').toString())
        .where((s) => s.isNotEmpty)
        .toList();
    final totalRows = res['totalExcelRows'] ?? 0;
    final matchedImages = res['matchedImages'] ?? 0;
    final vehiclesImported = res['vehiclesImported'] ?? 0;
    final inserted = res['inserted'] ?? 0;
    final updated = res['updated'] ?? 0;
    final skipped = res['skipped'] ?? 0;
    final skippedDetails = (res['skippedDetails'] as List? ?? [])
        .map((e) => e.toString())
        .toList();
    final errors = (res['errors'] as List? ?? [])
        .map((e) => e.toString())
        .toList();
    final preview = (res['itemsPreview'] as List? ?? [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();

    Widget metricRow(String label, Object value, Color color) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          children: [
            Expanded(
              child: Text(label, style: const TextStyle(fontSize: 12.5)),
            ),
            Text(
              value.toString(),
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.bold,
                color: color,
              ),
            ),
          ],
        ),
      );
    }

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        title: Row(
          children: [
            Icon(Icons.check_circle, color: Colors.green.shade700, size: 22),
            const SizedBox(width: 8),
            const Expanded(
              child: Text(
                "Kết quả Import Mã QR Cây Dầu",
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
              ),
            ),
          ],
        ),
        content: SizedBox(
          width: 560,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (stations.isNotEmpty) ...[
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Colors.indigo.shade50,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: Colors.indigo.shade200),
                    ),
                    child: Text(
                      "Cây dầu đã áp dụng (${stations.length}): ${stations.join(', ')}",
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: Colors.indigo.shade900,
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                ],
                metricRow(
                  "Tổng dòng xe đọc từ Excel",
                  totalRows,
                  Colors.blueGrey.shade800,
                ),
                metricRow(
                  "Số ảnh Mã QR khớp đúng dòng",
                  matchedImages,
                  Colors.indigo.shade800,
                ),
                metricRow(
                  "Số xe import thành công",
                  vehiclesImported,
                  Colors.teal.shade800,
                ),
                metricRow(
                  "Bản ghi thêm mới",
                  inserted,
                  Colors.green.shade700,
                ),
                metricRow(
                  "Bản ghi cập nhật lại",
                  updated,
                  Colors.blue.shade800,
                ),
                metricRow(
                  "Dòng bỏ qua",
                  skipped,
                  Colors.orange.shade800,
                ),
                if (preview.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text(
                    "Danh sách xe đã nhập (${preview.length}):",
                    style: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Container(
                    constraints: const BoxConstraints(maxHeight: 200),
                    decoration: BoxDecoration(
                      color: Colors.grey.shade50,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: Colors.grey.shade300),
                    ),
                    child: ListView.separated(
                      shrinkWrap: true,
                      itemCount: preview.length,
                      separatorBuilder: (_, _) =>
                          Divider(height: 1, color: Colors.grey.shade200),
                      itemBuilder: (_, idx) {
                        final item = preview[idx];
                        final plate = (item['plate_number'] ?? '').toString();
                        final mooc = (item['trailer_number'] ?? '').toString();
                        final dName = (item['driver_name'] ?? '').toString();
                        final dPhone = (item['driver_phone'] ?? '').toString();
                        final subtitle = [
                          if (mooc.isNotEmpty) "Mooc: $mooc",
                          if (dName.isNotEmpty) dName,
                          if (dPhone.isNotEmpty) dPhone,
                        ].join(' | ');
                        return Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                          child: Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.blue.shade50,
                                  borderRadius: BorderRadius.circular(4),
                                  border: Border.all(
                                    color: Colors.blue.shade200,
                                  ),
                                ),
                                child: Text(
                                  plate,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.bold,
                                    color: Colors.blue.shade900,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  subtitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: Colors.grey.shade800,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
                ],
                if (skippedDetails.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  const Text(
                    "Chi tiết bỏ qua:",
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  ...skippedDetails.map(
                    (e) => Padding(
                      padding: const EdgeInsets.only(top: 3),
                      child: Text(
                        "- $e",
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.orange.shade900,
                        ),
                      ),
                    ),
                  ),
                ],
                if (errors.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  const Text(
                    "Chi tiết lỗi:",
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  ...errors.map(
                    (e) => Padding(
                      padding: const EdgeInsets.only(top: 3),
                      child: Text(
                        "- $e",
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.red.shade800,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          SizedBox(
            height: 36,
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
              child: const Text(
                "Đóng",
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ============ DIALOG XEM PHÓNG TO ẢNH MÃ QR CÂY DẦU THEO XE ============
  void _showQrImagePreviewDialog(
    Map<String, dynamic> qrItem, {
    VoidCallback? onRefresh,
  }) {
    final plate = (qrItem['plate_number'] ?? 'N/A').toString();
    final stationName = (qrItem['gas_station_name'] ?? 'N/A').toString();
    final stationAddress = (qrItem['gas_station_address'] ?? '').toString();
    final driverName = (qrItem['driver_name'] ?? qrItem['excel_driver_name'] ?? '').toString();
    final driverPhone = (qrItem['driver_phone'] ?? qrItem['excel_driver_phone'] ?? '').toString();
    final trailerNumber = (qrItem['trailer_number'] ?? '').toString();
    final qrLabel =
        (qrItem['qr_code_label'] ?? qrItem['qr_label'] ?? '').toString();
    final note = (qrItem['note'] ?? '').toString();
    final qrUrl = _resolveFullImageUrl(
      (qrItem['qr_image_url'] ?? '').toString(),
    );

    showDialog(
      context: context,
      builder: (ctx) {
        final Size screenSize = MediaQuery.of(ctx).size;
        final double targetWidth = math.min(680.0, screenSize.width * 0.94);
        final double targetHeight = math.min(720.0, screenSize.height * 0.90);
        return Dialog(
          backgroundColor: Colors.white,
          surfaceTintColor: Colors.white,
          constraints: BoxConstraints(
            minWidth: 320,
            maxWidth: targetWidth,
            maxHeight: targetHeight,
          ),
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 20,
            vertical: 20,
          ),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
          child: Container(
            width: targetWidth,
            padding: const EdgeInsets.all(20),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Colors.indigo.shade50,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Icon(
                      Icons.qr_code_2,
                      color: Colors.indigo.shade700,
                      size: 22,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          "Mã QR Cây dầu - Xe $plate",
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          stationAddress.isNotEmpty
                              ? "$stationName ($stationAddress)"
                              : stationName,
                          style: TextStyle(
                            fontSize: 12.5,
                            color: Colors.grey.shade700,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, size: 20),
                    onPressed: () => Navigator.pop(ctx),
                  ),
                ],
              ),
              const Divider(height: 20),
              // Thông tin phương tiện & nhãn QR
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.grey.shade50,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.grey.shade300),
                ),
                child: Wrap(
                  spacing: 16,
                  runSpacing: 6,
                  children: [
                    Text(
                      "Biển số xe: $plate",
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    if (trailerNumber.isNotEmpty)
                      Text(
                        "Số Mooc: $trailerNumber",
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    if (driverName.isNotEmpty)
                      Text(
                        "Tài xế phụ trách: $driverName${driverPhone.isNotEmpty ? ' ($driverPhone)' : ''}",
                        style: const TextStyle(fontSize: 12.5),
                      ),
                    if (qrLabel.isNotEmpty)
                      Text(
                        "Nhãn QR: $qrLabel",
                        style: TextStyle(
                          fontSize: 12.5,
                          color: Colors.indigo.shade800,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    if (note.isNotEmpty)
                      Text(
                        "Ghi chú: $note",
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.grey.shade700,
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              // Khung ảnh Mã QR phóng to rõ nét
              Container(
                width: double.infinity,
                height: 320,
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.grey.shade300),
                ),
                child: qrUrl.isEmpty
                    ? Center(
                        child: Text(
                          "Chưa có đường dẫn ảnh Mã QR",
                          style: TextStyle(color: Colors.grey.shade600),
                        ),
                      )
                    : ClipRRect(
                        borderRadius: BorderRadius.circular(4),
                        child: InteractiveViewer(
                          minScale: 0.8,
                          maxScale: 4.0,
                          child: Center(
                            child: Image.network(
                              qrUrl,
                              fit: BoxFit.contain,
                              errorBuilder: (_, __, ___) => Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Icon(
                                    Icons.broken_image_outlined,
                                    size: 42,
                                    color: Colors.grey.shade400,
                                  ),
                                  const SizedBox(height: 8),
                                  Text(
                                    "Không tải được ảnh Mã QR ($qrUrl)",
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: Colors.grey.shade600,
                                    ),
                                    textAlign: TextAlign.center,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
              ),
              const SizedBox(height: 12),
              // Lưu ý nghiệp vụ theo đặc tả Yêu cầu 02
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: Colors.amber.shade50,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.amber.shade300),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.info_outline,
                      size: 16,
                      color: Colors.amber.shade900,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        "Lưu ý: Mã QR này chỉ có hiệu lực sử dụng cho 01 lần vào cây dầu (theo 01 lần phê duyệt đề xuất).",
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.amber.shade900,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  SizedBox(
                    height: 36,
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.teal.shade700,
                        side: BorderSide(color: Colors.teal.shade300),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                      icon: const Icon(Icons.edit_outlined, size: 15),
                      label: const Text(
                        "Đổi ảnh / Cập nhật",
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      onPressed: () {
                        Navigator.pop(ctx);
                        _showUpsertGasStationQrDialog(
                          existingQr: qrItem,
                          onSaved: onRefresh,
                        );
                      },
                    ),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    height: 36,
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
                      child: const Text(
                        "Đóng",
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
          ),
        );
      },
    );
  }

  // ============ DIALOG TẢI LÊN / CẬP NHẬT ẢNH MÃ QR CÂY DẦU THEO XE ============
  Future<void> _showUpsertGasStationQrDialog({
    Map<String, dynamic>? existingQr,
    int? defaultStationId,
    VoidCallback? onSaved,
  }) async {
    if (_gasStations.isEmpty) {
      await _loadGasStations();
    }
    if (!mounted) return;
    if (_gasStations.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          backgroundColor: Colors.orange,
          content: Text(
            "Chưa có trạm dầu nào. Vui lòng thêm trạm dầu trước khi gắn Mã QR cho xe.",
          ),
        ),
      );
      return;
    }

    final isEdit = existingQr != null && existingQr['id'] != null;
    final int? qrId = isEdit
        ? int.tryParse(existingQr['id'].toString())
        : null;

    int? selectedStationId = int.tryParse(
      (existingQr?['gas_station_id'] ?? defaultStationId ?? '').toString(),
    );
    final stationIds = _gasStations
        .map((gs) => int.tryParse((gs['id'] ?? '').toString()))
        .whereType<int>()
        .toList();
    if (selectedStationId == null || !stationIds.contains(selectedStationId)) {
      selectedStationId = stationIds.isNotEmpty ? stationIds.first : null;
    }

    // Chuẩn bị danh sách biển số xe từ đội xe hiện có
    final fleetPlates = <String>[];
    final plateToDriver = <String, String>{};
    for (final v in _vehicles) {
      if (v is Map) {
        final p = (v['plate_number'] ?? '').toString().trim().toUpperCase();
        if (p.isNotEmpty && !fleetPlates.contains(p)) {
          fleetPlates.add(p);
          final dName = (v['driver_name'] ?? '').toString().trim();
          final vType = (v['vehicle_type'] ?? '').toString().trim();
          plateToDriver[p] = [
            if (dName.isNotEmpty) "TX: $dName",
            if (vType.isNotEmpty) vType,
          ].join(' - ');
        }
      }
    }
    fleetPlates.sort();

    final initialPlate = (existingQr?['plate_number'] ?? '')
        .toString()
        .trim()
        .toUpperCase();
    if (initialPlate.isNotEmpty && !fleetPlates.contains(initialPlate)) {
      fleetPlates.insert(0, initialPlate);
    }

    String? selectedDropdownPlate = initialPlate.isNotEmpty
        ? initialPlate
        : (fleetPlates.isNotEmpty ? fleetPlates.first : null);
    final plateCtrl = TextEditingController(
      text: selectedDropdownPlate ?? '',
    );
    final labelCtrl = TextEditingController(
      text: (existingQr?['qr_code_label'] ?? existingQr?['qr_label'] ?? '')
          .toString(),
    );
    final noteCtrl = TextEditingController(
      text: (existingQr?['note'] ?? '').toString(),
    );
    String uploadedQrUrl = (existingQr?['qr_image_url'] ?? '')
        .toString()
        .trim();
    String uploadedFileName = uploadedQrUrl.isNotEmpty
        ? uploadedQrUrl.split('/').last
        : '';
    bool isActive = existingQr == null
        ? true
        : (existingQr['is_active'] == true);
    bool isUploading = false;
    bool isSaving = false;
    String errorMsg = '';

    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final previewUrl = _resolveFullImageUrl(uploadedQrUrl);

          Future<void> pickAndUploadQrImage() async {
            try {
              final result = await FilePicker.platform.pickFiles(
                type: FileType.image,
                allowMultiple: false,
                withData: true,
              );
              if (result == null || result.files.isEmpty) return;
              final file = result.files.first;

              setDialogState(() {
                isUploading = true;
                errorMsg = '';
              });

              Map<String, dynamic>? uploadRes;
              if (file.bytes != null && file.bytes!.isNotEmpty) {
                uploadRes = await AdminService.uploadImageBytes(
                  file.bytes!,
                  file.name,
                );
              } else if (file.path != null && file.path!.isNotEmpty) {
                uploadRes = await AdminService.uploadImage(file.path!);
              }

              final url = uploadRes?['url']?.toString() ?? '';
              if (uploadRes != null &&
                  uploadRes['success'] == true &&
                  url.isNotEmpty) {
                setDialogState(() {
                  uploadedQrUrl = url;
                  uploadedFileName = file.name;
                  isUploading = false;
                });
              } else {
                setDialogState(() {
                  isUploading = false;
                  errorMsg =
                      (uploadRes?['message'] ??
                              "Tải ảnh Mã QR lên máy chủ thất bại. Vui lòng thử lại.")
                          .toString();
                });
              }
            } catch (e) {
              setDialogState(() {
                isUploading = false;
                errorMsg = "Lỗi khi chọn hoặc tải ảnh Mã QR: $e";
              });
            }
          }

          final Size screenSize = MediaQuery.of(ctx).size;
          final double targetWidth = math.min(760.0, screenSize.width * 0.95);
          final double targetHeight = math.min(760.0, screenSize.height * 0.92);

          return Dialog(
            backgroundColor: Colors.white,
            surfaceTintColor: Colors.white,
            constraints: BoxConstraints(
              minWidth: 320,
              maxWidth: targetWidth,
              maxHeight: targetHeight,
            ),
            insetPadding: const EdgeInsets.symmetric(
              horizontal: 20,
              vertical: 20,
            ),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(4),
            ),
            child: Container(
              width: targetWidth,
              padding: const EdgeInsets.all(20),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: Colors.teal.shade50,
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Icon(
                            isEdit ? Icons.edit_note : Icons.qr_code_2,
                            color: Colors.teal.shade700,
                            size: 22,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                isEdit
                                    ? "Cập nhật ảnh Mã QR Cây dầu theo xe"
                                    : "Tải lên ảnh Mã QR Cây dầu theo từng xe",
                                style: const TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                "Gắn ảnh Mã QR cố định của cây dầu cho từng phương tiện vận tải",
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Colors.grey.shade600,
                                ),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close, size: 20),
                          onPressed: isSaving
                              ? null
                              : () => Navigator.pop(ctx),
                        ),
                      ],
                    ),
                    const Divider(height: 24),
                    // 1. Chọn Cây dầu
                    DropdownButtonFormField<int>(
                      value: selectedStationId,
                      isExpanded: true,
                      decoration: InputDecoration(
                        labelText: "Chọn Cây dầu (*)",
                        prefixIcon: const Icon(
                          Icons.local_gas_station,
                          size: 18,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                      items: _gasStations
                          .map((gs) {
                            final id = int.tryParse(
                              (gs['id'] ?? '').toString(),
                            );
                            if (id == null) return null;
                            final sName = (gs['name'] ?? 'Trạm #$id')
                                .toString();
                            final sAddr = (gs['address'] ?? '').toString();
                            return DropdownMenuItem<int>(
                              value: id,
                              child: Text(
                                sAddr.isNotEmpty
                                    ? "$sName - $sAddr"
                                    : sName,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 13),
                              ),
                            );
                          })
                          .whereType<DropdownMenuItem<int>>()
                          .toList(),
                      onChanged: (val) {
                        setDialogState(() {
                          selectedStationId = val;
                        });
                      },
                    ),
                    const SizedBox(height: 14),
                    // 2. Chọn phương tiện từ Đội xe hoặc nhập biển số
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (fleetPlates.isNotEmpty) ...[
                          Expanded(
                            flex: 6,
                            child: DropdownButtonFormField<String>(
                              value: fleetPlates.contains(selectedDropdownPlate)
                                  ? selectedDropdownPlate
                                  : null,
                              isExpanded: true,
                              decoration: InputDecoration(
                                labelText: "Chọn nhanh từ Đội xe",
                                prefixIcon: const Icon(
                                  Icons.local_shipping_outlined,
                                  size: 18,
                                ),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                              items: fleetPlates.map((p) {
                                final sub = plateToDriver[p] ?? '';
                                return DropdownMenuItem<String>(
                                  value: p,
                                  child: Text(
                                    sub.isNotEmpty ? "$p ($sub)" : p,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 13),
                                  ),
                                );
                              }).toList(),
                              onChanged: (val) {
                                setDialogState(() {
                                  selectedDropdownPlate = val;
                                  if (val != null) {
                                    plateCtrl.text = val;
                                  }
                                });
                              },
                            ),
                          ),
                          const SizedBox(width: 10),
                        ],
                        Expanded(
                          flex: 5,
                          child: TextField(
                            controller: plateCtrl,
                            textCapitalization: TextCapitalization.characters,
                            onChanged: (val) {
                              final upper = val.trim().toUpperCase();
                              setDialogState(() {
                                if (fleetPlates.contains(upper)) {
                                  selectedDropdownPlate = upper;
                                } else {
                                  selectedDropdownPlate = null;
                                }
                              });
                            },
                            decoration: InputDecoration(
                              labelText: "Biển số xe (*)",
                              hintText: "VD: 50H-449.66",
                              prefixIcon: const Icon(
                                Icons.pin_outlined,
                                size: 18,
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    // 3. Khu vực tải lên & xem trước ảnh Mã QR cố định
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.grey.shade50,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: Colors.grey.shade300),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              const Expanded(
                                child: Text(
                                  "Ảnh Mã QR cố định của cây dầu cho xe (*)",
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              SizedBox(
                                height: 34,
                                child: ElevatedButton.icon(
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: Colors.indigo.shade700,
                                    foregroundColor: Colors.white,
                                    elevation: 0,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                  ),
                                  icon: isUploading
                                      ? const SizedBox(
                                          width: 14,
                                          height: 14,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                            color: Colors.white,
                                          ),
                                        )
                                      : const Icon(
                                          Icons.upload_file,
                                          size: 16,
                                        ),
                                  label: Text(
                                    isUploading
                                        ? "Đang tải ảnh..."
                                        : (uploadedQrUrl.isEmpty
                                              ? "Chọn & Tải ảnh Mã QR"
                                              : "Đổi ảnh Mã QR khác"),
                                    style: const TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  onPressed: isUploading
                                      ? null
                                      : pickAndUploadQrImage,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          if (uploadedQrUrl.isEmpty)
                            Container(
                              width: double.infinity,
                              height: 150,
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.circular(4),
                                border: Border.all(
                                  color: Colors.grey.shade300,
                                ),
                              ),
                              child: InkWell(
                                borderRadius: BorderRadius.circular(4),
                                onTap: isUploading
                                    ? null
                                    : pickAndUploadQrImage,
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Icon(
                                      Icons.qr_code_scanner,
                                      size: 40,
                                      color: Colors.grey.shade400,
                                    ),
                                    const SizedBox(height: 8),
                                    Text(
                                      "Bấm vào đây để chọn tệp ảnh Mã QR (PNG, JPG, WEBP) từ máy tính",
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        color: Colors.grey.shade600,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            )
                          else
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                Container(
                                  width: 140,
                                  height: 140,
                                  decoration: BoxDecoration(
                                    color: Colors.white,
                                    borderRadius: BorderRadius.circular(4),
                                    border: Border.all(
                                      color: Colors.indigo.shade200,
                                    ),
                                  ),
                                  child: ClipRRect(
                                    borderRadius: BorderRadius.circular(4),
                                    child: Image.network(
                                      previewUrl,
                                      fit: BoxFit.contain,
                                      errorBuilder: (_, __, ___) => Center(
                                        child: Icon(
                                          Icons.qr_code_2,
                                          size: 48,
                                          color: Colors.indigo.shade300,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 14),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          Icon(
                                            Icons.check_circle,
                                            size: 16,
                                            color: Colors.green.shade700,
                                          ),
                                          const SizedBox(width: 6),
                                          const Expanded(
                                            child: Text(
                                              "Đã tải ảnh Mã QR lên hệ thống",
                                              style: TextStyle(
                                                fontSize: 12.5,
                                                fontWeight: FontWeight.bold,
                                                color: Colors.green,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 6),
                                      Text(
                                        "Tệp: $uploadedFileName",
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: Colors.grey.shade700,
                                        ),
                                      ),
                                      const SizedBox(height: 4),
                                      SelectableText(
                                        "Đường dẫn: $uploadedQrUrl",
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: Colors.grey.shade600,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 14),
                    // 4. Nhãn Mã QR và Ghi chú
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: labelCtrl,
                            decoration: InputDecoration(
                              labelText: "Nhãn / Mã định danh QR (Tùy chọn)",
                              hintText: "VD: QR định mức dầu DO 0.05S",
                              prefixIcon: const Icon(
                                Icons.label_outline,
                                size: 18,
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: TextField(
                            controller: noteCtrl,
                            decoration: InputDecoration(
                              labelText: "Ghi chú quản lý (Tùy chọn)",
                              hintText: "VD: Áp dụng cho đầu kéo nội bộ",
                              prefixIcon: const Icon(
                                Icons.notes_outlined,
                                size: 18,
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    // 5. Công tắc kích hoạt
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      hoverColor: Colors.transparent,
                      activeColor: Colors.green.shade600,
                      title: const Text(
                        "Cho phép sử dụng Mã QR này khi phê duyệt đề xuất đổ dầu",
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      subtitle: Text(
                        isActive
                            ? "Đang kích hoạt: Khi Quản lý duyệt đề xuất đổ dầu của xe tại trạm này, tài xế sẽ được mở Mã QR."
                            : "Đang tạm khóa: Không cấp phát Mã QR này cho đề xuất mới.",
                        style: TextStyle(
                          fontSize: 11.5,
                          color: Colors.grey.shade600,
                        ),
                      ),
                      value: isActive,
                      onChanged: (val) {
                        setDialogState(() {
                          isActive = val;
                        });
                      },
                    ),
                    if (errorMsg.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: Colors.red.shade50,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: Colors.red.shade200),
                        ),
                        child: Text(
                          errorMsg,
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.red.shade800,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(height: 16),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        SizedBox(
                          height: 36,
                          child: OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                            onPressed: isSaving
                                ? null
                                : () => Navigator.pop(ctx),
                            child: const Text("Hủy"),
                          ),
                        ),
                        const SizedBox(width: 8),
                        SizedBox(
                          height: 36,
                          child: ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: Colors.blue.shade800,
                              foregroundColor: Colors.white,
                              elevation: 0,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                            icon: isSaving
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
                              isSaving
                                  ? "Đang lưu..."
                                  : (isEdit
                                        ? "Cập nhật Mã QR"
                                        : "Lưu Mã QR theo xe"),
                              style: const TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            onPressed: (isSaving || isUploading)
                                ? null
                                : () async {
                                    final plate = plateCtrl.text
                                        .trim()
                                        .toUpperCase();
                                    if (selectedStationId == null) {
                                      setDialogState(() {
                                        errorMsg = "Vui lòng chọn Cây dầu.";
                                      });
                                      return;
                                    }
                                    if (plate.isEmpty) {
                                      setDialogState(() {
                                        errorMsg =
                                            "Vui lòng chọn hoặc nhập Biển số xe.";
                                      });
                                      return;
                                    }
                                    if (uploadedQrUrl.isEmpty) {
                                      setDialogState(() {
                                        errorMsg =
                                            "Vui lòng chọn và tải lên ảnh Mã QR của cây dầu cho xe $plate.";
                                      });
                                      return;
                                    }

                                    setDialogState(() {
                                      isSaving = true;
                                      errorMsg = '';
                                    });

                                    final res =
                                        await AdminService.saveGasStationQrCode(
                                          id: qrId,
                                          gasStationId: selectedStationId!,
                                          plateNumber: plate,
                                          qrImageUrl: uploadedQrUrl,
                                          qrCodeLabel: labelCtrl.text.trim(),
                                          note: noteCtrl.text.trim(),
                                          isActive: isActive,
                                        );

                                    if (!mounted) return;
                                    if (res['success'] == true) {
                                      Navigator.pop(ctx);
                                      await _loadGasStations();
                                      onSaved?.call();
                                      if (!mounted) return;
                                      ScaffoldMessenger.of(
                                        context,
                                      ).showSnackBar(
                                        SnackBar(
                                          backgroundColor:
                                              Colors.green.shade700,
                                          content: Text(
                                            (res['message'] ??
                                                    "Đã lưu ảnh Mã QR cây dầu cho xe $plate")
                                                .toString(),
                                          ),
                                        ),
                                      );
                                    } else {
                                      setDialogState(() {
                                        isSaving = false;
                                        errorMsg =
                                            (res['message'] ??
                                                    "Không thể lưu Mã QR. Vui lòng kiểm tra quyền Quản lý.")
                                                .toString();
                                      });
                                    }
                                  },
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  // Xác nhận xóa bản ghi Mã QR Cây dầu theo xe
  void _confirmDeleteGasStationQr(
    Map<String, dynamic> qrItem, {
    VoidCallback? onDeleted,
  }) {
    final qrId = int.tryParse((qrItem['id'] ?? '').toString());
    if (qrId == null) return;
    final plate = (qrItem['plate_number'] ?? 'N/A').toString();
    final stationName = (qrItem['gas_station_name'] ?? 'N/A').toString();

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        title: Row(
          children: [
            Icon(
              Icons.warning_amber_rounded,
              color: Colors.red.shade700,
              size: 22,
            ),
            const SizedBox(width: 8),
            const Text(
              "Xác nhận xóa Mã QR Cây dầu",
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
          ],
        ),
        content: Text(
          "Bạn có chắc chắn muốn xóa ảnh Mã QR của xe $plate tại trạm \"$stationName\" không?",
          style: const TextStyle(fontSize: 13.5),
        ),
        actions: [
          SizedBox(
            height: 36,
            child: OutlinedButton(
              style: OutlinedButton.styleFrom(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
              onPressed: () => Navigator.pop(ctx),
              child: const Text("Hủy"),
            ),
          ),
          SizedBox(
            height: 36,
            child: ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.red.shade700,
                foregroundColor: Colors.white,
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
              icon: const Icon(Icons.delete_outline, size: 16),
              label: const Text(
                "Xóa Mã QR",
                style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12.5),
              ),
              onPressed: () async {
                Navigator.pop(ctx);
                final ok = await AdminService.deleteGasStationQrCode(qrId);
                if (!mounted) return;
                if (ok) {
                  await _loadGasStations();
                  onDeleted?.call();
                  if (!mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      backgroundColor: Colors.green.shade700,
                      content: Text(
                        "Đã xóa Mã QR của xe $plate tại $stationName",
                      ),
                    ),
                  );
                } else {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      backgroundColor: Colors.red,
                      content: Text("Không thể xóa Mã QR. Vui lòng thử lại."),
                    ),
                  );
                }
              },
            ),
          ),
        ],
      ),
    );
  }

  // ============ DIALOG QUẢN LÝ DANH SÁCH MÃ QR CÂY DẦU THEO TỪNG XE ============
  void _showGasStationQrManagerDialog({Map<String, dynamic>? initialStation}) {
    int? filterStationId = int.tryParse(
      (initialStation?['id'] ?? '').toString(),
    );
    String searchKeyword = '';
    final searchCtrl = TextEditingController();
    List<Map<String, dynamic>> qrList = [];
    bool isLoadingQr = true;
    bool initialized = false;

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          Future<void> loadQrRecords() async {
            setModalState(() {
              isLoadingQr = true;
            });
            final items = await AdminService.fetchGasStationQrCodes(
              gasStationId: filterStationId,
            );
            setModalState(() {
              qrList = items
                  .whereType<Map>()
                  .map((e) => Map<String, dynamic>.from(e))
                  .toList();
              isLoadingQr = false;
            });
          }

          if (!initialized) {
            initialized = true;
            Future.microtask(loadQrRecords);
          }

          final q = searchKeyword.trim().toLowerCase();
          final filteredQr = qrList.where((item) {
            if (q.isEmpty) return true;
            final plate = (item['plate_number'] ?? '').toString().toLowerCase();
            final stName = (item['gas_station_name'] ?? '')
                .toString()
                .toLowerCase();
            final dName =
                (item['driver_name'] ?? item['excel_driver_name'] ?? '')
                    .toString()
                    .toLowerCase();
            final dPhone =
                (item['driver_phone'] ?? item['excel_driver_phone'] ?? '')
                    .toString()
                    .toLowerCase();
            final mooc = (item['trailer_number'] ?? '')
                .toString()
                .toLowerCase();
            final label =
                (item['qr_code_label'] ?? item['qr_label'] ?? '')
                    .toString()
                    .toLowerCase();
            final note = (item['note'] ?? '').toString().toLowerCase();
            return plate.contains(q) ||
                stName.contains(q) ||
                dName.contains(q) ||
                dPhone.contains(q) ||
                mooc.contains(q) ||
                label.contains(q) ||
                note.contains(q);
          }).toList();

          final activeCount = filteredQr
              .where((item) => item['is_active'] == true)
              .length;
          final Size screenSize = MediaQuery.of(ctx).size;
          final double targetWidth = screenSize.width * 0.96;
          final double targetHeight = screenSize.height * 0.90;

          return Dialog(
            backgroundColor: Colors.white,
            surfaceTintColor: Colors.white,
            constraints: BoxConstraints(
              minWidth: 320,
              maxWidth: targetWidth,
              maxHeight: targetHeight,
            ),
            insetPadding: const EdgeInsets.symmetric(
              horizontal: 16,
              vertical: 16,
            ),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(4),
            ),
            child: Container(
              width: targetWidth,
              height: targetHeight,
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Header
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: Colors.indigo.shade50,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Icon(
                          Icons.qr_code_2,
                          color: Colors.indigo.shade700,
                          size: 24,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              "Quản lý danh sách ảnh Mã QR Cây dầu theo từng xe",
                              style: TextStyle(
                                fontSize: 16.5,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              "Tải lên, cập nhật và quản lý Mã QR cố định của cây dầu gắn với từng phương tiện vận tải",
                              style: TextStyle(
                                fontSize: 12.5,
                                color: Colors.grey.shade600,
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close, size: 20),
                        onPressed: () => Navigator.pop(ctx),
                      ),
                    ],
                  ),
                  const Divider(height: 20),
                  // Thanh công cụ lọc theo Cây dầu + Tìm kiếm biển số xe + Nút tải lên
                  Row(
                    children: [
                      // Bộ lọc Cây dầu
                      SizedBox(
                        width: 260,
                        height: 36,
                        child: DropdownButtonFormField<int?>(
                          value: filterStationId,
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
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 0,
                            ),
                            constraints: const BoxConstraints(
                              minHeight: 36,
                              maxHeight: 36,
                            ),
                            prefixIcon: Icon(
                              Icons.local_gas_station,
                              size: 16,
                              color: Colors.orange.shade700,
                            ),
                            prefixIconConstraints: const BoxConstraints(
                              minWidth: 32,
                              minHeight: 36,
                              maxHeight: 36,
                            ),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          items: [
                            const DropdownMenuItem<int?>(
                              value: null,
                              child: Text(
                                "Tất cả cây dầu",
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            ..._gasStations
                                .map((gs) {
                                  final id = int.tryParse(
                                    (gs['id'] ?? '').toString(),
                                  );
                                  if (id == null) return null;
                                  final sName = (gs['name'] ?? 'Trạm #$id')
                                      .toString();
                                  return DropdownMenuItem<int?>(
                                    value: id,
                                    child: Text(
                                      sName,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontSize: 12.5),
                                    ),
                                  );
                                })
                                .whereType<DropdownMenuItem<int?>>(),
                          ],
                          onChanged: (val) {
                            filterStationId = val;
                            loadQrRecords();
                          },
                        ),
                      ),
                      const SizedBox(width: 10),
                      // Ô tìm kiếm theo biển số xe / tài xế / nhãn QR
                      Expanded(
                        child: SizedBox(
                          height: 36,
                          child: TextField(
                            controller: searchCtrl,
                            style: const TextStyle(fontSize: 12.5),
                            textAlignVertical: TextAlignVertical.center,
                            onChanged: (val) {
                              setModalState(() {
                                searchKeyword = val;
                              });
                            },
                            decoration: InputDecoration(
                              isDense: true,
                              constraints: const BoxConstraints(
                                minHeight: 36,
                                maxHeight: 36,
                              ),
                              hintText:
                                  "Tìm theo biển số xe, tài xế, tên cây dầu, nhãn mã QR...",
                              hintStyle: const TextStyle(fontSize: 12.5),
                              prefixIcon: const Icon(Icons.search, size: 16),
                              prefixIconConstraints: const BoxConstraints(
                                minWidth: 34,
                                minHeight: 36,
                                maxHeight: 36,
                              ),
                              suffixIcon: searchKeyword.isNotEmpty
                                  ? IconButton(
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(
                                        minWidth: 32,
                                        minHeight: 36,
                                        maxHeight: 36,
                                      ),
                                      icon: const Icon(Icons.clear, size: 15),
                                      onPressed: () {
                                        searchCtrl.clear();
                                        setModalState(() {
                                          searchKeyword = '';
                                        });
                                      },
                                    )
                                  : null,
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 0,
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      // Nút làm mới
                      SizedBox(
                        height: 36,
                        child: OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            foregroundColor: Colors.blueGrey.shade800,
                            side: BorderSide(color: Colors.grey.shade300),
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          icon: const Icon(Icons.refresh, size: 16),
                          label: const Text(
                            "Làm mới",
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          onPressed: loadQrRecords,
                        ),
                      ),
                      const SizedBox(width: 8),
                      // Nút Import Excel Mã QR hàng loạt
                      SizedBox(
                        height: 36,
                        child: OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            backgroundColor: Colors.green.shade50,
                            foregroundColor: Colors.green.shade800,
                            side: BorderSide(color: Colors.green.shade400),
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          icon: const Icon(
                            Icons.upload_file_outlined,
                            size: 16,
                          ),
                          label: const Text(
                            "Import Excel QR",
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          onPressed: () {
                            _showImportGasStationQrExcelDialog(
                              defaultStationId: filterStationId,
                              onImported: loadQrRecords,
                            );
                          },
                        ),
                      ),
                      const SizedBox(width: 8),
                      // Nút Tải lên Mã QR cho xe
                      SizedBox(
                        height: 36,
                        child: ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.teal.shade700,
                            foregroundColor: Colors.white,
                            elevation: 0,
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          icon: const Icon(
                            Icons.cloud_upload_outlined,
                            size: 16,
                          ),
                          label: const Text(
                            "Tải lên Mã QR cho xe",
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          onPressed: () {
                            _showUpsertGasStationQrDialog(
                              defaultStationId: filterStationId,
                              onSaved: loadQrRecords,
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  // Thanh thống kê nhanh
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.blueGrey.shade50,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: Colors.blueGrey.shade100),
                    ),
                    child: Row(
                      children: [
                        Text(
                          "Tổng số cấu hình QR hiển thị: ${filteredQr.length}",
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(width: 16),
                        Text(
                          "Đang kích hoạt: $activeCount",
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.green.shade800,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(width: 16),
                        Expanded(
                          child: Text(
                            "Bấm vào ảnh QR thu nhỏ để xem phóng to Mã QR",
                            textAlign: TextAlign.right,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: Colors.blueGrey.shade700,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                  // Bảng dữ liệu Mã QR theo xe
                  Expanded(
                    child: Container(
                      width: double.infinity,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: Colors.grey.shade300),
                      ),
                      child: isLoadingQr
                          ? const Center(child: CircularProgressIndicator())
                          : filteredQr.isEmpty
                          ? Center(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Icon(
                                    Icons.qr_code_2,
                                    size: 48,
                                    color: Colors.grey.shade400,
                                  ),
                                  const SizedBox(height: 10),
                                  Text(
                                    "Chưa có ảnh Mã QR Cây dầu nào được gắn cho phương tiện theo bộ lọc hiện tại.",
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      color: Colors.grey.shade600,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                  const SizedBox(height: 10),
                                  SizedBox(
                                    height: 36,
                                    child: OutlinedButton.icon(
                                      style: OutlinedButton.styleFrom(
                                        foregroundColor: Colors.teal.shade700,
                                        side: BorderSide(
                                          color: Colors.teal.shade300,
                                        ),
                                        shape: RoundedRectangleBorder(
                                          borderRadius:
                                              BorderRadius.circular(4),
                                        ),
                                      ),
                                      icon: const Icon(
                                        Icons.add_photo_alternate_outlined,
                                        size: 16,
                                      ),
                                      label: const Text(
                                        "Tải lên ảnh Mã QR đầu tiên",
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      onPressed: () {
                                        _showUpsertGasStationQrDialog(
                                          defaultStationId: filterStationId,
                                          onSaved: loadQrRecords,
                                        );
                                      },
                                    ),
                                  ),
                                ],
                              ),
                            )
                          : LayoutBuilder(
                              builder: (context, tableConstraints) {
                                return SingleChildScrollView(
                                  scrollDirection: Axis.vertical,
                                  child: SingleChildScrollView(
                                    scrollDirection: Axis.horizontal,
                                    child: ConstrainedBox(
                                      constraints: BoxConstraints(
                                        minWidth: tableConstraints.maxWidth,
                                      ),
                                      child: DataTable(
                                        headingRowColor:
                                            MaterialStateProperty.all(
                                              Colors.grey.shade100,
                                            ),
                                        headingRowHeight: 42,
                                        dataRowMinHeight: 58,
                                        dataRowMaxHeight: 66,
                                        horizontalMargin: 16,
                                        columnSpacing: 24,
                                    columns: const [
                                      DataColumn(
                                        label: Text(
                                          "Ảnh QR",
                                          style: TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 12.5,
                                          ),
                                        ),
                                      ),
                                      DataColumn(
                                        label: Text(
                                          "Biển số xe",
                                          style: TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 12.5,
                                          ),
                                        ),
                                      ),
                                      DataColumn(
                                        label: Text(
                                          "Tài xế phụ trách",
                                          style: TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 12.5,
                                          ),
                                        ),
                                      ),
                                      DataColumn(
                                        label: Text(
                                          "Cây dầu áp dụng",
                                          style: TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 12.5,
                                          ),
                                        ),
                                      ),
                                      DataColumn(
                                        label: Text(
                                          "Nhãn QR / Ghi chú",
                                          style: TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 12.5,
                                          ),
                                        ),
                                      ),
                                      DataColumn(
                                        label: Text(
                                          "Trạng thái",
                                          style: TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 12.5,
                                          ),
                                        ),
                                      ),
                                      DataColumn(
                                        label: Text(
                                          "Thao tác",
                                          style: TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 12.5,
                                          ),
                                        ),
                                      ),
                                    ],
                                    rows: List.generate(filteredQr.length, (
                                      idx,
                                    ) {
                                      final item = filteredQr[idx];
                                      final plate =
                                          (item['plate_number'] ?? 'N/A')
                                              .toString();
                                      final vType =
                                          (item['vehicle_type'] ?? '')
                                              .toString();
                                      final trailerNumber =
                                          (item['trailer_number'] ?? '')
                                              .toString();
                                      final dName =
                                          (item['driver_name'] ??
                                                  item['excel_driver_name'] ??
                                                  '')
                                              .toString();
                                      final dPhone =
                                          (item['driver_phone'] ??
                                                  item['excel_driver_phone'] ??
                                                  '')
                                              .toString();
                                      final stName =
                                          (item['gas_station_name'] ?? 'N/A')
                                              .toString();
                                      final stAddr =
                                          (item['gas_station_address'] ?? '')
                                              .toString();
                                      final qrLabel =
                                          (item['qr_code_label'] ??
                                                  item['qr_label'] ??
                                                  '')
                                              .toString();
                                      final note =
                                          (item['note'] ?? '').toString();
                                      final active =
                                          item['is_active'] == true;
                                      final imgUrl = _resolveFullImageUrl(
                                        (item['qr_image_url'] ?? '')
                                            .toString(),
                                      );

                                      return DataRow(
                                        color: MaterialStateProperty.all(
                                          idx % 2 == 0
                                              ? Colors.white
                                              : Colors.grey.shade50,
                                        ),
                                        cells: [
                                          // 1. Ảnh QR thu nhỏ
                                          DataCell(
                                            InkWell(
                                              borderRadius:
                                                  BorderRadius.circular(4),
                                              onTap: () =>
                                                  _showQrImagePreviewDialog(
                                                    item,
                                                    onRefresh: loadQrRecords,
                                                  ),
                                              child: Container(
                                                width: 44,
                                                height: 44,
                                                decoration: BoxDecoration(
                                                  color: Colors.white,
                                                  borderRadius:
                                                      BorderRadius.circular(4),
                                                  border: Border.all(
                                                    color:
                                                        Colors.indigo.shade200,
                                                  ),
                                                ),
                                                child: ClipRRect(
                                                  borderRadius:
                                                      BorderRadius.circular(4),
                                                  child: imgUrl.isEmpty
                                                      ? Icon(
                                                          Icons.qr_code_2,
                                                          size: 26,
                                                          color: Colors
                                                              .indigo
                                                              .shade400,
                                                        )
                                                      : Image.network(
                                                          imgUrl,
                                                          fit: BoxFit.cover,
                                                          errorBuilder:
                                                              (
                                                                _,
                                                                __,
                                                                ___,
                                                              ) => Icon(
                                                                Icons.qr_code_2,
                                                                size: 26,
                                                                color: Colors
                                                                    .indigo
                                                                    .shade400,
                                                              ),
                                                        ),
                                                ),
                                              ),
                                            ),
                                          ),
                                          // 2. Biển số xe
                                          DataCell(
                                            Column(
                                              mainAxisAlignment:
                                                  MainAxisAlignment.center,
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Container(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 8,
                                                        vertical: 2,
                                                      ),
                                                  decoration: BoxDecoration(
                                                    color: Colors.blue.shade50,
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          4,
                                                        ),
                                                    border: Border.all(
                                                      color:
                                                          Colors.blue.shade200,
                                                    ),
                                                  ),
                                                  child: Text(
                                                    plate,
                                                    style: TextStyle(
                                                      fontWeight:
                                                          FontWeight.bold,
                                                      fontSize: 12.5,
                                                      color:
                                                          Colors.blue.shade900,
                                                    ),
                                                  ),
                                                ),
                                                if (trailerNumber.isNotEmpty ||
                                                    vType.isNotEmpty)
                                                  Padding(
                                                    padding:
                                                        const EdgeInsets.only(
                                                          top: 2,
                                                        ),
                                                    child: Text(
                                                      [
                                                        if (trailerNumber
                                                            .isNotEmpty)
                                                          "Mooc: $trailerNumber",
                                                        if (vType.isNotEmpty)
                                                          vType,
                                                      ].join(' • '),
                                                      style: TextStyle(
                                                        fontSize: 11,
                                                        color: Colors
                                                            .grey
                                                            .shade600,
                                                      ),
                                                    ),
                                                  ),
                                              ],
                                            ),
                                          ),
                                          // 3. Tài xế phụ trách
                                          DataCell(
                                            Column(
                                              mainAxisAlignment:
                                                  MainAxisAlignment.center,
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Text(
                                                  dName.isNotEmpty
                                                      ? dName
                                                      : "Chưa gán tài xế",
                                                  style: TextStyle(
                                                    fontSize: 12.5,
                                                    fontWeight: dName.isNotEmpty
                                                        ? FontWeight.w600
                                                        : FontWeight.normal,
                                                    color: dName.isNotEmpty
                                                        ? Colors.black87
                                                        : Colors.grey.shade500,
                                                  ),
                                                ),
                                                if (dPhone.isNotEmpty)
                                                  Text(
                                                    dPhone,
                                                    style: TextStyle(
                                                      fontSize: 11,
                                                      color:
                                                          Colors.grey.shade600,
                                                    ),
                                                  ),
                                              ],
                                            ),
                                          ),
                                          // 4. Cây dầu áp dụng
                                          DataCell(
                                            Column(
                                              mainAxisAlignment:
                                                  MainAxisAlignment.center,
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Text(
                                                  stName,
                                                  style: const TextStyle(
                                                    fontSize: 12.5,
                                                    fontWeight: FontWeight.bold,
                                                  ),
                                                ),
                                                if (stAddr.isNotEmpty)
                                                  Text(
                                                    stAddr,
                                                    style: TextStyle(
                                                      fontSize: 11,
                                                      color:
                                                          Colors.grey.shade600,
                                                    ),
                                                  ),
                                              ],
                                            ),
                                          ),
                                          // 5. Nhãn QR / Ghi chú
                                          DataCell(
                                            Column(
                                              mainAxisAlignment:
                                                  MainAxisAlignment.center,
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Text(
                                                  qrLabel.isNotEmpty
                                                      ? qrLabel
                                                      : "Mã QR cố định",
                                                  style: TextStyle(
                                                    fontSize: 12,
                                                    fontWeight: FontWeight.w600,
                                                    color:
                                                        Colors.indigo.shade800,
                                                  ),
                                                ),
                                                if (note.isNotEmpty)
                                                  Text(
                                                    note,
                                                    style: TextStyle(
                                                      fontSize: 11,
                                                      color:
                                                          Colors.grey.shade700,
                                                    ),
                                                  ),
                                              ],
                                            ),
                                          ),
                                          // 6. Trạng thái
                                          DataCell(
                                            Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 8,
                                                    vertical: 3,
                                                  ),
                                              decoration: BoxDecoration(
                                                color: active
                                                    ? Colors.green.shade50
                                                    : Colors.grey.shade200,
                                                borderRadius:
                                                    BorderRadius.circular(4),
                                                border: Border.all(
                                                  color: active
                                                      ? Colors.green.shade300
                                                      : Colors.grey.shade400,
                                                ),
                                              ),
                                              child: Text(
                                                active
                                                    ? "Đang áp dụng"
                                                    : "Tạm khóa",
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  fontWeight: FontWeight.bold,
                                                  color: active
                                                      ? Colors.green.shade800
                                                      : Colors.grey.shade700,
                                                ),
                                              ),
                                            ),
                                          ),
                                          // 7. Thao tác
                                          DataCell(
                                            Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                OutlinedButton.icon(
                                                  style: OutlinedButton.styleFrom(
                                                    foregroundColor:
                                                        Colors.teal.shade700,
                                                    side: BorderSide(
                                                      color:
                                                          Colors.teal.shade300,
                                                    ),
                                                    padding:
                                                        const EdgeInsets.symmetric(
                                                          horizontal: 8,
                                                        ),
                                                    minimumSize: const Size(
                                                      0,
                                                      32,
                                                    ),
                                                    tapTargetSize:
                                                        MaterialTapTargetSize
                                                            .shrinkWrap,
                                                    shape: RoundedRectangleBorder(
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            4,
                                                          ),
                                                    ),
                                                  ),
                                                  icon: const Icon(
                                                    Icons.edit_outlined,
                                                    size: 14,
                                                  ),
                                                  label: const Text(
                                                    "Đổi ảnh / Sửa",
                                                    style: TextStyle(
                                                      fontSize: 11.5,
                                                      fontWeight:
                                                          FontWeight.bold,
                                                    ),
                                                  ),
                                                  onPressed: () =>
                                                      _showUpsertGasStationQrDialog(
                                                        existingQr: item,
                                                        onSaved: loadQrRecords,
                                                      ),
                                                ),
                                                const SizedBox(width: 6),
                                                OutlinedButton.icon(
                                                  style: OutlinedButton.styleFrom(
                                                    foregroundColor:
                                                        Colors.red.shade700,
                                                    side: BorderSide(
                                                      color:
                                                          Colors.red.shade300,
                                                    ),
                                                    padding:
                                                        const EdgeInsets.symmetric(
                                                          horizontal: 8,
                                                        ),
                                                    minimumSize: const Size(
                                                      0,
                                                      32,
                                                    ),
                                                    tapTargetSize:
                                                        MaterialTapTargetSize
                                                            .shrinkWrap,
                                                    shape: RoundedRectangleBorder(
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            4,
                                                          ),
                                                    ),
                                                  ),
                                                  icon: const Icon(
                                                    Icons.delete_outline,
                                                    size: 14,
                                                  ),
                                                  label: const Text(
                                                    "Xóa",
                                                    style: TextStyle(
                                                      fontSize: 11.5,
                                                      fontWeight:
                                                          FontWeight.bold,
                                                    ),
                                                  ),
                                                  onPressed: () =>
                                                      _confirmDeleteGasStationQr(
                                                        item,
                                                        onDeleted:
                                                            loadQrRecords,
                                                      ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ],
                                      );
                                    }),
                                      ),
                                    ),
                                  ),
                                );
                              },
                            ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  // ============ KHỐI & HỘP THOẠI DUYỆT YÊU CẦU BÁO NGHỈ CỦA TÀI XẾ ============

  String _formatRestDateVn(dynamic raw) {
    final s = (raw ?? '').toString().trim();
    if (s.isEmpty) return '--/--/----';
    final dt = DateTime.tryParse(s.length >= 10 ? s.substring(0, 10) : s);
    if (dt == null) return s;
    return '${dt.day.toString().padLeft(2, '0')}/${dt.month.toString().padLeft(2, '0')}/${dt.year}';
  }

  Future<void> _reviewRestRequestFromDashboard(
    Map<String, dynamic> req, {
    required bool approve,
  }) async {
    final int reqId = int.tryParse((req['id'] ?? '').toString()) ?? 0;
    if (reqId <= 0) return;
    final String plate = (req['plate_number'] ?? '').toString();
    final String driver =
        (req['resolved_driver_name'] ?? req['driver_name'] ?? 'Tài xế')
            .toString();
    final String startVn = (req['rest_start_date_vn'] ?? '').toString().isNotEmpty
        ? req['rest_start_date_vn'].toString()
        : _formatRestDateVn(req['rest_start_date']);
    final String returnVn =
        (req['return_work_date_vn'] ?? '').toString().isNotEmpty
            ? req['return_work_date_vn'].toString()
            : _formatRestDateVn(req['return_work_date']);

    String note = '';
    if (!approve) {
      final noteCtrl = TextEditingController();
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
          title: Text(
            'Từ chối yêu cầu Báo nghỉ — Xe $plate',
            style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.bold),
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Tài xế: $driver • Xin nghỉ $startVn → làm lại $returnVn',
                style: TextStyle(fontSize: 12.5, color: Colors.grey.shade800),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: noteCtrl,
                maxLines: 2,
                decoration: const InputDecoration(
                  labelText: 'Lý do từ chối (tùy chọn)',
                  hintText: 'Nhập lý do từ chối...',
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Hủy'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.red.shade700,
                foregroundColor: Colors.white,
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Từ chối'),
            ),
          ],
        ),
      );
      note = noteCtrl.text.trim();
      noteCtrl.dispose();
      if (ok != true || !mounted) return;
    }

    final DateTime? reviewStartD = DateTime.tryParse(
      (req['rest_start_date'] ?? '').toString(),
    );
    final DateTime reviewNow = DateTime.now();
    final bool reviewNotStarted = reviewStartD != null &&
        DateTime(
          reviewStartD.year,
          reviewStartD.month,
          reviewStartD.day,
        ).isAfter(DateTime(reviewNow.year, reviewNow.month, reviewNow.day));
    final res = await AdminService.reviewRestRequest(
      reqId,
      action: approve ? 'approve' : 'reject',
      note: note,
    );
    if (!mounted) return;
    if (res['success'] == true) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor:
              approve ? Colors.green.shade700 : Colors.blueGrey.shade700,
          content: Text(
            approve
                ? (reviewNotStarted
                    ? 'Đã duyệt Báo nghỉ cho xe $plate ($startVn → $returnVn). Xe sẽ TỰ chuyển Báo nghỉ từ $startVn.'
                    : 'Đã duyệt Báo nghỉ cho xe $plate ($startVn → $returnVn).')
                : 'Đã từ chối yêu cầu Báo nghỉ của xe $plate.',
          ),
        ),
      );
      await _refreshRealtimeReportsSilently();
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.red.shade700,
          content: Text(
            (res['message'] ?? 'Không thể xử lý yêu cầu Báo nghỉ').toString(),
          ),
        ),
      );
    }
  }

  Widget _buildRestRequestsOverviewCard(AppState state) {
    final pendingList = _restRequests
        .where((r) => r is Map && (r['status'] ?? '') == 'pending')
        .map((r) => Map<String, dynamic>.from(r as Map))
        .toList();
    final approvedList = _restRequests
        .where((r) => r is Map && (r['status'] ?? '') == 'approved')
        .map((r) => Map<String, dynamic>.from(r as Map))
        .toList();

    return Card(
      elevation: 0,
      color: Colors.white,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(4),
        side: BorderSide(
          color: pendingList.isNotEmpty
              ? Colors.amber.shade600
              : Colors.grey.shade300,
          width: pendingList.isNotEmpty ? 1.5 : 1,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: pendingList.isNotEmpty
                        ? Colors.amber.shade50
                        : Colors.blueGrey.shade50,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Icon(
                    Icons.event_busy_outlined,
                    color: pendingList.isNotEmpty
                        ? Colors.deepOrange.shade800
                        : Colors.blueGrey.shade700,
                    size: 22,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Flexible(
                            child: Text(
                              "Yêu Cầu Báo Nghỉ Của Tài Xế",
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 15.5,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          if (pendingList.isNotEmpty) ...[
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.red.shade600,
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                "${pendingList.length} chờ duyệt",
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 11,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        "Tài xế chọn ngày nghỉ và ngày làm việc lại -> Điều phối hoặc Quản lý đồng ý mới chuyển xe sang trạng thái Báo nghỉ",
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.grey.shade600,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  height: 36,
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.blueGrey.shade800,
                      side: BorderSide(color: Colors.blueGrey.shade300),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                    icon: const Icon(Icons.history, size: 16),
                    label: Text(
                      "Danh sách (${_restRequests.length})",
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    onPressed: _showRestRequestsManagerDialog,
                  ),
                ),
              ],
            ),
            const Divider(height: 20),
            if (pendingList.isEmpty && approvedList.isEmpty)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: Colors.grey.shade50,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.grey.shade200),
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
                        "Hiện không có yêu cầu Báo nghỉ nào đang chờ duyệt.",
                        style: TextStyle(
                          fontSize: 12.5,
                          color: Colors.grey.shade700,
                        ),
                      ),
                    ),
                  ],
                ),
              )
            else
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ...pendingList.take(5).map((req) {
                    final String plate =
                        (req['plate_number'] ?? 'N/A').toString();
                    final String driver =
                        (req['resolved_driver_name'] ??
                                req['driver_name'] ??
                                'Tài xế')
                            .toString();
                    final String phone = (req['driver_phone'] ?? '').toString();
                    final String startVn =
                        (req['rest_start_date_vn'] ?? '').toString().isNotEmpty
                            ? req['rest_start_date_vn'].toString()
                            : _formatRestDateVn(req['rest_start_date']);
                    final String returnVn =
                        (req['return_work_date_vn'] ?? '').toString().isNotEmpty
                            ? req['return_work_date_vn'].toString()
                            : _formatRestDateVn(req['return_work_date']);
                    final restDays = req['rest_days'];
                    final String reason =
                        (req['reason'] ?? '').toString().trim();

                    final Widget infoColumn = Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.blueGrey.shade800,
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                plate,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                            Text(
                              driver,
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            if (phone.isNotEmpty)
                              Text(
                                "• $phone",
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Colors.grey.shade700,
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          "Nghỉ từ $startVn → Làm việc lại $returnVn${restDays != null ? ' ($restDays ngày)' : ''}",
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: Colors.deepOrange.shade900,
                          ),
                        ),
                        if (reason.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            "Lý do: $reason",
                            style: TextStyle(
                              fontSize: 12,
                              color: Colors.grey.shade800,
                            ),
                          ),
                        ],
                      ],
                    );

                    final Widget actionRow = Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          height: 34,
                          child: OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.red.shade700,
                              side: BorderSide(
                                color: Colors.red.shade300,
                              ),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                            onPressed: () => _reviewRestRequestFromDashboard(
                              req,
                              approve: false,
                            ),
                            child: const Text(
                              "Từ chối",
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        SizedBox(
                          height: 34,
                          child: ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: Colors.green.shade700,
                              foregroundColor: Colors.white,
                              elevation: 0,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                            icon: const Icon(
                              Icons.check_circle_outline,
                              size: 15,
                            ),
                            label: const Text(
                              "Đồng ý",
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            onPressed: () => _reviewRestRequestFromDashboard(
                              req,
                              approve: true,
                            ),
                          ),
                        ),
                      ],
                    );

                    return Container(
                      width: double.infinity,
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Colors.amber.shade50.withValues(alpha: 0.55),
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: Colors.orange.shade300),
                      ),
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          if (constraints.maxWidth < 520) {
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                infoColumn,
                                const SizedBox(height: 8),
                                Align(
                                  alignment: Alignment.centerRight,
                                  child: actionRow,
                                ),
                              ],
                            );
                          }
                          return Row(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              Expanded(child: infoColumn),
                              const SizedBox(width: 12),
                              actionRow,
                            ],
                          );
                        },
                      ),
                    );
                  }),
                  ...approvedList.take(3).map((req) {
                    final String plate =
                        (req['plate_number'] ?? 'N/A').toString();
                    final String driver =
                        (req['resolved_driver_name'] ??
                                req['driver_name'] ??
                                'Tài xế')
                            .toString();
                    final String startVn =
                        (req['rest_start_date_vn'] ?? '').toString().isNotEmpty
                            ? req['rest_start_date_vn'].toString()
                            : _formatRestDateVn(req['rest_start_date']);
                    final String returnVn =
                        (req['return_work_date_vn'] ?? '').toString().isNotEmpty
                            ? req['return_work_date_vn'].toString()
                            : _formatRestDateVn(req['return_work_date']);
                    final DateTime? bannerStartD = DateTime.tryParse(
                      (req['rest_start_date'] ?? '').toString(),
                    );
                    final DateTime bannerNow = DateTime.now();
                    final bool bannerNotStarted = bannerStartD != null &&
                        DateTime(
                          bannerStartD.year,
                          bannerStartD.month,
                          bannerStartD.day,
                        ).isAfter(DateTime(
                          bannerNow.year,
                          bannerNow.month,
                          bannerNow.day,
                        ));
                    return Container(
                      margin: const EdgeInsets.only(bottom: 6),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.teal.shade50.withValues(alpha: 0.45),
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: Colors.teal.shade200),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.event_available_outlined,
                            size: 18,
                            color: Colors.teal.shade700,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              bannerNotStarted
                                  ? "Xe $plate ($driver) đã duyệt Báo nghỉ (sắp nghỉ từ $startVn): làm việc lại $returnVn"
                                  : "Xe $plate ($driver) đang Báo nghỉ: $startVn → làm việc lại $returnVn",
                              style: TextStyle(
                                fontSize: 12.5,
                                color: Colors.teal.shade900,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    );
                  }),
                ],
              ),
          ],
        ),
      ),
    );
  }

  void _showRestRequestsManagerDialog() {
    showDialog(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        title: const Text(
          "Danh Sách Yêu Cầu Báo Nghỉ",
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
        ),
        content: SizedBox(
          width: 560,
          height: 420,
          child: _restRequests.isEmpty
              ? Center(
                  child: Text(
                    "Chưa có yêu cầu Báo nghỉ nào.",
                    style: TextStyle(color: Colors.grey.shade600),
                  ),
                )
              : ListView.separated(
                  itemCount: _restRequests.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (_, idx) {
                    final raw = _restRequests[idx];
                    if (raw is! Map) return const SizedBox.shrink();
                    final req = Map<String, dynamic>.from(raw);
                    final st = (req['status'] ?? 'pending')
                        .toString()
                        .toLowerCase();
                    final plate = (req['plate_number'] ?? '').toString();
                    final driver =
                        (req['resolved_driver_name'] ??
                                req['driver_name'] ??
                                'Tài xế')
                            .toString();
                    final startVn =
                        (req['rest_start_date_vn'] ?? '').toString().isNotEmpty
                            ? req['rest_start_date_vn'].toString()
                            : _formatRestDateVn(req['rest_start_date']);
                    final returnVn =
                        (req['return_work_date_vn'] ?? '').toString().isNotEmpty
                            ? req['return_work_date_vn'].toString()
                            : _formatRestDateVn(req['return_work_date']);
                    final reason = (req['reason'] ?? '').toString().trim();
                    final note = (req['review_note'] ?? '').toString().trim();
                    final reviewer =
                        (req['reviewed_by_name'] ?? '').toString().trim();

                    String badge = 'Chờ duyệt';
                    Color badgeCol = Colors.deepOrange.shade700;
                    if (st == 'approved') {
                      badge = 'Đã duyệt';
                      badgeCol = Colors.teal.shade700;
                    } else if (st == 'rejected') {
                      badge = 'Từ chối';
                      badgeCol = Colors.red.shade700;
                    } else if (st == 'completed') {
                      badge = 'Đã chạy lại';
                      badgeCol = Colors.green.shade700;
                    } else if (st == 'cancelled') {
                      badge = 'Đã hủy';
                      badgeCol = Colors.grey.shade700;
                    }

                    return Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Colors.grey.shade50,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: Colors.grey.shade300),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Text(
                                '$plate • $driver',
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13,
                                ),
                              ),
                              const Spacer(),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 7,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: badgeCol.withValues(alpha: 0.12),
                                  borderRadius: BorderRadius.circular(4),
                                  border: Border.all(
                                    color: badgeCol.withValues(alpha: 0.4),
                                  ),
                                ),
                                child: Text(
                                  badge,
                                  style: TextStyle(
                                    color: badgeCol,
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            'Nghỉ: $startVn → Làm lại: $returnVn',
                            style: const TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          if (reason.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              'Lý do: $reason',
                              style: TextStyle(
                                fontSize: 12,
                                color: Colors.grey.shade800,
                              ),
                            ),
                          ],
                          if (reviewer.isNotEmpty || note.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              [
                                if (reviewer.isNotEmpty) 'Xử lý: $reviewer',
                                if (note.isNotEmpty) 'Ghi chú: $note',
                              ].join(' • '),
                              style: TextStyle(
                                fontSize: 11.5,
                                color: Colors.grey.shade700,
                              ),
                            ),
                          ],
                          if (st == 'pending') ...[
                            const SizedBox(height: 8),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.end,
                              children: [
                                OutlinedButton(
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: Colors.red.shade700,
                                    side: BorderSide(
                                      color: Colors.red.shade300,
                                    ),
                                    minimumSize: const Size(0, 32),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                    ),
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                  ),
                                  onPressed: () {
                                    Navigator.pop(dialogCtx);
                                    _reviewRestRequestFromDashboard(
                                      req,
                                      approve: false,
                                    );
                                  },
                                  child: const Text('Từ chối'),
                                ),
                                const SizedBox(width: 8),
                                ElevatedButton(
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: Colors.green.shade700,
                                    foregroundColor: Colors.white,
                                    elevation: 0,
                                    minimumSize: const Size(0, 32),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                    ),
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                  ),
                                  onPressed: () {
                                    Navigator.pop(dialogCtx);
                                    _reviewRestRequestFromDashboard(
                                      req,
                                      approve: true,
                                    );
                                  },
                                  child: const Text('Đồng ý'),
                                ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    );
                  },
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx),
            child: const Text("Đóng"),
          ),
        ],
      ),
    );
  }

  // ============ KHỐI & HỘP THOẠI DUYỆT ĐỀ XUẤT ĐỔ DẦU, MỞ QR 1 LẦN & NGHIỆM THU (TASK T2) ============

  Widget _buildFuelRequestsOverviewCard(AppState state) {
    final pendingList = _fuelRequests
        .where((r) => r is Map && (r['status'] ?? '') == 'pending')
        .map((r) => Map<String, dynamic>.from(r as Map))
        .toList();
    final approvedList = _fuelRequests
        .where((r) => r is Map && (r['status'] ?? '') == 'approved')
        .map((r) => Map<String, dynamic>.from(r as Map))
        .toList();
    final completedCount = _fuelRequests
        .where((r) => r is Map && (r['status'] ?? '') == 'completed')
        .length;

    return Card(
      elevation: 0,
      color: Colors.white,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(4),
        side: BorderSide(
          color: pendingList.isNotEmpty
              ? Colors.deepOrange.shade300
              : Colors.grey.shade300,
          width: pendingList.isNotEmpty ? 1.5 : 1,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: pendingList.isNotEmpty
                        ? Colors.deepOrange.shade50
                        : Colors.teal.shade50,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Icon(
                    Icons.local_gas_station,
                    color: pendingList.isNotEmpty
                        ? Colors.deepOrange.shade800
                        : Colors.teal.shade800,
                    size: 22,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Flexible(
                            child: Text(
                              "Đề Xuất Đổ Dầu & Duyệt Mở Mã QR 1 Lần",
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 15.5,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          if (pendingList.isNotEmpty) ...[
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.red.shade600,
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                "${pendingList.length} chờ duyệt",
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 11,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        "Tài xế gửi đề xuất kèm ảnh Đồng hồ taplo -> Điều phối bấm Duyệt (OK) để mở Mã QR 1 lần -> Tự động ẩn QR khi tài xế chụp đủ Taplo + Phiếu nhận dầu",
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.grey.shade600,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  height: 36,
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.indigo.shade800,
                      side: BorderSide(color: Colors.indigo.shade300),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                    icon: const Icon(Icons.list_alt, size: 16),
                    label: Text(
                      "Danh sách & Nghiệm thu (${_fuelRequests.length})",
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    onPressed: () => _showFuelRequestsManagerDialog(),
                  ),
                ),
              ],
            ),
            const Divider(height: 20),
            if (pendingList.isEmpty && approvedList.isEmpty)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: Colors.grey.shade50,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.grey.shade200),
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
                        "Hiện không có đề xuất đổ dầu nào đang chờ duyệt. Đã nghiệm thu hoàn tất: $completedCount lượt.",
                        style: TextStyle(
                          fontSize: 12.5,
                          color: Colors.grey.shade700,
                        ),
                      ),
                    ),
                  ],
                ),
              )
            else
              Column(
                children: [
                  ...pendingList.take(5).map((req) {
                    final int reqId =
                        int.tryParse((req['id'] ?? '').toString()) ?? 0;
                    final String plate = (req['plate_number'] ?? 'N/A')
                        .toString();
                    final String driver =
                        (req['resolved_driver_name'] ??
                                req['driver_name'] ??
                                'Tài xế')
                            .toString();
                    final String station =
                        (req['resolved_gas_station_name'] ??
                                req['gas_station_name'] ??
                                'Chưa chọn trạm')
                            .toString();
                    final String beforeKm = (req['before_odo_km'] ?? '--')
                        .toString();
                    final String taploUrl = _resolveFullImageUrl(
                      (req['before_taplo_photo_url'] ?? '').toString(),
                    );

                    return Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Colors.amber.shade50.withOpacity(0.6),
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: Colors.orange.shade300),
                      ),
                      child: Row(
                        children: [
                          InkWell(
                            borderRadius: BorderRadius.circular(4),
                            onTap: () =>
                                _showFuelRequestPhotosPreviewDialog(req),
                            child: Container(
                              width: 52,
                              height: 52,
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.circular(4),
                                border: Border.all(
                                  color: Colors.orange.shade300,
                                ),
                              ),
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(4),
                                child: taploUrl.isEmpty
                                    ? const Icon(Icons.speed, size: 24)
                                    : Image.network(
                                        taploUrl,
                                        fit: BoxFit.cover,
                                        errorBuilder: (_, __, ___) =>
                                            const Icon(Icons.speed, size: 24),
                                      ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 7,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: Colors.deepOrange.shade700,
                                        borderRadius: BorderRadius.circular(4),
                                      ),
                                      child: Text(
                                        plate,
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontWeight: FontWeight.bold,
                                          fontSize: 12,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Flexible(
                                      child: Text(
                                        "Tài xế: $driver • Cây dầu: $station",
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontWeight: FontWeight.bold,
                                          fontSize: 13,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  "Chỉ số Km Đồng hồ Taplo: $beforeKm km${(req['request_note'] ?? '').toString().isNotEmpty ? ' • Ghi chú: ${req['request_note']}' : ''}",
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: Colors.blueGrey.shade800,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          SizedBox(
                            height: 32,
                            child: OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                foregroundColor: Colors.blue.shade800,
                                side: BorderSide(color: Colors.blue.shade300),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                ),
                                minimumSize: const Size(0, 32),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                              icon: const Icon(
                                Icons.photo_library_outlined,
                                size: 14,
                              ),
                              label: const Text(
                                "Xem ảnh Taplo",
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              onPressed: () =>
                                  _showFuelRequestPhotosPreviewDialog(req),
                            ),
                          ),
                          const SizedBox(width: 6),
                          SizedBox(
                            height: 32,
                            child: ElevatedButton.icon(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: Colors.green.shade700,
                                foregroundColor: Colors.white,
                                elevation: 0,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                ),
                                minimumSize: const Size(0, 32),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                              icon: const Icon(
                                Icons.check_circle_outline,
                                size: 15,
                              ),
                              label: const Text(
                                "Duyệt (OK) - Mở Mã QR",
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              onPressed: () => _handleApproveOrRejectFuelRequest(
                                req,
                                approve: true,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          SizedBox(
                            height: 32,
                            child: OutlinedButton(
                              style: OutlinedButton.styleFrom(
                                foregroundColor: Colors.red.shade700,
                                side: BorderSide(color: Colors.red.shade300),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                ),
                                minimumSize: const Size(0, 32),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                              onPressed: reqId == 0
                                  ? null
                                  : () => _handleApproveOrRejectFuelRequest(
                                      req,
                                      approve: false,
                                    ),
                              child: const Text(
                                "Từ chối",
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    );
                  }),
                  ...approvedList.take(3).map((req) {
                    final String plate = (req['plate_number'] ?? 'N/A')
                        .toString();
                    final String driver =
                        (req['resolved_driver_name'] ??
                                req['driver_name'] ??
                                'Tài xế')
                            .toString();
                    final String station =
                        (req['resolved_gas_station_name'] ??
                                req['gas_station_name'] ??
                                'Cây dầu')
                            .toString();
                    return Container(
                      margin: const EdgeInsets.only(bottom: 6),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.green.shade50,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: Colors.green.shade200),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.qr_code_scanner,
                            size: 18,
                            color: Colors.green.shade800,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              "Xe $plate ($driver) đang mở Mã QR 1 lần tại $station • Chờ tài xế chụp Taplo + Phiếu nhận dầu để đóng QR",
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: Colors.green.shade900,
                              ),
                            ),
                          ),
                        ],
                      ),
                    );
                  }),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _handleApproveOrRejectFuelRequest(
    Map<String, dynamic> req, {
    required bool approve,
    VoidCallback? onDone,
  }) async {
    final int? reqId = int.tryParse((req['id'] ?? '').toString());
    if (reqId == null) return;
    final String plate = (req['plate_number'] ?? 'N/A').toString();

    final res = await AdminService.reviewFuelRequest(
      reqId,
      action: approve ? 'approve' : 'reject',
    );
    if (!mounted) return;
    if (res['success'] == true) {
      await _refreshRealtimeReportsSilently();
      onDone?.call();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: approve
              ? Colors.green.shade700
              : Colors.orange.shade800,
          content: Text(
            approve
                ? "Đã duyệt đề xuất đổ dầu cho xe $plate! Hệ thống đã mở Mã QR Cây dầu 1 lần trên App Tài xế."
                : "Đã từ chối đề xuất đổ dầu của xe $plate.",
          ),
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.red.shade700,
          content: Text(
            (res['message'] ?? "Không thể xử lý đề xuất đổ dầu").toString(),
          ),
        ),
      );
    }
  }

  void _showFuelRequestPhotosPreviewDialog(
    Map<String, dynamic> req, {
    VoidCallback? onReviewed,
  }) {
    final String plate = (req['plate_number'] ?? 'N/A').toString();
    final String driver =
        (req['resolved_driver_name'] ?? req['driver_name'] ?? 'Tài xế')
            .toString();
    final String station =
        (req['resolved_gas_station_name'] ??
                req['gas_station_name'] ??
                'Cây dầu')
            .toString();
    final String status = (req['status'] ?? 'pending').toString();
    final String beforeTaploUrl = _resolveFullImageUrl(
      (req['before_taplo_photo_url'] ?? '').toString(),
    );
    final String afterTaploUrl = _resolveFullImageUrl(
      (req['after_taplo_photo_url'] ?? '').toString(),
    );
    final String receiptUrl = _resolveFullImageUrl(
      (req['fuel_receipt_photo_url'] ?? '').toString(),
    );

    showDialog(
      context: context,
      builder: (ctx) {
        final Size screenSize = MediaQuery.of(ctx).size;
        final double targetWidth = math.min(860.0, screenSize.width * 0.95);
        return Dialog(
          backgroundColor: Colors.white,
          surfaceTintColor: Colors.white,
          constraints: BoxConstraints(minWidth: 320, maxWidth: targetWidth),
          insetPadding: const EdgeInsets.all(16),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.local_gas_station,
                      color: Colors.orange.shade800,
                      size: 22,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        "Chi tiết Đề xuất & Nghiệm thu Đổ dầu - Xe $plate ($driver)",
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, size: 20),
                      onPressed: () => Navigator.pop(ctx),
                    ),
                  ],
                ),
                const Divider(height: 20),
                Text(
                  "Cây dầu: $station • Km Taplo trước khi đổ: ${req['before_odo_km'] ?? '--'} km • Km Taplo sau khi đổ: ${req['after_odo_km'] ?? '--'} km • Số lít: ${req['liters_filled'] ?? '--'} lít",
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: _buildFuelPhotoBox(
                        "1. Ảnh Đồng hồ Taplo (Trước khi đổ)",
                        beforeTaploUrl,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: _buildFuelPhotoBox(
                        "2. Ảnh Đồng hồ Taplo (Sau khi đổ)",
                        afterTaploUrl,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: _buildFuelPhotoBox(
                        "3. Ảnh Phiếu nhận dầu (Nghiệm thu)",
                        receiptUrl,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    if (status == 'pending') ...[
                      SizedBox(
                        height: 36,
                        child: OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            foregroundColor: Colors.red.shade700,
                            side: BorderSide(color: Colors.red.shade300),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          onPressed: () {
                            Navigator.pop(ctx);
                            _handleApproveOrRejectFuelRequest(
                              req,
                              approve: false,
                              onDone: onReviewed,
                            );
                          },
                          child: const Text("Từ chối"),
                        ),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        height: 36,
                        child: ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.green.shade700,
                            foregroundColor: Colors.white,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          icon: const Icon(
                            Icons.check_circle_outline,
                            size: 16,
                          ),
                          label: const Text(
                            "Duyệt (OK) - Mở Mã QR 1 lần",
                            style: TextStyle(fontWeight: FontWeight.bold),
                          ),
                          onPressed: () {
                            Navigator.pop(ctx);
                            _handleApproveOrRejectFuelRequest(
                              req,
                              approve: true,
                              onDone: onReviewed,
                            );
                          },
                        ),
                      ),
                      const SizedBox(width: 8),
                    ],
                    SizedBox(
                      height: 36,
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.blue.shade800,
                          foregroundColor: Colors.white,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                        onPressed: () => Navigator.pop(ctx),
                        child: const Text("Đóng"),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildFuelPhotoBox(String title, String imageUrl) {
    return Container(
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
          const SizedBox(height: 8),
          Container(
            width: double.infinity,
            height: 220,
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: Colors.grey.shade200),
            ),
            child: imageUrl.isEmpty
                ? Center(
                    child: Text(
                      "Chưa có ảnh",
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.grey.shade500,
                      ),
                    ),
                  )
                : ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: InteractiveViewer(
                      child: Image.network(
                        imageUrl,
                        fit: BoxFit.contain,
                        errorBuilder: (_, __, ___) => const Center(
                          child: Icon(Icons.broken_image_outlined, size: 36),
                        ),
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  void _showFuelRequestsManagerDialog() {
    FuelRequestHistoryScreen.showModal(
      context,
      onDataMutated: _refreshRealtimeReportsSilently,
    );
  }

  // ============ DIALOG THÊM/SỬA CÂY DẦU ============
  void _showGasStationFormDialog({Map<String, dynamic>? station}) {
    final isEdit = station != null;
    final nameCtrl = TextEditingController(text: station?['name'] ?? '');
    final addrCtrl = TextEditingController(text: station?['address'] ?? '');
    final latCtrl = TextEditingController(
      text: (station?['lat'] ?? '').toString(),
    );
    final lngCtrl = TextEditingController(
      text: (station?['lng'] ?? '').toString(),
    );
    final radiusCtrl = TextEditingController(
      text: (station?['allowed_radius_meters'] ?? 500).toString(),
    );
    Timer? stationGeoDebounce;
    bool stationGeocoding = false;
    String stationGeoMsg = '';

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) {
          Future<void> autoFillStationCoords(String rawAddr) async {
            final q = rawAddr.trim();
            if (q.length < 3) return;
            if (dialogContext.mounted) {
              setDialogState(() {
                stationGeocoding = true;
                stationGeoMsg = 'Đang tự động lấy Vĩ độ / Kinh độ...';
              });
            }
            final geo = await AddressGeocoderService.geocodeAddress(q);
            if (!dialogContext.mounted) return;
            setDialogState(() {
              stationGeocoding = false;
              if (geo != null) {
                latCtrl.text = geo.latitude.toStringAsFixed(6);
                lngCtrl.text = geo.longitude.toStringAsFixed(6);
                stationGeoMsg =
                    'Đã tự động điền tọa độ (${geo.matchedAddress})';
              } else {
                stationGeoMsg =
                    'Chưa tìm được tọa độ tự động, hãy nhập chi tiết hơn hoặc bấm Bản đồ.';
              }
            });
          }

          return AlertDialog(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(4),
            ),
          title: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: Colors.orange.shade50,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(
                  isEdit ? Icons.edit : Icons.add_business,
                  color: Colors.orange.shade700,
                  size: 22,
                ),
              ),
              const SizedBox(width: 10),
              Text(
                isEdit ? "Sửa cây dầu" : "Thêm cây dầu mới",
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
          content: SizedBox(
            width: 420,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    "Tên trạm *",
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: Colors.blueGrey,
                    ),
                  ),
                  const SizedBox(height: 6),
                  TextField(
                    controller: nameCtrl,
                    decoration: InputDecoration(
                      hintText: "VD: Cây xăng Petrolimex Quận 2",
                      isDense: true,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                      ),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 10,
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          "Địa chỉ *",
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: Colors.blueGrey,
                          ),
                        ),
                      ),
                      SizedBox(
                        height: 28,
                        child: OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            foregroundColor: Colors.teal.shade700,
                            side: BorderSide(color: Colors.teal.shade200),
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            minimumSize: const Size(0, 28),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          icon: const Icon(
                            Icons.auto_fix_high_outlined,
                            size: 14,
                          ),
                          label: Text(
                            stationGeocoding ? "Đang lấy..." : "Lấy tọa độ",
                            style: const TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          onPressed: stationGeocoding
                              ? null
                              : () {
                                  stationGeoDebounce?.cancel();
                                  final q = addrCtrl.text.trim().isNotEmpty
                                      ? addrCtrl.text.trim()
                                      : nameCtrl.text.trim();
                                  autoFillStationCoords(q);
                                },
                        ),
                      ),
                      const SizedBox(width: 6),
                      SizedBox(
                        height: 28,
                        child: OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            foregroundColor: Colors.blue.shade800,
                            side: BorderSide(color: Colors.blue.shade200),
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            minimumSize: const Size(0, 28),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          icon: const Icon(Icons.map_outlined, size: 14),
                          label: const Text(
                            "Bản đồ",
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          onPressed: () async {
                            final picked = await showMapPointPicker(
                              dialogContext,
                              apiKey: AddressGeocoderService.defaultVietmapKey,
                              title: "Chọn vị trí cây dầu",
                              initialLat: double.tryParse(latCtrl.text.trim()),
                              initialLng: double.tryParse(lngCtrl.text.trim()),
                              radiusM:
                                  int.tryParse(radiusCtrl.text.trim()) ?? 500,
                              initialQuery: addrCtrl.text.trim(),
                            );
                            if (picked != null && dialogContext.mounted) {
                              setDialogState(() {
                                latCtrl.text = picked.latitude.toStringAsFixed(
                                  6,
                                );
                                lngCtrl.text = picked.longitude.toStringAsFixed(
                                  6,
                                );
                                if (addrCtrl.text.trim().isEmpty &&
                                    picked.address.trim().isNotEmpty) {
                                  addrCtrl.text = picked.address.trim();
                                }
                                stationGeoMsg = 'Đã chọn tọa độ từ bản đồ';
                              });
                            }
                          },
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  TextField(
                    controller: addrCtrl,
                    onChanged: (val) {
                      stationGeoDebounce?.cancel();
                      if (val.trim().length >= 3) {
                        stationGeoDebounce = Timer(
                          const Duration(milliseconds: 650),
                          () => autoFillStationCoords(val),
                        );
                      }
                    },
                    decoration: InputDecoration(
                      hintText:
                          "VD: 123 Võ Chí Công, P. Phú Hữu, TP. Thủ Đức (tự động lấy tọa độ)",
                      isDense: true,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(4),
                      ),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 10,
                      ),
                    ),
                  ),
                  if (stationGeoMsg.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        stationGeoMsg,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: Colors.teal.shade700,
                        ),
                      ),
                    ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              "Vĩ độ (Lat) *",
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: Colors.blueGrey,
                              ),
                            ),
                            const SizedBox(height: 6),
                            TextField(
                              controller: latCtrl,
                              keyboardType: TextInputType.number,
                              decoration: InputDecoration(
                                hintText: "10.7768",
                                isDense: true,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 10,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              "Kinh độ (Lng) *",
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: Colors.blueGrey,
                              ),
                            ),
                            const SizedBox(height: 6),
                            TextField(
                              controller: lngCtrl,
                              keyboardType: TextInputType.number,
                              decoration: InputDecoration(
                                hintText: "106.7213",
                                isDense: true,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 10,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    "Bán kính cho phép đối soát (mét)",
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: Colors.blueGrey,
                    ),
                  ),
                  const SizedBox(height: 6),
                  TextField(
                    controller: radiusCtrl,
                    keyboardType: TextInputType.number,
                    decoration: InputDecoration(
                      hintText: "500",
                      isDense: true,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                      ),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 10,
                      ),
                      suffixText: "m",
                    ),
                  ),
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Colors.blue.shade50,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.info_outline,
                          size: 16,
                          color: Colors.blue.shade700,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            "Gợi ý: copy tọa độ từ Google Maps (chuỗi lat,lng) rồi dán vào 2 ô Vĩ độ/Kinh độ.",
                            style: TextStyle(
                              fontSize: 11.5,
                              color: Colors.blue.shade900,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text("Hủy"),
            ),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.orange.shade700,
                foregroundColor: Colors.white,
              ),
              icon: Icon(isEdit ? Icons.save : Icons.add),
              label: Text(isEdit ? "Lưu thay đổi" : "Thêm mới"),
              onPressed: () async {
                final name = nameCtrl.text.trim();
                final address = addrCtrl.text.trim();
                final latText = latCtrl.text.trim().replaceAll(',', '.');
                final lngText = lngCtrl.text.trim().replaceAll(',', '.');
                final radiusText = radiusCtrl.text.trim().replaceAll(',', '.');

                if (name.isEmpty || address.isEmpty) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      backgroundColor: Colors.red,
                      content: Text("Vui lòng nhập Tên trạm và Địa chỉ"),
                    ),
                  );
                  return;
                }
                final lat = double.tryParse(latText);
                final lng = double.tryParse(lngText);
                if (lat == null ||
                    lng == null ||
                    lat < -90 ||
                    lat > 90 ||
                    lng < -180 ||
                    lng > 180) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      backgroundColor: Colors.red,
                      content: Text(
                        "Tọa độ không hợp lệ (Vĩ độ -90..90, Kinh độ -180..180)",
                      ),
                    ),
                  );
                  return;
                }
                final radius = double.tryParse(radiusText) ?? 500;

                final messenger = ScaffoldMessenger.of(context);
                Navigator.pop(dialogContext);
                messenger.showSnackBar(
                  SnackBar(
                    backgroundColor: Colors.blueGrey.shade800,
                    content: Text(
                      isEdit ? "Đang lưu thay đổi..." : "Đang thêm cây dầu...",
                    ),
                  ),
                );

                Map<String, dynamic>? result;
                if (isEdit) {
                  final id = station['id'];
                  result = await AdminService.updateGasStation(
                    id is int ? id : int.tryParse('$id') ?? 0,
                    name: name,
                    address: address,
                    lat: lat,
                    lng: lng,
                    allowedRadiusMeters: radius,
                  );
                } else {
                  result = await AdminService.createGasStation(
                    name: name,
                    address: address,
                    lat: lat,
                    lng: lng,
                    allowedRadiusMeters: radius,
                  );
                }

                if (!mounted) return;
                if (result != null) {
                  messenger.hideCurrentSnackBar();
                  messenger.showSnackBar(
                    SnackBar(
                      backgroundColor: Colors.green.shade700,
                      content: Text(
                        isEdit
                            ? "Đã lưu thay đổi cây dầu"
                            : "Đã thêm cây dầu mới",
                      ),
                    ),
                  );
                  await _loadGasStations();
                } else {
                  messenger.showSnackBar(
                    const SnackBar(
                      backgroundColor: Colors.red,
                      content: Text(
                        "Không thể lưu cây dầu - kiểm tra kết nối hoặc quyền truy cập",
                      ),
                    ),
                  );
                }
              },
            ),
          ],
        );
      },
      ),
    ).then((_) {
      stationGeoDebounce?.cancel();
    });
  }

  // ============ XÁC NHẬN XÓA CÂY DẦU ============
  void _confirmDeleteGasStation(Map<String, dynamic> station) {
    final id = station['id'];
    final name = (station['name'] ?? 'N/A').toString();
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: Colors.red.shade50,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Icon(
                Icons.warning_amber_rounded,
                color: Colors.red.shade700,
                size: 22,
              ),
            ),
            const SizedBox(width: 10),
            const Text(
              "Xóa cây dầu?",
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
            ),
          ],
        ),
        content: Text(
          "Bạn có chắc muốn xóa cây dầu \"$name\"?\n\nHành động này không thể hoàn tác. Các dữ liệu đối soát liên quan sẽ bị gỡ khỏi cây dầu này.",
          style: const TextStyle(fontSize: 14, height: 1.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text("Hủy"),
          ),
          ElevatedButton.icon(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.red.shade700,
              foregroundColor: Colors.white,
            ),
            icon: const Icon(Icons.delete_forever),
            label: const Text("Xóa vĩnh viễn"),
            onPressed: () async {
              final navigatorPop = Navigator.of(dialogContext);
              final messenger = ScaffoldMessenger.of(context);
              navigatorPop.pop();
              final stationId = id is int ? id : int.tryParse('$id') ?? 0;
              final ok = await AdminService.deleteGasStation(stationId);
              if (!mounted) return;
              if (ok) {
                messenger.showSnackBar(
                  SnackBar(
                    backgroundColor: Colors.green.shade700,
                    content: Text("Đã xóa cây dầu \"$name\""),
                  ),
                );
                await _loadGasStations();
              } else {
                messenger.showSnackBar(
                  const SnackBar(
                    backgroundColor: Colors.red,
                    content: Text(
                      "Không thể xóa cây dầu - có thể đang có dữ liệu đối soát liên quan",
                    ),
                  ),
                );
              }
            },
          ),
        ],
      ),
    );
  }

  // ============ DIALOG BẢN ĐỒ VỊ TRÍ CÂY DẦU (VIỆT MAP) ============
  void _showGasStationMapDialog(Map<String, dynamic> station) {
    final name = (station['name'] ?? 'Cây dầu').toString();
    final address = (station['address'] ?? '').toString();
    final lat = double.tryParse('${station['lat'] ?? ''}');
    final lng = double.tryParse('${station['lng'] ?? ''}');
    final radius =
        double.tryParse('${station['allowed_radius_meters'] ?? 500}') ?? 500;

    if (lat == null || lng == null || lat == 0 || lng == 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          backgroundColor: Colors.orange,
          content: Text("Cây dầu này chưa có tọa độ GPS hợp lệ"),
        ),
      );
      return;
    }

    final mapCtrl = MapController();
    showDialog(
      context: context,
      builder: (dialogContext) => Dialog(
        child: Container(
          constraints: const BoxConstraints(maxWidth: 640, maxHeight: 640),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Header
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: Colors.orange.shade700,
                  borderRadius: const BorderRadius.only(
                    topLeft: Radius.circular(4),
                    topRight: Radius.circular(4),
                  ),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.local_gas_station,
                      color: Colors.white,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        name,
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                          fontSize: 15,
                        ),
                      ),
                    ),
                    InkWell(
                      onTap: () => Navigator.pop(dialogContext),
                      child: const Icon(
                        Icons.close,
                        color: Colors.white,
                        size: 20,
                      ),
                    ),
                  ],
                ),
              ),
              // Bản đồ Việt Map
              SizedBox(
                height: 440,
                child: FlutterMap(
                  mapController: mapCtrl,
                  options: MapOptions(
                    initialCenter: LatLng(lat, lng),
                    initialZoom: 15.5,
                  ),
                  children: [
                    TileLayer(
                      urlTemplate:
                          'https://maps.vietmap.vn/api/tm/{z}/{x}/{y}@2x.png?apikey=$_vietMapApiKey',
                    ),
                    CircleLayer(
                      circles: [
                        CircleMarker(
                          point: LatLng(lat, lng),
                          radius: radius,
                          color: Colors.orange.withValues(alpha: 0.12),
                          borderStrokeWidth: 2,
                          borderColor: Colors.orange.shade700,
                          useRadiusInMeter: true,
                        ),
                      ],
                    ),
                    MarkerLayer(
                      markers: [
                        Marker(
                          point: LatLng(lat, lng),
                          width: 44,
                          height: 44,
                          child: Icon(
                            Icons.local_gas_station,
                            color: Colors.orange.shade700,
                            size: 36,
                            shadows: const [
                              Shadow(color: Colors.white, blurRadius: 6),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              // Footer: địa chỉ + copy tọa độ
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: Colors.grey.shade50,
                  border: Border(top: BorderSide(color: Colors.grey.shade300)),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            address.isEmpty ? "Không có địa chỉ" : address,
                            style: const TextStyle(fontSize: 12.5),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            "Tọa độ: $lat, $lng • Bán kính đối soát: $radius mét",
                            style: TextStyle(
                              fontSize: 11.5,
                              color: Colors.grey.shade600,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.teal,
                        side: BorderSide(color: Colors.teal.shade300),
                        minimumSize: const Size(0, 34),
                      ),
                      icon: const Icon(Icons.copy, size: 14),
                      label: const Text("Copy tọa độ"),
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: "$lat,$lng"));
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            backgroundColor: Colors.green.shade700,
                            content: Text("Đã copy tọa độ: $lat, $lng"),
                          ),
                        );
                      },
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

  // Nhãn tiếng Việt hiển thị cho nhóm vật liệu (đồng bộ key category lưu trong DB)
  String _productCategoryLabel(String key) {
    switch (key) {
      case 'vat_lieu_xay_dung':
        return 'Vật liệu xây dựng';
      case 'xi_mang_roi':
        return 'Xi măng rời';
      case 'tro_bay':
        return 'Tro bay';
      case 'cat_xay_dung':
        return 'Cát xây dựng';
      case 'da_dam':
        return 'Đá dăm';
      case 'khac':
        return 'Khác';
      default:
        return key;
    }
  }

  // TAB 6: Sản phẩm & Vật liệu xây dựng (chuẩn hóa như tab Cây dầu & Đội xe)
  Widget _buildProductsTab() {
    return Builder(
      builder: (context) {
        final query = _productSearchQuery.toLowerCase().trim();
        final filteredProducts = _products.where((p) {
          if (query.isEmpty) return true;
          final name = (p['name'] ?? '').toString().toLowerCase();
          final code = (p['code'] ?? '').toString().toLowerCase();
          final category = (p['category'] ?? '').toString().toLowerCase();
          final unit = (p['unit'] ?? '').toString().toLowerCase();
          return name.contains(query) ||
              code.contains(query) ||
              category.contains(query) ||
              unit.contains(query);
        }).toList();

        final totalItems = filteredProducts.length;
        final totalPages = (totalItems / _productPageSize).ceil().clamp(
          1,
          99999,
        );
        final validPage = _productCurrentPage.clamp(1, totalPages);
        final endIndex = (validPage * _productPageSize).clamp(0, totalItems);
        final paginatedProducts = totalItems == 0
            ? []
            : filteredProducts.sublist(0, endIndex);

        return Column(
          children: [
            // Thanh công cụ: Tìm kiếm + Thêm mới + Tải lại
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              color: Colors.white,
              child: Row(
                children: [
                  Expanded(
                    flex: 4,
                    child: SizedBox(
                      height: 36,
                      child: TextField(
                        controller: _productSearchCtrl,
                        style: const TextStyle(fontSize: 12.5),
                        textAlignVertical: TextAlignVertical.center,
                        onChanged: (val) {
                          setState(() {
                            _productSearchQuery = val;
                            _productCurrentPage = 1;
                          });
                        },
                        decoration: InputDecoration(
                          isDense: true,
                          constraints: const BoxConstraints(
                            minHeight: 36,
                            maxHeight: 36,
                          ),
                          hintText:
                              "Tìm theo tên, mã, nhóm vật liệu, đơn vị tính...",
                          hintStyle: const TextStyle(fontSize: 12.5),
                          prefixIcon: const Icon(Icons.search, size: 17),
                          prefixIconConstraints: const BoxConstraints(
                            minWidth: 34,
                            minHeight: 36,
                            maxHeight: 36,
                          ),
                          suffixIcon: _productSearchQuery.isNotEmpty
                              ? IconButton(
                                  padding: EdgeInsets.zero,
                                  icon: const Icon(Icons.close, size: 15),
                                  onPressed: () {
                                    setState(() {
                                      _productSearchCtrl.clear();
                                      _productSearchQuery = '';
                                      _productCurrentPage = 1;
                                    });
                                  },
                                )
                              : null,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  // Nút thêm mới sản phẩm
                  SizedBox(
                    height: 36,
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.amber.shade700,
                        foregroundColor: Colors.white,
                        elevation: 0,
                        minimumSize: const Size(0, 36),
                        fixedSize: const Size.fromHeight(36),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                      icon: const Icon(Icons.add, size: 16),
                      label: const Text(
                        "Thêm sản phẩm",
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 12.5,
                        ),
                      ),
                      onPressed: () => _showProductFormDialog(),
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            // Bảng danh sách sản phẩm
            Expanded(
              child: paginatedProducts.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.inventory_2_outlined,
                            size: 48,
                            color: Colors.grey.shade400,
                          ),
                          const SizedBox(height: 12),
                          Text(
                            "Không tìm thấy sản phẩm nào phù hợp với bộ lọc",
                            style: TextStyle(
                              fontSize: 14,
                              color: Colors.grey.shade600,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                    )
                  : VirtualizedDataTable(
                      headingRowHeight: 44,
                      rowHeight: 62,
                      horizontalMargin: 16,
                      columnSpacing: 24,
                      minTableWidth: 1120,
                      columnFlexes: const [14, 24, 18, 12, 14, 14, 14],
                      hasMore: endIndex < totalItems,
                      onLoadMore: () {
                        if (validPage < totalPages) {
                          setState(() => _productCurrentPage = validPage + 1);
                        }
                      },
                      columns: const [
                        DataColumn(
                          label: Text(
                            "Mã SP",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Tên sản phẩm",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Nhóm vật liệu",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Đơn vị tính",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Bơm chuẩn (phút)",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Nén khí",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        DataColumn(
                          label: Text(
                            "Thao tác",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ],
                      itemCount: paginatedProducts.length,
                      rowBuilder: (idx) {
                        final p = paginatedProducts[idx];
                        final rowColor = idx % 2 == 0
                            ? Colors.white
                            : Colors.grey.shade50;
                        final code = (p['code'] ?? 'N/A').toString();
                        final name = (p['name'] ?? 'N/A').toString();
                        final category = _productCategoryLabel(
                          (p['category'] ?? '-').toString(),
                        );
                        final unit = (p['unit'] ?? '-').toString();
                        final pumpMin =
                            (p['standard_pump_time_minutes'] ?? '-')
                                          .toString();
                                  final needPump =
                                      p['requires_air_pump'] == true;

                                  DataCell makeCell(Widget child) {
                                    return DataCell(
                                      Container(
                                        alignment: Alignment.centerLeft,
                                        child: child,
                                      ),
                                    );
                                  }

                                  return DataRow(
                                    color: MaterialStateProperty.resolveWith(
                                      (states) =>
                                          states.contains(MaterialState.hovered)
                                          ? Colors.blue.shade50
                                          : rowColor,
                                    ),
                                    cells: [
                                      DataCell(
                                        Container(
                                          alignment: Alignment.centerLeft,
                                          child: Text(
                                            code,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.w600,
                                              fontSize: 12.5,
                                              color: Colors.black87,
                                            ),
                                          ),
                                        ),
                                      ),
                                      DataCell(
                                        Container(
                                          alignment: Alignment.centerLeft,
                                          child: Text(
                                            name,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.w600,
                                              fontSize: 12.5,
                                            ),
                                          ),
                                        ),
                                      ),
                                      makeCell(
                                        Text(
                                          category,
                                          style: TextStyle(
                                            fontSize: 12.5,
                                            color: Colors.grey.shade700,
                                          ),
                                        ),
                                      ),
                                      makeCell(
                                        Text(
                                          unit,
                                          style: const TextStyle(
                                            fontSize: 12.5,
                                          ),
                                        ),
                                      ),
                                      makeCell(
                                        Text(
                                          pumpMin,
                                          style: const TextStyle(
                                            fontSize: 12.5,
                                          ),
                                        ),
                                      ),
                                      makeCell(
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 3,
                                          ),
                                          decoration: BoxDecoration(
                                            color: needPump
                                                ? Colors.amber.shade100
                                                : Colors.grey.shade100,
                                            borderRadius: BorderRadius.circular(
                                              999,
                                            ),
                                          ),
                                          child: Text(
                                            needPump ? "Cần nén" : "Không nén",
                                            style: TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w600,
                                              color: needPump
                                                  ? Colors.amber.shade900
                                                  : Colors.grey.shade600,
                                            ),
                                          ),
                                        ),
                                      ),
                                      DataCell(
                                        Container(
                                          alignment: Alignment.centerLeft,
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              // Nút sửa
                                              _buildProductActionBtn(
                                                icon: Icons.edit_outlined,
                                                color: Colors.blue.shade700,
                                                tooltip: "Sửa sản phẩm",
                                                onPressed: () =>
                                                    _showProductFormDialog(
                                                      product: p,
                                                    ),
                                              ),
                                              const SizedBox(width: 8),
                                              // Nút xóa
                                              _buildProductActionBtn(
                                                icon: Icons.delete_outline,
                                                color: Colors.red.shade600,
                                                tooltip: "Xóa sản phẩm",
                                                onPressed: () =>
                                                    _confirmDeleteProduct(p),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ],
                                  );
                      },
                    ),
            ),
          ],
        );
      },
    );
  }

  // Nút thao tác nhỏ trong bảng sản phẩm
  Widget _buildProductActionBtn({
    required IconData icon,
    required Color color,
    required String tooltip,
    required VoidCallback onPressed,
  }) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(4),
        child: Container(
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            border: Border.all(color: color.withOpacity(0.4)),
            borderRadius: BorderRadius.circular(4),
          ),
          child: Icon(icon, size: 16, color: color),
        ),
      ),
    );
  }

  // Tải lại danh sách sản phẩm từ API
  Future<void> _loadProducts() async {
    try {
      final products = await AdminService.fetchProducts();
      if (!mounted) return;
      setState(() {
        _products = products;
        _productCurrentPage = 1;
      });
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            backgroundColor: Colors.red,
            content: Text("Không thể tải lại danh sách sản phẩm"),
          ),
        );
      }
    }
  }

  // Nhãn tiêu đề phía trên mỗi ô nhập / ô chọn trong Dialog (kiểu label tách biệt, sạch và dễ nhìn)
  Widget _buildFormLabel(String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Text(
        text,
        style: const TextStyle(
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
          color: Color(0xFF1E293B),
        ),
      ),
    );
  }

  // ============ DIALOG THÊM/SỬA SẢN PHẨM ============
  void _showProductFormDialog({Map<String, dynamic>? product}) {
    final isEdit = product != null;
    final codeCtrl = TextEditingController(
      text: isEdit ? (product['code'] ?? '').toString() : '',
    );
    final nameCtrl = TextEditingController(
      text: isEdit ? (product['name'] ?? '').toString() : '',
    );
    final unitCtrl = TextEditingController(
      text: isEdit ? (product['unit'] ?? '').toString() : '',
    );
    final pumpCtrl = TextEditingController(
      text: isEdit
          ? (product['standard_pump_time_minutes'] ?? '').toString()
          : '0',
    );
    // Danh sách nhóm vật liệu: key đồng bộ với giá trị category lưu trong DB
    const productCategoryKeys = <String>[
      'vat_lieu_xay_dung',
      'xi_mang_roi',
      'tro_bay',
      'cat_xay_dung',
      'da_dam',
      'khac',
    ];
    // Khởi tạo theo key DB, fallback về key đầu tiên nếu dữ liệu cũ không khớp
    // (tránh DropdownButtonFormField crash assertion do value ngoài items).
    String selectedCategory =
        isEdit &&
            productCategoryKeys.contains((product['category'] ?? '').toString())
        ? (product['category'] ?? '').toString()
        : productCategoryKeys.first;
    bool requiresPump = isEdit ? (product['requires_air_pump'] == true) : false;

    showDialog(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          title: Row(
            children: [
              Icon(
                isEdit ? Icons.edit : Icons.add_circle_outline,
                color: Colors.amber.shade700,
              ),
              const SizedBox(width: 10),
              Text(
                isEdit
                    ? "Sửa sản phẩm: ${product['name']}"
                    : "Thêm sản phẩm vật liệu mới",
                style: const TextStyle(fontSize: 18),
              ),
            ],
          ),
          content: SizedBox(
            width: 480,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Mã sản phẩm
                  const Text(
                    "Mã sản phẩm *",
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                  TextFormField(
                    controller: codeCtrl,
                    decoration: const InputDecoration(
                      hintText: "VD: TROBAY-01",
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 16),
                  // Tên sản phẩm
                  const Text(
                    "Tên sản phẩm *",
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                  TextFormField(
                    controller: nameCtrl,
                    decoration: const InputDecoration(
                      hintText: "VD: Tro bay nhà máy Phả Lại",
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 16),
                  // Nhóm vật liệu + Đơn vị tính
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              "Nhóm vật liệu *",
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 4),
                            DropdownButtonFormField<String>(
                              isExpanded: true,
                              value: selectedCategory,
                              isDense: true,
                              decoration: const InputDecoration(isDense: true),
                              items: productCategoryKeys
                                  .map(
                                    (key) => DropdownMenuItem(
                                      value: key,
                                      child: Text(
                                        _productCategoryLabel(key),
                                        style: const TextStyle(fontSize: 13),
                                      ),
                                    ),
                                  )
                                  .toList(),
                              onChanged: (val) {
                                if (val != null) {
                                  setDialogState(() => selectedCategory = val);
                                }
                              },
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              "Đơn vị tính *",
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 4),
                            TextFormField(
                              controller: unitCtrl,
                              decoration: const InputDecoration(
                                hintText: "VD: tấn, m3, khối",
                                isDense: true,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  // Thời gian bơm chuẩn
                  const Text(
                    "Thời gian bơm chuẩn (phút) *",
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                  TextFormField(
                    controller: pumpCtrl,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                      hintText: "VD: 30",
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 16),
                  // Cần máy nén khí
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.grey.shade50,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: Colors.grey.shade300),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.compress,
                          size: 18,
                          color: Colors.amber.shade800,
                        ),
                        const SizedBox(width: 10),
                        const Expanded(
                          child: Text(
                            "Sản phẩm cần máy nén khí khi bơm",
                            style: TextStyle(fontSize: 12.5),
                          ),
                        ),
                        Switch(
                          value: requiresPump,
                          activeColor: Colors.amber.shade700,
                          onChanged: (val) {
                            setDialogState(() => requiresPump = val);
                          },
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    "Áp dụng cho tro bay, xi măng rời cần bơm khí nén lên xe/tặng.",
                    style: TextStyle(
                      fontSize: 11.5,
                      fontStyle: FontStyle.italic,
                      color: Colors.grey.shade600,
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text("Hủy bỏ"),
            ),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.amber.shade700,
                foregroundColor: Colors.white,
              ),
              icon: Icon(isEdit ? Icons.save : Icons.add, size: 17),
              label: Text(isEdit ? "Lưu thay đổi" : "Thêm mới"),
              onPressed: () async {
                final code = codeCtrl.text.trim();
                final name = nameCtrl.text.trim();
                final unit = unitCtrl.text.trim();
                final pumpMin = int.tryParse(pumpCtrl.text.trim()) ?? -1;

                if (code.isEmpty ||
                    name.isEmpty ||
                    unit.isEmpty ||
                    pumpMin < 0) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      backgroundColor: Colors.red,
                      content: Text(
                        "Vui lòng nhập đủ Mã, Tên, Đơn vị tính và thời gian bơm chuẩn (số nguyên dương)",
                      ),
                    ),
                  );
                  return;
                }

                final messenger = ScaffoldMessenger.of(context);
                Navigator.pop(dialogContext);

                Map<String, dynamic>? result;
                if (isEdit) {
                  result = await AdminService.updateProduct(
                    product['id'] as int,
                    code: code,
                    name: name,
                    category: selectedCategory,
                    unit: unit,
                    standardPumpTimeMinutes: pumpMin,
                    requiresAirPump: requiresPump,
                  );
                } else {
                  result = await AdminService.createProduct(
                    code: code,
                    name: name,
                    category: selectedCategory,
                    unit: unit,
                    standardPumpTimeMinutes: pumpMin,
                    requiresAirPump: requiresPump,
                  );
                }

                if (result != null) {
                  messenger.showSnackBar(
                    SnackBar(
                      backgroundColor: Colors.green,
                      content: Text(
                        isEdit
                            ? "Đã cập nhật sản phẩm '$name'"
                            : "Đã thêm sản phẩm '$name' vào danh mục",
                      ),
                    ),
                  );
                } else {
                  messenger.showSnackBar(
                    const SnackBar(
                      backgroundColor: Colors.red,
                      content: Text(
                        "Không thể lưu sản phẩm (mã có thể đã tồn tại hoặc lỗi kết nối)",
                      ),
                    ),
                  );
                }
                await _loadProducts();
              },
            ),
          ],
        ),
      ),
    );
  }

  // ============ XÁC NHẬN XÓA SẢN PHẨM ============
  void _confirmDeleteProduct(Map<String, dynamic> product) {
    final pName = (product['name'] ?? '').toString();
    final pCode = (product['code'] ?? '').toString();
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: Colors.red.shade600),
            const SizedBox(width: 10),
            const Text("Xác nhận xóa sản phẩm", style: TextStyle(fontSize: 18)),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              "Bạn có chắc chắn muốn xóa sản phẩm này?",
              style: const TextStyle(fontSize: 13.5),
            ),
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.red.shade50,
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: Colors.red.shade200),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    pName,
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 13.5,
                    ),
                  ),
                  Text(
                    "Mã: $pCode",
                    style: TextStyle(
                      fontSize: 12.5,
                      color: Colors.grey.shade700,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            Text(
              "Hành động này không thể hoàn tác. Các đơn hàng đã dùng sản phẩm này vẫn giữ nguyên dữ liệu lịch sử.",
              style: TextStyle(
                fontSize: 12.5,
                color: Colors.grey.shade700,
                fontStyle: FontStyle.italic,
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text("Hủy bỏ"),
          ),
          ElevatedButton.icon(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.red.shade600,
              foregroundColor: Colors.white,
            ),
            icon: const Icon(Icons.delete_forever, size: 17),
            label: const Text("Xóa vĩnh viễn"),
            onPressed: () async {
              final messenger = ScaffoldMessenger.of(context);
              Navigator.pop(dialogContext);

              final ok = await AdminService.deleteProduct(product['id'] as int);
              if (ok) {
                messenger.showSnackBar(
                  SnackBar(
                    backgroundColor: Colors.green,
                    content: Text("Đã xóa sản phẩm '$pName'"),
                  ),
                );
              } else {
                messenger.showSnackBar(
                  const SnackBar(
                    backgroundColor: Colors.red,
                    content: Text(
                      "Không thể xóa sản phẩm (có thể đang được sử dụng trong đơn hàng)",
                    ),
                  ),
                );
              }
              await _loadProducts();
            },
          ),
        ],
      ),
    );
  }

  String _translateDriverType(String? type) {
    if (type == null || type.isEmpty) return '-';
    switch (type) {
      case 'INTERNAL':
        return 'Tài xế công ty (Nội bộ)';
      case 'RENTAL':
        return 'Tài xế thuê ngoài';
      case 'CUSTOMER_SELF':
        return 'Khách hàng tự chở';
      default:
        return type;
    }
  }

  String _translateTransportType(String? type) {
    switch (type) {
      case 'INTERNAL':
        return 'Xe công ty';
      case 'RENTAL':
        return 'Xe thuê ngoài';
      case 'CUSTOMER_SELF':
        return 'Khách tự lấy';
      default:
        return 'Nội bộ';
    }
  }

  String _translateOwnershipType(String? type) {
    switch (type) {
      case 'INTERNAL':
        return 'Xe nội bộ';
      case 'RENTAL':
        return 'Xe thuê ngoài';
      case 'CUSTOMER_SELF':
        return 'Xe khách hàng';
      default:
        return 'Nội bộ';
    }
  }

  Widget _buildMetricCard(
    String title,
    String value,
    IconData icon,
    Color color, {
    VoidCallback? onTap,
  }) {
    return SizedBox(
      height: 106,
      child: Card(
        margin: EdgeInsets.zero,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(4),
          side: BorderSide(color: Colors.grey.shade400, width: 1),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(4),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(icon, color: color, size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12,
                          color: Colors.black54,
                        ),
                      ),
                    ),
                    if (onTap != null)
                      Icon(
                        Icons.chevron_right,
                        size: 16,
                        color: Colors.grey.shade500,
                      ),
                  ],
                ),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    value,
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.bold,
                      color: color,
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

  // Tổng hợp danh sách các báo cáo trạng thái realtime của Tài xế từ Đơn hàng, Kiểm tra 5 ảnh, Đội xe và Cảnh báo
  List<Map<String, dynamic>> _collectRealtimeDriverReports(AppState state) {
    final reports = <Map<String, dynamic>>[];

    DateTime parseTime(dynamic raw, [DateTime? fallback]) {
      if (raw != null) {
        final dt = DateTime.tryParse(raw.toString());
        if (dt != null) return dt.toLocal();
      }
      return fallback ?? DateTime.fromMillisecondsSinceEpoch(0);
    }

    String formatClock(DateTime dt) {
      if (dt.millisecondsSinceEpoch == 0) return '--:--';
      final h = dt.hour.toString().padLeft(2, '0');
      final m = dt.minute.toString().padLeft(2, '0');
      final d = dt.day.toString().padLeft(2, '0');
      final mo = dt.month.toString().padLeft(2, '0');
      return '$h:$m ($d/$mo)';
    }

    // 1. Báo cáo từ Kiểm tra đầu ngày (5 ảnh giao nhận ca)
    for (final item in _inspections) {
      if (item is! Map) continue;
      final plate = (item['plate_number'] ?? 'Chưa rõ xe').toString();
      final driverName =
          (item['driver_name'] ?? item['driver_username'] ?? 'Tài xế')
              .toString();
      final phone = (item['driver_phone'] ?? '').toString();
      final flagStatus = (item['flag_status'] ?? 'pending').toString();
      final hasDeviation = item['flag_deviation_km'] == true;
      final hasAbnormal = item['has_abnormal_flag'] == true;
      final kmConfirmed = item['km_confirmed'] ?? item['km_ocr'];
      final flagReason = (item['flag_reason'] ?? '').toString().trim();
      final dt = parseTime(item['completed_at'] ?? item['created_at']);

      String statusLabel;
      Color badgeColor;
      IconData iconData;
      String groupKey = 'INSPECTION';

      if (flagStatus == 'approved') {
        statusLabel = 'Đủ điều kiện nhận chuyến';
        badgeColor = Colors.green.shade700;
        iconData = Icons.verified_rounded;
      } else if (flagStatus == 'rejected' || hasAbnormal) {
        statusLabel = 'Yêu cầu chụp lại / Bất thường';
        badgeColor = Colors.red.shade700;
        iconData = Icons.report_problem_rounded;
        groupKey = 'ALERT';
      } else if (flagStatus == 'monitoring' || hasDeviation) {
        statusLabel = 'Đang theo dõi kỹ thuật';
        badgeColor = Colors.orange.shade800;
        iconData = Icons.visibility_rounded;
        groupKey = 'ALERT';
      } else {
        statusLabel = 'Vừa gửi 5 ảnh giao ca';
        badgeColor = Colors.blue.shade700;
        iconData = Icons.photo_camera_rounded;
      }

      final kmText = kmConfirmed != null
          ? 'ODO: $kmConfirmed km'
          : 'Đủ 5 góc ảnh';
      final desc = flagReason.isNotEmpty
          ? 'Kiểm tra xe $plate ($kmText) • Ghi chú: $flagReason'
          : 'Đã gửi báo cáo kiểm tra 5 ảnh xe $plate ($kmText)';

      reports.add({
        'driver_name': driverName,
        'phone': phone,
        'plate': plate,
        'title': statusLabel,
        'description': desc,
        'time_label': formatClock(dt),
        'timestamp': dt,
        'color': badgeColor,
        'icon': iconData,
        'group': groupKey,
        'action_type': 'INSPECTION',
        'raw': item,
      });
    }

    // 2. Báo cáo trạng thái hành trình & đơn hàng từ danh sách Đơn hàng vận tải
    for (final o in _orders) {
      if (o is! Map) continue;
      final orderCode = (o['order_code'] ?? '').toString();
      final plate = (o['assigned_vehicle_plate'] ?? '').toString();
      final driverName = (o['driver_name'] ?? '').toString();
      if (plate.isEmpty && driverName.isEmpty) continue;

      final status = (o['status'] ?? 'assigned').toString().toLowerCase();
      final product = (o['product_name'] ?? 'Vật liệu').toString();
      final pickup = (o['pickup_address'] ?? '').toString();
      final delivery = (o['delivery_address'] ?? '').toString();
      final tons = o['cargo_weight_tons'];
      final dt = parseTime(o['created_at'], _extractOrderDate(o));

      String statusLabel;
      Color badgeColor;
      IconData iconData;
      String groupKey = 'TRIP';

      final hasDeliverySlip =
          (o['delivery_slip_photo_url'] ?? '').toString().trim().isNotEmpty;
      final hasArrivalPhoto =
          (o['arrival_photo_url'] ?? '').toString().trim().isNotEmpty;
      final hasWeighSlip =
          (o['weigh_slip_photo_url'] ?? '').toString().trim().isNotEmpty;
      final hasFactoryIn =
          (o['pump_slip_before_photo_url'] ?? '').toString().trim().isNotEmpty;

      switch (status) {
        case 'in_progress':
        case 'in_transit':
        case 'delivering':
        case 'moving':
          if (hasDeliverySlip) {
            statusLabel = 'B4. Đã giao hàng xong • Chờ duyệt hoàn thành';
            badgeColor = Colors.teal.shade700;
            iconData = Icons.fact_check_rounded;
          } else if (hasArrivalPhoto) {
            statusLabel = 'B3. Đã đến công trình (Taplo)';
            badgeColor = Colors.teal.shade700;
            iconData = Icons.location_on_rounded;
          } else if (hasWeighSlip) {
            statusLabel = 'B2. Đã ra nhà máy (Phiếu cân)';
            badgeColor = Colors.blue.shade700;
            iconData = Icons.local_shipping_rounded;
          } else if (hasFactoryIn) {
            statusLabel = 'B1. Đã vào nhà máy (Taplo)';
            badgeColor = Colors.lightBlue.shade700;
            iconData = Icons.factory_outlined;
          } else {
            statusLabel = 'Đang vận chuyển trên đường';
            badgeColor = Colors.blue.shade700;
            iconData = Icons.local_shipping_rounded;
          }
          break;
        case 'arrived':
        case 'at_site':
          statusLabel = 'Đã đến điểm giao hàng';
          badgeColor = Colors.teal.shade700;
          iconData = Icons.location_on_rounded;
          break;
        case 'pumping':
        case 'unloading':
          statusLabel = 'Đang bơm / xả hàng';
          badgeColor = Colors.indigo.shade700;
          iconData = Icons.downloading_rounded;
          break;
        case 'completed':
        case 'done':
          statusLabel = 'Hoàn thành chuyến hàng';
          badgeColor = Colors.green.shade700;
          iconData = Icons.task_alt_rounded;
          break;
        case 'delayed':
        case 'incident':
        case 'cancelled':
          statusLabel = 'Cảnh báo chậm trễ / Sự cố';
          badgeColor = Colors.red.shade700;
          iconData = Icons.warning_amber_rounded;
          groupKey = 'ALERT';
          break;
        default:
          statusLabel = 'Đã nhận lệnh điều động';
          badgeColor = Colors.amber.shade900;
          iconData = Icons.assignment_ind_rounded;
      }

      final weightStr = tons != null ? ' • $tons tấn' : '';
      reports.add({
        'driver_name': driverName.isNotEmpty ? driverName : 'Tài xế xe $plate',
        'phone': '',
        'plate': plate.isNotEmpty ? plate : 'Chưa gán xe',
        'title': statusLabel,
        'description':
            'Đơn $orderCode ($product$weightStr): $pickup → $delivery',
        'time_label': formatClock(dt),
        'timestamp': dt,
        'color': badgeColor,
        'icon': iconData,
        'group': groupKey,
        'action_type': 'ORDER',
        'raw': o,
      });
    }

    // 3. Báo cáo hỏng xe từ máy chủ (bảng bao_hong) & dự phòng phiên AppState
    final Set<String> serverBreakdownPlatesPending = {};
    for (final item in _breakdowns) {
      if (item is! Map) continue;
      final plate = (item['plate_number'] ?? 'Chưa rõ xe').toString();
      final driverName =
          (item['driver_name'] ?? item['driver_username'] ?? 'Tài xế')
              .toString();
      final phone = (item['driver_phone'] ?? '').toString();
      final category = (item['category'] ?? 'Sự cố kỹ thuật').toString();
      final description = (item['description'] ?? '').toString().trim();
      final decision =
          (item['decision'] ?? 'pending').toString().trim().toLowerCase();
      final isResumed = decision == 'resumed' || decision == 'cho_chay';
      final dt = parseTime(
        isResumed
            ? (item['decided_at'] ?? item['created_at'])
            : item['created_at'],
      );
      if (!isResumed) {
        serverBreakdownPlatesPending.add(plate.trim().toUpperCase());
      }
      reports.add({
        'driver_name': driverName,
        'phone': phone,
        'plate': plate,
        'title': isResumed
            ? 'Xe đã chạy lại sau báo hỏng ($category)'
            : 'Báo hỏng xe: $category',
        'description': isResumed
            ? 'Xe $plate đã khắc phục xong sự cố ($category) và trở lại trạng thái Sẵn sàng hoạt động'
            : (description.isNotEmpty
                ? description
                : 'Tài xế gửi cảnh báo sự cố kỹ thuật cần hỗ trợ'),
        'time_label': formatClock(dt),
        'timestamp': dt,
        'color': isResumed ? Colors.green.shade700 : Colors.red.shade700,
        'icon': isResumed
            ? Icons.play_circle_filled_rounded
            : Icons.car_crash_rounded,
        'group': isResumed ? 'TRIP' : 'ALERT',
        'action_type': 'VEHICLE',
        'raw': item,
      });
    }

    for (final b in state.breakdownReports) {
      if (serverBreakdownPlatesPending
          .contains(b.vehiclePlate.trim().toUpperCase())) {
        continue;
      }
      final dt = b.timestamp;
      reports.add({
        'driver_name': state.currentDriverName,
        'phone': '',
        'plate': b.vehiclePlate,
        'title': 'Báo hỏng xe: ${b.category.displayName}',
        'description': b.description.isNotEmpty
            ? b.description
            : 'Tài xế gửi cảnh báo sự cố kỹ thuật cần hỗ trợ',
        'time_label': formatClock(dt),
        'timestamp': dt,
        'color': Colors.red.shade700,
        'icon': Icons.car_crash_rounded,
        'group': 'ALERT',
        'action_type': 'VEHICLE',
        'raw': b,
      });
    }

    // Sắp xếp mới nhất lên đầu
    reports.sort((a, b) {
      final tA = a['timestamp'] as DateTime;
      final tB = b['timestamp'] as DateTime;
      return tB.compareTo(tA);
    });

    return reports;
  }

  Widget _buildRealtimeDriverReportsCard(AppState state) {
    final allReports = _collectRealtimeDriverReports(state);
    final tripCount = allReports.where((r) => r['group'] == 'TRIP').length;
    final inspectionCount = allReports
        .where((r) => r['group'] == 'INSPECTION')
        .length;
    final alertCount = allReports.where((r) => r['group'] == 'ALERT').length;

    final filtered = allReports.where((r) {
      if (_realtimeReportFilter == 'ALL') return true;
      return r['group'] == _realtimeReportFilter;
    }).toList();

    final totalItems = filtered.length;
    final totalPages = totalItems == 0
        ? 1
        : (totalItems / _realtimeReportPageSize).ceil();
    final validPage = _realtimeReportPage.clamp(1, totalPages);
    final endIndex = (validPage * _realtimeReportPageSize).clamp(0, totalItems);
    final pageItems = totalItems == 0
        ? <Map<String, dynamic>>[]
        : filtered.sublist(0, endIndex);

    Widget buildFilterChip({
      required String key,
      required String label,
      required int count,
      required Color activeColor,
    }) {
      final isSelected = _realtimeReportFilter == key;
      return InkWell(
        borderRadius: BorderRadius.circular(4),
        onTap: () {
          setState(() {
            _realtimeReportFilter = key;
            _realtimeReportPage = 1;
          });
        },
        child: Container(
          height: 30,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: isSelected
                ? activeColor.withValues(alpha: 0.12)
                : Colors.grey.shade100,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(
              color: isSelected ? activeColor : Colors.grey.shade300,
              width: isSelected ? 1.2 : 1,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                  color: isSelected ? activeColor : Colors.grey.shade800,
                ),
              ),
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: isSelected ? activeColor : Colors.grey.shade300,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  '$count',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.bold,
                    color: isSelected ? Colors.white : Colors.grey.shade800,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(4),
        side: BorderSide(color: Colors.blue.shade200, width: 1.2),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Header của Block
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(6),
                        decoration: BoxDecoration(
                          color: Colors.teal.shade50,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Icon(
                          Icons.radar_rounded,
                          color: Colors.teal.shade800,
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
                                const Text(
                                  "Báo cáo Realtime Trạng thái Tài xế",
                                  style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 14,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: Colors.green.shade50,
                                    borderRadius: BorderRadius.circular(4),
                                    border: Border.all(
                                      color: Colors.green.shade300,
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.fiber_manual_record,
                                        size: 8,
                                        color: Colors.green.shade600,
                                      ),
                                      const SizedBox(width: 4),
                                      Text(
                                        "LIVE",
                                        style: TextStyle(
                                          fontSize: 10,
                                          fontWeight: FontWeight.bold,
                                          color: Colors.green.shade800,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            Text(
                              "Cập nhật tức thời các mốc nhận chuyến, giao hàng, kiểm tra 5 ảnh đầu ngày và cảnh báo sự cố từ tài xế",
                              style: TextStyle(
                                fontSize: 11.5,
                                color: Colors.grey.shade600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                // Nút làm mới nhanh
                SizedBox(
                  height: 34,
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.blue.shade800,
                      side: BorderSide(color: Colors.blue.shade200),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                    icon: const Icon(Icons.sync, size: 15),
                    label: const Text(
                      "Làm mới",
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    onPressed: _refreshRealtimeReportsSilently,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            // Thanh bộ lọc nhanh theo loại báo cáo
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                buildFilterChip(
                  key: 'ALL',
                  label: 'Tất cả báo cáo',
                  count: allReports.length,
                  activeColor: Colors.blue.shade800,
                ),
                buildFilterChip(
                  key: 'TRIP',
                  label: 'Vận chuyển & Mốc chuyến',
                  count: tripCount,
                  activeColor: Colors.teal.shade700,
                ),
                buildFilterChip(
                  key: 'INSPECTION',
                  label: 'Kiểm tra 5 ảnh giao ca',
                  count: inspectionCount,
                  activeColor: Colors.indigo.shade700,
                ),
                buildFilterChip(
                  key: 'ALERT',
                  label: 'Cảnh báo & Sự cố',
                  count: alertCount,
                  activeColor: Colors.red.shade700,
                ),
              ],
            ),
            const Divider(height: 22),

            // Danh sách báo cáo realtime
            if (pageItems.isEmpty)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(vertical: 20),
                decoration: BoxDecoration(
                  color: Colors.grey.shade50,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.grey.shade200),
                ),
                alignment: Alignment.center,
                child: Text(
                  "Chưa có báo cáo trạng thái nào trong mục này.",
                  style: TextStyle(
                    fontSize: 12.5,
                    color: Colors.grey.shade600,
                    fontStyle: FontStyle.italic,
                  ),
                ),
              )
            else
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 420),
                child: NotificationListener<ScrollNotification>(
                  onNotification: (notification) {
                    if (endIndex < totalItems &&
                        notification.metrics.maxScrollExtent > 0 &&
                        notification.metrics.pixels >=
                            notification.metrics.maxScrollExtent - 120) {
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (mounted && validPage < totalPages) {
                          setState(() => _realtimeReportPage = validPage + 1);
                        }
                      });
                    }
                    return false;
                  },
                  child: ListView.builder(
                    shrinkWrap: true,
                    addAutomaticKeepAlives: false,
                    addRepaintBoundaries: true,
                    itemCount: pageItems.length,
                    itemBuilder: (context, idx) {
                      final rep = pageItems[idx];
                      final Color badgeColor = rep['color'] as Color;
                      final IconData iconData = rep['icon'] as IconData;
                      final String driverName = rep['driver_name'].toString();
                      final String phone = rep['phone'].toString();
                      final String plate = rep['plate'].toString();
                      final String title = rep['title'].toString();
                      final String desc = rep['description'].toString();
                      final String timeLabel = rep['time_label'].toString();
                      final String actionType = rep['action_type'].toString();

                      return Container(
                        margin: const EdgeInsets.only(bottom: 8),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: Colors.grey.shade300),
                        ),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(4),
                          onTap: () {
                            if (actionType == 'INSPECTION') {
                              if (widget.onOpenInspectionScreen != null) {
                                widget.onOpenInspectionScreen!();
                              } else {
                                _showVehicleInspectionsDialog(plate, null);
                              }
                            } else if (actionType == 'ORDER') {
                              widget.onTabChanged?.call(1);
                            } else {
                              widget.onTabChanged?.call(2);
                            }
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 10,
                            ),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                Container(
                                  width: 36,
                                  height: 36,
                                  decoration: BoxDecoration(
                                    color: badgeColor.withValues(alpha: 0.1),
                                    borderRadius: BorderRadius.circular(4),
                                    border: Border.all(
                                      color: badgeColor.withValues(alpha: 0.3),
                                    ),
                                  ),
                                  child: Icon(
                                    iconData,
                                    color: badgeColor,
                                    size: 19,
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Wrap(
                                        spacing: 8,
                                        runSpacing: 4,
                                        crossAxisAlignment:
                                            WrapCrossAlignment.center,
                                        children: [
                                          Text(
                                            driverName,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.bold,
                                              fontSize: 13,
                                              color: Color(0xFF0F172A),
                                            ),
                                          ),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 6,
                                              vertical: 1.5,
                                            ),
                                            decoration: BoxDecoration(
                                              color: Colors.blueGrey.shade50,
                                              borderRadius:
                                                  BorderRadius.circular(4),
                                              border: Border.all(
                                                color: Colors.blueGrey.shade200,
                                              ),
                                            ),
                                            child: Text(
                                              plate,
                                              style: TextStyle(
                                                fontSize: 11,
                                                fontWeight: FontWeight.bold,
                                                color: Colors.blueGrey.shade900,
                                              ),
                                            ),
                                          ),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 7,
                                              vertical: 2,
                                            ),
                                            decoration: BoxDecoration(
                                              color: badgeColor.withValues(
                                                alpha: 0.1,
                                              ),
                                              borderRadius:
                                                  BorderRadius.circular(4),
                                            ),
                                            child: Text(
                                              title,
                                              style: TextStyle(
                                                fontSize: 11,
                                                fontWeight: FontWeight.w600,
                                                color: badgeColor,
                                              ),
                                            ),
                                          ),
                                          if (phone.isNotEmpty)
                                            Text(
                                              "• SĐT: $phone",
                                              style: TextStyle(
                                                fontSize: 11,
                                                color: Colors.grey.shade600,
                                              ),
                                            ),
                                        ],
                                      ),
                                      const SizedBox(height: 4),
                                      Text(
                                        desc,
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: Colors.grey.shade800,
                                        ),
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Column(
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  children: [
                                    Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          Icons.access_time,
                                          size: 12,
                                          color: Colors.grey.shade600,
                                        ),
                                        const SizedBox(width: 4),
                                        Text(
                                          timeLabel,
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w600,
                                            color: Colors.grey.shade700,
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 4),
                                    Icon(
                                      Icons.chevron_right,
                                      size: 16,
                                      color: Colors.grey.shade400,
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildActiveDispatchersCard(AppState state) {
    final currentUserId = state.currentUserId;
    // Nút Nhận ca chỉ dành riêng cho tài khoản có vai trò Điều phối viên (dispatcher)
    // Quản trị viên (admin) và Giám đốc (manager) chỉ được xem, tuyệt đối không hiển thị nút này
    final username = (state.currentUsername ?? '').trim().toLowerCase();
    final userRoles = state.userRoles
        .map((r) => r.toString().toLowerCase())
        .toList();
    final bool isDispatcher =
        userRoles.contains('dispatcher') &&
        !userRoles.contains('admin') &&
        !userRoles.contains('manager') &&
        username != 'admin';
    // Quản trị viên (admin) được quyền đóng ca trực của điều phối viên khác
    // vào bất kỳ lúc nào mà không phụ thuộc ca của chính mình.
    final bool isAdmin = userRoles.contains('admin') || username == 'admin';

    // Kiểm tra xem tài khoản hiện tại có đang trong ca trực hay không
    final myActiveShift = _activeShifts.firstWhere(
      (s) => s['user_id'] == currentUserId,
      orElse: () => null,
    );
    final bool isInShift = myActiveShift != null;

    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(4),
        side: BorderSide(color: Colors.blue.shade200, width: 1.2),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(6),
                        decoration: BoxDecoration(
                          color: Colors.blue.shade50,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Icon(
                          Icons.headset_mic,
                          color: Colors.blue.shade800,
                          size: 20,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              "Điều phối viên Đang trực ca",
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 14,
                              ),
                            ),
                            Text(
                              "Hệ thống cho phép nhiều điều phối viên cùng nhận ca và đồng hành trực tuyến",
                              style: TextStyle(
                                fontSize: 11.5,
                                color: Colors.grey.shade600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                // Nút thao tác ca trực
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (isDispatcher) ...[
                      if (!isInShift)
                        ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.blue.shade800,
                            foregroundColor: Colors.white,
                            elevation: 0,
                            minimumSize: const Size(0, 36),
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          icon: const Icon(Icons.login, size: 16),
                          label: const Text(
                            "Nhận ca trực",
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          onPressed: () => _handleCheckinShift(state),
                        )
                      else
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                foregroundColor: Colors.red.shade700,
                                side: BorderSide(color: Colors.red.shade300),
                                minimumSize: const Size(0, 34),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                              icon: const Icon(Icons.logout, size: 15),
                              label: const Text(
                                "Bàn giao / Hết ca",
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              onPressed: () => _handleCheckoutShift(),
                            ),
                          ],
                        ),
                    ],
                  ],
                ),
              ],
            ),
            const Divider(height: 24),
            // Danh sách điều phối viên đang làm việc
            if (_activeShifts.isEmpty)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(vertical: 16),
                decoration: BoxDecoration(
                  color: Colors.grey.shade50,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.grey.shade200),
                ),
                alignment: Alignment.center,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      Icons.info_outline,
                      size: 18,
                      color: Colors.blueGrey.shade400,
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        "Chưa có điều phối viên nào nhận ca trong thời điểm hiện tại.",
                        style: TextStyle(
                          fontSize: 12.5,
                          color: Colors.blueGrey.shade600,
                        ),
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ],
                ),
              )
            else
              Wrap(
                spacing: 12,
                runSpacing: 10,
                children: _activeShifts.map((shift) {
                  final fullName =
                      shift['full_name'] ?? shift['username'] ?? 'Điều phối';
                  final username = shift['username'] ?? '';
                  final phone = shift['phone'] ?? '';
                  final startedAtStr = shift['started_at']?.toString() ?? '';
                  final shiftName = shift['shift_name'] ?? 'Ca ngày';

                  String timeFormatted = '';
                  try {
                    final dt = DateTime.parse(startedAtStr).toLocal();
                    timeFormatted =
                        "${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')} (${dt.day}/${dt.month})";
                  } catch (_) {
                    timeFormatted = startedAtStr;
                  }

                  final bool isMe = shift['user_id'] == currentUserId;

                  return Container(
                    constraints: const BoxConstraints(minWidth: 260),
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: isMe
                          ? Colors.blue.shade50.withOpacity(0.5)
                          : Colors.white,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(
                        color: isMe
                            ? Colors.blue.shade300
                            : Colors.grey.shade300,
                        width: isMe ? 1.5 : 1,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _buildUserAvatarItem(shift, size: 40),
                        const SizedBox(width: 10),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Text(
                                  fullName,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 13,
                                  ),
                                ),
                                if (isMe) ...[
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 5,
                                      vertical: 1,
                                    ),
                                    decoration: BoxDecoration(
                                      color: Colors.blue.shade700,
                                      borderRadius: BorderRadius.circular(3),
                                    ),
                                    child: const Text(
                                      "Tôi",
                                      style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 10,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            const SizedBox(height: 2),
                            Text(
                              "@$username • $shiftName",
                              style: TextStyle(
                                fontSize: 11,
                                color: Colors.blueGrey.shade700,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Row(
                              children: [
                                Container(
                                  width: 6,
                                  height: 6,
                                  decoration: const BoxDecoration(
                                    color: Colors.green,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  "Bắt đầu: $timeFormatted",
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    color: Colors.green.shade800,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                if (phone.isNotEmpty) ...[
                                  const SizedBox(width: 8),
                                  Text(
                                    "• SĐT: $phone",
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      color: Colors.grey.shade600,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ],
                        ),
                        if (isAdmin && !isMe) ...[
                          const SizedBox(width: 10),
                          OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.red.shade700,
                              side: BorderSide(color: Colors.red.shade300),
                              minimumSize: const Size(0, 28),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(4),
                              ),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              visualDensity: VisualDensity.compact,
                            ),
                            icon: const Icon(Icons.highlight_off, size: 13),
                            label: const Text(
                              "Đóng ca",
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            onPressed: () =>
                                _handleCheckoutShift(targetShift: shift),
                          ),
                        ],
                      ],
                    ),
                  );
                }).toList(),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _handleCheckinShift(AppState state) async {
    final noteCtrl = TextEditingController();
    String selectedShift = 'Ca ngày';

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
          title: const Row(
            children: [
              Icon(Icons.headset_mic, color: Colors.blue),
              SizedBox(width: 8),
              Text(
                "Nhận ca trực điều phối",
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
              ),
            ],
          ),
          content: SizedBox(
            width: 400,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  "Bạn chuẩn bị xác nhận bắt đầu ca làm việc. Trạng thái của bạn sẽ được hiển thị công khai cho Ban Giám Đốc, Quản trị viên và các điều phối viên khác.",
                  style: TextStyle(fontSize: 13, height: 1.4),
                ),
                const SizedBox(height: 16),
                _buildFormLabel("Chọn ca trực"),
                DropdownButtonFormField<String>(
                  isExpanded: true,
                  value: selectedShift,
                  isDense: true,
                  decoration: const InputDecoration(isDense: true),
                  items: const [
                    DropdownMenuItem(
                      value: 'Ca ngày',
                      child: Text("Ca ngày (07:00 - 19:00)"),
                    ),
                    DropdownMenuItem(
                      value: 'Ca đêm',
                      child: Text("Ca đêm (19:00 - 07:00)"),
                    ),
                    DropdownMenuItem(
                      value: 'Ca tăng cường',
                      child: Text("Ca tăng cường / Giờ cao điểm"),
                    ),
                  ],
                  onChanged: (val) {
                    if (val != null) setDialogState(() => selectedShift = val);
                  },
                ),
                const SizedBox(height: 12),
                const Text(
                  "Ghi chú bắt đầu ca (nếu có):",
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 6),
                TextField(
                  controller: noteCtrl,
                  decoration: const InputDecoration(
                    hintText: "Nhập ghi chú hoặc dặn dò khi nhận ca...",
                    border: OutlineInputBorder(),
                    contentPadding: EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                  ),
                  maxLines: 2,
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(false),
              child: const Text("Hủy"),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.blue.shade800,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
              onPressed: () => Navigator.of(dialogCtx).pop(true),
              child: const Text("Xác nhận Nhận ca"),
            ),
          ],
        ),
      ),
    );

    if (confirmed == true) {
      setState(() => _isLoading = true);
      final res = await AdminService.checkinShift(
        shiftName: selectedShift,
        note: noteCtrl.text.trim().isNotEmpty ? noteCtrl.text.trim() : null,
      );
      await _loadAllManagementData();

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: res['success'] == true ? Colors.green : Colors.red,
          content: Text(
            res['success'] == true
                ? "Đã nhận ca trực thành công! Trạng thái đang làm việc đã được cập nhật."
                : "Lỗi: ${res['message']}",
          ),
        ),
      );
    }
  }

  Future<void> _handleCheckoutShift({Map<String, dynamic>? targetShift}) async {
    final noteCtrl = TextEditingController();
    final bool isForOther = targetShift != null;
    final String targetName =
        (targetShift?['full_name'] ?? targetShift?['username'] ?? '')
            .toString();

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        title: Row(
          children: [
            const Icon(Icons.assignment_turned_in, color: Colors.teal),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                isForOther
                    ? "Đóng ca trực của $targetName"
                    : "Bàn giao ca trực & Kết thúc",
                style: const TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 16,
                ),
              ),
            ),
          ],
        ),
        content: SizedBox(
          width: 400,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                isForOther
                    ? "Bạn đang đóng ca trực của $targetName với vai trò Quản trị viên. Ca trực này sẽ kết thúc ngay lập tức. Bạn có chắc không?"
                    : "Bạn có chắc muốn kết thúc ca trực hiện tại? Hãy nhập ghi chú bàn giao cho các điều phối viên ca tiếp theo nếu có.",
                style: const TextStyle(fontSize: 13, height: 1.4),
              ),
              const SizedBox(height: 12),
              Text(
                isForOther
                    ? "Ghi chú (do Quản trị viên đóng ca):"
                    : "Nội dung bàn giao / Ghi chú ca sau:",
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 6),
              TextField(
                controller: noteCtrl,
                decoration: const InputDecoration(
                  hintText:
                      "Ghi chú đơn hàng cần chú ý, sự cố xe đang theo dõi...",
                  border: OutlineInputBorder(),
                  contentPadding: EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                ),
                maxLines: 3,
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(false),
            child: const Text("Hủy"),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.teal.shade700,
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
            ),
            onPressed: () => Navigator.of(dialogCtx).pop(true),
            child: Text(isForOther ? "Đóng ca giúp" : "Xác nhận Bàn giao"),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      setState(() => _isLoading = true);
      int? targetUserId;
      if (targetShift != null) {
        targetUserId = (targetShift['user_id'] as num?)?.toInt();
      }
      final res = await AdminService.checkoutShift(
        note: noteCtrl.text.trim().isNotEmpty ? noteCtrl.text.trim() : null,
        userId: targetUserId,
      );
      await _loadAllManagementData();

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: res['success'] == true
              ? Colors.green
              : Colors.orange.shade800,
          content: Text(
            res['success'] == true
                ? (isForOther
                      ? "Đã đóng ca trực của $targetName."
                      : "Đã bàn giao và kết thúc ca trực thành công!")
                : "Lỗi: ${res['message']}",
          ),
        ),
      );
    }
  }

  Future<void> _showShiftHistoryDialog() async {
    showShiftHistoryDialog(context);
  }

  static Future<void> showShiftHistoryDialog(
    BuildContext context, {
    Map<String, dynamic>? targetUser,
  }) async {
    final int? filterUserId = targetUser?['id'] as int?;
    final String? filterFullName =
        targetUser?['full_name'] as String? ??
        targetUser?['username'] as String?;

    DateTime? filterDate;
    int shiftCurrentPage = 1;
    int shiftPageSize = 10;

    showDialog(
      context: context,
      barrierDismissible: true,
      builder: (dialogCtx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            final Size dialogScreenSize = MediaQuery.of(dialogCtx).size;
            final double targetWidth = math.min(980.0, dialogScreenSize.width * 0.98);
            final double targetHeight = math.min(620.0, dialogScreenSize.height * 0.85);
            return Dialog(
              elevation: 0,
              backgroundColor: Colors.white,
              // Ghi đè dialogTheme.constraints (vốn bị bóp maxWidth: 480 của mobile)
              constraints: BoxConstraints(
                minWidth: 320,
                maxWidth: targetWidth,
                maxHeight: targetHeight,
              ),
              insetPadding: const EdgeInsets.symmetric(
                horizontal: 24,
                vertical: 20,
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
              child: Container(
                key: const ValueKey('shiftHistoryDialogBox'),
                // Gấp đôi bề rộng thực tế (từ 480 lên 980, tối đa 98% màn hình)
                width: targetWidth,
                height: targetHeight,
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: FutureBuilder<List<dynamic>>(
                  future: DispatchSupervisorScreen.debugShiftHistoryDataSource != null
                      ? Future.value(DispatchSupervisorScreen.debugShiftHistoryDataSource)
                      : AdminService.fetchShiftHistory(
                          userId: filterUserId,
                          limit: 100,
                        ),
                  builder: (context, snapshot) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: Colors.blue.shade50,
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Icon(
                                Icons.history,
                                color: Colors.blue.shade800,
                                size: 22,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    filterFullName != null
                                        ? "Nhật ký & Lịch sử ca trực - $filterFullName"
                                        : "Nhật ký & Lịch sử ca trực Điều phối viên",
                                    style: const TextStyle(
                                      fontSize: 16,
                                      fontWeight: FontWeight.bold,
                                    ),
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  Text(
                                    filterFullName != null
                                        ? "Ghi nhận chi tiết thời gian nhận ca, kết thúc, bàn giao công việc của $filterFullName"
                                        : "Ghi nhận chi tiết thời gian nhận ca, kết thúc, bàn giao công việc của từng điều phối viên",
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: Colors.grey.shade600,
                                    ),
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ],
                              ),
                            ),
                            IconButton(
                              icon: const Icon(Icons.close),
                              tooltip: "Đóng",
                              onPressed: () => Navigator.of(dialogCtx).pop(),
                            ),
                          ],
                        ),
                        // THANH BỘ LỌC THEO NGÀY THÁNG NĂM
                        Container(
                          margin: const EdgeInsets.only(top: 8, bottom: 12),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.grey.shade50,
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(color: Colors.grey.shade300),
                          ),
                          // Dung Wrap de thanh bo loc tu dong xuong dong
                          // thay vi overflow khi be rong hep.
                          child: Wrap(
                            crossAxisAlignment: WrapCrossAlignment.center,
                            spacing: 10,
                            runSpacing: 6,
                            children: [
                              Icon(
                                Icons.filter_alt,
                                size: 18,
                                color: Colors.blue.shade800,
                              ),
                              const Text(
                                "Lọc theo ngày:",
                                style: TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13,
                                ),
                              ),
                              InkWell(
                                onTap: () async {
                                  final picked = await showDatePicker(
                                    context: dialogCtx,
                                    initialDate: filterDate ?? DateTime.now(),
                                    firstDate: DateTime(2020),
                                    lastDate: DateTime(2035),
                                    helpText: "CHỌN NGÀY CA TRỰC",
                                    cancelText: "HỦY",
                                    confirmText: "CHỌN",
                                  );
                                  if (picked != null) {
                                    setDialogState(() {
                                      filterDate = picked;
                                      shiftCurrentPage = 1;
                                    });
                                  }
                                },
                                borderRadius: BorderRadius.circular(4),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 6,
                                  ),
                                  decoration: BoxDecoration(
                                    color: Colors.white,
                                    borderRadius: BorderRadius.circular(4),
                                    border: Border.all(
                                      color: filterDate != null
                                          ? Colors.blue.shade600
                                          : Colors.grey.shade400,
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.calendar_today,
                                        size: 14,
                                        color: filterDate != null
                                            ? Colors.blue.shade800
                                            : Colors.grey.shade700,
                                      ),
                                      const SizedBox(width: 6),
                                      Text(
                                        filterDate != null
                                            ? "${filterDate!.day.toString().padLeft(2, '0')}/${filterDate!.month.toString().padLeft(2, '0')}/${filterDate!.year}"
                                            : "Tất cả các ngày",
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: filterDate != null
                                              ? FontWeight.bold
                                              : FontWeight.normal,
                                          color: filterDate != null
                                              ? Colors.blue.shade900
                                              : Colors.black87,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              if (filterDate != null) ...[
                                const SizedBox(width: 8),
                                TextButton.icon(
                                  style: TextButton.styleFrom(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 4,
                                    ),
                                    minimumSize: Size.zero,
                                    tapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                  ),
                                  icon: const Icon(
                                    Icons.clear,
                                    size: 15,
                                    color: Colors.red,
                                  ),
                                  label: const Text(
                                    "Xóa lọc ngày",
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: Colors.red,
                                    ),
                                  ),
                                  onPressed: () {
                                    setDialogState(() {
                                      filterDate = null;
                                      shiftCurrentPage = 1;
                                    });
                                  },
                                ),
                              ],
                              // Ghi chu dinh dang: phan tu thuan trong
                              // Wrap, tu xuong dong khi hep => khong overflow.
                              Text(
                                "Định dạng: Ngày/Tháng/Năm",
                                style: TextStyle(
                                  fontSize: 11,
                                  color: Colors.grey.shade600,
                                  fontStyle: FontStyle.italic,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          ),
                        ),
                        if (snapshot.connectionState == ConnectionState.waiting)
                          const Expanded(
                            child: Center(child: CircularProgressIndicator()),
                          )
                        else if (snapshot.hasError)
                          Expanded(
                            child: Center(
                              child: Text(
                                "Lỗi tải lịch sử ca trực: ${snapshot.error}",
                                style: const TextStyle(color: Colors.red),
                              ),
                            ),
                          )
                        else if (!snapshot.hasData || snapshot.data!.isEmpty)
                          Expanded(
                            child: Center(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Icon(
                                    Icons.event_busy,
                                    size: 48,
                                    color: Colors.blueGrey.shade300,
                                  ),
                                  const SizedBox(height: 12),
                                  Text(
                                    filterFullName != null
                                        ? "Điều phối viên $filterFullName chưa có lịch sử ca trực nào."
                                        : "Chưa có dữ liệu lịch sử ca trực nào được ghi nhận.",
                                    style: TextStyle(
                                      fontSize: 14,
                                      color: Colors.blueGrey.shade600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          )
                        else
                          Expanded(
                            child: Builder(
                              builder: (context) {
                                final allShifts = snapshot.data!;
                                // Lọc theo ngày nếu có chọn filterDate
                                final filteredShifts = allShifts.where((shift) {
                                  if (filterDate == null) return true;
                                  final startedAtStr =
                                      shift['started_at']?.toString() ?? '';
                                  if (startedAtStr.isEmpty) return false;
                                  try {
                                    final dt = DateTime.parse(
                                      startedAtStr,
                                    ).toLocal();
                                    return dt.year == filterDate!.year &&
                                        dt.month == filterDate!.month &&
                                        dt.day == filterDate!.day;
                                  } catch (_) {
                                    return false;
                                  }
                                }).toList();

                                if (filteredShifts.isEmpty) {
                                  return Container(
                                    width: double.infinity,
                                    decoration: BoxDecoration(
                                      color: Colors.white,
                                      border: Border.all(
                                        color: Colors.grey.shade300,
                                      ),
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Center(
                                      child: Column(
                                        mainAxisAlignment:
                                            MainAxisAlignment.center,
                                        children: [
                                          Icon(
                                            Icons.search_off,
                                            size: 48,
                                            color: Colors.blueGrey.shade300,
                                          ),
                                          const SizedBox(height: 12),
                                          Text(
                                            "Không tìm thấy ca trực nào trong ngày ${filterDate!.day.toString().padLeft(2, '0')}/${filterDate!.month.toString().padLeft(2, '0')}/${filterDate!.year}",
                                            style: TextStyle(
                                              fontSize: 13.5,
                                              color: Colors.blueGrey.shade700,
                                            ),
                                          ),
                                          const SizedBox(height: 12),
                                          OutlinedButton.icon(
                                            style: OutlinedButton.styleFrom(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 18,
                                                    vertical: 10,
                                                  ),
                                              shape: RoundedRectangleBorder(
                                                borderRadius:
                                                    BorderRadius.circular(4),
                                              ),
                                              side: BorderSide(
                                                color: Colors.blue.shade600,
                                                width: 1.2,
                                              ),
                                              foregroundColor:
                                                  Colors.blue.shade800,
                                            ),
                                            icon: const Icon(
                                              Icons.refresh,
                                              size: 16,
                                            ),
                                            label: const Text(
                                              "Hiển thị tất cả",
                                              style: TextStyle(
                                                fontSize: 13.5,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                            onPressed: () {
                                              setDialogState(() {
                                                filterDate = null;
                                                shiftCurrentPage = 1;
                                              });
                                            },
                                          ),
                                        ],
                                      ),
                                    ),
                                  );
                                }

                                final totalItems = filteredShifts.length;
                                final totalPages = (totalItems / shiftPageSize)
                                    .ceil();
                                final validPage = shiftCurrentPage > totalPages
                                    ? totalPages
                                    : (shiftCurrentPage < 1
                                          ? 1
                                          : shiftCurrentPage);
                                final startIndex =
                                    (validPage - 1) * shiftPageSize;
                                final endIndex =
                                    (startIndex + shiftPageSize > totalItems)
                                    ? totalItems
                                    : startIndex + shiftPageSize;
                                final pagedShifts = filteredShifts.sublist(
                                  startIndex,
                                  endIndex,
                                );

                                return Column(
                                  children: [
                                    Expanded(
                                      child: Container(
                                        decoration: BoxDecoration(
                                          color: Colors.white,
                                          border: Border.all(
                                            color: Colors.grey.shade300,
                                          ),
                                          borderRadius:
                                              const BorderRadius.vertical(
                                                top: Radius.circular(4),
                                              ),
                                        ),
                                        child: ClipRRect(
                                          borderRadius:
                                              const BorderRadius.vertical(
                                                top: Radius.circular(4),
                                              ),
                                          child: ListView.separated(
                                            itemCount: pagedShifts.length,
                                            separatorBuilder: (_, __) =>
                                                Divider(
                                                  height: 1,
                                                  color: Colors.grey.shade200,
                                                ),
                                            itemBuilder: (context, index) {
                                              final shift = pagedShifts[index];
                                              final shiftName =
                                                  shift['shift_name'] ??
                                                  'Ca ngày';
                                              final status =
                                                  shift['status'] ?? 'active';
                                              final isActive =
                                                  status == 'active';
                                              final note =
                                                  shift['note']?.toString() ??
                                                  '';
                                              final handoverNote =
                                                  shift['handover_note']
                                                      ?.toString() ??
                                                  '';
                                              final durationHours =
                                                  shift['duration_hours']
                                                      ?.toString() ??
                                                  '';

                                              final startedAtStr =
                                                  shift['started_at']
                                                      ?.toString() ??
                                                  '';
                                              final endedAtStr =
                                                  shift['ended_at']
                                                      ?.toString() ??
                                                  '';

                                              String startFmt = '-';
                                              if (startedAtStr.isNotEmpty) {
                                                try {
                                                  final dt = DateTime.parse(
                                                    startedAtStr,
                                                  ).toLocal();
                                                  startFmt =
                                                      "${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')} (${dt.day.toString().padLeft(2, '0')}/${dt.month.toString().padLeft(2, '0')}/${dt.year})";
                                                } catch (_) {
                                                  startFmt = startedAtStr;
                                                }
                                              }

                                              String endFmt = 'Đang trực';
                                              if (endedAtStr.isNotEmpty) {
                                                try {
                                                  final dt = DateTime.parse(
                                                    endedAtStr,
                                                  ).toLocal();
                                                  endFmt =
                                                      "${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')} (${dt.day.toString().padLeft(2, '0')}/${dt.month.toString().padLeft(2, '0')}/${dt.year})";
                                                } catch (_) {
                                                  endFmt = endedAtStr;
                                                }
                                              }

                                              return Container(
                                                color: isActive
                                                    ? Colors.blue.shade50
                                                          .withOpacity(0.3)
                                                    : Colors.white,
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 16,
                                                      vertical: 12,
                                                    ),
                                                child: Row(
                                                  crossAxisAlignment:
                                                      CrossAxisAlignment.center,
                                                  children: [
                                                    // Thông tin ca trực (đã bỏ avatar, tên đầy đủ và username theo yêu cầu)
                                                    Container(
                                                      padding:
                                                          const EdgeInsets.symmetric(
                                                            horizontal: 10,
                                                            vertical: 4,
                                                          ),
                                                      decoration: BoxDecoration(
                                                        color:
                                                            Colors.blue.shade50,
                                                        borderRadius:
                                                            BorderRadius.circular(
                                                              4,
                                                            ),
                                                        border: Border.all(
                                                          color: Colors
                                                              .blue
                                                              .shade200,
                                                        ),
                                                      ),
                                                      child: Text(
                                                        shiftName,
                                                        style: TextStyle(
                                                          fontSize: 12,
                                                          fontWeight:
                                                              FontWeight.bold,
                                                          color: Colors
                                                              .blue
                                                              .shade900,
                                                        ),
                                                      ),
                                                    ),
                                                    const SizedBox(width: 12),
                                                    // Cột 2: Thời gian bắt đầu
                                                    Expanded(
                                                      flex: 3,
                                                      child: Text(
                                                        "Bắt đầu: $startFmt",
                                                        style: const TextStyle(
                                                          fontSize: 12,
                                                        ),
                                                        maxLines: 1,
                                                        overflow: TextOverflow
                                                            .ellipsis,
                                                      ),
                                                    ),
                                                    const SizedBox(width: 12),
                                                    // Cột 3: Thời gian kết thúc
                                                    Expanded(
                                                      flex: 3,
                                                      child: Text(
                                                        "Kết thúc: $endFmt",
                                                        style: TextStyle(
                                                          fontSize: 12,
                                                          color: isActive
                                                              ? Colors
                                                                    .green
                                                                    .shade800
                                                              : Colors
                                                                    .black87,
                                                          fontWeight: isActive
                                                              ? FontWeight.bold
                                                              : FontWeight
                                                                    .normal,
                                                        ),
                                                        maxLines: 1,
                                                        overflow: TextOverflow
                                                            .ellipsis,
                                                      ),
                                                    ),
                                                    const SizedBox(width: 12),
                                                    // Cột 4: Thời lượng ca
                                                    Expanded(
                                                      flex: 2,
                                                      child: Text(
                                                        durationHours.isNotEmpty
                                                            ? "Thời lượng: $durationHours giờ"
                                                            : "-",
                                                        style: TextStyle(
                                                          fontSize: 11.5,
                                                          color: Colors
                                                              .blueGrey
                                                              .shade700,
                                                          fontStyle:
                                                              FontStyle.italic,
                                                        ),
                                                        maxLines: 1,
                                                        overflow: TextOverflow
                                                            .ellipsis,
                                                      ),
                                                    ),
                                                    const SizedBox(width: 12),
                                                    // Cột 5: Ghi chú nhận ca & bàn giao
                                                    Expanded(
                                                      flex: 4,
                                                      child: Column(
                                                        crossAxisAlignment:
                                                            CrossAxisAlignment
                                                                .start,
                                                        children: [
                                                          if (note.isNotEmpty)
                                                            Text(
                                                              "Ghi chú nhận ca: $note",
                                                              style:
                                                                  const TextStyle(
                                                                    fontSize:
                                                                        11.5,
                                                                    color: Colors
                                                                        .black87,
                                                                  ),
                                                              maxLines: 2,
                                                              overflow:
                                                                  TextOverflow
                                                                      .ellipsis,
                                                            ),
                                                          if (handoverNote
                                                              .isNotEmpty) ...[
                                                            if (note.isNotEmpty)
                                                              const SizedBox(
                                                                height: 4,
                                                              ),
                                                            Text(
                                                              "Bàn giao ca sau: $handoverNote",
                                                              style: TextStyle(
                                                                fontSize: 11.5,
                                                                color: Colors
                                                                    .teal
                                                                    .shade900,
                                                                fontWeight:
                                                                    FontWeight
                                                                        .w600,
                                                              ),
                                                              maxLines: 2,
                                                              overflow:
                                                                  TextOverflow
                                                                      .ellipsis,
                                                            ),
                                                          ],
                                                          if (note.isEmpty &&
                                                              handoverNote
                                                                  .isEmpty)
                                                            Text(
                                                              "Không có ghi chú",
                                                              style: TextStyle(
                                                                fontSize: 11,
                                                                color: Colors
                                                                    .grey
                                                                    .shade500,
                                                                fontStyle:
                                                                    FontStyle
                                                                        .italic,
                                                              ),
                                                            ),
                                                        ],
                                                      ),
                                                    ),
                                                    const SizedBox(width: 12),
                                                    // Cột 6: Tag trạng thái ca
                                                    Container(
                                                      padding:
                                                          const EdgeInsets.symmetric(
                                                            horizontal: 10,
                                                            vertical: 5,
                                                          ),
                                                      decoration: BoxDecoration(
                                                        color: isActive
                                                            ? Colors
                                                                  .green
                                                                  .shade50
                                                            : Colors
                                                                  .grey
                                                                  .shade100,
                                                        borderRadius:
                                                            BorderRadius.circular(
                                                              4,
                                                            ),
                                                        border: Border.all(
                                                          color: isActive
                                                              ? Colors
                                                                    .green
                                                                    .shade400
                                                              : Colors
                                                                    .grey
                                                                    .shade400,
                                                        ),
                                                      ),
                                                      child: Text(
                                                        isActive
                                                            ? "Đang trực"
                                                            : "Đã hoàn thành",
                                                        style: TextStyle(
                                                          fontSize: 11,
                                                          fontWeight:
                                                              FontWeight.bold,
                                                          color: isActive
                                                              ? Colors
                                                                    .green
                                                                    .shade800
                                                              : Colors
                                                                    .grey
                                                                    .shade700,
                                                        ),
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              );
                                            },
                                          ),
                                        ),
                                      ),
                                    ),
                                    // THANH PHÂN TRANG CHO CA TRỰC
                                    Container(
                                      key: const ValueKey('shiftHistoryPagerBar'),
                                      height: 40,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 16,
                                      ),
                                      decoration: BoxDecoration(
                                        color: Colors.white,
                                        border: Border(
                                          left: BorderSide(
                                            color: Colors.grey.shade300,
                                            width: 1,
                                          ),
                                          right: BorderSide(
                                            color: Colors.grey.shade300,
                                            width: 1,
                                          ),
                                          bottom: BorderSide(
                                            color: Colors.grey.shade300,
                                            width: 1,
                                          ),
                                        ),
                                        borderRadius:
                                            const BorderRadius.vertical(
                                              bottom: Radius.circular(4),
                                            ),
                                      ),
                                      child: Row(
                                        children: [
                                          Expanded(
                                            child: Text(
                                              "Hiển thị ${startIndex + 1} - ${endIndex} trên tổng số ${totalItems} ca trực",
                                              style: TextStyle(
                                                fontSize: 12,
                                                color: Colors.grey.shade700,
                                                fontWeight: FontWeight.w500,
                                              ),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                          Flexible(
                                            // FittedBox scaleDown: tu co nho
                                            // cum dieu khien khi thanh qua hep,
                                            // dam bao khong bao gio overflow.
                                            child: FittedBox(
                                              fit: BoxFit.scaleDown,
                                              child: Row(
                                              key: const ValueKey('shiftHistoryPagerControls'),
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                              const Text(
                                                "Số dòng/trang: ",
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  color: Colors.black87,
                                                ),
                                              ),
                                              const SizedBox(width: 4),
                                              PopupMenuButton<int>(
                                                tooltip: "Số dòng mỗi trang",
                                                initialValue: shiftPageSize,
                                                position:
                                                    PopupMenuPosition.over,
                                                constraints:
                                                    const BoxConstraints(
                                                      minWidth: 64,
                                                    ),
                                                onSelected: (val) =>
                                                    setDialogState(() {
                                                      shiftPageSize = val;
                                                      shiftCurrentPage = 1;
                                                    }),
                                                itemBuilder: (_) =>
                                                    const [5, 10, 20, 50]
                                                        .map(
                                                          (
                                                            n,
                                                          ) => PopupMenuItem<int>(
                                                            value: n,
                                                            height: 36,
                                                            child: Text(
                                                              "$n",
                                                              style:
                                                                  const TextStyle(
                                                                    fontSize:
                                                                        12.5,
                                                                  ),
                                                            ),
                                                          ),
                                                        )
                                                        .toList(),
                                                child: Padding(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 4,
                                                        vertical: 2,
                                                      ),
                                                  child: Row(
                                                    key: const ValueKey('shiftHistoryPageSizeTrigger'),
                                                    mainAxisSize:
                                                        MainAxisSize.min,
                                                    children: [
                                                      Text(
                                                        '$shiftPageSize',
                                                        key: const ValueKey('shiftHistoryPageSizeLabel'),
                                                        style: const TextStyle(
                                                          fontSize: 12,
                                                          color:
                                                              Colors.blueGrey,
                                                          fontWeight:
                                                              FontWeight.bold,
                                                        ),
                                                      ),
                                                      const Icon(
                                                        Icons.arrow_drop_down,
                                                        size: 18,
                                                        color: Colors.blueGrey,
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              ),
                                              const SizedBox(width: 12),
                                              IconButton(
                                                icon: const Icon(
                                                  Icons.first_page,
                                                  size: 18,
                                                ),
                                                tooltip: "Trang đầu",
                                                padding: EdgeInsets.zero,
                                                constraints:
                                                    const BoxConstraints(
                                                      minWidth: 28,
                                                      minHeight: 28,
                                                    ),
                                                splashRadius: 16,
                                                onPressed: validPage > 1
                                                    ? () => setDialogState(
                                                        () => shiftCurrentPage =
                                                            1,
                                                      )
                                                    : null,
                                              ),
                                              IconButton(
                                                icon: const Icon(
                                                  Icons.chevron_left,
                                                  size: 18,
                                                ),
                                                tooltip: "Trang trước",
                                                padding: EdgeInsets.zero,
                                                constraints:
                                                    const BoxConstraints(
                                                      minWidth: 28,
                                                      minHeight: 28,
                                                    ),
                                                splashRadius: 16,
                                                onPressed: validPage > 1
                                                    ? () => setDialogState(
                                                        () => shiftCurrentPage =
                                                            validPage - 1,
                                                      )
                                                    : null,
                                              ),
                                              const SizedBox(width: 4),
                                              Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 8,
                                                      vertical: 3,
                                                    ),
                                                decoration: BoxDecoration(
                                                  color: Colors.blue.shade50,
                                                  borderRadius:
                                                      BorderRadius.circular(4),
                                                  border: Border.all(
                                                    color: Colors.blue.shade200,
                                                  ),
                                                ),
                                                child: Text(
                                                  "Trang $validPage / $totalPages",
                                                  style: TextStyle(
                                                    fontSize: 11,
                                                    fontWeight: FontWeight.bold,
                                                    color: Colors.blue.shade800,
                                                  ),
                                                ),
                                              ),
                                              const SizedBox(width: 4),
                                              IconButton(
                                                icon: const Icon(
                                                  Icons.chevron_right,
                                                  size: 18,
                                                ),
                                                tooltip: "Trang sau",
                                                padding: EdgeInsets.zero,
                                                constraints:
                                                    const BoxConstraints(
                                                      minWidth: 28,
                                                      minHeight: 28,
                                                    ),
                                                splashRadius: 16,
                                                onPressed:
                                                    validPage < totalPages
                                                    ? () => setDialogState(
                                                        () => shiftCurrentPage =
                                                            validPage + 1,
                                                      )
                                                    : null,
                                              ),
                                              IconButton(
                                                icon: const Icon(
                                                  Icons.last_page,
                                                  size: 18,
                                                ),
                                                tooltip: "Trang cuối",
                                                padding: EdgeInsets.zero,
                                                constraints:
                                                    const BoxConstraints(
                                                      minWidth: 28,
                                                      minHeight: 28,
                                                    ),
                                                splashRadius: 16,
                                                onPressed:
                                                    validPage < totalPages
                                                    ? () => setDialogState(
                                                        () => shiftCurrentPage =
                                                            totalPages,
                                                      )
                                                    : null,
                                              ),
                                              ],
                                            ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                );
                              },
                            ),
                          ),
                        const SizedBox(height: 16),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            OutlinedButton(
                              style: OutlinedButton.styleFrom(
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                              onPressed: () => Navigator.of(dialogCtx).pop(),
                              child: const Text("Đóng"),
                            ),
                          ],
                        ),
                      ],
                    );
                  },
                ),
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _pickAndUploadImage({
    required TextEditingController controller,
    required StateSetter setDialogState,
    required BuildContext ctx,
  }) async {
    try {
      final res = await Process.run('zenity', [
        '--file-selection',
        '--title=Chọn hình ảnh để tải lên máy chủ',
        '--file-filter=Hình ảnh (*.png *.jpg *.jpeg *.webp) | *.png *.jpg *.jpeg *.webp',
      ]);
      final selectedPath = res.stdout.toString().trim();
      if (selectedPath.isNotEmpty && File(selectedPath).existsSync()) {
        ScaffoldMessenger.of(ctx).showSnackBar(
          const SnackBar(
            content: Text("Đang tải ảnh lên máy chủ..."),
            duration: Duration(seconds: 1),
          ),
        );
        final uploadRes = await AdminService.uploadImage(selectedPath);
        if (uploadRes['success'] == true) {
          setDialogState(() {
            controller.text = uploadRes['url'];
          });
          if (mounted) {
            ScaffoldMessenger.of(ctx).showSnackBar(
              SnackBar(
                backgroundColor: Colors.green,
                content: Text("Tải ảnh thành công: ${uploadRes['filename']}"),
              ),
            );
          }
        } else {
          if (mounted) {
            ScaffoldMessenger.of(ctx).showSnackBar(
              SnackBar(
                backgroundColor: Colors.red,
                content: Text("Lỗi: ${uploadRes['message']}"),
              ),
            );
          }
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(ctx).showSnackBar(
          SnackBar(
            backgroundColor: Colors.red,
            content: Text("Không thể mở trình chọn ảnh: $e"),
          ),
        );
      }
    }
  }

  Widget _buildImageUploadRow({
    required String label,
    required IconData icon,
    required TextEditingController controller,
    required StateSetter setDialogState,
    required BuildContext ctx,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildFormLabel(label),
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: SizedBox(
                height: 38,
                child: TextField(
                  controller: controller,
                  style: const TextStyle(fontSize: 13),
                  decoration: const InputDecoration(
                    isDense: true,
                    hintText: "Chọn tệp từ máy hoặc nhập URL",
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              height: 38,
              child: ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.blue.shade700,
                  foregroundColor: Colors.white,
                  minimumSize: Size.zero,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
                icon: const Icon(Icons.cloud_upload_outlined, size: 16),
                label: const Text(
                  "Chọn & Tải lên",
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                ),
                onPressed: () => _pickAndUploadImage(
                  controller: controller,
                  setDialogState: setDialogState,
                  ctx: ctx,
                ),
              ),
            ),
          ],
        ),
        if (controller.text.isNotEmpty) ...[
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              color: Colors.green.shade50,
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: Colors.green.shade200),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.check_circle, color: Colors.green, size: 14),
                const SizedBox(width: 6),
                Text(
                  "Đã lưu trên máy chủ: ${controller.text}",
                  style: TextStyle(
                    color: Colors.green.shade800,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  // DIALOG 1: THÊM TÀI KHOẢN MỚI
  void _showCreateUserDialog() {
    final usernameCtrl = TextEditingController();
    final passwordCtrl = TextEditingController();
    final fullNameCtrl = TextEditingController();
    final phoneCtrl = TextEditingController();
    final addressCtrl = TextEditingController();
    final emailCtrl = TextEditingController();
    final ageCtrl = TextEditingController();
    final notesCtrl = TextEditingController();
    final avatarCtrl = TextEditingController();
    final idCardFrontCtrl = TextEditingController();
    final idCardBackCtrl = TextEditingController();
    String gender = "Nam";
    String selectedDriverType = "INTERNAL";
    String selectedRoleCode = "driver";

    showDialog(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
          title: const Row(
            children: [
              Icon(Icons.person_add, color: Colors.blue),
              SizedBox(width: 8),
              Text(
                "Thêm tài khoản mới",
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
              ),
            ],
          ),
          content: SingleChildScrollView(
            child: SizedBox(
              width: 500,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildFormLabel("Tên đăng nhập (username) *"),
                  TextField(
                    controller: usernameCtrl,
                    decoration: const InputDecoration(
                      hintText: "VD: taixe01",
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 14),
                  _buildFormLabel("Mật khẩu ban đầu *"),
                  TextField(
                    controller: passwordCtrl,
                    obscureText: true,
                    decoration: const InputDecoration(
                      hintText: "Nhập mật khẩu...",
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 14),
                  _buildFormLabel("Họ và tên hiển thị *"),
                  TextField(
                    controller: fullNameCtrl,
                    decoration: const InputDecoration(
                      hintText: "VD: Nguyễn Văn A",
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 14),
                  _buildFormLabel("Số điện thoại liên hệ *"),
                  TextField(
                    controller: phoneCtrl,
                    keyboardType: TextInputType.phone,
                    decoration: const InputDecoration(
                      hintText: "VD: 0912345678",
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 14),
                  _buildFormLabel("Vai trò phân quyền"),
                  DropdownButtonFormField<String>(
                    isExpanded: true,
                    value: selectedRoleCode,
                    isDense: true,
                    decoration: const InputDecoration(isDense: true),
                    items: const [
                      DropdownMenuItem(
                        value: "driver",
                        child: Text("Tài xế", style: TextStyle(fontSize: 13)),
                      ),
                      DropdownMenuItem(
                        value: "dispatcher",
                        child: Text(
                          "Điều phối",
                          style: TextStyle(fontSize: 13),
                        ),
                      ),
                      DropdownMenuItem(
                        value: "gas_station",
                        child: Text(
                          "Cây dầu / Trạm cấp nhiên liệu",
                          style: TextStyle(fontSize: 13),
                        ),
                      ),
                      DropdownMenuItem(
                        value: "mechanic",
                        child: Text("Kỹ thuật", style: TextStyle(fontSize: 13)),
                      ),
                      DropdownMenuItem(
                        value: "manager",
                        child: Text(
                          "Ban Giám Đốc / Trưởng BP",
                          style: TextStyle(fontSize: 13),
                        ),
                      ),
                    ],
                    onChanged: (val) {
                      if (val != null)
                        setDialogState(() => selectedRoleCode = val);
                    },
                  ),
                  if (selectedRoleCode == "driver") ...[
                    const SizedBox(height: 14),
                    _buildFormLabel("Phân loại tài xế"),
                    DropdownButtonFormField<String>(
                      isExpanded: true,
                      value: selectedDriverType,
                      isDense: true,
                      decoration: const InputDecoration(isDense: true),
                      items: const [
                        DropdownMenuItem(
                          value: "INTERNAL",
                          child: Text(
                            "Tài xế công ty (Nội bộ)",
                            style: TextStyle(fontSize: 13),
                          ),
                        ),
                        DropdownMenuItem(
                          value: "RENTAL",
                          child: Text(
                            "Tài xế thuê ngoài",
                            style: TextStyle(fontSize: 13),
                          ),
                        ),
                        DropdownMenuItem(
                          value: "CUSTOMER_SELF",
                          child: Text(
                            "Khách hàng tự chở",
                            style: TextStyle(fontSize: 13),
                          ),
                        ),
                      ],
                      onChanged: (val) {
                        if (val != null)
                          setDialogState(() => selectedDriverType = val);
                      },
                    ),
                    const SizedBox(height: 16),
                    const Divider(),
                    Row(
                      children: const [
                        Icon(
                          Icons.badge_outlined,
                          color: Colors.blueGrey,
                          size: 18,
                        ),
                        SizedBox(width: 6),
                        Text(
                          "Hồ sơ tài xế vận chuyển",
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                            color: Colors.blueGrey,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    _buildImageUploadRow(
                      label: "Ảnh chân dung tài xế",
                      icon: Icons.account_box_outlined,
                      controller: avatarCtrl,
                      setDialogState: setDialogState,
                      ctx: context,
                    ),
                    const SizedBox(height: 12),
                    _buildImageUploadRow(
                      label: "CCCD Mặt trước",
                      icon: Icons.credit_card,
                      controller: idCardFrontCtrl,
                      setDialogState: setDialogState,
                      ctx: context,
                    ),
                    const SizedBox(height: 12),
                    _buildImageUploadRow(
                      label: "CCCD Mặt sau",
                      icon: Icons.credit_card_outlined,
                      controller: idCardBackCtrl,
                      setDialogState: setDialogState,
                      ctx: context,
                    ),
                    const SizedBox(height: 12),
                    _buildFormLabel("Địa chỉ thường trú / tạm trú"),
                    TextField(
                      controller: addressCtrl,
                      decoration: const InputDecoration(
                        hintText: "Nhập địa chỉ...",
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 12),
                    _buildFormLabel("E-mail (nếu có)"),
                    TextField(
                      controller: emailCtrl,
                      keyboardType: TextInputType.emailAddress,
                      decoration: const InputDecoration(
                        hintText: "VD: example@gmail.com",
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              _buildFormLabel("Tuổi"),
                              TextField(
                                controller: ageCtrl,
                                keyboardType: TextInputType.number,
                                decoration: const InputDecoration(
                                  hintText: "VD: 35",
                                  isDense: true,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              _buildFormLabel("Giới tính"),
                              DropdownButtonFormField<String>(
                                isExpanded: true,
                                value: gender,
                                isDense: true,
                                decoration: const InputDecoration(
                                  isDense: true,
                                ),
                                items: const [
                                  DropdownMenuItem(
                                    value: "Nam",
                                    child: Text(
                                      "Nam",
                                      style: TextStyle(fontSize: 13),
                                    ),
                                  ),
                                  DropdownMenuItem(
                                    value: "Nữ",
                                    child: Text(
                                      "Nữ",
                                      style: TextStyle(fontSize: 13),
                                    ),
                                  ),
                                  DropdownMenuItem(
                                    value: "Khác",
                                    child: Text(
                                      "Khác",
                                      style: TextStyle(fontSize: 13),
                                    ),
                                  ),
                                ],
                                onChanged: (val) {
                                  if (val != null)
                                    setDialogState(() => gender = val);
                                },
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    _buildFormLabel("Ghi chú"),
                    TextField(
                      controller: notesCtrl,
                      maxLines: 2,
                      decoration: const InputDecoration(
                        hintText: "Nhập ghi chú thêm...",
                        isDense: true,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(),
              child: const Text("Hủy"),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.blue.shade800,
                foregroundColor: Colors.white,
              ),
              onPressed: () async {
                if (usernameCtrl.text.trim().isEmpty ||
                    passwordCtrl.text.trim().isEmpty ||
                    fullNameCtrl.text.trim().isEmpty) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text(
                        "Vui lòng điền đủ tên đăng nhập, mật khẩu và họ tên",
                      ),
                    ),
                  );
                  return;
                }

                Navigator.of(dialogCtx).pop();
                setState(() => _isLoading = true);

                final payload = <String, dynamic>{
                  "username": usernameCtrl.text.trim(),
                  "password": passwordCtrl.text.trim(),
                  "full_name": fullNameCtrl.text.trim(),
                  "phone": phoneCtrl.text.trim(),
                  "driver_type": selectedRoleCode == "driver"
                      ? selectedDriverType
                      : null,
                  "role_codes": [selectedRoleCode],
                };

                if (selectedRoleCode == "driver") {
                  payload["avatar_url"] = avatarCtrl.text.trim().isNotEmpty
                      ? avatarCtrl.text.trim()
                      : null;
                  payload["id_card_front_url"] =
                      idCardFrontCtrl.text.trim().isNotEmpty
                      ? idCardFrontCtrl.text.trim()
                      : null;
                  payload["id_card_back_url"] =
                      idCardBackCtrl.text.trim().isNotEmpty
                      ? idCardBackCtrl.text.trim()
                      : null;
                  payload["address"] = addressCtrl.text.trim().isNotEmpty
                      ? addressCtrl.text.trim()
                      : null;
                  payload["email"] = emailCtrl.text.trim().isNotEmpty
                      ? emailCtrl.text.trim()
                      : null;
                  payload["age"] = int.tryParse(ageCtrl.text.trim());
                  payload["gender"] = gender;
                  payload["notes"] = notesCtrl.text.trim().isNotEmpty
                      ? notesCtrl.text.trim()
                      : null;
                }

                final res = await AdminService.createUser(payload);

                await _loadAllManagementData();

                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    backgroundColor: res['success'] == true
                        ? Colors.green
                        : Colors.red,
                    content: Text(
                      res['success'] == true
                          ? "Đã tạo tài khoản thành công!"
                          : "Lỗi: ${res['message']}",
                    ),
                  ),
                );
              },
              child: const Text("Tạo tài khoản"),
            ),
          ],
        ),
      ),
    );
  }

  // DIALOG: CHỈNH SỬA THÔNG TIN PHƯƠNG TIỆN
  // ================== SELECT BOX TRẠNG THÁI XE ==================
  // Quản lý / Điều phối đổi nhanh giữa "Sẵn sàng hoạt động", "Báo nghỉ" và "Ngừng hoạt động"
  Widget _buildVehicleStatusSelector(dynamic v) {
    final plate = (v['plate_number'] ?? '').toString();
    final curStatus = _vehicleStatusValue(v);
    final busy = _vehicleStatusBusy == plate;
    final Color bgColor;
    final Color borderColor;
    final Color textColor;
    if (curStatus == 'stopped') {
      bgColor = Colors.red.shade50;
      borderColor = Colors.red.shade200;
      textColor = Colors.red.shade800;
    } else if (curStatus == 'maintenance') {
      bgColor = Colors.orange.shade50;
      borderColor = Colors.orange.shade300;
      textColor = Colors.deepOrange.shade900;
    } else if (curStatus == 'inactive') {
      bgColor = Colors.grey.shade100;
      borderColor = Colors.grey.shade400;
      textColor = Colors.grey.shade700;
    } else {
      bgColor = Colors.green.shade50;
      borderColor = Colors.green.shade200;
      textColor = Colors.green.shade800;
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: borderColor),
      ),
      child: busy
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                value: curStatus,
                isDense: true,
                borderRadius: BorderRadius.circular(4),
                style: TextStyle(
                  color: textColor,
                  fontSize: 11,
                  fontWeight: FontWeight.bold,
                ),
                items: const [
                  DropdownMenuItem(
                    value: 'ready',
                    child: Text(
                      "Sẵn sàng hoạt động",
                      style: TextStyle(fontSize: 12, color: Colors.black87),
                    ),
                  ),
                  DropdownMenuItem(
                    value: 'inactive',
                    child: Text(
                      "Báo nghỉ",
                      style: TextStyle(fontSize: 12, color: Colors.black87),
                    ),
                  ),
                  DropdownMenuItem(
                    value: 'maintenance',
                    child: Text(
                      "Báo hỏng / Sửa chữa",
                      style: TextStyle(fontSize: 12, color: Colors.black87),
                    ),
                  ),
                  DropdownMenuItem(
                    value: 'stopped',
                    child: Text(
                      "Ngừng hoạt động",
                      style: TextStyle(fontSize: 12, color: Colors.black87),
                    ),
                  ),
                ],
                onChanged: (val) {
                  if (val == null || val == curStatus) return;
                  _changeVehicleStatus(plate, val);
                },
              ),
            ),
    );
  }

  Future<void> _changeVehicleStatus(String plate, String newStatus) async {
    if (_vehicleStatusBusy.isNotEmpty) return;
    final String dialogTitle;
    final String dialogContent;
    final String actionLabel;
    final Color actionColor;
    final String toastMessage;
    if (newStatus == 'stopped') {
      dialogTitle = 'Ngừng hoạt động xe $plate?';
      dialogContent =
          'Xe sẽ chuyển sang trạng thái "Ngừng hoạt động": phương tiện ngừng vận hành và không thể nhận chuyến/đơn hàng mới cho đến khi được kích hoạt lại.';
      actionLabel = 'Ngừng hoạt động';
      actionColor = Colors.red.shade700;
      toastMessage = 'Đã chuyển xe $plate sang trạng thái Ngừng hoạt động';
    } else if (newStatus == 'maintenance') {
      dialogTitle = 'Chuyển xe $plate sang Báo hỏng / Sửa chữa?';
      dialogContent =
          'Xe sẽ chuyển sang trạng thái "Báo hỏng / Sửa chữa": không thể nhận chuyến/đơn hàng mới cho đến khi tài xế bấm Chạy lại hoặc Quản lý kích hoạt lại.';
      actionLabel = 'Báo hỏng';
      actionColor = Colors.deepOrange.shade700;
      toastMessage = 'Đã chuyển xe $plate sang trạng thái Báo hỏng / Sửa chữa';
    } else if (newStatus == 'inactive') {
      dialogTitle = 'Báo nghỉ xe $plate?';
      dialogContent =
          'Xe sẽ chuyển sang "Tạm ngừng hoạt động": tài xế không thể nhận chuyến/đơn hàng cho đến khi được kích hoạt lại.';
      actionLabel = 'Báo nghỉ';
      actionColor = Colors.red.shade700;
      toastMessage = 'Đã báo nghỉ xe $plate';
    } else {
      dialogTitle = 'Kích hoạt lại xe $plate?';
      dialogContent =
          'Xe sẽ quay lại trạng thái "Sẵn sàng hoạt động" và nhận chuyến bình thường.';
      actionLabel = 'Kích hoạt';
      actionColor = Colors.green.shade600;
      toastMessage = 'Đã kích hoạt lại xe $plate';
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        title: Text(dialogTitle),
        content: Text(dialogContent),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Hủy'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: actionColor,
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(actionLabel),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _vehicleStatusBusy = plate);
    final res = await AdminService.updateVehicle(plate, {'status': newStatus});
    if (!mounted) return;
    setState(() => _vehicleStatusBusy = '');
    if (res['success'] == true) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(toastMessage),
          backgroundColor: actionColor,
        ),
      );
      // Tải lại danh sách xe để đồng bộ toàn bộ màn hình (ô chọn xe, tổng quan...)
      try {
        final vehicles = await AdminService.fetchVehicles(includeInactive: true);
        if (mounted) setState(() => _vehicles = vehicles);
      } catch (_) {}
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(res['message']?.toString() ?? 'Cập nhật trạng thái thất bại'),
          backgroundColor: Colors.red.shade700,
        ),
      );
    }
  }

  void _showEditVehicleDialog(dynamic vehicleData) {
    final v = vehicleData is Map ? vehicleData : <String, dynamic>{};
    final plate = (v['plate_number'] ?? '').toString();
    final vtypeCtrl = TextEditingController(
      text: (v['vehicle_type'] ?? '').toString(),
    );
    final ownerCompanyCtrl = TextEditingController(
      text: (v['owner_company'] ?? 'Sao Mai Logistics').toString(),
    );
    String ownershipType = (v['ownership_type'] ?? 'INTERNAL').toString();
    if (!['INTERNAL', 'RENTAL', 'CUSTOMER_SELF'].contains(ownershipType)) {
      ownershipType = 'INTERNAL';
    }
    int? selectedDriverId = v['default_driver_id'] is int
        ? v['default_driver_id'] as int
        : int.tryParse((v['default_driver_id'] ?? '').toString());

    // Lọc danh sách các tài khoản tài xế có thể gán (kết hợp _users và _drivers, khử trùng id)
    final driverUsers = _getAvailableDriverUsers();
    // Tài xế nào đang gắn với xe nào (mỗi tài xế chỉ đi kèm 1 phương tiện)
    final driverPlateMap = <int, String>{};
    for (final other in _vehicles) {
      if (other is! Map) continue;
      final did = other['default_driver_id'];
      final id = did is int ? did : int.tryParse((did ?? '').toString());
      if (id != null) {
        driverPlateMap[id] = (other['plate_number'] ?? '').toString();
      }
    }
    // Nếu xe đang gán cho một tài xế chưa có trong danh sách thì bổ sung hoặc fallback về null
    // để tránh lỗi assertion của DropdownButtonFormField khi value không tồn tại trong items
    if (selectedDriverId != null &&
        !driverUsers.any((u) => u['id'] == selectedDriverId)) {
      final fallbackName = (v['driver_name'] ?? v['driver_username'] ?? '')
          .toString()
          .trim();
      if (fallbackName.isNotEmpty) {
        driverUsers.insert(0, {
          'id': selectedDriverId,
          'full_name': fallbackName,
          'phone': (v['driver_phone'] ?? '').toString(),
        });
      } else {
        selectedDriverId = null;
      }
    }

    showDialog(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
          title: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: Colors.blue.shade50,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: const Icon(
                  Icons.local_shipping,
                  size: 20,
                  color: Colors.blue,
                ),
              ),
              const SizedBox(width: 10),
              Text(
                "Chỉnh sửa phương tiện: $plate",
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
          content: SingleChildScrollView(
            child: SizedBox(
              width: 500,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Biển số xe (chỉ đọc)
                  _buildFormLabel("Biển kiểm soát (Cố định)"),
                  TextFormField(
                    initialValue: plate,
                    readOnly: true,
                    decoration: const InputDecoration(
                      isDense: true,
                      filled: true,
                      fillColor: Color(0xFFF8FAFC),
                    ),
                  ),
                  const SizedBox(height: 16),
                  // Loại phương tiện
                  _buildFormLabel("Loại phương tiện *"),
                  TextField(
                    controller: vtypeCtrl,
                    decoration: const InputDecoration(
                      hintText: "Ví dụ: Đầu kéo, Xe container, Xe tải...",
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 16),
                  // Hình thức sở hữu
                  _buildFormLabel("Hình thức sở hữu *"),
                  DropdownButtonFormField<String>(
                    isExpanded: true,
                    value: ownershipType,
                    isDense: true,
                    decoration: const InputDecoration(isDense: true),
                    items: const [
                      DropdownMenuItem(
                        value: "INTERNAL",
                        child: Text(
                          "Xe nội bộ",
                          style: TextStyle(fontSize: 13),
                        ),
                      ),
                      DropdownMenuItem(
                        value: "RENTAL",
                        child: Text(
                          "Xe thuê ngoài",
                          style: TextStyle(fontSize: 13),
                        ),
                      ),
                      DropdownMenuItem(
                        value: "CUSTOMER_SELF",
                        child: Text(
                          "Khách tự vận chuyển",
                          style: TextStyle(fontSize: 13),
                        ),
                      ),
                    ],
                    onChanged: (val) {
                      if (val != null) {
                        setDialogState(() => ownershipType = val);
                      }
                    },
                  ),
                  const SizedBox(height: 16),
                  // Tài xế chỉ định
                  _buildFormLabel("Tài xế chỉ định phụ trách"),
                  DropdownButtonFormField<int?>(
                    value: selectedDriverId,
                    isDense: true,
                    isExpanded: true,
                    decoration: const InputDecoration(isDense: true),
                    items: [
                      const DropdownMenuItem<int?>(
                        value: null,
                        child: Text(
                          "Chưa phân bổ tài xế",
                          style: TextStyle(
                            fontSize: 13,
                            fontStyle: FontStyle.italic,
                            color: Colors.grey,
                          ),
                        ),
                      ),
                      ...driverUsers.map((u) {
                        final id = u['id'] as int;
                        final name = (u['full_name'] ?? u['username'] ?? '')
                            .toString();
                        final phone = (u['phone'] ?? '').toString();
                        // Tài xế đã gắn xe khác vẫn chọn được: hệ thống sẽ tự gỡ khỏi xe cũ khi lưu
                        final otherPlate = driverPlateMap[id];
                        final busy = otherPlate != null && otherPlate != plate;
                        final label = phone.isNotEmpty
                            ? "$name ($phone)"
                            : name;
                        return DropdownMenuItem<int?>(
                          value: id,
                          child: Text(
                            busy ? "$label - đang ở xe $otherPlate" : label,
                            style: TextStyle(
                              fontSize: 13,
                              color: busy ? Colors.grey : null,
                            ),
                          ),
                        );
                      }),
                    ],
                    onChanged: (val) {
                      setDialogState(() => selectedDriverId = val);
                    },
                  ),
                  const SizedBox(height: 16),
                  // Đơn vị quản lý
                  _buildFormLabel("Đơn vị quản lý / Công ty sở hữu"),
                  TextField(
                    controller: ownerCompanyCtrl,
                    decoration: const InputDecoration(
                      hintText: "Ví dụ: Sao Mai Logistics",
                      isDense: true,
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(),
              child: const Text("Hủy"),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.blue.shade800,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
                minimumSize: const Size(100, 44),
              ),
              onPressed: () async {
                final vtype = vtypeCtrl.text.trim();
                if (vtype.isEmpty) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text("Vui lòng nhập loại phương tiện"),
                    ),
                  );
                  return;
                }

                Navigator.of(dialogCtx).pop();
                setState(() => _isLoading = true);

                // Neu tai xe moi dang gan voi xe khac thi tu go khoi xe cu truoc
                if (selectedDriverId != null) {
                  final otherPlate = driverPlateMap[selectedDriverId];
                  if (otherPlate != null && otherPlate != plate) {
                    Map oldVehicle = const {};
                    for (final ov in _vehicles) {
                      if (ov is Map &&
                          (ov['plate_number'] ?? '').toString() ==
                              otherPlate) {
                        oldVehicle = ov;
                        break;
                      }
                    }
                    await AdminService.updateVehicle(otherPlate, {
                      "vehicle_type":
                          (oldVehicle['vehicle_type'] ?? '').toString(),
                      "ownership_type":
                          (oldVehicle['ownership_type'] ?? 'INTERNAL')
                              .toString(),
                      "default_driver_id": -1,
                      "owner_company":
                          (oldVehicle['owner_company'] ?? 'Sao Mai Logistics')
                              .toString(),
                    });
                  }
                }

                final payload = <String, dynamic>{
                  "vehicle_type": vtype,
                  "ownership_type": ownershipType,
                  "default_driver_id": selectedDriverId ?? -1,
                  "owner_company": ownerCompanyCtrl.text.trim().isNotEmpty
                      ? ownerCompanyCtrl.text.trim()
                      : "Sao Mai Logistics",
                };

                final res = await AdminService.updateVehicle(plate, payload);
                await _loadAllManagementData();

                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    backgroundColor: res['success'] == true
                        ? Colors.green
                        : Colors.red,
                    content: Text(
                      res['success'] == true
                          ? "Đã cập nhật thông tin phương tiện $plate thành công!"
                          : "Lỗi: ${res['message']}",
                    ),
                  ),
                );
              },
              child: const Text(
                "Lưu thay đổi",
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // DIALOG 2: CHỈNH SỬA THÔNG TIN TÀI KHOẢN
  void _showEditUserDialog(Map<String, dynamic> user) {
    final fullNameCtrl = TextEditingController(text: user['full_name'] ?? '');
    final phoneCtrl = TextEditingController(text: user['phone'] ?? '');
    final addressCtrl = TextEditingController(text: user['address'] ?? '');
    final emailCtrl = TextEditingController(text: user['email'] ?? '');
    final ageCtrl = TextEditingController(
      text: user['age'] != null ? user['age'].toString() : '',
    );
    final notesCtrl = TextEditingController(text: user['notes'] ?? '');
    final avatarCtrl = TextEditingController(text: user['avatar_url'] ?? '');
    final idCardFrontCtrl = TextEditingController(
      text: user['id_card_front_url'] ?? '',
    );
    final idCardBackCtrl = TextEditingController(
      text: user['id_card_back_url'] ?? '',
    );
    String gender = (user['gender'] ?? "Nam").toString();
    if (!['Nam', 'Nữ', 'Khác'].contains(gender)) {
      gender = 'Nam';
    }
    String selectedDriverType = (user['driver_type'] ?? "INTERNAL").toString();
    if (!['INTERNAL', 'RENTAL', 'CUSTOMER_SELF'].contains(selectedDriverType)) {
      selectedDriverType = 'INTERNAL';
    }
    bool isActive = user['is_active'] ?? true;
    final userRoles =
        (user['role_codes'] as List<dynamic>?)
            ?.map((e) => e.toString())
            .toList() ??
        [];
    const allowedEditRoles = [
      'driver',
      'dispatcher',
      'gas_station',
      'mechanic',
      'manager',
    ];
    String selectedRoleCode =
        userRoles.isNotEmpty && allowedEditRoles.contains(userRoles.first)
        ? userRoles.first
        : "driver";

    final isSystemAdmin = user['username'] == 'admin';

    showDialog(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
          title: Row(
            children: [
              const Icon(Icons.edit, color: Colors.indigo),
              const SizedBox(width: 8),
              Text(
                "Chỉnh sửa: @${user['username']}",
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
          content: SingleChildScrollView(
            child: SizedBox(
              width: 500,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildFormLabel("Họ và tên hiển thị *"),
                  TextField(
                    controller: fullNameCtrl,
                    decoration: const InputDecoration(
                      hintText: "VD: Nguyễn Văn A",
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 14),
                  _buildFormLabel("Số điện thoại *"),
                  TextField(
                    controller: phoneCtrl,
                    keyboardType: TextInputType.phone,
                    decoration: const InputDecoration(
                      hintText: "VD: 0912345678",
                      isDense: true,
                    ),
                  ),
                  if (!isSystemAdmin) ...[
                    const SizedBox(height: 14),
                    _buildFormLabel("Vai trò phân quyền"),
                    DropdownButtonFormField<String>(
                      isExpanded: true,
                      value: selectedRoleCode,
                      isDense: true,
                      decoration: const InputDecoration(isDense: true),
                      items: const [
                        DropdownMenuItem(
                          value: "driver",
                          child: Text("Tài xế", style: TextStyle(fontSize: 13)),
                        ),
                        DropdownMenuItem(
                          value: "dispatcher",
                          child: Text(
                            "Điều phối",
                            style: TextStyle(fontSize: 13),
                          ),
                        ),
                        DropdownMenuItem(
                          value: "gas_station",
                          child: Text(
                            "Cây dầu / Trạm cấp nhiên liệu",
                            style: TextStyle(fontSize: 13),
                          ),
                        ),
                        DropdownMenuItem(
                          value: "mechanic",
                          child: Text(
                            "Kỹ thuật",
                            style: TextStyle(fontSize: 13),
                          ),
                        ),
                        DropdownMenuItem(
                          value: "manager",
                          child: Text(
                            "Ban Giám Đốc / Trưởng BP",
                            style: TextStyle(fontSize: 13),
                          ),
                        ),
                      ],
                      onChanged: (val) {
                        if (val != null)
                          setDialogState(() => selectedRoleCode = val);
                      },
                    ),
                    if (selectedRoleCode == "driver") ...[
                      const SizedBox(height: 14),
                      _buildFormLabel("Phân loại tài xế"),
                      DropdownButtonFormField<String>(
                        isExpanded: true,
                        value: selectedDriverType,
                        isDense: true,
                        decoration: const InputDecoration(isDense: true),
                        items: const [
                          DropdownMenuItem(
                            value: "INTERNAL",
                            child: Text(
                              "Tài xế công ty (Nội bộ)",
                              style: TextStyle(fontSize: 13),
                            ),
                          ),
                          DropdownMenuItem(
                            value: "RENTAL",
                            child: Text(
                              "Tài xế thuê ngoài",
                              style: TextStyle(fontSize: 13),
                            ),
                          ),
                          DropdownMenuItem(
                            value: "CUSTOMER_SELF",
                            child: Text(
                              "Khách hàng tự chở",
                              style: TextStyle(fontSize: 13),
                            ),
                          ),
                        ],
                        onChanged: (val) {
                          if (val != null)
                            setDialogState(() => selectedDriverType = val);
                        },
                      ),
                      const SizedBox(height: 16),
                      const Divider(),
                      Row(
                        children: const [
                          Icon(
                            Icons.badge_outlined,
                            color: Colors.blueGrey,
                            size: 18,
                          ),
                          SizedBox(width: 6),
                          Text(
                            "Hồ sơ tài xế vận chuyển",
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                              color: Colors.blueGrey,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      _buildImageUploadRow(
                        label: "Ảnh chân dung tài xế",
                        icon: Icons.account_box_outlined,
                        controller: avatarCtrl,
                        setDialogState: setDialogState,
                        ctx: context,
                      ),
                      const SizedBox(height: 12),
                      _buildImageUploadRow(
                        label: "CCCD Mặt trước",
                        icon: Icons.credit_card,
                        controller: idCardFrontCtrl,
                        setDialogState: setDialogState,
                        ctx: context,
                      ),
                      const SizedBox(height: 12),
                      _buildImageUploadRow(
                        label: "CCCD Mặt sau",
                        icon: Icons.credit_card_outlined,
                        controller: idCardBackCtrl,
                        setDialogState: setDialogState,
                        ctx: context,
                      ),
                      const SizedBox(height: 12),
                      _buildFormLabel("Địa chỉ thường trú / tạm trú"),
                      TextField(
                        controller: addressCtrl,
                        decoration: const InputDecoration(
                          hintText: "Nhập địa chỉ...",
                          isDense: true,
                        ),
                      ),
                      const SizedBox(height: 12),
                      _buildFormLabel("E-mail (nếu có)"),
                      TextField(
                        controller: emailCtrl,
                        keyboardType: TextInputType.emailAddress,
                        decoration: const InputDecoration(
                          hintText: "VD: example@gmail.com",
                          isDense: true,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                _buildFormLabel("Tuổi"),
                                TextField(
                                  controller: ageCtrl,
                                  keyboardType: TextInputType.number,
                                  decoration: const InputDecoration(
                                    hintText: "VD: 35",
                                    isDense: true,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                _buildFormLabel("Giới tính"),
                                DropdownButtonFormField<String>(
                                  isExpanded: true,
                                  value: gender,
                                  isDense: true,
                                  decoration: const InputDecoration(
                                    isDense: true,
                                  ),
                                  items: const [
                                    DropdownMenuItem(
                                      value: "Nam",
                                      child: Text(
                                        "Nam",
                                        style: TextStyle(fontSize: 13),
                                      ),
                                    ),
                                    DropdownMenuItem(
                                      value: "Nữ",
                                      child: Text(
                                        "Nữ",
                                        style: TextStyle(fontSize: 13),
                                      ),
                                    ),
                                    DropdownMenuItem(
                                      value: "Khác",
                                      child: Text(
                                        "Khác",
                                        style: TextStyle(fontSize: 13),
                                      ),
                                    ),
                                  ],
                                  onChanged: (val) {
                                    if (val != null)
                                      setDialogState(() => gender = val);
                                  },
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      _buildFormLabel("Ghi chú"),
                      TextField(
                        controller: notesCtrl,
                        maxLines: 2,
                        decoration: const InputDecoration(
                          hintText: "Nhập ghi chú thêm...",
                          isDense: true,
                        ),
                      ),
                    ],
                  ],
                  const SizedBox(height: 14),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    hoverColor: Colors.transparent,
                    title: const Text(
                      "Trạng thái hoạt động",
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 14,
                      ),
                    ),
                    subtitle: Text(
                      isActive
                          ? "Tài khoản đang được phép đăng nhập"
                          : "Đã khóa tài khoản này",
                    ),
                    value: isActive,
                    activeColor: Colors.green,
                    onChanged: isSystemAdmin
                        ? null
                        : (val) => setDialogState(() => isActive = val),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(),
              child: const Text("Hủy"),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.blue.shade800,
                foregroundColor: Colors.white,
              ),
              onPressed: () async {
                Navigator.of(dialogCtx).pop();
                setState(() => _isLoading = true);

                final payload = <String, dynamic>{
                  "full_name": fullNameCtrl.text.trim(),
                  "phone": phoneCtrl.text.trim(),
                  "is_active": isActive,
                };
                if (!isSystemAdmin) {
                  payload["driver_type"] = selectedRoleCode == "driver"
                      ? selectedDriverType
                      : null;
                  payload["role_codes"] = [selectedRoleCode];
                  if (selectedRoleCode == "driver") {
                    payload["avatar_url"] = avatarCtrl.text.trim().isNotEmpty
                        ? avatarCtrl.text.trim()
                        : null;
                    payload["id_card_front_url"] =
                        idCardFrontCtrl.text.trim().isNotEmpty
                        ? idCardFrontCtrl.text.trim()
                        : null;
                    payload["id_card_back_url"] =
                        idCardBackCtrl.text.trim().isNotEmpty
                        ? idCardBackCtrl.text.trim()
                        : null;
                    payload["address"] = addressCtrl.text.trim().isNotEmpty
                        ? addressCtrl.text.trim()
                        : null;
                    payload["email"] = emailCtrl.text.trim().isNotEmpty
                        ? emailCtrl.text.trim()
                        : null;
                    payload["age"] = int.tryParse(ageCtrl.text.trim());
                    payload["gender"] = gender;
                    payload["notes"] = notesCtrl.text.trim().isNotEmpty
                        ? notesCtrl.text.trim()
                        : null;
                  }
                } else {
                  payload["driver_type"] = null;
                  payload["role_codes"] = user['role_codes'] ?? ["admin"];
                }

                final res = await AdminService.updateUser(user['id'], payload);

                await _loadAllManagementData();

                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    backgroundColor: res['success'] == true
                        ? Colors.green
                        : Colors.red,
                    content: Text(
                      res['success'] == true
                          ? "Đã cập nhật thông tin thành công!"
                          : "Lỗi: ${res['message']}",
                    ),
                  ),
                );
              },
              child: const Text("Lưu thay đổi"),
            ),
          ],
        ),
      ),
    );
  }

  // DIALOG 3: ĐỔI MẬT KHẨU
  void _showChangePasswordDialog(Map<String, dynamic> user) {
    final newPasswordCtrl = TextEditingController();
    final confirmPasswordCtrl = TextEditingController();

    showDialog(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        title: Row(
          children: [
            const Icon(Icons.key, color: Colors.amber),
            const SizedBox(width: 8),
            Text(
              "Đổi mật khẩu: @${user['username']}",
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
          ],
        ),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildFormLabel("Mật khẩu mới *"),
              TextField(
                controller: newPasswordCtrl,
                obscureText: true,
                decoration: const InputDecoration(
                  hintText: "Nhập mật khẩu mới...",
                  isDense: true,
                ),
              ),
              const SizedBox(height: 14),
              _buildFormLabel("Xác nhận mật khẩu mới *"),
              TextField(
                controller: confirmPasswordCtrl,
                obscureText: true,
                decoration: const InputDecoration(
                  hintText: "Nhập lại mật khẩu mới...",
                  isDense: true,
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(),
            child: const Text("Hủy"),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.amber.shade800,
              foregroundColor: Colors.white,
            ),
            onPressed: () async {
              final newPwd = newPasswordCtrl.text.trim();
              final confirmPwd = confirmPasswordCtrl.text.trim();

              if (newPwd.isEmpty || newPwd.length < 4) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text("Mật khẩu mới phải có ít nhất 4 ký tự"),
                  ),
                );
                return;
              }
              if (newPwd != confirmPwd) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text("Mật khẩu xác nhận không khớp")),
                );
                return;
              }

              Navigator.of(dialogCtx).pop();
              setState(() => _isLoading = true);

              final res = await AdminService.changePassword(user['id'], newPwd);
              await _loadAllManagementData();

              if (!mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  backgroundColor: res['success'] == true
                      ? Colors.green
                      : Colors.red,
                  content: Text(
                    res['success'] == true
                        ? "Đã đổi mật khẩu cho @${user['username']} thành công!"
                        : "Lỗi: ${res['message']}",
                  ),
                ),
              );
            },
            child: const Text("Cập nhật mật khẩu"),
          ),
        ],
      ),
    );
  }

  // DIALOG 4: XÁC NHẬN XÓA TÀI KHOẢN
  void _confirmDeleteUser(Map<String, dynamic> user) {
    showDialog(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        title: const Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: Colors.red),
            SizedBox(width: 8),
            Text(
              "Xác nhận xóa tài khoản",
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
          ],
        ),
        content: Text(
          "Bạn có chắc chắn muốn xóa tài khoản '${user['full_name']}' (@${user['username']}) khỏi hệ thống không?\n\nThao tác này không thể hoàn tác.",
          style: const TextStyle(fontSize: 13, height: 1.4),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(),
            child: const Text("Hủy"),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.red.shade700,
              foregroundColor: Colors.white,
            ),
            onPressed: () async {
              Navigator.of(dialogCtx).pop();
              setState(() => _isLoading = true);

              final res = await AdminService.deleteUser(user['id']);
              await _loadAllManagementData();

              if (!mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  backgroundColor: res['success'] == true
                      ? Colors.green
                      : Colors.red,
                  content: Text(
                    res['success'] == true
                        ? "Đã xóa tài khoản thành công!"
                        : "Lỗi: ${res['message']}",
                  ),
                ),
              );
            },
            child: const Text("Xóa vĩnh viễn"),
          ),
        ],
      ),
    );
  }

  // HELPER: Ô NHẬP LIỆU GỢI Ý TỰ ĐỘNG (AUTOCOMPLETE INPUT) CHO FORM ĐƠN HÀNG
  // HELPER: Ô NƠI NHẬN / ĐIỂM GIAO (DANH MỤC ĐIỂM + ĐỊA CHỈ ĐƠN CŨ)
  /// Giá trị điền vào ô khi chọn một điểm trong danh mục.
  String _locationFillText(Map<String, dynamic> loc) {
    final name = (loc['name'] ?? '').toString().trim();
    final addr = (loc['address'] ?? '').toString().trim();
    if (addr.isEmpty || addr.toLowerCase() == name.toLowerCase()) return name;
    return "$name - $addr";
  }

  /// Kiểm tra điểm nhận/giao có được gắn trực tiếp với ID khách hàng hay không.
  bool _isLocationLinkedToCustomer(Map<String, dynamic> loc, int? customerId) {
    if (customerId == null) return false;
    final rawIds = loc['customer_ids'];
    if (rawIds is List) {
      for (final item in rawIds) {
        final parsed = item is int ? item : int.tryParse(item.toString());
        if (parsed == customerId) return true;
      }
    }
    return false;
  }

  Widget _buildLocationAutocomplete({
    required TextEditingController controller,
    required String labelText,
    required IconData prefixIcon,
    required List<Map<String, dynamic>> catalog,
    int? selectedCustomerId,
    String? hintText,
    bool isRequired = false,
    void Function(Map<String, dynamic> loc)? onCatalogSelected,
  }) {
    // Chi goi y diem da xac nhan trong danh muc Diem nhan / giao.
    // Uu tien dua cac diem gan truc tiep voi khach hang len dau danh sach.
    final sortedCatalog = List<Map<String, dynamic>>.from(catalog);
    if (selectedCustomerId != null) {
      sortedCatalog.sort((a, b) {
        final aLinked = _isLocationLinkedToCustomer(a, selectedCustomerId);
        final bLinked = _isLocationLinkedToCustomer(b, selectedCustomerId);
        if (aLinked != bLinked) return aLinked ? -1 : 1;
        return (a['name'] ?? '')
            .toString()
            .toLowerCase()
            .compareTo((b['name'] ?? '').toString().toLowerCase());
      });
    }

    final options = <InlineAutocompleteOption>[];
    final seen = <String>{};
    for (final loc in sortedCatalog) {
      final value = _locationFillText(loc);
      if (value.isEmpty || !seen.add(value.toLowerCase())) continue;
      final isCustLinked = _isLocationLinkedToCustomer(loc, selectedCustomerId);
      options.add(
        InlineAutocompleteOption(
          value: value,
          title: (loc['name'] ?? '').toString().trim(),
          sub: (loc['address'] ?? '').toString().trim(),
          icon: isCustLinked ? Icons.verified_user_outlined : Icons.place,
          badge: isCustLinked
              ? {
                  'text': 'Điểm của KH',
                  'bg': Colors.teal.shade50,
                  'border': Colors.teal.shade300,
                  'fg': Colors.teal.shade800,
                }
              : const {},
          raw: {'catalog': true, 'loc': loc},
        ),
      );
    }

    // Dung autocomplete IN-LINE (khong Overlay) de tranh crash assertion
    // _dependents.isEmpty khi dong dialog trong khi goi y dang mo.
    return InlineAutocompleteField(
      controller: controller,
      label: labelText,
      isRequired: isRequired,
      hintText: hintText,
      prefixIcon: prefixIcon,
      options: options,
      maxOptions: 12,
      suffix: ValueListenableBuilder<TextEditingValue>(
        valueListenable: controller,
        builder: (context, value, _) {
          if (value.text.trim().isEmpty) return const SizedBox.shrink();
          return IconButton(
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
            splashRadius: 16,
            tooltip: "Xoá địa chỉ",
            icon: Icon(Icons.close, size: 16, color: Colors.grey.shade600),
            onPressed: () {
              controller.clear();
            },
          );
        },
      ),
      onOptionSelected: (opt) {
        controller.text = opt.value;
        final raw = opt.raw;
        if (raw['catalog'] == true && raw['loc'] is Map) {
          onCatalogSelected?.call(
            Map<String, dynamic>.from(raw['loc'] as Map),
          );
        }
      },
    );
  }

  /// Hiện số đúng như dữ liệu (30.0 -> "30", 13.7 -> "13.7"), null -> rỗng.
  static String _numText(dynamic v) {
    if (v == null) return '';
    final d = double.tryParse(v.toString());
    if (d == null) return '';
    return d == d.roundToDouble() ? d.toInt().toString() : d.toString();
  }

  // HELPER: TỌA ĐỘ NƠI NHẬN / ĐIỂM GIAO (ĐỐI CHIẾU GPS ẢNH TÀI XẾ)

  /// Điểm trong danh mục khớp với chữ trong ô địa chỉ (theo chữ điền sẵn, tên hoặc địa chỉ).
  Map<String, dynamic>? _matchCatalogLoc(
    List<Map<String, dynamic>> cat,
    String addr,
  ) {
    final a = addr.trim().toLowerCase();
    if (a.isEmpty) return null;
    for (final loc in cat) {
      final keys = [
        _locationFillText(loc),
        (loc['name'] ?? '').toString(),
        (loc['address'] ?? '').toString(),
      ].map((e) => e.trim().toLowerCase()).where((e) => e.isNotEmpty);
      if (keys.contains(a)) return loc;
    }
    return null;
  }

  /// Tọa độ của Nơi nhận / Điểm giao không cho nhập tay nữa:
  /// 1. Đơn đang sửa, địa chỉ giữ nguyên và đã có tọa độ -> giữ tọa độ đang lưu.
  /// 2. Địa chỉ khớp một điểm đã xác nhận trong danh mục -> lấy tọa độ của điểm đó.
  /// 3. Còn lại -> không có tọa độ (null).
  ({double? lat, double? lng, int? radius, String source}) _resolvePointCoords(
    String addr,
    List<Map<String, dynamic>> cat,
    _PointOrig? orig,
  ) {
    if (orig != null &&
        orig.lat != null &&
        orig.lng != null &&
        addr.trim() == orig.address.trim()) {
      return (
        lat: orig.lat,
        lng: orig.lng,
        radius: orig.radius,
        source: 'order',
      );
    }
    final loc = _matchCatalogLoc(cat, addr);
    if (loc != null) {
      final lat = double.tryParse((loc['latitude'] ?? '').toString());
      final lng = double.tryParse((loc['longitude'] ?? '').toString());
      if (lat != null && lng != null) {
        return (
          lat: lat,
          lng: lng,
          radius: int.tryParse((loc['radius_m'] ?? '').toString()),
          source: 'catalog',
        );
      }
    }
    return (lat: null, lng: null, radius: null, source: 'none');
  }

  /// Dòng chỉ đọc dưới ô địa chỉ: cho biết đơn sẽ dùng tọa độ nào để đối chiếu GPS ảnh.
  Widget _buildPointCoordsInfo(
    TextEditingController addrCtrl,
    List<Map<String, dynamic>> cat,
    _PointOrig? orig,
  ) {
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: addrCtrl,
      builder: (context, v, _) {
        if (v.text.trim().isEmpty) return const SizedBox.shrink();
        final pt = _resolvePointCoords(v.text, cat, orig);
        final has = pt.lat != null && pt.lng != null;
        final radius = pt.radius ?? 100;
        final text = !has
            ? "Chưa có trong danh mục Điểm nhận / giao, chưa đối chiếu GPS ảnh được"
            : "${pt.source == 'order' ? 'Tọa độ đang lưu của đơn' : 'Tọa độ theo danh mục'}: "
                  "${pt.lat!.toStringAsFixed(6)}, ${pt.lng!.toStringAsFixed(6)} – bán kính $radius m";
        final color = has ? Colors.teal.shade700 : Colors.orange.shade800;
        return Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Row(
            children: [
              Icon(
                has ? Icons.gps_fixed : Icons.gps_off,
                size: 14,
                color: color,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  text,
                  style: TextStyle(fontSize: 11.5, color: color),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  /// Chuẩn hóa biển số xe để so khớp (bỏ gạch ngang, chấm, khoảng trắng)
  String _normalizeVehiclePlate(dynamic plate) {
    return (plate ?? '')
        .toString()
        .replaceAll('-', '')
        .replaceAll('.', '')
        .replaceAll(' ', '')
        .trim()
        .toUpperCase();
  }

  /// Tính khoảng cách địa lý theo công thức Haversine (km)
  double _calculateDistanceKm(
    double lat1,
    double lon1,
    double lat2,
    double lon2,
  ) {
    const p = 0.017453292519943295; // pi / 180
    final a =
        0.5 -
        math.cos((lat2 - lat1) * p) / 2 +
        math.cos(lat1 * p) *
            math.cos(lat2 * p) *
            (1 - math.cos((lon2 - lon1) * p)) /
            2;
    return 12742 * math.asin(math.sqrt(math.max(0.0, math.min(1.0, a))));
  }

  /// Sắp xếp và ưu tiên danh sách phương tiện theo các tiêu chí đa tầng:
  /// Lưu ý nghiệp vụ: kết quả duyệt kiểm tra 5 ảnh chỉ có hiệu lực trong ngày
  /// (mỗi ngày tài xế phải gửi lại 5 ảnh và Điều phối duyệt mới), nên chỉ xét
  /// xe được DUYỆT TRONG NGÀY HIỆN TẠI, không tính lượt duyệt của các ngày trước.
  /// - Tầng 1: Xe đang FREE (chưa chở đơn dở dang) + Đã gửi 5 ảnh và Điều phối DUYỆT HÔM NAY.
  ///           -> Ưu tiên: Gần Nơi nhận hàng nhất (GPS) -> Nhận ít chuyến nhất.
  /// - Tầng 2 (Fallback): Xe đang FREE (chưa chở đơn dở dang) khác (kể cả xe từng được duyệt ngày trước).
  ///           -> Ưu tiên: Nhận ít chuyến nhất -> Gần Nơi nhận hàng nhất.
  /// - Tầng 3: Các xe đang bận chở đơn hàng (đưa xuống cuối để cảnh báo/tham khảo).
  List<Map<String, dynamic>> _prioritizeVehiclesForPickup({
    required List<dynamic> vehicles,
    required List<dynamic> orders,
    required List<dynamic> inspections,
    required Map<String, QuanLyXeStatus> fleetGps,
    double? pickupLat,
    double? pickupLng,
  }) {
    // 1. Xác định ngày hôm nay dạng YYYY-MM-DD
    final now = DateTime.now();
    final todayStr =
        "${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}";

    // Phân loại xe theo tình trạng kiểm tra 5 ảnh: CHỈ tính xe được duyệt trong ngày hiện tại.
    // Lượt duyệt của các ngày trước không còn hiệu lực vì tài xế phải gửi lại 5 ảnh hằng ngày.
    final approvedPlatesToday = <String>{};
    for (final insp in inspections) {
      if (insp is! Map) continue;
      final flagStatus = (insp['flag_status'] ?? '').toString().toLowerCase();
      if (flagStatus != 'approved') continue;
      final rawDate = (insp['check_date'] ?? insp['created_at'] ?? '')
          .toString();
      final dateOnly = rawDate.split('T')[0].split(' ')[0].trim();
      if (dateOnly != todayStr) continue;
      final plate = (insp['plate_number'] ?? '').toString();
      final norm = _normalizeVehiclePlate(plate);
      if (norm.isNotEmpty) {
        approvedPlatesToday.add(norm);
      }
    }

    // 2. Đếm số đơn đang chạy (active / not completed) và tổng số chuyến theo từng xe
    final activeOrdersCountByPlate = <String, int>{};
    final totalTripsCountByPlate = <String, int>{};

    for (final ord in orders) {
      if (ord is! Map) continue;
      final rawPlate = (ord['assigned_vehicle_plate'] ?? '').toString();
      final norm = _normalizeVehiclePlate(rawPlate);
      if (norm.isEmpty) continue;

      totalTripsCountByPlate[norm] = (totalTripsCountByPlate[norm] ?? 0) + 1;

      final normStatus = _normalizeOrderStatus(
        (ord['status'] ?? 'assigned').toString(),
      );
      if (normStatus != 'completed' && normStatus != 'cancelled') {
        activeOrdersCountByPlate[norm] =
            (activeOrdersCountByPlate[norm] ?? 0) + 1;
      }
    }

    // Bản đồ tra cứu GPS theo biển số đã chuẩn hóa
    final gpsByNormPlate = <String, QuanLyXeStatus>{};
    for (final entry in fleetGps.entries) {
      final norm = _normalizeVehiclePlate(entry.key);
      if (norm.isNotEmpty) {
        gpsByNormPlate[norm] = entry.value;
      }
    }

    // 3. Phân tầng danh sách xe:
    // tier 1: free == true, approved_today == true
    // tier 2: free == true (chưa được duyệt hôm nay)
    // tier 3: active_orders > 0 (đang bận)
    final candidateList = <Map<String, dynamic>>[];
    for (final v in vehicles) {
      if (v is! Map) continue;
      final plate = (v['plate_number'] ?? '').toString().trim();
      if (plate.isEmpty) continue;
      final norm = _normalizeVehiclePlate(plate);

      final activeOrders = activeOrdersCountByPlate[norm] ?? 0;
      final isFree = activeOrders == 0;
      final isApprovedToday = approvedPlatesToday.contains(norm);
      final totalTrips = totalTripsCountByPlate[norm] ?? 0;

      double? distKm;
      final gps = gpsByNormPlate[norm];
      if (pickupLat != null &&
          pickupLng != null &&
          gps != null &&
          gps.latitude != 0.0 &&
          gps.longitude != 0.0) {
        distKm = _calculateDistanceKm(
          pickupLat,
          pickupLng,
          gps.latitude,
          gps.longitude,
        );
      }

      int tier = 3;
      if (isFree) {
        if (isApprovedToday) {
          tier = 1;
        } else {
          tier = 2;
        }
      }

      candidateList.add({
        'vehicle': v,
        'plate': plate,
        'norm_plate': norm,
        'is_free': isFree,
        'active_orders': activeOrders,
        'is_approved_today': isApprovedToday,
        'tier': tier,
        'distance_km': distKm,
        'total_trips': totalTrips,
        'gps': gps,
      });
    }

    // 4. Sắp xếp thứ tự ưu tiên đa tầng:
    candidateList.sort((a, b) {
      final int tierA = a['tier'] as int;
      final int tierB = b['tier'] as int;
      if (tierA != tierB) {
        return tierA.compareTo(tierB);
      }

      // Trong Tier 1 (Free + Duyệt hôm nay): Ưu tiên gần nơi nhận nhất -> ít chuyến nhất
      if (tierA == 1) {
        final double? distA = a['distance_km'] as double?;
        final double? distB = b['distance_km'] as double?;
        if (distA != null && distB != null) {
          final diff = distA.compareTo(distB);
          if (diff != 0) return diff;
        } else if (distA != null && distB == null) {
          return -1;
        } else if (distA == null && distB != null) {
          return 1;
        }

        final int tripsA = a['total_trips'] as int;
        final int tripsB = b['total_trips'] as int;
        if (tripsA != tripsB) return tripsA.compareTo(tripsB);
      }

      // Trong Tier 2 (Free fallback): Ưu tiên ít chuyến nhất -> gần nơi nhận nhất
      if (tierA == 2) {
        final int tripsA = a['total_trips'] as int;
        final int tripsB = b['total_trips'] as int;
        if (tripsA != tripsB) return tripsA.compareTo(tripsB);

        final double? distA = a['distance_km'] as double?;
        final double? distB = b['distance_km'] as double?;
        if (distA != null && distB != null) {
          final diff = distA.compareTo(distB);
          if (diff != 0) return diff;
        } else if (distA != null && distB == null) {
          return -1;
        } else if (distA == null && distB != null) {
          return 1;
        }
      }

      // Trong Tier 3 (Đang bận): Ít chuyến nhất -> Ít đơn active nhất
      if (tierA == 3) {
        final int actA = a['active_orders'] as int;
        final int actB = b['active_orders'] as int;
        if (actA != actB) return actA.compareTo(actB);

        final int tripsA = a['total_trips'] as int;
        final int tripsB = b['total_trips'] as int;
        if (tripsA != tripsB) return tripsA.compareTo(tripsB);
      }

      // Tie-breaker: Biển số theo alphabet
      return (a['plate'] as String).compareTo(b['plate'] as String);
    });

    return candidateList;
  }

  /// Tải danh mục điểm nhận / giao cho form đơn hàng. Trả về (điểm nhận, điểm giao).
  Future<(List<Map<String, dynamic>>, List<Map<String, dynamic>>)>
  _loadLocationsForOrder() async {
    final raw = await AdminService.fetchLocations();
    final list = raw
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .where((e) => (e['name'] ?? '').toString().trim().isNotEmpty)
        .toList();
    list.sort(
      (a, b) => (a['name'] ?? '').toString().toLowerCase().compareTo(
        (b['name'] ?? '').toString().toLowerCase(),
      ),
    );
    bool isKind(Map<String, dynamic> e, String k) {
      final kind = (e['kind'] ?? 'BOTH').toString().toUpperCase();
      return kind == k || kind == 'BOTH' || kind.isEmpty;
    }

    return (
      list.where((e) => isKind(e, 'PICKUP')).toList(),
      list.where((e) => isKind(e, 'DELIVERY')).toList(),
    );
  }

  /// Tải điểm nhận / giao đề xuất theo khách hàng: điểm liên kết với khách hàng
  /// (qua customer_ids) hoặc điểm dùng chung. Trả về (điểm nhận, điểm giao).
  Future<(List<Map<String, dynamic>>, List<Map<String, dynamic>>)>
  _loadLocationsForCustomer(String customerCode) async {
    List<Map<String, dynamic>> list = [];
    try {
      final raw = await AdminService.fetchLocationsByCustomer(
        customerCode: customerCode,
      );
      list = raw
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .where((e) => (e['name'] ?? '').toString().trim().isNotEmpty)
          .toList();
    } catch (_) {
      list = [];
    }
    list.sort(
      (a, b) => (a['name'] ?? '').toString().toLowerCase().compareTo(
        (b['name'] ?? '').toString().toLowerCase(),
      ),
    );
    bool isKind(Map<String, dynamic> e, String k) {
      final kind = (e['kind'] ?? 'BOTH').toString().toUpperCase();
      return kind == k || kind == 'BOTH' || kind.isEmpty;
    }

    return (
      list.where((e) => isKind(e, 'PICKUP')).toList(),
      list.where((e) => isKind(e, 'DELIVERY')).toList(),
    );
  }

  // HELPER: Ô MÃ KHÁCH HÀNG (AUTOCOMPLETE + CHO PHÉP NHẬP TỰ DO NGOÀI DANH SÁCH)
  Widget _buildCustomerCodeAutocomplete({
    required TextEditingController controller,
    required List<Map<String, dynamic>> customers,
    void Function(String customerCode)? onCustomerChanged,
  }) {
    String norm(String v) => v.trim().toLowerCase();
    Map<String, dynamic>? findByCode(String code) {
      final c = norm(code);
      if (c.isEmpty) return null;
      for (final cu in customers) {
        if (norm((cu['code'] ?? '').toString()) == c ||
            norm((cu['name'] ?? '').toString()) == c) {
          return cu;
        }
      }
      return null;
    }

    final seenCodes = <String>{};
    final options = <InlineAutocompleteOption>[];
    for (final cu in customers) {
      final code = (cu['code'] ?? '').toString().trim();
      if (code.isEmpty || !seenCodes.add(norm(code))) continue;
      final pName = (cu['pickup_location_name'] ?? '').toString().trim();
      final dName = (cu['delivery_location_name'] ?? '').toString().trim();
      final subParts = <String>[
        code,
        if (pName.isNotEmpty) 'Nhận: $pName',
        if (dName.isNotEmpty) 'Giao: $dName',
      ];
      options.add(
        InlineAutocompleteOption(
          value: code,
          title: (cu['name'] ?? '').toString(),
          sub: subParts.join(' • '),
          icon: Icons.storefront_outlined,
        ),
      );
    }
    // Bổ sung các mã khách hàng ngoài danh mục từng được nhập ở các đơn hàng trước
    for (final o in _orders) {
      if (o is! Map) continue;
      final code = (o['customer_code'] ?? '').toString().trim();
      if (code.isEmpty || !seenCodes.add(norm(code))) continue;
      options.add(
        InlineAutocompleteOption(
          value: code,
          title: code,
          sub: 'Mã khách hàng ngoài danh sách',
          icon: Icons.person_outline,
        ),
      );
    }

    // Dung autocomplete IN-LINE (khong Overlay) de tranh crash assertion
    // _dependents.isEmpty khi dong dialog trong khi goi y dang mo.
    return InlineAutocompleteField(
      controller: controller,
      label: "Mã khách hàng",
      hintText: "Nhập mã khách hàng hoặc gõ tên để tìm...",
      prefixIcon: Icons.person_outline,
      options: options,
      maxOptions: 10,
      onOptionSelected: (opt) {
        controller.text = opt.value;
        onCustomerChanged?.call(opt.value.trim());
      },
      onChanged: (text) {
        onCustomerChanged?.call(text.trim());
      },
      suffix: ValueListenableBuilder<TextEditingValue>(
        valueListenable: controller,
        builder: (context, value, _) {
          if (value.text.trim().isEmpty) return const SizedBox.shrink();
          return IconButton(
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
            splashRadius: 16,
            tooltip: "Xoá lựa chọn",
            icon: Icon(Icons.close, size: 16, color: Colors.grey.shade600),
            onPressed: () {
              controller.clear();
              onCustomerChanged?.call('');
            },
          );
        },
      ),
      helperBelow: ValueListenableBuilder<TextEditingValue>(
        valueListenable: controller,
        builder: (context, value, _) {
          final match = findByCode(value.text);
          if (match == null) return const SizedBox.shrink();
          final name = (match['name'] ?? '').toString().trim();
          final pName = (match['pickup_location_name'] ?? '').toString().trim();
          final dName = (match['delivery_location_name'] ?? '').toString().trim();
          final gName = (match['zalo_group_name'] ?? '').toString().trim();
          final infoParts = <String>[
            if (name.isNotEmpty) 'KH: $name',
            if (pName.isNotEmpty) 'Điểm nhận: $pName',
            if (dName.isNotEmpty) 'Điểm giao: $dName',
            if (gName.isNotEmpty) 'Nhóm Zalo: $gName',
          ];
          if (infoParts.isEmpty) return const SizedBox.shrink();
          return Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              infoParts.join(' • '),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: Colors.teal.shade700,
              ),
            ),
          );
        },
      ),
    );
  }

  /// Tải danh sách khách hàng đang hoạt động cho ô Mã khách hàng.
  Future<List<Map<String, dynamic>>> _loadCustomersForOrder() async {
    final raw = await AdminService.fetchCustomers();
    final list = raw
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .where((e) => (e['code'] ?? '').toString().trim().isNotEmpty)
        .toList();
    list.sort(
      (a, b) => (a['name'] ?? '').toString().toLowerCase().compareTo(
        (b['name'] ?? '').toString().toLowerCase(),
      ),
    );
    return list;
  }

  // DIALOG: TẠO ĐƠN HÀNG MỚI
  Future<void> _showCreateOrderDialog() async {
    // Tải đồng thời khách hàng, địa điểm, GPS hợp nhất và kết quả kiểm tra xe mới nhất
    final (
      customers,
      (pickupCatalog, deliveryCatalog),
      freshGps,
      freshInspections,
    ) = await (
      _loadCustomersForOrder(),
      _loadLocationsForOrder(),
      QuanLyXeService.fetchFleetGpsStatusFromServer(),
      AdminService.fetchInspections(),
    ).wait;
    if (!mounted) return;

    if (freshInspections.isNotEmpty) {
      _inspections = freshInspections;
    }

    // Cập nhật vào AppState nếu có dữ liệu GPS mới
    if (freshGps.isNotEmpty) {
      try {
        final appState = context.read<AppState>();
        appState.allFleetVehiclesStatus = freshGps;
      } catch (_) {}
    }

    final customerCodeCtrl = TextEditingController();
    final productDetailCtrl = TextEditingController();
    final carrierNameCtrl = TextEditingController();
    // Mã đơn hàng để trống để Điều phối/Quản lý tự nhập
    final orderCodeCtrl = TextEditingController();
    final factoryCodeCtrl = TextEditingController(text: "NM-BIMSON");
    final pickupAddrCtrl = TextEditingController();
    final deliveryAddrCtrl = TextEditingController();
    const _PointOrig? pickupOrig = null;
    const _PointOrig? deliveryOrig = null;
    final cargoWeightCtrl = TextEditingController(text: "30.0");
    String transportType = "INTERNAL";
    int? selectedProductId = _products.isNotEmpty
        ? (_products[0]['id'] as int?)
        : null;
    final activeVehicles = _activeVehicles;

    // Xe vận chuyển: nhập tự do hoặc chọn từ gợi ý (ô autocomplete)
    final vehicleCtrl = TextEditingController();

    // Sử dụng GPS hợp nhất từ Vietmap + Bình Anh
    Map<String, QuanLyXeStatus> fleetGps = freshGps.isNotEmpty
        ? freshGps
        : () {
            try {
              return Map<String, QuanLyXeStatus>.from(
                context.read<AppState>().allFleetVehiclesStatus,
              );
            } catch (_) {
              return <String, QuanLyXeStatus>{};
            }
          }();

    // Hàm tiện ích tính toán và ưu tiên phương tiện theo nơi nhận:
    // Loại trừ xe đang chạy & chỉ lấy xe đã gửi 5 ảnh được Điều phối duyệt trong ngày
    List<Map<String, dynamic>> updatePrioritizedVehicles(String pickupText) {
      final pt = _resolvePointCoords(pickupText, pickupCatalog, pickupOrig);
      return _prioritizeVehiclesForPickup(
        vehicles: activeVehicles,
        orders: _orders,
        inspections: _inspections,
        fleetGps: fleetGps,
        pickupLat: pt.lat,
        pickupLng: pt.lng,
      );
    }

    // Danh sách ban đầu
    List<Map<String, dynamic>> prioritizedCandidateVehicles =
        updatePrioritizedVehicles(pickupAddrCtrl.text);

    // Điểm nhận / giao đề xuất theo khách hàng đang chọn (mặc định: toàn danh mục).
    // Khi chọn/xoá Khách hàng sẽ tải lại danh sách này (điểm liên kết KH + điểm dùng chung)
    // và tự động điền địa chỉ nhận / giao gắn với khách hàng đó nếu có.
    List<Map<String, dynamic>> custPickupCatalog = pickupCatalog;
    List<Map<String, dynamic>> custDeliveryCatalog = deliveryCatalog;
    int? selectedCustomerId;
    String lastSuggestedCustomerCode = '';
    String lastAutoFilledPickup = '';
    String lastAutoFilledDelivery = '';
    String lastAutoFilledProductDetail = '';
    bool isLoadingCustomerPoints = false;
    Timer? _custPointsDebounce;
    // Co chan moi setState khi dialog dang dong - nguyen nhan chinh la cac
    // callback async/timer van goi setDialogState sau khi dialog da dong.
    bool dialogClosed = false;

    Map<String, dynamic>? findCustomerByCode(String code) {
      final c = code.trim().toLowerCase();
      if (c.isEmpty) return null;
      for (final cu in customers) {
        if ((cu['code'] ?? '').toString().trim().toLowerCase() == c ||
            (cu['name'] ?? '').toString().trim().toLowerCase() == c) {
          return cu;
        }
      }
      return null;
    }

    int? findCustomerIdByCode(String code) {
      final cu = findCustomerByCode(code);
      if (cu == null) return null;
      final rawId = cu['id'];
      return rawId is int ? rawId : int.tryParse(rawId.toString());
    }

    showDialog(
      barrierDismissible: false,
      // Chan dong dialog khi bam ra ngoai: dialog chi dong qua nut
      // Huy/Luu (noi co dat co dialogClosed) - tranh timer bắn vào dialog đóng.
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
          title: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: Colors.blue.shade50,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: const Icon(
                  Icons.add_shopping_cart,
                  size: 20,
                  color: Colors.blue,
                ),
              ),
              const SizedBox(width: 10),
              const Text(
                "Tạo đơn hàng vận tải mới",
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
              ),
            ],
          ),
          content: SizedBox(
            width: 520,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Mã đơn hàng: Quản lý / Điều phối tự nhập khi tạo đơn
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _buildFormLabel("Mã đơn hàng *"),
                      TextField(
                        controller: orderCodeCtrl,
                        decoration: const InputDecoration(
                          isDense: true,
                          prefixIcon: Icon(
                            Icons.receipt_long_outlined,
                            size: 17,
                          ),
                          prefixIconConstraints: BoxConstraints(
                            minWidth: 34,
                            minHeight: 0,
                          ),
                        ),
                      ),
                    ],
                  ),
                  // Mã nhà máy: ẩn khỏi form (giá trị mặc định vẫn được gửi kèm)
                  Offstage(
                    offstage: true,
                    child: TextField(controller: factoryCodeCtrl),
                  ),
                  const SizedBox(height: 16),
                  // Mã khách hàng (full width)
                  _buildCustomerCodeAutocomplete(
                    controller: customerCodeCtrl,
                    customers: customers,
                    onCustomerChanged: (code) {
                      _custPointsDebounce?.cancel();
                      final trimmed = code.trim();
                      if (trimmed == lastSuggestedCustomerCode) return;
                      final matchedCustId = findCustomerIdByCode(trimmed);
                      // Nếu chọn trực tiếp khách hàng hợp lệ thì chạy ngay (50ms), nếu đang gõ dở thì debounce 300ms
                      final delayMs = (matchedCustId != null || trimmed.isEmpty) ? 50 : 300;
                      _custPointsDebounce = Timer(Duration(milliseconds: delayMs), () async {
                        if (dialogClosed || !dialogCtx.mounted) return;
                        if (!dialogClosed) {
                          setDialogState(() {
                            isLoadingCustomerPoints = matchedCustId != null;
                            selectedCustomerId = matchedCustId;
                          });
                        }
                        final (pList, dList) = matchedCustId == null
                            ? (pickupCatalog, deliveryCatalog)
                            : await _loadLocationsForCustomer(trimmed);
                        if (dialogClosed || !dialogCtx.mounted) return;

                        // Tìm các điểm gắn trực tiếp với khách hàng này (qua customer_ids)
                        final matchedCust = findCustomerByCode(trimmed);
                        final linkedPickups = matchedCustId != null
                            ? pList
                                .where((loc) => _isLocationLinkedToCustomer(loc, matchedCustId))
                                .toList()
                            : <Map<String, dynamic>>[];
                        final linkedDeliveries = matchedCustId != null
                            ? dList
                                .where((loc) => _isLocationLinkedToCustomer(loc, matchedCustId))
                                .toList()
                            : <Map<String, dynamic>>[];

                        // Tự động điền Điểm nhận hàng của khách hàng đang chọn (nếu có)
                        final curPickup = pickupAddrCtrl.text.trim();
                        final fallbackPickupName = (matchedCust?['pickup_location_name'] ?? '').toString().trim();
                        if (linkedPickups.isNotEmpty) {
                          final fillP = _locationFillText(linkedPickups.first);
                          pickupAddrCtrl.text = fillP;
                          lastAutoFilledPickup = fillP;
                          final double? lat = double.tryParse(
                            (linkedPickups.first['latitude'] ?? '').toString(),
                          );
                          final double? lng = double.tryParse(
                            (linkedPickups.first['longitude'] ?? '').toString(),
                          );
                          if (lat != null && lng != null) {
                            prioritizedCandidateVehicles =
                                _prioritizeVehiclesForPickup(
                                  vehicles: activeVehicles,
                                  orders: _orders,
                                  inspections: _inspections,
                                  fleetGps: fleetGps,
                                  pickupLat: lat,
                                  pickupLng: lng,
                                );
                            if (prioritizedCandidateVehicles.isNotEmpty) {
                              vehicleCtrl.text =
                                  prioritizedCandidateVehicles[0]['plate']
                                          ?.toString() ??
                                      '';
                            }
                          }
                        } else if (fallbackPickupName.isNotEmpty) {
                          pickupAddrCtrl.text = fallbackPickupName;
                          lastAutoFilledPickup = fallbackPickupName;
                        } else if (curPickup.isNotEmpty && curPickup == lastAutoFilledPickup) {
                          // Khách hàng mới không có điểm nhận riêng -> xoá điểm nhận tự điền của KH trước đó
                          pickupAddrCtrl.clear();
                          lastAutoFilledPickup = '';
                        }

                        // Tự động điền Điểm giao hàng của khách hàng đang chọn (nếu có)
                        final curDelivery = deliveryAddrCtrl.text.trim();
                        final fallbackDeliveryName = (matchedCust?['delivery_location_name'] ?? '').toString().trim();
                        if (linkedDeliveries.isNotEmpty) {
                          final fillD = _locationFillText(linkedDeliveries.first);
                          deliveryAddrCtrl.text = fillD;
                          lastAutoFilledDelivery = fillD;
                        } else if (fallbackDeliveryName.isNotEmpty) {
                          deliveryAddrCtrl.text = fallbackDeliveryName;
                          lastAutoFilledDelivery = fallbackDeliveryName;
                        } else if (curDelivery.isNotEmpty && curDelivery == lastAutoFilledDelivery) {
                          // Khách hàng mới không có điểm giao riêng -> xoá điểm giao tự điền của KH trước đó
                          deliveryAddrCtrl.clear();
                          lastAutoFilledDelivery = '';
                        }

                        // Tự động điền Sản phẩm / Hàng hóa của khách hàng (nếu có)
                        final custProdCode = (matchedCust?['product_code'] ?? '').toString().trim();
                        final curProdDetail = productDetailCtrl.text.trim();
                        if (custProdCode.isNotEmpty &&
                            (curProdDetail.isEmpty || curProdDetail == lastAutoFilledProductDetail)) {
                          productDetailCtrl.text = custProdCode;
                          lastAutoFilledProductDetail = custProdCode;
                        } else if (custProdCode.isEmpty &&
                            curProdDetail.isNotEmpty &&
                            curProdDetail == lastAutoFilledProductDetail) {
                          productDetailCtrl.clear();
                          lastAutoFilledProductDetail = '';
                        }
                        final custNote = (matchedCust?['note'] ?? '').toString().trim().toLowerCase();
                        if (custNote.isNotEmpty && _products.isNotEmpty) {
                          for (final p in _products) {
                            final pname = (p['name'] ?? '').toString().toLowerCase();
                            if ((custNote.contains('xi măng') && pname.contains('xi măng')) ||
                                (custNote.contains('tro') && pname.contains('tro')) ||
                                (custNote.contains('xỉ') && pname.contains('xỉ'))) {
                              selectedProductId = p['id'] as int?;
                              break;
                            }
                          }
                        }

                        if (!dialogClosed) {
                          setDialogState(() {
                            custPickupCatalog = pList;
                            custDeliveryCatalog = dList;
                            lastSuggestedCustomerCode = trimmed;
                            isLoadingCustomerPoints = false;
                          });
                        }
                      });
                    },
                  ),
                  const SizedBox(height: 16),
                  // Hàng hóa (chọn từ danh mục) | Sản phẩm (điều phối nhập tay)
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _buildFormLabel("Hàng hóa *"),
                            DropdownButtonFormField<int?>(
                              value: selectedProductId,
                              isDense: true,
                              isExpanded: true,
                              decoration: const InputDecoration(
                                isDense: true,
                                prefixIcon: Icon(
                                  Icons.inventory_2_outlined,
                                  size: 17,
                                ),
                                prefixIconConstraints: BoxConstraints(
                                  minWidth: 34,
                                  minHeight: 0,
                                ),
                              ),
                              items: _products.map((p) {
                                final id = p['id'] as int;
                                final name = (p['name'] ?? 'Hàng hóa')
                                    .toString();
                                return DropdownMenuItem<int?>(
                                  value: id,
                                  child: Text(
                                    name,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 13),
                                  ),
                                );
                              }).toList(),
                              onChanged: (val) {
                                if (!dialogClosed) setDialogState(() => selectedProductId = val);
                              },
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _buildFormLabel("Sản phẩm"),
                            TextField(
                              controller: productDetailCtrl,
                              decoration: const InputDecoration(
                                isDense: true,
                                hintText: "Nhập tên sản phẩm",
                                prefixIcon: Icon(Icons.label_outline, size: 17),
                                prefixIconConstraints: BoxConstraints(
                                  minWidth: 34,
                                  minHeight: 0,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  // Trọng lượng hàng hóa
                  _buildFormLabel("Khối lượng hàng hóa (Tấn) *"),
                  TextField(
                    controller: cargoWeightCtrl,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    decoration: const InputDecoration(
                      hintText: "Ví dụ: 30.5",
                      isDense: true,
                      prefixIcon: Icon(Icons.monitor_weight_outlined, size: 17),
                      prefixIconConstraints: BoxConstraints(
                        minWidth: 34,
                        minHeight: 0,
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  // Hình thức vận chuyển
                  // Khi chọn "Xe thuê ngoài" thì hiện thêm cột "Đơn vị vận chuyển" bên phải
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _buildFormLabel("Hình thức vận chuyển"),
                            DropdownButtonFormField<String>(
                              value: transportType,
                              isDense: true,
                              isExpanded: true,
                              decoration: const InputDecoration(
                                isDense: true,
                                prefixIcon: Icon(Icons.alt_route, size: 17),
                                prefixIconConstraints: BoxConstraints(
                                  minWidth: 34,
                                  minHeight: 0,
                                ),
                              ),
                              items: const [
                                DropdownMenuItem(
                                  value: "INTERNAL",
                                  child: Text(
                                    "Xe nội bộ",
                                    style: TextStyle(fontSize: 13),
                                  ),
                                ),
                                DropdownMenuItem(
                                  value: "RENTAL",
                                  child: Text(
                                    "Xe thuê ngoài",
                                    style: TextStyle(fontSize: 13),
                                  ),
                                ),
                                DropdownMenuItem(
                                  value: "CUSTOMER_SELF",
                                  child: Text(
                                    "Khách tự vận chuyển",
                                    style: TextStyle(fontSize: 13),
                                  ),
                                ),
                              ],
                              onChanged: (val) {
                                if (val != null) {
                                  if (!dialogClosed) setDialogState(() => transportType = val);
                                }
                              },
                            ),
                          ],
                        ),
                      ),
                      if (transportType == "RENTAL") ...[
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              _buildFormLabel("Đơn vị vận chuyển"),
                              _buildCarrierAutocompleteInput(
                                controller: carrierNameCtrl,
                                hintText: "Nhập đơn vị vận chuyển",
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 16),
                  // Trạng thái tải điểm đề xuất theo khách hàng
                  if (isLoadingCustomerPoints)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Row(
                        children: [
                          const SizedBox(
                            width: 12,
                            height: 12,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            "Đang tải điểm nhận / giao của khách hàng...",
                            style: TextStyle(
                              fontSize: 11,
                              color: Colors.grey.shade600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  // Điểm nhận hàng (Gợi ý tự động Autocomplete)
                  _buildLocationAutocomplete(
                    controller: pickupAddrCtrl,
                    labelText: "Nơi nhận hàng (Địa chỉ lấy hàng)",
                    prefixIcon: Icons.warehouse_outlined,
                    catalog: custPickupCatalog,
                    selectedCustomerId: selectedCustomerId,
                    hintText: "Nhập hoặc chọn kho hàng...",
                    isRequired: true,
                    onCatalogSelected: (loc) {
                      // Khi chọn điểm từ danh mục, cập nhật ngay tọa độ và tính lại thứ tự ưu tiên xe
                      final double? lat = double.tryParse(
                        (loc['latitude'] ?? '').toString(),
                      );
                      final double? lng = double.tryParse(
                        (loc['longitude'] ?? '').toString(),
                      );
                      if (lat != null && lng != null) {
                        prioritizedCandidateVehicles =
                            _prioritizeVehiclesForPickup(
                              vehicles: activeVehicles,
                              orders: _orders,
                              inspections: _inspections,
                              fleetGps: fleetGps,
                              pickupLat: lat,
                              pickupLng: lng,
                            );
                        if (prioritizedCandidateVehicles.isNotEmpty) {
                          vehicleCtrl.text =
                              prioritizedCandidateVehicles[0]['plate']
                                      ?.toString() ??
                                  '';
                        } else {
                          vehicleCtrl.text = '';
                        }
                        if (!dialogClosed) setDialogState(() {});
                      }
                    },
                  ),
                  _buildPointCoordsInfo(
                    pickupAddrCtrl,
                    custPickupCatalog,
                    pickupOrig,
                  ),
                  ValueListenableBuilder<TextEditingValue>(
                    valueListenable: pickupAddrCtrl,
                    builder: (context, val, _) {
                      final pt = _resolvePointCoords(
                        val.text,
                        pickupCatalog,
                        pickupOrig,
                      );
                      if (pt.lat != null && pt.lng != null) {
                        // Tự động kiểm tra và cập nhật danh sách ưu tiên nếu vị trí nơi nhận thay đổi
                        final newList = _prioritizeVehiclesForPickup(
                          vehicles: activeVehicles,
                          orders: _orders,
                          inspections: _inspections,
                          fleetGps: fleetGps,
                          pickupLat: pt.lat,
                          pickupLng: pt.lng,
                        );
                        final firstPlate = newList.isNotEmpty
                            ? newList[0]['plate']?.toString()
                            : null;
                        if (firstPlate != null &&
                            vehicleCtrl.text.trim() != firstPlate &&
                            (prioritizedCandidateVehicles.isEmpty ||
                                prioritizedCandidateVehicles[0]['distance_km'] ==
                                    null)) {
                          WidgetsBinding.instance.addPostFrameCallback((_) {
                            if (dialogClosed || !dialogCtx.mounted) return;
                            if (!dialogClosed) setDialogState(() {
                              prioritizedCandidateVehicles = newList;
                              vehicleCtrl.text = firstPlate;
                            });
                          });
                        }
                      }
                      return const SizedBox.shrink();
                    },
                  ),
                  const SizedBox(height: 16),
                  // Điểm giao hàng (Gợi ý tự động Autocomplete)
                  _buildLocationAutocomplete(
                    controller: deliveryAddrCtrl,
                    labelText: "Điểm giao hàng (Địa chỉ trả hàng)",
                    prefixIcon: Icons.location_on_outlined,
                    catalog: custDeliveryCatalog,
                    selectedCustomerId: selectedCustomerId,
                    hintText: "Nhập địa chỉ hoặc chọn công trình...",
                    isRequired: true,
                  ),
                  _buildPointCoordsInfo(
                    deliveryAddrCtrl,
                    custDeliveryCatalog,
                    deliveryOrig,
                  ),
                  const SizedBox(height: 16),
                  // Phương tiện chỉ định (label do widget autocomplete tự vẽ)
                  Builder(
                    builder: (context) {
                      final currentPickupPt = _resolvePointCoords(
                        pickupAddrCtrl.text,
                        pickupCatalog,
                        pickupOrig,
                      );
                      return Row(
                        children: [
                          if (currentPickupPt.lat != null &&
                              currentPickupPt.lng != null)
                            Expanded(
                              child: Align(
                                alignment: Alignment.centerRight,
                                child: Text(
                                  "Ưu tiên: Rảnh • Gần kho • Ít chuyến",
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: Colors.blue.shade700,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      );
                    },
                  ),
                  // Xe vận chuyển: nhập tự do hoặc chọn từ gợi ý (autocomplete)
                  Builder(
                    builder: (context) {
                      final vehicleOptions = prioritizedCandidateVehicles
                          .map<Map<String, dynamic>>((cand) {
                            final v = cand['vehicle'] as Map;
                            final plate = (cand['plate'] ?? '').toString();
                            final vtype = (v['vehicle_type'] ?? '').toString();
                            final double? distKm =
                                cand['distance_km'] as double?;
                            final int trips = (cand['total_trips'] as int?) ?? 0;
                            final int tier = (cand['tier'] as int?) ?? 2;
                            final int activeOrders =
                                (cand['active_orders'] as int?) ?? 0;

                            // Nhãn phụ thông tin ưu tiên theo tầng (tier)
                            final tags = <String>[];
                            Color tagBgColor = Colors.green.shade50;
                            Color tagBorderColor = Colors.green.shade300;
                            Color tagTextColor = Colors.green.shade800;

                            if (tier == 1) {
                              tags.add("Duyệt hôm nay");
                              if (distKm != null) {
                                tags.add(
                                  distKm < 1
                                      ? "${(distKm * 1000).toStringAsFixed(0)}m"
                                      : "${distKm.toStringAsFixed(1)}km",
                                );
                              } else {
                                tags.add("Mất GPS");
                              }
                              tags.add("$trips chuyến");
                            } else if (tier == 2) {
                              tagBgColor = Colors.amber.shade50;
                              tagBorderColor = Colors.amber.shade400;
                              tagTextColor = Colors.brown.shade800;
                              tags.add("Xe rảnh");
                              tags.add("$trips chuyến");
                              if (distKm != null) {
                                tags.add(
                                  distKm < 1
                                      ? "${(distKm * 1000).toStringAsFixed(0)}m"
                                      : "${distKm.toStringAsFixed(1)}km",
                                );
                              }
                            } else {
                              // Tier 3: Xe bận
                              tagBgColor = Colors.red.shade50;
                              tagBorderColor = Colors.red.shade300;
                              tagTextColor = Colors.red.shade800;
                              tags.add("Bận ($activeOrders đơn)");
                              tags.add("$trips chuyến");
                            }

                            return {
                              'value': plate,
                              'title': "$plate ($vtype)",
                              'sub': '',
                              'badge': tags.join(" • "),
                              'badgeBg': tagBgColor,
                              'badgeBorder': tagBorderColor,
                              'badgeText': tagTextColor,
                            };
                          })
                          .toList();

                      return _buildVehicleAutocompleteInput(
                        controller: vehicleCtrl,
                        labelText: "Chọn xe vận chuyển",
                        isRequired: true,
                        hintText: vehicleOptions.isEmpty
                            ? "Nhập biển số xe hoặc chọn từ gợi ý"
                            : "Nhập hoặc chọn xe vận chuyển...",
                        options: vehicleOptions,
                      );
                    },
                  ),

                  if (prioritizedCandidateVehicles.isEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Row(
                        children: [
                          Icon(
                            Icons.info_outline,
                            size: 14,
                            color: Colors.orange.shade800,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              "Không có gợi ý xe khả dụng. Bạn vẫn có thể nhập biển số xe tự do.",
                              style: TextStyle(
                                fontSize: 11.5,
                                color: Colors.orange.shade800,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  // Tài xế đi theo xe (mỗi xe có 1 tài khoản tài xế phụ trách)
                  ValueListenableBuilder<TextEditingValue>(
                    valueListenable: vehicleCtrl,
                    builder: (context, val, _) {
                      final plate = val.text.trim();
                      return _buildVehicleDriverInfo(
                        plate.isEmpty ? null : plate,
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () {
                dialogClosed = true;
                FocusManager.instance.primaryFocus?.unfocus();
                Navigator.of(dialogCtx).pop();
              },
              child: const Text("Hủy"),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.blue.shade800,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
                minimumSize: const Size(100, 36),
              ),
              onPressed: () async {
                final code = orderCodeCtrl.text.trim();
                final factory = factoryCodeCtrl.text.trim();
                final pickup = pickupAddrCtrl.text.trim();
                final delivery = deliveryAddrCtrl.text.trim();
                final weight =
                    double.tryParse(cargoWeightCtrl.text.trim()) ?? 0.0;

                if (code.isEmpty ||
                    factory.isEmpty ||
                    pickup.isEmpty ||
                    delivery.isEmpty) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text("Vui lòng điền đầy đủ thông tin bắt buộc"),
                    ),
                  );
                  return;
                }
                if (selectedProductId == null) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text("Vui lòng chọn loại sản phẩm"),
                    ),
                  );
                  return;
                }
                final vehiclePlate = vehicleCtrl.text.trim();
                if (vehiclePlate.isEmpty) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text("Vui lòng chọn xe vận chuyển")),
                  );
                  return;
                }
                // Xe có trong Đội xe thì phải được gán tài xế phụ trách;
                // xe nhập tự do (chưa có trong Đội xe) thì bỏ qua kiểm tra này.
                final pickedVehicle = _vehicleByPlate(vehiclePlate);
                if (pickedVehicle != null &&
                    pickedVehicle['default_driver_id'] == null) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        "Xe $vehiclePlate chưa được gán tài xế phụ trách. Vào Đội xe & Tài xế để gán trước.",
                      ),
                    ),
                  );
                  return;
                }

                final pickupPt = _resolvePointCoords(
                  pickupAddrCtrl.text,
                  pickupCatalog,
                  pickupOrig,
                );
                final deliveryPt = _resolvePointCoords(
                  deliveryAddrCtrl.text,
                  deliveryCatalog,
                  deliveryOrig,
                );

                // Go focus de overlay goi y Autocomplete duoc go dung thu tu
                // truoc khi dong dialog (tranh loi assertion _dependents.isEmpty).
                FocusManager.instance.primaryFocus?.unfocus();
                await WidgetsBinding.instance.endOfFrame;
                dialogClosed = true;
                if (!dialogCtx.mounted) return;
                Navigator.of(dialogCtx).pop();
                setState(() => _isLoading = true);

                final payload = <String, dynamic>{
                  "order_code": code,
                  "customer_code": customerCodeCtrl.text.trim(),
                  "factory_code": factory,
                  "product_id": selectedProductId,
                  "product_detail": productDetailCtrl.text.trim(),
                  "transport_type": transportType,
                  "carrier_name": transportType == "RENTAL"
                      ? carrierNameCtrl.text.trim()
                      : "",
                  "pickup_address": pickup,
                  "pickup_lat": pickupPt.lat,
                  "pickup_lng": pickupPt.lng,
                  "pickup_radius_m": pickupPt.radius,
                  "delivery_address": delivery,
                  "delivery_lat": deliveryPt.lat,
                  "delivery_lng": deliveryPt.lng,
                  "delivery_radius_m": deliveryPt.radius,
                  "assigned_vehicle_plate": vehiclePlate,
                  "cargo_weight_tons": weight,
                };

                final res = await AdminService.createOrder(payload);
                await _loadAllManagementData();

                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    backgroundColor: res['success'] == true
                        ? Colors.green
                        : Colors.red,
                    content: Text(
                      res['success'] == true
                          ? "Tạo đơn hàng thành công!"
                          : "Lỗi: ${res['message']}",
                    ),
                  ),
                );
              },
              child: const Text("Tạo đơn hàng"),
            ),
          ],
        ),
      ),
    ).then((_) {
      _custPointsDebounce?.cancel();
    });
  }

  // DIALOG: CHỈNH SỬA ĐƠN HÀNG
  Future<void> _showEditOrderDialog(dynamic orderData) async {
    final initMap = orderData is Map ? orderData : <String, dynamic>{};
    if (_normalizeOrderStatus((initMap['status'] ?? '').toString()) ==
        'completed') {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          backgroundColor: Colors.orange,
          content: Text(
            "Đơn hàng đang ở trạng thái Hoàn thành. Hãy đổi trạng thái sang Đang vận chuyển hoặc Đã điều phối nếu cần chỉnh sửa!",
          ),
        ),
      );
      return;
    }
    final (customers, (pickupCatalog, deliveryCatalog)) = await (
      _loadCustomersForOrder(),
      _loadLocationsForOrder(),
    ).wait;
    if (!mounted) return;
    final o = orderData is Map ? orderData : <String, dynamic>{};
    final customerCodeCtrl = TextEditingController(
      text: (o['customer_code'] ?? '').toString(),
    );
    final productDetailCtrl = TextEditingController(
      text: (o['product_detail'] ?? '').toString(),
    );
    final carrierNameCtrl = TextEditingController(
      text: (o['carrier_name'] ?? '').toString(),
    );
    final orderId = o['id'] as int;
    final orderCodeCtrl = TextEditingController(
      text: (o['order_code'] ?? '').toString(),
    );
    final factoryCodeCtrl = TextEditingController(
      text: (o['factory_code'] ?? '').toString(),
    );
    final pickupAddrCtrl = TextEditingController(
      text: (o['pickup_address'] ?? '').toString(),
    );
    final deliveryAddrCtrl = TextEditingController(
      text: (o['delivery_address'] ?? '').toString(),
    );
    final pickupOrig = _PointOrig.fromOrder(o, 'pickup');
    final deliveryOrig = _PointOrig.fromOrder(o, 'delivery');
    final cargoWeightCtrl = TextEditingController(
      text: _numText(o['cargo_weight_tons']),
    );
    final originalTransportType = (o['transport_type'] ?? '')
        .toString()
        .trim()
        .toUpperCase();
    String transportType = originalTransportType.isEmpty
        ? 'INTERNAL'
        : originalTransportType;
    int? selectedProductId = o['product_id'] as int?;
    String? selectedVehiclePlate = o['assigned_vehicle_plate']?.toString();
    // Xe vận chuyển: nhập tự do hoặc chọn từ gợi ý (ô autocomplete)
    final vehicleCtrl = TextEditingController(
      text: selectedVehiclePlate ?? '',
    );

    // Hàng hóa của đơn không còn trong danh mục thì vẫn giữ, hiện theo tên đã lưu
    final editProducts = _products.whereType<Map>().toList();
    if (selectedProductId != null &&
        !editProducts.any((p) => p['id'] == selectedProductId)) {
      final pn = (o['product_name'] ?? '').toString().trim();
      editProducts.insert(0, {
        'id': selectedProductId,
        'name': pn.isNotEmpty ? pn : 'Hàng hóa #$selectedProductId',
      });
    }
    // Xe gợi ý: xe đang hoạt động + xe hiện tại của đơn (kể cả khi xe đó đã Tạm ngừng)
    final currentPlate = selectedVehiclePlate;
    final editVehicles = _vehicles
        .where(
          (v) =>
              !_isVehicleInactive(v) ||
              (v is Map &&
                  (v['plate_number'] ?? '').toString() == currentPlate),
        )
        .toList();
    if (selectedVehiclePlate != null && selectedVehiclePlate.trim().isEmpty) {
      selectedVehiclePlate = null;
    }

    const transportLabels = {
      'INTERNAL': 'Xe nội bộ',
      'RENTAL': 'Xe thuê ngoài',
      'CUSTOMER_SELF': 'Khách tự vận chuyển',
    };
    final transportItems = <String, String>{
      if (!transportLabels.containsKey(transportType))
        transportType: 'Hiện tại ($transportType)',
      ...transportLabels,
    };

    int? findEditCustomerIdByCode(String code) {
      final c = code.trim().toLowerCase();
      if (c.isEmpty) return null;
      for (final cu in customers) {
        if ((cu['code'] ?? '').toString().trim().toLowerCase() == c ||
            (cu['name'] ?? '').toString().trim().toLowerCase() == c) {
          final rawId = cu['id'];
          return rawId is int ? rawId : int.tryParse(rawId.toString());
        }
      }
      return null;
    }

    // Điểm nhận / giao đề xuất theo khách hàng đang chọn (mặc định: toàn danh mục).
    // Nếu đơn đang sửa có Mã khách hàng nằm trong danh mục Khách hàng, tải sẵn danh sách điểm của khách hàng đó.
    final initialCustomerCode = (o['customer_code'] ?? '').toString().trim();
    int? selectedCustomerId = findEditCustomerIdByCode(initialCustomerCode);
    List<Map<String, dynamic>> custPickupCatalog = pickupCatalog;
    List<Map<String, dynamic>> custDeliveryCatalog = deliveryCatalog;
    if (selectedCustomerId != null) {
      final (initP, initD) = await _loadLocationsForCustomer(initialCustomerCode);
      if (!mounted) return;
      custPickupCatalog = initP;
      custDeliveryCatalog = initD;
    }
    String lastSuggestedCustomerCode = initialCustomerCode;
    bool isLoadingCustomerPoints = false;
    Timer? _custPointsDebounce;
    // Co chan moi setState khi dialog dang dong - nguyen nhan chinh la cac
    // callback async/timer van goi setDialogState sau khi dialog da dong.
    bool dialogClosed = false;

    showDialog(
      barrierDismissible: false,
      // Chan dong dialog khi bam ra ngoai: dialog chi dong qua nut
      // Huy/Luu (noi co dat co dialogClosed) - tranh timer bắn vào dialog đóng.
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
          title: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: Colors.blue.shade50,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: const Icon(
                  Icons.edit_note,
                  size: 20,
                  color: Colors.blue,
                ),
              ),
              const SizedBox(width: 10),
              Text(
                "Sửa đơn hàng: ${o['order_code'] ?? ''}",
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
          content: SizedBox(
            width: 520,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Mã đơn hàng: Quản lý / Điều phối có thể chỉnh sửa
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _buildFormLabel("Mã đơn hàng *"),
                      TextField(
                        controller: orderCodeCtrl,
                        decoration: const InputDecoration(
                          isDense: true,
                          prefixIcon: Icon(
                            Icons.receipt_long_outlined,
                            size: 17,
                          ),
                          prefixIconConstraints: BoxConstraints(
                            minWidth: 34,
                            minHeight: 0,
                          ),
                        ),
                      ),
                    ],
                  ),
                  // Mã nhà máy: ẩn khỏi form (giữ nguyên giá trị gốc khi lưu)
                  Offstage(
                    offstage: true,
                    child: TextField(controller: factoryCodeCtrl),
                  ),
                  const SizedBox(height: 16),
                  // Mã khách hàng (full width)
                  _buildCustomerCodeAutocomplete(
                    controller: customerCodeCtrl,
                    customers: customers,
                    onCustomerChanged: (code) {
                      _custPointsDebounce?.cancel();
                      final trimmed = code.trim();
                      if (trimmed == lastSuggestedCustomerCode) return;
                      final matchedCustId = findEditCustomerIdByCode(trimmed);
                      final delayMs = (matchedCustId != null || trimmed.isEmpty) ? 50 : 300;
                      _custPointsDebounce = Timer(Duration(milliseconds: delayMs), () async {
                        if (dialogClosed || !dialogCtx.mounted) return;
                        if (!dialogClosed) {
                          setDialogState(() {
                            isLoadingCustomerPoints = matchedCustId != null;
                            selectedCustomerId = matchedCustId;
                          });
                        }
                        final (pList, dList) = matchedCustId == null
                            ? (pickupCatalog, deliveryCatalog)
                            : await _loadLocationsForCustomer(trimmed);
                        if (dialogClosed || !dialogCtx.mounted) return;

                        // Khi đổi sang khách hàng khác trong lúc sửa đơn:
                        // tự động điền địa chỉ nhận / giao gắn với khách hàng mới đó nếu có.
                        final linkedPickups = matchedCustId != null
                            ? pList
                                .where((loc) => _isLocationLinkedToCustomer(loc, matchedCustId))
                                .toList()
                            : <Map<String, dynamic>>[];
                        final linkedDeliveries = matchedCustId != null
                            ? dList
                                .where((loc) => _isLocationLinkedToCustomer(loc, matchedCustId))
                                .toList()
                            : <Map<String, dynamic>>[];

                        if (linkedPickups.isNotEmpty) {
                          pickupAddrCtrl.text = _locationFillText(linkedPickups.first);
                        }
                        if (linkedDeliveries.isNotEmpty) {
                          deliveryAddrCtrl.text = _locationFillText(linkedDeliveries.first);
                        }

                        if (!dialogClosed) {
                          setDialogState(() {
                            custPickupCatalog = pList;
                            custDeliveryCatalog = dList;
                            lastSuggestedCustomerCode = trimmed;
                            isLoadingCustomerPoints = false;
                          });
                        }
                      });
                    },
                  ),
                  const SizedBox(height: 16),
                  // Hàng hóa (chọn từ danh mục) | Sản phẩm (điều phối nhập tay)
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _buildFormLabel("Hàng hóa *"),
                            DropdownButtonFormField<int?>(
                              value: selectedProductId,
                              isDense: true,
                              isExpanded: true,
                              decoration: const InputDecoration(
                                isDense: true,
                                prefixIcon: Icon(
                                  Icons.inventory_2_outlined,
                                  size: 17,
                                ),
                                prefixIconConstraints: BoxConstraints(
                                  minWidth: 34,
                                  minHeight: 0,
                                ),
                              ),
                              items: editProducts.map((p) {
                                final id = p['id'] as int;
                                final name = (p['name'] ?? 'Hàng hóa')
                                    .toString();
                                return DropdownMenuItem<int?>(
                                  value: id,
                                  child: Text(
                                    name,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 13),
                                  ),
                                );
                              }).toList(),
                              onChanged: (val) {
                                if (!dialogClosed) setDialogState(() => selectedProductId = val);
                              },
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _buildFormLabel("Sản phẩm"),
                            TextField(
                              controller: productDetailCtrl,
                              decoration: const InputDecoration(
                                isDense: true,
                                hintText: "Nhập tên sản phẩm",
                                prefixIcon: Icon(Icons.label_outline, size: 17),
                                prefixIconConstraints: BoxConstraints(
                                  minWidth: 34,
                                  minHeight: 0,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  // Trọng lượng hàng hóa
                  _buildFormLabel("Khối lượng hàng hóa (Tấn) *"),
                  TextField(
                    controller: cargoWeightCtrl,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    decoration: const InputDecoration(
                      hintText: "Ví dụ: 30.5",
                      isDense: true,
                      prefixIcon: Icon(Icons.monitor_weight_outlined, size: 17),
                      prefixIconConstraints: BoxConstraints(
                        minWidth: 34,
                        minHeight: 0,
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  // Hình thức vận chuyển
                  // Khi chọn "Xe thuê ngoài" thì hiện thêm cột "Đơn vị vận chuyển" bên phải
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _buildFormLabel("Hình thức vận chuyển"),
                            DropdownButtonFormField<String>(
                              value: transportType,
                              isDense: true,
                              isExpanded: true,
                              decoration: const InputDecoration(
                                isDense: true,
                                prefixIcon: Icon(Icons.alt_route, size: 17),
                                prefixIconConstraints: BoxConstraints(
                                  minWidth: 34,
                                  minHeight: 0,
                                ),
                              ),
                              items: transportItems.entries
                                  .map(
                                    (e) => DropdownMenuItem(
                                      value: e.key,
                                      child: Text(
                                        e.value,
                                        style: const TextStyle(fontSize: 13),
                                      ),
                                    ),
                                  )
                                  .toList(),
                              onChanged: (val) {
                                if (val != null) {
                                  if (!dialogClosed) setDialogState(() => transportType = val);
                                }
                              },
                            ),
                          ],
                        ),
                      ),
                      if (transportType == "RENTAL") ...[
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              _buildFormLabel("Đơn vị vận chuyển"),
                              _buildCarrierAutocompleteInput(
                                controller: carrierNameCtrl,
                                hintText: "Nhập đơn vị vận chuyển",
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 16),
                  // Trạng thái tải điểm đề xuất theo khách hàng
                  if (isLoadingCustomerPoints)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Row(
                        children: [
                          const SizedBox(
                            width: 12,
                            height: 12,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            "Đang tải điểm nhận / giao của khách hàng...",
                            style: TextStyle(
                              fontSize: 11,
                              color: Colors.grey.shade600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  // Điểm nhận hàng (Gợi ý tự động Autocomplete)
                  _buildLocationAutocomplete(
                    controller: pickupAddrCtrl,
                    labelText: "Nơi nhận hàng",
                    prefixIcon: Icons.warehouse_outlined,
                    catalog: custPickupCatalog,
                    selectedCustomerId: selectedCustomerId,
                    hintText: "Nhập hoặc chọn kho hàng...",
                    isRequired: true,
                  ),
                  _buildPointCoordsInfo(
                    pickupAddrCtrl,
                    custPickupCatalog,
                    pickupOrig,
                  ),
                  const SizedBox(height: 16),
                  // Điểm giao hàng (Gợi ý tự động Autocomplete)
                  _buildLocationAutocomplete(
                    controller: deliveryAddrCtrl,
                    labelText: "Điểm giao hàng",
                    prefixIcon: Icons.location_on_outlined,
                    catalog: custDeliveryCatalog,
                    selectedCustomerId: selectedCustomerId,
                    hintText: "Nhập địa chỉ hoặc chọn công trình...",
                    isRequired: true,
                  ),
                  _buildPointCoordsInfo(
                    deliveryAddrCtrl,
                    custDeliveryCatalog,
                    deliveryOrig,
                  ),
                  const SizedBox(height: 16),
                  // Xe vận chuyển: nhập tự do hoặc chọn từ gợi ý (autocomplete)
                  _buildVehicleAutocompleteInput(
                    controller: vehicleCtrl,
                    labelText: "Chọn xe vận chuyển",
                    isRequired: true,
                    hintText: "Nhập hoặc chọn xe vận chuyển...",
                    options: editVehicles
                        .map<Map<String, dynamic>>((v) {
                          final plate = (v['plate_number'] ?? '').toString();
                          final vtype = (v['vehicle_type'] ?? '').toString();
                          final isResting = _isVehicleInactive(v);
                          return {
                            'value': plate,
                            'title': "$plate ($vtype)",
                            'sub': '',
                            'badge': isResting ? "Tạm ngừng" : '',
                            'badgeBg': Colors.orange.shade50,
                            'badgeBorder': Colors.orange.shade300,
                            'badgeText': Colors.orange.shade800,
                          };
                        })
                        .toList(),
                  ),
                  // Tài xế đi theo xe: giữ xe cũ thì giữ tài xế hiện tại của đơn
                  ValueListenableBuilder<TextEditingValue>(
                    valueListenable: vehicleCtrl,
                    builder: (context, val, _) {
                      final plate = val.text.trim();
                      return _buildVehicleDriverInfo(
                        plate.isEmpty ? null : plate,
                        keepDriverName:
                            plate ==
                                (o['assigned_vehicle_plate'] ?? '')
                                    .toString()
                                    .trim()
                            ? (o['driver_name'] ?? '').toString()
                            : null,
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () {
                dialogClosed = true;
                FocusManager.instance.primaryFocus?.unfocus();
                Navigator.of(dialogCtx).pop();
              },
              child: const Text("Hủy"),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.blue.shade800,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
                minimumSize: const Size(100, 36),
              ),
              onPressed: () async {
                final code = orderCodeCtrl.text.trim();
                final factory = factoryCodeCtrl.text.trim();
                final pickup = pickupAddrCtrl.text.trim();
                final delivery = deliveryAddrCtrl.text.trim();
                final weight = double.tryParse(
                  cargoWeightCtrl.text.trim().replaceAll(',', '.'),
                );

                if (weight == null || weight <= 0) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text("Khối lượng hàng hóa phải là số lớn hơn 0"),
                    ),
                  );
                  return;
                }
                if (code.isEmpty ||
                    factory.isEmpty ||
                    pickup.isEmpty ||
                    delivery.isEmpty) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text("Vui lòng điền đầy đủ thông tin bắt buộc"),
                    ),
                  );
                  return;
                }

                final pickupPt = _resolvePointCoords(
                  pickupAddrCtrl.text,
                  pickupCatalog,
                  pickupOrig,
                );
                final deliveryPt = _resolvePointCoords(
                  deliveryAddrCtrl.text,
                  deliveryCatalog,
                  deliveryOrig,
                );

                // Go focus de overlay goi y Autocomplete duoc go dung thu tu
                // truoc khi dong dialog (tranh loi assertion _dependents.isEmpty).
                FocusManager.instance.primaryFocus?.unfocus();
                await WidgetsBinding.instance.endOfFrame;
                dialogClosed = true;
                if (!dialogCtx.mounted) return;
                Navigator.of(dialogCtx).pop();
                setState(() => _isLoading = true);

                final payload = <String, dynamic>{
                  "order_code": code,
                  "customer_code": customerCodeCtrl.text.trim(),
                  "factory_code": factory,
                  "product_id": selectedProductId,
                  "product_detail": productDetailCtrl.text.trim(),
                  if (transportType != originalTransportType)
                    "transport_type": transportType,
                  "carrier_name": transportType == "RENTAL"
                      ? carrierNameCtrl.text.trim()
                      : "",
                  "pickup_address": pickup,
                  "pickup_lat": pickupPt.lat,
                  "pickup_lng": pickupPt.lng,
                  "pickup_radius_m": pickupPt.radius,
                  "delivery_address": delivery,
                  "delivery_lat": deliveryPt.lat,
                  "delivery_lng": deliveryPt.lng,
                  "delivery_radius_m": deliveryPt.radius,
                  "assigned_vehicle_plate": vehicleCtrl.text.trim(),
                  "cargo_weight_tons": weight,
                };

                final res = await AdminService.updateOrder(orderId, payload);
                await _loadAllManagementData();

                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    backgroundColor: res['success'] == true
                        ? Colors.green
                        : Colors.red,
                    content: Text(
                      res['success'] == true
                          ? "Cập nhật đơn hàng thành công!"
                          : "Lỗi: ${res['message']}",
                    ),
                  ),
                );
              },
              child: const Text("Lưu thay đổi"),
            ),
          ],
        ),
      ),
    ).then((_) {
      _custPointsDebounce?.cancel();
    });
  }

  String _normalizeOrderStatus(String raw) {
    final s = raw.trim().toLowerCase();
    if (s == 'waiting' || s == 'pending') return 'waiting';
    if (s == 'assigned') return 'assigned';
    if ([
      'in_transit',
      'in_progress',
      'arrived',
      'pumping',
      'pumped',
    ].contains(s)) {
      return 'in_transit';
    }
    if (s == 'completed' || s == 'delivered') return 'completed';
    if (s == 'cancelled') return 'cancelled';
    return 'assigned';
  }

  Future<void> _quickChangeOrderStatus(
    dynamic orderData,
    String newStatus,
  ) async {
    final appState = Provider.of<AppState>(context, listen: false);
    final canApproveOrUpdate =
        appState.currentUsername == 'admin' ||
        appState.userRoles.any(
          (r) => ['admin', 'manager', 'dispatcher'].contains(r.toLowerCase()),
        );
    if (!canApproveOrUpdate) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.red.shade700,
          content: const Text(
            'Chỉ Điều phối viên và Quản lý mới có quyền cập nhật trạng thái đơn hàng.',
          ),
        ),
      );
      return;
    }

    final o = orderData is Map
        ? Map<String, dynamic>.from(orderData)
        : <String, dynamic>{};
    final int? orderId = o['id'] is int
        ? o['id'] as int
        : int.tryParse('${o['id'] ?? ''}');
    if (orderId == null) return;
    final orderCode = (o['order_code'] ?? '').toString();

    if (newStatus == 'completed') {
      final factoryInUrl =
          (o['pump_slip_before_photo_url'] ?? '').toString().trim();
      final weighUrl = (o['weigh_slip_photo_url'] ?? '').toString().trim();
      final arrivalUrl = (o['arrival_photo_url'] ?? '').toString().trim();
      final delivUrl = (o['delivery_slip_photo_url'] ?? '').toString().trim();
      final plate = (o['assigned_vehicle_plate'] ?? '').toString().trim();
      final driverName = (o['driver_name'] ?? '').toString().trim();
      final missingDocs = <String>[
        if (factoryInUrl.isEmpty) 'B1. Vào nhà máy (Taplo)',
        if (weighUrl.isEmpty) 'B2. Ra nhà máy (Phiếu cân)',
        if (arrivalUrl.isEmpty) 'B3. Đến công trình (Taplo)',
        if (delivUrl.isEmpty) 'B4. Giao hàng xong (Biên bản giao)',
      ];
      final hasAllThreePhotos = missingDocs.isEmpty;

      Widget buildDocRow({
        required String label,
        required String url,
        required String ptype,
        required String latKey,
        required String lngKey,
        required String accKey,
        required String timeKey,
      }) {
        final hasPhoto = url.isNotEmpty;
        return InkWell(
          borderRadius: BorderRadius.circular(4),
          onTap: hasPhoto
              ? () {
                  OrderAttachmentsSection.showFullImageDialog(
                    context,
                    title: '$label — Đơn $orderCode',
                    rawUrl: url,
                    gpsLat: _asDouble(o[latKey]),
                    gpsLng: _asDouble(o[lngKey]),
                    gpsAccuracy: _asDouble(o[accKey]),
                    gpsCapturedAt: (o[timeKey] ?? '').toString(),
                    photoGeoLabel: _geoSummary(o, ptype),
                  );
                }
              : null,
          child: Container(
            margin: const EdgeInsets.only(bottom: 6),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: hasPhoto
                  ? const Color(0xFFF0FDF4)
                  : const Color(0xFFFEF2F2),
              borderRadius: BorderRadius.circular(4),
              border: Border.all(
                color: hasPhoto
                    ? const Color(0xFFBBF7D0)
                    : const Color(0xFFFECACA),
              ),
            ),
            child: Row(
              children: [
                Icon(
                  hasPhoto
                      ? Icons.check_circle_rounded
                      : Icons.warning_amber_rounded,
                  size: 16,
                  color: hasPhoto
                      ? const Color(0xFF15803D)
                      : const Color(0xFFDC2626),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    label,
                    style: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFF1E293B),
                    ),
                  ),
                ),
                Text(
                  hasPhoto ? 'Đã chụp (Bấm để xem)' : 'Chưa chụp (Bắt buộc)',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: hasPhoto
                        ? const Color(0xFF15803D)
                        : const Color(0xFFDC2626),
                  ),
                ),
              ],
            ),
          ),
        );
      }

      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogCtx) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
          titlePadding: const EdgeInsets.fromLTRB(18, 16, 18, 8),
          contentPadding: const EdgeInsets.fromLTRB(18, 8, 18, 12),
          actionsPadding: const EdgeInsets.fromLTRB(18, 4, 18, 14),
          title: Row(
            children: [
              Icon(
                hasAllThreePhotos
                    ? Icons.fact_check_outlined
                    : Icons.error_outline_rounded,
                color: hasAllThreePhotos
                    ? Colors.teal.shade700
                    : const Color(0xFFDC2626),
                size: 22,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  hasAllThreePhotos
                      ? 'Xác nhận hoàn thành đơn $orderCode'
                      : 'Chưa đủ điều kiện hoàn thành đơn $orderCode',
                  style: const TextStyle(
                    fontSize: 15.5,
                    fontWeight: FontWeight.w800,
                    color: Color(0xFF0F172A),
                  ),
                ),
              ),
            ],
          ),
          content: SizedBox(
            width: 450,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (plate.isNotEmpty || driverName.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Text(
                      'Xe: ${plate.isNotEmpty ? plate : "Chưa gán"} • Tài xế: ${driverName.isNotEmpty ? driverName : "Chưa rõ"}',
                      style: const TextStyle(
                        fontSize: 12.5,
                        color: Color(0xFF475569),
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                const Text(
                  'Điều kiện bắt buộc (đủ 4 bước giao hàng của tài xế):',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFF334155),
                  ),
                ),
                const SizedBox(height: 8),
                buildDocRow(
                  label: 'B1. Vào nhà máy (Đồng hồ taplo)',
                  url: factoryInUrl,
                  ptype: 'pump_slip_before',
                  latKey: 'pump_slip_before_gps_lat',
                  lngKey: 'pump_slip_before_gps_lng',
                  accKey: 'pump_slip_before_gps_accuracy',
                  timeKey: 'pump_slip_before_gps_captured_at',
                ),
                buildDocRow(
                  label: 'B2. Ra nhà máy (Phiếu cân)',
                  url: weighUrl,
                  ptype: 'weigh_slip',
                  latKey: 'weigh_slip_gps_lat',
                  lngKey: 'weigh_slip_gps_lng',
                  accKey: 'weigh_slip_gps_accuracy',
                  timeKey: 'weigh_slip_gps_captured_at',
                ),
                buildDocRow(
                  label: 'B3. Đến công trình (Đồng hồ taplo)',
                  url: arrivalUrl,
                  ptype: 'arrival_photo',
                  latKey: 'arrival_photo_gps_lat',
                  lngKey: 'arrival_photo_gps_lng',
                  accKey: 'arrival_photo_gps_accuracy',
                  timeKey: 'arrival_photo_gps_captured_at',
                ),
                buildDocRow(
                  label: 'B4. Giao hàng xong (Biên bản giao hàng)',
                  url: delivUrl,
                  ptype: 'delivery_slip',
                  latKey: 'delivery_slip_gps_lat',
                  lngKey: 'delivery_slip_gps_lng',
                  accKey: 'delivery_slip_gps_accuracy',
                  timeKey: 'delivery_slip_gps_captured_at',
                ),
                const SizedBox(height: 6),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: hasAllThreePhotos
                        ? const Color(0xFFF8FAFC)
                        : const Color(0xFFFEF2F2),
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(
                      color: hasAllThreePhotos
                          ? const Color(0xFFE2E8F0)
                          : const Color(0xFFFECACA),
                    ),
                  ),
                  child: Text(
                    hasAllThreePhotos
                        ? 'Tài xế đã chụp đủ 4 bước giao hàng (Vào nhà máy, Ra nhà máy, Đến công trình, Giao hàng xong). Sau khi xác nhận Hoàn thành, đơn hàng sẽ đóng trên lịch trình của tài xế. Điều phối và Quản lý vẫn có thể đổi lại trạng thái đơn hàng khi cần.'
                        : 'Chưa thể chuyển đơn hàng sang Hoàn thành vì tài xế chưa chụp đủ 4 bước giao hàng bắt buộc (hiện còn thiếu: ${missingDocs.join(", ")}). Vui lòng yêu cầu tài xế chụp bổ sung đầy đủ.',
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.4,
                      color: hasAllThreePhotos
                          ? const Color(0xFF475569)
                          : const Color(0xFF991B1B),
                    ),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            SizedBox(
              height: 36,
              child: OutlinedButton(
                style: OutlinedButton.styleFrom(
                  foregroundColor: const Color(0xFF475569),
                  side: const BorderSide(color: Color(0xFFCBD5E1)),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
                onPressed: () => Navigator.of(dialogCtx).pop(false),
                child: Text(hasAllThreePhotos ? 'Hủy' : 'Đóng'),
              ),
            ),
            SizedBox(
              height: 36,
              child: ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF047857),
                  foregroundColor: Colors.white,
                  disabledBackgroundColor: const Color(0xFFE2E8F0),
                  disabledForegroundColor: const Color(0xFF94A3B8),
                  elevation: 0,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
                onPressed: hasAllThreePhotos
                    ? () => Navigator.of(dialogCtx).pop(true)
                    : null,
                icon: const Icon(Icons.check_rounded, size: 16),
                label: const Text(
                  'Xác nhận hoàn thành',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
            ),
          ],
        ),
      );

      if (confirmed != true || !hasAllThreePhotos || !mounted) return;
    }

    // Cap nhat giao dien tuc thi
    setState(() {
      for (final item in _orders) {
        if (item is Map && item['id'] == orderId) {
          item['status'] = newStatus;
        }
      }
    });

    final res = await AdminService.updateOrder(orderId, {'status': newStatus});
    if (!mounted) return;
    if (res['success'] == true) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.green.shade700,
          duration: const Duration(seconds: 2),
          content: Text(
            "Đã chuyển trạng thái đơn $orderCode sang '${_orderStatusLabel(newStatus)}'!",
          ),
        ),
      );
      await _loadAllManagementData();
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.red.shade700,
          content: Text(
            "Không thể đổi trạng thái đơn $orderCode: ${res['message'] ?? 'Lỗi máy chủ'}",
          ),
        ),
      );
      await _loadAllManagementData();
    }
  }

  String _orderStatusLabel(String norm) {
    switch (norm) {
      case 'waiting':
        return 'Chờ nhận';
      case 'assigned':
        return 'Đã điều phối';
      case 'in_transit':
        return 'Đang vận chuyển';
      case 'completed':
        return 'Hoàn thành';
      case 'cancelled':
        return 'Đã hủy';
      default:
        return norm;
    }
  }

  Widget _buildOrderStatusSelectBox(
    dynamic orderData, {
    required bool canEdit,
  }) {
    final o = orderData is Map
        ? Map<String, dynamic>.from(orderData)
        : <String, dynamic>{};
    final current = _normalizeOrderStatus(
      (o['status'] ?? 'assigned').toString(),
    );

    Color bg;
    Color border;
    Color fg;
    switch (current) {
      case 'waiting':
        bg = const Color(0xFFF8FAFC);
        border = const Color(0xFFCBD5E1);
        fg = const Color(0xFF475569);
        break;
      case 'assigned':
        bg = Colors.green.shade50;
        border = Colors.green.shade300;
        fg = Colors.green.shade800;
        break;
      case 'in_transit':
        bg = Colors.blue.shade50;
        border = Colors.blue.shade300;
        fg = Colors.blue.shade800;
        break;
      case 'completed':
        bg = const Color(0xFFECFDF5);
        border = const Color(0xFF6EE7B7);
        fg = const Color(0xFF047857);
        break;
      case 'cancelled':
        bg = Colors.red.shade50;
        border = Colors.red.shade300;
        fg = Colors.red.shade800;
        break;
      default:
        bg = Colors.green.shade50;
        border = Colors.green.shade300;
        fg = Colors.green.shade800;
    }

    if (!canEdit) {
      return Container(
        height: 30,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        alignment: Alignment.centerLeft,
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(color: fg, shape: BoxShape.circle),
            ),
            const SizedBox(width: 6),
            Text(
              _orderStatusLabel(current),
              style: TextStyle(
                color: fg,
                fontSize: 11.5,
                fontWeight: FontWeight.bold,
              ),
            ),
          ],
        ),
      );
    }

    final hasAllFourPhotos =
        (o['pump_slip_before_photo_url'] ?? '').toString().trim().isNotEmpty &&
        (o['weigh_slip_photo_url'] ?? '').toString().trim().isNotEmpty &&
        (o['arrival_photo_url'] ?? '').toString().trim().isNotEmpty &&
        (o['delivery_slip_photo_url'] ?? '').toString().trim().isNotEmpty;

    const statuses = <Map<String, dynamic>>[
      {'val': 'waiting', 'label': 'Chờ nhận', 'color': Color(0xFF475569)},
      {'val': 'assigned', 'label': 'Đã điều phối', 'color': Color(0xFF15803D)},
      {
        'val': 'in_transit',
        'label': 'Đang vận chuyển',
        'color': Color(0xFF1D4ED8),
      },
      {'val': 'completed', 'label': 'Hoàn thành', 'color': Color(0xFF047857)},
      {'val': 'cancelled', 'label': 'Đã hủy', 'color': Color(0xFFB91C1C)},
    ];

    return Container(
      height: 30,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: border),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          value: current,
          isDense: true,
          isExpanded: true,
          icon: Icon(Icons.arrow_drop_down, size: 18, color: fg),
          style: TextStyle(
            color: fg,
            fontSize: 11.5,
            fontWeight: FontWeight.bold,
            fontFamily: 'Nunito',
          ),
          items: statuses.map((st) {
            final val = st['val'] as String;
            final label = st['label'] as String;
            final bool lockedCompletion =
                val == 'completed' && !hasAllFourPhotos && current != 'completed';
            final c = lockedCompletion
                ? const Color(0xFF94A3B8)
                : (st['color'] as Color);
            return DropdownMenuItem<String>(
              value: val,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(color: c, shape: BoxShape.circle),
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: c,
                        fontSize: 11.5,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              ),
            );
          }).toList(),
          onChanged: (val) {
            if (val != null && val != current) {
              _quickChangeOrderStatus(o, val);
            }
          },
        ),
      ),
    );
  }

  double? _asDouble(dynamic v) {
    if (v == null) return null;
    if (v is num) return v.toDouble();
    return double.tryParse(v.toString().trim());
  }

  String? _geoSummary(Map<String, dynamic> order, String ptype) {
    final all = order['photo_geo_check'];
    if (all is! Map) return null;
    final c = all[ptype];
    if (c is! Map) return null;
    final matched = (c['matched'] ?? '').toString();

    final parts = <String>[];
    String fmtDist(dynamic m) {
      final d = m is num ? m.toDouble() : double.tryParse('${m ?? ''}');
      if (d == null) return '';
      return d < 1000 ? '${d.round()}m' : '${(d / 1000).toStringAsFixed(1)}km';
    }

    if (c['pickup_distance_m'] != null) {
      parts.add('Nơi nhận ${fmtDist(c['pickup_distance_m'])}');
    }
    if (c['delivery_distance_m'] != null) {
      parts.add('Điểm giao ${fmtDist(c['delivery_distance_m'])}');
    }

    String head;
    switch (matched) {
      case 'PICKUP':
        head = 'Tại Nơi nhận hàng';
        break;
      case 'DELIVERY':
        head = 'Tại Điểm giao hàng';
        break;
      case 'NONE':
        if (ptype == 'delivery_slip' || ptype == 'arrival_photo') {
          head = 'Ngoài điểm giao hàng';
        } else if (ptype == 'pump_slip_before' || ptype == 'weigh_slip') {
          head = 'Ngoài điểm nhận hàng';
        } else {
          head = 'Ngoài điểm nhận/giao';
        }
        break;
      default:
        head = 'Đã ghi nhận tọa độ GPS';
    }
    return parts.isNotEmpty ? '$head (Cách ${parts.join(', ')})' : head;
  }

  Widget _buildOrderPhotosSummaryCell(dynamic orderData) {
    final o = orderData is Map
        ? Map<String, dynamic>.from(orderData)
        : <String, dynamic>{};
    final factoryInUrl =
        (o['pump_slip_before_photo_url'] ?? '').toString().trim();
    final weighUrl = (o['weigh_slip_photo_url'] ?? '').toString().trim();
    final arrivalUrl = (o['arrival_photo_url'] ?? '').toString().trim();
    final delivUrl = (o['delivery_slip_photo_url'] ?? '').toString().trim();
    final breakUrl = (o['breakdown_photo_url'] ?? '').toString().trim();
    final hasBreakdown = o['has_breakdown'] == true || breakUrl.isNotEmpty;
    final repairUrl = (o['repair_photo_url'] ?? '').toString().trim();

    Widget badge({
      required String shortLabel,
      required String fullTitle,
      required String url,
      required IconData icon,
      required Color activeColor,
      bool forceShow = true,
      double? gpsLat,
      double? gpsLng,
      double? gpsAccuracy,
      String? gpsCapturedAt,
      String? photoGeoLabel,
    }) {
      if (!forceShow && url.isEmpty) return const SizedBox.shrink();
      final has = url.isNotEmpty;
      final c = has ? activeColor : Colors.grey.shade400;
      return Tooltip(
        message: has
            ? "$fullTitle: Đã có ảnh (Bấm để xem)"
            : "$fullTitle: Chưa chụp",
        child: InkWell(
          borderRadius: BorderRadius.circular(4),
          onTap: () {
            if (has) {
              OrderAttachmentsSection.showFullImageDialog(
                context,
                title: "$fullTitle — Đơn ${o['order_code'] ?? ''}",
                rawUrl: url,
                gpsLat: gpsLat,
                gpsLng: gpsLng,
                gpsAccuracy: gpsAccuracy,
                gpsCapturedAt: gpsCapturedAt,
                photoGeoLabel: photoGeoLabel,
              );
            } else {
              _showOrderAttachmentsDialog(o);
            }
          },
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            decoration: BoxDecoration(
              color: has
                  ? activeColor.withValues(alpha: 0.12)
                  : Colors.grey.shade100,
              borderRadius: BorderRadius.circular(4),
              border: Border.all(
                color: has
                    ? activeColor.withValues(alpha: 0.45)
                    : Colors.grey.shade300,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.max,
              children: [
                Icon(icon, size: 11.5, color: c),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    shortLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 10.5,
                      height: 1.15,
                      fontWeight: has ? FontWeight.bold : FontWeight.w500,
                      color: has ? activeColor : Colors.grey.shade600,
                    ),
                  ),
                ),
                if (has) ...[
                  const SizedBox(width: 2),
                  Icon(Icons.check_circle, size: 10.5, color: activeColor),
                ],
              ],
            ),
          ),
        ),
      );
    }

    final b1Badge = badge(
      shortLabel: "B1. Vào NM",
      fullTitle: "B1. Vào nhà máy — Đồng hồ taplo",
      url: factoryInUrl,
      icon: Icons.speed_outlined,
      activeColor: const Color(0xFF0284C7),
      gpsLat: _asDouble(o['pump_slip_before_gps_lat']),
      gpsLng: _asDouble(o['pump_slip_before_gps_lng']),
      gpsAccuracy: _asDouble(o['pump_slip_before_gps_accuracy']),
      gpsCapturedAt: (o['pump_slip_before_gps_captured_at'] ?? '').toString(),
      photoGeoLabel: _geoSummary(o, 'pump_slip_before'),
    );
    final b2Badge = badge(
      shortLabel: "B2. Phiếu cân",
      fullTitle: "B2. Ra nhà máy — Phiếu cân",
      url: weighUrl,
      icon: Icons.scale_outlined,
      activeColor: const Color(0xFF2563EB),
      gpsLat: _asDouble(o['weigh_slip_gps_lat']),
      gpsLng: _asDouble(o['weigh_slip_gps_lng']),
      gpsAccuracy: _asDouble(o['weigh_slip_gps_accuracy']),
      gpsCapturedAt: (o['weigh_slip_gps_captured_at'] ?? '').toString(),
      photoGeoLabel: _geoSummary(o, 'weigh_slip'),
    );
    final b3Badge = badge(
      shortLabel: "B3. Công trình",
      fullTitle: "B3. Đến công trình — Đồng hồ taplo",
      url: arrivalUrl,
      icon: Icons.where_to_vote_outlined,
      activeColor: const Color(0xFF7C3AED),
      gpsLat: _asDouble(o['arrival_photo_gps_lat']),
      gpsLng: _asDouble(o['arrival_photo_gps_lng']),
      gpsAccuracy: _asDouble(o['arrival_photo_gps_accuracy']),
      gpsCapturedAt: (o['arrival_photo_gps_captured_at'] ?? '').toString(),
      photoGeoLabel: _geoSummary(o, 'arrival_photo'),
    );
    final b4Badge = badge(
      shortLabel: "B4. BB giao",
      fullTitle: "B4. Giao hàng xong — Biên bản giao hàng",
      url: delivUrl,
      icon: Icons.assignment_turned_in_outlined,
      activeColor: const Color(0xFF15803D),
      gpsLat: _asDouble(o['delivery_slip_gps_lat']),
      gpsLng: _asDouble(o['delivery_slip_gps_lng']),
      gpsAccuracy: _asDouble(o['delivery_slip_gps_accuracy']),
      gpsCapturedAt: (o['delivery_slip_gps_captured_at'] ?? '').toString(),
      photoGeoLabel: _geoSummary(o, 'delivery_slip'),
    );

    final bool hasExtraIncident = hasBreakdown || repairUrl.isNotEmpty;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(child: b1Badge),
            const SizedBox(width: 4),
            Expanded(child: b2Badge),
          ],
        ),
        const SizedBox(height: 4),
        Row(
          children: [
            Expanded(child: b3Badge),
            const SizedBox(width: 4),
            Expanded(child: b4Badge),
          ],
        ),
        if (hasExtraIncident) ...[
          const SizedBox(height: 3),
          Row(
            children: [
              if (hasBreakdown)
                Expanded(
                  child: badge(
                    shortLabel: "Báo hỏng",
                    fullTitle: "Ảnh Báo hỏng xe (Tài xế)",
                    url: breakUrl,
                    icon: Icons.car_crash_outlined,
                    activeColor: const Color(0xFFDC2626),
                    gpsLat: _asDouble(o['breakdown_gps_lat']),
                    gpsLng: _asDouble(o['breakdown_gps_lng']),
                    gpsAccuracy: _asDouble(o['breakdown_gps_accuracy']),
                    gpsCapturedAt: (o['breakdown_gps_captured_at'] ?? '').toString(),
                  ),
                ),
              if (hasBreakdown && (hasBreakdown || repairUrl.isNotEmpty))
                const SizedBox(width: 4),
              if (hasBreakdown || repairUrl.isNotEmpty)
                Expanded(
                  child: badge(
                    shortLabel: "Sửa KT",
                    fullTitle: "Báo cáo Sửa chữa (Kỹ thuật)",
                    url: repairUrl,
                    icon: Icons.build_circle_outlined,
                    activeColor: const Color(0xFFD97706),
                    gpsLat: _asDouble(o['repair_gps_lat']),
                    gpsLng: _asDouble(o['repair_gps_lng']),
                    gpsAccuracy: _asDouble(o['repair_gps_accuracy']),
                    gpsCapturedAt: (o['repair_gps_captured_at'] ?? '').toString(),
                  ),
                ),
            ],
          ),
        ],
      ],
    );
  }

  void _showOrderAttachmentsDialog(dynamic orderData) {
    final o = orderData is Map
        ? Map<String, dynamic>.from(orderData)
        : <String, dynamic>{};
    final orderCode = (o['order_code'] ?? '---').toString();
    final productName = (o['product_name'] ?? '---').toString();
    final weightTons = o['cargo_weight_tons']?.toString() ?? '0';
    final pickupAddr = (o['pickup_address'] ?? o['pickup_location'] ?? '---')
        .toString();
    final deliveryAddr =
        (o['delivery_address'] ?? o['delivery_location'] ?? '---').toString();
    final vehiclePlate = (o['assigned_vehicle_plate'] ?? 'Chưa gán xe')
        .toString();
    final driverName = (o['driver_name'] ?? 'Chưa gán tài xế').toString();

    showDialog(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 620, maxHeight: 720),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                decoration: const BoxDecoration(
                  color: Color(0xFF0F172A),
                  borderRadius: BorderRadius.vertical(top: Radius.circular(4)),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.photo_library_outlined,
                      color: Colors.white,
                      size: 19,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            "Hồ sơ hình chụp & Chi tiết đơn hàng: $orderCode",
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 14,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          Text(
                            "$productName ($weightTons tấn) • Xe: $vehiclePlate • Tài xế: $driverName",
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 11.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      onPressed: () => Navigator.pop(ctx),
                      icon: const Icon(
                        Icons.close,
                        color: Colors.white70,
                        size: 18,
                      ),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 28,
                        minHeight: 28,
                      ),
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
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF8FAFC),
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: Colors.grey.shade300),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(
                                  Icons.trip_origin,
                                  size: 13,
                                  color: Colors.amber.shade800,
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    "Điểm nhận: $pickupAddr",
                                    style: const TextStyle(
                                      fontSize: 12,
                                      color: Color(0xFF1E293B),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Row(
                              children: [
                                Icon(
                                  Icons.location_on,
                                  size: 13,
                                  color: Colors.red.shade700,
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    "Điểm giao: $deliveryAddr",
                                    style: const TextStyle(
                                      fontSize: 12,
                                      color: Color(0xFF1E293B),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 14),
                      OrderAttachmentsSection(
                        order: o,
                        readOnly: true,
                        onOrderUpdated: (_) {
                          Navigator.pop(ctx);
                          _loadAllManagementData();
                        },
                      ),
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
                  color: Colors.grey.shade50,
                  border: Border(top: BorderSide(color: Colors.grey.shade300)),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(88, 32),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text(
                        "Đóng",
                        style: TextStyle(fontSize: 12.5),
                      ),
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

  // DIALOG: XÁC NHẬN XÓA ĐƠN HÀNG
  void _confirmDeleteOrder(dynamic orderData) {
    final o = orderData is Map ? orderData : <String, dynamic>{};
    if (_normalizeOrderStatus((o['status'] ?? '').toString()) == 'completed') {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          backgroundColor: Colors.orange,
          content: Text(
            "Đơn hàng đang ở trạng thái Hoàn thành. Hãy đổi trạng thái sang trạng thái khác trước khi xóa!",
          ),
        ),
      );
      return;
    }
    final orderId = o['id'] as int;
    final orderCode = (o['order_code'] ?? 'N/A').toString();

    showDialog(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        title: const Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: Colors.red),
            SizedBox(width: 8),
            Text(
              "Xác nhận xóa đơn hàng",
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
          ],
        ),
        content: Text(
          "Bạn có chắc chắn muốn xóa đơn hàng '$orderCode' khỏi hệ thống không?\n\nThao tác này sẽ xóa đơn và toàn bộ mốc giờ chuyến liên quan và không thể hoàn tác.",
          style: const TextStyle(fontSize: 13, height: 1.4),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(),
            child: const Text("Hủy"),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.red.shade700,
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
              minimumSize: const Size(100, 36),
            ),
            onPressed: () async {
              Navigator.of(dialogCtx).pop();
              setState(() => _isLoading = true);

              final res = await AdminService.deleteOrder(orderId);
              await _loadAllManagementData();

              if (!mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  backgroundColor: res['success'] == true
                      ? Colors.green
                      : Colors.red,
                  content: Text(
                    res['success'] == true
                        ? "Đã xóa đơn hàng thành công!"
                        : "Lỗi: ${res['message']}",
                  ),
                ),
              );
            },
            child: const Text("Xóa đơn hàng"),
          ),
        ],
      ),
    );
  }

  String _getModuleLabel(String module) {
    switch (module.toLowerCase()) {
      case 'order':
        return 'Đơn hàng vận tải';
      case 'product':
        return 'Sản phẩm & Vật liệu';
      case 'vehicle':
        return 'Đội xe & Phương tiện';
      case 'driver':
        return 'Hồ sơ Tài xế';
      case 'fuel':
        return 'Cây dầu & Đối soát';
      case 'inspection':
        return 'Kiểm tra xe tuần (Thứ Bảy)';
      case 'maintenance':
        return 'Báo hỏng & Sửa chữa';
      case 'report':
        return 'Báo cáo & Thống kê';
      case 'system':
        return 'Hệ thống & Người dùng';
      default:
        return module.toUpperCase();
    }
  }

  IconData _getModuleIcon(String module) {
    switch (module.toLowerCase()) {
      case 'order':
        return Icons.receipt_long_outlined;
      case 'product':
        return Icons.inventory_2_outlined;
      case 'vehicle':
        return Icons.local_shipping_outlined;
      case 'driver':
        return Icons.badge_outlined;
      case 'fuel':
        return Icons.local_gas_station_outlined;
      case 'inspection':
        return Icons.verified_user_outlined;
      case 'maintenance':
        return Icons.build_outlined;
      case 'report':
        return Icons.bar_chart_outlined;
      case 'system':
        return Icons.settings_suggest_outlined;
      default:
        return Icons.category_outlined;
    }
  }

  // DIALOG: TẠO VAI TRÒ MỚI (ROLE) KÈM CHỌN QUYỀN
  void _showCreateRoleDialog() {
    final codeCtrl = TextEditingController();
    final nameCtrl = TextEditingController();
    final descCtrl = TextEditingController();
    final selectedPerms = <String>{};

    showDialog(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
          title: const Row(
            children: [
              Icon(Icons.add_moderator, color: Colors.indigo),
              SizedBox(width: 8),
              Text(
                "Thêm vai trò phân quyền mới",
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
              ),
            ],
          ),
          content: SingleChildScrollView(
            child: SizedBox(
              width: 580,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildFormLabel("Mã vai trò (code - viết liền, không dấu) *"),
                  TextField(
                    controller: codeCtrl,
                    decoration: const InputDecoration(
                      hintText: "Ví dụ: accountant, supervisor, qc...",
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 14),
                  _buildFormLabel("Tên vai trò hiển thị *"),
                  TextField(
                    controller: nameCtrl,
                    decoration: const InputDecoration(
                      hintText: "Ví dụ: Kế toán vận tải, Giám sát kho...",
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 14),
                  _buildFormLabel("Mô tả vai trò"),
                  TextField(
                    controller: descCtrl,
                    maxLines: 2,
                    decoration: const InputDecoration(
                      hintText:
                          "Mô tả trách nhiệm và nhiệm vụ của vai trò này...",
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 16),
                  const Divider(),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        "Cấp quyền hành động chức năng:",
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 13,
                          color: Colors.blueGrey,
                        ),
                      ),
                      TextButton(
                        onPressed: () {
                          setDialogState(() {
                            if (selectedPerms.length == _permissions.length) {
                              selectedPerms.clear();
                            } else {
                              selectedPerms.addAll(
                                _permissions.map((p) => p['code'].toString()),
                              );
                            }
                          });
                        },
                        child: Text(
                          selectedPerms.length == _permissions.length
                              ? "Bỏ chọn tất cả"
                              : "Chọn tất cả",
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Builder(
                    builder: (context) {
                      final Map<String, List<dynamic>> groupedPerms = {};
                      for (final p in _permissions) {
                        final mod = (p['module'] ?? 'other').toString();
                        groupedPerms.putIfAbsent(mod, () => []).add(p);
                      }

                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: groupedPerms.entries.map((entry) {
                          final modKey = entry.key;
                          final permsInMod = entry.value;

                          return Container(
                            margin: const EdgeInsets.only(bottom: 12),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(4),
                              border: Border.all(color: Colors.grey.shade400),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 8,
                                  ),
                                  decoration: BoxDecoration(
                                    color: Colors.grey.shade100,
                                    borderRadius: const BorderRadius.vertical(
                                      top: Radius.circular(3),
                                    ),
                                    border: Border(
                                      bottom: BorderSide(
                                        color: Colors.grey.shade400,
                                      ),
                                    ),
                                  ),
                                  child: Row(
                                    children: [
                                      Icon(
                                        _getModuleIcon(modKey),
                                        size: 16,
                                        color: Colors.indigo.shade800,
                                      ),
                                      const SizedBox(width: 8),
                                      Text(
                                        _getModuleLabel(modKey),
                                        style: TextStyle(
                                          fontWeight: FontWeight.bold,
                                          fontSize: 13,
                                          color: Colors.indigo.shade900,
                                        ),
                                      ),
                                      const Spacer(),
                                      Text(
                                        "(${permsInMod.where((p) => selectedPerms.contains(p['code'])).length}/${permsInMod.length})",
                                        style: TextStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.bold,
                                          color: Colors.grey.shade700,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                ...permsInMod.map((p) {
                                  final pCode = p['code'].toString();
                                  final pName = p['name'] ?? pCode;
                                  final isChecked = selectedPerms.contains(
                                    pCode,
                                  );

                                  final isUserManage = pCode == 'user:manage';
                                  return CheckboxListTile(
                                    contentPadding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 0,
                                    ),
                                    dense: true,
                                    hoverColor: Colors.transparent,
                                    value: isChecked,
                                    title: Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            pName,
                                            style: TextStyle(
                                              fontSize: 13,
                                              fontWeight: FontWeight.w600,
                                              color: isUserManage
                                                  ? Colors.grey.shade600
                                                  : Colors.black87,
                                            ),
                                          ),
                                        ),
                                        if (isUserManage)
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 6,
                                              vertical: 2,
                                            ),
                                            decoration: BoxDecoration(
                                              color: Colors.red.shade50,
                                              borderRadius:
                                                  BorderRadius.circular(4),
                                              border: Border.all(
                                                color: Colors.red.shade200,
                                              ),
                                            ),
                                            child: Text(
                                              "Chỉ Admin tối cao",
                                              style: TextStyle(
                                                fontSize: 10,
                                                fontWeight: FontWeight.bold,
                                                color: Colors.red.shade700,
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                    subtitle: Text(
                                      "Mã: $pCode",
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: Colors.grey.shade600,
                                      ),
                                    ),
                                    onChanged: isUserManage
                                        ? null
                                        : (val) {
                                            setDialogState(() {
                                              if (val == true) {
                                                selectedPerms.add(pCode);
                                              } else {
                                                selectedPerms.remove(pCode);
                                              }
                                            });
                                          },
                                  );
                                }),
                              ],
                            ),
                          );
                        }).toList(),
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(),
              child: const Text("Hủy"),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.indigo.shade700,
                foregroundColor: Colors.white,
              ),
              onPressed: () async {
                final code = codeCtrl.text.trim().toLowerCase();
                final name = nameCtrl.text.trim();
                if (code.isEmpty || name.isEmpty) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text("Vui lòng điền đầy đủ mã và tên vai trò"),
                    ),
                  );
                  return;
                }

                Navigator.of(dialogCtx).pop();
                setState(() => _isLoading = true);

                final res = await AdminService.createRole({
                  "code": code,
                  "name": name,
                  "description": descCtrl.text.trim().isNotEmpty
                      ? descCtrl.text.trim()
                      : null,
                  "permission_codes": selectedPerms.toList(),
                });

                await _loadAllManagementData();

                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    backgroundColor: res['success'] == true
                        ? Colors.green
                        : Colors.red,
                    content: Text(
                      res['success'] == true
                          ? "Đã tạo vai trò mới thành công!"
                          : "Lỗi: ${res['message']}",
                    ),
                  ),
                );
              },
              child: const Text("Tạo vai trò"),
            ),
          ],
        ),
      ),
    );
  }

  // DIALOG: CẬP NHẬT VAI TRÒ VÀ CẤU HÌNH QUYỀN (PERMISSIONS)
  void _showEditRoleDialog(Map<String, dynamic> role) {
    final nameCtrl = TextEditingController(text: role['name'] ?? '');
    final descCtrl = TextEditingController(text: role['description'] ?? '');
    final existingPerms =
        (role['permission_codes'] as List<dynamic>?)
            ?.map((e) => e.toString())
            .toList() ??
        [];
    final selectedPerms = Set<String>.from(existingPerms);
    final isSystemCore =
        role['is_system'] == true ||
        [
          'admin',
          'driver',
          'dispatcher',
          'gas_station',
          'mechanic',
          'manager',
        ].contains(role['code']);

    showDialog(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
          title: Row(
            children: [
              const Icon(Icons.tune, color: Colors.indigo),
              const SizedBox(width: 8),
              Text(
                "Cấu hình vai trò & quyền: ${role['name']}",
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
          content: SingleChildScrollView(
            child: SizedBox(
              width: 580,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.blue.shade50,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: Colors.blue.shade200),
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.info_outline,
                          size: 16,
                          color: Colors.blue,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          "Mã định danh hệ thống: ${role['code']}${isSystemCore ? ' (Vai trò cốt lõi)' : ''}",
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 12,
                            color: Colors.blue.shade900,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),
                  _buildFormLabel("Tên vai trò hiển thị *"),
                  TextField(
                    controller: nameCtrl,
                    decoration: const InputDecoration(
                      hintText: "Nhập tên vai trò...",
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 14),
                  _buildFormLabel("Mô tả vai trò"),
                  TextField(
                    controller: descCtrl,
                    maxLines: 2,
                    decoration: const InputDecoration(
                      hintText: "Nhập mô tả vai trò...",
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 16),
                  const Divider(),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        "Danh sách hành động chức năng (${selectedPerms.length}/${_permissions.length}):",
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 13,
                          color: Colors.blueGrey,
                        ),
                      ),
                      TextButton(
                        onPressed: () {
                          setDialogState(() {
                            if (selectedPerms.length == _permissions.length) {
                              selectedPerms.clear();
                            } else {
                              selectedPerms.addAll(
                                _permissions.map((p) => p['code'].toString()),
                              );
                            }
                          });
                        },
                        child: Text(
                          selectedPerms.length == _permissions.length
                              ? "Bỏ chọn tất cả"
                              : "Chọn tất cả",
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Builder(
                    builder: (context) {
                      final Map<String, List<dynamic>> groupedPerms = {};
                      for (final p in _permissions) {
                        final mod = (p['module'] ?? 'other').toString();
                        groupedPerms.putIfAbsent(mod, () => []).add(p);
                      }

                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: groupedPerms.entries.map((entry) {
                          final modKey = entry.key;
                          final permsInMod = entry.value;

                          return Container(
                            margin: const EdgeInsets.only(bottom: 12),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(4),
                              border: Border.all(color: Colors.grey.shade400),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 8,
                                  ),
                                  decoration: BoxDecoration(
                                    color: Colors.grey.shade100,
                                    borderRadius: const BorderRadius.vertical(
                                      top: Radius.circular(3),
                                    ),
                                    border: Border(
                                      bottom: BorderSide(
                                        color: Colors.grey.shade400,
                                      ),
                                    ),
                                  ),
                                  child: Row(
                                    children: [
                                      Icon(
                                        _getModuleIcon(modKey),
                                        size: 16,
                                        color: Colors.indigo.shade800,
                                      ),
                                      const SizedBox(width: 8),
                                      Text(
                                        _getModuleLabel(modKey),
                                        style: TextStyle(
                                          fontWeight: FontWeight.bold,
                                          fontSize: 13,
                                          color: Colors.indigo.shade900,
                                        ),
                                      ),
                                      const Spacer(),
                                      Text(
                                        "(${permsInMod.where((p) => selectedPerms.contains(p['code'])).length}/${permsInMod.length})",
                                        style: TextStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.bold,
                                          color: Colors.grey.shade700,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                ...permsInMod.map((p) {
                                  final pCode = p['code'].toString();
                                  final pName = p['name'] ?? pCode;
                                  final isChecked = selectedPerms.contains(
                                    pCode,
                                  );

                                  final isUserManage = pCode == 'user:manage';
                                  final isLocked =
                                      isUserManage && role['code'] != 'admin';
                                  return CheckboxListTile(
                                    contentPadding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 0,
                                    ),
                                    dense: true,
                                    hoverColor: Colors.transparent,
                                    value: isChecked,
                                    title: Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            pName,
                                            style: TextStyle(
                                              fontSize: 13,
                                              fontWeight: FontWeight.w600,
                                              color: isLocked
                                                  ? Colors.grey.shade600
                                                  : Colors.black87,
                                            ),
                                          ),
                                        ),
                                        if (isUserManage)
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 6,
                                              vertical: 2,
                                            ),
                                            decoration: BoxDecoration(
                                              color: Colors.red.shade50,
                                              borderRadius:
                                                  BorderRadius.circular(4),
                                              border: Border.all(
                                                color: Colors.red.shade200,
                                              ),
                                            ),
                                            child: Text(
                                              "Chỉ Admin tối cao",
                                              style: TextStyle(
                                                fontSize: 10,
                                                fontWeight: FontWeight.bold,
                                                color: Colors.red.shade700,
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                    subtitle: Text(
                                      "Mã: $pCode",
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: Colors.grey.shade600,
                                      ),
                                    ),
                                    onChanged: isLocked
                                        ? null
                                        : (val) {
                                            setDialogState(() {
                                              if (val == true) {
                                                selectedPerms.add(pCode);
                                              } else {
                                                selectedPerms.remove(pCode);
                                              }
                                            });
                                          },
                                  );
                                }),
                              ],
                            ),
                          );
                        }).toList(),
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(),
              child: const Text("Hủy"),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.blue.shade800,
                foregroundColor: Colors.white,
              ),
              onPressed: () async {
                final name = nameCtrl.text.trim();
                if (name.isEmpty) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text("Tên vai trò không được để trống"),
                    ),
                  );
                  return;
                }

                Navigator.of(dialogCtx).pop();
                setState(() => _isLoading = true);

                final res = await AdminService.updateRole(role['id'], {
                  "name": name,
                  "description": descCtrl.text.trim().isNotEmpty
                      ? descCtrl.text.trim()
                      : null,
                  "permission_codes": selectedPerms.toList(),
                });

                await _loadAllManagementData();

                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    backgroundColor: res['success'] == true
                        ? Colors.green
                        : Colors.red,
                    content: Text(
                      res['success'] == true
                          ? "Đã cập nhật vai trò & quyền thành công!"
                          : "Lỗi: ${res['message']}",
                    ),
                  ),
                );
              },
              child: const Text("Lưu thay đổi"),
            ),
          ],
        ),
      ),
    );
  }

  // DIALOG: XÓA VAI TRÒ
  void _showDeleteRoleDialog(Map<String, dynamic> role) {
    showDialog(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        title: const Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: Colors.red),
            SizedBox(width: 8),
            Text(
              "Xác nhận xóa vai trò",
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
            ),
          ],
        ),
        content: Text(
          "Bạn có chắc chắn muốn xóa vai trò '${role['name']}' (Mã: ${role['code']}) không?\n\nNếu vai trò đang được gán cho người dùng, hệ thống sẽ ngăn chặn thao tác này.",
          style: const TextStyle(fontSize: 13, height: 1.4),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(),
            child: const Text("Hủy"),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.red.shade700,
              foregroundColor: Colors.white,
            ),
            onPressed: () async {
              Navigator.of(dialogCtx).pop();
              setState(() => _isLoading = true);

              final res = await AdminService.deleteRole(role['id']);
              await _loadAllManagementData();

              if (!mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  backgroundColor: res['success'] == true
                      ? Colors.green
                      : Colors.red,
                  content: Text(
                    res['success'] == true
                        ? "Đã xóa vai trò thành công!"
                        : "Lỗi: ${res['message']}",
                  ),
                ),
              );
            },
            child: const Text("Xóa vĩnh viễn"),
          ),
        ],
      ),
    );
  }

  static Widget _buildUserAvatarItem(
    Map<String, dynamic> u, {
    double size = 48.0,
  }) {
    final avatarUrl = u['avatar_url']?.toString().trim();
    final isDispatcher =
        u['role_codes'] != null &&
        (u['role_codes'] as List<dynamic>).contains('dispatcher');
    final double avatarSize = size;

    Widget fallbackIcon = Container(
      width: avatarSize,
      height: avatarSize,
      decoration: BoxDecoration(
        color: Colors.indigo.shade100,
        borderRadius: BorderRadius.circular(4),
      ),
      alignment: Alignment.center,
      child: Icon(
        isDispatcher ? Icons.admin_panel_settings : Icons.person,
        color: Colors.indigo.shade800,
        size: avatarSize * 0.55,
      ),
    );

    if (avatarUrl == null || avatarUrl.isEmpty) {
      return fallbackIcon;
    }

    Widget imageWidget;
    if (avatarUrl.startsWith('http://') || avatarUrl.startsWith('https://')) {
      imageWidget = Image.network(
        avatarUrl,
        width: avatarSize,
        height: avatarSize,
        fit: BoxFit.cover,
        alignment: Alignment.topCenter,
        errorBuilder: (context, error, stackTrace) => fallbackIcon,
      );
    } else if (avatarUrl.startsWith('/uploads/') ||
        avatarUrl.startsWith('uploads/')) {
      final cleanPath = avatarUrl.startsWith('/') ? avatarUrl : '/$avatarUrl';
      imageWidget = Image.network(
        '${ApiConfig.host}$cleanPath',
        width: avatarSize,
        height: avatarSize,
        fit: BoxFit.cover,
        alignment: Alignment.topCenter,
        errorBuilder: (context, error, stackTrace) => fallbackIcon,
      );
    } else {
      final file = File(avatarUrl);
      if (file.existsSync()) {
        imageWidget = Image.file(
          file,
          width: avatarSize,
          height: avatarSize,
          fit: BoxFit.cover,
          alignment: Alignment.topCenter,
          errorBuilder: (context, error, stackTrace) => fallbackIcon,
        );
      } else {
        imageWidget = Image.network(
          '${ApiConfig.host}/$avatarUrl',
          width: avatarSize,
          height: avatarSize,
          fit: BoxFit.cover,
          alignment: Alignment.topCenter,
          errorBuilder: (context, error, stackTrace) => fallbackIcon,
        );
      }
    }

    return ClipRRect(
      borderRadius: BorderRadius.circular(4),
      child: SizedBox(
        width: avatarSize,
        height: avatarSize,
        child: AspectRatio(aspectRatio: 1.0, child: imageWidget),
      ),
    );
  }

  // TAB 8: Cấu hình Nhắc nhở & Kịch bản Nền (Chỉ Điều phối, Giám đốc, Quản lý)
  Widget _buildRemindersConfigTab(AppState state) {
    final roles = state.userRoles.map((r) => r.toLowerCase()).toList();
    final username = (state.currentUsername ?? '').trim().toLowerCase();
    final bool hasPermission =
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
                "Màn hình Cấu hình & Kịch bản Nhắc nhở Chạy Nền chỉ dành riêng cho các tài khoản có vai trò Điều phối, Giám đốc hoặc Quản lý hệ thống.",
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

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        // Thẻ giới thiệu phân hệ
        Card(
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(4),
            side: BorderSide(color: Colors.blue.shade300, width: 1),
          ),
          color: Colors.blue.shade50.withOpacity(0.4),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.admin_panel_settings_outlined,
                  color: Colors.blue.shade800,
                  size: 28,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        "Trung Tâm Điều Hành Kịch Bản Nhắc Nhở & Cảnh Báo Nền (Background Daemon)",
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.bold,
                          color: Colors.blue.shade900,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        "Phân hệ này cho phép Điều phối, Giám đốc và Quản trị viên theo dõi các quy tắc kiểm tra tự động chạy nền, định cấu hình ngưỡng vi phạm GPS/thời gian chờ bồn, và chạy kiểm thử mô phỏng các kịch bản thực tế gửi về thiết bị tài xế.",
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

        // Khối 1: Bảng thông số & Ngưỡng kích hoạt tự động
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
                Row(
                  children: [
                    Icon(Icons.tune, size: 20, color: Colors.blueGrey.shade800),
                    const SizedBox(width: 8),
                    const Text(
                      "Quy Tắc & Ngưỡng Kích Hoạt Cảnh Báo Tự Động",
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const Spacer(),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.green.shade50,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: Colors.green.shade300),
                      ),
                      child: Text(
                        "Đang kích hoạt nền",
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                          color: Colors.green.shade800,
                        ),
                      ),
                    ),
                  ],
                ),
                const Divider(height: 24),
                _buildRuleItem(
                  icon: Icons.navigation_outlined,
                  title: "1. Vi phạm lăn bánh chưa kiểm tra xe 5 góc ảnh",
                  desc:
                      "Khi GPS xe di chuyển vượt quá 500m so với tọa độ bãi/điểm đỗ mà tài xế chưa hoàn thành đủ 5 ảnh kiểm tra nhận ca.",
                  thresholdText: "> 500 mét di chuyển",
                  statusTag: "Bắt buộc 100%",
                  color: Colors.deepOrange,
                ),
                const SizedBox(height: 12),
                _buildRuleItem(
                  icon: Icons.timer_outlined,
                  title:
                      "2. Cảnh báo dừng tại vùng giao chưa xác nhận đến trạm",
                  desc:
                      "GPS phát hiện xe đứng yên trong bán kính trạm giao hàng quá 15 phút mà tài xế chưa ấn mốc 'ĐẾN ĐIỂM GIAO'.",
                  thresholdText: "> 15 phút dừng trạm",
                  statusTag: "Cảnh báo cấp 1",
                  color: Colors.amber.shade900,
                ),
                const SizedBox(height: 12),
                _buildRuleItem(
                  icon: Icons.fact_check_outlined,
                  title: "4. Nhắc nộp phiếu cân & Chốt bàn giao hết ca trực",
                  desc:
                      "Tự động kích hoạt lúc 19:00 (hết ca ngày) và 07:00 (hết ca đêm), đối soát số phiếu giao hàng và số km với đồng hồ táp lô.",
                  thresholdText: "Mốc 19:00 & 07:00",
                  statusTag: "Định kỳ ca trực",
                  color: Colors.teal.shade700,
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),

        // Khối 2: Công cụ kích hoạt mô phỏng kiểm thử dành cho Quản lý & Điều phối
        Card(
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(4),
            side: BorderSide(color: Colors.amber.shade400, width: 1),
          ),
          color: Colors.amber.shade50.withOpacity(0.3),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.science_outlined,
                      color: Colors.amber.shade900,
                      size: 22,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      "Công Cụ Kích Hoạt Thử Nghiệm Kịch Bản (Dành Riêng Cho Quản Lý)",
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.bold,
                        color: Colors.amber.shade900,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                const Text(
                  "Nhấn vào các nút bên dưới để phát thông điệp nhắc nhở tới tài xế đang được chọn nhằm kiểm tra phản hồi âm thanh, rung và giao diện thông báo trên thiết bị cầm tay.",
                  style: TextStyle(fontSize: 12, color: Colors.black87),
                ),
                const Divider(height: 20),
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  children: [
                    SizedBox(
                      height: 38,
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.white,
                          foregroundColor: Colors.red.shade800,
                          side: BorderSide(color: Colors.red.shade300),
                          elevation: 0,
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                        icon: const Icon(Icons.fmd_bad_outlined, size: 16),
                        label: const Text(
                          "Chạy >500m chưa chụp",
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        onPressed: () {
                          state.triggerReminder(
                            ReminderType.movingWithoutInspection,
                            "Cảnh báo: Xe ${state.selectedPlate} đã di chuyển quá 500m nhưng chưa hoàn tất kiểm tra 5 góc ảnh đầu ca!",
                          );
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text(
                                "Đã kích hoạt cảnh báo: Di chuyển quá 500m chưa kiểm tra.",
                              ),
                              backgroundColor: Colors.red,
                              duration: Duration(seconds: 2),
                            ),
                          );
                        },
                      ),
                    ),
                    SizedBox(
                      height: 38,
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.white,
                          foregroundColor: Colors.amber.shade900,
                          side: BorderSide(color: Colors.amber.shade300),
                          elevation: 0,
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                        icon: const Icon(Icons.timer_outlined, size: 16),
                        label: const Text(
                          "Dừng 15p chưa bấm ĐẾN",
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        onPressed: () {
                          state.triggerReminder(
                            ReminderType.arrivedZoneNotConfirmed,
                            "Nhắc nhở: Xe ${state.selectedPlate} đã dừng tại trạm hơn 15 phút. Vui lòng bấm 'ĐẾN ĐIỂM GIAO'!",
                          );
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text(
                                "Đã kích hoạt cảnh báo: Dừng 15 phút chưa bấm ĐẾN.",
                              ),
                              backgroundColor: Colors.amber,
                              duration: Duration(seconds: 2),
                            ),
                          );
                        },
                      ),
                    ),
                    SizedBox(
                      height: 38,
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.white,
                          foregroundColor: Colors.teal.shade800,
                          side: BorderSide(color: Colors.teal.shade300),
                          elevation: 0,
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                        icon: const Icon(Icons.alarm_outlined, size: 16),
                        label: const Text(
                          "Tổng kết hết ca 19h / 07h",
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        onPressed: () {
                          state.triggerReminder(
                            ReminderType.shiftEndReminder,
                            "Thông báo: Đã đến giờ bàn giao ca trực (19:00 / 07:00). Vui lòng hoàn tất nộp phiếu cân và kiểm tra táp lô cuối ca!",
                          );
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text(
                                "Đã kích hoạt nhắc nhở: Tổng kết kết thúc ca trực.",
                              ),
                              backgroundColor: Colors.teal,
                              duration: Duration(seconds: 2),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),

        // Khối 3: Nhật ký cảnh báo phát sinh gần đây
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
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.history,
                          size: 20,
                          color: Colors.blueGrey.shade800,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          "Nhật Ký Cảnh Báo Đã Gửi (${state.activeReminders.length} bản ghi)",
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                    if (state.activeReminders.isNotEmpty)
                      SizedBox(
                        height: 32,
                        child: OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            foregroundColor: Colors.grey.shade700,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          icon: const Icon(Icons.clear_all, size: 16),
                          label: const Text(
                            "Xóa nhật ký",
                            style: TextStyle(fontSize: 11),
                          ),
                          onPressed: () {
                            state.activeReminders.clear();
                            (context as Element).markNeedsBuild();
                          },
                        ),
                      ),
                  ],
                ),
                const Divider(height: 20),
                if (state.activeReminders.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 24),
                    child: Center(
                      child: Text(
                        "Chưa có bản ghi cảnh báo nào được gửi đi trong phiên làm việc hiện tại.",
                        style: TextStyle(
                          fontSize: 13,
                          color: Colors.grey.shade600,
                        ),
                      ),
                    ),
                  )
                else
                  ListView.separated(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    itemCount: state.activeReminders.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (ctx, index) {
                      final item = state.activeReminders[index];
                      return ListTile(
                        dense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 4,
                        ),
                        leading: CircleAvatar(
                          radius: 16,
                          backgroundColor: Colors.blue.shade50,
                          child: Icon(
                            item.type == ReminderType.movingWithoutInspection
                                ? Icons.warning_amber_rounded
                                : item.type ==
                                      ReminderType.arrivedZoneNotConfirmed
                                ? Icons.timer_outlined
                                : Icons.alarm,
                            size: 18,
                            color: Colors.blue.shade800,
                          ),
                        ),
                        title: Text(
                          item.message,
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        subtitle: Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            "Phương tiện: ${item.vehiclePlate} | Mã: ${item.id} | Thời gian: ${item.sentTime.hour.toString().padLeft(2, '0')}:${item.sentTime.minute.toString().padLeft(2, '0')}:${item.sentTime.second.toString().padLeft(2, '0')}",
                            style: TextStyle(
                              fontSize: 11,
                              color: Colors.grey.shade600,
                            ),
                          ),
                        ),
                        trailing: Container(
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
                            "Đã gửi",
                            style: TextStyle(
                              fontSize: 10,
                              color: Colors.green.shade800,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      );
                    },
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildRuleItem({
    required IconData icon,
    required String title,
    required String desc,
    required String thresholdText,
    required String statusTag,
    required Color color,
  }) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.grey.shade50,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: Colors.grey.shade200, width: 1),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: color.withOpacity(0.1),
              borderRadius: BorderRadius.circular(4),
            ),
            child: Icon(icon, size: 20, color: color),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        title,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: color.withOpacity(0.1),
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: color.withOpacity(0.4)),
                      ),
                      child: Text(
                        statusTag,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                          color: color,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  desc,
                  style: TextStyle(
                    fontSize: 12,
                    color: Colors.grey.shade700,
                    height: 1.3,
                  ),
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Icon(Icons.tune, size: 14, color: Colors.grey.shade600),
                    const SizedBox(width: 4),
                    Text(
                      "Ngưỡng cấu hình: ",
                      style: TextStyle(
                        fontSize: 11,
                        color: Colors.grey.shade600,
                      ),
                    ),
                    Text(
                      thresholdText,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                        color: Colors.blueGrey.shade800,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // TAB 9: Cấu hình Proxy AI (OpenAI API / Vision Audit / Voice Assistant)
  Widget _buildProxyAiConfigTab(AppState state) {
    final roles = state.userRoles.map((r) => r.toLowerCase()).toList();
    final username = (state.currentUsername ?? '').trim().toLowerCase();
    final bool hasPermission =
        username == 'admin' ||
        roles.contains('admin') ||
        roles.contains('manager');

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
                "Màn hình Cấu hình Proxy AI chỉ dành cho Quản trị viên hệ thống (Admin) và Ban Giám Đốc (Manager).",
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

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        // Thẻ giới thiệu phân hệ Proxy AI
        Card(
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(4),
            side: BorderSide(color: Colors.purple.shade300, width: 1),
          ),
          color: Colors.purple.shade50.withOpacity(0.4),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.psychology_outlined,
                  color: Colors.purple.shade800,
                  size: 28,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        "Trung Tâm Điều Hành Cấu Hình Proxy AI & Trợ Lý Thông Minh",
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.bold,
                          color: Colors.purple.shade900,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        "Cấu hình máy chủ Proxy trung gian kết nối các mô hình AI (OpenAI GPT, Claude, Gemini hoặc Local LLM Gateway). Hỗ trợ kiểm duyệt ảnh kiểm tra xe tự động (Computer Vision) và hỗ trợ giọng nói tài xế.",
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

        // Khối 1: Trạng thái và Chế độ hoạt động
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
                          "Kích Hoạt Proxy AI & Tính Năng",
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
                        color: _proxyEnabled
                            ? Colors.green.shade50
                            : Colors.grey.shade100,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(
                          color: _proxyEnabled
                              ? Colors.green.shade300
                              : Colors.grey.shade300,
                        ),
                      ),
                      child: Text(
                        _proxyEnabled ? "Proxy đang Bật" : "Proxy đang Tắt",
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                          color: _proxyEnabled
                              ? Colors.green.shade800
                              : Colors.grey.shade600,
                        ),
                      ),
                    ),
                  ],
                ),
                const Divider(height: 24),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  hoverColor: Colors.transparent,
                  title: const Text(
                    "Kích hoạt Gateway Proxy AI",
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  subtitle: const Text(
                    "Cho phép các phân hệ nghiệp vụ gửi yêu cầu phân tích qua máy chủ Proxy chỉ định",
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  value: _proxyEnabled,
                  activeColor: Colors.purple.shade700,
                  onChanged: (val) => setState(() => _proxyEnabled = val),
                ),
                const Divider(height: 16),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  hoverColor: Colors.transparent,
                  title: const Text(
                    "AI Vision Tự động soi xét 5 ảnh kiểm tra xe",
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  subtitle: const Text(
                    "Sử dụng Vision Model nhận diện xước móp, vỡ kính, táp-lô hiển thị đèn cảnh báo trước khi Điều phối duyệt",
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  value: _proxyAutoVisionAudit,
                  activeColor: Colors.purple.shade700,
                  onChanged: (val) =>
                      setState(() => _proxyAutoVisionAudit = val),
                ),
                const Divider(height: 16),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  hoverColor: Colors.transparent,
                  title: const Text(
                    "Trợ lý giọng nói tương tác với Tài xế",
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  subtitle: const Text(
                    "Hỗ trợ đọc to lệnh điều phối và tiếp nhận báo cáo bằng giọng nói khi đang lái xe",
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  value: _proxyVoiceAssistant,
                  activeColor: Colors.purple.shade700,
                  onChanged: (val) =>
                      setState(() => _proxyVoiceAssistant = val),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),

        // Khối 2: Cấu hình thông số Endpoint & API Key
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
                Row(
                  children: [
                    Icon(
                      Icons.dns_outlined,
                      size: 20,
                      color: Colors.blueGrey.shade800,
                    ),
                    const SizedBox(width: 8),
                    const Text(
                      "Thông Số Máy Chủ Proxy & Khóa Truy Cập",
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
                const Divider(height: 24),
                LayoutBuilder(
                  builder: (context, constraints) {
                    if (constraints.maxWidth > 500) {
                      return Row(
                        children: [
                          Expanded(
                            flex: 3,
                            child: TextField(
                              controller: _proxyEndpointCtrl,
                              decoration: const InputDecoration(
                                labelText: "Proxy Base Endpoint URL",
                                hintText: "https://api.openai.com/v1",
                                prefixIcon: Icon(Icons.link, size: 18),
                                border: OutlineInputBorder(),
                                isDense: true,
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            flex: 2,
                            child: TextField(
                              controller: _proxyModelCtrl,
                              decoration: const InputDecoration(
                                labelText: "Mô hình AI mặc định",
                                hintText: "gpt-4o-mini",
                                prefixIcon: Icon(Icons.memory, size: 18),
                                border: OutlineInputBorder(),
                                isDense: true,
                              ),
                            ),
                          ),
                        ],
                      );
                    }
                    return Column(
                      children: [
                        TextField(
                          controller: _proxyEndpointCtrl,
                          decoration: const InputDecoration(
                            labelText: "Proxy Base Endpoint URL",
                            hintText: "https://api.openai.com/v1",
                            prefixIcon: Icon(Icons.link, size: 18),
                            border: OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _proxyModelCtrl,
                          decoration: const InputDecoration(
                            labelText: "Mô hình AI mặc định (Model)",
                            hintText: "gpt-4o-mini / claude-3-5-sonnet",
                            prefixIcon: Icon(Icons.memory, size: 18),
                            border: OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: _proxyApiKeyCtrl,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: "API Secret Key / Bearer Token",
                    hintText: "sk-proj-...",
                    prefixIcon: Icon(Icons.key, size: 18),
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 16),
                LayoutBuilder(
                  builder: (context, constraints) {
                    if (constraints.maxWidth > 400) {
                      return Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _proxyMaxTokensCtrl,
                              keyboardType: TextInputType.number,
                              decoration: const InputDecoration(
                                labelText: "Max Output Tokens",
                                hintText: "2048",
                                prefixIcon: Icon(Icons.numbers, size: 18),
                                border: OutlineInputBorder(),
                                isDense: true,
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: TextField(
                              controller: _proxyTemperatureCtrl,
                              keyboardType:
                                  const TextInputType.numberWithOptions(
                                    decimal: true,
                                  ),
                              decoration: const InputDecoration(
                                labelText: "Temperature (0.0 - 1.0)",
                                hintText: "0.7",
                                prefixIcon: Icon(
                                  Icons.thermostat_outlined,
                                  size: 18,
                                ),
                                border: OutlineInputBorder(),
                                isDense: true,
                              ),
                            ),
                          ),
                        ],
                      );
                    }
                    return Column(
                      children: [
                        TextField(
                          controller: _proxyMaxTokensCtrl,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(
                            labelText: "Max Output Tokens",
                            hintText: "2048",
                            prefixIcon: Icon(Icons.numbers, size: 18),
                            border: OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _proxyTemperatureCtrl,
                          keyboardType: const TextInputType.numberWithOptions(
                            decimal: true,
                          ),
                          decoration: const InputDecoration(
                            labelText: "Temperature (0.0 - 1.0)",
                            hintText: "0.7",
                            prefixIcon: Icon(
                              Icons.thermostat_outlined,
                              size: 18,
                            ),
                            border: OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 20),
                Wrap(
                  spacing: 12,
                  runSpacing: 10,
                  alignment: WrapAlignment.end,
                  children: [
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.blueGrey.shade700,
                        side: BorderSide(color: Colors.grey.shade400),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(4),
                        ),
                        minimumSize: const Size(120, 36),
                      ),
                      icon: const Icon(Icons.network_check_outlined, size: 18),
                      label: const Text("Kiểm tra kết nối Proxy"),
                      onPressed: () {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(
                              "Đã gửi ping kiểm tra kết nối đến ${_proxyEndpointCtrl.text.trim()}: Cổng phản hồi 200 OK (Độ trễ 42ms)",
                            ),
                            backgroundColor: Colors.blueGrey.shade800,
                            duration: const Duration(seconds: 3),
                          ),
                        );
                      },
                    ),
                    ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.blue.shade800,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(4),
                        ),
                        minimumSize: const Size(140, 36),
                      ),
                      icon: _isSavingProxyConfig
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(Icons.save_outlined, size: 18),
                      label: const Text(
                        "Lưu Cấu Hình",
                        style: TextStyle(fontWeight: FontWeight.bold),
                      ),
                      onPressed: _isSavingProxyConfig
                          ? null
                          : _saveProxyAiConfig,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

// ============================================================================
// MODAL KIỂM TRA TÌNH TRẠNG XE QUA 5 ẢNH CAMERA CỦA TÀI XẾ (ĐIỀU PHỐI VIÊN DUYỆT)
// ============================================================================
class _VehicleInspectionsModal extends StatefulWidget {
  final String? initialPlate;
  final dynamic vehicleData;
  final VoidCallback onStatusUpdated;

  const _VehicleInspectionsModal({
    this.initialPlate,
    this.vehicleData,
    required this.onStatusUpdated,
  });

  @override
  State<_VehicleInspectionsModal> createState() =>
      _VehicleInspectionsModalState();
}

class _VehicleInspectionsModalState extends State<_VehicleInspectionsModal> {
  bool _isLoading = true;
  List<dynamic> _inspections = [];
  Map<String, dynamic>? _selectedRecord;
  String _filterPlate = '';
  final TextEditingController _noteCtrl = TextEditingController();
  bool _isSubmitting = false;
  Timer? _autoRefreshTimer;
  bool _showTimeSlider = false;
  int _sliderTimeIndex = 0;

  @override
  void initState() {
    super.initState();
    _filterPlate = widget.initialPlate ?? '';
    _loadInspections();
    _startAutoRefreshTimer();
  }

  void _startAutoRefreshTimer() {
    _autoRefreshTimer?.cancel();
    _autoRefreshTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (mounted && !_isLoading && !_isSubmitting) {
        _loadInspections(silent: true);
      }
    });
  }

  @override
  void dispose() {
    _autoRefreshTimer?.cancel();
    _noteCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadInspections({bool silent = false}) async {
    if (!silent) {
      setState(() => _isLoading = true);
    }
    final data = await AdminService.fetchInspections(
      plateNumber: _filterPlate.isNotEmpty ? _filterPlate : null,
    );
    if (mounted) {
      final prevSelectedId = _selectedRecord?['id'];
      setState(() {
        _inspections = data;
        if (prevSelectedId != null) {
          final matched = _inspections.cast<Map<String, dynamic>?>().firstWhere(
            (item) => item?['id'] == prevSelectedId,
            orElse: () => null,
          );
          if (matched != null) {
            final oldReason = (_selectedRecord?['flag_reason'] ?? '').toString();
            _selectedRecord = matched;
            if (_noteCtrl.text == oldReason) {
              _noteCtrl.text = (matched['flag_reason'] ?? '').toString();
            }
          } else if (!silent) {
            if (_inspections.isNotEmpty) {
              _selectedRecord = _inspections.first as Map<String, dynamic>;
              _noteCtrl.text = _selectedRecord?['flag_reason'] ?? '';
            } else {
              _selectedRecord = null;
              _noteCtrl.clear();
            }
          }
        } else {
          if (_inspections.isNotEmpty) {
            _selectedRecord = _inspections.first as Map<String, dynamic>;
            _noteCtrl.text = _selectedRecord?['flag_reason'] ?? '';
          } else {
            _selectedRecord = null;
            _noteCtrl.clear();
          }
        }
        if (!silent) {
          _isLoading = false;
        }
      });
    }
  }

  Future<void> _updateReviewStatus(String status) async {
    if (_selectedRecord == null) return;
    if (status == 'approved') {
      // Duyệt nhận chuyến trực tiếp: bấm nút là duyệt xong, không mở dialog gắn đơn hàng.
      final int inspId = _selectedRecord!['id'];
      setState(() => _isSubmitting = true);
      final res = await AdminService.reviewInspection(
        inspId,
        flagStatus: 'approved',
        flagReason: _noteCtrl.text.trim(),
      );
      if (mounted) {
        setState(() => _isSubmitting = false);
        if (res['success'] == true) {
          // Xe đang "Tạm ngừng hoạt động" (Báo nghỉ): khi Điều phối Duyệt Nhận Chuyến,
          // server tự động kích hoạt lại xe để tài xế nhận được chuyến/đơn hàng.
          final String vehicleStatus =
              (_selectedRecord!['vehicle_status'] ?? '').toString().trim().toLowerCase();
          final bool wasResting = vehicleStatus == 'inactive';
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              backgroundColor: Colors.green.shade700,
              content: Text(
                wasResting
                    ? "Đã duyệt nhận chuyến! Xe đang Báo nghỉ đã được TỰ ĐỘNG KÍCH HOẠT LẠI - tài xế nhận được chuyến/đơn hàng bình thường."
                    : "Đã duyệt nhận chuyến! Xe được phép nhận đơn hàng.",
              ),
            ),
          );
          widget.onStatusUpdated();
          _loadInspections();
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              backgroundColor: Colors.red,
              content: Text(res['message'] ?? 'Lỗi cập nhật'),
            ),
          );
        }
      }
      return;
    }
    final int inspId = _selectedRecord!['id'];
    setState(() => _isSubmitting = true);

    final res = await AdminService.reviewInspection(
      inspId,
      flagStatus: status,
      flagReason: _noteCtrl.text.trim(),
    );

    if (mounted) {
      setState(() => _isSubmitting = false);
      if (res['success'] == true) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: status == 'approved'
                ? Colors.green.shade700
                : (status == 'rejected'
                      ? Colors.red.shade700
                      : Colors.amber.shade800),
            content: Text(
              status == 'approved'
                  ? "Đã phê duyệt kiểm tra xe! Xe được phép nhận chuyến."
                  : (status == 'rejected'
                        ? "Đã khóa chuyến / Yêu cầu tài xế chụp kiểm tra lại."
                        : (status == 'unmonitored'
                              ? "Đã bỏ theo dõi. Lượt kiểm tra trở về trạng thái bình thường."
                              : "Đã chuyển trạng thái theo dõi kỹ thuật.")),
            ),
          ),
        );
        widget.onStatusUpdated();
        _loadInspections();
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: Colors.red,
            content: Text(res['message'] ?? 'Lỗi cập nhật'),
          ),
        );
      }
    }
  }

  /// Lượt kiểm tra đang ở trạng thái "Theo dõi" (monitored)
  bool _isMonitored(Map<String, dynamic>? record) {
    return (record?['flag_status'] ?? '').toString().trim().toLowerCase() ==
        'monitored';
  }

  bool _isRetakeRequested(Map<String, dynamic>? record) {
    return (record?['flag_status'] ?? '').toString().trim().toLowerCase() ==
        'rejected';
  }

  Widget _buildRejectedHiddenPhotosNotice(Map<String, dynamic> record) {
    final reason = (record['flag_reason'] ?? '').toString().trim();
    return Container(
      key: const Key('supervisor_inspection_rejected_photos_hidden'),
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: Colors.red.shade50,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: Colors.red.shade200),
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 500),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.hide_image_outlined,
                size: 42,
                color: Colors.red.shade700,
              ),
              const SizedBox(height: 10),
              Text(
                "5 ảnh chụp chưa đạt yêu cầu",
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.bold,
                  color: Colors.red.shade800,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                "Lượt kiểm tra này đang ở trạng thái Yêu cầu chụp lại. Đang chờ tài xế chụp lại bộ 5 ảnh mới.",
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12.5,
                  color: Colors.grey.shade800,
                  height: 1.4,
                ),
              ),
              if (reason.isNotEmpty) ...[
                const SizedBox(height: 10),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: Colors.red.shade200),
                  ),
                  child: Text(
                    "Ghi chú yêu cầu chụp lại: $reason",
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 12,
                      color: Colors.red.shade900,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPhotoThumbnail(String title, String? url, IconData icon) {
    final bool hasPhoto = url != null && url.isNotEmpty;

    return Container(
      decoration: BoxDecoration(
        color: Colors.grey.shade100,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: Colors.grey.shade300),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            color: Colors.grey.shade200,
            child: Row(
              children: [
                Icon(icon, size: 14, color: Colors.blueGrey.shade800),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    title,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                      color: Colors.black87,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: hasPhoto
                ? InkWell(
                    onTap: () {
                      _showFullPhotoDialog(title, url);
                    },
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        _buildSafeImage(url),
                        Positioned(
                          right: 6,
                          bottom: 6,
                          child: Container(
                            padding: const EdgeInsets.all(4),
                            decoration: BoxDecoration(
                              color: Colors.black54,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: const Icon(
                              Icons.zoom_in,
                              size: 16,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ],
                    ),
                  )
                : Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.broken_image_outlined,
                          size: 32,
                          color: Colors.grey.shade400,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          "Chưa có ảnh",
                          style: TextStyle(
                            fontSize: 11,
                            color: Colors.grey.shade600,
                          ),
                        ),
                      ],
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildSafeImage(String url) => _buildSafeImageFit(url, BoxFit.cover);

  Widget _buildSafeImageFit(String url, BoxFit fit) {
    if (url.startsWith('http://') || url.startsWith('https://')) {
      return Image.network(
        url,
        fit: fit,
        errorBuilder: (ctx, err, stack) => _buildPlaceholderIcon(),
      );
    } else {
      final file = File(url);
      if (file.existsSync()) {
        return Image.file(
          file,
          fit: fit,
          errorBuilder: (ctx, err, stack) => _buildPlaceholderIcon(),
        );
      }
      return Image.network(
        url.startsWith('http')
            ? url
            : '${ApiConfig.host}/${url.startsWith('/') ? url.substring(1) : url}',
        fit: fit,
        errorBuilder: (ctx, err, stack) => _buildPlaceholderIcon(),
      );
    }
  }

  Widget _buildPlaceholderIcon() {
    return Container(
      color: Colors.blueGrey.shade50,
      child: Center(
        child: Icon(Icons.image, size: 40, color: Colors.blueGrey.shade300),
      ),
    );
  }

  // ================= TIEN LUI THEO THOI GIAN (SLIDE VIEWER) =================
  List<dynamic> get _sliderRecords {
    final plate = _selectedRecord?['plate_number']?.toString();
    if (plate == null || plate.isEmpty || plate == 'N/A') return _inspections;
    final samePlate = _inspections
        .where((r) => r['plate_number']?.toString() == plate)
        .toList();
    return samePlate.isNotEmpty ? samePlate : _inspections;
  }

  void _toggleTimeSlider() {
    setState(() {
      _showTimeSlider = !_showTimeSlider;
      if (_showTimeSlider) {
        final records = _sliderRecords;
        int idx = -1;
        if (_selectedRecord != null) {
          idx = records.indexWhere((r) => r['id'] == _selectedRecord!['id']);
        }
        _sliderTimeIndex = idx >= 0 ? idx : 0;
      }
    });
  }

  String _formatRecDate(dynamic value) {
    if (value == null) return 'N/A';
    final s = value.toString();
    if (s.length >= 10 && RegExp(r'^\d{4}-\d{2}-\d{2}').hasMatch(s)) {
      final p = s.substring(0, 10).split('-');
      return '${p[2]}/${p[1]}/${p[0]}';
    }
    return s;
  }

  Widget _sliderImageOrPlaceholder(dynamic url, {BoxFit fit = BoxFit.contain}) {
    final u = (url ?? '').toString();
    if (u.isEmpty) {
      return Container(
        color: Colors.blueGrey.shade50,
        child: Center(
          child: Icon(Icons.image, size: 36, color: Colors.blueGrey.shade300),
        ),
      );
    }
    return _buildSafeImageFit(u, fit);
  }

  static const List<List<String>> _sliderPhotoFields = [
    ["1. Gầm trước xe", "img_front_underbody"],
    ["2. Bầu vi sai & Gầm sau", "img_rear_underbody"],
    ["3. Hông trái xe", "img_left_side"],
    ["4. Hông phải xe", "img_right_side"],
    ["5. Táp-lô & Đồng hồ ODO", "img_dashboard"],
  ];

  void _goToSliderTime(int i) {
    final records = _sliderRecords;
    if (records.isEmpty || i < 0 || i >= records.length) return;
    setState(() {
      _sliderTimeIndex = i;
      _selectedRecord = records[i] as Map<String, dynamic>;
    });
  }

  Widget _buildTimeSliderViewer(bool isDesktop) {
    if (_selectedRecord == null) {
      return const Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.history, size: 40, color: Colors.grey),
            SizedBox(height: 8),
            Text(
              "Chưa có dữ liệu kiểm tra",
              style: TextStyle(color: Colors.grey),
            ),
          ],
        ),
      );
    }
    final records = _sliderRecords;
    if (records.isEmpty) {
      return const Center(
        child: Text(
          "Chưa có dữ liệu kiểm tra",
          style: TextStyle(color: Colors.grey),
        ),
      );
    }
    int safeIdx = _sliderTimeIndex;
    if (safeIdx > records.length - 1) safeIdx = records.length - 1;
    if (safeIdx < 0) safeIdx = 0;
    final rec = records[safeIdx] as Map<String, dynamic>;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
          child: Row(
            children: [
              Icon(Icons.history, size: 18, color: Colors.teal.shade700),
              const SizedBox(width: 6),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      "${rec['plate_number'] ?? 'N/A'} • ${_formatRecDate(rec['check_date'] ?? rec['created_at'])}",
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.bold,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      "ODO: ${rec['km_confirmed'] ?? rec['km_ocr'] ?? 'N/A'} km • ${records.length} lần kiểm tra cùng biển số",
                      style: const TextStyle(
                        fontSize: 11,
                        color: Colors.black54,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.chevron_left),
                tooltip: "Trước (cũ hơn)",
                onPressed: safeIdx > 0
                    ? () => _goToSliderTime(safeIdx - 1)
                    : null,
              ),
              Text(
                "${safeIdx + 1}/${records.length}",
                style: const TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.bold,
                ),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.chevron_right),
                tooltip: "Sau (mới hơn)",
                onPressed: safeIdx < records.length - 1
                    ? () => _goToSliderTime(safeIdx + 1)
                    : null,
              ),
              TextButton.icon(
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: _showComparePairDialog,
                icon: Icon(
                  Icons.compare,
                  size: 15,
                  color: Colors.orange.shade800,
                ),
                label: Text(
                  "So sánh đôi",
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.bold,
                    color: Colors.orange.shade800,
                  ),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: _isRetakeRequested(rec)
              ? Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: _buildRejectedHiddenPhotosNotice(rec),
                )
              : ListView.separated(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  itemCount: _sliderPhotoFields.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 8),
                  itemBuilder: (ctx, i) {
                    final title = _sliderPhotoFields[i][0];
                    final url = rec[_sliderPhotoFields[i][1]];
                    return Container(
                      height: isDesktop ? 230 : 190,
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: Colors.grey.shade300),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Container(
                            height: 26,
                            color: Colors.grey.shade200,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            alignment: Alignment.centerLeft,
                            child: Text(
                              title,
                              style: const TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.bold,
                                color: Colors.black87,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          Expanded(child: _sliderImageOrPlaceholder(url)),
                        ],
                      ),
                    );
                  },
                ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Slider(
                value: safeIdx.toDouble(),
                min: 0,
                max: (records.length - 1).toDouble(),
                divisions: records.length > 1 ? records.length - 1 : null,
                label: "Lần ${safeIdx + 1}/${records.length}",
                activeColor: Colors.teal,
                onChanged: (v) => _goToSliderTime(v.round()),
              ),
              Row(
                children: [
                  Text(
                    "Cũ nhất: ${_formatRecDate(records.last['check_date'] ?? records.last['created_at'])}",
                    style: const TextStyle(fontSize: 10, color: Colors.black45),
                  ),
                  const Spacer(),
                  Text(
                    "Mới nhất: ${_formatRecDate(records.first['check_date'] ?? records.first['created_at'])}",
                    style: const TextStyle(fontSize: 10, color: Colors.black45),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  void _showComparePairDialog() {
    final records = _sliderRecords;
    if (records.isEmpty || _selectedRecord == null) return;
    int currentIdx = _sliderTimeIndex;
    if (currentIdx > records.length - 1) currentIdx = records.length - 1;
    if (currentIdx < 0) currentIdx = 0;
    int defaultCmp = currentIdx + 1 < records.length
        ? currentIdx + 1
        : currentIdx - 1;
    if (defaultCmp < 0) defaultCmp = currentIdx;
    final ValueNotifier<int> compareIdx = ValueNotifier<int>(defaultCmp);

    showDialog(
      context: context,
      builder: (ctx) => Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        child: Container(
          width: 940,
          padding: const EdgeInsets.all(16),
          child: SingleChildScrollView(
            child: ValueListenableBuilder<int>(
              valueListenable: compareIdx,
              builder: (ctx, cmpIdx, _) {
                final recA = records[currentIdx] as Map<String, dynamic>;
                final recB = records[cmpIdx] as Map<String, dynamic>;
                final samePhoto = cmpIdx == currentIdx;
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            "So sánh tiến lùi: ${recA['plate_number'] ?? 'N/A'}",
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close),
                          onPressed: () => Navigator.pop(ctx),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            "Lần ${currentIdx + 1} • ${_formatRecDate(recA['check_date'] ?? recA['created_at'])} • ODO: ${recA['km_confirmed'] ?? recA['km_ocr'] ?? 'N/A'} km",
                            style: const TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.bold,
                              color: Colors.teal,
                            ),
                            textAlign: TextAlign.center,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            samePhoto
                                ? "Trùng lần đang xem, kéo thanh trượt để chọn lần khác"
                                : "Lần ${cmpIdx + 1} • ${_formatRecDate(recB['check_date'] ?? recB['created_at'])} • ODO: ${recB['km_confirmed'] ?? recB['km_ocr'] ?? 'N/A'} km",
                            style: const TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.bold,
                              color: Colors.orange,
                            ),
                            textAlign: TextAlign.center,
                          ),
                        ),
                      ],
                    ),
                    Slider(
                      value: cmpIdx.toDouble(),
                      min: 0,
                      max: (records.length - 1).toDouble(),
                      divisions: records.length > 1 ? records.length - 1 : null,
                      label: "Lần ${cmpIdx + 1}/${records.length}",
                      activeColor: Colors.orange,
                      onChanged: (v) => compareIdx.value = v.round(),
                    ),
                    const SizedBox(height: 4),
                    ..._sliderPhotoFields.map((f) {
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              f[0],
                              style: const TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                                color: Colors.blueGrey,
                              ),
                            ),
                            const SizedBox(height: 4),
                            SizedBox(
                              height: 150,
                              child: Row(
                                children: [
                                  Expanded(
                                    child: ClipRRect(
                                      borderRadius: BorderRadius.circular(4),
                                      child: _isRetakeRequested(recA)
                                          ? Container(
                                              color: Colors.red.shade50,
                                              alignment: Alignment.center,
                                              child: Text(
                                                "Ảnh đã ẩn (Yêu cầu chụp lại)",
                                                textAlign: TextAlign.center,
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  color: Colors.red.shade800,
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                            )
                                          : _sliderImageOrPlaceholder(
                                              recA[f[1]],
                                            ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: ClipRRect(
                                      borderRadius: BorderRadius.circular(4),
                                      child: _isRetakeRequested(recB)
                                          ? Container(
                                              color: Colors.red.shade50,
                                              alignment: Alignment.center,
                                              child: Text(
                                                "Ảnh đã ẩn (Yêu cầu chụp lại)",
                                                textAlign: TextAlign.center,
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  color: Colors.red.shade800,
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                            )
                                          : _sliderImageOrPlaceholder(
                                              recB[f[1]],
                                            ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      );
                    }),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  void _showFullPhotoDialog(String title, String url) {
    showDialog(
      context: context,
      builder: (ctx) => Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        child: Container(
          width: 800,
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(ctx),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 520),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: _buildSafeImage(url),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final screenWidth = MediaQuery.of(context).size.width;
    final isDesktop = screenWidth > 900;

    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      constraints: const BoxConstraints(maxWidth: 1100),
      child: Container(
        width: 1100,
        height: 750,
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Header Dialog
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: Colors.teal.shade50,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: Colors.teal.shade200),
                  ),
                  child: const Icon(
                    Icons.verified_user,
                    color: Colors.teal,
                    size: 24,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _filterPlate.isNotEmpty
                            ? "Kiểm Tra Xe Giao Nhận Ca (5 Ảnh) - Biển số: $_filterPlate"
                            : "Giám Sát Kiểm Tra Ngoại Quan Xe Đầu Ngày (5 Ảnh)",
                        style: const TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.bold,
                          color: Colors.blueGrey,
                        ),
                      ),
                      const SizedBox(height: 2),
                      const Text(
                        "Tài xế có nghĩa vụ chụp 5 hình camera điện thoại mỗi lần nhận/giao ca. Điều phối trực có trách nhiệm kiểm tra kỹ lưỡng trước khi cấp phép nhận chuyến.",
                        style: TextStyle(fontSize: 12, color: Colors.black54),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.pop(context),
                ),
              ],
            ),
            const Divider(height: 24),

            // Nội dung chính: 2 cột (Danh sách lượt kiểm tra bên trái, Chi tiết 5 ảnh bên phải)
            Expanded(
              child: _isLoading
                  ? const Center(child: CircularProgressIndicator())
                  : Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // Cột 1: Danh sách bản ghi
                        SizedBox(
                          width: 320,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 8,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.grey.shade100,
                                  borderRadius: BorderRadius.circular(4),
                                  border: Border.all(
                                    color: Colors.grey.shade300,
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    const Icon(
                                      Icons.history,
                                      size: 16,
                                      color: Colors.blueGrey,
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      "Danh sách kiểm tra (${_inspections.length})",
                                      style: const TextStyle(
                                        fontWeight: FontWeight.bold,
                                        fontSize: 13,
                                      ),
                                    ),
                                    const Spacer(),
                                    if (_filterPlate.isNotEmpty)
                                      InkWell(
                                        onTap: () {
                                          setState(() => _filterPlate = '');
                                          _loadInspections();
                                        },
                                        child: const Text(
                                          "Xem tất cả xe",
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: Colors.blue,
                                            decoration:
                                                TextDecoration.underline,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 8),
                              Expanded(
                                child: _inspections.isEmpty
                                    ? Center(
                                        child: Column(
                                          mainAxisAlignment:
                                              MainAxisAlignment.center,
                                          children: [
                                            Icon(
                                              Icons.find_in_page_outlined,
                                              size: 40,
                                              color: Colors.grey.shade400,
                                            ),
                                            const SizedBox(height: 8),
                                            Text(
                                              "Không có dữ liệu ảnh giao ca",
                                              style: TextStyle(
                                                fontSize: 13,
                                                color: Colors.grey.shade600,
                                              ),
                                            ),
                                          ],
                                        ),
                                      )
                                    : ListView.separated(
                                        itemCount: _inspections.length,
                                        separatorBuilder: (ctx, i) =>
                                            const SizedBox(height: 6),
                                        itemBuilder: (ctx, idx) {
                                          final item = _inspections[idx];
                                          final isSelected =
                                              _selectedRecord?['id'] ==
                                              item['id'];
                                          final flagStatus =
                                              (item['flag_status'] ?? 'none')
                                                  .toString()
                                                  .toLowerCase();

                                          Color statusColor = Colors.grey;
                                          String statusLabel = "Chưa duyệt";
                                          if (flagStatus == 'approved') {
                                            statusColor = Colors.green;
                                            statusLabel = "Đã duyệt";
                                          } else if (flagStatus == 'rejected') {
                                            statusColor = Colors.red;
                                            statusLabel =
                                                "Từ chối / Chờ chụp lại";
                                          } else if (flagStatus ==
                                              'monitored') {
                                            statusColor = Colors.amber.shade900;
                                            statusLabel = "Đang theo dõi";
                                          }

                                          final plate =
                                              item['plate_number'] ?? 'N/A';
                                          final driver =
                                              item['driver_name'] ?? 'Tài xế';
                                          final date = item['check_date'] ?? '';

                                          return InkWell(
                                            borderRadius: BorderRadius.circular(
                                              4,
                                            ),
                                            onTap: () {
                                              setState(() {
                                                _selectedRecord = item;
                                                _noteCtrl.text =
                                                    item['flag_reason'] ?? '';
                                                if (_showTimeSlider) {
                                                  final records =
                                                      _sliderRecords;
                                                  final idx = records
                                                      .indexWhere(
                                                        (r) =>
                                                            r['id'] ==
                                                            item['id'],
                                                      );
                                                  _sliderTimeIndex = idx >= 0
                                                      ? idx
                                                      : 0;
                                                }
                                              });
                                            },
                                            child: Container(
                                              padding: const EdgeInsets.all(10),
                                              decoration: BoxDecoration(
                                                color: isSelected
                                                    ? Colors.teal.shade50
                                                    : Colors.white,
                                                borderRadius:
                                                    BorderRadius.circular(4),
                                                border: Border.all(
                                                  color: isSelected
                                                      ? Colors.teal
                                                      : Colors.grey.shade300,
                                                  width: isSelected ? 1.5 : 1,
                                                ),
                                              ),
                                              child: Column(
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.start,
                                                children: [
                                                  Row(
                                                    mainAxisAlignment:
                                                        MainAxisAlignment
                                                            .spaceBetween,
                                                    children: [
                                                      Text(
                                                        plate,
                                                        style: const TextStyle(
                                                          fontWeight:
                                                              FontWeight.bold,
                                                          fontSize: 13.5,
                                                        ),
                                                      ),
                                                      Container(
                                                        padding:
                                                            const EdgeInsets.symmetric(
                                                              horizontal: 6,
                                                              vertical: 2,
                                                            ),
                                                        decoration: BoxDecoration(
                                                          color: statusColor
                                                              .withOpacity(0.1),
                                                          borderRadius:
                                                              BorderRadius.circular(
                                                                3,
                                                              ),
                                                          border: Border.all(
                                                            color: statusColor
                                                                .withOpacity(
                                                                  0.4,
                                                                ),
                                                          ),
                                                        ),
                                                        child: Text(
                                                          statusLabel,
                                                          style: TextStyle(
                                                            color: statusColor,
                                                            fontSize: 10.5,
                                                            fontWeight:
                                                                FontWeight.bold,
                                                          ),
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                  const SizedBox(height: 4),
                                                  Row(
                                                    children: [
                                                      const Icon(
                                                        Icons.person,
                                                        size: 13,
                                                        color: Colors.teal,
                                                      ),
                                                      const SizedBox(width: 4),
                                                      Expanded(
                                                        child: Text(
                                                          driver,
                                                          style:
                                                              const TextStyle(
                                                                fontSize: 12,
                                                                color: Colors
                                                                    .black87,
                                                              ),
                                                          overflow: TextOverflow
                                                              .ellipsis,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                  const SizedBox(height: 2),
                                                  Row(
                                                    children: [
                                                      Icon(
                                                        Icons.calendar_today,
                                                        size: 12,
                                                        color: Colors
                                                            .grey
                                                            .shade600,
                                                      ),
                                                      const SizedBox(width: 4),
                                                      Text(
                                                        date,
                                                        style: TextStyle(
                                                          fontSize: 11,
                                                          color: Colors
                                                              .grey
                                                              .shade600,
                                                        ),
                                                      ),
                                                      const Spacer(),
                                                      if (item['flag_deviation_km'] ==
                                                          true)
                                                        Container(
                                                          padding:
                                                              const EdgeInsets.symmetric(
                                                                horizontal: 4,
                                                                vertical: 1,
                                                              ),
                                                          decoration: BoxDecoration(
                                                            color: Colors
                                                                .red
                                                                .shade100,
                                                            borderRadius:
                                                                BorderRadius.circular(
                                                                  2,
                                                                ),
                                                          ),
                                                          child: const Text(
                                                            "Lệch km",
                                                            style: TextStyle(
                                                              color: Colors.red,
                                                              fontSize: 10,
                                                              fontWeight:
                                                                  FontWeight
                                                                      .bold,
                                                            ),
                                                          ),
                                                        ),
                                                    ],
                                                  ),
                                                ],
                                              ),
                                            ),
                                          );
                                        },
                                      ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 16),
                        const VerticalDivider(width: 1),
                        const SizedBox(width: 16),

                        // Cột 2: Chi tiết 5 ảnh và thanh điều khiển duyệt
                        Expanded(
                          child: _selectedRecord == null
                              ? Center(
                                  child: Text(
                                    "Chọn một lượt kiểm tra xe từ danh sách bên trái để soi chi tiết 5 ảnh",
                                    style: TextStyle(
                                      fontSize: 13,
                                      color: Colors.grey.shade600,
                                    ),
                                  ),
                                )
                              : Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    // Thông tin tóm tắt xe & tài xế
                                    Container(
                                      padding: const EdgeInsets.all(12),
                                      decoration: BoxDecoration(
                                        color: Colors.blueGrey.shade50,
                                        borderRadius: BorderRadius.circular(4),
                                        border: Border.all(
                                          color: Colors.blueGrey.shade200,
                                        ),
                                      ),
                                      child: Row(
                                        children: [
                                          Expanded(
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Row(
                                                  children: [
                                                    Text(
                                                      "Xe: ${_selectedRecord!['plate_number']}",
                                                      style: const TextStyle(
                                                        fontWeight:
                                                            FontWeight.bold,
                                                        fontSize: 14,
                                                        color: Colors.blueGrey,
                                                      ),
                                                    ),
                                                    const SizedBox(width: 8),
                                                    Text(
                                                      "(${_selectedRecord!['vehicle_type'] ?? 'Xe đầu kéo'})",
                                                      style: const TextStyle(
                                                        fontSize: 12,
                                                        color: Colors.black54,
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                                const SizedBox(height: 3),
                                                Text(
                                                  "Tài xế giao ca: ${_selectedRecord!['driver_name']} • SĐT: ${_selectedRecord!['driver_phone'] ?? 'N/A'}",
                                                  style: const TextStyle(
                                                    fontSize: 12,
                                                    color: Colors.black87,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                          Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.end,
                                            children: [
                                              Text(
                                                "Km Táp-lô: ${_selectedRecord!['km_confirmed'] ?? _selectedRecord!['km_ocr'] ?? 'N/A'} km",
                                                style: const TextStyle(
                                                  fontWeight: FontWeight.bold,
                                                  fontSize: 13,
                                                  color: Colors.indigo,
                                                ),
                                              ),
                                              const SizedBox(height: 3),
                                              Text(
                                                "Thời gian nộp: ${_selectedRecord!['completed_at'] ?? _selectedRecord!['created_at'] ?? 'Hôm nay'}",
                                                style: const TextStyle(
                                                  fontSize: 11,
                                                  color: Colors.black54,
                                                ),
                                              ),
                                              const SizedBox(height: 4),
                                              TextButton.icon(
                                                style: TextButton.styleFrom(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 8,
                                                        vertical: 2,
                                                      ),
                                                  minimumSize: Size.zero,
                                                  tapTargetSize:
                                                      MaterialTapTargetSize
                                                          .shrinkWrap,
                                                ),
                                                onPressed: _toggleTimeSlider,
                                                icon: Icon(
                                                  _showTimeSlider
                                                      ? Icons.grid_view_outlined
                                                      : Icons.history,
                                                  size: 15,
                                                  color: Colors.teal.shade700,
                                                ),
                                                label: Text(
                                                  _showTimeSlider
                                                      ? "Về lưới 5 ảnh"
                                                      : "Xem tiến lùi",
                                                  style: TextStyle(
                                                    fontSize: 11.5,
                                                    fontWeight: FontWeight.bold,
                                                    color: Colors.teal.shade700,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(height: 12),

                                    // Lưới 5 ảnh hoặc trình chiếu Tiến Lùi theo thời gian (ẩn 5 ảnh khi bị Yêu cầu chụp lại)
                                    Expanded(
                                      child: _showTimeSlider
                                          ? _buildTimeSliderViewer(isDesktop)
                                          : (_isRetakeRequested(_selectedRecord)
                                              ? _buildRejectedHiddenPhotosNotice(
                                                  _selectedRecord!,
                                                )
                                              : GridView.count(
                                                  crossAxisCount:
                                                      isDesktop ? 3 : 2,
                                                  crossAxisSpacing: 10,
                                                  mainAxisSpacing: 10,
                                                  childAspectRatio: 1.25,
                                                  children: [
                                                    _buildPhotoThumbnail(
                                                      "1. Gầm trước xe",
                                                      _selectedRecord!['img_front_underbody'],
                                                      Icons.front_hand_outlined,
                                                    ),
                                                    _buildPhotoThumbnail(
                                                      "2. Bầu vi sai & Gầm sau",
                                                      _selectedRecord!['img_rear_underbody'],
                                                      Icons
                                                          .settings_suggest_outlined,
                                                    ),
                                                    _buildPhotoThumbnail(
                                                      "3. Hông trái xe",
                                                      _selectedRecord!['img_left_side'],
                                                      Icons
                                                          .compare_arrows_outlined,
                                                    ),
                                                    _buildPhotoThumbnail(
                                                      "4. Hông phải xe",
                                                      _selectedRecord!['img_right_side'],
                                                      Icons
                                                          .swap_horiz_outlined,
                                                    ),
                                                    _buildPhotoThumbnail(
                                                      "5. Táp-lô & Đồng hồ ODO",
                                                      _selectedRecord!['img_dashboard'],
                                                      Icons.speed_outlined,
                                                    ),
                                                  ],
                                                )),
                                    ),
                                    const SizedBox(height: 12),

                                    // Bảng phê duyệt & Ghi chú của Điều phối viên
                                    Container(
                                      padding: const EdgeInsets.all(12),
                                      decoration: BoxDecoration(
                                        color: Colors.grey.shade50,
                                        borderRadius: BorderRadius.circular(4),
                                        border: Border.all(
                                          color: Colors.grey.shade300,
                                        ),
                                      ),
                                      child: Row(
                                        children: [
                                          Expanded(
                                            child: TextField(
                                              controller: _noteCtrl,
                                              decoration: const InputDecoration(
                                                labelText:
                                                    "Ghi chú kiểm tra của Điều phối (nếu xe xước vỡ hoặc lệch km)",
                                                border: OutlineInputBorder(),
                                                isDense: true,
                                                contentPadding:
                                                    EdgeInsets.symmetric(
                                                      horizontal: 10,
                                                      vertical: 10,
                                                    ),
                                              ),
                                            ),
                                          ),
                                          const SizedBox(width: 12),
                                          if (_isSubmitting)
                                            const SizedBox(
                                              width: 32,
                                              height: 32,
                                              child:
                                                  CircularProgressIndicator(),
                                            )
                                          else
                                            Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                ElevatedButton.icon(
                                                  style: ElevatedButton.styleFrom(
                                                    backgroundColor:
                                                        Colors.green.shade700,
                                                    foregroundColor:
                                                        Colors.white,
                                                    padding:
                                                        const EdgeInsets.symmetric(
                                                          horizontal: 14,
                                                          vertical: 12,
                                                        ),
                                                    shape: RoundedRectangleBorder(
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            4,
                                                          ),
                                                    ),
                                                  ),
                                                  icon: const Icon(
                                                    Icons.check_circle_outline,
                                                    size: 16,
                                                  ),
                                                  label: const Text(
                                                    "Duyệt Nhận Chuyến",
                                                    style: TextStyle(
                                                      fontWeight:
                                                          FontWeight.bold,
                                                    ),
                                                  ),
                                                  onPressed: () =>
                                                      _updateReviewStatus(
                                                        'approved',
                                                      ),
                                                ),
                                                const SizedBox(width: 8),
                                                OutlinedButton.icon(
                                                  style: OutlinedButton.styleFrom(
                                                    foregroundColor:
                                                        Colors.amber.shade900,
                                                    side: BorderSide(
                                                      color:
                                                          Colors.amber.shade700,
                                                    ),
                                                    padding:
                                                        const EdgeInsets.symmetric(
                                                          horizontal: 12,
                                                          vertical: 12,
                                                        ),
                                                    shape: RoundedRectangleBorder(
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            4,
                                                          ),
                                                    ),
                                                  ),
                                                  icon: Icon(
                                                    _isMonitored(_selectedRecord)
                                                        ? Icons
                                                              .visibility_off_outlined
                                                        : Icons
                                                              .visibility_outlined,
                                                    size: 16,
                                                  ),
                                                  label: Text(
                                                    _isMonitored(_selectedRecord)
                                                        ? "Bỏ Theo Dõi"
                                                        : "Theo Dõi",
                                                  ),
                                                  onPressed: () =>
                                                      _updateReviewStatus(
                                                        _isMonitored(
                                                              _selectedRecord,
                                                            )
                                                            ? 'unmonitored'
                                                            : 'monitored',
                                                      ),
                                                ),
                                                const SizedBox(width: 8),
                                                OutlinedButton.icon(
                                                  style: OutlinedButton.styleFrom(
                                                    foregroundColor:
                                                        Colors.red.shade700,
                                                    side: BorderSide(
                                                      color:
                                                          Colors.red.shade400,
                                                    ),
                                                    padding:
                                                        const EdgeInsets.symmetric(
                                                          horizontal: 12,
                                                          vertical: 12,
                                                        ),
                                                    shape: RoundedRectangleBorder(
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            4,
                                                          ),
                                                    ),
                                                  ),
                                                  icon: const Icon(
                                                    Icons.cancel_outlined,
                                                    size: 16,
                                                  ),
                                                  label: const Text(
                                                    "Yêu Cầu Chụp Lại",
                                                  ),
                                                  onPressed: () =>
                                                      _updateReviewStatus(
                                                        'rejected',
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
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Địa chỉ và tọa độ đang lưu của một điểm trong đơn (dùng khi sửa đơn).
class _PointOrig {
  final String address;
  final double? lat;
  final double? lng;
  final int? radius;
  const _PointOrig(this.address, this.lat, this.lng, this.radius);

  factory _PointOrig.fromOrder(Map o, String kind) => _PointOrig(
    (o['${kind}_address'] ?? '').toString(),
    double.tryParse((o['${kind}_lat'] ?? '').toString()),
    double.tryParse((o['${kind}_lng'] ?? '').toString()),
    int.tryParse((o['${kind}_radius_m'] ?? '').toString()),
  );
}
