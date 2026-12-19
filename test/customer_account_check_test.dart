import 'package:apna_store/core/services/supabase_seller_service.dart';
import 'package:apna_store/features/buyer/screens/auth/customer_account_check.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeSellers extends SupabaseSellerService {
  _FakeSellers([this.status = SellerReviewStatus.none, this.fails = false]);
  final SellerReviewStatus status;
  final bool fails;

  @override
  Future<SellerReviewStatus> myStoreReviewStatus() async {
    if (fails) throw Exception('network down');
    return status;
  }
}

void main() {
  group('SellerReviewStatus.fromRow', () {
    test('maps database rows', () {
      expect(SellerReviewStatus.fromRow(null), SellerReviewStatus.none);
      expect(SellerReviewStatus.fromRow({'is_approved': true, 'kyc_status': 'Pending'}), SellerReviewStatus.approved);
      expect(SellerReviewStatus.fromRow({'is_approved': false, 'kyc_status': 'Pending'}), SellerReviewStatus.pending);
      expect(SellerReviewStatus.fromRow({'is_approved': false, 'kyc_status': 'Rejected'}), SellerReviewStatus.rejected);
      expect(SellerReviewStatus.fromRow({'is_approved': false, 'kyc_status': 'ResubmissionRequired'}),
          SellerReviewStatus.resubmissionRequired);
    });

    test('each awaiting state has its own polite message', () {
      expect(SellerReviewStatus.pending.signInMessage, contains('under review'));
      expect(SellerReviewStatus.resubmissionRequired.signInMessage, contains('updates'));
      expect(SellerReviewStatus.rejected.signInMessage, contains('not approved'));
      expect(SellerReviewStatus.approved.signInMessage, isNull);
      expect(SellerReviewStatus.none.signInMessage, isNull);
    });
  });

  group('CustomerAccountCheck.declineMessage', () {
    test('pending seller sees "under review"', () async {
      final m = await CustomerAccountCheck.declineMessage(_FakeSellers(SellerReviewStatus.pending), 'buyer');
      expect(m, SellerReviewStatus.pending.signInMessage);
    });

    test('rejected applicant is told it was not approved', () async {
      final m = await CustomerAccountCheck.declineMessage(_FakeSellers(SellerReviewStatus.rejected), 'buyer');
      expect(m, SellerReviewStatus.rejected.signInMessage);
    });

    test('approved seller is pointed to Seller Login', () async {
      final m = await CustomerAccountCheck.declineMessage(_FakeSellers(SellerReviewStatus.approved), 'seller');
      expect(m, CustomerAccountCheck.sellerAccountMessage);
    });

    test('seller role without a store row is still declined', () async {
      final m = await CustomerAccountCheck.declineMessage(_FakeSellers(), 'seller');
      expect(m, CustomerAccountCheck.sellerAccountMessage);
    });

    test('regular customer is allowed', () async {
      expect(await CustomerAccountCheck.declineMessage(_FakeSellers(), 'buyer'), isNull);
    });

    test('a failed store lookup does not lock customers out', () async {
      expect(await CustomerAccountCheck.declineMessage(_FakeSellers(SellerReviewStatus.none, true), 'buyer'), isNull);
    });
  });
}
