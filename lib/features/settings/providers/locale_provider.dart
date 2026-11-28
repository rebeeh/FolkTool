import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../../core/providers/safe_change_notifier.dart';

class LocaleProvider extends ChangeNotifier with SafeChangeNotifierMixin {
  static const String _localeKey = 'locale';

  Locale _locale = const Locale('zh');
  bool _hasExplicitSelection = false;

  Locale get locale => _locale;

  bool get isZh => _locale.languageCode == 'zh';

  LocaleProvider() {
    _loadLocale();
  }

  Future<void> _loadLocale() async {
    final prefs = await SharedPreferences.getInstance();
    if (_hasExplicitSelection || isDisposed) return;
    final localeCode = prefs.getString(_localeKey);

    if (localeCode == 'zh' || localeCode == 'en') {
      _locale = Locale(localeCode!);
    } else {
      final sysCode = PlatformDispatcher.instance.locale.languageCode;
      _locale = (sysCode == 'zh' || sysCode == 'en')
          ? Locale(sysCode)
          : const Locale('zh');
    }
    notifyListeners();
  }

  Future<void> setLocale(String languageCode) async {
    final normalized = (languageCode == 'zh' || languageCode == 'en')
        ? languageCode
        : 'zh';
    _hasExplicitSelection = true;
    _locale = Locale(normalized);
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_localeKey, normalized);
  }

  Future<void> toggleLanguage() async {
    final newLanguageCode = isZh ? 'en' : 'zh';
    await setLocale(newLanguageCode);
  }
}