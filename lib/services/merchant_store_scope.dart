import 'package:ell_tall_market/models/order_enums.dart';
import 'package:ell_tall_market/models/order_model.dart' hide OrderStatus;
import 'package:ell_tall_market/models/product_model.dart';
import 'package:ell_tall_market/models/store_model.dart';
import 'package:ell_tall_market/core/logger.dart';
import 'package:ell_tall_market/services/notification_service.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// Store ownership is resolved from Supabase Auth for every merchant entry point.
class MerchantStoreScope {
  const MerchantStoreScope._(this.store, this._userId, this.usesFoodDashboard);

  final StoreModel store;
  final String _userId;
  final bool usesFoodDashboard;

  static final _categoryIdPattern = RegExp(
    r'^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$',
    caseSensitive: false,
  );
  static const _foodCategoryNames = {
    'restaurant',
    'restaurants',
    'restaurant menu',
    'cafe',
    'cafes',
    'coffee shop',
    'local cafe',
    'restaurants cafes',
    'restaurants and cafes',
    'restaurant cafe',
    'restaurant and cafe',
    'restaurants food',
    'restaurants and food',
    'restaurant food',
    'restaurant and food',
    'مطعم',
    'مطاعم',
    'المطاعم',
    'مطاعم واطعمة',
    'المطاعم والاطعمة',
    'مطاعم ومقاهي',
    'مطاعم و مقاهي',
    'المطاعم والمقاهي',
    'مطعم ومقهى',
    'مقهى',
    'مقهي',
    'مقاهي',
    'المقاهي',
    'كافيه',
    'كافيهات',
    'الكافيهات',
    'مطاعم وكافيهات',
    'المطاعم والكافيهات',
    'كوفي شوب',
  };

  static const int lowStockThreshold = 5;

  String get storeId => store.id;
  bool get isRestaurant => store.isRestaurant;

  bool get isCurrent =>
      Supabase.instance.client.auth.currentUser?.id == _userId;

  void check({String? storeId}) {
    if (!isCurrent || (storeId != null && storeId != this.storeId)) {
      throw StateError('هذا المتجر غير مرتبط بحساب التاجر الحالي.');
    }
  }

  static Future<MerchantStoreScope?> resolve({String? storeId}) async {
    final client = Supabase.instance.client;
    final userId = client.auth.currentUser?.id;
    if (userId == null) return null;

    var query = client.from('stores').select().eq('merchant_id', userId);
    if (storeId != null) query = query.eq('id', storeId);
    final row = await query
        .order('created_at', ascending: true)
        .order('id', ascending: true)
        .limit(1)
        .maybeSingle();
    if (row == null || client.auth.currentUser?.id != userId) return null;
    final store = StoreModel.fromSupabaseMap(row);
    if (!store.isRestaurant && !store.isWarehouseSupplier) {
      throw StateError('نوع تشغيل هذا المتجر غير مدعوم.');
    }
    // Category aliases affect the dashboard layout only. Kitchen and catalog
    // permissions still require the actual restaurant fulfillment mode.
    final usesFoodDashboard =
        store.isRestaurant ||
        await _isFoodStoreCategory(client, store.category);
    if (client.auth.currentUser?.id != userId) return null;
    return MerchantStoreScope._(store, userId, usesFoodDashboard);
  }

  static bool _isFoodCategoryName(String? name) {
    final normalized = (name ?? '')
        .toLowerCase()
        .replaceAll('é', 'e')
        .replaceAll(RegExp(r'[أإآ]'), 'ا')
        .replaceAll(RegExp(r'[\u064b-\u065f\u0670\u0640]'), '')
        .replaceAll(RegExp(r'[-_/&]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return _foodCategoryNames.contains(normalized);
  }

  static Future<bool> _isFoodStoreCategory(
    SupabaseClient client,
    String? rawCategory,
  ) async {
    final category = rawCategory?.trim() ?? '';
    if (_isFoodCategoryName(category)) return true;
    if (!_categoryIdPattern.hasMatch(category)) return false;

    try {
      final row = await client
          .from('categories')
          .select('name, icon')
          .eq('id', category)
          .maybeSingle();
      return _isFoodCategoryName(row?['name'] as String?) ||
          _isFoodCategoryName(row?['icon'] as String?);
    } on PostgrestException catch (error) {
      AppLogger.warning('تعذر التحقق من فئة المتجر', error);
      return false;
    }
  }

  static Future<MerchantStoreScope> require({String? storeId}) async {
    final scope = await resolve(storeId: storeId);
    if (scope == null) {
      throw StateError('لم يتم العثور على متجر مرتبط بحسابك.');
    }
    return scope;
  }

  Future<MerchantDashboardSummary> fetchSummary() async {
    check();
    final result = await Supabase.instance.client.rpc(
      isRestaurant ? 'merchant_restaurant_summary' : 'merchant_fbs_summary',
      params: {'p_store_id': storeId},
    );
    check();
    final data = result as Map<String, dynamic>;
    return MerchantDashboardSummary(
      totalProductSales: (data['total_product_sales'] as num?)?.toDouble() ?? 0,
      todayOrders: (data['today_orders'] as num?)?.toInt() ?? 0,
      todaySales: (data['today_sales'] as num?)?.toDouble() ?? 0,
      availableMenuItems: (data['available_menu_items'] as num?)?.toInt() ?? 0,
      netPayout: (data['net_payout'] as num).toDouble(),
      warehouseItems: (data['warehouse_items'] as num?)?.toInt() ?? 0,
      lowStockItems: (data['low_stock_items'] as num?)?.toInt() ?? 0,
    );
  }

  Future<StoreModel> setAcceptingOrders(bool accepting) async {
    checkRestaurant();
    final row = await Supabase.instance.client
        .from('stores')
        .update({'is_accepting_orders': accepting})
        .eq('id', storeId)
        .eq('merchant_id', _userId)
        .eq('fulfillment_type', 'restaurant')
        .select()
        .single();
    check();
    return StoreModel.fromSupabaseMap(row);
  }

  void checkRestaurant({String? storeId}) {
    check(storeId: storeId);
    if (!isRestaurant) {
      throw StateError('هذا الإجراء متاح للمطاعم فقط.');
    }
  }

  static OrderStatus? nextKitchenStatus(OrderStatus status) => switch (status) {
    OrderStatus.pending || OrderStatus.confirmed => OrderStatus.preparing,
    OrderStatus.preparing => OrderStatus.ready,
    _ => null,
  };

  Future<void> advanceKitchenOrder(OrderModel order) async {
    final next = nextKitchenStatus(order.status);
    if (next == null) {
      throw StateError('الطلب غير جاهز للانتقال إلى الحالة التالية.');
    }
    await _setKitchenOrderStatus(order, next);
    if (next == OrderStatus.ready && store.usesPlatformDelivery) {
      await NotificationServiceEnhanced.instance.notifyCaptainsOfAvailableOrder(
        orderId: order.id,
        storeId: storeId,
        storeName: store.name,
        totalAmount: order.totalAmount,
        deliveryFee: order.deliveryFee,
      );
    }
  }

  Future<void> rejectKitchenOrder(OrderModel order) async {
    if (order.status != OrderStatus.pending || order.captainId != null) {
      throw StateError('يمكن رفض الطلبات الجديدة قبل إسنادها فقط.');
    }
    await _setKitchenOrderStatus(order, OrderStatus.cancelled);
  }

  Future<void> _setKitchenOrderStatus(
    OrderModel order,
    OrderStatus next,
  ) async {
    checkRestaurant(storeId: order.storeId);
    if (order.items.isEmpty) {
      throw StateError('انتظر وصول أصناف الطلب قبل تغيير حالته.');
    }
    final updated = await Supabase.instance.client
        .from('orders')
        .update({'status': next.value})
        .eq('id', order.id)
        .eq('store_id', storeId)
        .eq('status', order.status.value)
        .select('id')
        .maybeSingle();
    check();
    if (updated == null) {
      throw StateError('تغيّرت حالة الطلب. حدّث القائمة وحاول مرة أخرى.');
    }
  }

  Future<ProductModel> setMenuAvailability(
    String productId,
    bool available, {
    bool publish = false,
  }) async {
    checkRestaurant();
    final shouldPublish = available && publish;
    var query = Supabase.instance.client
        .from('products')
        .update({'in_stock': available, if (shouldPublish) 'is_active': true})
        .eq('id', productId)
        .eq('store_id', storeId);
    if (shouldPublish) query = query.eq('review_status', 'approved');
    final row = await query.select('*, stores(fulfillment_type)').single();
    check();
    return ProductModel.fromMap(row);
  }

  Future<List<ProductModel>> fetchMenuPage({
    required int offset,
    required int pageSize,
  }) async {
    checkRestaurant();
    final rows = await Supabase.instance.client
        .from('products')
        .select('*, stores(fulfillment_type)')
        .eq('store_id', storeId)
        .order('name', ascending: true)
        .order('id', ascending: true)
        .range(offset, offset + pageSize - 1);
    check();
    return rows.map(ProductModel.fromMap).toList();
  }

  Future<List<ProductModel>> fetchWarehouseInventory() async {
    check();
    if (!store.isWarehouseSupplier) {
      throw StateError('عرض مخزون المستودع مخصص لمتاجر FBS.');
    }
    final query = Supabase.instance.client
        .from('products')
        .select(
          'id, store_id, name, barcode, price, cost_price, stock_quantity, '
          'image_url, image_urls, custom_fields, variant_groups, created_at',
        )
        .eq('store_id', storeId)
        .order('id');
    const pageSize = 100;
    final products = <ProductModel>[];
    for (var offset = 0; ; offset += pageSize) {
      final rows = await query.range(offset, offset + pageSize - 1);
      check();
      products.addAll(rows.map(ProductModel.fromMap));
      if (rows.length < pageSize) break;
    }
    products.sort((first, second) => first.name.compareTo(second.name));
    return products;
  }

  Future<WarehouseReport> fetchWarehouseReport(
    WarehouseReportPeriod period,
  ) async {
    _checkWarehouseSales();
    final result = await Supabase.instance.client.rpc(
      'merchant_fbs_warehouse_report',
      params: {'p_store_id': storeId, 'p_period': period.name},
    );
    check();
    return WarehouseReport.fromMap(result as Map<String, dynamic>);
  }

  Future<List<WarehouseStockAlert>> fetchWarehouseStockAlerts({
    int limit = 5,
  }) async {
    _checkWarehouseSales();
    final rows = await Supabase.instance.client
        .from('products')
        .select('id, name, image_url, image_urls, stock_quantity')
        .eq('store_id', storeId)
        .or('stock_quantity.is.null,stock_quantity.lte.$lowStockThreshold')
        .order('stock_quantity', ascending: true, nullsFirst: true)
        .order('name', ascending: true)
        .order('id')
        .limit(limit);
    check();
    return rows.map(WarehouseStockAlert.fromMap).toList();
  }

  Future<List<MerchantSoldItem>> fetchRecentWarehouseSales({
    int limit = 5,
  }) async {
    _checkWarehouseSales();
    final sales = await Future.wait([
      fetchAppSoldItems(limit: limit),
      fetchPosSoldItems(limit: limit, completedOnly: true),
    ]);
    check();
    final recent = [...sales[0], ...sales[1]]
      ..sort((first, second) {
        final firstTime = first.soldAt?.millisecondsSinceEpoch ?? -1;
        final secondTime = second.soldAt?.millisecondsSinceEpoch ?? -1;
        final dateOrder = secondTime.compareTo(firstTime);
        return dateOrder == 0 ? second.id.compareTo(first.id) : dateOrder;
      });
    return recent.take(limit).toList();
  }

  Future<List<MerchantSoldItem>> fetchAppSoldItems({required int limit}) async {
    _checkWarehouseSales();
    final query = Supabase.instance.client
        .from('order_items')
        .select(
          'id, product_name, product_price, quantity, total_price, created_at, '
          'products!inner(id, name, brand:custom_fields->>brand, '
          'size:custom_fields->>size, image_url, price, cost_price, store_id), '
          'orders!inner(id, order_number, status, created_at)',
        )
        .eq('products.store_id', storeId)
        .or('status.neq.cancelled,status.is.null', referencedTable: 'orders')
        .order('orders(created_at)')
        .order('id');

    return _fetchSoldItems(limit, query.range, (row) {
      final order = row['orders'] as Map<String, dynamic>;
      final status = (order['status'] as String?)?.toLowerCase();
      // The current enum has no rejected value, but older text statuses may.
      if (const {'cancelled', 'canceled', 'rejected'}.contains(status)) {
        return null;
      }
      final product = row['products'] as Map<String, dynamic>;
      final soldName = (row['product_name'] as String?)?.trim() ?? '';
      return MerchantSoldItem(
        id: 'app:${row['id']}',
        productName: soldName.isEmpty ? product['name'] as String : soldName,
        imageUrl: product['image_url'] as String?,
        brand: product['brand'] as String?,
        size: product['size'] as String?,
        quantity: (row['quantity'] as num).toInt(),
        unitPrice: ((row['product_price'] ?? product['price']) as num)
            .toDouble(),
        totalPrice: (row['total_price'] as num).toDouble(),
        documentNumber: (order['order_number'] ?? order['id']).toString(),
        soldAt: DateTime.tryParse(
          (order['created_at'] ?? row['created_at'] ?? '').toString(),
        ),
        status: status,
      );
    });
  }

  Future<List<MerchantSoldItem>> fetchPosSoldItems({
    required int limit,
    bool completedOnly = false,
  }) async {
    _checkWarehouseSales();
    var query = Supabase.instance.client
        .from('fbs_pos_sale_items')
        .select(
          'id, invoice_number, status, created_at, product_name, image_url, '
          'quantity, unit_price, total_price',
        )
        .eq('store_id', storeId);
    if (completedOnly) query = query.eq('status', 'completed');
    final sortedQuery = query.order('created_at').order('id');

    return _fetchSoldItems(
      limit,
      sortedQuery.range,
      (row) => MerchantSoldItem(
        id: 'pos:${row['id']}',
        productName: row['product_name'] as String,
        imageUrl: row['image_url'] as String?,
        quantity: (row['quantity'] as num).toInt(),
        unitPrice: (row['unit_price'] as num).toDouble(),
        totalPrice: (row['total_price'] as num).toDouble(),
        documentNumber: row['invoice_number'].toString(),
        soldAt: DateTime.tryParse(row['created_at'].toString()),
        status: row['status'] as String?,
        isPos: true,
      ),
    );
  }

  void _checkWarehouseSales() {
    check();
    if (!store.isWarehouseSupplier) {
      throw StateError('عرض الأصناف المباعة مخصص لمتاجر FBS.');
    }
  }

  Future<List<MerchantSoldItem>> _fetchSoldItems(
    int limit,
    Future<List<Map<String, dynamic>>> Function(int from, int to) fetchPage,
    MerchantSoldItem? Function(Map<String, dynamic> row) parse,
  ) async {
    const pageSize = 100;
    final items = <String, MerchantSoldItem>{};
    for (var offset = 0; items.length < limit;) {
      final remaining = limit - items.length;
      final size = remaining < pageSize ? remaining : pageSize;
      final rows = await fetchPage(offset, offset + size - 1);
      check();
      for (final row in rows) {
        final item = parse(row);
        if (item != null) items[item.id] = item;
      }
      if (rows.length < size) break;
      offset += rows.length;
    }
    return items.values.toList();
  }

  Future<List<OrderModel>> fetchOrders({
    int? limit,
    bool kitchenOnly = false,
    bool includeSupplyCosts = false,
  }) async {
    check();
    if (kitchenOnly) checkRestaurant();
    final supplyCosts = includeSupplyCosts && store.isWarehouseSupplier
        ? ', merchant_order_item_supply_costs(unit_cost)'
        : '';
    var query = Supabase.instance.client
        .from('orders')
        .select(
          '*, store:stores!store_id(name), '
          'order_items(*, products(store_id, image_url)$supplyCosts)',
        )
        .eq('store_id', storeId)
        .eq('order_items.products.store_id', storeId)
        .or(
          'product_id.is.null,products.not.is.null',
          referencedTable: 'order_items',
        );
    if (includeSupplyCosts && store.isWarehouseSupplier) {
      query = query.eq(
        'order_items.merchant_order_item_supply_costs.store_id',
        storeId,
      );
    }
    if (kitchenOnly) {
      query = query.inFilter('status', [
        'pending',
        'confirmed',
        'preparing',
        'ready',
      ]);
    }
    final sortedQuery = query
        .order('created_at', ascending: false)
        .order('id', ascending: false);

    final orders = <OrderModel>[];
    const pageSize = 100;
    for (var offset = 0; limit == null || offset < limit; offset += pageSize) {
      final remaining = limit == null ? pageSize : limit - offset;
      final size = remaining < pageSize ? remaining : pageSize;
      final rows = await sortedQuery.range(offset, offset + size - 1);
      check();
      orders.addAll(rows.map(OrderModel.fromMap));
      if (rows.length < size) break;
    }
    return orders;
  }
}

class MerchantSoldItem {
  const MerchantSoldItem({
    required this.id,
    required this.productName,
    required this.imageUrl,
    this.brand,
    this.size,
    required this.quantity,
    required this.unitPrice,
    required this.totalPrice,
    required this.documentNumber,
    required this.soldAt,
    required this.status,
    this.isPos = false,
  });

  final String id;
  final String productName;
  final String? imageUrl;
  final String? brand;
  final String? size;
  final int quantity;
  final double unitPrice;
  final double totalPrice;
  final String documentNumber;
  final DateTime? soldAt;
  final String? status;
  final bool isPos;
}

enum WarehouseReportPeriod { day, week, month, all }

class WarehouseReport {
  const WarehouseReport({
    required this.salesRevenue,
    required this.supplyDues,
    required this.inventorySupplyValue,
    required this.inventoryRetailValue,
    required this.soldUnits,
    required this.transactionCount,
    required this.warehouseUnits,
    required this.activeSkuCount,
    required this.availableSkuCount,
    required this.lowStockSkuCount,
    required this.outOfStockSkuCount,
    required this.unpricedSoldUnits,
    required this.unpricedWarehouseUnits,
    required this.topProducts,
  });

  factory WarehouseReport.fromMap(Map<String, dynamic> map) {
    return WarehouseReport(
      salesRevenue: (map['sales_revenue'] as num).toDouble(),
      supplyDues: (map['supply_dues'] as num).toDouble(),
      inventorySupplyValue: (map['inventory_supply_value'] as num).toDouble(),
      inventoryRetailValue: (map['inventory_retail_value'] as num).toDouble(),
      soldUnits: (map['sold_units'] as num).toInt(),
      transactionCount: (map['transaction_count'] as num).toInt(),
      warehouseUnits: (map['warehouse_units'] as num).toInt(),
      activeSkuCount: (map['active_sku_count'] as num).toInt(),
      availableSkuCount: (map['available_sku_count'] as num).toInt(),
      lowStockSkuCount: (map['low_stock_sku_count'] as num).toInt(),
      outOfStockSkuCount: (map['out_of_stock_sku_count'] as num).toInt(),
      unpricedSoldUnits: (map['unpriced_sold_units'] as num).toInt(),
      unpricedWarehouseUnits: (map['unpriced_warehouse_units'] as num).toInt(),
      topProducts: (map['top_products'] as List<dynamic>)
          .map(
            (row) => WarehouseTopProduct.fromMap(row as Map<String, dynamic>),
          )
          .toList(),
    );
  }

  final double salesRevenue;
  final double supplyDues;
  final double inventorySupplyValue;
  final double inventoryRetailValue;
  final int soldUnits;
  final int transactionCount;
  final int warehouseUnits;
  final int activeSkuCount;
  final int availableSkuCount;
  final int lowStockSkuCount;
  final int outOfStockSkuCount;
  final int unpricedSoldUnits;
  final int unpricedWarehouseUnits;
  final List<WarehouseTopProduct> topProducts;
}

class WarehouseTopProduct {
  const WarehouseTopProduct({
    required this.productId,
    required this.name,
    required this.imageUrl,
    required this.soldUnits,
    required this.revenue,
  });

  factory WarehouseTopProduct.fromMap(Map<String, dynamic> map) {
    return WarehouseTopProduct(
      productId: map['product_id'] as String,
      name: map['name'] as String,
      imageUrl: map['image_url'] as String?,
      soldUnits: (map['sold_units'] as num).toInt(),
      revenue: (map['revenue'] as num).toDouble(),
    );
  }

  final String productId;
  final String name;
  final String? imageUrl;
  final int soldUnits;
  final double revenue;
}

class WarehouseStockAlert {
  const WarehouseStockAlert({
    required this.id,
    required this.name,
    required this.imageUrl,
    required this.stockQuantity,
  });

  factory WarehouseStockAlert.fromMap(Map<String, dynamic> map) {
    final image = (map['image_url'] as String?)?.trim();
    final images = map['image_urls'] as List<dynamic>?;
    final stock = (map['stock_quantity'] as num?)?.toInt() ?? 0;
    return WarehouseStockAlert(
      id: map['id'] as String,
      name: map['name'] as String,
      imageUrl: image != null && image.isNotEmpty
          ? image
          : images?.whereType<String>().firstOrNull,
      stockQuantity: stock > 0 ? stock : 0,
    );
  }

  final String id;
  final String name;
  final String? imageUrl;
  final int stockQuantity;
}

class MerchantDashboardSummary {
  const MerchantDashboardSummary({
    required this.totalProductSales,
    required this.netPayout,
    required this.warehouseItems,
    required this.lowStockItems,
    required this.todayOrders,
    required this.todaySales,
    required this.availableMenuItems,
  });

  final double totalProductSales;
  final double netPayout;
  final int warehouseItems;
  final int lowStockItems;
  final int todayOrders;
  final double todaySales;
  final int availableMenuItems;
}
