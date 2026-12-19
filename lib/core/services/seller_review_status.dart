/// Where a seller's store application stands (`seller_stores.kyc_status`).
enum SellerReviewStatus {
  /// No store application for this account.
  none,
  approved,
  pending,
  resubmissionRequired,
  rejected;

  static SellerReviewStatus fromRow(Map<String, dynamic>? row) {
    if (row == null) return SellerReviewStatus.none;
    if (row['is_approved'] == true) return SellerReviewStatus.approved;
    switch ((row['kyc_status'] ?? '').toString().toLowerCase()) {
      case 'approved':
        return SellerReviewStatus.approved;
      case 'rejected':
        return SellerReviewStatus.rejected;
      case 'resubmissionrequired':
        return SellerReviewStatus.resubmissionRequired;
      default:
        return SellerReviewStatus.pending; // 'Pending' or anything unexpected
    }
  }

  /// True while the account can't use the seller dashboard yet.
  bool get isAwaitingApproval =>
      this == SellerReviewStatus.pending ||
      this == SellerReviewStatus.resubmissionRequired ||
      this == SellerReviewStatus.rejected;

  /// Polite message for sign-in, or null when there is nothing to explain.
  String? get signInMessage {
    switch (this) {
      case SellerReviewStatus.pending:
        return 'Thank you for registering! Your seller account is currently under review. '
            'You\'ll be able to sign in once it has been approved.';
      case SellerReviewStatus.resubmissionRequired:
        return 'Your seller application needs a few updates before it can be approved. '
            'Please contact our support team to complete it.';
      case SellerReviewStatus.rejected:
        return 'We\'re sorry, your seller application was not approved. '
            'Please contact our support team for more details.';
      case SellerReviewStatus.none:
      case SellerReviewStatus.approved:
        return null;
    }
  }
}
