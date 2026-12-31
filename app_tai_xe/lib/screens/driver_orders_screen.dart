import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../services/admin_service.dart';
import '../services/app_state.dart';
import '../theme/driver_mobile_theme.dart';
import '../widgets/center_loading_overlay.dart';
import '../widgets/order_attachments_section.dart';

class DriverOrdersScreen extends StatefulWidget {
  const DriverOrdersScreen({super.key});

  /// Kiểm tra đơn đang ở trạng thái thực sự đang chạy (ưu tiên ghim lên đầu).
  static bool isRunningOrderStatus(String raw) {
    return const [
      'in_progress',
      'in_transit',
      'arrived',
      'pumping',
      'pumped',
    ].contains(raw.trim().toLowerCase());
  }

  /// Thứ tự ưu tiên sắp xếp đơn hàng trên app Tài xế:
  /// 0: Đang chạy (ghim lên đầu)
  /// 1: Đã phân công (chờ bắt đầu chạy)
  /// 2: Chờ nhận / các trạng thái chờ khác
  /// 3: Hoàn thành
  /// 4: Đã hủy
  static int orderSortPriority(String raw) {
    final s = raw.trim().toLowerCase();
    if (isRunningOrderStatus(s)) return 0;
    if (s == 'assigned') return 1;
    if (s == 'completed' || s == 'delivered') return 3;
    if (s == 'cancelled') return 4;
    return 2;
  }

  /// So sánh hai đơn hàng: ưu tiên trạng thái trước, cùng nhóm thì đơn mới hơn (id lớn hơn) lên trên.
  static int compareOrdersForDriver(dynamic a, dynamic b) {
    final stA = a is Map ? (a['status'] ?? 'waiting').toString() : 'waiting';
    final stB = b is Map ? (b['status'] ?? 'waiting').toString() : 'waiting';
    final pA = orderSortPriority(stA);
    final pB = orderSortPriority(stB);
    if (pA != pB) return pA.compareTo(pB);
    final idA = a is Map ? (int.tryParse((a['id'] ?? '0').toString()) ?? 0) : 0;
    final idB = b is Map ? (int.tryParse((b['id'] ?? '0').toString()) ?? 0) : 0;
    return idB.compareTo(idA);
  }

  /// Sắp xếp tại chỗ danh sách đơn hàng cho tài xế.
  static void sortOrdersForDriver(List<Map<String, dynamic>> orders) {
    orders.sort(compareOrdersForDriver);
  }

  @override
  State<DriverOrdersScreen> createState() => _DriverOrdersScreenState();
}

class _DriverOrdersScreenState extends State<DriverOrdersScreen> {
  bool _isLoading = true;
  List<Map<String, dynamic>> _myVehicles = [];
  List<Map<String, dynamic>> _orders = [];
  String _selectedPlate = 'all';
  String _statusFilter = 'all'; // all, active, completed, cancelled
  final TextEditingController _searchController = TextEditingController();

  @override
  void initState() {
    super.initState();
    _loadData();
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadData() async {
    setState(() => _isLoading = true);
    try {
      final state = context.read<AppState>();
      final currentUserId = state.currentUserId;
      final roles = state.userRoles.map((r) => r.toLowerCase()).toList();
      final isGasOrMechanicOrManager =
          state.currentUsername == 'admin' ||
          roles.contains('gas_station') ||
          roles.contains('mechanic') ||
          roles.contains('admin') ||
          roles.contains('manager') ||
          roles.contains('dispatcher');

      if (state.pendingDeliverySyncCount > 0) {
        unawaited(
          state.syncOfflineDeliveryQueue().then((batch) {
            if (mounted && batch.uploadedCount > 0) {
              _loadData();
            }
          }),
        );
      }
      final driverPlate = state.selectedPlate.trim();
      final results = await Future.wait<List<dynamic>?>([
        AdminService.fetchVehiclesOrNull(),
        AdminService.fetchOrdersOrNull(
          plateNumber: (!isGasOrMechanicOrManager && driverPlate.isNotEmpty)
              ? driverPlate
              : null,
          driverId: !isGasOrMechanicOrManager ? currentUserId : null,
          matchPlateOrDriver: !isGasOrMechanicOrManager,
          compact: true,
        ),
      ]);

      final vehiclesRaw = results[0];
      final ordersRaw = results[1];

      // Khi mất kết nối mạng, giữ nguyên danh sách hiện tại hoặc nạp đơn hàng đang cache offline
      if (ordersRaw == null) {
        if (!mounted) return;
        final cached = state.activeOrder;
        setState(() {
          if (_orders.isEmpty && cached != null) {
            _orders = [state.applyOfflineOverlayToOrder(cached)];
            final plate =
                (cached['assigned_vehicle_plate'] ??
                        cached['vehicle_plate'] ??
                        state.selectedPlate)
                    .toString()
                    .trim();
            if (plate.isNotEmpty && _myVehicles.isEmpty) {
              _myVehicles = [
                {'plate_number': plate},
              ];
            }
          } else {
            _orders = _orders
                .map((o) => state.applyOfflineOverlayToOrder(o))
                .toList();
          }
          _isLoading = false;
        });
        return;
      }

      final safeVehiclesRaw = vehiclesRaw ?? const [];

      final myVehicles = <Map<String, dynamic>>[];
      final myPlates = <String>{};
      for (final raw in safeVehiclesRaw) {
        final v = Map<String, dynamic>.from(raw as Map);
        final driverId = v['default_driver_id'] ?? v['driver_id'];
        final plate = (v['plate_number'] ?? v['license_plate'] ?? '')
            .toString()
            .trim();
        if (plate.isEmpty) continue;
        if (isGasOrMechanicOrManager ||
            (currentUserId != null &&
                driverId != null &&
                driverId.toString() == currentUserId.toString())) {
          myVehicles.add(v);
          myPlates.add(plate);
        }
      }

      if (myPlates.isEmpty &&
          state.selectedPlate.trim().isNotEmpty &&
          !state.selectedPlate.contains('Chưa')) {
        myPlates.add(state.selectedPlate.trim());
      }

      final myOrders = <Map<String, dynamic>>[];
      for (final raw in ordersRaw) {
        final o = Map<String, dynamic>.from(raw as Map);
        if (isGasOrMechanicOrManager) {
          myOrders.add(state.applyOfflineOverlayToOrder(o));
          continue;
        }
        final oPlate =
            (o['assigned_vehicle_plate'] ?? o['vehicle_plate'] ?? '')
                .toString()
                .trim();
        final oDriverId = o['assigned_driver_id'] ?? o['driver_id'];
        final matchPlate = oPlate.isNotEmpty && myPlates.contains(oPlate);
        final matchDriver =
            currentUserId != null &&
            oDriverId != null &&
            oDriverId.toString() == currentUserId.toString();
        if (matchPlate || matchDriver) {
          myOrders.add(state.applyOfflineOverlayToOrder(o));
          if (oPlate.isNotEmpty && !myPlates.contains(oPlate)) {
            myPlates.add(oPlate);
            myVehicles.add({'plate_number': oPlate});
          }
        }
      }

      DriverOrdersScreen.sortOrdersForDriver(myOrders);

      if (!mounted) return;
      setState(() {
        _myVehicles = myVehicles;
        _orders = myOrders;
        if (_selectedPlate != 'all' && !myPlates.contains(_selectedPlate)) {
          _selectedPlate = 'all';
        }
        _isLoading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _isLoading = false);
    }
  }

  bool _isCompletedStatus(String st) {
    final s = st.toLowerCase();
    return s == 'completed' || s == 'delivered';
  }

  bool _isActiveStatus(String st) {
    return const [
      'assigned',
      'in_progress',
      'in_transit',
      'arrived',
      'pumping',
      'pumped',
    ].contains(st.toLowerCase());
  }

  List<Map<String, dynamic>> get _plateScopedOrders {
    if (_selectedPlate == 'all') return _orders;
    return _orders.where((o) {
      final plate = (o['assigned_vehicle_plate'] ?? o['vehicle_plate'] ?? '')
          .toString()
          .trim();
      return plate == _selectedPlate;
    }).toList();
  }

  List<Map<String, dynamic>> get _filteredOrders {
    final q = _searchController.text.trim().toLowerCase();
    final filtered = _plateScopedOrders.where((o) {
      final st = (o['status'] ?? 'waiting').toString().toLowerCase();
      if (_statusFilter == 'completed' && !_isCompletedStatus(st)) {
        return false;
      }
      if (_statusFilter == 'active' && !_isActiveStatus(st)) {
        return false;
      }
      if (_statusFilter == 'cancelled' && st != 'cancelled') {
        return false;
      }
      if (q.isNotEmpty) {
        final plate =
            (o['assigned_vehicle_plate'] ?? o['vehicle_plate'] ?? '')
                .toString()
                .toLowerCase();
        final code = (o['order_code'] ?? '').toString().toLowerCase();
        final cust = (o['customer_name'] ?? '').toString().toLowerCase();
        final prod = (o['product_name'] ?? '').toString().toLowerCase();
        final pick =
            (o['pickup_address'] ?? o['pickup_location'] ?? '')
                .toString()
                .toLowerCase();
        final deliv =
            (o['delivery_address'] ?? o['delivery_location'] ?? '')
                .toString()
                .toLowerCase();
        if (!code.contains(q) &&
            !cust.contains(q) &&
            !prod.contains(q) &&
            !pick.contains(q) &&
            !deliv.contains(q) &&
            !plate.contains(q)) {
          return false;
        }
      }
      return true;
    }).toList();
    DriverOrdersScreen.sortOrdersForDriver(filtered);
    return filtered;
  }

  String _statusLabel(String raw) {
    switch (raw.toLowerCase()) {
      case 'completed':
      case 'delivered':
        return 'Hoàn thành';
      case 'in_progress':
      case 'in_transit':
      case 'arrived':
      case 'pumping':
      case 'pumped':
        return 'Đang chạy';
      case 'assigned':
        return 'Đã phân công';
      case 'cancelled':
        return 'Đã hủy';
      default:
        return 'Chờ nhận';
    }
  }

  Color _statusColor(String raw) {
    switch (raw.toLowerCase()) {
      case 'completed':
      case 'delivered':
        return Colors.green.shade700;
      case 'in_progress':
      case 'in_transit':
      case 'arrived':
      case 'pumping':
      case 'pumped':
        return Colors.blue.shade800;
      case 'assigned':
        return Colors.orange.shade800;
      case 'cancelled':
        return Colors.red.shade700;
      default:
        return Colors.blueGrey.shade600;
    }
  }

  String _formatDate(dynamic raw) {
    final s = (raw ?? '').toString().trim();
    if (s.isEmpty) return '--';
    try {
      final dt = DateTime.parse(s).toLocal();
      final dd = dt.day.toString().padLeft(2, '0');
      final mm = dt.month.toString().padLeft(2, '0');
      final hh = dt.hour.toString().padLeft(2, '0');
      final mi = dt.minute.toString().padLeft(2, '0');
      return '$hh:$mi • $dd/$mm/${dt.year}';
    } catch (_) {
      return s.length > 16 ? s.substring(0, 16) : s;
    }
  }

  String _formatWeight(dynamic raw) {
    if (raw == null) return '0';
    final numVal = raw is num
        ? raw.toDouble()
        : (double.tryParse(raw.toString()) ?? 0);
    if (numVal == numVal.roundToDouble()) {
      return numVal.toInt().toString();
    }
    return numVal.toStringAsFixed(1);
  }

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppState>();
    final roles = appState.userRoles.map((r) => r.toLowerCase()).toList();
    final bool isManagerOrSupport =
        appState.currentUsername == 'admin' ||
        roles.contains('admin') ||
        roles.contains('manager') ||
        roles.contains('dispatcher') ||
        roles.contains('gas_station') ||
        roles.contains('mechanic');
    final bool isDriverLocked =
        !isManagerOrSupport &&
        (!appState.isApprovedByDispatcher ||
            appState.isVehicleLockedByBreakdown());

    final rawScoped = _plateScopedOrders;
    final scoped = isDriverLocked
        ? rawScoped.where((o) {
            final st = (o['status'] ?? 'waiting').toString().toLowerCase();
            return _isCompletedStatus(st) || st == 'cancelled';
          }).toList()
        : rawScoped;
    final list = isDriverLocked
        ? _filteredOrders.where((o) {
            final st = (o['status'] ?? 'waiting').toString().toLowerCase();
            return _isCompletedStatus(st) || st == 'cancelled';
          }).toList()
        : _filteredOrders;

    final int totalCount = scoped.length;
    final int activeCount = scoped
        .where((o) => _isActiveStatus((o['status'] ?? '').toString()))
        .length;
    final int completedCount = scoped
        .where((o) => _isCompletedStatus((o['status'] ?? '').toString()))
        .length;
    final int cancelledCount = scoped
        .where((o) => (o['status'] ?? '').toString().toLowerCase() == 'cancelled')
        .length;

    double completedTons = 0;
    for (final o in scoped) {
      if (_isCompletedStatus((o['status'] ?? '').toString())) {
        final w = o['cargo_weight_tons'];
        if (w is num) {
          completedTons += w.toDouble();
        } else {
          completedTons += double.tryParse((w ?? '0').toString()) ?? 0;
        }
      }
    }

    final plates = <String>[];
    for (final v in _myVehicles) {
      final p = (v['plate_number'] ?? v['license_plate'] ?? '')
          .toString()
          .trim();
      if (p.isNotEmpty && !plates.contains(p)) plates.add(p);
    }

    return Theme(
      data: DriverMobileTheme.apply(Theme.of(context)),
      child: Material(
        color: DriverColors.bg,
        child: Column(
          children: [
            _buildTopFilterBar(
              plates: plates,
              totalCount: totalCount,
              activeCount: activeCount,
              completedCount: completedCount,
              cancelledCount: cancelledCount,
              completedTons: completedTons,
              visibleCount: list.length,
            ),
            if (isDriverLocked)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.fromLTRB(14, 12, 14, 0),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: DriverColors.dangerBg,
                  borderRadius: BorderRadius.circular(DriverRadius.inner),
                  border: Border.all(
                    color: DriverColors.dangerBorder,
                    width: 1.2,
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(
                      Icons.lock_outline_rounded,
                      color: DriverColors.danger,
                      size: 19,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        appState.isVehicleLockedByBreakdown()
                            ? 'Khóa nhận đơn hàng: Xe ${appState.selectedPlate} đang báo hỏng. Chỉ hiển thị lịch sử đơn cũ.'
                            : (appState.isInspectionCompleted
                                  ? 'Khóa nhận đơn hàng: Xe ${appState.selectedPlate} đang cần chụp lại 5 ảnh kiểm tra xe tuần này. Chỉ hiển thị lịch sử đơn cũ.'
                                  : 'Khóa nhận đơn hàng: Xe ${appState.selectedPlate} chưa hoàn tất 5 ảnh kiểm tra xe tuần này. Chỉ hiển thị lịch sử đơn cũ.'),
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: DriverColors.danger,
                          height: 1.38,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            Expanded(
              child: CenterLoadingOverlay(
                isLoading: _isLoading,
                message: 'Đang tải danh sách đơn hàng...',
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
                                    child: _buildEmptyState(),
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
                                itemBuilder: (ctx, i) => _buildOrderCard(
                                  list[i],
                                  showPlateBadge: plates.length > 1,
                                ),
                              ),
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTopFilterBar({
    required List<String> plates,
    required int totalCount,
    required int activeCount,
    required int completedCount,
    required int cancelledCount,
    required double completedTons,
    required int visibleCount,
  }) {
    final bool hasMultiplePlates = plates.length > 1;
    final bool hasCancelled = cancelledCount > 0;

    return Container(
      decoration: const BoxDecoration(
        color: DriverColors.card,
        border: Border(
          bottom: BorderSide(color: DriverColors.border, width: 1),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 1. Hàng nút lọc trạng thái chia đều, chạm trực tiếp không cần cuộn ngang
          Row(
            children: [
              Expanded(
                child: _buildStatusTab(
                  key: 'all',
                  label: 'Tất cả',
                  count: totalCount,
                  activeColor: DriverColors.navy,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _buildStatusTab(
                  key: 'active',
                  label: 'Đang chạy',
                  count: activeCount,
                  activeColor: DriverColors.warning,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _buildStatusTab(
                  key: 'completed',
                  label: 'Hoàn thành',
                  count: completedCount,
                  activeColor: DriverColors.success,
                ),
              ),
              if (hasCancelled) ...[
                const SizedBox(width: 6),
                Expanded(
                  child: _buildStatusTab(
                    key: 'cancelled',
                    label: 'Đã hủy',
                    count: cancelledCount,
                    activeColor: DriverColors.danger,
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 10),

          // 2. Thanh tìm kiếm (chỉ hiện chọn xe khi quản lý từ 2 xe trở lên)
          Row(
            children: [
              if (hasMultiplePlates) ...[
                Container(
                  constraints: const BoxConstraints(minHeight: 44),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: DriverColors.bg,
                    borderRadius: BorderRadius.circular(DriverRadius.input),
                    border: Border.all(color: DriverColors.border),
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      value: _selectedPlate,
                      isDense: true,
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                        color: DriverColors.textPrimary,
                      ),
                      items: [
                        const DropdownMenuItem(
                          value: 'all',
                          child: Text('Tất cả xe'),
                        ),
                        ...plates.map(
                          (p) => DropdownMenuItem(
                            value: p,
                            child: Text(p),
                          ),
                        ),
                      ],
                      onChanged: (v) {
                        if (v != null) setState(() => _selectedPlate = v);
                      },
                    ),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              Expanded(
                child: TextField(
                  controller: _searchController,
                  onChanged: (_) => setState(() {}),
                  style: const TextStyle(
                    fontSize: 14.5,
                    color: DriverColors.textPrimary,
                  ),
                  decoration: InputDecoration(
                    hintText: 'Tìm mã đơn, hàng hóa, điểm giao...',
                    hintStyle: const TextStyle(
                      fontSize: 13.5,
                      color: DriverColors.textMuted,
                    ),
                    prefixIcon: const Icon(
                      Icons.search_rounded,
                      size: 20,
                      color: DriverColors.textMuted,
                    ),
                    suffixIcon: _searchController.text.isNotEmpty
                        ? IconButton(
                            onPressed: () {
                              _searchController.clear();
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
                      borderSide: const BorderSide(color: DriverColors.border),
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
              ),
            ],
          ),
          if (totalCount > 0) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 12,
              runSpacing: 4,
              alignment: WrapAlignment.spaceBetween,
              children: [
                Text(
                  'Hiển thị $visibleCount đơn hàng',
                  style: const TextStyle(
                    fontSize: 12.5,
                    color: DriverColors.textMuted,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                Text(
                  'Sản lượng đã giao: ${completedTons.toStringAsFixed(1)} tấn',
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
    );
  }

  Widget _buildStatusTab({
    required String key,
    required String label,
    required int count,
    required Color activeColor,
  }) {
    final bool selected = _statusFilter == key;
    return Material(
      color: selected ? activeColor : DriverColors.bg,
      borderRadius: BorderRadius.circular(DriverRadius.inner),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => setState(() => _statusFilter = key),
        mouseCursor: SystemMouseCursors.click,
        child: Container(
          constraints: const BoxConstraints(minHeight: 42),
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(DriverRadius.inner),
            border: Border.all(
              color: selected ? activeColor : DriverColors.border,
              width: selected ? 1.5 : 1,
            ),
          ),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              '$label ($count)',
              style: TextStyle(
                fontSize: 13,
                fontWeight: selected ? FontWeight.w800 : FontWeight.w700,
                color: selected ? Colors.white : DriverColors.textPrimary,
                fontFeatures: DriverTypography.tabular,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildEmptyState() {
    final bool isFiltering =
        _statusFilter != 'all' || _searchController.text.trim().isNotEmpty;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.local_shipping_outlined,
              size: 44,
              color: Colors.grey.shade400,
            ),
            const SizedBox(height: 10),
            Text(
              isFiltering
                  ? 'Không tìm thấy đơn hàng phù hợp'
                  : 'Chưa có đơn hàng vận chuyển',
              style: const TextStyle(
                fontSize: 14.5,
                fontWeight: FontWeight.bold,
                color: Color(0xFF1E293B),
              ),
            ),
            const SizedBox(height: 4),
            Text(
              isFiltering
                  ? 'Thử đổi bộ lọc hoặc xóa từ khóa tìm kiếm.'
                  : 'Các chuyến hàng được phân công hoặc đã giao sẽ hiển thị tại đây.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12.5, color: Colors.grey.shade600),
            ),
            if (isFiltering) ...[
              const SizedBox(height: 12),
              SizedBox(
                height: 36,
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                  onPressed: () {
                    _searchController.clear();
                    setState(() {
                      _statusFilter = 'all';
                      _selectedPlate = 'all';
                    });
                  },
                  child: const Text('Xem tất cả đơn'),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildOrderCard(
    Map<String, dynamic> order, {
    required bool showPlateBadge,
  }) {
    final code = (order['order_code'] ?? '---').toString();
    final statusRaw = (order['status'] ?? 'waiting').toString();
    final isPinnedRunning = DriverOrdersScreen.isRunningOrderStatus(statusRaw);
    final statusColor = _statusColor(statusRaw);
    final statusText = _statusLabel(statusRaw);
    final plate =
        (order['assigned_vehicle_plate'] ?? order['vehicle_plate'] ?? '')
            .toString()
            .trim();
    final product = (order['product_name'] ?? 'Vật liệu').toString();
    final weightStr = _formatWeight(order['cargo_weight_tons']);
    final pickupRaw =
        (order['pickup_address'] ?? order['pickup_location'] ?? '')
            .toString()
            .trim();
    final deliveryRaw =
        (order['delivery_address'] ?? order['delivery_location'] ?? '')
            .toString()
            .trim();
    final pickup = pickupRaw.isNotEmpty ? pickupRaw : 'Chưa cập nhật';
    final delivery = deliveryRaw.isNotEmpty ? deliveryRaw : 'Chưa cập nhật';
    final customer = (order['customer_name'] ?? '').toString().trim();
    final timeStr = _formatDate(order['updated_at'] ?? order['created_at']);

    final bool hasFactoryIn =
        (order['pump_slip_before_photo_url'] ?? '').toString().trim().isNotEmpty;
    final bool hasWeigh =
        (order['weigh_slip_photo_url'] ?? '').toString().trim().isNotEmpty;
    final bool hasArrival =
        (order['arrival_photo_url'] ?? '').toString().trim().isNotEmpty;
    final bool hasDelivery =
        (order['delivery_slip_photo_url'] ?? '').toString().trim().isNotEmpty;
    final int photoCount =
        (hasFactoryIn ? 1 : 0) +
        (hasWeigh ? 1 : 0) +
        (hasArrival ? 1 : 0) +
        (hasDelivery ? 1 : 0);
    final bool hasBreakdown =
        order['has_breakdown'] == true ||
        (order['breakdown_photo_url'] ?? '').toString().trim().isNotEmpty;

    return Material(
      color: DriverColors.card,
      borderRadius: BorderRadius.circular(DriverRadius.card),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => _showOrderDetailSheet(order),
        borderRadius: BorderRadius.circular(DriverRadius.card),
        mouseCursor: SystemMouseCursors.click,
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(DriverRadius.card),
            border: Border.all(
              color: isPinnedRunning
                  ? Colors.blue.shade300
                  : DriverColors.border,
              width: isPinnedRunning ? 1.6 : 1.2,
            ),
          ),
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Vạch màu trạng thái bên trái
                Container(width: 5, color: statusColor),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (isPinnedRunning)
                          Container(
                            margin: const EdgeInsets.only(bottom: 6),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.blue.shade50,
                              borderRadius: BorderRadius.circular(
                                DriverRadius.chip,
                              ),
                              border: Border.all(color: Colors.blue.shade200),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.push_pin_rounded,
                                  size: 12,
                                  color: Colors.blue.shade800,
                                ),
                                const SizedBox(width: 4),
                                Flexible(
                                  child: Text(
                                    'Đang chạy - Ghim trên đầu',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      color: Colors.blue.shade800,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        // 1. Mã đơn + Trạng thái
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    code,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 16,
                                      fontWeight: FontWeight.w800,
                                      color: DriverColors.navy,
                                      fontFeatures: DriverTypography.tabular,
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    showPlateBadge && plate.isNotEmpty
                                        ? '$timeStr • $plate'
                                        : timeStr,
                                    style: const TextStyle(
                                      fontSize: 12.5,
                                      color: DriverColors.textMuted,
                                      fontWeight: FontWeight.w500,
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
                                color: statusColor.withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(
                                  DriverRadius.chip,
                                ),
                                border: Border.all(
                                  color: statusColor.withValues(alpha: 0.35),
                                ),
                              ),
                              child: Text(
                                statusText,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color: statusColor,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),

                        // 2. Lộ trình 2 dòng tách biệt (Nhận -> Giao)
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Padding(
                              padding: EdgeInsets.only(top: 3),
                              child: Icon(
                                Icons.trip_origin_rounded,
                                size: 15,
                                color: DriverColors.navy,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                pickup,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 13.5,
                                  color: DriverColors.textSecondary,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Padding(
                              padding: EdgeInsets.only(top: 2),
                              child: Icon(
                                Icons.location_on_rounded,
                                size: 16,
                                color: DriverColors.danger,
                              ),
                            ),
                            const SizedBox(width: 7),
                            Expanded(
                              child: Text(
                                delivery,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w700,
                                  color: DriverColors.textPrimary,
                                  height: 1.3,
                                ),
                              ),
                            ),
                          ],
                        ),
                        if (customer.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Padding(
                            padding: const EdgeInsets.only(left: 23),
                            child: Text(
                              'KH: $customer',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 12.5,
                                color: DriverColors.textMuted,
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(height: 12),
                        const Divider(
                          height: 1,
                          thickness: 1,
                          color: DriverColors.borderSoft,
                        ),
                        const SizedBox(height: 10),

                        // 3. Chân thẻ: Hàng hóa + Tiến độ ảnh chứng từ + Xem chi tiết
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                '$product • $weightStr tấn',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w800,
                                  color: DriverColors.textPrimary,
                                  fontFeatures: DriverTypography.tabular,
                                ),
                              ),
                            ),
                            if (hasBreakdown) ...[
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 2,
                                ),
                                margin: const EdgeInsets.only(right: 6),
                                decoration: BoxDecoration(
                                  color: Colors.red.shade50,
                                  borderRadius: BorderRadius.circular(4),
                                  border: Border.all(
                                    color: Colors.red.shade300,
                                  ),
                                ),
                                child: Text(
                                  'Báo hỏng',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.bold,
                                    color: Colors.red.shade700,
                                  ),
                                ),
                              ),
                            ],
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: photoCount == 4
                                    ? Colors.green.shade50
                                    : Colors.grey.shade100,
                                borderRadius: BorderRadius.circular(4),
                                border: Border.all(
                                  color: photoCount == 4
                                      ? Colors.green.shade300
                                      : Colors.grey.shade300,
                                ),
                              ),
                              child: Text(
                                '$photoCount/4 ảnh',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: photoCount == 4
                                      ? Colors.green.shade800
                                      : Colors.blueGrey.shade700,
                                ),
                              ),
                            ),
                            const SizedBox(width: 4),
                            Icon(
                              Icons.chevron_right,
                              size: 18,
                              color: Colors.grey.shade500,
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

  void _showOrderDetailSheet(Map<String, dynamic> order) {
    final code = (order['order_code'] ?? '---').toString();
    final customer = (order['customer_name'] ?? '').toString().trim();
    final product = (order['product_name'] ?? 'Vật liệu').toString();
    final weightStr = _formatWeight(order['cargo_weight_tons']);
    final pickupRaw =
        (order['pickup_address'] ?? order['pickup_location'] ?? '')
            .toString()
            .trim();
    final deliveryRaw =
        (order['delivery_address'] ?? order['delivery_location'] ?? '')
            .toString()
            .trim();
    final pickup = pickupRaw.isNotEmpty ? pickupRaw : 'Chưa cập nhật';
    final delivery = deliveryRaw.isNotEmpty ? deliveryRaw : 'Chưa cập nhật';
    final plate =
        (order['assigned_vehicle_plate'] ??
                order['vehicle_plate'] ??
                'Chưa gán xe')
            .toString();
    final statusRaw = (order['status'] ?? 'waiting').toString();
    final statusColor = _statusColor(statusRaw);
    final statusText = _statusLabel(statusRaw);
    final notes = (order['notes'] ?? '').toString().trim();
    final timeStr = _formatDate(order['updated_at'] ?? order['created_at']);

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(4)),
      ),
      builder: (ctx) {
        final maxHeight = MediaQuery.of(ctx).size.height * 0.88;
        return ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Tay kéo gọn
                Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(top: 8, bottom: 4),
                  decoration: BoxDecoration(
                    color: Colors.grey.shade300,
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
                // Header chi tiết đơn hàng
                Container(
                  padding: const EdgeInsets.fromLTRB(14, 6, 8, 10),
                  decoration: BoxDecoration(
                    border: Border(
                      bottom: BorderSide(color: Colors.grey.shade200),
                    ),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              code,
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.bold,
                                color: Color(0xFF0F172A),
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              'Cập nhật: $timeStr',
                              style: TextStyle(
                                fontSize: 11.5,
                                color: Colors.grey.shade600,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: statusColor.withValues(alpha: 0.1),
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(
                            color: statusColor.withValues(alpha: 0.35),
                          ),
                        ),
                        child: Text(
                          statusText,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.bold,
                            color: statusColor,
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      IconButton(
                        onPressed: () => Navigator.pop(ctx),
                        icon: Icon(
                          Icons.close,
                          color: Colors.blueGrey.shade700,
                          size: 20,
                        ),
                        constraints: const BoxConstraints(
                          minWidth: 34,
                          minHeight: 34,
                        ),
                        padding: EdgeInsets.zero,
                      ),
                    ],
                  ),
                ),

                // Nội dung cuộn mượt
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // 3 ô tóm tắt nổi bật: Hàng hóa | Khối lượng | Biển số
                        Row(
                          children: [
                            Expanded(
                              flex: 3,
                              child: _summaryBox('Mặt hàng', product),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              flex: 2,
                              child: _summaryBox('Khối lượng', '$weightStr tấn'),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              flex: 2,
                              child: _summaryBox('Xe vận tải', plate),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),

                        // Khối lộ trình Nhận -> Giao
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: Colors.grey.shade50,
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(color: Colors.grey.shade200),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              _routeDetailRow(
                                icon: Icons.trip_origin,
                                iconColor: Colors.blue.shade700,
                                label: 'Điểm nhận hàng',
                                value: pickup,
                              ),
                              const SizedBox(height: 10),
                              _routeDetailRow(
                                icon: Icons.location_on,
                                iconColor: Colors.red.shade600,
                                label: 'Điểm giao hàng',
                                value: delivery,
                              ),
                              if (customer.isNotEmpty) ...[
                                const SizedBox(height: 10),
                                _routeDetailRow(
                                  icon: Icons.business_outlined,
                                  iconColor: Colors.blueGrey.shade600,
                                  label: 'Khách hàng',
                                  value: customer,
                                ),
                              ],
                              if (notes.isNotEmpty) ...[
                                const SizedBox(height: 10),
                                _routeDetailRow(
                                  icon: Icons.notes_outlined,
                                  iconColor: Colors.orange.shade800,
                                  label: 'Ghi chú',
                                  value: notes,
                                ),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(height: 14),

                        // Chứng từ & Hình ảnh chuyến
                        OrderAttachmentsSection(
                          order: order,
                          onOrderUpdated: (updated) {
                            Navigator.pop(ctx);
                            if (updated['_offlineQueued'] == true) {
                              final updatedId = updated['id'];
                              if (mounted && updatedId != null) {
                                setState(() {
                                  _orders = _orders.map((o) {
                                    if (o['id'] == updatedId) {
                                      return context
                                          .read<AppState>()
                                          .applyOfflineOverlayToOrder(o);
                                    }
                                    return o;
                                  }).toList();
                                });
                              }
                            } else {
                              _loadData();
                            }
                          },
                        ),
                      ],
                    ),
                  ),
                ),


              ],
            ),
          ),
        );
      },
    );
  }

  Widget _summaryBox(String label, String value) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.blue.shade50.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: Colors.blue.shade100),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(fontSize: 11, color: Colors.blueGrey.shade600),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.bold,
              color: Color(0xFF0F172A),
            ),
          ),
        ],
      ),
    );
  }

  Widget _routeDetailRow({
    required IconData icon,
    required Color iconColor,
    required String label,
    required String value,
  }) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Icon(icon, size: 15, color: iconColor),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
              ),
              const SizedBox(height: 1),
              Text(
                value,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFF0F172A),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
