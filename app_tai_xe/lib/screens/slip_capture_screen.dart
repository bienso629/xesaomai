import 'dart:convert';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import '../widgets/center_loading_overlay.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';
import '../services/app_state.dart';
import '../theme/driver_mobile_theme.dart';
import '../widgets/driver_mobile_components.dart';
import '../services/admin_service.dart';
import '../services/gps_service.dart';
import '../services/offline_delivery_queue_service.dart';

/// Màn hình chụp ảnh chứng từ & sự cố gắn vào Đơn hàng vận tải theo quy trình 4 bước:
/// - 'pump_slip_before' : B1. Vào nhà máy — chụp Đồng hồ taplo (kèm GPS & ODO)
/// - 'weigh_slip'       : B2. Ra nhà máy — chụp Phiếu cân (kèm GPS & khối lượng)
/// - 'arrival_photo'    : B3. Đến công trình — chụp Đồng hồ taplo (kèm GPS & ODO)
/// - 'delivery_slip'    : B4. Giao hàng xong — chụp Biên bản giao hàng (kèm GPS)
/// - 'breakdown'        : Báo hỏng xe trong lúc vận chuyển (tài khoản Tài xế chụp)
/// - 'repair'           : Báo cáo tình trạng sửa chữa xe (tài khoản Kỹ thuật chụp)
///
/// Bo góc 4px theo QUY_TAC_STYLE_APP.md, nút bấm chuẩn 30-36px.
class SlipCaptureScreen extends StatefulWidget {
  const SlipCaptureScreen({
    super.key,
    required this.slipType,
    this.orderId,
    this.orderCode,
    this.vehiclePlate,
    this.orderData,
  });

  final String slipType;
  final int? orderId;
  final String? orderCode;
  final String? vehiclePlate;
  final Map<String, dynamic>? orderData;

  static Future<Map<String, dynamic>?> show(
    BuildContext context, {
    required String slipType,
    int? orderId,
    String? orderCode,
    String? vehiclePlate,
    Map<String, dynamic>? orderData,
  }) {
    return Navigator.of(context).push<Map<String, dynamic>?>(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => SlipCaptureScreen(
          slipType: slipType,
          orderId: orderId,
          orderCode: orderCode,
          vehiclePlate: vehiclePlate,
          orderData: orderData,
        ),
      ),
    );
  }

  @override
  State<SlipCaptureScreen> createState() => _SlipCaptureScreenState();
}

class _SlipCaptureScreenState extends State<SlipCaptureScreen>
    with WidgetsBindingObserver {
  CameraController? _cameraController;
  bool _isCameraReady = false;
  bool _isCapturing = false;
  bool _isSubmitting = false;
  String _permissionState = 'checking';
  String? _capturedPath;
  bool _flashOn = false;

  final TextEditingController _noteController = TextEditingController();
  final TextEditingController _tonnageController = TextEditingController();
  final TextEditingController _codeController = TextEditingController();
  final TextEditingController _odoController = TextEditingController();
  final TextEditingController _locationController = TextEditingController();
  String _repairStatus = 'fixed';
  bool _userEditedOdo = false;
  Offset? _focusPointOffset;
  bool _showFocusRing = false;
  bool _isScanningOdo = false;

  String get _normalizedType {
    switch (widget.slipType.trim().toLowerCase()) {
      case 'pump_before':
      case 'pump_slip_before':
      case 'factory_in':
      case 'enter_factory':
      case 'b1':
        return 'pump_slip_before';
      case 'weigh':
      case 'weigh_slip':
      case 'factory_out':
      case 'leave_factory':
      case 'b2':
        return 'weigh_slip';
      case 'arrival':
      case 'arrival_photo':
      case 'site_arrival':
      case 'arrive_site':
      case 'b3':
        return 'arrival_photo';
      case 'delivery':
      case 'delivery_slip':
      case 'delivery_done':
      case 'handover':
      case 'b4':
        return 'delivery_slip';
      case 'breakdown':
        return 'breakdown';
      case 'repair':
        return 'repair';
      default:
        return widget.slipType;
    }
  }

  bool get _isTaploStep =>
      _normalizedType == 'pump_slip_before' ||
      _normalizedType == 'arrival_photo';

  String get _stepEyebrow {
    switch (_normalizedType) {
      case 'pump_slip_before':
        return 'Bước 1/4 • Camera trong app';
      case 'weigh_slip':
        return 'Bước 2/4 • Camera trong app';
      case 'arrival_photo':
        return 'Bước 3/4 • Camera trong app';
      case 'delivery_slip':
        return 'Bước 4/4 • Camera trong app';
      default:
        final parts = <String>[
          'Camera trong app',
          if ((widget.orderCode ?? '').trim().isNotEmpty)
            'Đơn ${widget.orderCode!.trim()}',
        ];
        return parts.join(' • ');
    }
  }

  String get _screenTitle {
    switch (_normalizedType) {
      case 'pump_slip_before':
        return "Chụp Taplo vào nhà máy";
      case 'weigh_slip':
        return "Chụp phiếu cân";
      case 'arrival_photo':
        return "Chụp Taplo đến khách";
      case 'delivery_slip':
        return "Chụp biên bản giao";
      case 'breakdown':
        return "Chụp Ảnh & Báo Hỏng Xe";
      case 'repair':
        return "Chụp Ảnh Sửa Chữa Xe";
      default:
        return "Chụp Ảnh Chứng Từ";
    }
  }

  String get _shortFramePrompt {
    switch (_normalizedType) {
      case 'pump_slip_before':
        return "Đặt rõ đồng hồ Taplo vào khung cam";
      case 'weigh_slip':
        return "Đặt cả tờ phiếu vào khung cam";
      case 'arrival_photo':
        return "Đặt rõ đồng hồ Taplo vào khung cam";
      case 'delivery_slip':
        return "Đặt cả biên bản giao vào khung cam";
      default:
        return _guideText;
    }
  }

  String get _guideText {
    switch (_normalizedType) {
      case 'pump_slip_before':
        return "Chụp rõ mặt Đồng hồ Taplo (số Km ODO) khi xe vào nhà máy.";
      case 'weigh_slip':
        return "Căn chỉnh giấy Phiếu cân khi ra nhà máy vào khung, đảm bảo đọc rõ khối lượng và mã phiếu.";
      case 'arrival_photo':
        return "Chụp rõ mặt Đồng hồ Taplo (số Km ODO) khi xe đến công trình giao hàng.";
      case 'delivery_slip':
        return "Căn chỉnh Biên bản giao hàng vào khung, đảm bảo rõ chữ ký xác nhận và khối lượng.";
      case 'breakdown':
        return "Chụp rõ vị trí/bộ phận xe gặp sự cố hỏng hóc trong quá trình vận chuyển.";
      case 'repair':
        return "Chụp rõ hiện trạng bộ phận xe sau khi kiểm tra / khắc phục sửa chữa.";
      default:
        return "Căn chỉnh hình chụp rõ nét vào khung.";
    }
  }

  /// Tọa độ GPS lấy NGAY lúc bấm chụp. Bắt buộc phải có mới cho gửi ảnh.
  GpsFix? _gpsFix;
  bool _isLocating = false;
  GpsException? _gpsError;

  Map<String, dynamic>? _resolvedOrder;
  double? _distPickup;
  double? _distDelivery;
  bool? _isWithinRadius;
  String? _radiusSummary;

  void _calculateGeo() {
    final fix = _gpsFix;
    final ord = _resolvedOrder;
    if (fix == null || ord == null) {
      _distPickup = null;
      _distDelivery = null;
      _isWithinRadius = null;
      _radiusSummary = null;
      return;
    }

    final pLat = double.tryParse('${ord['pickup_lat'] ?? ''}');
    final pLng = double.tryParse('${ord['pickup_lng'] ?? ''}');
    final pRad = int.tryParse('${ord['pickup_radius_m'] ?? ''}') ?? 2000;

    final dLat = double.tryParse('${ord['delivery_lat'] ?? ''}');
    final dLng = double.tryParse('${ord['delivery_lng'] ?? ''}');
    final dRad = int.tryParse('${ord['delivery_radius_m'] ?? ''}') ?? 2000;

    if (pLat != null && pLng != null) {
      _distPickup = Geolocator.distanceBetween(fix.lat, fix.lng, pLat, pLng);
    }
    if (dLat != null && dLng != null) {
      _distDelivery = Geolocator.distanceBetween(fix.lat, fix.lng, dLat, dLng);
    }

    if (_normalizedType == 'pump_slip_before') {
      if (_distPickup != null) {
        _isWithinRadius = _distPickup! <= pRad;
        _radiusSummary = _isWithinRadius!
            ? "Trong bán kính: Cách Nơi nhận ${_distPickup!.round()}m (tối đa ${pRad}m)"
            : "Vượt bán kính: Cách Nơi nhận ${_distPickup!.round()}m (cho phép ${pRad}m)";
      }
    } else if (_normalizedType == 'arrival_photo' || _normalizedType == 'delivery_slip') {
      if (_distDelivery != null) {
        _isWithinRadius = _distDelivery! <= dRad;
        _radiusSummary = _isWithinRadius!
            ? "Trong bán kính: Cách Điểm giao ${_distDelivery!.round()}m (tối đa ${dRad}m)"
            : "Vượt bán kính: Cách Điểm giao ${_distDelivery!.round()}m (cho phép ${dRad}m)";
      }
    } else if (_normalizedType == 'weigh_slip') {
      final inPick = _distPickup != null && _distPickup! <= pRad;
      final inDeli = _distDelivery != null && _distDelivery! <= dRad;
      _isWithinRadius = inPick || inDeli;
      if (inPick) {
        _radiusSummary = "Hợp lệ tại Nơi nhận (Cách ${_distPickup!.round()}m / ${pRad}m)";
      } else if (inDeli) {
        _radiusSummary = "Hợp lệ tại Điểm giao (Cách ${_distDelivery!.round()}m / ${dRad}m)";
      } else {
        final List<String> parts = [];
        if (_distPickup != null) parts.add("Nơi nhận: ${_distPickup!.round()}m/${pRad}m");
        if (_distDelivery != null) parts.add("Điểm giao: ${_distDelivery!.round()}m/${dRad}m");
        _radiusSummary = "Ngoài bán kính (${parts.join(' - ')})";
      }
    }
  }

  Future<void> _captureGpsFix() async {
    setState(() {
      _isLocating = true;
      _gpsError = null;
      _gpsFix = null;
      _distPickup = null;
      _distDelivery = null;
      _isWithinRadius = null;
      _radiusSummary = null;
    });
    try {
      final fix = await GpsService.getCurrentFix();
      if (mounted) {
        setState(() {
          _gpsFix = fix;
          _calculateGeo();
        });
      }
    } on GpsException catch (e) {
      if (mounted) setState(() => _gpsError = e);
    } on MissingPluginException {
      if (mounted) {
        setState(() {
          _gpsError = const GpsException(
            'Thiết bị thử nghiệm chưa hỗ trợ GPS trực tiếp.',
          );
        });
      }
    } finally {
      if (mounted) setState(() => _isLocating = false);
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _requestPermissionAndInitCamera();

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final state = context.read<AppState>();
      _resolvedOrder = widget.orderData ?? state.activeOrder ?? state.currentTrip?.rawOrder;
      if (_gpsFix != null) {
        setState(() => _calculateGeo());
      }
    });

    // Yeu cau bat GPS de doi chieu: lay toa do ngay khi vao man hinh chup
    // de tai xe thay trang thai GPS truoc khi bam chup.
    _captureGpsFix();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cameraController?.dispose();
    _noteController.dispose();
    _tonnageController.dispose();
    _codeController.dispose();
    _odoController.dispose();
    _locationController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState lifecycle) {
    if (lifecycle == AppLifecycleState.inactive ||
        lifecycle == AppLifecycleState.paused) {
      final c = _cameraController;
      _cameraController = null;
      if (mounted) setState(() => _isCameraReady = false);
      c?.dispose();
    } else if (lifecycle == AppLifecycleState.resumed &&
        _cameraController == null) {
      _requestPermissionAndInitCamera();
    }
  }

  Future<void> _requestPermissionAndInitCamera() async {
    if (mounted) setState(() => _permissionState = 'checking');
    final PermissionStatus status;
    try {
      status = await Permission.camera.request();
    } on MissingPluginException {
      if (mounted) setState(() => _permissionState = 'noCamera');
      return;
    }
    if (!mounted) return;
    if (status.isPermanentlyDenied || status.isRestricted) {
      setState(() => _permissionState = 'permanentlyDenied');
      return;
    }
    if (!status.isGranted && !status.isLimited) {
      setState(() => _permissionState = 'denied');
      return;
    }
    try {
      final cameras = await availableCameras();
      if (cameras.isEmpty) {
        if (mounted) setState(() => _permissionState = 'noCamera');
        return;
      }
      final back = cameras.firstWhere(
        (c) => c.lensDirection == CameraLensDirection.back,
        orElse: () => cameras.first,
      );
      final controller = CameraController(
        back,
        ResolutionPreset.medium,
        enableAudio: false,
      );
      await controller.initialize();
      try {
        await controller.setFocusMode(FocusMode.auto);
      } catch (_) {}
      if (!mounted) {
        controller.dispose();
        return;
      }
      setState(() {
        _cameraController = controller;
        _isCameraReady = true;
        _permissionState = 'granted';
      });
    } on MissingPluginException {
      if (mounted) setState(() => _permissionState = 'noCamera');
    } on CameraException {
      if (mounted) setState(() => _permissionState = 'error');
    }
  }

  Future<void> _handleTapToFocus(
    TapUpDetails details,
    BoxConstraints constraints,
  ) async {
    final controller = _cameraController;
    if (controller == null || !controller.value.isInitialized) return;

    final x = (details.localPosition.dx / constraints.maxWidth).clamp(0.0, 1.0);
    final y = (details.localPosition.dy / constraints.maxHeight).clamp(0.0, 1.0);

    setState(() {
      _focusPointOffset = details.localPosition;
      _showFocusRing = true;
    });

    try {
      await controller.setFocusPoint(Offset(x, y));
      await controller.setFocusMode(FocusMode.auto);
    } catch (_) {}

    try {
      await controller.setExposurePoint(Offset(x, y));
      await controller.setExposureMode(ExposureMode.auto);
    } catch (_) {}

    await Future.delayed(const Duration(milliseconds: 1200));
    if (mounted) {
      setState(() => _showFocusRing = false);
    }
  }

  double? _parseManualOdoKm() {
    final cleaned = _odoController.text
        .trim()
        .replaceAll(' ', '')
        .replaceAll('.', '')
        .replaceAll(',', '');
    if (cleaned.isEmpty) return null;
    final val = double.tryParse(cleaned);
    return (val != null && val > 0) ? val : null;
  }

  Future<void> _runBackgroundTaploOcr(String filePath) async {
    if (!_isTaploStep || !mounted) return;
    final state = context.read<AppState>();
    final plate = (widget.vehiclePlate ?? '').trim().isNotEmpty
        ? widget.vehiclePlate!.trim()
        : state.selectedPlate.trim();
    if (plate.isEmpty) return;

    setState(() => _isScanningOdo = true);
    try {
      final bytes = await File(filePath).readAsBytes();
      final res = await AdminService.ocrTaploPhoto(
        plateNumber: plate,
        photoBytes: bytes,
        filename: 'taplo_${_normalizedType}_${DateTime.now().millisecondsSinceEpoch}.jpg',
        contextLabel: _normalizedType == 'pump_slip_before'
            ? 'B1. Vào nhà máy'
            : 'B3. Đến công trình',
      );
      if (!mounted || _capturedPath != filePath) return;
      if (res['success'] == true && res['readable'] == true) {
        final rawOdo = res['odo_km'];
        final parsed = rawOdo is num
            ? rawOdo.toDouble()
            : double.tryParse('${rawOdo ?? ''}');
        if (parsed != null &&
            parsed > 0 &&
            (!_userEditedOdo || _odoController.text.trim().isEmpty)) {
          _odoController.text = parsed.round().toString();
        }
      }
    } catch (_) {
    } finally {
      if (mounted) setState(() => _isScanningOdo = false);
    }
  }

  Future<void> _takePicture() async {
    final controller = _cameraController;
    if (controller == null ||
        !controller.value.isInitialized ||
        _isCapturing) {
      return;
    }
    setState(() => _isCapturing = true);
    try {
      try {
        await controller.setFlashMode(
          _flashOn ? FlashMode.torch : FlashMode.off,
        );
      } catch (_) {
        try {
          await controller.setFlashMode(
            _flashOn ? FlashMode.always : FlashMode.off,
          );
        } catch (_) {}
      }
      try {
        await controller.setFocusMode(FocusMode.auto);
      } catch (_) {}
      final file = await controller.takePicture();
      if (!mounted) return;
      setState(() {
        _capturedPath = file.path;
        _userEditedOdo = false;
      });
      _captureGpsFix();
      if (_isTaploStep) {
        _runBackgroundTaploOcr(file.path);
      }
    } on CameraException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: Colors.red.shade700,
            content: Text("Chụp ảnh thất bại: ${e.description ?? e.code}"),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isCapturing = false);
    }
  }

  Future<void> _confirmSubmit() async {
    final path = _capturedPath;
    if (path == null || _isSubmitting) return;

    if (_isTaploStep) {
      final odoVal = _parseManualOdoKm();
      if (odoVal == null || odoVal <= 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: Colors.orange.shade800,
            content: const Text('Vui lòng nhập số Taplo trước khi gửi!'),
          ),
        );
        return;
      }
    }

    if (_normalizedType == 'weigh_slip') {
      final tonnageVal = double.tryParse(
        _tonnageController.text.trim().replaceAll(',', '.'),
      );
      if (tonnageVal == null || tonnageVal <= 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: Colors.orange.shade800,
            content: const Text('Vui lòng nhập khối lượng cân (Tấn) trước khi gửi!'),
          ),
        );
        return;
      }
    }

    if (_normalizedType == 'breakdown' &&
        _noteController.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.orange.shade800,
          content: const Text("Vui lòng nhập mô tả tình trạng hỏng xe!"),
        ),
      );
      return;
    }

    final gps = _gpsFix;
    if (gps == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.orange.shade800,
          content: Text(
            _isLocating
                ? "Đang lấy tọa độ GPS, vui lòng chờ vài giây..."
                : "Ảnh chưa có tọa độ GPS. Bấm \"Lấy lại GPS\" rồi gửi lại.",
          ),
        ),
      );
      return;
    }

    final state = context.read<AppState>();
    final int? targetOrderId = widget.orderId ?? state.currentTrip?.orderId;
    if (targetOrderId == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.red.shade700,
          content: const Text(
            "Không tìm thấy đơn hàng. Vui lòng làm mới lịch trình.",
          ),
        ),
      );
      return;
    }

    if (_isWithinRadius == false) {
      final proceed = await showDialog<bool>(
        context: context,
        builder: (ctx) => Theme(
          data: DriverMobileTheme.apply(Theme.of(ctx)),
          child: AlertDialog(
            backgroundColor: DriverColors.card,
            surfaceTintColor: DriverColors.card,
            insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 24),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(DriverRadius.card)),
            title: Row(
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: DriverColors.warningBg,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  alignment: Alignment.center,
                  child: const Icon(Icons.warning_amber_rounded, color: DriverColors.warning, size: 22),
                ),
                const SizedBox(width: 10),
                const Expanded(
                  child: Text(
                    "Thông báo vị trí chụp",
                    style: TextStyle(fontSize: 17.5, fontWeight: FontWeight.w800, color: DriverColors.navy),
                  ),
                ),
              ],
            ),
            content: Text(
              "Vị trí GPS hiện tại đang vượt quá bán kính cho phép của đơn hàng:\n\n" +
                  (_radiusSummary ?? "") +
                  "\n\nHệ thống vẫn lưu ảnh để bạn tiếp tục các bước tiếp theo (kèm thông báo cảnh báo vị trí cho Điều phối).",
              style: const TextStyle(fontSize: 14.5, color: DriverColors.textSecondary, height: 1.4),
            ),
            actionsPadding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            actions: [
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: DriverColors.navy,
                        side: const BorderSide(color: DriverColors.border, width: 1.5),
                        minimumSize: const Size(0, 48),
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(DriverRadius.button)),
                      ),
                      onPressed: () => Navigator.of(ctx).pop(false),
                      child: const Text("Kiểm tra lại", style: TextStyle(fontWeight: FontWeight.w700)),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 2,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: DriverColors.orange,
                        foregroundColor: DriverColors.textPrimary,
                        minimumSize: const Size(0, 48),
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                        elevation: 0,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(DriverRadius.button)),
                      ),
                      onPressed: () => Navigator.of(ctx).pop(true),
                      child: const Text("Tiếp tục gửi", style: TextStyle(fontWeight: FontWeight.w800)),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
      if (proceed != true) return;
    }

    setState(() => _isSubmitting = true);
    final now = DateTime.now();
    final bool isDeliveryStep = OfflineDeliveryQueueService.isDeliveryStep(
      _normalizedType,
    );

    Map<String, dynamic>? updatedOrder;
    bool savedOfflineQueued = false;
    try {
      final tonnageVal = double.tryParse(
        _tonnageController.text.trim().replaceAll(',', '.'),
      );
      final odoVal = _isTaploStep ? _parseManualOdoKm() : null;

      if (isDeliveryStep) {
        final submitRes = await state.submitDeliveryStepPhoto(
          orderId: targetOrderId,
          orderCode:
              (widget.orderCode ?? state.currentTrip?.orderCode ?? '').trim(),
          vehiclePlate:
              (widget.vehiclePlate ?? state.selectedPlate).trim(),
          photoType: _normalizedType,
          sourcePhotoPath: path,
          orderData: _resolvedOrder ?? widget.orderData ?? state.activeOrder,
          note: _noteController.text.trim(),
          tonnage: tonnageVal,
          slipCode: _codeController.text.trim(),
          odoKm: odoVal,
          location: _locationController.text.trim(),
          gpsLat: gps.lat,
          gpsLng: gps.lng,
          gpsAccuracy: gps.accuracy,
          gpsCapturedAt: gps.capturedAt.toIso8601String(),
        );
        if (submitRes.permanentError != null) {
          if (mounted) {
            setState(() => _isSubmitting = false);
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                backgroundColor: Colors.red.shade700,
                content: Text(submitRes.permanentError!),
              ),
            );
          }
          return;
        }
        if (submitRes.queuedOffline) {
          savedOfflineQueued = true;
          final baseOrder =
              state.activeOrder ??
              _resolvedOrder ??
              widget.orderData ??
              <String, dynamic>{'id': targetOrderId};
          updatedOrder = {
            ...state.applyOfflineOverlayToOrder(baseOrder),
            '_offlineQueued': true,
            'local_path': submitRes.queuedItem?.localPhotoPath ?? path,
          };
        } else {
          updatedOrder = submitRes.serverOrder;
        }
      } else {
        final bytes = await File(path).readAsBytes();
        final b64 = "data:image/jpeg;base64,${base64Encode(bytes)}";
        final res = await AdminService.submitOrderAttachment(
          orderId: targetOrderId,
          photoType: _normalizedType,
          photoBase64: b64,
          note: _noteController.text.trim(),
          tonnage: tonnageVal,
          slipCode: _codeController.text.trim(),
          odoKm: odoVal,
          location: _locationController.text.trim(),
          gpsLat: gps.lat,
          gpsLng: gps.lng,
          gpsAccuracy: gps.accuracy,
          gpsCapturedAt: gps.capturedAt.toIso8601String(),
          repairStatus: _normalizedType == 'repair' ? _repairStatus : null,
        );
        if (res == null || res.containsKey('_error')) {
          if (mounted) {
            setState(() => _isSubmitting = false);
            final errorMsg = res != null && res.containsKey('_error')
                ? res['_error'].toString()
                : "Không thể tải ảnh lên máy chủ. Vui lòng thử lại.";
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                backgroundColor: Colors.red.shade700,
                content: Text(errorMsg),
              ),
            );
          }
          return;
        }
        updatedOrder = res;
      }

      if (!savedOfflineQueued && updatedOrder != null) {
        final String photoUrlKey = _normalizedType == 'arrival_photo'
            ? 'arrival_photo_url'
            : '${_normalizedType}_photo_url';
        final remoteUrl = updatedOrder[photoUrlKey]?.toString() ?? path;

        if (_normalizedType == 'weigh_slip') {
          final serverTon = updatedOrder['weigh_slip_tonnage'];
          final double? resolvedTonnage = tonnageVal ??
              (serverTon is num
                  ? serverTon.toDouble()
                  : double.tryParse('${serverTon ?? ''}'));
          state.recordWeighSlip(
            photoUrl: remoteUrl,
            tonnage: resolvedTonnage,
            weighTime: now,
          );
        } else if (_normalizedType == 'delivery_slip') {
          state.recordDeliverySlip(photoUrl: remoteUrl);
        } else if (_normalizedType == 'arrival_photo') {
          final serverOdo = updatedOrder['arrival_photo_odo_km'];
          final double? resolvedOdo = odoVal ??
              (serverOdo is num
                  ? serverOdo.toDouble()
                  : double.tryParse('${serverOdo ?? ''}'));
          state.recordArrivalPhoto(photoUrl: remoteUrl, odoKm: resolvedOdo);
        } else if (_normalizedType == 'pump_slip_before') {
          final serverOdo = updatedOrder['pump_slip_before_odo_km'];
          final double? resolvedOdo = odoVal ??
              (serverOdo is num
                  ? serverOdo.toDouble()
                  : double.tryParse('${serverOdo ?? ''}'));
          state.recordPumpBeforePhoto(photoUrl: remoteUrl, odoKm: resolvedOdo);
        } else if (_normalizedType == 'breakdown') {
          if (state.currentTrip != null) {
            state.currentTrip!.hasBreakdown = true;
            state.currentTrip!.breakdownReason = _noteController.text.trim();
            state.currentTrip!.breakdownPhotoUrl = remoteUrl;
          }
        }
      }
    } catch (_) {
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }

    if (!mounted) return;
    Navigator.of(context).pop(updatedOrder ?? {'local_path': path});

    if (savedOfflineQueued) {
      final stepName = OfflineDeliveryQueueService.stepLabel(_normalizedType);
      final radiusNote = _isWithinRadius == false
          ? " Lưu ý: ${_radiusSummary ?? 'vị trí chụp vượt quá bán kính cho phép'}."
          : "";
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: DriverColors.warning,
          duration: const Duration(seconds: 5),
          content: Text(
            "Đã lưu ảnh $stepName ngoại tuyến. Sẽ tự gửi khi có mạng.$radiusNote",
          ),
        ),
      );
      return;
    }

    String successMsg;
    switch (_normalizedType) {
      case 'pump_slip_before':
        successMsg =
            "Đã hoàn thành B1. Vào nhà máy (Taplo) cho đơn ${widget.orderCode ?? ''}!";
        break;
      case 'weigh_slip':
        successMsg =
            "Đã hoàn thành B2. Ra nhà máy (Phiếu cân) cho đơn ${widget.orderCode ?? ''}!";
        break;
      case 'arrival_photo':
        successMsg =
            "Đã hoàn thành B3. Đến công trình (Taplo) cho đơn ${widget.orderCode ?? ''}!";
        break;
      case 'delivery_slip':
        successMsg =
            "Đã hoàn thành B4. Giao hàng xong (Biên bản giao hàng) — Đơn ${widget.orderCode ?? ''} đã chuyển sang trạng thái Hoàn thành!";
        break;
      case 'breakdown':
        successMsg =
            "Đã gửi ảnh Báo Hỏng Xe lên Điều phối & bộ phận Kỹ thuật!";
        break;
      case 'repair':
        successMsg =
            "Đã cập nhật ảnh tình trạng sửa chữa xe cho đơn ${widget.orderCode ?? ''}!";
        break;
      default:
        successMsg = "Đã lưu hình chụp thành công!";
    }
    final serverGeoWarning =
        (updatedOrder?['geo_warning'] ?? '').toString().trim();
    final hasRadiusWarning =
        serverGeoWarning.isNotEmpty || _isWithinRadius == false;
    final finalMsg = hasRadiusWarning
        ? "$successMsg Lưu ý: ${serverGeoWarning.isNotEmpty ? serverGeoWarning : (_radiusSummary ?? 'vị trí chụp vượt quá bán kính cho phép')}."
        : successMsg;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        backgroundColor:
            hasRadiusWarning ? Colors.orange.shade800 : Colors.green.shade700,
        duration: Duration(seconds: hasRadiusWarning ? 5 : 3),
        content: Text(finalMsg),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Theme(
      data: DriverMobileTheme.apply(Theme.of(context)),
      child: Scaffold(
        backgroundColor: DriverColors.cameraBg,
        body: Column(
          children: [
            DriverSubScreenHeader(
              eyebrow: _stepEyebrow,
              title: _screenTitle,
              onBack: () => Navigator.of(context).pop(),
            ),
            Expanded(
              child: CenterLoadingOverlay(
                isLoading: _isSubmitting,
                message: OfflineDeliveryQueueService.isDeliveryStep(
                  _normalizedType,
                )
                    ? 'Đang lưu & gửi ảnh chứng từ...'
                    : 'Đang lưu ảnh chứng từ lên máy chủ...',
                child: _buildBody(),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBody() {
    switch (_permissionState) {
      case 'checking':
        return const CenterLoadingBox(message: 'Đang kiểm tra quyền Camera...');
      case 'denied':
      case 'permanentlyDenied':
        return _buildPermissionDenied();
      case 'noCamera':
        return const Center(
          child: Text(
            "Thiết bị không có camera",
            style: TextStyle(color: Colors.white),
          ),
        );
      case 'error':
        return _buildErrorRetry();
      default:
        return _buildCameraPreview();
    }
  }

  Widget _buildPermissionDenied() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.no_photography, color: Colors.white54, size: 56),
            const SizedBox(height: 14),
            Text(
              _permissionState == 'permanentlyDenied'
                  ? "Quyền camera bị từ chối vĩnh viễn. Vui lòng cấp quyền trong Cài đặt."
                  : "Cần cấp quyền camera để chụp phiếu. Vui lòng thử lại.",
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white70, fontSize: 14),
            ),
            const SizedBox(height: 16),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.blue.shade800,
                minimumSize: const Size(120, 36),
              ),
              onPressed: () {
                if (_permissionState == 'permanentlyDenied') {
                  openAppSettings();
                } else {
                  _requestPermissionAndInitCamera();
                }
              },
              child: Text(
                _permissionState == 'permanentlyDenied'
                    ? "Mở Cài đặt"
                    : "Thử lại",
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildErrorRetry() {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.error_outline, color: Colors.white54, size: 56),
          const SizedBox(height: 14),
          const Text(
            "Không khởi tạo được camera",
            style: TextStyle(color: Colors.white70),
          ),
          const SizedBox(height: 16),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.blue.shade800,
              minimumSize: const Size(120, 36),
            ),
            onPressed: _requestPermissionAndInitCamera,
            child: const Text(
              "Thử lại",
              style: TextStyle(
                color: Colors.white,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildExtraMetadataFields() {
    return Container(
      color: const Color(0xFF0F172A),
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_normalizedType == 'weigh_slip') ...[
            Row(
              children: [
                Expanded(
                  child: _buildDarkTextField(
                    controller: _tonnageController,
                    label: "Khối lượng cân (Tấn) *",
                    hint: "VD: 32.5",
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _buildDarkTextField(
                    controller: _codeController,
                    label: "Mã phiếu cân (nếu có)",
                    hint: "VD: PC-0082",
                  ),
                ),
              ],
            ),
          ] else if (_normalizedType == 'pump_slip_before' ||
              _normalizedType == 'arrival_photo') ...[
            _buildDarkTextField(
              controller: _odoController,
              label: "Nhập nhanh số Taplo *",
              hint: "VD: 125480",
              keyboardType: TextInputType.number,
              onChanged: (_) => _userEditedOdo = true,
              suffixIcon: _isScanningOdo
                  ? const Center(
                      widthFactor: 1,
                      heightFactor: 1,
                      child: SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.8,
                          color: Colors.white70,
                        ),
                      ),
                    )
                  : null,
            ),
          ] else if (_normalizedType == 'delivery_slip') ...[
            // Không yêu cầu nhập ghi chú tùy chọn
          ] else if (_normalizedType == 'breakdown') ...[
            _buildDarkTextField(
              controller: _noteController,
              label: "Mô tả tình trạng hỏng xe (*)",
              hint: "VD: Nổ lốp sau bên phụ / Lỗi hệ thống bơm...",
            ),
            const SizedBox(height: 8),
            _buildDarkTextField(
              controller: _locationController,
              label: "Vị trí gặp sự cố",
              hint: "VD: Km18 Cao tốc Long Thành / Quốc lộ 51...",
            ),
          ] else if (_normalizedType == 'repair') ...[
            Row(
              children: [
                const Text(
                  "Kết quả xử lý:",
                  style: TextStyle(
                    color: Colors.white70,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 10),
                ChoiceChip(
                  label: const Text("Đã khắc phục xong"),
                  selected: _repairStatus == 'fixed',
                  selectedColor: Colors.green.shade700,
                  backgroundColor: Colors.white10,
                  labelStyle: TextStyle(
                    color: _repairStatus == 'fixed'
                        ? Colors.white
                        : Colors.white70,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                  onSelected: (_) => setState(() => _repairStatus = 'fixed'),
                ),
                const SizedBox(width: 8),
                ChoiceChip(
                  label: const Text("Đang sửa chữa"),
                  selected: _repairStatus == 'repairing',
                  selectedColor: Colors.orange.shade800,
                  backgroundColor: Colors.white10,
                  labelStyle: TextStyle(
                    color: _repairStatus == 'repairing'
                        ? Colors.white
                        : Colors.white70,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                  onSelected: (_) =>
                      setState(() => _repairStatus = 'repairing'),
                ),
              ],
            ),
            const SizedBox(height: 6),
            _buildDarkTextField(
              controller: _noteController,
              label: "Ghi chú tình trạng sửa chữa Kỹ thuật",
              hint: "VD: Đã thay tuy-ô thủy lực, xe tiếp tục hành trình...",
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildDarkTextField({
    required TextEditingController controller,
    required String label,
    required String hint,
    TextInputType keyboardType = TextInputType.text,
    ValueChanged<String>? onChanged,
    Widget? suffixIcon,
  }) {
    return SizedBox(
      height: 42,
      child: TextField(
        controller: controller,
        keyboardType: keyboardType,
        onChanged: onChanged,
        style: const TextStyle(color: Colors.white, fontSize: 12.5),
        decoration: InputDecoration(
          isDense: true,
          labelText: label,
          hintText: hint,
          suffixIcon: suffixIcon,
          suffixIconConstraints: const BoxConstraints(
            minWidth: 32,
            minHeight: 32,
            maxWidth: 32,
            maxHeight: 32,
          ),
          labelStyle: const TextStyle(color: Colors.white70, fontSize: 11.5),
          hintStyle: const TextStyle(color: Colors.white38, fontSize: 11.5),
          filled: true,
          fillColor: Colors.white10,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: 10,
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(4),
            borderSide: const BorderSide(color: Colors.white24),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(4),
            borderSide: const BorderSide(color: Colors.blueAccent),
          ),
        ),
      ),
    );
  }

  Widget _buildGpsStatusBar() {
    final fix = _gpsFix;
    final err = _gpsError;
    Color bg;
    Widget content;
    if (fix != null) {
      if (_isWithinRadius == true) {
        bg = const Color(0xFF14532D); // Xanh lá đậm (trong bán kính hợp lệ)
      } else if (_isWithinRadius == false) {
        bg = const Color(0xFF9A3412); // Cam đỏ đậm (vượt bán kính)
      } else {
        bg = const Color(0xFF14532D);
      }
      content = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  "GPS: ${fix.display}",
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              InkWell(
                onTap: _captureGpsFix,
                child: const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 4),
                  child: Text(
                    "Lấy lại GPS",
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      decoration: TextDecoration.underline,
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (_radiusSummary != null)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Row(
                children: [
                  Icon(
                    _isWithinRadius == true
                        ? Icons.check_circle
                        : Icons.warning_amber_rounded,
                    color: _isWithinRadius == true
                        ? Colors.greenAccent
                        : Colors.amberAccent,
                    size: 13,
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      _radiusSummary!,
                      style: TextStyle(
                        color: _isWithinRadius == true
                            ? Colors.greenAccent.shade100
                            : Colors.amberAccent.shade100,
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      );
    } else if (_isLocating) {
      bg = const Color(0xFF1E3A8A);
      content = const Row(
        children: [
          Icon(Icons.my_location, color: Colors.white70, size: 14),
          SizedBox(width: 8),
          Text(
            "Đang lấy tọa độ GPS...",
            style: TextStyle(color: Colors.white, fontSize: 12),
          ),
        ],
      );
    } else {
      bg = const Color(0xFF7F1D1D);
      content = Row(
        children: [
          Expanded(
            child: Text(
              err?.message ?? "Chưa có tọa độ GPS.",
              style: const TextStyle(color: Colors.white, fontSize: 12),
            ),
          ),
          if (err != null &&
              (err.needsAppSettings || err.needsLocationSettings))
            TextButton(
              onPressed: () => GpsService.openSettingsFor(err),
              child: const Text(
                "Mở Cài đặt",
                style: TextStyle(color: Colors.white, fontSize: 12),
              ),
            ),
          TextButton(
            onPressed: _captureGpsFix,
            child: const Text(
              "Lấy lại GPS",
              style: TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      );
    }
    return Container(
      width: double.infinity,
      color: bg,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      child: Row(
        children: [
          const Icon(Icons.location_on, color: Colors.white, size: 16),
          const SizedBox(width: 6),
          Expanded(child: content),
        ],
      ),
    );
  }

  Widget _buildCameraInfoCard() {
    final fix = _gpsFix;
    final err = _gpsError;
    final pickupName =
        (_resolvedOrder?['pickup_location_name'] ??
                _resolvedOrder?['pickup_address'] ??
                '')
            .toString()
            .trim();
    final deliveryName =
        (_resolvedOrder?['delivery_address'] ??
                _resolvedOrder?['destination_name'] ??
                '')
            .toString()
            .trim();
    final String zoneHint = _normalizedType == 'pump_slip_before' ||
            _normalizedType == 'weigh_slip'
        ? (pickupName.isNotEmpty ? 'Đang ở vùng $pickupName' : 'Đã ghi nhận tọa độ GPS')
        : (deliveryName.isNotEmpty
            ? 'Đang ở vùng $deliveryName'
            : 'Đã ghi nhận tọa độ GPS');

    String gpsLine;
    Color gpsIconColor;
    if (fix != null) {
      gpsLine = _radiusSummary ?? zoneHint;
      gpsIconColor = _isWithinRadius == false
          ? DriverColors.orange
          : const Color(0xFF22C55E);
    } else if (_isLocating) {
      gpsLine = 'Đang lấy tọa độ GPS thiết bị...';
      gpsIconColor = DriverColors.orange;
    } else {
      gpsLine = err?.message ?? 'Chưa có tọa độ GPS — bấm Lấy lại';
      gpsIconColor = const Color(0xFFF87171);
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      decoration: BoxDecoration(
        color: DriverColors.cameraSurface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: DriverColors.cameraBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          const Row(
            children: [
              Icon(
                Icons.access_time_rounded,
                size: 16,
                color: DriverColors.orange,
              ),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Giờ chụp, tọa độ tự ghi vào ảnh',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Icon(Icons.location_on_outlined, size: 16, color: gpsIconColor),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  gpsLine,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: DriverColors.navyMutedText,
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              if (fix == null && !_isLocating) ...[
                const SizedBox(width: 6),
                InkWell(
                  onTap: _captureGpsFix,
                  child: const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    child: Text(
                      'Lấy lại',
                      style: TextStyle(
                        color: DriverColors.orange,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w800,
                        decoration: TextDecoration.underline,
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildCameraPreview() {
    final controller = _cameraController;
    final captured = _capturedPath;
    if (captured == null) {
      // Bố cục màn chụp trực tiếp chuẩn 100% ảnh 02_chup_phieu_can.png
      return Column(
        children: [
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 10),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(18),
                    child: (controller != null && _isCameraReady)
                        ? LayoutBuilder(
                            builder: (context, constraints) {
                              return GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTapUp: (details) => _handleTapToFocus(details, constraints),
                                child: Stack(
                                  fit: StackFit.expand,
                                  children: [
                                    FittedBox(
                                      fit: BoxFit.cover,
                                      child: SizedBox(
                                        width: controller.value.previewSize?.height ?? 720,
                                        height: controller.value.previewSize?.width ?? 1280,
                                        child: CameraPreview(controller),
                                      ),
                                    ),
                                    if (_showFocusRing && _focusPointOffset != null)
                                      Positioned(
                                        left: _focusPointOffset!.dx - 32,
                                        top: _focusPointOffset!.dy - 32,
                                        child: IgnorePointer(
                                          child: Container(
                                            width: 64,
                                            height: 64,
                                            decoration: BoxDecoration(
                                              shape: BoxShape.circle,
                                              border: Border.all(
                                                color: DriverColors.orange,
                                                width: 2.2,
                                              ),
                                              boxShadow: const [
                                                BoxShadow(
                                                  color: Colors.black38,
                                                  blurRadius: 4,
                                                  spreadRadius: 1,
                                                ),
                                              ],
                                            ),
                                            child: const Center(
                                              child: DecoratedBox(
                                                decoration: BoxDecoration(
                                                  shape: BoxShape.circle,
                                                  color: DriverColors.orange,
                                                ),
                                                child: SizedBox(
                                                  width: 8,
                                                  height: 8,
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              );
                            },
                          )
                        : Container(
                            color: DriverColors.cameraSurface,
                            alignment: Alignment.center,
                            child: const CenterLoadingBox(
                              message: 'Đang khởi động camera...',
                            ),
                          ),
                  ),
                  const DriverCameraFrameOverlay(
                    frameColor: DriverColors.orange,
                    borderRadius: 18,
                  ),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18),
            child: Text(
              _shortFramePrompt,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
          const SizedBox(height: 10),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18),
            child: _buildCameraInfoCard(),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 16, 24, 18),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  // Nút bật/tắt đèn Flash tròn tối chuẩn ảnh 02
                  Material(
                    color: DriverColors.cameraSurface,
                    shape: const CircleBorder(
                      side: BorderSide(color: DriverColors.cameraBorder),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: () {
                        setState(() => _flashOn = !_flashOn);
                        final c = _cameraController;
                        if (c != null && c.value.isInitialized) {
                          () async {
                            try {
                              await c.setFlashMode(_flashOn ? FlashMode.torch : FlashMode.off);
                            } catch (_) {
                              try {
                                await c.setFlashMode(_flashOn ? FlashMode.always : FlashMode.off);
                              } catch (_) {}
                            }
                          }();
                        }
                      },
                      child: SizedBox(
                        width: 54,
                        height: 54,
                        child: Icon(
                          _flashOn
                              ? Icons.bolt_rounded
                              : Icons.flash_off_rounded,
                          color: _flashOn ? DriverColors.orange : Colors.white70,
                          size: 28,
                        ),
                      ),
                    ),
                  ),
                  // Nút chụp tròn lớn trắng viền cam chuẩn ảnh 02
                  GestureDetector(
                    key: const ValueKey('slip_camera_shutter_btn'),
                    onTap: _isCapturing ? null : _takePicture,
                    child: Container(
                      width: 74,
                      height: 74,
                      padding: const EdgeInsets.all(5),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: DriverColors.orange,
                          width: 4,
                        ),
                      ),
                      child: Container(
                        decoration: const BoxDecoration(
                          shape: BoxShape.circle,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(
                    width: 64,
                    child: Text(
                      'Chụp\ntrực tiếp',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: DriverColors.navyMutedText,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        height: 1.25,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    }

    // Chế độ xem lại ảnh vừa chụp & xác nhận gửi
    return Column(
      children: [
        Expanded(
          child: Container(
            width: double.infinity,
            color: DriverColors.cameraBg,
            padding: const EdgeInsets.all(12),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: Image.file(File(captured), fit: BoxFit.contain),
            ),
          ),
        ),
        _buildGpsStatusBar(),
        _buildExtraMetadataFields(),
        Container(
          color: DriverColors.cameraBg,
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
          child: SafeArea(
            top: false,
            child: Row(
              children: [
                Expanded(
                  flex: 1,
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white,
                      backgroundColor: DriverColors.cameraSurface,
                      side: const BorderSide(color: DriverColors.cameraBorder),
                      minimumSize: const Size(0, 48),
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(
                          DriverRadius.button,
                        ),
                      ),
                    ),
                    onPressed: _isSubmitting
                        ? null
                        : () => setState(() {
                            _capturedPath = null;
                            _gpsFix = null;
                            _gpsError = null;
                            _isScanningOdo = false;
                            _userEditedOdo = false;
                            _odoController.clear();
                          }),
                    icon: const Icon(Icons.refresh_rounded, size: 18),
                    label: const FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        'Chụp lại',
                        maxLines: 1,
                        softWrap: false,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 1,
                  child: ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: DriverColors.orange,
                      foregroundColor: DriverColors.textPrimary,
                      elevation: 0,
                      minimumSize: const Size(0, 48),
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(
                          DriverRadius.button,
                        ),
                      ),
                    ),
                    onPressed: _isSubmitting ? null : _confirmSubmit,
                    icon: const Icon(Icons.check_rounded, size: 18),
                    label: const FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        'Xác nhận gửi',
                        maxLines: 1,
                        softWrap: false,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
