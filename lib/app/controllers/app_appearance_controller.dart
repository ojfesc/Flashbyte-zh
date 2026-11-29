import 'package:dynamic_color/dynamic_color.dart';
import 'package:flashbyte/app/app_settings.dart';
import 'package:flutter/material.dart';

class AppAppearanceController extends ChangeNotifier {
  AppAppearanceController._();

  static final AppAppearanceController instance = AppAppearanceController._();

  bool _useDynamicColors = false;
  String _primaryColorName = AppSettings.defaultPrimaryColorName;
  ThemeMode _themeMode = ThemeMode.system;
  bool _isLoaded = false;

  static const Color _amoledWhite = Color(0xFFFAFAFA);

  bool get isLoaded => _isLoaded;
  bool get useDynamicColors => _useDynamicColors;
  String get primaryColorName => _primaryColorName;
  ThemeMode get themeMode => _themeMode;

  /// AMOLED renders dark without overwriting the saved theme mode.
  ThemeMode get effectiveThemeMode =>
      isAmoled ? ThemeMode.dark : _themeMode;
  bool get isAmoled => _primaryColorName == 'amoled';
  MaterialColor get seedColor =>
      AppSettings.getPrimaryColorByName(_primaryColorName);

  Future<void> load() async {
    _useDynamicColors = await AppSettings.getDynamicColorsEnabled();
    _primaryColorName = await AppSettings.getPrimaryColorName();
    _themeMode = _parseThemeMode(await AppSettings.getThemeMode());
    _isLoaded = true;
    notifyListeners();
  }

  Future<void> setUseDynamicColors(bool value) async {
    _useDynamicColors = value;
    await AppSettings.setDynamicColorsEnabled(value);
    notifyListeners();
  }

  Future<void> setPrimaryColorName(String colorName) async {
    if (!AppSettings.primaryColorOptions.containsKey(colorName)) {
      return;
    }
    _primaryColorName = colorName;
    await AppSettings.setPrimaryColorName(colorName);
    notifyListeners();
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    _themeMode = mode;
    await AppSettings.setThemeMode(mode.name);
    notifyListeners();
  }

  static ThemeMode _parseThemeMode(String value) {
    return switch (value) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
  }

  ThemeData buildTheme({
    required Brightness brightness,
    required ColorScheme? dynamicScheme,
  }) {
    if (isAmoled && brightness == Brightness.dark) {
      return _buildAmoledTheme();
    }

    final seedColor = AppSettings.getPrimaryColorByName(_primaryColorName);

    final scheme = _useDynamicColors && dynamicScheme != null
        ? dynamicScheme
        : ColorScheme.fromSeed(seedColor: seedColor, brightness: brightness);

    final harmonizedScheme = scheme.harmonized();

    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: harmonizedScheme,
      scaffoldBackgroundColor: harmonizedScheme.surface,
      canvasColor: harmonizedScheme.surface,
    );
  }

  /// Pure monochrome AMOLED theme: black, near-white, and grey only.
  /// No hue — zero saturation. Primary accent uses the AMOLED white.
  ThemeData _buildAmoledTheme() {
    final amoledScheme =
        ColorScheme.fromSeed(
          seedColor: const Color(0xFF8A8A8A),
          brightness: Brightness.dark,
        ).copyWith(
          primary: _amoledWhite,
          onPrimary: const Color(0xFF000000),
          primaryContainer: const Color(0xFF1A1A1A),
          onPrimaryContainer: _amoledWhite,
          secondary: const Color(0xFFB3B3B3),
          onSecondary: const Color(0xFF000000),
          secondaryContainer: const Color(0xFF2A2A2A),
          onSecondaryContainer: _amoledWhite,
          tertiary: const Color(0xFF8A8A8A),
          onTertiary: const Color(0xFF000000),
          tertiaryContainer: const Color(0xFF1F1F1F),
          onTertiaryContainer: _amoledWhite,
          error: const Color(0xFFFFB4AB),
          onError: const Color(0xFF690005),
          errorContainer: const Color(0xFF93000A),
          onErrorContainer: const Color(0xFFFFDAD6),
          surface: const Color(0xFF000000),
          onSurface: _amoledWhite,
          onSurfaceVariant: const Color(0xFF9E9E9E),
          outline: const Color(0xFF8A8A8A),
          outlineVariant: const Color(0xFF4A4A4A),
          shadow: const Color(0xFF000000),
          scrim: const Color(0xFF000000),
          inverseSurface: _amoledWhite,
          onInverseSurface: const Color(0xFF1A1A1A),
          surfaceContainerLowest: const Color(0xFF000000),
          surfaceContainerLow: const Color(0xFF111111),
          surfaceContainer: const Color(0xFF1E1E1E),
          surfaceContainerHigh: const Color(0xFF2E2E2E),
          surfaceContainerHighest: const Color(0xFF383838),
          surfaceBright: const Color(0xFF1A1A1A),
          primaryFixed: _amoledWhite,
          onPrimaryFixed: const Color(0xFF000000),
          primaryFixedDim: const Color(0xFFC8C8C8),
          onPrimaryFixedVariant: const Color(0xFF1A1A1A),
          secondaryFixed: _amoledWhite,
          onSecondaryFixed: const Color(0xFF000000),
          secondaryFixedDim: const Color(0xFFB3B3B3),
          onSecondaryFixedVariant: const Color(0xFF2A2A2A),
          surfaceDim: const Color(0xFF000000),
        );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: amoledScheme,
      scaffoldBackgroundColor: const Color(0xFF000000),
      canvasColor: const Color(0xFF000000),
    );
  }
}
