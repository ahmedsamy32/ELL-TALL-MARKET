import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// تطبيق آمن لـ [LocalStorage] الخاص بـ Supabase باستخدام [FlutterSecureStorage]
/// متوافق مع معيار OWASP MASVS-STORAGE لحماية توكنز الجلسات.
class SecureLocalStorage extends LocalStorage {
  const SecureLocalStorage();

  static const _storage = FlutterSecureStorage(
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock),
  );
  static const _rememberSessionKey = 'auth_remember_session';
  static Future<void> _storageUpdates = Future.value();

  /// Apply the choice before Supabase signs in, including an OAuth redirect.
  Future<void> setRememberSession(bool remember) {
    return _queueUpdate(() async {
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.setBool(_rememberSessionKey, remember)) {
        throw StateError('Unable to save the session preference');
      }
      if (!remember) await _deleteSession();
    });
  }

  Future<bool> _shouldRememberSession() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_rememberSessionKey) ?? true;
  }

  Future<void> _queueUpdate(Future<void> Function() update) {
    final operation = _storageUpdates.then((_) => update());
    _storageUpdates = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  @override
  Future<void> initialize() async {
    // لا يتطلب تهيئة خاصة لـ FlutterSecureStorage
  }

  @override
  Future<bool> hasAccessToken() async {
    try {
      await _storageUpdates;
      if (!await _shouldRememberSession()) return false;
      return await _storage.containsKey(key: supabasePersistSessionKey);
    } catch (_) {
      return false;
    }
  }

  @override
  Future<String?> accessToken() async {
    try {
      await _storageUpdates;
      if (!await _shouldRememberSession()) return null;
      return await _storage.read(key: supabasePersistSessionKey);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> persistSession(String persistSessionString) {
    return _queueUpdate(() async {
      if (!await _shouldRememberSession()) return;
      try {
        await _storage.write(
          key: supabasePersistSessionKey,
          value: persistSessionString,
        );
      } catch (_) {
        debugPrint('SecureLocalStorage: unable to write the session');
      }
    });
  }

  @override
  Future<void> removePersistedSession() => _queueUpdate(_deleteSession);

  Future<void> _deleteSession() async {
    try {
      await _storage.delete(key: supabasePersistSessionKey);
    } catch (_) {
      debugPrint('SecureLocalStorage: unable to remove the session');
    }
  }
}
