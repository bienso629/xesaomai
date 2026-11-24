class TripMilestone {
  int? orderId;
  final String orderCode;
  bool hasBreakdown;
  String? breakdownReason;
  String? breakdownPhotoUrl;
  final String vehiclePlate;
  final String destinationName;
  final double destinationLat;
  final double destinationLng;
  
  DateTime? arrivedTime;
  double? arrivedLat;
  double? arrivedLng;
  String? arrivedSource; // 'app', 'GPS', 'tay'
  
  // B1. Vào nhà máy: chụp Đồng hồ taplo (kèm GPS & ODO)
  String? pumpBeforePhotoUrl;
  double? pumpBeforeOdoKm;
  DateTime? pumpBeforeTime;
  String? pumpBeforeZaloStatus;

  // B2. Ra nhà máy: chụp Phiếu cân (kèm GPS & khối lượng)
  String? weighSlipPhotoUrl;
  double? weighTonnage;
  DateTime? weighTime;
  String? weighOrderStatus; // 'pending', 'sent', 'failed', 'skipped_no_group'

  // B3. Đến công trình: chụp Đồng hồ taplo (kèm GPS & ODO)
  String? arrivalPhotoUrl;
  double? arrivalOdoKm;
  DateTime? arrivalTime;
  String? arrivalZaloStatus;

  // B4. Giao hàng xong: chụp Biên bản giao hàng (kèm GPS)
  String? deliverySlipPhotoUrl;
  DateTime? deliveryTime;
  String? deliveryZaloStatus;
  Map<String, dynamic>? rawOrder;

  TripMilestone({
    this.orderId,
    required this.orderCode,
    this.hasBreakdown = false,
    this.breakdownReason,
    this.breakdownPhotoUrl,
    required this.vehiclePlate,
    required this.destinationName,
    required this.destinationLat,
    required this.destinationLng,
    this.arrivedTime,
    this.arrivedLat,
    this.arrivedLng,
    this.arrivedSource,
    this.pumpBeforePhotoUrl,
    this.pumpBeforeOdoKm,
    this.pumpBeforeTime,
    this.pumpBeforeZaloStatus,
    this.weighSlipPhotoUrl,
    this.weighTonnage,
    this.weighTime,
    this.weighOrderStatus,
    this.arrivalPhotoUrl,
    this.arrivalOdoKm,
    this.arrivalTime,
    this.arrivalZaloStatus,
    this.deliverySlipPhotoUrl,
    this.deliveryTime,
    this.deliveryZaloStatus,
    this.rawOrder,
  });

}
