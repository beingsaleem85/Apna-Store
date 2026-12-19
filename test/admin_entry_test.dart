import 'package:apna_store/core/routes/app_routes.dart';
import 'package:apna_store/features/super_admin/services/admin_entry.dart';
import 'package:apna_store/features/super_admin/services/super_admin_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  group('AdminEntry.isAdminRole', () {
    test('admin roles open the panel', () {
      for (final r in ['owner', 'super_admin', 'superadmin', 'admin', ' OWNER ']) {
        expect(AdminEntry.isAdminRole(r), isTrue, reason: r);
      }
    });

    test('customers, sellers and unknown roles do not', () {
      for (final r in ['buyer', 'seller', '', 'administrator', null]) {
        expect(AdminEntry.isAdminRole(r), isFalse, reason: '$r');
      }
    });
  });

  testWidgets('open() starts the admin session and replaces the whole stack', (tester) async {
    final admin = SuperAdminProvider();
    final pushed = <String?>[];

    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: admin,
      child: MaterialApp(
        onGenerateRoute: (settings) {
          pushed.add(settings.name);
          if (settings.name == AppRoutes.superAdmin) {
            return MaterialPageRoute(settings: settings, builder: (_) => const Text('ADMIN PANEL'));
          }
          return MaterialPageRoute(
            settings: settings,
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (dialogContext) => TextButton(
                    onPressed: () => AdminEntry.open(dialogContext, email: 'boss@example.com', role: 'Owner'),
                    child: const Text('LOGIN IN DIALOG'),
                  ),
                ),
                child: const Text('OPEN DIALOG'),
              ),
            ),
          );
        },
      ),
    ));

    await tester.tap(find.text('OPEN DIALOG'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('LOGIN IN DIALOG'));
    await tester.pumpAndSettle();

    expect(find.text('ADMIN PANEL'), findsOneWidget);
    expect(find.text('LOGIN IN DIALOG'), findsNothing, reason: 'dialog is closed');
    expect(find.text('OPEN DIALOG'), findsNothing, reason: 'store screen is removed');
    expect(pushed.last, AppRoutes.superAdmin);
    expect(admin.isLoggedIn, isTrue);
    expect(admin.adminEmail, 'boss@example.com');
  });
}
