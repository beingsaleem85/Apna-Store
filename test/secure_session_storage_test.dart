import 'package:apna_store/core/services/secure_session_storage.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const key = 'sb-abcdefgh-auth-token';

  test('default key matches supabase_flutter naming', () {
    expect(SecureSessionStorage.defaultKeyFor('https://abcdefgh.supabase.co'), key);
  });

  test('moves a legacy SharedPreferences session into secure storage', () async {
    SharedPreferences.setMockInitialValues({key: '{"session":"legacy"}'});
    FlutterSecureStorage.setMockInitialValues({});
    final storage = SecureSessionStorage(persistSessionKey: key);

    await storage.initialize();

    expect(await storage.hasAccessToken(), isTrue);
    expect(await storage.accessToken(), '{"session":"legacy"}');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey(key), isFalse, reason: 'plain-text copy must be deleted');
  });

  test('keeps an existing secure session over a stale legacy one', () async {
    SharedPreferences.setMockInitialValues({key: 'stale'});
    FlutterSecureStorage.setMockInitialValues({key: 'current'});
    final storage = SecureSessionStorage(persistSessionKey: key);

    await storage.initialize();

    expect(await storage.accessToken(), 'current');
    expect((await SharedPreferences.getInstance()).containsKey(key), isFalse);
  });

  test('persist and remove round-trip', () async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final storage = SecureSessionStorage(persistSessionKey: key);
    await storage.initialize();

    expect(await storage.hasAccessToken(), isFalse);
    await storage.persistSession('s1');
    expect(await storage.accessToken(), 's1');
    await storage.removePersistedSession();
    expect(await storage.hasAccessToken(), isFalse);
  });
}
