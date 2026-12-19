import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// Stores the Supabase session (access + refresh token) in the platform's
/// encrypted keystore (Android Keystore / iOS Keychain) instead of plain
/// SharedPreferences.
///
/// On first run after upgrading, a session left in SharedPreferences by the
/// default storage is moved here and deleted, so users stay signed in.
///
/// Web has no OS keystore (secure storage on web keeps its key in
/// localStorage too), so on web use the default storage: see [forPlatform].
class SecureSessionStorage extends LocalStorage {
  SecureSessionStorage({
    required this.persistSessionKey,
    FlutterSecureStorage? storage,
  }) : _storage = storage ?? const FlutterSecureStorage();

  final String persistSessionKey;
  final FlutterSecureStorage _storage;

  /// The storage key supabase_flutter uses by default for [supabaseUrl].
  static String defaultKeyFor(String supabaseUrl) =>
      'sb-${Uri.parse(supabaseUrl).host.split('.').first}-auth-token';

  /// Secure storage on Android/iOS/desktop; null on web (keeps the default).
  static LocalStorage? forPlatform(String supabaseUrl) {
    if (kIsWeb) return null;
    return SecureSessionStorage(persistSessionKey: defaultKeyFor(supabaseUrl));
  }

  @override
  Future<void> initialize() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final legacy = prefs.getString(persistSessionKey);
      if (legacy != null) {
        if (!await _storage.containsKey(key: persistSessionKey)) {
          await _storage.write(key: persistSessionKey, value: legacy);
        }
        await prefs.remove(persistSessionKey);
      }
    } catch (e) {
      // Migration is best effort: at worst the user signs in again.
      debugPrint('SecureSessionStorage: legacy session migration skipped ($e)');
    }
  }

  @override
  Future<bool> hasAccessToken() => _storage.containsKey(key: persistSessionKey);

  @override
  Future<String?> accessToken() => _storage.read(key: persistSessionKey);

  @override
  Future<void> removePersistedSession() => _storage.delete(key: persistSessionKey);

  @override
  Future<void> persistSession(String persistSessionString) =>
      _storage.write(key: persistSessionKey, value: persistSessionString);
}
