import 'package:flutter/material.dart';

class StellarColors {
  static const bgPrimary = Color(0xFF05060A);
  static const bgSurface = Color(0xFF0E1016);
  static const bgElevated = Color(0xFF161925);

  static const accentBlue = Color(0xFF4A7CFF);
  static const accentPurple = Color(0xFF8B5CF6);

  static const text = Color(0xFFF2F3F7);
  static const textPrimary = Color(0xFFF2F3F7);
  static const textSecondary = Color(0xFF8B8FA3);

  static const success = Color(0xFF34D399);
  static const danger = Color(0xFFF87171);

  static const stellarGradient = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [
      accentBlue,
      accentPurple,
    ],
  );
}

class StellarTheme {
  static ThemeData dark() {
    return ThemeData(
      brightness: Brightness.dark,
      useMaterial3: true,

      scaffoldBackgroundColor: StellarColors.bgPrimary,

      colorScheme: const ColorScheme.dark(
        primary: StellarColors.accentBlue,
        secondary: StellarColors.accentPurple,
        surface: StellarColors.bgSurface,
        error: StellarColors.danger,
      ),

      appBarTheme: const AppBarTheme(
        backgroundColor: StellarColors.bgSurface,
        foregroundColor: StellarColors.textPrimary,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: TextStyle(
          color: StellarColors.textPrimary,
          fontSize: 18,
          fontWeight: FontWeight.w600,
        ),
      ),

      cardTheme: const CardTheme(
        color: StellarColors.bgElevated,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(16)),
        ),
      ),

      inputDecorationTheme: const InputDecorationTheme(
        filled: true,
        fillColor: StellarColors.bgSurface,
        contentPadding: EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.all(Radius.circular(14)),
          borderSide: BorderSide(color: StellarColors.bgElevated),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.all(Radius.circular(14)),
          borderSide: BorderSide(color: StellarColors.bgElevated),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.all(Radius.circular(14)),
          borderSide: BorderSide(color: StellarColors.accentBlue, width: 1.5),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.all(Radius.circular(14)),
          borderSide: BorderSide(color: StellarColors.danger),
        ),
        focusedErrorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.all(Radius.circular(14)),
          borderSide: BorderSide(color: StellarColors.danger, width: 1.5),
        ),
      ),

      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size(48, 48),
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
        ),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          minimumSize: const Size(48, 48),
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(48, 48),
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
          side: const BorderSide(color: StellarColors.bgElevated),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          minimumSize: const Size(48, 48),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
      ),

      dialogTheme: const DialogTheme(
        backgroundColor: StellarColors.bgSurface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(20)),
        ),
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: StellarColors.bgSurface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
      ),
      snackBarTheme: const SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: StellarColors.bgElevated,
        contentTextStyle: TextStyle(color: StellarColors.textPrimary),
        actionTextColor: StellarColors.accentBlue,
      ),

      textTheme: const TextTheme(
        titleLarge: TextStyle(
          color: StellarColors.textPrimary,
          fontSize: 22,
          fontWeight: FontWeight.w700,
        ),
        titleMedium: TextStyle(
          color: StellarColors.textPrimary,
          fontSize: 18,
          fontWeight: FontWeight.w600,
        ),
        titleSmall: TextStyle(
          color: StellarColors.textPrimary,
          fontSize: 16,
          fontWeight: FontWeight.w600,
        ),
        bodyLarge: TextStyle(
          color: StellarColors.text,
          fontSize: 16,
        ),
        bodyMedium: TextStyle(
          color: StellarColors.textSecondary,
          fontSize: 14,
        ),
        bodySmall: TextStyle(
          color: StellarColors.textSecondary,
          fontSize: 12,
        ),
      ),
    );
  }
}
