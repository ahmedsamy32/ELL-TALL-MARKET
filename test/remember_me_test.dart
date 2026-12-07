import 'package:ell_tall_market/core/secure_local_storage.dart';
import 'package:ell_tall_market/providers/supabase_provider.dart';
import 'package:ell_tall_market/screens/auth/login_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const storage = SecureLocalStorage();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  test(
    'remembered sessions can be restored and are cleared on sign out',
    () async {
      await storage.setRememberSession(true);
      await storage.persistSession('session');

      expect(await storage.hasAccessToken(), isTrue);
      expect(await storage.accessToken(), 'session');

      await storage.removePersistedSession();
      expect(await storage.accessToken(), isNull);
    },
  );

  test('opting out clears old sessions and blocks refresh writes', () async {
    final previouslySaved = storage.persistSession('previous session');
    final optingOut = storage.setRememberSession(false);
    final refreshed = storage.persistSession('refreshed session');
    await Future.wait([previouslySaved, optingOut, refreshed]);

    expect(await storage.hasAccessToken(), isFalse);
    expect(await storage.accessToken(), isNull);
    expect(
      await const FlutterSecureStorage().read(key: supabasePersistSessionKey),
      isNull,
    );
  });

  test(
    'a previously saved session is still restored after upgrading',
    () async {
      FlutterSecureStorage.setMockInitialValues({
        supabasePersistSessionKey: 'existing session',
      });

      expect(await storage.accessToken(), 'existing session');
    },
  );

  testWidgets('unchecking remember me clears the saved email', (tester) async {
    SharedPreferences.setMockInitialValues({
      'login_remember_me': true,
      'login_remembered_email': 'customer@example.com',
    });
    await tester.pumpWidget(
      ChangeNotifierProvider(
        create: (_) => SupabaseProvider(),
        child: const MaterialApp(home: LoginScreen()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('customer@example.com'), findsOneWidget);

    final checkboxLabel = find.text('تذكرني');
    await tester.ensureVisible(checkboxLabel);
    await tester.tap(checkboxLabel);
    await tester.pumpAndSettle();

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('login_remember_me'), isFalse);
    expect(prefs.getString('login_remembered_email'), isNull);
  });
}
