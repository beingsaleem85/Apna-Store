import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:apna_store/core/constants/theme.dart';
import 'package:apna_store/core/controllers/cart_controller.dart';
import 'package:apna_store/core/controllers/catalog_controller.dart';
import 'package:apna_store/core/controllers/orders_controller.dart';
import 'package:apna_store/core/controllers/seller_controller.dart';
import 'package:apna_store/core/services/app_auth_provider.dart';
import 'package:apna_store/core/services/app_state_provider.dart';
import 'package:apna_store/core/services/supabase_seller_service.dart';
import 'package:apna_store/core/services/supabase_service.dart';
import 'package:apna_store/features/buyer/screens/address/buyer_address_location_screen.dart';
import 'package:apna_store/features/buyer/screens/ai/buyer_ai_copilot_screen.dart';
import 'package:apna_store/features/buyer/screens/all_recommended_screen.dart';
import 'package:apna_store/features/buyer/screens/auth/buyer_auth_onboarding_screen.dart';
import 'package:apna_store/features/buyer/screens/auth/buyer_onboarding_carousel_screen.dart';
import 'package:apna_store/features/buyer/screens/auth/customer_auth_dialog.dart';
import 'package:apna_store/features/buyer/screens/b2b/buyer_b2b_digital_screen.dart';
import 'package:apna_store/features/buyer/screens/buyer_dashboard.dart';
import 'package:apna_store/features/buyer/screens/buyer_splash_screen.dart';
import 'package:apna_store/features/buyer/screens/campaigns/buyer_campaign_vouchers_screen.dart';
import 'package:apna_store/features/buyer/screens/cart/buyer_cart_checkout_screen.dart';
import 'package:apna_store/features/buyer/screens/category_products_screen.dart';
import 'package:apna_store/features/buyer/screens/chat/buyer_chat_qa_screen.dart';
import 'package:apna_store/features/buyer/screens/checkout/buyer_checkout_screen.dart';
import 'package:apna_store/features/buyer/screens/checkout/buyer_order_success_screen.dart';
import 'package:apna_store/features/buyer/screens/home/buyer_dynamic_home_screen.dart';
import 'package:apna_store/features/buyer/screens/orders/buyer_order_tracking_screen.dart';
import 'package:apna_store/features/buyer/screens/product_details_screen.dart';
import 'package:apna_store/features/buyer/screens/returns/buyer_returns_claims_screen.dart';
import 'package:apna_store/features/buyer/screens/reviews/buyer_product_reviews_screen.dart';
import 'package:apna_store/features/buyer/screens/rewards/buyer_rewards_loyalty_screen.dart';
import 'package:apna_store/features/buyer/screens/search/buyer_search_filter_screen.dart';
import 'package:apna_store/features/buyer/screens/wallet/buyer_wallet_bnpl_screen.dart';
import 'package:apna_store/features/buyer/screens/wishlist/buyer_wishlist_gifting_screen.dart';
import 'package:apna_store/features/buyer/widgets/dashboard/buyer_auth_dialog.dart';
import 'package:apna_store/features/seller/screens/seller_landing_page.dart';
import 'package:apna_store/features/super_admin/screens/admin_shell.dart';
import 'package:apna_store/features/super_admin/screens/dashboard/executive_dashboard_screen.dart';
import 'package:apna_store/features/super_admin/services/super_admin_provider.dart';

class _TestHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return super.createHttpClient(context);
  }
}

Widget _wrapWithProviders(Widget child) {
  final authProvider = AppAuthProvider();
  final supabaseService = SupabaseService();
  final sellerService = SupabaseSellerService();
  final catalog = CatalogController();
  final cart = CartController();
  final orders = OrdersController();
  final seller = SellerController();
  final appState = AppStateProvider(
    catalogController: catalog,
    cartController: cart,
    ordersController: orders,
    sellerController: seller,
  );
  final sampleProduct = AppProduct(
    id: 'test_prod_1',
    sellerId: 'seller_1',
    name: 'Wireless Noise Cancelling Bluetooth Headphones Pro Edition',
    price: '4500',
    rating: '4.8',
    description: 'High quality audio product',
    imageUrl: 'https://example.com/test.jpg',
    category: 'Electronics',
    variations: [],
    wholesalePrices: {},
  );
  cart.addToCart(sampleProduct);
  final superAdmin = SuperAdminProvider();

  return MultiProvider(
    providers: [
      ChangeNotifierProvider.value(value: authProvider),
      ChangeNotifierProvider.value(value: supabaseService),
      ChangeNotifierProvider.value(value: sellerService),
      ChangeNotifierProvider.value(value: catalog),
      ChangeNotifierProvider.value(value: cart),
      ChangeNotifierProvider.value(value: orders),
      ChangeNotifierProvider.value(value: seller),
      ChangeNotifierProvider.value(value: appState),
      ChangeNotifierProvider.value(value: superAdmin),
    ],
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: AppTheme.darkTheme,
      home: child,
    ),
  );
}

Future<void> _pumpAndVerifyNoOverflow(
  WidgetTester tester,
  Widget screen,
  Size viewportSize,
  String screenLabel,
) async {
  tester.view.physicalSize = viewportSize;
  tester.view.devicePixelRatio = 1.0;

  final layoutErrors = <String>[];
  final originalOnError = FlutterError.onError;
  FlutterError.onError = (FlutterErrorDetails details) {
    final msg = details.exceptionAsString();
    final isNoise = msg.contains('NetworkImageLoadException') ||
        msg.contains('HTTP request failed') ||
        msg.contains('ClientException') ||
        msg.contains('SocketException') ||
        msg.contains('statusCode: 400') ||
        msg.contains('setState() or markNeedsBuild() called during build') ||
        msg.contains('ListTile background color or ink splashes');
    if (!isNoise) {
      String overflowSnippet = '';
      try {
        for (final node in details.informationCollector?.call() ?? const Iterable<DiagnosticsNode>.empty()) {
          if (node.value is RenderObject) {
            final ro = node.value as RenderObject;
            final creator = (ro.debugCreator as dynamic)?.element as Element?;
            if (creator != null) {
              final texts = <String>[];
              void walk(Element e) {
                if (e.widget is Text) texts.add((e.widget as Text).data ?? '');
                e.visitChildren(walk);
              }
              creator.visitChildren(walk);
              overflowSnippet = '\n  Overflowing Texts: ${texts.where((t) => t.isNotEmpty).join(" | ")}';
              break;
            }
          }
        }
      } catch (_) {}
      layoutErrors.add('$screenLabel @ ${viewportSize.width.toInt()}x${viewportSize.height.toInt()}: $msg$overflowSnippet');
    }
  };

  try {
    await tester.pumpWidget(_wrapWithProviders(screen));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 200));
  } finally {
    FlutterError.onError = originalOnError;
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  }

  expect(layoutErrors, isEmpty, reason: layoutErrors.join('\n'));
}

void main() {
  HttpOverrides.global = _TestHttpOverrides();

  const viewports = <Size>[
    Size(320, 640),
    Size(375, 812),
    Size(768, 1024),
    Size(1440, 900),
  ];

  final screens = <String, Widget Function()>{
    'BuyerDashboard': () => const BuyerDashboard(),
    'CategoryProductsScreen': () => const CategoryProductsScreen(),
    'ProductDetailsScreen': () => const ProductDetailsScreen(),
    'AllRecommendedScreen': () => const AllRecommendedScreen(),
    'BuyerCartCheckoutScreen': () => const BuyerCartCheckoutScreen(),
    'BuyerCheckoutScreen': () => const BuyerCheckoutScreen(),
    'BuyerAddressLocationScreen': () => const BuyerAddressLocationScreen(),
    'BuyerDynamicHomeScreen': () => const BuyerDynamicHomeScreen(),
    'BuyerSearchFilterScreen': () => const BuyerSearchFilterScreen(),
    'BuyerB2bDigitalScreen': () => const BuyerB2bDigitalScreen(),
    'BuyerCampaignVouchersScreen': () => const BuyerCampaignVouchersScreen(),
    'BuyerChatQaScreen': () => const BuyerChatQaScreen(),
    'BuyerOrderTrackingScreen': () => const BuyerOrderTrackingScreen(),
    'BuyerReturnsClaimsScreen': () => const BuyerReturnsClaimsScreen(),
    'BuyerProductReviewsScreen': () => const BuyerProductReviewsScreen(),
    'BuyerRewardsLoyaltyScreen': () => const BuyerRewardsLoyaltyScreen(),
    'BuyerWalletBnplScreen': () => const BuyerWalletBnplScreen(),
    'BuyerWishlistGiftingScreen': () => const BuyerWishlistGiftingScreen(),
    'BuyerOrderSuccessScreen': () => const BuyerOrderSuccessScreen(),
    'BuyerAiCopilotScreen': () => const BuyerAiCopilotScreen(),
    'BuyerAuthOnboardingScreen': () => const BuyerAuthOnboardingScreen(),
    'BuyerOnboardingCarouselScreen': () => const BuyerOnboardingCarouselScreen(),
    'BuyerSplashScreen': () => const BuyerSplashScreen(),
    'CustomerAuthDialog': () => const CustomerAuthDialog(),
    'CustomerAuthDialogContent': () => CustomerAuthDialogContent(onAuthSuccess: () {}),
    'SellerLandingPage': () => const SellerLandingPage(),
    'ExecutiveDashboardScreen': () => const Scaffold(body: ExecutiveDashboardScreen()),
    'SuperAdminShell': () => const SuperAdminShell(),
  };

  for (final entry in screens.entries) {
    testWidgets('${entry.key} renders without overflow across all device viewports', (tester) async {
      for (final size in viewports) {
        await _pumpAndVerifyNoOverflow(tester, entry.value(), size, entry.key);
      }
    });
  }
}
