import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/site_config.dart';

void showCupoSnackBar(BuildContext context, String message, {Duration? duration}) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(SnackBar(
    content: Text(message),
    duration: duration ?? (message == SubscriptionImportResult.kJarCompatNotice
        ? SubscriptionImportResult.kJarCompatToastDuration
        : const Duration(seconds: 4)),
  ));
}

/// Unified CupO-X Obsidian Cinema design tokens and Material theme.
abstract final class CupoColors {
  static const Color canvas = Color(0xFF0A0B0E);
  static const Color surface = Color(0xFF14171F);
  static const Color surfaceElevated = Color(0xFF1C202B);
  static const Color surfaceGlass = Color(0xCC14171F);
  static const Color hairline = Color(0x17FFFFFF); // rgba(255,255,255,0.09)
  static const Color hairlineStrong = Color(0x33FFFFFF);
  static const Color red = Color(0xFFE50914);
  static const Color redHover = Color(0xFFFF1F2C);
  static const Color gold = Color(0xFFF5C518);
  static const Color textPrimary = Color(0xFFF5F6FA);
  static const Color textSecondary = Color(0xFFA0A6B5);
  static const Color textMuted = Color(0xFF6B7280);
  static const Color success = Color(0xFF22C55E);
  static const Color warning = Color(0xFFF59E0B);
}

abstract final class CupoBreakpoints {
  static const double wide = 840;

  static bool isWide(BuildContext context) =>
      MediaQuery.sizeOf(context).width >= wide;
}

abstract final class CupoTheme {
  static ThemeData build() {
    const colorScheme = ColorScheme.dark(
      primary: CupoColors.red,
      onPrimary: Colors.white,
      secondary: CupoColors.gold,
      onSecondary: Color(0xFF0A0B0E),
      surface: CupoColors.surface,
      onSurface: CupoColors.textPrimary,
      surfaceContainerHighest: CupoColors.surfaceElevated,
      outline: CupoColors.hairline,
      error: Color(0xFFEF4444),
      onError: Colors.white,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: colorScheme,
      scaffoldBackgroundColor: CupoColors.canvas,
      canvasColor: CupoColors.canvas,
      cardColor: CupoColors.surface,
      dividerColor: CupoColors.hairline,
      splashColor: Colors.white.withValues(alpha: 0.06),
      highlightColor: Colors.white.withValues(alpha: 0.04),
      focusColor: Colors.white.withValues(alpha: 0.09),
      hoverColor: Colors.white.withValues(alpha: 0.05),
      appBarTheme: const AppBarTheme(
        backgroundColor: Colors.transparent,
        foregroundColor: CupoColors.textPrimary,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: CupoColors.surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: const BorderSide(color: CupoColors.hairline),
        ),
        titleTextStyle: const TextStyle(
          color: CupoColors.textPrimary,
          fontSize: 18,
          fontWeight: FontWeight.w700,
        ),
        contentTextStyle: const TextStyle(
          color: CupoColors.textSecondary,
          fontSize: 14,
        ),
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: CupoColors.surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: CupoColors.surfaceElevated,
        contentTextStyle: const TextStyle(
          color: CupoColors.textPrimary,
          fontSize: 13.5,
        ),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: const BorderSide(color: CupoColors.hairline),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: CupoColors.surfaceElevated,
        hintStyle: const TextStyle(color: CupoColors.textMuted, fontSize: 14),
        labelStyle: const TextStyle(
          color: CupoColors.textSecondary,
          fontSize: 13,
        ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 12,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: CupoColors.hairline),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: CupoColors.hairline),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(
            color: Colors.white.withValues(alpha: 0.92),
            width: 1.8,
          ),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: CupoColors.red,
          foregroundColor: Colors.white,
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 13),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          textStyle: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
          ),
        ).copyWith(
          side: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return const BorderSide(color: Colors.white, width: 2.0);
            }
            return BorderSide.none;
          }),
          overlayColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return Colors.white.withValues(alpha: 0.16);
            }
            return null;
          }),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: CupoColors.textPrimary,
          side: const BorderSide(color: CupoColors.hairlineStrong),
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          textStyle: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
          ),
        ).copyWith(
          side: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return const BorderSide(color: Colors.white, width: 2.0);
            }
            return const BorderSide(color: CupoColors.hairlineStrong);
          }),
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return Colors.white.withValues(alpha: 0.12);
            }
            return null;
          }),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: CupoColors.textPrimary,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
        ).copyWith(
          side: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return const BorderSide(color: Colors.white, width: 1.8);
            }
            return BorderSide.none;
          }),
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return Colors.white.withValues(alpha: 0.10);
            }
            return null;
          }),
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: ButtonStyle(
          shape: WidgetStateProperty.all(
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          ),
          side: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return const BorderSide(color: Colors.white, width: 1.8);
            }
            return BorderSide.none;
          }),
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return Colors.white.withValues(alpha: 0.12);
            }
            return null;
          }),
        ),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return Colors.white;
          return CupoColors.textSecondary;
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return CupoColors.red;
          return CupoColors.surfaceElevated;
        }),
        trackOutlineColor: WidgetStateProperty.all(CupoColors.hairline),
      ),
      sliderTheme: SliderThemeData(
        activeTrackColor: CupoColors.red,
        inactiveTrackColor: Colors.white.withValues(alpha: 0.22),
        thumbColor: CupoColors.red,
        overlayColor: CupoColors.red.withValues(alpha: 0.24),
        trackHeight: 3.2,
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
      ),
      scrollbarTheme: ScrollbarThemeData(
        thumbColor: WidgetStateProperty.all(
          Colors.white.withValues(alpha: 0.18),
        ),
        radius: const Radius.circular(6),
        thickness: WidgetStateProperty.all(5),
      ),
      textTheme: const TextTheme(
        headlineMedium: TextStyle(
          color: CupoColors.textPrimary,
          fontSize: 28,
          fontWeight: FontWeight.w800,
          letterSpacing: -0.3,
        ),
        headlineSmall: TextStyle(
          color: CupoColors.textPrimary,
          fontSize: 22,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.2,
        ),
        titleLarge: TextStyle(
          color: CupoColors.textPrimary,
          fontSize: 18,
          fontWeight: FontWeight.w700,
        ),
        titleMedium: TextStyle(
          color: CupoColors.textPrimary,
          fontSize: 15,
          fontWeight: FontWeight.w600,
        ),
        bodyMedium: TextStyle(
          color: CupoColors.textSecondary,
          fontSize: 14,
          height: 1.5,
        ),
        bodySmall: TextStyle(
          color: CupoColors.textSecondary,
          fontSize: 12,
        ),
      ),
    );
  }
}

/// CupO-X B2 vector mark + wordmark (`Cup` + red `O` + `-X`).
class CupoBrandMark extends StatelessWidget {
  const CupoBrandMark({
    super.key,
    this.logoSize = 30,
    this.showWordmark = true,
    this.fontSize = 18,
  });

  final double logoSize;
  final bool showWordmark;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(logoSize * 0.24),
          child: SvgPicture.asset(
            'assets/logo/cupo_b2.svg',
            width: logoSize,
            height: logoSize,
          ),
        ),
        if (showWordmark) ...[
          const SizedBox(width: 10),
          RichText(
            text: TextSpan(
              style: TextStyle(
                fontSize: fontSize,
                fontWeight: FontWeight.w800,
                letterSpacing: 0.4,
                color: CupoColors.textPrimary,
              ),
              children: const [
                TextSpan(text: 'Cup'),
                TextSpan(
                  text: 'O',
                  style: TextStyle(color: CupoColors.red),
                ),
                TextSpan(
                  text: '-X',
                  style: TextStyle(
                    color: CupoColors.textSecondary,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

String formatPlaybackTime(int milliseconds) {
  if (milliseconds <= 0) return '00:00';
  final totalSeconds = milliseconds ~/ 1000;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  String two(int n) => n.toString().padLeft(2, '0');
  if (hours > 0) {
    return '$hours:${two(minutes)}:${two(seconds)}';
  }
  return '${two(minutes)}:${two(seconds)}';
}

String formatBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var val = bytes.toDouble();
  var idx = 0;
  while (val >= 1024 && idx < units.length - 1) {
    val /= 1024;
    idx++;
  }
  return '${val.toStringAsFixed(val >= 100 ? 0 : 1)} ${units[idx]}';
}
