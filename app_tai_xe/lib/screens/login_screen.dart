import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../services/app_state.dart';
import '../services/auth_service.dart';
import '../services/notification_helper.dart';
import '../theme/driver_mobile_theme.dart';
import '../widgets/center_loading_overlay.dart';
import 'main_navigation_screen.dart';

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final TextEditingController _usernameController = TextEditingController();
  final TextEditingController _passwordController = TextEditingController();
  bool _obscurePassword = true;
  bool _isLoading = false;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      NotificationHelper.requestNotificationPermission();
    });
    _checkSavedSession();
  }

  Future<void> _checkSavedSession() async {
    final session = await AuthService.getSavedSession();
    if (session != null && mounted) {
      final state = context.read<AppState>();
      state.setLoggedInUser(
        token: session['access_token'] ?? '',
        userId: session['user_id'] ?? 0,
        username: session['username'] ?? '',
        fullName: session['full_name'] ?? '',
        roles: List<String>.from(session['roles'] ?? []),
      );
      AuthService.syncDeviceToken();
      // Tải hồ sơ mới nhất (avatar, tên, sđt...) từ server để hiển thị lên thanh điều hướng
      unawaited(state.fetchMyProfile());

      Navigator.of(context).pushReplacement(
        MaterialPageRoute(builder: (_) => const MainNavigationScreen()),
      );
    }
  }

  @override
  void dispose() {
    _usernameController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  Future<void> _onLoginPressed() async {
    final username = _usernameController.text.trim();
    final password = _passwordController.text.trim();

    if (username.isEmpty || password.isEmpty) {
      setState(() {
        _errorMessage = "Vui lòng nhập đầy đủ tên đăng nhập và mật khẩu";
      });
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    final res = await AuthService.login(username: username, password: password);

    if (!mounted) return;

    if (res['success'] == true) {
      final data = res['data'] as Map<String, dynamic>;
      final state = context.read<AppState>();
      state.setLoggedInUser(
        token: data['access_token'] ?? '',
        userId: data['user_id'] ?? 0,
        username: data['username'] ?? username,
        fullName: data['full_name'] ?? username,
        roles:
            (data['roles'] as List<dynamic>?)
                ?.map((e) => e.toString())
                .toList() ??
            [],
      );
      unawaited(state.fetchMyProfile());

      Navigator.of(context).pushReplacement(
        MaterialPageRoute(builder: (_) => const MainNavigationScreen()),
      );
    } else {
      setState(() {
        _isLoading = false;
        _errorMessage = res['message'] ?? 'Đăng nhập không thành công';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();

    return Theme(
      data: DriverMobileTheme.apply(Theme.of(context)),
      child: Scaffold(
        backgroundColor: DriverColors.navy,
        body: CenterLoadingOverlay(
          isLoading: _isLoading,
          message: 'Đang đăng nhập...',
          child: SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(
                  horizontal: 20.0,
                  vertical: 24.0,
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 440),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // Logo Sao Mai & Tên công ty
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(18),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withOpacity(0.18),
                              blurRadius: 18,
                              offset: const Offset(0, 6),
                            ),
                          ],
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(12),
                          child: Image.asset(
                            'assets/images/app_icon.png',
                            width: 68,
                            height: 68,
                            fit: BoxFit.cover,
                            errorBuilder:
                                (_, _, _) => Container(
                                  width: 68,
                                  height: 68,
                                  color: DriverColors.navy,
                                  alignment: Alignment.center,
                                  child: const Icon(
                                    Icons.local_shipping_rounded,
                                    size: 38,
                                    color: DriverColors.orange,
                                  ),
                                ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      const Text(
                        "CÔNG TY CỔ PHẦN THƯƠNG MẠI\nXI MĂNG SAO MAI",
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                          color: Colors.white,
                          letterSpacing: 0.3,
                          height: 1.35,
                        ),
                      ),
                      const SizedBox(height: 6),
                      const Text(
                        "Hệ Thống Giám Sát & Điều Hành Vận Tải",
                        style: TextStyle(
                          fontSize: 13,
                          color: DriverColors.navyMutedText,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      const SizedBox(height: 24),

                      // Card khung đăng nhập bo góc 16px chuẩn DriverRadius.card
                      Container(
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(DriverRadius.card),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withOpacity(0.15),
                              blurRadius: 20,
                              offset: const Offset(0, 8),
                            ),
                          ],
                        ),
                        padding: const EdgeInsets.all(22.0),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            // Tùy chọn vai trò demo (Tài xế / Quản lý)
                            Container(
                              decoration: BoxDecoration(
                                color: const Color(0xFFF1F5F9),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              padding: const EdgeInsets.all(4),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: _buildRoleTab(
                                      title: "Tài xế",
                                      icon: Icons.local_shipping_rounded,
                                      isSelected:
                                          state.currentRole == UserRole.driver,
                                      onTap: () => state.setRole(UserRole.driver),
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                  Expanded(
                                    child: _buildRoleTab(
                                      title: "Quản lý / ĐP",
                                      icon: Icons.admin_panel_settings_rounded,
                                      isSelected:
                                          state.currentRole == UserRole.manager,
                                      onTap: () => state.setRole(UserRole.manager),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 20),

                            // Ô Tên đăng nhập
                            TextField(
                              controller: _usernameController,
                              style: const TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w600,
                                color: DriverColors.textPrimary,
                              ),
                              decoration: InputDecoration(
                                labelText: "Tên đăng nhập / Số điện thoại",
                                labelStyle: const TextStyle(
                                  color: DriverColors.textMuted,
                                  fontSize: 13.5,
                                ),
                                prefixIcon: const Icon(
                                  Icons.person_rounded,
                                  color: DriverColors.navy,
                                ),
                                filled: true,
                                fillColor: const Color(0xFFF8FAFC),
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 14,
                                  vertical: 14,
                                ),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(
                                    DriverRadius.button,
                                  ),
                                  borderSide: const BorderSide(
                                    color: DriverColors.border,
                                  ),
                                ),
                                enabledBorder: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(
                                    DriverRadius.button,
                                  ),
                                  borderSide: const BorderSide(
                                    color: DriverColors.border,
                                  ),
                                ),
                                focusedBorder: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(
                                    DriverRadius.button,
                                  ),
                                  borderSide: const BorderSide(
                                    color: DriverColors.navy,
                                    width: 1.8,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(height: 14),

                            // Ô Mật khẩu
                            TextField(
                              controller: _passwordController,
                              obscureText: _obscurePassword,
                              style: const TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w600,
                                color: DriverColors.textPrimary,
                              ),
                              decoration: InputDecoration(
                                labelText: "Mật khẩu",
                                labelStyle: const TextStyle(
                                  color: DriverColors.textMuted,
                                  fontSize: 13.5,
                                ),
                                prefixIcon: const Icon(
                                  Icons.lock_rounded,
                                  color: DriverColors.navy,
                                ),
                                filled: true,
                                fillColor: const Color(0xFFF8FAFC),
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 14,
                                  vertical: 14,
                                ),
                                suffixIcon: IconButton(
                                  icon: Icon(
                                    _obscurePassword
                                        ? Icons.visibility_off_rounded
                                        : Icons.visibility_rounded,
                                    color: DriverColors.textMuted,
                                    size: 20,
                                  ),
                                  onPressed: () {
                                    setState(() {
                                      _obscurePassword = !_obscurePassword;
                                    });
                                  },
                                ),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(
                                    DriverRadius.button,
                                  ),
                                  borderSide: const BorderSide(
                                    color: DriverColors.border,
                                  ),
                                ),
                                enabledBorder: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(
                                    DriverRadius.button,
                                  ),
                                  borderSide: const BorderSide(
                                    color: DriverColors.border,
                                  ),
                                ),
                                focusedBorder: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(
                                    DriverRadius.button,
                                  ),
                                  borderSide: const BorderSide(
                                    color: DriverColors.navy,
                                    width: 1.8,
                                  ),
                                ),
                              ),
                            ),

                            // Thông báo lỗi nếu có
                            if (_errorMessage != null) ...[
                              const SizedBox(height: 14),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 10,
                                ),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFFEF2F2),
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: const Color(0xFFFCA5A5),
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    const Icon(
                                      Icons.error_outline_rounded,
                                      color: Color(0xFFDC2626),
                                      size: 18,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        _errorMessage!,
                                        style: const TextStyle(
                                          color: Color(0xFF991B1B),
                                          fontSize: 13,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                            const SizedBox(height: 20),

                            // Nút Đăng nhập to, rõ ràng chuẩn style Cam 52px
                            ElevatedButton(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: DriverColors.orange,
                                foregroundColor: DriverColors.textPrimary,
                                minimumSize: const Size(double.infinity, 50),
                                elevation: 0,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(
                                    DriverRadius.button,
                                  ),
                                ),
                              ),
                              onPressed: _isLoading ? null : _onLoginPressed,
                              child: const Text(
                                "Đăng nhập",
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: 0.2,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 18),
                      const Text(
                        "Tổng đài hỗ trợ kỹ thuật: 1900 6868",
                        style: TextStyle(
                          color: DriverColors.navyMutedText,
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildRoleTab({
    required String title,
    required IconData icon,
    required bool isSelected,
    required VoidCallback onTap,
  }) {
    return Material(
      color: isSelected ? Colors.white : Colors.transparent,
      borderRadius: BorderRadius.circular(9),
      elevation: isSelected ? 1.5 : 0,
      child: InkWell(
        borderRadius: BorderRadius.circular(9),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 8),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 17,
                color:
                    isSelected
                        ? DriverColors.navy
                        : const Color(0xFF64748B),
              ),
              const SizedBox(width: 6),
              Text(
                title,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: isSelected ? FontWeight.w800 : FontWeight.w600,
                  color:
                      isSelected
                          ? DriverColors.navy
                          : const Color(0xFF64748B),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
