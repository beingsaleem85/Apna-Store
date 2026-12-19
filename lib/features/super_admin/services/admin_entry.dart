import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/routes/app_routes.dart';
import 'super_admin_provider.dart';

/// Sends staff to the admin panel from any login form (buyer, seller or
/// admin). The decision uses the role that AppAuthProvider.login() read from
/// the database (`user_roles`), never anything the user typed, and the admin
/// route checks it again before showing the panel.
class AdminEntry {
  AdminEntry._();

  /// Roles that may open the admin panel; same set as the route guard.
  static const Set<String> adminRoles = {'admin', 'superadmin', 'super_admin', 'owner'};

  static bool isAdminRole(String? role) => adminRoles.contains((role ?? '').trim().toLowerCase());

  /// Starts the admin session and opens the panel, clearing the screens
  /// (and any open dialog) behind it.
  static void open(BuildContext context, {required String email, required String role}) {
    Provider.of<SuperAdminProvider>(context, listen: false).initializeAdminSession(
      email: email.trim(),
      backendRole: role.trim().toLowerCase(),
    );
    Navigator.of(context, rootNavigator: true).pushNamedAndRemoveUntil(AppRoutes.superAdmin, (_) => false);
  }
}
