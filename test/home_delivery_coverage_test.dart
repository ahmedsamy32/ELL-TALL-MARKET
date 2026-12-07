import 'package:ell_tall_market/models/store_model.dart';
import 'package:ell_tall_market/utils/address_utils.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final store = StoreModel(
    id: 'store',
    merchantId: 'merchant',
    name: 'Test store',
    address: 'Test address',
    latitude: 30.5,
    longitude: 32.1,
    deliveryRadiusKm: 3,
    createdAt: DateTime.utc(2026),
  );

  test('same-city addresses outside the store radius are out of range', () {
    expect(
      store.deliveryDistanceKmTo(
        customerLatitude: 30.51,
        customerLongitude: 32.1,
        maxDistanceKm: 15,
      ),
      closeTo(1.11, 0.02),
    );
    expect(
      store.deliveryDistanceKmTo(
        customerLatitude: 30.55,
        customerLongitude: 32.1,
        maxDistanceKm: 15,
      ),
      isNull,
    );
    expect(
      store
          .copyWith(deliveryRadiusKm: 25)
          .deliveryDistanceKmTo(
            customerLatitude: 30.65,
            customerLongitude: 32.1,
            maxDistanceKm: 15,
          ),
      isNull,
    );
  });

  test('a paused restaurant cannot accept orders while open', () {
    final kitchen = store.copyWith(fulfillmentType: 'restaurant');
    expect(kitchen.canAcceptOrders, isTrue);
    expect(kitchen.copyWith(isAcceptingOrders: false).canAcceptOrders, isFalse);
    expect(kitchen.copyWith(isOpen: false).canAcceptOrders, isFalse);
    expect(store.copyWith(isActive: false).canAcceptOrders, isFalse);
  });

  test('delivery area matches only the normalized city and governorate', () {
    expect(
      AddressUtils.matchesDeliveryArea(
        city: 'مدينة التل الكبير',
        governorate: 'محافظة الإسماعيلية',
        storeCity: 'التل الكبير',
        storeGovernorate: 'الاسماعيلية',
      ),
      isTrue,
    );
    expect(
      AddressUtils.matchesDeliveryArea(
        city: 'التل الكبير',
        governorate: 'الإسماعيلية',
        storeCity: 'التل الكبير',
        storeGovernorate: 'الشرقية',
      ),
      isFalse,
    );
  });
}
