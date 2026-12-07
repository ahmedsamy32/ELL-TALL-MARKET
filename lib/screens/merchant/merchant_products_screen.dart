import 'package:ell_tall_market/core/logger.dart';
import 'package:ell_tall_market/models/product_model.dart';
import 'package:ell_tall_market/providers/supabase_provider.dart';
import 'package:ell_tall_market/screens/merchant/restaurant_menu_screen.dart';
import 'package:ell_tall_market/services/merchant_store_scope.dart';
import 'package:ell_tall_market/utils/helpers.dart';
import 'package:ell_tall_market/widgets/safe_network_image.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

class MerchantProductsScreen extends StatefulWidget {
  const MerchantProductsScreen({super.key, this.scope, this.storeId});

  final MerchantStoreScope? scope;
  final String? storeId;

  @override
  State<MerchantProductsScreen> createState() => _MerchantProductsScreenState();
}

class _MerchantProductsScreenState extends State<MerchantProductsScreen> {
  final _searchController = TextEditingController();
  MerchantStoreScope? _scope;
  String? _userId;
  bool _bound = false;
  int _request = 0;
  bool _loading = true;
  bool _failed = false;
  List<ProductModel> _products = [];
  String _query = '';
  _WarehouseStock? _filter;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final userId = context.watch<SupabaseProvider>().currentUser?.id;
    if (_bound && _userId == userId) return;
    _bound = true;
    _userId = userId;
    _load(resolveStore: true);
  }

  @override
  void didUpdateWidget(covariant MerchantProductsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.scope?.storeId != oldWidget.scope?.storeId) {
      _load(resolveStore: true);
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _load({bool resolveStore = false}) async {
    final request = ++_request;
    setState(() {
      if (resolveStore) {
        _scope = null;
        _products = [];
        _query = '';
        _filter = null;
        _searchController.clear();
      }
      _loading = true;
      _failed = false;
    });
    try {
      final scope = resolveStore
          ? widget.scope ?? await MerchantStoreScope.resolve(storeId: widget.storeId)
          : _scope;
      if (!mounted || request != _request || scope?.isCurrent != true) return;
      setState(() => _scope = scope);
      if (scope!.isRestaurant) return;

      final products = await scope.fetchWarehouseInventory();
      if (mounted && request == _request && scope.isCurrent) {
        setState(() => _products = products);
      }
    } catch (error) {
      AppLogger.error('تعذر تحميل مخزون التاجر', error);
      if (mounted && request == _request) setState(() => _failed = true);
    } finally {
      if (mounted && request == _request) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scope = _scope;
    if (scope?.isCurrent != true) {
      return Center(
        child: _loading
            ? const CircularProgressIndicator()
            : _failed
            ? TextButton(
                onPressed: () => _load(resolveStore: true),
                child: const Text('تعذر تحميل المتجر. إعادة المحاولة'),
              )
            : const Text('لا يوجد متجر مرتبط بالحساب الحالي'),
      );
    }
    if (scope!.isRestaurant) {
      return RestaurantMenuScreen(key: ValueKey(scope.storeId), scope: scope);
    }

    final inventory = _buildInventory(context);
    if (widget.scope != null) return inventory;
    return Scaffold(
      appBar: AppBar(title: const Text('مخزون المستودع')),
      body: SafeArea(child: inventory),
    );
  }

  Widget _buildInventory(BuildContext context) {
    final theme = Theme.of(context);
    final visible = _products.where((product) {
      final matchesSearch =
          product.name.toLowerCase().contains(_query) ||
          (product.barcode?.toLowerCase().contains(_query) ?? false);
      return matchesSearch &&
          (_filter == null ||
              _WarehouseStock.fromQuantity(product.stock) == _filter);
    }).toList();

    return Directionality(
      textDirection: TextDirection.rtl,
      child: RefreshIndicator(
        onRefresh: _load,
        child: CustomScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'مخزون المستودع (FBS)',
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _searchController,
                      textInputAction: TextInputAction.search,
                      onChanged: (value) =>
                          setState(() => _query = value.trim().toLowerCase()),
                      onSubmitted: (_) => FocusScope.of(context).unfocus(),
                      decoration: InputDecoration(
                        hintText: 'ابحث بالاسم أو الباركود',
                        prefixIcon: const Icon(Icons.search_rounded),
                        suffixIcon: _query.isEmpty
                            ? null
                            : IconButton(
                                tooltip: 'مسح البحث',
                                onPressed: () {
                                  _searchController.clear();
                                  setState(() => _query = '');
                                },
                                icon: const Icon(Icons.close_rounded),
                              ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            SliverToBoxAdapter(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  spacing: 8,
                  children: [
                    for (final stock in [null, ..._WarehouseStock.values])
                      ChoiceChip(
                        label: Text(stock?.label ?? 'الكل'),
                        selected: _filter == stock,
                        onSelected: (_) => setState(() => _filter = stock),
                      ),
                  ],
                ),
              ),
            ),
            if (_loading)
              const SliverToBoxAdapter(child: LinearProgressIndicator()),
            if (_failed)
              SliverToBoxAdapter(
                child: Center(
                  child: TextButton.icon(
                    onPressed: _load,
                    icon: const Icon(Icons.refresh),
                    label: const Text('تعذر تحميل المخزون. إعادة المحاولة'),
                  ),
                ),
              ),
            if (visible.isNotEmpty)
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
                sliver: SliverList.separated(
                  itemCount: visible.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 10),
                  itemBuilder: (_, index) => _WarehouseProductCard(
                    key: ValueKey(visible[index].id),
                    product: visible[index],
                  ),
                ),
              )
            else if (!_loading && !_failed)
              SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: Text(
                    _products.isEmpty
                        ? 'لا توجد منتجات مسجلة في المخزون'
                        : 'لا توجد منتجات مطابقة للبحث أو التصفية',
                    textAlign: TextAlign.center,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

enum _WarehouseStock {
  available('متوفر', Colors.green),
  low('قارب على النفاد', Colors.orange),
  out('نفد', Colors.red);

  const _WarehouseStock(this.label, this.color);

  final String label;
  final MaterialColor color;

  static _WarehouseStock fromQuantity(int quantity) => switch (quantity) {
    <= 0 => out,
    <= MerchantStoreScope.lowStockThreshold => low,
    _ => available,
  };
}

class _WarehouseProductCard extends StatelessWidget {
  const _WarehouseProductCard({super.key, required this.product});

  final ProductModel product;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final stock = _WarehouseStock.fromQuantity(product.stockQuantity);
    final accent = theme.brightness == Brightness.dark
        ? stock.color.shade200
        : stock.color.shade900;
    final brand = product.customFields?['brand']?.toString().trim() ?? '';
    final savedSize = product.customFields?['size']?.toString().trim() ?? '';
    final size = savedSize.isNotEmpty
        ? savedSize
        : (product.variantGroups ?? const <ProductVariantGroup>[])
              .where(
                (group) => const {
                  'size',
                  'المقاس',
                  'مقاس',
                  'الحجم',
                }.contains(group.name.trim().toLowerCase()),
              )
              .expand((group) => group.options)
              .map((option) => option.value)
              .toSet()
              .join('، ');
    final specs = [brand, size].where((value) => value.isNotEmpty).join(' • ');
    final barcode = product.barcode?.trim() ?? '';
    final supplyPrice = product.costPrice;
    final imageUrl = product.hasImage
        ? product.imageUrl!
        : product.hasMultipleImages
        ? product.imageUrls!.first
        : '';

    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: colors.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: SafeNetworkImage(
                    imageUrl: imageUrl,
                    width: 64,
                    height: 64,
                    defaultIcon: Icons.inventory_2_outlined,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(product.name, style: theme.textTheme.titleSmall),
                      if (specs.isNotEmpty)
                        Text(specs, style: theme.textTheme.bodySmall),
                      Text(
                        'الباركود الأصلي ${barcode.isEmpty ? 'غير مسجل' : barcode}',
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 12,
              runSpacing: 8,
              children: [
                Text('البيع ${product.priceFormatted}'),
                Text(
                  'التوريد ${supplyPrice == null ? 'غير مسجل' : Helpers.formatCurrency(supplyPrice)}',
                ),
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    child: Text(
                      '${stock.label} • ${product.stockQuantity} في المخزن',
                      style: TextStyle(
                        color: accent,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
