import 'package:ell_tall_market/models/product_model.dart';
import 'package:ell_tall_market/screens/merchant/restaurant_menu_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final products = [
    ProductModel(
      id: 'burger',
      storeId: 'restaurant',
      sectionId: 'meals',
      name: 'برجر',
      description: 'مع بطاطس',
      price: 80,
      createdAt: DateTime.utc(2026),
    ),
    ProductModel(
      id: 'juice',
      storeId: 'restaurant',
      sectionId: 'drinks',
      name: 'عصير',
      price: 30,
      inStock: false,
      createdAt: DateTime.utc(2026),
    ),
    ProductModel(
      id: 'draft',
      storeId: 'restaurant',
      sectionId: 'meals',
      name: 'صنف غير منشور',
      price: 45,
      isActive: false,
      reviewStatus: 'pending',
      createdAt: DateTime.utc(2026),
    ),
  ];

  Widget menu({
    ValueChanged<bool>? onToggleAcceptingOrders,
    Future<void> Function(ProductModel, bool)? onToggleStock,
  }) {
    return MaterialApp(
      home: Scaffold(
        body: RestaurantMenuTabView(
          isAcceptingOrders: true,
          isUpdatingStore: false,
          products: products,
          sections: const {'meals': 'وجبات', 'drinks': 'مشروبات'},
          isLoading: false,
          loadFailed: false,
          updatingProducts: const {},
          onToggleAcceptingOrders: onToggleAcceptingOrders ?? (_) {},
          onAddProduct: () {},
          onEditProduct: (_) {},
          onDeleteProduct: (_) {},
          onToggleProductStock: onToggleStock ?? (_, _) async {},
          onRefresh: () async {},
        ),
      ),
    );
  }

  testWidgets('search and section filters combine with the menu counts', (
    tester,
  ) async {
    await tester.pumpWidget(menu());
    expect(find.text('الكل (3)'), findsOneWidget);
    expect(find.text('متاح (1)'), findsOneWidget);
    expect(find.text('نفد اليوم (1)'), findsOneWidget);

    await tester.tap(find.text('مشروبات'));
    await tester.pumpAndSettle();
    expect(find.text('عصير'), findsOneWidget);
    expect(find.text('برجر'), findsNothing);

    await tester.enterText(find.byType(TextField), 'بطاطس');
    await tester.pumpAndSettle();
    expect(find.text('لا توجد أصناف مطابقة للعرض'), findsOneWidget);

    await tester.tap(find.text('متاح (1)'));
    await tester.pumpAndSettle();
    expect(find.text('برجر'), findsOneWidget);
    expect(find.text('صنف غير منشور'), findsNothing);
  });

  testWidgets(
    'mobile layout dispatches kitchen and product actions separately',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(340, 640);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      bool? acceptance;
      (String, bool)? availability;

      await tester.pumpWidget(
        menu(
          onToggleAcceptingOrders: (value) => acceptance = value,
          onToggleStock: (product, value) async {
            availability = (product.id, value);
          },
        ),
      );
      await tester.tap(find.byType(SwitchListTile));
      expect(acceptance, isFalse);

      final stockSwitch = find.descendant(
        of: find.byKey(const ValueKey('burger')),
        matching: find.byType(Switch),
      );
      await tester.tap(stockSwitch);
      expect(availability, ('burger', false));
      expect(tester.takeException(), isNull);
    },
  );
}
