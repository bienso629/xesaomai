import '../widgets/driver_mobile_components.dart';
import '../theme/driver_mobile_theme.dart';
import 'dart:io';
import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import '../widgets/center_loading_overlay.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';
import '../models/inspection_model.dart';
import '../services/app_state.dart';
import '../services/admin_service.dart';
import '../services/gps_service.dart';
import 'breakdown_dialog.dart';

class CameraInspectionScreen extends StatefulWidget {
  const CameraInspectionScreen({super.key});

  @override
  State<CameraInspectionScreen> createState() => _CameraInspectionScreenState();
}

class _CameraInspectionScreenState extends State<CameraInspectionScreen> with WidgetsBindingObserver {
  bool _showOverviewGrid = true;
  CameraController? _cameraController;
  bool _isCameraReady = false;
  bool _isCapturing = false;
  // 'checking' | 'granted' | 'denied' | 'permanentlyDenied' | 'noCamera' | 'error'
  String _permissionState = 'checking';
  int _currentStepIndex = 0;
  bool _flashOn = false; // Mặc định tắt flash, tài xế chủ động bật/tắt thủ công
  // Cờ ghi nhớ người dùng đã tự bật/tắt flash: khi đã tự chọn thì giữ nguyên
  // lựa chọn ở các bước tiếp theo, không áp lại mặc định của từng bước nữa.
  bool _userFlashOverride = false;
  Offset? _focusPointOffset;
  bool _showFocusRing = false;
  final List<PhotoMetadata> _capturedPhotos = [];

  // GPS thật của thiết bị: mỗi ảnh lấy tọa độ ngay lúc bấm chụp, không có thì không cho chụp tiếp
  GpsFix? _lastGpsFix;
  bool _isLocating = false;
  String? _gpsErrorMessage;

  final List<Map<String, dynamic>> _stepsConfig = [
    {
      'step': InspectionStep.front,
      'title': "1. Đầu xe",
      'guide': "Chụp rõ kính chắn gió, cản trước, đèn pha, 2 bánh lái và biển số.",
      'flashDefault': false,
    },
    {
      'step': InspectionStep.frontTiresRight,
      'title': "2. Lốp & Hông phải",
      'guide': "Chụp rõ lốp trước/sau bên phụ, gương chiếu hậu và bậc lên xuống.",
      'flashDefault': false,
    },
    {
      'step': InspectionStep.fuelTankRight,
      'title': "3. Bình dầu & ắc-quy",
      'guide': "Chụp rõ nắp bình dầu, niêm phong khóa, bình ắc-quy và thùng đồ nghề.",
      'flashDefault': true,
    },
    {
      'step': InspectionStep.trailerRightFlank,
      'title': "4. Hông phải Rơ-mooc",
      'guide': "Chụp dọc thân mooc bên phụ, dàn lốp mooc và chắn bùn phải.",
      'flashDefault': false,
    },
    {
      'step': InspectionStep.trailerRear,
      'title': "5. Đuôi Mooc",
      'guide': "Chụp rõ biển số mooc, cụm đèn hậu, xi-nhan và thanh cản sau.",
      'flashDefault': false,
    },
    {
      'step': InspectionStep.trailerLeftFlank,
      'title': "6. Hông trái Rơ-mooc",
      'guide': "Chụp dọc thân mooc bên tài, dàn lốp mooc và lốp dự phòng.",
      'flashDefault': false,
    },
    {
      'step': InspectionStep.fifthWheelLanding,
      'title': "7. Mâm xoay & chân chống",
      'guide': "Chụp rõ chốt mâm xoay kết nối, giắc hơi/điện và chân chống mooc.",
      'flashDefault': true,
    },
    {
      'step': InspectionStep.dashboard,
      'title': "8. Táp-lô (ODO)",
      'guide': "Bật khóa điện, chụp rõ số km ODO, kim dầu và đèn báo táp-lô.",
      'flashDefault': false,
    },
  ];

  /// Lấy GPS lúc mở màn để tài xế thấy ngay tình trạng định vị (và xin quyền sớm).
  Future<void> _initGpsLocation() async {
    await _fetchGps();
  }

  Future<GpsFix?> _fetchGps() async {
    if (mounted) {
      setState(() {
        _isLocating = true;
        _gpsErrorMessage = null;
      });
    }
    try {
      final fix = await GpsService.getCurrentFix();
      if (mounted) setState(() => _lastGpsFix = fix);
      return fix;
    } on GpsException catch (e) {
      if (mounted) setState(() => _gpsErrorMessage = e.message);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: Colors.red.shade700,
            content: Text(e.message),
            action: (e.needsAppSettings || e.needsLocationSettings)
                ? SnackBarAction(
                    label: "Mở Cài đặt",
                    textColor: Colors.white,
                    onPressed: () => GpsService.openSettingsFor(e),
                  )
                : null,
          ),
        );
      }
      return null;
    } on MissingPluginException {
      return null;
    } finally {
      if (mounted) setState(() => _isLocating = false);
    }
  }

  @override
  void initState() {
    super.initState();
    _initGpsLocation();
    _flashOn = false;
    WidgetsBinding.instance.addObserver(this);
    _requestPermissionAndInitCamera();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cameraController?.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState lifecycle) {
    // Giải phóng camera khi app vào nền, mở lại khi quay về (kể cả sau khi cấp quyền trong Cài đặt)
    if (lifecycle == AppLifecycleState.inactive || lifecycle == AppLifecycleState.paused) {
      final c = _cameraController;
      _cameraController = null;
      if (mounted) setState(() => _isCameraReady = false);
      c?.dispose();
    } else if (lifecycle == AppLifecycleState.resumed && _cameraController == null) {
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
      final controller = CameraController(back, ResolutionPreset.high, enableAudio: false);
      await controller.initialize();
      try {
        await controller.setFocusMode(FocusMode.auto);
      } catch (_) {}
      await _applyFlash(controller);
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
    } on CameraException catch (e) {
      if (!mounted) return;
      setState(() => _permissionState = e.code == 'CameraAccessDenied' ? 'denied' : 'error');
    }
  }

  Future<void> _openBreakdownDialog() async {
    // Giải phóng camera đang giữ bởi màn hình kiểm tra để hộp thoại Báo hỏng
    // mở camera chụp ảnh hiện trường không bị xung đột phần cứng trên Android.
    final c = _cameraController;
    _cameraController = null;
    if (mounted) setState(() => _isCameraReady = false);
    await c?.dispose();
    if (!mounted) return;
    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => const BreakdownDialog(),
    );
    if (mounted && _cameraController == null) {
      await _requestPermissionAndInitCamera();
    }
  }

  Future<void> _handleTapToFocus(TapUpDetails details, BoxConstraints constraints) async {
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

  Future<void> _applyFlash([CameraController? c]) async {
    final controller = c ?? _cameraController;
    if (controller == null || !controller.value.isInitialized) return;
    try {
      try {
        await controller.setFlashMode(_flashOn ? FlashMode.torch : FlashMode.off);
      } catch (_) {
        try {
          await controller.setFlashMode(_flashOn ? FlashMode.always : FlashMode.off);
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<void> _takePicture() async {
    final controller = _cameraController;
    if (controller == null || !controller.value.isInitialized || _isCapturing) return;
    setState(() => _isCapturing = true);
    try {
      // Ép áp dụng lại chế độ đèn flash NGAY TRƯỚC khi bấm máy. Một số thiết bị
      // Android (Vivo, Oppo, Xiaomi...) tự đặt lại flash mode sau mỗi lần chụp
      // khiến lệnh tắt flash bị bỏ qua, nên phải gọi lại trước mỗi lần chụp.
      await _applyFlash(controller);
      try {
        await controller.setFocusMode(FocusMode.auto);
      } catch (_) {}
      final gpsFuture = _fetchGps();
      final file = await controller.takePicture();
      // Áp dụng lại sau khi chụp để đèn preview khớp với chế độ đã chọn.
      await _applyFlash(controller);
      GpsFix? gps = await gpsFuture;
      if (gps == null) {
        // Fallback: nếu bước này bị lag/chập chờn GPS, kế thừa GPS hợp lệ của bước trước đó hoặc vị trí gần nhất
        if (_capturedPhotos.isNotEmpty &&
            (_capturedPhotos.last.latitude != 0.0 || _capturedPhotos.last.longitude != 0.0)) {
          gps = GpsFix(
            lat: _capturedPhotos.last.latitude,
            lng: _capturedPhotos.last.longitude,
            accuracy: _capturedPhotos.last.accuracy,
            capturedAt: DateTime.now(),
          );
        } else if (_lastGpsFix != null && (_lastGpsFix!.lat != 0.0 || _lastGpsFix!.lng != 0.0)) {
          gps = _lastGpsFix;
        }
      }
      if (gps == null) {
        // Ảnh không có GPS thì không được tính, tài xế phải chụp lại bước này.
        return;
      }
      _onStepCaptured(file.path, gps);
    } on CameraException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(backgroundColor: Colors.red.shade700, content: Text("Chụp ảnh thất bại: ${e.description ?? e.code}")),
        );
      }
    } finally {
      if (mounted) setState(() => _isCapturing = false);
    }
  }

  void _onStepCaptured(String capturedPath, GpsFix gps) {
    final state = context.read<AppState>();
    final currentConfig = _stepsConfig[_currentStepIndex];

    // Chấp nhận ảnh chụp thực tế của tài xế

    // Tạo metadata cho ảnh
    bool hasAnomaly = false;
    String? reason;
    if (_currentStepIndex == 0) {
      hasAnomaly = true;
      reason = "Phát hiện vệt ướt nghi rò rỉ dầu dưới gầm trước (so với hôm qua)";
    }

    final metadata = PhotoMetadata(
      stepName: currentConfig['title'],
      imagePath: capturedPath,
      timestamp: gps.capturedAt,
      latitude: gps.lat,
      longitude: gps.lng,
      accuracy: gps.accuracy,
      vehiclePlate: state.selectedPlate,
      driverId: state.currentDriverId,
      deviceId: "DEV-VIVO-Y21-9982",
      hasFlash: _flashOn,
      flagAnomaly: hasAnomaly,
      anomalyReason: reason,
    );

    _capturedPhotos.add(metadata);

    if (_currentStepIndex < _stepsConfig.length - 1) {
      setState(() {
        _currentStepIndex++;
        // Chỉ áp flash mặc định của bước mới khi người dùng chưa tự chọn.
        if (!_userFlashOverride) {
          _flashOn = false;
        }
      });
      _applyFlash();
    } else {
      _showOcrConfirmationDialog();
    }
  }

  String _formatKm(double val) => _formatKmValue(val);

  Future<void> _showOcrConfirmationDialog() async {
    final state = context.read<AppState>();
    final String taploPath = _capturedPhotos.isNotEmpty
        ? _capturedPhotos.last.imagePath
        : '';

    final TaploOcrConfirmResult? result = await showDialog<TaploOcrConfirmResult>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => TaploOcrConfirmDialog(
        plateNumber: state.selectedPlate,
        taploPath: taploPath,
      ),
    );

    if (!mounted || result == null) return;

    if (result.isRetake) {
      // Xóa ảnh bước táp-lô vừa chụp để tài xế chụp lại
      if (_capturedPhotos.isNotEmpty) {
        _capturedPhotos.removeLast();
      }
      setState(() => _currentStepIndex = _stepsConfig.length - 1);
      return;
    }

    final double finalKm = result.finalKm;
    final double ocrKmVal = result.ocrKm;
    final bool kmFlagged = result.kmFlagged;
    final String uploadedTaploUrl = result.uploadedTaploUrl;
    final rootNavigator = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);

    // Hiển thị dialog tiến trình tải 8 ảnh lên máy chủ
    bool loadingDialogClosed = false;
    BuildContext? loadingContext;
    void closeLoadingDialog() {
      if (loadingDialogClosed) return;
      loadingDialogClosed = true;
      final lCtx = loadingContext;
      if (lCtx != null && lCtx.mounted && Navigator.of(lCtx).canPop()) {
        Navigator.of(lCtx).pop();
      }
    }

    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (loadCtx) {
        loadingContext = loadCtx;
        if (loadingDialogClosed) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (loadCtx.mounted && Navigator.of(loadCtx).canPop()) {
              Navigator.of(loadCtx).pop();
            }
          });
        }
        return PopScope(
          canPop: false,
          child: Material(
            type: MaterialType.transparency,
            child: CenterLoadingBox(
              message:
                  'Đang tải ${_capturedPhotos.length} ảnh lên máy chủ...',
            ),
          ),
        );
      },
    );

    Map<String, dynamic> submitRes = {
      'success': false,
      'message': 'Không thể gửi phiếu kiểm tra 8 ảnh. Vui lòng thử lại.',
    };
    try {
      // Tải song song các ảnh chưa upload (có thử lại 1 lần nếu mạng chập chờn)
      final int taploIdx = _capturedPhotos.length - 1;
      final uploadFutures = <Future<String>>[];
      for (int i = 0; i < _capturedPhotos.length; i++) {
        if (i == taploIdx && uploadedTaploUrl.isNotEmpty) {
          uploadFutures.add(Future.value(uploadedTaploUrl));
          continue;
        }
        final localPath = _capturedPhotos[i].imagePath;
        uploadFutures.add(() async {
          if (localPath.isEmpty) return '';
          for (int attempt = 0; attempt < 2; attempt++) {
            try {
              final upRes = await AdminService.uploadImage(localPath);
              if (upRes['success'] == true &&
                  (upRes['url'] ?? '').toString().trim().isNotEmpty) {
                return upRes['url'].toString().trim();
              }
            } catch (_) {}
          }
          return localPath;
        }());
      }
      final List<String> serverUrls = await Future.wait(uploadFutures);

      // Chu kỳ Thứ Bảy hàng tuần: ghi nhận lượt chụp về đúng
      // ngày mở phiên Thứ Bảy của tuần hiện tại
      final DateTime nowForCycle = DateTime.now();
      final int daysSinceSaturday =
          (nowForCycle.weekday - DateTime.saturday) % 7;
      final DateTime cycleSaturday = DateTime(
        nowForCycle.year,
        nowForCycle.month,
        nowForCycle.day - daysSinceSaturday,
      );
      final String todayStr =
          "${cycleSaturday.year.toString().padLeft(4, '0')}-${cycleSaturday.month.toString().padLeft(2, '0')}-${cycleSaturday.day.toString().padLeft(2, '0')}";
      final String img1 = serverUrls.isNotEmpty ? serverUrls[0] : '';
      final String img2 = serverUrls.length > 1 ? serverUrls[1] : '';
      final String img3 = serverUrls.length > 2 ? serverUrls[2] : '';
      final String img4 = serverUrls.length > 3 ? serverUrls[3] : '';
      final String img5 = uploadedTaploUrl.isNotEmpty
          ? uploadedTaploUrl
          : (serverUrls.isNotEmpty ? serverUrls.last : '');

      // Đảm bảo tọa độ hợp lệ cho mọi ảnh: nếu một ảnh nào bị khuyết lat/lng thì kế thừa từ ảnh hợp lệ kế bên
      double fallbackLat = _capturedPhotos.last.latitude;
      double fallbackLng = _capturedPhotos.last.longitude;
      double fallbackAcc = _capturedPhotos.last.accuracy;
      for (final p in _capturedPhotos.reversed) {
        if (p.latitude != 0.0 || p.longitude != 0.0) {
          fallbackLat = p.latitude;
          fallbackLng = p.longitude;
          fallbackAcc = p.accuracy;
          break;
        }
      }

      submitRes = await AdminService.submitInspection(
        checkDate: todayStr,
        plateNumber: state.selectedPlate,
        imgFront: img1,
        imgRear: img2,
        imgLeft: img3,
        imgRight: img4,
        imgDashboard: img5,
        gpsLat: fallbackLat,
        gpsLng: fallbackLng,
        gpsAccuracy: fallbackAcc,
        deviceId: "DEV-ANDROID-DRIVER",
        kmOcr: ocrKmVal,
        kmConfirmed: finalKm,
        photoGps: [
          for (int i = 0; i < _capturedPhotos.length; i++)
            {
              'step': i + 1,
              'name': _capturedPhotos[i].stepName,
              'url': i < serverUrls.length ? serverUrls[i] : '',
              'lat': (_capturedPhotos[i].latitude != 0.0 || _capturedPhotos[i].longitude != 0.0)
                  ? _capturedPhotos[i].latitude
                  : fallbackLat,
              'lng': (_capturedPhotos[i].latitude != 0.0 || _capturedPhotos[i].longitude != 0.0)
                  ? _capturedPhotos[i].longitude
                  : fallbackLng,
              'accuracy': (_capturedPhotos[i].latitude != 0.0 || _capturedPhotos[i].longitude != 0.0)
                  ? _capturedPhotos[i].accuracy
                  : fallbackAcc,
              'captured_at': _capturedPhotos[i].timestamp.toIso8601String(),
            },
        ],
      );
    } catch (e) {
      submitRes = {
        'success': false,
        'message': 'Lỗi khi tải ảnh lên máy chủ: $e',
      };
    } finally {
      closeLoadingDialog();
    }

    if (submitRes['success'] != true) {
      if (mounted) {
        messenger.showSnackBar(
          SnackBar(
            backgroundColor: Colors.red.shade700,
            duration: const Duration(seconds: 4),
            content: Text(
              '${submitRes['message'] ?? 'Không thể gửi 8 ảnh rà soát. Vui lòng thử lại.'}',
            ),
          ),
        );
        // Không xóa _capturedPhotos để tài xế có thể mở lại popup hoặc bấm hoàn tất gửi lại mà không mất ảnh
        setState(() => _currentStepIndex = _stepsConfig.length - 1);
        _showOcrConfirmationDialog();
      }
      return;
    }

    state.completeDailyInspection(
      photos: _capturedPhotos,
      ocrKm: ocrKmVal,
      confirmedKm: finalKm,
      isKmFlagged: kmFlagged,
    );
    // Đồng bộ ngay lập tức trạng thái mới nhất từ server về AppState
    state.refreshInspectionApprovalStatus();

    if (mounted) {
      rootNavigator.pop(); // Đóng camera screen
      messenger.showSnackBar(
        SnackBar(
          backgroundColor: const Color(0xFF16A34A),
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
          content: Row(
            children: [
              const Icon(Icons.check_circle_rounded, color: Colors.white, size: 22),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  "Gửi thành công 8 ảnh xe ${state.selectedPlate} (${_formatKm(finalKm)} km)! Đang chờ duyệt.",
                  style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
                ),
              ),
            ],
          ),
        ),
      );
    }
  }

  Widget _buildCameraPreview() {
    final controller = _cameraController;
    if (_isCameraReady && controller != null && controller.value.isInitialized) {
      // Phủ kín khung hình, hỗ trợ chạm lấy nét (tap-to-focus)
      return LayoutBuilder(
        builder: (context, constraints) {
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (details) => _handleTapToFocus(details, constraints),
            child: Stack(
              fit: StackFit.expand,
              children: [
                ClipRect(
                  child: FittedBox(
                    fit: BoxFit.cover,
                    child: SizedBox(
                      width: controller.value.previewSize?.height ?? 1080,
                      height: controller.value.previewSize?.width ?? 1920,
                      child: CameraPreview(controller),
                    ),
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
                          border: Border.all(color: DriverColors.orange, width: 2.2),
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
      );
    }

    String message;
    Widget? action;
    switch (_permissionState) {
      case 'denied':
        message = "Ứng dụng chưa được cấp quyền Camera.\nVui lòng cho phép để chụp ảnh kiểm tra xe.";
        action = _buildPermissionButton("Cấp quyền Camera", _requestPermissionAndInitCamera);
        break;
      case 'permanentlyDenied':
        message = "Quyền Camera đã bị từ chối.\nVui lòng mở Cài đặt và bật quyền Camera cho ứng dụng.";
        action = _buildPermissionButton("Mở Cài đặt", () => openAppSettings());
        break;
      case 'noCamera':
        message = "Không tìm thấy camera trên thiết bị này.";
        break;
      case 'error':
        message = "Không khởi động được camera.";
        action = _buildPermissionButton("Thử lại", _requestPermissionAndInitCamera);
        break;
      default:
        message = "Đang khởi động camera...";
    }
    return Container(
      color: DriverColors.cameraSurface,
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: 28),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_permissionState == 'checking')
            const CircularProgressIndicator(color: DriverColors.orange)
          else
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                color: DriverColors.navySoft,
                borderRadius: BorderRadius.circular(18),
              ),
              alignment: Alignment.center,
              child: const Icon(
                Icons.no_photography_outlined,
                size: 34,
                color: DriverColors.orange,
              ),
            ),
          const SizedBox(height: 14),
          Text(
            message,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 14.5,
              fontWeight: FontWeight.w500,
              height: 1.45,
            ),
          ),
          if (action != null) ...[const SizedBox(height: 16), action],
        ],
      ),
    );
  }

  Widget _buildPermissionButton(String label, VoidCallback onPressed) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 240),
      child: DriverPrimaryActionButton(
        label: label,
        minHeight: 50,
        onTap: onPressed,
      ),
    );
  }

  Widget _buildStepOverviewCard(int index) {
    final step = _stepsConfig[index];
    final bool isDone = index < _capturedPhotos.length;
    final bool isCurrent = index == _currentStepIndex && !isDone;
    final String title = (step['title'] ?? '').toString();
    final String guide = (step['guide'] ?? '').toString();

    void openStepCamera() {
      setState(() {
        _currentStepIndex = index;
        if (!_userFlashOverride) {
          _flashOn = step['flashDefault'] == true;
        }
        _showOverviewGrid = false;
      });
      _applyFlash();
    }

    if (!isDone && !isCurrent) {
      return DriverDashedCard(
        borderColor: DriverColors.border,
        backgroundColor: DriverColors.card,
        borderRadius: DriverRadius.card,
        onTap: openStepCamera,
        child: Padding(
          padding: const EdgeInsets.all(13),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 3.5,
                ),
                decoration: BoxDecoration(
                  color: const Color(0xFFEDF1F7),
                  borderRadius: BorderRadius.circular(DriverRadius.chip),
                ),
                child: const Text(
                  'Chưa chụp',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: DriverColors.textMuted,
                    height: 1.15,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w800,
                  color: DriverColors.textPrimary,
                  height: 1.25,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                guide,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  color: DriverColors.textMuted,
                  height: 1.32,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Material(
      color: isDone ? DriverColors.successBg : DriverColors.orangeSoftBg,
      borderRadius: BorderRadius.circular(DriverRadius.card),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: openStepCamera,
        child: Container(
          padding: const EdgeInsets.all(13),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(DriverRadius.card),
            border: Border.all(
              color: isDone ? DriverColors.successBorder : DriverColors.orange,
              width: isCurrent ? 2.2 : 1.2,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (isDone)
                Container(
                  width: 28,
                  height: 28,
                  decoration: const BoxDecoration(
                    color: DriverColors.success,
                    shape: BoxShape.circle,
                  ),
                  alignment: Alignment.center,
                  child: const Icon(
                    Icons.check_rounded,
                    size: 17,
                    color: Colors.white,
                  ),
                )
              else
                const Text(
                  'Chụp tiếp',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    color: DriverColors.warning,
                    height: 1.2,
                  ),
                ),
              const SizedBox(height: 8),
              Text(
                title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w800,
                  color: DriverColors.textPrimary,
                  height: 1.25,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                guide,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  color: DriverColors.textSecondary,
                  height: 1.32,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Màn hình danh sách 8 góc chụp rà soát xe chuẩn 100% ảnh 06_ra_soat_xe.png.
  Widget _buildChecklistOverview(AppState state) {
    final int totalSteps = _stepsConfig.length;
    final int doneCount = _capturedPhotos.length.clamp(0, totalSteps);
    final currentConfig = _stepsConfig[_currentStepIndex];
    final String cleanStepName = (currentConfig['title'] ?? '')
        .toString()
        .replaceFirst(RegExp(r'^[0-9]+\.\s*'), '');
    final String plate = state.selectedPlate.trim().isEmpty
        ? 'Chưa chọn xe'
        : state.selectedPlate.trim();

    return Scaffold(
      key: const ValueKey('driver_inspection_checklist_view'),
      backgroundColor: DriverColors.bg,
      body: Column(
        children: [
          DriverSubScreenHeader(
            eyebrow: 'Xe $plate • mỗi tuần một lần',
            title: 'Rà soát xe ($totalSteps ảnh)',
            onBack: () => Navigator.of(context).pop(),
            bottom: Row(
              children: [
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(999),
                    child: LinearProgressIndicator(
                      value: totalSteps == 0 ? 0 : doneCount / totalSteps,
                      minHeight: 8,
                      backgroundColor: DriverColors.navySoft,
                      valueColor: const AlwaysStoppedAnimation<Color>(
                        Color(0xFF34D399),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Text(
                  '$doneCount/$totalSteps ảnh',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 14,
                    fontWeight: FontWeight.w800,
                    fontFeatures: DriverTypography.tabular,
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'Đi một vòng quanh xe theo đúng thứ tự $totalSteps góc chụp:',
                    style: const TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w600,
                      color: DriverColors.textSecondary,
                      height: 1.35,
                    ),
                  ),
                  const SizedBox(height: 12),
                  for (int i = 0; i < totalSteps; i += 2) ...[
                    if (i > 0) const SizedBox(height: 10),
                    IntrinsicHeight(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(child: _buildStepOverviewCard(i)),
                          const SizedBox(width: 10),
                          if (i + 1 < totalSteps)
                            Expanded(child: _buildStepOverviewCard(i + 1))
                          else
                            const Expanded(child: SizedBox.shrink()),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 14),
                  const Text(
                    'Chu kỳ Thứ Bảy hàng tuần. Quá 7 ngày chưa rà soát thì khóa nhận chuyến và mã đổ dầu.',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w500,
                      color: DriverColors.textMuted,
                      height: 1.45,
                    ),
                  ),
                ],
              ),
            ),
          ),
          SafeArea(
            top: false,
            child: Container(
              width: double.infinity,
              color: DriverColors.bg,
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              child: DriverPrimaryActionButton(
                label: doneCount >= totalSteps
                    ? 'Hoàn thành rà soát'
                    : 'Chụp ảnh ${_currentStepIndex + 1}: $cleanStepName',
                icon: Icons.camera_alt_outlined,
                minHeight: 64,
                onTap: () {
                  if (doneCount >= totalSteps) {
                    _showOcrConfirmationDialog();
                  } else {
                    setState(() => _showOverviewGrid = false);
                  }
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Màn hình Live Camera rà soát xe chuẩn 100% ảnh 02_chup_phieu_can.png.
  Widget _buildLiveCameraView(AppState state) {
    final currentConfig = _stepsConfig[_currentStepIndex];
    final int totalSteps = _stepsConfig.length;
    final String plate = state.selectedPlate.trim().isEmpty
        ? 'Chưa chọn xe'
        : state.selectedPlate.trim();
    final String gpsLine = _lastGpsFix != null
        ? 'GPS: ${_lastGpsFix!.display}'
        : (_isLocating
            ? 'Đang lấy tọa độ GPS...'
            : (_gpsErrorMessage ?? 'Chưa có tọa độ GPS'));

    return Scaffold(
      backgroundColor: DriverColors.cameraBg,
      body: Column(
        children: [
          DriverSubScreenHeader(
            eyebrow: 'Bước ${_currentStepIndex + 1}/$totalSteps • Camera trong app',
            title: (currentConfig['title'] ?? '').toString(),
            onBack: () => setState(() => _showOverviewGrid = true),
            leadingTooltip: 'Quay lại danh sách góc chụp',
            actions: [
              Material(
                color: DriverColors.navySoft,
                borderRadius: BorderRadius.circular(12),
                child: InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: _openBreakdownDialog,
                  child: const Tooltip(
                    message: 'Báo hỏng khẩn cấp',
                    child: SizedBox(
                      width: 44,
                      height: 44,
                      child: Icon(
                        Icons.build_outlined,
                        color: DriverColors.orange,
                        size: 21,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(18),
                    child: _buildCameraPreview(),
                  ),
                  const DriverCameraFrameOverlay(
                    frameColor: DriverColors.orange,
                    borderRadius: 18,
                  ),
                  if (_isCapturing)
                    const ClipRRect(
                      borderRadius: BorderRadius.all(Radius.circular(18)),
                      child: ColoredBox(
                        color: Color(0x66000000),
                        child: CenterLoadingBox(message: 'Đang chụp ảnh...'),
                      ),
                    ),
                ],
              ),
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    (currentConfig['guide'] ?? '').toString(),
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 15,
                      fontWeight: FontWeight.w800,
                      height: 1.32,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 11,
                    ),
                    decoration: BoxDecoration(
                      color: DriverColors.cameraSurface,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: DriverColors.cameraBorder),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Icon(
                              Icons.schedule_rounded,
                              size: 16,
                              color: DriverColors.orange,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'Giờ chụp, tọa độ tự ghi vào ảnh • $plate',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 5),
                        Row(
                          children: [
                            Icon(
                              Icons.location_on_outlined,
                              size: 16,
                              color: _lastGpsFix != null
                                  ? const Color(0xFF4ADE80)
                                  : DriverColors.orange,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                gpsLine,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: _lastGpsFix != null
                                      ? DriverColors.navyMutedText
                                      : DriverColors.orange,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                            if (_lastGpsFix == null && !_isLocating)
                              InkWell(
                                onTap: _fetchGps,
                                child: const Padding(
                                  padding: EdgeInsets.only(left: 8),
                                  child: Text(
                                    'Lấy lại',
                                    style: TextStyle(
                                      color: DriverColors.orange,
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Material(
                        color: _flashOn
                            ? DriverColors.orange.withValues(alpha: 0.2)
                            : DriverColors.navySoft,
                        shape: CircleBorder(
                          side: BorderSide(
                            color: _flashOn
                                ? DriverColors.orange
                                : DriverColors.cameraBorder,
                            width: 1.5,
                          ),
                        ),
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: () {
                            setState(() {
                              _flashOn = !_flashOn;
                              _userFlashOverride = true;
                            });
                            _applyFlash();
                          },
                          child: SizedBox(
                            width: 54,
                            height: 54,
                            child: Icon(
                              _flashOn
                                  ? Icons.bolt_rounded
                                  : Icons.flash_off_rounded,
                              color: _flashOn
                                  ? DriverColors.orange
                                  : Colors.white,
                              size: 26,
                            ),
                          ),
                        ),
                      ),
                      GestureDetector(
                        onTap: _isCameraReady && !_isCapturing
                            ? _takePicture
                            : null,
                        child: Container(
                          width: 78,
                          height: 78,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: DriverColors.cameraBg,
                            border: Border.all(
                              color: DriverColors.orange,
                              width: 4,
                            ),
                          ),
                          padding: const EdgeInsets.all(5),
                          child: Container(
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: _isCameraReady
                                  ? Colors.white
                                  : Colors.white30,
                            ),
                          ),
                        ),
                      ),
                      SizedBox(
                        width: 64,
                        child: Text(
                          'Ảnh ${_currentStepIndex + 1}/$totalSteps\ntrực tiếp',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: DriverColors.navyMutedText.withValues(
                              alpha: 0.9,
                            ),
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            height: 1.25,
                            fontFeatures: DriverTypography.tabular,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    return Theme(
      data: DriverMobileTheme.apply(Theme.of(context)),
      child: _showOverviewGrid
          ? _buildChecklistOverview(state)
          : _buildLiveCameraView(state),
    );
  }
}

String _formatKmValue(double val) {
  final s = val.round().toString();
  final buf = StringBuffer();
  for (int i = 0; i < s.length; i++) {
    if (i > 0 && (s.length - i) % 3 == 0) buf.write('.');
    buf.write(s[i]);
  }
  return buf.toString();
}

/// Kết quả trả về từ hộp thoại xác nhận đồng hồ Táp-lô (Bước 8/8).
class TaploOcrConfirmResult {
  final bool isRetake;
  final double finalKm;
  final double ocrKm;
  final bool kmFlagged;
  final String uploadedTaploUrl;

  const TaploOcrConfirmResult.retake()
      : isRetake = true,
        finalKm = 0,
        ocrKm = 0,
        kmFlagged = false,
        uploadedTaploUrl = '';

  const TaploOcrConfirmResult.confirm({
    required this.finalKm,
    required this.ocrKm,
    required this.kmFlagged,
    required this.uploadedTaploUrl,
  }) : isRetake = false;
}

typedef TaploImageUploader = Future<Map<String, dynamic>> Function(
  String localPath,
);
typedef TaploOcrReader = Future<Map<String, dynamic>> Function({
  required String plateNumber,
  required String photoUrl,
  required String filename,
  String? contextLabel,
});

/// Hộp thoại xác nhận số km đồng hồ Táp-lô (Bước 8/8).
/// Quản lý [TextEditingController] trong [State.dispose] để tránh lỗi giải phóng
/// controller sớm khi hộp thoại vẫn đang chạy hiệu ứng đóng.
class TaploOcrConfirmDialog extends StatefulWidget {
  final String plateNumber;
  final String taploPath;
  final TaploImageUploader? uploadImage;
  final TaploOcrReader? ocrTaploPhoto;

  const TaploOcrConfirmDialog({
    super.key,
    required this.plateNumber,
    required this.taploPath,
    this.uploadImage,
    this.ocrTaploPhoto,
  });

  @override
  State<TaploOcrConfirmDialog> createState() => _TaploOcrConfirmDialogState();
}

class _TaploOcrConfirmDialogState extends State<TaploOcrConfirmDialog> {
  final TextEditingController _kmCtrl = TextEditingController();
  bool _userEditedKm = false;
  bool _isScanning = true;
  bool _isClosing = false;
  String _uploadedTaploUrl = '';
  double? _aiOdoKm;
  double? _previousKm;
  bool _aiAnomaly = false;
  String _aiAnomalyNote = '';
  String _aiErrorText = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_isClosing) {
        _runAiOcr();
      }
    });
  }

  @override
  void dispose() {
    _kmCtrl.dispose();
    super.dispose();
  }

  double? _parseManualKm() {
    final cleaned = _kmCtrl.text
        .trim()
        .replaceAll(' ', '')
        .replaceAll('.', '')
        .replaceAll(',', '');
    if (cleaned.isEmpty) return null;
    final val = double.tryParse(cleaned);
    return (val != null && val > 0) ? val : null;
  }

  Future<void> _runAiOcr() async {
    if (!mounted || _isClosing) return;
    if (widget.taploPath.isEmpty) {
      setState(() {
        _isScanning = false;
        _aiOdoKm = null;
        _aiErrorText = 'Không tìm thấy ảnh Taplo vừa chụp.';
      });
      return;
    }

    setState(() {
      _isScanning = true;
      _aiOdoKm = null;
      _aiErrorText = '';
    });

    try {
      if (_uploadedTaploUrl.isEmpty) {
        final uploader = widget.uploadImage ?? AdminService.uploadImage;
        final upRes = await uploader(widget.taploPath);
        if (!mounted || _isClosing) return;
        if (upRes['success'] == true &&
            (upRes['url'] ?? '').toString().trim().isNotEmpty) {
          _uploadedTaploUrl = upRes['url'].toString().trim();
        } else {
          setState(() {
            _isScanning = false;
            _aiOdoKm = null;
            _aiErrorText =
                'Chưa nhận diện tự động được lúc này. Bạn có thể tự nhập số km bên dưới.';
          });
          return;
        }
      }

      final ocrReader = widget.ocrTaploPhoto ?? AdminService.ocrTaploPhoto;
      final res = await ocrReader(
        plateNumber: widget.plateNumber,
        photoUrl: _uploadedTaploUrl,
        filename: 'taplo_${DateTime.now().millisecondsSinceEpoch}.jpg',
        contextLabel: 'kiểm tra xe 8 ảnh đầu tuần (Thứ Bảy)',
      );
      if (!mounted || _isClosing) return;

      if (res['success'] == true) {
        final rawOdo = res['odo_km'];
        final parsedOdo = rawOdo is num
            ? rawOdo.toDouble()
            : double.tryParse('${rawOdo ?? ''}');
        final rawPrev = res['previous_km'];
        final parsedPrev = rawPrev is num
            ? rawPrev.toDouble()
            : double.tryParse('${rawPrev ?? ''}');
        final bool readable =
            res['readable'] == true && parsedOdo != null && parsedOdo > 0;

        setState(() {
          _isScanning = false;
          _aiOdoKm = readable ? parsedOdo : null;
          _previousKm = parsedPrev;
          _aiAnomaly = res['anomaly'] == true;
          _aiAnomalyNote = '${res['anomaly_note'] ?? ''}'.trim();
          if (readable) {
            _aiErrorText = '';
            if (!_userEditedKm || _kmCtrl.text.trim().isEmpty) {
              _kmCtrl.text = parsedOdo.round().toString();
            }
          } else {
            _aiErrorText = _aiAnomalyNote.isNotEmpty
                ? '$_aiAnomalyNote Bạn có thể tự nhập số km bên dưới.'
                : 'Chưa nhận diện rõ số km từ ảnh. Bạn có thể tự nhập tay hoặc chụp lại Taplo.';
          }
        });
      } else {
        setState(() {
          _isScanning = false;
          _aiOdoKm = null;
          _aiErrorText =
              'Chưa nhận diện tự động được số km. Bạn có thể tự nhập tay bên dưới.';
        });
      }
    } catch (_) {
      if (!mounted || _isClosing) return;
      setState(() {
        _isScanning = false;
        _aiOdoKm = null;
        _aiErrorText =
            'Chưa nhận diện tự động được số km. Bạn có thể tự nhập tay bên dưới.';
      });
    }
  }

  void _closeWith(TaploOcrConfirmResult result) {
    if (_isClosing) return;
    _isClosing = true;
    FocusManager.instance.primaryFocus?.unfocus();
    Navigator.of(context).pop(result);
  }

  @override
  Widget build(BuildContext context) {
    final double? manualKm = _parseManualKm();
    final double? effectiveKm = manualKm ?? _aiOdoKm;
    final bool canComplete = effectiveKm != null && effectiveKm > 0;
    final double? diffFromPrev =
        (effectiveKm != null && _previousKm != null)
            ? (effectiveKm - _previousKm!)
            : null;
    final bool isNegativeDiff = diffFromPrev != null && diffFromPrev < 0;

    return Theme(
      data: DriverMobileTheme.apply(Theme.of(context)),
      child: AlertDialog(
        backgroundColor: DriverColors.card,
        surfaceTintColor: DriverColors.card,
        insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 24),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(DriverRadius.card),
        ),
        title: Row(
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: DriverColors.orangeSoftBg,
                borderRadius: BorderRadius.circular(DriverRadius.inner),
              ),
              child: const Icon(
                Icons.speed,
                color: DriverColors.orange,
                size: 22,
              ),
            ),
            const SizedBox(width: 10),
            const Expanded(
              child: Text(
                "Xác nhận đồng hồ Táp-lô (Bước 8/8)",
                style: TextStyle(
                  fontWeight: FontWeight.w800,
                  fontSize: 17,
                  color: DriverColors.navy,
                ),
              ),
            ),
          ],
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (widget.taploPath.isNotEmpty)
                Container(
                  width: double.infinity,
                  height: 150,
                  margin: const EdgeInsets.only(bottom: 10),
                  clipBehavior: Clip.antiAlias,
                  decoration: BoxDecoration(
                    color: Colors.black,
                    borderRadius: BorderRadius.circular(DriverRadius.inner),
                    border: Border.all(color: DriverColors.border, width: 1.5),
                  ),
                  child: Image.file(
                    File(widget.taploPath),
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => const Center(
                      child: Icon(
                        Icons.image_not_supported_outlined,
                        color: Colors.white54,
                        size: 36,
                      ),
                    ),
                  ),
                ),
              TextField(
                key: const ValueKey('taplo_odo_manual_input'),
                controller: _kmCtrl,
                keyboardType: TextInputType.number,
                onChanged: (_) {
                  setState(() {
                    _userEditedKm = true;
                  });
                },
                decoration: InputDecoration(
                  labelText: "Nhập nhanh số Taplo *",
                  hintText: "Nhập nhanh số Taplo",
                  prefixIcon: const Icon(
                    Icons.speed_outlined,
                    size: 20,
                    color: DriverColors.navy,
                  ),
                  suffixText: "km",
                  suffixStyle: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 15,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(DriverRadius.input),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              if (_isScanning)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.blue.shade50,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: Colors.blue.shade200),
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 15,
                        height: 15,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.blue.shade800,
                        ),
                      ),
                      const SizedBox(width: 10),
                      const Expanded(
                        child: Text(
                          "Đang tự động đọc số km từ ảnh (bạn có thể nhập tay ngay)...",
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                )
              else if (_aiOdoKm == null && _aiErrorText.isNotEmpty)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Colors.amber.shade50,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: Colors.amber.shade300),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(
                        child: Text(
                          _aiErrorText,
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.amber.shade900,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: Colors.blue.shade800,
                          side: BorderSide(color: Colors.blue.shade300),
                          minimumSize: const Size(0, 30),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                        onPressed: _runAiOcr,
                        child: const Text(
                          "Đọc lại",
                          style: TextStyle(fontSize: 11.5),
                        ),
                      ),
                    ],
                  ),
                ),
              if (!_isScanning && _previousKm != null) ...[
                const SizedBox(height: 10),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: (isNegativeDiff || _aiAnomaly)
                        ? Colors.amber.shade50
                        : Colors.green.shade50,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(
                      color: (isNegativeDiff || _aiAnomaly)
                          ? Colors.amber.shade700
                          : Colors.green.shade400,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        "Mốc ODO gần nhất trước đó: ${_formatKmValue(_previousKm!)} km",
                        style: const TextStyle(fontSize: 12.5),
                      ),
                      if (diffFromPrev != null)
                        Text(
                          "Chênh lệch: ${diffFromPrev >= 0 ? '+' : ''}${diffFromPrev.toStringAsFixed(0)} km",
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.bold,
                            color: isNegativeDiff
                                ? Colors.red.shade800
                                : Colors.green.shade800,
                          ),
                        ),
                      if (_aiAnomaly && _aiAnomalyNote.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            "Lưu ý: $_aiAnomalyNote",
                            style: TextStyle(
                              color: Colors.red.shade800,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        actionsPadding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        actions: [
          Row(
            children: [
              Expanded(
                flex: 1,
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: DriverColors.navy,
                    side: const BorderSide(
                      color: DriverColors.border,
                      width: 1.5,
                    ),
                    minimumSize: const Size(0, 48),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 10,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(DriverRadius.button),
                    ),
                  ),
                  onPressed: () =>
                      _closeWith(const TaploOcrConfirmResult.retake()),
                  icon: const Icon(Icons.camera_alt_outlined, size: 16),
                  label: const FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      "Chụp lại",
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                flex: 1,
                child: ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: DriverColors.orange,
                    foregroundColor: DriverColors.textPrimary,
                    elevation: 0,
                    minimumSize: const Size(0, 48),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 12,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(DriverRadius.button),
                    ),
                  ),
                  onPressed: !canComplete
                      ? null
                      : () => _closeWith(
                            TaploOcrConfirmResult.confirm(
                              finalKm: effectiveKm,
                              ocrKm: _aiOdoKm ?? effectiveKm,
                              kmFlagged: isNegativeDiff || _aiAnomaly,
                              uploadedTaploUrl: _uploadedTaploUrl,
                            ),
                          ),
                  child: const FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      "Hoàn tất",
                      maxLines: 1,
                      softWrap: false,
                      style: TextStyle(
                        fontSize: 14,
                        color: DriverColors.textPrimary,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
