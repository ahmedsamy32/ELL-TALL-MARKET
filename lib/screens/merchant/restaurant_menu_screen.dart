import 'dart:async';

import 'package:ell_tall_market/models/product_model.dart';
import 'package:ell_tall_market/screens/merchant/add_edit_product_screen.dart';
import 'package:ell_tall_market/services/merchant_store_scope.dart';
import 'package:ell_tall_market/services/product_service.dart';
import 'package:ell_tall_market/services/store_service.dart';
import 'package:ell_tall_market/utils/helpers.dart';
import 'package:ell_tall_market/widgets/safe_network_image.dart';
import 'package:flutter/material.dart';

class RestaurantMenuScreen extends StatefulWidget {
  const RestaurantMenuScreen({
    super.key,
    required this.scope,
    this.isAcceptingOrders,
    this.isUpdatingStore = false,
    this.onToggleAcceptingOrders,
  });

  final MerchantStoreScope scope;
  final bool? isAcceptingOrders;
  final bool isUpdatingStore;
  final ValueChanged<bool>? onToggleAcceptingOrders;

  @override
  State<RestaurantMenuScreen> createState() => _RestaurantMenuScreenState();
}

class _RestaurantMenuScreenState extends State<RestaurantMenuScreen> {
  static const _pageSize = 100;
  final Set<String> _updatingProducts = {};
  List<ProductModel> _products = [];
  Map<String, String> _sections = {};
  bool _loading = false;
  bool _loadFailed = false;
  bool _updatingStore = false;
  late bool _isAcceptingOrders;

  MerchantStoreScope get _scope => widget.scope;

  @override
  void initState() {
    super.initState();
    _isAcceptingOrders = _scope.store.isAcceptingOrders;
    _loadMenu();
  }

  Future<List<ProductModel>> _fetchProducts(MerchantStoreScope scope) async {
    final products = <String, ProductModel>{};
    var offset = 0;
    while (mounted) {
      final page = await scope.fetchMenuPage(
        offset: offset,
        pageSize: _pageSize,
      );
      for (final product in page) {
        products[product.id] = product;
      }
      if (page.length < _pageSize) break;
      offset += page.length;
    }
    return products.values.toList();
  }

  Future<void> _loadMenu() async {
    final scope = _scope;
    if (!scope.isCurrent || _loading || _updatingProducts.isNotEmpty) return;

    setState(() {
      _loading = true;
      _loadFailed = false;
    });
    try {
      final (products, sections) = await (
        _fetchProducts(scope),
        StoreService.getStoreSections(scope.storeId),
      ).wait;
      if (!mounted || !scope.isCurrent) return;
      setState(() {
        _products = products;
        _sections = {
          for (final section in sections)
            if (section['id'] is String && section['name'] is String)
              section['id'] as String: section['name'] as String,
        };
      });
    } catch (_) {
      if (mounted && scope.isCurrent) setState(() => _loadFailed = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _toggleAcceptingOrders(bool accepting) async {
    final scope = _scope;
    if (!scope.isCurrent || _updatingStore) return;
    setState(() => _updatingStore = true);
    try {
      final store = await scope.setAcceptingOrders(accepting);
      if (mounted && scope.isCurrent) {
        setState(() => _isAcceptingOrders = store.isAcceptingOrders);
      }
    } catch (_) {
      _showError('تعذر تحديث استقبال الطلبات. حاول مرة أخرى.');
    } finally {
      if (mounted) setState(() => _updatingStore = false);
    }
  }

  Future<void> _editProduct([ProductModel? product]) async {
    if (!_scope.isCurrent || _loading || _updatingProducts.isNotEmpty) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            AddEditProductScreen(product: product, storeId: _scope.storeId),
      ),
    );
    if (mounted) await _loadMenu();
  }

  Future<void> _setAvailable(ProductModel product, bool available) async {
    final scope = _scope;
    if (!scope.isCurrent ||
        _loading ||
        _updatingProducts.contains(product.id)) {
      return;
    }
    setState(() => _updatingProducts.add(product.id));
    try {
      final updated = await scope.setMenuAvailability(
        product.id,
        available,
        publish: !product.isActive,
      );
      if (!mounted || !scope.isCurrent) return;
      final index = _products.indexWhere((item) => item.id == updated.id);
      if (index >= 0) setState(() => _products[index] = updated);
    } catch (_) {
      _showError('تعذر تغيير توفر الصنف. حاول مرة أخرى.');
    } finally {
      if (mounted) setState(() => _updatingProducts.remove(product.id));
    }
  }

  Future<void> _deleteProduct(ProductModel product) async {
    if (!_scope.isCurrent) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('حذف صنف القائمة'),
        content: Text('هل تريد حذف «${product.name}»؟'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('حذف'),
          ),
        ],
      ),
    );
    if (!mounted ||
        confirmed != true ||
        !_scope.isCurrent ||
        _loading ||
        _updatingProducts.contains(product.id)) {
      return;
    }
    setState(() => _updatingProducts.add(product.id));
    try {
      await ProductService.deleteProduct(product.id, merchantScope: _scope);
      if (mounted && _scope.isCurrent) {
        setState(() => _products.removeWhere((item) => item.id == product.id));
      }
    } catch (_) {
      _showError('تعذر حذف الصنف. الأصناف المرتبطة بطلبات تظل في السجل.');
    } finally {
      if (mounted) setState(() => _updatingProducts.remove(product.id));
    }
  }

  void _showError(String message) {
    if (!mounted || !_scope.isCurrent) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    if (!_scope.isCurrent) return const SizedBox.shrink();

    return RestaurantMenuTabView(
      isAcceptingOrders: widget.isAcceptingOrders ?? _isAcceptingOrders,
      isUpdatingStore: widget.isUpdatingStore || _updatingStore,
      products: _products,
      sections: _sections,
      isLoading: _loading,
      loadFailed: _loadFailed,
      updatingProducts: _updatingProducts,
      onToggleAcceptingOrders:
          widget.onToggleAcceptingOrders ?? _toggleAcceptingOrders,
      onAddProduct: _editProduct,
      onEditProduct: _editProduct,
      onDeleteProduct: _deleteProduct,
      onToggleProductStock: _setAvailable,
      onRefresh: _loadMenu,
    );
  }
}

class RestaurantMenuTabView extends StatefulWidget {
  const RestaurantMenuTabView({
    super.key,
    required this.isAcceptingOrders,
    required this.isUpdatingStore,
    required this.products,
    required this.sections,
    required this.isLoading,
    required this.loadFailed,
    required this.updatingProducts,
    required this.onToggleAcceptingOrders,
    required this.onAddProduct,
    required this.onEditProduct,
    required this.onDeleteProduct,
    required this.onToggleProductStock,
    required this.onRefresh,
  });

  final bool isAcceptingOrders;
  final bool isUpdatingStore;
  final List<ProductModel> products;
  final Map<String, String> sections;
  final bool isLoading;
  final bool loadFailed;
  final Set<String> updatingProducts;
  final ValueChanged<bool> onToggleAcceptingOrders;
  final VoidCallback onAddProduct;
  final ValueChanged<ProductModel> onEditProduct;
  final ValueChanged<ProductModel> onDeleteProduct;
  final Future<void> Function(ProductModel product, bool value)
  onToggleProductStock;
  final Future<void> Function() onRefresh;

  @override
  State<RestaurantMenuTabView> createState() => _RestaurantMenuTabViewState();
}

class _RestaurantMenuTabViewState extends State<RestaurantMenuTabView> {
  final _searchController = TextEditingController();
  String _query = '';
  String _selectedFilter = 'all';

  @override
  void didUpdateWidget(covariant RestaurantMenuTabView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sections.containsKey(_selectedFilter) &&
        !widget.sections.containsKey(_selectedFilter)) {
      _selectedFilter = 'all';
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  bool _matches(ProductModel item) {
    if (!item.name.toLowerCase().contains(_query) &&
        !(item.description ?? '').toLowerCase().contains(_query)) {
      return false;
    }
    return switch (_selectedFilter) {
      'all' => true,
      'available' => item.isActive && item.inStock,
      'out' => item.isActive && !item.inStock,
      _ => item.sectionId == _selectedFilter,
    };
  }

  @override
  Widget build(BuildContext context) {
    final products = widget.products;
    final availableCount = products
        .where((item) => item.isActive && item.inStock)
        .length;
    final soldOutCount = products
        .where((item) => item.isActive && !item.inStock)
        .length;
    final visibleProducts = products.where(_matches).toList();
    final filters = {
      'all': 'الكل (${products.length})',
      'available': 'متاح ($availableCount)',
      'out': 'نفد اليوم ($soldOutCount)',
      ...widget.sections,
    }.entries.toList();
    final canEditMenu = !widget.isLoading && widget.updatingProducts.isEmpty;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return Directionality(
      textDirection: TextDirection.rtl,
      child: RefreshIndicator(
        onRefresh: widget.onRefresh,
        child: CustomScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              sliver: SliverToBoxAdapter(
                child: KitchenStatusCard(
                  accepting: widget.isAcceptingOrders,
                  onChanged: widget.isUpdatingStore
                      ? null
                      : widget.onToggleAcceptingOrders,
                ),
              ),
            ),
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              sliver: SliverToBoxAdapter(
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'قائمة الطعام (المنيو)',
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          Text(
                            'إجمالي ${products.length} صنف • $availableCount متاح',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      onPressed: canEditMenu ? widget.onAddProduct : null,
                      icon: const Icon(Icons.add_rounded),
                      label: const Text('إضافة صنف'),
                    ),
                  ],
                ),
              ),
            ),
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              sliver: SliverToBoxAdapter(
                child: TextField(
                  controller: _searchController,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => FocusScope.of(context).unfocus(),
                  onChanged: (value) =>
                      setState(() => _query = value.trim().toLowerCase()),
                  decoration: InputDecoration(
                    hintText: 'ابحث باسم الوجبة أو الصنف...',
                    prefixIcon: const Icon(Icons.search_rounded),
                    suffixIcon: _query.isEmpty
                        ? null
                        : IconButton(
                            tooltip: 'مسح البحث',
                            icon: const Icon(Icons.close_rounded),
                            onPressed: () {
                              _searchController.clear();
                              setState(() => _query = '');
                            },
                          ),
                    filled: true,
                    fillColor: colors.surfaceContainerLowest,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
              ),
            ),
            SliverToBoxAdapter(
              child: SizedBox(
                height: 52,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  itemCount: filters.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 8),
                  itemBuilder: (context, index) {
                    final filter = filters[index];
                    final selected = filter.key == _selectedFilter;
                    return ChoiceChip(
                      label: Text(filter.value),
                      selected: selected,
                      selectedColor: colors.primary,
                      labelStyle: selected
                          ? TextStyle(color: colors.onPrimary)
                          : null,
                      showCheckmark: false,
                      onSelected: (_) =>
                          setState(() => _selectedFilter = filter.key),
                    );
                  },
                ),
              ),
            ),
            if (widget.isLoading)
              const SliverToBoxAdapter(child: LinearProgressIndicator()),
            if (widget.loadFailed)
              SliverToBoxAdapter(
                child: Center(
                  child: TextButton.icon(
                    onPressed: widget.onRefresh,
                    icon: const Icon(Icons.refresh_rounded),
                    label: const Text('تعذر تحميل القائمة. إعادة المحاولة'),
                  ),
                ),
              ),
            if (visibleProducts.isNotEmpty)
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
                sliver: SliverList.separated(
                  itemCount: visibleProducts.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 10),
                  itemBuilder: (context, index) {
                    final product = visibleProducts[index];
                    return _MenuItemCard(
                      key: ValueKey(product.id),
                      product: product,
                      onToggle:
                          widget.isLoading ||
                              widget.updatingProducts.contains(product.id) ||
                              product.reviewStatus != 'approved'
                          ? null
                          : (value) =>
                                widget.onToggleProductStock(product, value),
                      onEdit: canEditMenu
                          ? () => widget.onEditProduct(product)
                          : null,
                      onDelete: canEditMenu
                          ? () => widget.onDeleteProduct(product)
                          : null,
                    );
                  },
                ),
              )
            else if (!widget.isLoading && !widget.loadFailed)
              SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.restaurant_menu_rounded,
                          size: 36,
                          color: colors.onSurfaceVariant,
                        ),
                        const SizedBox(height: 10),
                        Text(
                          products.isEmpty
                              ? 'قائمة الطعام فارغة'
                              : 'لا توجد أصناف مطابقة للعرض',
                          style: theme.textTheme.titleSmall,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          products.isEmpty
                              ? 'أضف أول وجبة إلى قائمة مطعمك'
                              : 'جرّب تغيير كلمة البحث أو الفلتر',
                          textAlign: TextAlign.center,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class KitchenStatusCard extends StatelessWidget {
  const KitchenStatusCard({
    super.key,
    required this.accepting,
    required this.onChanged,
    this.subtitle,
  });

  final bool accepting;
  final ValueChanged<bool>? onChanged;
  final String? subtitle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final foreground = accepting
        ? (theme.brightness == Brightness.dark
              ? Colors.green.shade200
              : Colors.green.shade900)
        : colors.onErrorContainer;
    return Material(
      animationDuration: const Duration(milliseconds: 220),
      clipBehavior: Clip.antiAlias,
      color: accepting
          ? foreground.withValues(alpha: 0.12)
          : colors.errorContainer,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: foreground.withValues(alpha: 0.25)),
      ),
      child: SwitchListTile.adaptive(
        value: accepting,
        onChanged: onChanged,
        secondary: Icon(
          accepting ? Icons.restaurant_menu_rounded : Icons.no_meals_rounded,
          color: foreground,
        ),
        title: Text(
          accepting ? 'استقبال الطلبات مفتوح' : 'استقبال الطلبات مغلق',
          style: TextStyle(color: foreground, fontWeight: FontWeight.bold),
        ),
        subtitle: Text(
          subtitle ??
              (accepting
                  ? 'يمكن للعملاء إرسال طلبات جديدة'
                  : 'الطلبات الجديدة متوقفة حتى إعادة الفتح'),
          style: TextStyle(color: foreground),
        ),
      ),
    );
  }
}

enum _MenuAction { edit, delete }

class _MenuItemCard extends StatelessWidget {
  const _MenuItemCard({
    super.key,
    required this.product,
    required this.onToggle,
    required this.onEdit,
    required this.onDelete,
  });

  final ProductModel product;
  final ValueChanged<bool>? onToggle;
  final VoidCallback? onEdit;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final available = product.isActive && product.inStock;
    final description = product.description?.trim() ?? '';
    final hasOptions =
        (product.variantGroups?.isNotEmpty ?? false) ||
        (product.variants?.isNotEmpty ?? false) ||
        (product.addons?.isNotEmpty ?? false);
    final comparePrice = product.comparePrice;
    final imageUrl = product.hasImage
        ? product.imageUrl!
        : product.hasMultipleImages
        ? product.imageUrls!.first
        : '';

    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      color: colors.surfaceContainerLowest,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(15),
        side: BorderSide(
          color: product.isActive && !available
              ? colors.errorContainer
              : colors.outlineVariant,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: SafeNetworkImage(
                imageUrl: imageUrl,
                width: 64,
                height: 64,
                defaultColor: colors.tertiary,
                defaultIcon: Icons.fastfood_rounded,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    product.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  if (description.isNotEmpty)
                    Text(
                      description,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall,
                    ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      _MenuBadge(
                        product.priceFormatted,
                        background: colors.primaryContainer,
                        foreground: colors.onPrimaryContainer,
                      ),
                      if (comparePrice != null && comparePrice > product.price)
                        Text(
                          Helpers.formatCurrency(
                            comparePrice,
                            currencyCode: 'EGP',
                          ),
                          style: theme.textTheme.bodySmall?.copyWith(
                            decoration: TextDecoration.lineThrough,
                          ),
                        ),
                      if (hasOptions)
                        _MenuBadge(
                          'خيارات متعددة',
                          background: colors.tertiaryContainer,
                          foreground: colors.onTertiaryContainer,
                        ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Column(
              children: [
                PopupMenuButton<_MenuAction>(
                  tooltip: 'إجراءات ${product.name}',
                  enabled: onEdit != null || onDelete != null,
                  onSelected: (action) {
                    switch (action) {
                      case _MenuAction.edit:
                        onEdit?.call();
                      case _MenuAction.delete:
                        onDelete?.call();
                    }
                  },
                  itemBuilder: (_) => [
                    PopupMenuItem(
                      value: _MenuAction.edit,
                      enabled: onEdit != null,
                      child: const Text('تعديل الصنف'),
                    ),
                    PopupMenuItem(
                      value: _MenuAction.delete,
                      enabled: onDelete != null,
                      child: Text(
                        'حذف الصنف',
                        style: TextStyle(color: colors.error),
                      ),
                    ),
                  ],
                ),
                Text(
                  !product.isActive
                      ? 'غير منشور'
                      : available
                      ? 'متاح'
                      : 'نفد',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: available ? colors.primary : colors.onSurfaceVariant,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                Semantics(
                  label: 'توفر ${product.name}',
                  child: Switch.adaptive(value: available, onChanged: onToggle),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _MenuBadge extends StatelessWidget {
  const _MenuBadge(
    this.text, {
    required this.background,
    required this.foreground,
  });

  final String text;
  final Color background;
  final Color foreground;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        child: Text(
          text,
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
            color: foreground,
            fontWeight: FontWeight.bold,
          ),
        ),
      ),
    );
  }
}
