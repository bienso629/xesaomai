import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../services/admin_service.dart';
import '../services/app_state.dart';
import '../widgets/center_loading_overlay.dart';
import '../widgets/order_attachments_section.dart';

class DriverOrdersScreen extends StatefulWidget {
  const DriverOrdersScreen({super.key});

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

      final results = await Future.wait([
        AdminService.fetchVehicles(),
        AdminService.fetchOrders(),
      ]);

      final vehiclesRaw = results[0];
      final ordersRaw = results[1];

      final myVehicles = <Map<String, dynamic>>[];
      final myPlates = <String>{};
      for (final raw in vehiclesRaw) {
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
          myOrders.add(o);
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
          myOrders.add(o);
          if (oPlate.isNotEmpty && !myPlates.contains(oPlate)) {
            myPlates.add(oPlate);
            myVehicles.add({'plate_number': oPlate});
          }
        }
      }

      myOrders.sort((a, b) {
        final idA = int.tryParse((a['id'] ?? '0').toString()) ?? 0;
        final idB = int.tryParse((b['id'] ?? '0').toString()) ?? 0;
        return idB.compareTo(idA);
      });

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
    return _plateScopedOrders.where((o) {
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
    final scoped = _plateScopedOrders;
    final list = _filteredOrders;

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

    return Container(
      color: Colors.grey.shade50,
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
          Expanded(
            child: CenterLoadingOverlay(
              isLoading: _isLoading,
              message: 'Đang tải danh sách đơn hàng...',
              child: _isLoading
                  ? const SizedBox.expand()
                  : RefreshIndicator(
                      onRefresh: _loadData,
                      child: list.isEmpty
                          ? ListView(
                              physics: const AlwaysScrollableScrollPhysics(),
                              children: [
                                SizedBox(
                                  height:
                                      MediaQuery.of(context).size.height * 0.55,
                                  child: _buildEmptyState(),
                                ),
                              ],
                            )
                          : ListView.separated(
                              physics: const AlwaysScrollableScrollPhysics(),
                              padding: const EdgeInsets.fromLTRB(
                                12,
                                10,
                                12,
                                18,
                              ),
                              itemCount: list.length,
                              separatorBuilder: (_, _) =>
                                  const SizedBox(height: 10),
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
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border(
          bottom: BorderSide(color: Colors.grey.shade300, width: 1),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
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
                  activeColor: Colors.blue.shade800,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _buildStatusTab(
                  key: 'active',
                  label: 'Đang chạy',
                  count: activeCount,
                  activeColor: Colors.orange.shade800,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _buildStatusTab(
                  key: 'completed',
                  label: 'Hoàn thành',
                  count: completedCount,
                  activeColor: Colors.green.shade700,
                ),
              ),
              if (hasCancelled) ...[
                const SizedBox(width: 6),
                Expanded(
                  child: _buildStatusTab(
                    key: 'cancelled',
                    label: 'Đã hủy',
                    count: cancelledCount,
                    activeColor: Colors.red.shade700,
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 8),

          // 2. Thanh tìm kiếm (chỉ hiện chọn xe khi quản lý từ 2 xe trở lên)
          Row(
            children: [
              if (hasMultiplePlates) ...[
                Container(
                  height: 36,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  decoration: BoxDecoration(
                    color: Colors.grey.shade50,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: Colors.grey.shade300),
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      value: _selectedPlate,
                      isDense: true,
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF0F172A),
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
                child: SizedBox(
                  height: 36,
                  child: TextField(
                    controller: _searchController,
                    onChanged: (_) => setState(() {}),
                    style: const TextStyle(fontSize: 13),
                    decoration: InputDecoration(
                      hintText: 'Tìm mã đơn, hàng hóa, điểm giao...',
                      hintStyle: TextStyle(
                        fontSize: 12.5,
                        color: Colors.grey.shade500,
                      ),
                      prefixIcon: Icon(
                        Icons.search,
                        size: 18,
                        color: Colors.grey.shade600,
                      ),
                      prefixIconConstraints: const BoxConstraints(
                        minWidth: 34,
                        minHeight: 36,
                        maxHeight: 36,
                      ),
                      suffixIcon: _searchController.text.isNotEmpty
                          ? IconButton(
                              onPressed: () {
                                _searchController.clear();
                                setState(() {});
                              },
                              icon: const Icon(Icons.close, size: 16),
                              padding: EdgeInsets.zero,
                            )
                          : null,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 0,
                      ),
                      filled: true,
                      fillColor: Colors.grey.shade50,
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(4),
                        borderSide: BorderSide(color: Colors.grey.shade300),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(4),
                        borderSide: BorderSide(color: Colors.blue.shade800),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (totalCount > 0) ...[
            const SizedBox(height: 6),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'Hiển thị $visibleCount đơn hàng',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: Colors.grey.shade600,
                  ),
                ),
                Text(
                  'Sản lượng đã giao: ${completedTons.toStringAsFixed(1)} tấn',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: Colors.blueGrey.shade700,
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
    return SizedBox(
      height: 36,
      child: InkWell(
        onTap: () => setState(() => _statusFilter = key),
        borderRadius: BorderRadius.circular(4),
        mouseCursor: SystemMouseCursors.click,
        child: Container(
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 6),
          decoration: BoxDecoration(
            color: selected ? activeColor : Colors.white,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(
              color: selected ? activeColor : Colors.grey.shade300,
              width: 1,
            ),
          ),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              '$label ($count)',
              style: TextStyle(
                fontSize: 12,
                fontWeight: selected ? FontWeight.bold : FontWeight.w600,
                color: selected ? Colors.white : Colors.blueGrey.shade800,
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
      color: Colors.white,
      borderRadius: BorderRadius.circular(4),
      child: InkWell(
        onTap: () => _showOrderDetailSheet(order),
        borderRadius: BorderRadius.circular(4),
        mouseCursor: SystemMouseCursors.click,
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: Colors.grey.shade300),
          ),
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Vạch màu trạng thái bên trái
                Container(
                  width: 4,
                  decoration: BoxDecoration(
                    color: statusColor,
                    borderRadius: const BorderRadius.only(
                      topLeft: Radius.circular(3),
                      bottomLeft: Radius.circular(3),
                    ),
                  ),
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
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
                                      fontSize: 14,
                                      fontWeight: FontWeight.bold,
                                      color: Color(0xFF0F172A),
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    showPlateBadge && plate.isNotEmpty
                                        ? '$timeStr • $plate'
                                        : timeStr,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: Colors.grey.shade600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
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
                                  fontSize: 11,
                                  fontWeight: FontWeight.bold,
                                  color: statusColor,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),

                        // 2. Lộ trình 2 dòng tách biệt (Nhận -> Giao)
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 3),
                              child: Icon(
                                Icons.trip_origin,
                                size: 13,
                                color: Colors.blue.shade700,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                pickup,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: Colors.grey.shade700,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 5),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Icon(
                                Icons.location_on,
                                size: 14,
                                color: Colors.red.shade600,
                              ),
                            ),
                            const SizedBox(width: 7),
                            Expanded(
                              child: Text(
                                delivery,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: Color(0xFF0F172A),
                                ),
                              ),
                            ),
                          ],
                        ),
                        if (customer.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Padding(
                            padding: const EdgeInsets.only(left: 21),
                            child: Text(
                              'KH: $customer',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: Colors.grey.shade600,
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(height: 10),
                        Divider(
                          height: 1,
                          thickness: 1,
                          color: Colors.grey.shade200,
                        ),
                        const SizedBox(height: 8),

                        // 3. Chân thẻ: Hàng hóa + Tiến độ ảnh chứng từ + Xem chi tiết
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                '$product • $weightStr tấn',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.bold,
                                  color: Color(0xFF1E293B),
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
                            _loadData();
                          },
                        ),
                      ],
                    ),
                  ),
                ),

                // Nút Đóng lớn ở đáy
                Container(
                  padding: const EdgeInsets.fromLTRB(14, 8, 14, 10),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    border: Border(
                      top: BorderSide(color: Colors.grey.shade200),
                    ),
                  ),
                  child: SizedBox(
                    width: double.infinity,
                    height: 38,
                    child: OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.blueGrey.shade800,
                        side: BorderSide(color: Colors.grey.shade300),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text(
                        'Đóng',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 13,
                        ),
                      ),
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
