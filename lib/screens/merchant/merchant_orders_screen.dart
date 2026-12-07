import 'dart:async';

import 'package:ell_tall_market/models/order_enums.dart';
import 'package:ell_tall_market/models/order_model.dart' hide OrderStatus;
import 'package:ell_tall_market/providers/supabase_provider.dart';
import 'package:ell_tall_market/screens/merchant/restaurant_menu_screen.dart'
    show KitchenStatusCard;
import 'package:ell_tall_market/services/merchant_store_scope.dart';
import 'package:ell_tall_market/utils/helpers.dart';
import 'package:ell_tall_market/widgets/safe_network_image.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class MerchantOrdersScreen extends StatefulWidget {
  const MerchantOrdersScreen({
    super.key,
    this.scope,
    this.storeId,
    this.onKitchenOrderChanged,
    this.isAcceptingOrders,
    this.isUpdatingStore = false,
    this.onToggleAcceptingOrders,
  });

  final MerchantStoreScope? scope;
  final String? storeId;
  final VoidCallback? onKitchenOrderChanged;
  final bool? isAcceptingOrders;
  final bool isUpdatingStore;
  final ValueChanged<bool>? onToggleAcceptingOrders;

  @override
  State<MerchantOrdersScreen> createState() => _MerchantOrdersScreenState();
}

class _MerchantOrdersScreenState extends State<MerchantOrdersScreen> {
  static const _pageSize = 30;
  MerchantStoreScope? _scope;
  String? _userId;
  List<OrderModel> _orders = [];
  List<MerchantSoldItem> _appSoldItems = [];
  List<MerchantSoldItem> _posSoldItems = [];
  String? _appSalesError;
  String? _posSalesError;
  final Set<String> _updating = {};
  RealtimeChannel? _channel;
  Timer? _debounce;
  Timer? _fallback;
  int _request = 0;
  int _limit = _pageSize;
  bool _bound = false;
  bool _loading = true;
  bool _failed = false;
  bool _acceptingOrders = false;
  bool _updatingStore = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final userId = context.watch<SupabaseProvider>().currentUser?.id;
    if (_bound && _userId == userId) return;
    _bound = true;
    _userId = userId;
    _bindStore();
  }

  @override
  void dispose() {
    _request++;
    _stopUpdates();
    super.dispose();
  }

  void _stopUpdates() {
    _debounce?.cancel();
    _fallback?.cancel();
    final channel = _channel;
    _channel = null;
    if (channel != null) {
      unawaited(Supabase.instance.client.removeChannel(channel));
    }
  }

  Future<void> _bindStore() async {
    _stopUpdates();
    final request = ++_request;
    _scope = null;
    _orders = [];
    _appSoldItems = [];
    _posSoldItems = [];
    _appSalesError = null;
    _posSalesError = null;
    _limit = _pageSize;
    _loading = true;
    _failed = false;
    _updatingStore = false;
    try {
      final scope = widget.scope ??
          await MerchantStoreScope.resolve(storeId: widget.storeId);
      if (!mounted || request != _request) return;
      if (scope == null || !scope.isCurrent) {
        setState(() => _loading = false);
        return;
      }
      _scope = scope;
      _acceptingOrders = scope.store.isAcceptingOrders;
      if (scope.isRestaurant) {
        final channel = Supabase.instance.client
            .channel(
              'kitchen-orders-${scope.storeId}-${identityHashCode(this)}',
            )
            .onPostgresChanges(
              event: PostgresChangeEvent.all,
              schema: 'public',
              table: 'orders',
              filter: PostgresChangeFilter(
                type: PostgresChangeFilterType.eq,
                column: 'store_id',
                value: scope.storeId,
              ),
              callback: (_) {
                if (!mounted || !scope.isCurrent) return;
                _debounce?.cancel();
                _debounce = Timer(
                  const Duration(milliseconds: 250),
                  () => _refresh(quiet: true),
                );
              },
            );
        if (widget.onToggleAcceptingOrders == null) {
          channel.onPostgresChanges(
            event: PostgresChangeEvent.update,
            schema: 'public',
            table: 'stores',
            filter: PostgresChangeFilter(
              type: PostgresChangeFilterType.eq,
              column: 'id',
              value: scope.storeId,
            ),
            callback: (event) {
              if (!mounted || _scope != scope || !scope.isCurrent) return;
              final accepting = event.newRecord['is_accepting_orders'];
              if (accepting is bool) {
                setState(() => _acceptingOrders = accepting);
              }
            },
          );
        }
        _channel = channel.subscribe();
        _fallback = Timer.periodic(
          const Duration(seconds: 20),
          (_) => _refresh(quiet: true),
        );
      }
      await _refresh();
    } catch (_) {
      if (mounted && request == _request) {
        setState(() {
          _failed = true;
          _loading = false;
        });
      }
    }
  }

  Future<void> _refresh({bool quiet = false}) async {
    final scope = _scope;
    if (scope == null || !scope.isCurrent) return;
    final request = ++_request;
    if (!quiet) setState(() => _loading = true);
    if (!scope.isRestaurant) {
      await _refreshSoldItems(scope, request);
      return;
    }
    try {
      final orders = await scope.fetchOrders(kitchenOnly: true);
      if (!mounted || request != _request || !scope.isCurrent) return;
      setState(() {
        _orders = orders;
        _failed = false;
        _loading = false;
      });
    } catch (_) {
      if (!mounted || request != _request) return;
      setState(() {
        _failed = true;
        _loading = false;
      });
    }
  }

  Future<void> _refreshSoldItems(MerchantStoreScope scope, int request) async {
    final limit = _limit + 1;
    final results = await Future.wait([
      _loadSoldItems(
        'مبيعات التطبيق',
        () => scope.fetchAppSoldItems(limit: limit),
      ),
      _loadSoldItems(
        'مبيعات الكاشير',
        () => scope.fetchPosSoldItems(limit: limit),
      ),
    ]);
    if (!mounted ||
        request != _request ||
        _scope != scope ||
        !scope.isCurrent) {
      return;
    }
    final app = results[0];
    final pos = results[1];
    setState(() {
      _appSoldItems = app.items ?? _appSoldItems;
      _posSoldItems = pos.items ?? _posSoldItems;
      _appSalesError = app.error;
      _posSalesError = pos.error;
      _loading = false;
    });
  }

  Future<({List<MerchantSoldItem>? items, String? error})> _loadSoldItems(
    String source,
    Future<List<MerchantSoldItem>> Function() load,
  ) async {
    try {
      return (items: await load(), error: null);
    } on PostgrestException catch (error) {
      if (kDebugMode) {
        debugPrint(
          'FBS $source PostgrestException: message=${error.message}, '
          'code=${error.code}, details=${error.details}',
        );
      }
      return (items: null, error: error.message);
    } catch (error) {
      if (kDebugMode) debugPrint('FBS $source: $error');
      return (items: null, error: error.toString());
    }
  }

  Future<void> _changeOrder(OrderModel order, {bool reject = false}) async {
    final scope = _scope;
    if (scope == null || !scope.isCurrent || !_updating.add(order.id)) return;
    setState(() {});
    try {
      if (reject) {
        await scope.rejectKitchenOrder(order);
      } else {
        await scope.advanceKitchenOrder(order);
      }
      if (!mounted || _scope != scope || !scope.isCurrent) return;
      widget.onKitchenOrderChanged?.call();
      await _refresh(quiet: true);
    } catch (error) {
      if (mounted && _scope == scope && scope.isCurrent) {
        final message = error is PostgrestException
            ? error.message
            : 'تغيّرت حالة الطلب أو تعذر تحديثه.';
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(message)));
        await _refresh(quiet: true);
      }
    } finally {
      if (mounted) setState(() => _updating.remove(order.id));
    }
  }

  Future<void> _confirmRejection(OrderModel order) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('رفض الطلب'),
        content: const Text('سيُلغى طلب هذا المطعم. هل تريد تأكيد الرفض؟'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('رجوع'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('تأكيد الرفض'),
          ),
        ],
      ),
    );
    if (mounted && confirmed == true) await _changeOrder(order, reject: true);
  }

  Future<void> _toggleAcceptingOrders(bool accepting) async {
    final scope = _scope;
    if (scope == null || !scope.isCurrent || _updatingStore) return;
    setState(() => _updatingStore = true);
    try {
      final store = await scope.setAcceptingOrders(accepting);
      if (mounted && _scope == scope && scope.isCurrent) {
        setState(() => _acceptingOrders = store.isAcceptingOrders);
      }
    } catch (_) {
      if (mounted && _scope == scope && scope.isCurrent) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('تعذر تحديث حالة استقبال الطلبات.')),
        );
      }
    } finally {
      if (mounted && _scope == scope) setState(() => _updatingStore = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scope = _scope;
    if (scope != null && scope.isCurrent && scope.isRestaurant) {
      final kitchenView = KitchenOrdersTabView(
        key: ValueKey(scope.storeId),
        orders: _orders,
        isAcceptingOrders: widget.isAcceptingOrders ?? _acceptingOrders,
        onToggleAcceptingOrders: widget.isUpdatingStore || _updatingStore
            ? null
            : widget.onToggleAcceptingOrders ?? _toggleAcceptingOrders,
        usesPlatformDelivery: scope.store.usesPlatformDelivery,
        isLoading: _loading,
        loadFailed: _failed,
        updatingOrders: _updating,
        onAdvance: _changeOrder,
        onReject: _confirmRejection,
        onRefresh: _refresh,
      );
      if (widget.scope != null) return kitchenView;
      return Scaffold(
        appBar: AppBar(title: const Text('طلبات المطبخ')),
        body: SafeArea(child: kitchenView),
      );
    }
    if (_loading && _scope == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (scope?.isCurrent != true) {
      return Center(
        child: _failed
            ? TextButton(
                onPressed: _bindStore,
                child: const Text('تعذر تحميل المتجر. إعادة المحاولة'),
              )
            : const Text('لا يوجد متجر مرتبط بالحساب الحالي'),
      );
    }

    final soldItems = [..._appSoldItems, ..._posSoldItems]
      ..sort((first, second) {
        if (first.soldAt == null && second.soldAt != null) return 1;
        if (second.soldAt == null && first.soldAt != null) return -1;
        final dateOrder = second.soldAt?.compareTo(first.soldAt!) ?? 0;
        return dateOrder != 0 ? dateOrder : second.id.compareTo(first.id);
      });
    final visibleItemCount = soldItems.length > _limit
        ? _limit
        : soldItems.length;
    final appError = _appSalesError;
    final posError = _posSalesError;
    final hasError = appError != null || posError != null;

    final soldItemsView = Directionality(
      textDirection: TextDirection.rtl,
      child: RefreshIndicator(
        onRefresh: _refresh,
        child: CustomScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            if (_loading)
              const SliverToBoxAdapter(child: LinearProgressIndicator()),
            if (hasError)
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                sliver: SliverToBoxAdapter(
                  child: _SoldItemsError(
                    appError: appError,
                    posError: posError,
                    onRetry: _loading ? null : _refresh,
                  ),
                ),
              ),
            if (visibleItemCount > 0)
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                sliver: SliverList.separated(
                  itemCount: visibleItemCount,
                  separatorBuilder: (_, _) => const SizedBox(height: 10),
                  itemBuilder: (_, index) => _SoldItemCard(
                    key: ValueKey(soldItems[index].id),
                    item: soldItems[index],
                  ),
                ),
              ),
            if (visibleItemCount == 0 && !hasError && !_loading)
              const SliverFillRemaining(
                hasScrollBody: false,
                child: Center(child: Text('لا توجد أصناف مباعة')),
              ),
            if (soldItems.length > visibleItemCount)
              SliverToBoxAdapter(
                child: Center(
                  child: TextButton(
                    onPressed: _loading
                        ? null
                        : () {
                            _limit += _pageSize;
                            _refresh();
                          },
                    child: const Text('عرض المزيد'),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
    if (widget.scope != null) return soldItemsView;
    return Scaffold(
      appBar: AppBar(title: const Text('الأصناف المباعة')),
      body: SafeArea(child: soldItemsView),
    );
  }
}

class _SoldItemsError extends StatelessWidget {
  const _SoldItemsError({this.appError, this.posError, required this.onRetry});

  final String? appError;
  final String? posError;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('تعذر تحديث الطلبات', style: theme.textTheme.titleSmall),
            if (appError case final error?) Text('مبيعات التطبيق\n$error'),
            if (posError case final error?) Text('مبيعات الكاشير\n$error'),
            TextButton.icon(
              onPressed: onRetry,
              icon: const Icon(Icons.refresh),
              label: const Text('إعادة المحاولة'),
            ),
          ],
        ),
      ),
    );
  }
}

class _SoldItemCard extends StatelessWidget {
  const _SoldItemCard({super.key, required this.item});

  final MerchantSoldItem item;

  String get _statusLabel {
    final status = item.status?.trim().toLowerCase();
    if (status == null || status.isEmpty) return 'الحالة غير مسجّلة';
    if (!item.isPos) return OrderStatus.fromString(status).displayName;
    return switch (status) {
      'completed' => 'تم البيع',
      'returned' || 'refunded' => 'مرتجع',
      'cancelled' || 'canceled' || 'rejected' => 'ملغي',
      _ => item.status!,
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final metadata = [item.brand, item.size]
        .whereType<String>()
        .map((value) => value.trim())
        .where((value) => value.isNotEmpty)
        .join(' • ');
    final date = item.soldAt?.toLocal();
    final returned =
        item.isPos &&
        const {'returned', 'refunded'}.contains(item.status?.toLowerCase());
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
                    imageUrl: item.imageUrl ?? '',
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
                      Text(item.productName, style: theme.textTheme.titleSmall),
                      if (metadata.isNotEmpty)
                        Text(metadata, style: theme.textTheme.bodySmall),
                      Text(
                        '${item.isPos ? 'فاتورة' : 'طلب'} ${item.documentNumber}',
                        style: theme.textTheme.bodySmall,
                      ),
                      if (date != null)
                        Text(
                          '${Helpers.formatDate(date)} ${Helpers.formatTime(date, format: 'HH:mm')}',
                          textDirection: TextDirection.ltr,
                          style: theme.textTheme.bodySmall,
                        )
                      else
                        const Text('تاريخ البيع غير مسجّل'),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('×${item.quantity}', textDirection: TextDirection.ltr),
                Text('سعر البيع ${Helpers.formatCurrency(item.unitPrice)}'),
                Text(
                  'إجمالي البند ${Helpers.formatCurrency(item.totalPrice)}',
                  style: theme.textTheme.labelLarge,
                ),
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: returned
                        ? colors.errorContainer
                        : colors.secondaryContainer,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    child: Text(
                      _statusLabel,
                      style: TextStyle(
                        color: returned
                            ? colors.onErrorContainer
                            : colors.onSecondaryContainer,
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

enum _KitchenFilter {
  all('الكل'),
  pending('في الانتظار'),
  preparing('قيد التحضير'),
  ready('جاهز للكابتن');

  const _KitchenFilter(this.label);

  final String label;

  bool includes(OrderStatus status) => switch (this) {
    all => true,
    pending => status == OrderStatus.pending,
    preparing =>
      status == OrderStatus.confirmed || status == OrderStatus.preparing,
    ready => status == OrderStatus.ready,
  };
}

class KitchenOrdersTabView extends StatefulWidget {
  const KitchenOrdersTabView({
    super.key,
    required this.orders,
    required this.isAcceptingOrders,
    required this.onToggleAcceptingOrders,
    required this.usesPlatformDelivery,
    required this.isLoading,
    required this.loadFailed,
    required this.updatingOrders,
    required this.onAdvance,
    required this.onReject,
    required this.onRefresh,
  });

  final List<OrderModel> orders;
  final bool isAcceptingOrders;
  final ValueChanged<bool>? onToggleAcceptingOrders;
  final bool usesPlatformDelivery;
  final bool isLoading;
  final bool loadFailed;
  final Set<String> updatingOrders;
  final ValueChanged<OrderModel> onAdvance;
  final ValueChanged<OrderModel> onReject;
  final Future<void> Function() onRefresh;

  @override
  State<KitchenOrdersTabView> createState() => _KitchenOrdersTabViewState();
}

class _KitchenOrdersTabViewState extends State<KitchenOrdersTabView> {
  _KitchenFilter _filter = _KitchenFilter.all;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final counts = {
      for (final filter in _KitchenFilter.values)
        filter: widget.orders
            .where((order) => filter.includes(order.status))
            .length,
    };
    final visibleOrders = widget.orders
        .where((order) => _filter.includes(order.status))
        .toList();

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
                  onChanged: widget.onToggleAcceptingOrders,
                  subtitle:
                      '${counts[_KitchenFilter.pending]} طلب جديد • '
                      '${counts[_KitchenFilter.preparing]} داخل المطبخ',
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
                    for (final filter in _KitchenFilter.values)
                      ChoiceChip(
                        label: Text(
                          '${filter == _KitchenFilter.ready && !widget.usesPlatformDelivery ? 'جاهز للاستلام' : filter.label} (${counts[filter]})',
                        ),
                        selected: _filter == filter,
                        selectedColor: colors.primary,
                        labelStyle: _filter == filter
                            ? TextStyle(color: colors.onPrimary)
                            : null,
                        showCheckmark: false,
                        onSelected: (_) => setState(() => _filter = filter),
                      ),
                  ],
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
                    label: const Text('تعذر تحديث الطلبات. إعادة المحاولة'),
                  ),
                ),
              ),
            if (visibleOrders.isNotEmpty)
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
                sliver: SliverList.separated(
                  itemCount: visibleOrders.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 12),
                  itemBuilder: (context, index) {
                    final order = visibleOrders[index];
                    return _KitchenOrderCard(
                      key: ValueKey(order.id),
                      order: order,
                      updating: widget.updatingOrders.contains(order.id),
                      usesPlatformDelivery: widget.usesPlatformDelivery,
                      onAdvance: () => widget.onAdvance(order),
                      onReject: () => widget.onReject(order),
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
                          Icons.receipt_long_rounded,
                          color: colors.onSurfaceVariant,
                          size: 36,
                        ),
                        const SizedBox(height: 10),
                        Text(
                          _filter == _KitchenFilter.all
                              ? 'لا توجد طلبات نشطة في المطبخ'
                              : 'لا توجد طلبات بهذه الحالة حالياً',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.titleSmall,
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

class _KitchenOrderCard extends StatelessWidget {
  const _KitchenOrderCard({
    super.key,
    required this.order,
    required this.updating,
    required this.usesPlatformDelivery,
    required this.onAdvance,
    required this.onReject,
  });

  final OrderModel order;
  final bool updating;
  final bool usesPlatformDelivery;
  final VoidCallback onAdvance;
  final VoidCallback onReject;

  Future<void> _copyNumber(BuildContext context, String number) async {
    var message = 'تم نسخ رقم الطلب';
    try {
      await Clipboard.setData(ClipboardData(text: number));
    } on PlatformException {
      message = 'تعذر نسخ رقم الطلب';
    }
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 1)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final orderNumber = order.orderNumber ?? '#${order.id.split('-').first}';
    final notes = order.deliveryNotes?.trim() ?? '';
    final dark = theme.brightness == Brightness.dark;
    final accent = switch (order.status) {
      OrderStatus.pending =>
        dark ? Colors.orange.shade200 : Colors.orange.shade900,
      OrderStatus.confirmed || OrderStatus.preparing =>
        dark ? Colors.blue.shade200 : Colors.blue.shade900,
      OrderStatus.ready => dark ? Colors.green.shade200 : Colors.green.shade900,
      _ => colors.primary,
    };
    final statusLabel = order.status == OrderStatus.ready
        ? 'جاهز للاستلام'
        : order.status.displayName;
    final action = switch (MerchantStoreScope.nextKitchenStatus(order.status)) {
      OrderStatus.preparing when order.status == OrderStatus.pending => (
        'قبول وبدء التحضير',
        Icons.check_circle_outline_rounded,
      ),
      OrderStatus.preparing => ('جاري التحضير', Icons.soup_kitchen_outlined),
      OrderStatus.ready => (
        usesPlatformDelivery
            ? 'جاهز للاستلام (استدعاء الكابتن)'
            : 'جاهز للاستلام',
        Icons.takeout_dining_rounded,
      ),
      _ => null,
    };
    final minutes = DateTime.now().difference(order.createdAt).inMinutes;
    final elapsed = minutes > 0 && minutes < 60
        ? 'منذ $minutes د'
        : Helpers.timeAgo(order.createdAt);
    final headerColor = Color.alphaBlend(
      accent.withValues(alpha: 0.08),
      colors.surfaceContainerLowest,
    );

    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      color: colors.surfaceContainerLowest,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: accent.withValues(alpha: 0.26)),
      ),
      child: ExpansionTile(
        key: PageStorageKey('kitchen:${order.id}'),
        initiallyExpanded: true,
        shape: const Border(),
        collapsedShape: const Border(),
        backgroundColor: headerColor,
        collapsedBackgroundColor: headerColor,
        iconColor: accent,
        collapsedIconColor: accent,
        expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
        childrenPadding: const EdgeInsets.fromLTRB(14, 8, 14, 14),
        leading: DecoratedBox(
          decoration: BoxDecoration(
            color: accent.withValues(alpha: 0.13),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Icon(Icons.restaurant_menu_rounded, color: accent, size: 20),
          ),
        ),
        title: GestureDetector(
          onLongPress: () => _copyNumber(context, orderNumber),
          child: Text(
            orderNumber,
            style: const TextStyle(fontWeight: FontWeight.bold),
            textDirection: TextDirection.ltr,
            textAlign: TextAlign.right,
          ),
        ),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Wrap(
            spacing: 6,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              DecoratedBox(
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 2,
                  ),
                  child: Text(
                    statusLabel,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: accent,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),
              Text('${order.items.length} أصناف • $elapsed'),
            ],
          ),
        ),
        children: [
          if (order.items.isEmpty)
            const Text('في انتظار وصول أصناف الطلب')
          else
            DecoratedBox(
              decoration: BoxDecoration(
                color: colors.surfaceContainerLow,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: Column(
                  children: [
                    for (final (index, item) in order.items.indexed) ...[
                      if (index > 0) const Divider(height: 16),
                      _KitchenOrderItem(item: item),
                    ],
                  ],
                ),
              ),
            ),
          if (notes.isNotEmpty) ...[
            const SizedBox(height: 10),
            DecoratedBox(
              decoration: BoxDecoration(
                color: colors.tertiaryContainer,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.sticky_note_2_outlined,
                      size: 18,
                      color: colors.onTertiaryContainer,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'ملاحظات العميل\n$notes',
                        style: TextStyle(color: colors.onTertiaryContainer),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
          if (order.items.isNotEmpty) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                const Expanded(child: Text('إجمالي قيمة الطلب')),
                Text(
                  Helpers.formatCurrency(order.totalAmount),
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: colors.primary,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
          ],
          if (action != null) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: updating || order.items.isEmpty
                        ? null
                        : onAdvance,
                    icon: Icon(action.$2),
                    label: Text(updating ? 'جارٍ تحديث الطلب…' : action.$1),
                  ),
                ),
                if (order.status == OrderStatus.pending) ...[
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed:
                        updating ||
                            order.items.isEmpty ||
                            order.captainId != null
                        ? null
                        : onReject,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: colors.error,
                    ),
                    child: const Text('رفض'),
                  ),
                ],
              ],
            ),
          ] else if (order.status == OrderStatus.ready) ...[
            const SizedBox(height: 10),
            DecoratedBox(
              decoration: BoxDecoration(
                color: accent.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: Row(
                  children: [
                    Icon(
                      usesPlatformDelivery
                          ? Icons.delivery_dining_rounded
                          : Icons.takeout_dining_rounded,
                      color: accent,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        usesPlatformDelivery
                            ? 'الطلب جاهز وفي انتظار استلام الكابتن'
                            : 'الطلب جاهز للاستلام من المطعم',
                        style: TextStyle(
                          color: accent,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _KitchenOrderItem extends StatelessWidget {
  const _KitchenOrderItem({required this.item});

  final OrderItemModel item;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final details = _orderItemSelections(item);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            color: colors.primary,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Text(
              '×${item.quantity}',
              style: TextStyle(color: colors.onPrimary),
            ),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(item.productName, style: theme.textTheme.titleSmall),
              for (final detail in details)
                Text(detail, style: theme.textTheme.bodySmall),
            ],
          ),
        ),
        const SizedBox(width: 8),
        Text(
          Helpers.formatCurrency(item.totalPrice),
          style: theme.textTheme.labelMedium,
        ),
      ],
    );
  }
}

Iterable<String> _orderItemSelections(OrderItemModel item) sync* {
  final options = item.selectedOptions ?? const <String, dynamic>{};
  final attributes = options.entries
      .where((entry) => entry.key != 'addons' && entry.value is String)
      .map((entry) => '${entry.key}: ${entry.value}');
  if (attributes.isNotEmpty) yield attributes.join(' • ');
  final addons = options['addons'];
  if (addons is List) {
    final names = addons
        .whereType<Map>()
        .map((addon) => addon['name'])
        .whereType<String>();
    if (names.isNotEmpty) yield names.join(' • ');
  }
  final instructions = item.specialInstructions?.trim();
  if (instructions != null && instructions.isNotEmpty) yield instructions;
}
