import 'package:flutter/material.dart';

/// Hệ thống màu chuẩn cho giao diện Tài xế (Mobile), tối ưu độ tương phản cao
/// ngoài trời nắng, không ảnh hưởng giao diện Desktop của Admin và Điều phối.
class DriverColors {
  DriverColors._();

  // Bảng màu thương hiệu & hành động chính
  static const Color navy = Color(0xFF0B1F3A);
  static const Color navySoft = Color(0xFF1B3358);
  static const Color navySurface = Color(0xFF13294B);
  static const Color navyMutedText = Color(0xFFB9C6DA);

  static const Color orange = Color(0xFFF5A400);
  static const Color orangePressed = Color(0xFFD98E00);
  static const Color orangeSoftBg = Color(0xFFFFF8E6);

  // Nền, thẻ và chữ độ tương phản cao (>= 4.5:1)
  static const Color bg = Color(0xFFF4F6F9);
  static const Color card = Color(0xFFFFFFFF);
  static const Color surfaceSubtle = Color(0xFFF8FAFC);

  static const Color textPrimary = Color(0xFF111827);
  static const Color textSecondary = Color(0xFF374151);
  static const Color textMuted = Color(0xFF4B5563);

  static const Color border = Color(0xFFD9DEE7);
  static const Color borderSoft = Color(0xFFE6EAF1);

  // Ngữ nghĩa trạng thái
  static const Color success = Color(0xFF16794C);
  static const Color successBg = Color(0xFFE3EFE8);
  static const Color successBorder = Color(0xFFB7DEC7);

  static const Color warning = Color(0xFF92400E);
  static const Color warningBg = Color(0xFFFEF3C7);
  static const Color warningBorder = Color(0xFFF5D08A);

  static const Color danger = Color(0xFFB42318);
  static const Color dangerBg = Color(0xFFFDECEA);
  static const Color dangerBorder = Color(0xFFF7C4BF);

  static const Color info = Color(0xFF1D4ED8);
  static const Color infoBg = Color(0xFFEFF6FF);
  static const Color infoBorder = Color(0xFFBFDBFE);

  // Bề mặt tối cho màn hình Camera trong ứng dụng
  static const Color cameraBg = Color(0xFF0B0F17);
  static const Color cameraSurface = Color(0xFF141B29);
  static const Color cameraBorder = Color(0xFF28354D);
}

class DriverRadius {
  DriverRadius._();

  static const double card = 16.0;
  static const double button = 14.0;
  static const double inner = 12.0;
  static const double input = 12.0;
  static const double chip = 999.0;
}

class DriverTypography {
  DriverTypography._();

  static const String fontFamily = 'BeVietnamPro';

  static const List<FontFeature> tabular = [FontFeature.tabularFigures()];

  static const TextStyle pageTitle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 20,
    fontWeight: FontWeight.w700,
    color: DriverColors.textPrimary,
    height: 1.25,
  );

  static const TextStyle sectionTitle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 16.5,
    fontWeight: FontWeight.w700,
    color: DriverColors.textPrimary,
    height: 1.3,
  );

  static const TextStyle body = TextStyle(
    fontFamily: fontFamily,
    fontSize: 15,
    fontWeight: FontWeight.w400,
    color: DriverColors.textSecondary,
    height: 1.4,
  );

  static const TextStyle bodyStrong = TextStyle(
    fontFamily: fontFamily,
    fontSize: 15.5,
    fontWeight: FontWeight.w600,
    color: DriverColors.textPrimary,
    height: 1.35,
  );

  static const TextStyle caption = TextStyle(
    fontFamily: fontFamily,
    fontSize: 13.5,
    fontWeight: FontWeight.w500,
    color: DriverColors.textMuted,
    height: 1.35,
  );

  static const TextStyle plateBadge = TextStyle(
    fontFamily: fontFamily,
    fontSize: 13.5,
    fontWeight: FontWeight.w800,
    color: DriverColors.navy,
    letterSpacing: 0.4,
    fontFeatures: tabular,
  );

  static const TextStyle metricLarge = TextStyle(
    fontFamily: fontFamily,
    fontSize: 28,
    fontWeight: FontWeight.w800,
    color: DriverColors.textPrimary,
    height: 1.15,
    fontFeatures: tabular,
  );
}

/// Theme chuyên biệt cho giao diện Mobile của Tài xế.
/// Áp dụng cục bộ bằng `Theme(data: DriverMobileTheme.apply(Theme.of(context)), ...)`
/// để cô lập hoàn toàn với giao diện Desktop của Admin và Điều phối.
class DriverMobileTheme {
  DriverMobileTheme._();

  static ThemeData apply(ThemeData base) {
    final textTheme = base.textTheme.apply(
      fontFamily: DriverTypography.fontFamily,
      bodyColor: DriverColors.textPrimary,
      displayColor: DriverColors.textPrimary,
    );

    return base.copyWith(
      scaffoldBackgroundColor: DriverColors.bg,
      canvasColor: DriverColors.bg,
      dividerColor: DriverColors.borderSoft,
      colorScheme: ColorScheme.fromSeed(
        seedColor: DriverColors.navy,
        brightness: Brightness.light,
        primary: DriverColors.navy,
        onPrimary: Colors.white,
        secondary: DriverColors.orange,
        onSecondary: DriverColors.textPrimary,
        error: DriverColors.danger,
        onError: Colors.white,
        surface: DriverColors.card,
        onSurface: DriverColors.textPrimary,
      ),
      textTheme: textTheme,
      primaryTextTheme: base.primaryTextTheme.apply(
        fontFamily: DriverTypography.fontFamily,
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: DriverColors.navy,
        foregroundColor: Colors.white,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        iconTheme: IconThemeData(color: Colors.white, size: 24),
        titleTextStyle: TextStyle(
          fontFamily: DriverTypography.fontFamily,
          fontSize: 18,
          fontWeight: FontWeight.w700,
          color: Colors.white,
        ),
      ),
      cardTheme: CardThemeData(
        color: DriverColors.card,
        elevation: 0,
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(DriverRadius.card),
          side: const BorderSide(color: DriverColors.border, width: 1),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: DriverColors.card,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(DriverRadius.card),
        ),
        titleTextStyle: const TextStyle(
          fontFamily: DriverTypography.fontFamily,
          fontSize: 18,
          fontWeight: FontWeight.w700,
          color: DriverColors.textPrimary,
        ),
        contentTextStyle: const TextStyle(
          fontFamily: DriverTypography.fontFamily,
          fontSize: 15,
          color: DriverColors.textSecondary,
          height: 1.4,
        ),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: DriverColors.orange,
          foregroundColor: DriverColors.textPrimary,
          disabledBackgroundColor: DriverColors.borderSoft,
          disabledForegroundColor: DriverColors.textMuted,
          elevation: 0,
          minimumSize: const Size(0, 52),
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(DriverRadius.button),
          ),
          textStyle: const TextStyle(
            fontFamily: DriverTypography.fontFamily,
            fontSize: 15.5,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: DriverColors.navy,
          backgroundColor: DriverColors.card,
          elevation: 0,
          minimumSize: const Size(0, 50),
          side: const BorderSide(color: DriverColors.border, width: 1.5),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(DriverRadius.button),
          ),
          textStyle: const TextStyle(
            fontFamily: DriverTypography.fontFamily,
            fontSize: 15,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: DriverColors.navy,
          minimumSize: const Size(48, 46),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(DriverRadius.inner),
          ),
          textStyle: const TextStyle(
            fontFamily: DriverTypography.fontFamily,
            fontSize: 15,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: DriverColors.card,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 14,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(DriverRadius.input),
          borderSide: const BorderSide(color: DriverColors.border, width: 1.2),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(DriverRadius.input),
          borderSide: const BorderSide(color: DriverColors.border, width: 1.2),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(DriverRadius.input),
          borderSide: const BorderSide(color: DriverColors.navy, width: 1.8),
        ),
        hintStyle: const TextStyle(
          fontFamily: DriverTypography.fontFamily,
          fontSize: 14.5,
          color: DriverColors.textMuted,
        ),
        labelStyle: const TextStyle(
          fontFamily: DriverTypography.fontFamily,
          fontSize: 14.5,
          color: DriverColors.textSecondary,
          fontWeight: FontWeight.w600,
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(DriverRadius.inner),
        ),
        contentTextStyle: const TextStyle(
          fontFamily: DriverTypography.fontFamily,
          fontSize: 13.5,
          fontWeight: FontWeight.w600,
          color: Colors.white,
          height: 1.25,
        ),
      ),
    );
  }
}
