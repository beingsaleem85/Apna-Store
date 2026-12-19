import 'package:flutter/foundation.dart';

import '../../../../core/services/supabase_seller_service.dart';

/// Customer sign-in is for shopping accounts only. Seller accounts (approved,
/// or with a store application) are turned away with a polite message.
class CustomerAccountCheck {
  CustomerAccountCheck._();

  static const String sellerAccountMessage =
      'This account is registered as a seller, so it can\'t be used to sign in '
      'as a customer. Please use Seller Login, or sign in with a customer account.';

  static bool isSellerRole(String? role) => (role ?? '').trim().toLowerCase() == 'seller';

  /// True when the signed-in account belongs to a seller. Call right after a
  /// successful login. A failed store lookup counts as "not a seller".
  static Future<bool> isSellerAccount(SupabaseSellerService sellers, String? role) async {
    if (isSellerRole(role)) return true;
    try {
      return await sellers.ownsSellerStore();
    } catch (e) {
      debugPrint('Seller store lookup failed: $e');
      return false;
    }
  }
}
