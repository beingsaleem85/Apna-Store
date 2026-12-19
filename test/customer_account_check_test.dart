import 'package:apna_store/core/services/supabase_seller_service.dart';
import 'package:apna_store/features/buyer/screens/auth/customer_account_check.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeSellers extends SupabaseSellerService {
  _FakeSellers({this.ownsStore = false, this.fails = false});
  final bool ownsStore;
  final bool fails;

  @override
  Future<bool> ownsSellerStore() async {
    if (fails) throw Exception('network down');
    return ownsStore;
  }
}

void main() {
  test('approved seller (seller role) is declined', () async {
    expect(await CustomerAccountCheck.isSellerAccount(_FakeSellers(), 'seller'), isTrue);
  });

  test('pending seller applicant (buyer role + store) is declined', () async {
    expect(await CustomerAccountCheck.isSellerAccount(_FakeSellers(ownsStore: true), 'buyer'), isTrue);
  });

  test('regular customer is allowed', () async {
    expect(await CustomerAccountCheck.isSellerAccount(_FakeSellers(), 'buyer'), isFalse);
  });

  test('a failed store lookup does not lock customers out', () async {
    expect(await CustomerAccountCheck.isSellerAccount(_FakeSellers(fails: true), 'buyer'), isFalse);
  });

  test('message is polite and points to Seller Login', () {
    expect(CustomerAccountCheck.sellerAccountMessage, contains('Seller Login'));
  });
}
