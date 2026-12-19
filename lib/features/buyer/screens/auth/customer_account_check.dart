import 'package:flutter/foundation.dart';

import '../../../../core/services/supabase_seller_service.dart';

/// Customer sign-in is for shopping accounts only. Seller accounts are turned
/// away with a polite message: applicants see where their review stands,
/// approved sellers are pointed to Seller Login.
class CustomerAccountCheck {
  CustomerAccountCheck._();

  static const String sellerAccountMessage =
      'This account is registered as a seller, so it can\'t be used to sign in '
      'as a customer. Please use Seller Login, or sign in with a customer account.';

  static bool isSellerRole(String? role) => (role ?? '').trim().toLowerCase() == 'seller';

  /// Review state of the signed-in account's store; a failed lookup counts as
  /// "no store" so customers are never locked out by a network error.
  static Future<SellerReviewStatus> reviewStatus(SupabaseSellerService sellers) async {
    try {
      return await sellers.myStoreReviewStatus();
    } catch (e) {
      debugPrint('Seller store lookup failed: $e');
      return SellerReviewStatus.none;
    }
  }

  /// The message to decline this account with, or null for a customer.
  /// Call right after a successful login.
  static Future<String?> declineMessage(SupabaseSellerService sellers, String? role) async {
    final status = await reviewStatus(sellers);
    if (status.isAwaitingApproval) return status.signInMessage;
    if (isSellerRole(role) || status == SellerReviewStatus.approved) return sellerAccountMessage;
    return null;
  }
}
