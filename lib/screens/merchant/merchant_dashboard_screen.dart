import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:ell_tall_market/providers/locale_provider.dart';
import 'package:ell_tall_market/providers/supabase_provider.dart';
import 'package:ell_tall_market/providers/merchant_provider.dart';
import 'package:ell_tall_market/providers/notification_provider.dart';
import 'package:ell_tall_market/services/notification_service.dart';
import 'package:ell_tall_market/services/store_wallet_service.dart';
import 'package:ell_tall_market/models/order_model.dart';
import 'package:ell_tall_market/models/store_model.dart';
import 'package:ell_tall_market/models/merchant_model.dart';
import 'package:ell_tall_market/services/merchant_store_scope.dart';
import 'package:ell_tall_market/utils/app_routes.dart';
import 'package:ell_tall_market/screens/merchant/merchant_products_screen.dart';
import 'package:ell_tall_market/screens/merchant/restaurant_menu_screen.dart';
import 'package:ell_tall_market/screens/merchant/merchant_orders_screen.dart';
import 'package:ell_tall_market/screens/merchant/merchant_settings_screen.dart';
import 'package:ell_tall_market/screens/merchant/merchant_coupons_screen.dart';
import 'package:ell_tall_market/screens/merchant/merchant_reports_screen.dart';
import 'package:ell_tall_market/screens/merchant/merchant_help_screen.dart';
import 'package:ell_tall_market/core/logger.dart';
import 'package:ell_tall_market/widgets/app_shimmer.dart';
import 'package:ell_tall_market/models/notification_model.dart';
import 'package:ell_tall_market/utils/app_colors.dart';
import 'package:ell_tall_market/utils/helpers.dart';
import 'package:ell_tall_market/utils/responsive_helper.dart';
import 'package:ell_tall_market/widgets/safe_network_image.dart';

class MerchantDashboardScreen extends StatefulWidget {
  const MerchantDashboardScreen({super.key});

  @override
  State<MerchantDashboardScreen> createState() =>
      _MerchantDashboardScreenState();
}

class _MerchantDashboardScreenState extends State<MerchantDashboardScreen> {
  int _selectedIndex = 0;
  bool _isInitialized = false; // لمنع التحديث المستمر
  bool _isLoadingData = false;
  String? _storeId; // تخزين معرف المتجر الحالي لتجنب الاستعلام المتكرر
  StoreModel? _store; // تخزين بيانات المتجر بالكامل لتتبع حالته
  bool _isLoadingStatus = false; // لتجنب النقرات المتكررة أثناء تغيير حالة المتجر

  String? _currentUserId; // لتتبع المستخدم الحالي
  double? _walletBalance;
  int _walletRequest = 0;
  int _freeTrialMonths = 2;
  bool _isActivatingTrial = false;
  MerchantDashboardSummary? _summary;
  WarehouseReport? _warehouseReport;
  List<WarehouseStockAlert>? _warehouseAlerts;
  List<MerchantSoldItem>? _warehouseRecentSales;
  ({String? tier, String? status, DateTime? expiresAt, bool trialUsed})?
      _warehouseSubscription;
  int _warehouseHomeRequest = 0;
  MerchantStoreScope? _scope;
  RealtimeChannel? _storeChannel;
  int _storeSubscription = 0;

  bool get _isRestaurant => _scope?.isRestaurant == true;
  String get _productsTabLabel => _isRestaurant ? 'قائمة المطعم' : 'مخزون المستودع';
  String get _ordersTabLabel => _isRestaurant ? 'طلبات المطبخ' : 'الأصناف المباعة';
  List<OrderModel> _recentOrders = [];

  @override
  void initState() {
    super.initState();
    // تحميل البيانات فور توفر المستخدم الحالي بعد أول فريم
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final authProvider = Provider.of<SupabaseProvider>(
        context,
        listen: false,
      );
      if (authProvider.currentUser?.id != null) {
        _currentUserId = authProvider.currentUser!.id;
        _loadData();
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // نراقب تغيّر المستخدم تلقائياً عبر الاستماع للمزوّد
    final authProvider = Provider.of<SupabaseProvider>(context);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _handleAuthChange(authProvider.currentUser?.id);
    });
  }

  void _handleAuthChange(String? currentUserId) {
    // لو المستخدم اتغير
    if (_currentUserId != currentUserId) {
      if (_currentUserId != null) {
        // مسح بيانات التاجر السابق فوراً
        final merchantProvider = Provider.of<MerchantProvider>(
          context,
          listen: false,
        );
        merchantProvider.clearData();
      }
      _storeId = null;
      _store = null;
      _stopWatchingStore();
      _scope = null;
      _selectedIndex = 0;
      _summary = null;
      _recentOrders = [];
      _clearWarehouseHome();
      _walletBalance = null;
      _currentUserId = currentUserId;
      _isInitialized = false;

      // تحميل البيانات الجديدة فور توفر المستخدم
      if (currentUserId != null) {
        Future.microtask(() => _loadData());
      }
    } else if (!_isInitialized && currentUserId != null) {
      // نفس المستخدم لكن البيانات مش محملة
      Future.microtask(() => _loadData());
    }
  }

  Future<void> _loadData({bool force = false}) async {
    if (_isLoadingData || (_isInitialized && !force) || !mounted) return;
    final auth = context.read<SupabaseProvider>();
    final userId = auth.currentUser?.id;
    if (userId == null) return;

    _isLoadingData = true;
    try {
      final merchantProvider = context.read<MerchantProvider>();
      if (merchantProvider.selectedMerchant?.id != userId) {
        await merchantProvider.fetchMerchantByProfileId(userId, includeStatistics: false);
      }
      if (!mounted || auth.currentUser?.id != userId) return;

      final scope = await MerchantStoreScope.resolve();
      if (!mounted || auth.currentUser?.id != userId) return;
      if (scope == null) {
        _stopWatchingStore();
        setState(() {
          _scope = null;
          _store = null;
          _storeId = null;
          _selectedIndex = 0;
          _summary = null;
          _recentOrders = [];
          _walletBalance = null;
          _clearWarehouseHome();
          _isInitialized = true;
        });
        return;
      }

      final notificationProvider = context.read<NotificationProvider>();
      final setting = await Supabase.instance.client
          .from('settings')
          .select('setting_value')
          .eq('setting_key', 'merchant_free_trial_months')
          .maybeSingle()
          .catchError((Object error) {
            AppLogger.warning('تعذر تحميل إعداد الفترة المجانية: $error');
            return null;
          });
      if (!mounted || !scope.isCurrent) return;

      setState(() {
        if (_scope?.storeId != scope.storeId ||
            _scope?.usesFoodDashboard != scope.usesFoodDashboard) {
          _clearWarehouseHome();
          _walletBalance = null;
          _summary = null;
          _recentOrders = [];
        }
        _scope = scope;
        _storeId = scope.storeId;
        _store = scope.store;
        _freeTrialMonths = int.tryParse(setting?['setting_value'].toString() ?? '') ?? _freeTrialMonths;
      });

      _watchStore(scope);
      final summaryFuture = scope.usesFoodDashboard
          ? _readHomeSection(scope.fetchSummary, 'ملخص المتجر')
          : null;
      final ordersFuture = scope.usesFoodDashboard
          ? _readHomeSection(() => scope.fetchOrders(limit: 5), 'الطلبات الأخيرة')
          : null;
      final warehouseFuture = scope.usesFoodDashboard
          ? null
          : _loadWarehouseHome(scope);
      final walletFuture = _loadWalletBalance(scope);
      final summary = await summaryFuture;
      final orders = await ordersFuture;
      await warehouseFuture;
      await walletFuture;
      if (!mounted || _scope != scope || !scope.isCurrent) return;

      setState(() {
        _summary = summary;
        _recentOrders = orders ?? [];
        _isInitialized = true;
      });

      await notificationProvider.loadStoreNotifications(scope.storeId);
      if (scope.isCurrent) {
        await NotificationServiceEnhanced.instance.saveDeviceTokenForStore(scope.storeId);
      }
    } catch (error) {
      AppLogger.error('تعذر تحميل لوحة التاجر', error);
      if (mounted && auth.currentUser?.id == userId) {
        setState(() => _isInitialized = true);
      }
    } finally {
      _isLoadingData = false;
      if (mounted && auth.currentUser?.id != null && auth.currentUser?.id != userId) {
        Future.microtask(_loadData);
      }
    }
  }

  Future<void> _loadWalletBalance(MerchantStoreScope scope) async {
    final request = ++_walletRequest;

    try {
      scope.check();
      final wallet = scope.usesFoodDashboard
          ? await StoreWalletService.getOrCreateWallet(scope.storeId)
          : await Supabase.instance.client
                .from('store_wallets')
                .select('balance')
                .eq('store_id', scope.storeId)
                .maybeSingle();
      final balance = (wallet?['balance'] as num?)?.toDouble();
      if (mounted && request == _walletRequest &&
          _scope == scope && scope.isCurrent) {
        setState(() {
          _walletBalance = scope.usesFoodDashboard ? balance ?? 0.0 : balance;
        });
      }
    } catch (e) {
      AppLogger.warning('⚠️ فشل تحميل رصيد المحفظة', e);
    }
  }

  void _clearWarehouseHome() {
    _warehouseHomeRequest++;
    _warehouseReport = null;
    _warehouseAlerts = null;
    _warehouseRecentSales = null;
    _warehouseSubscription = null;
  }

  Future<T?> _readHomeSection<T>(
    Future<T> Function() read,
    String section,
  ) async {
    try {
      return await read();
    } catch (error) {
      AppLogger.error('تعذر تحميل $section', error);
      return null;
    }
  }

  Future<void> _loadWarehouseHome(MerchantStoreScope scope) async {
    final request = ++_warehouseHomeRequest;
    final (report, alerts, recent, subscription) = await (
      _readHomeSection(
        () => scope.fetchWarehouseReport(WarehouseReportPeriod.all),
        'مؤشرات المستودع',
      ),
      _readHomeSection(scope.fetchWarehouseStockAlerts, 'تنبيهات المخزون'),
      _readHomeSection(scope.fetchRecentWarehouseSales, 'الأصناف المباعة مؤخرًا'),
      _readHomeSection(() => _loadWarehouseSubscription(scope), 'بيانات الاشتراك'),
    ).wait;
    if (!mounted || request != _warehouseHomeRequest ||
        _scope != scope || !scope.isCurrent) {
      return;
    }
    setState(() {
      _warehouseReport = report;
      _warehouseAlerts = alerts;
      _warehouseRecentSales = recent;
      _warehouseSubscription = subscription;
    });
  }

  Future<({String? tier, String? status, DateTime? expiresAt, bool trialUsed})>
  _loadWarehouseSubscription(MerchantStoreScope scope) async {
    scope.check();
    final row = await Supabase.instance.client
        .from('merchants')
        .select('status, package_expiry_date, trial_used, subscription_tiers(name)')
        .eq('id', scope.store.merchantId)
        .maybeSingle();
    scope.check();
    final tier = row?['subscription_tiers'] as Map?;
    return (
      tier: tier?['name'] as String?,
      status: row?['status'] as String?,
      expiresAt: DateTime.tryParse(row?['package_expiry_date']?.toString() ?? ''),
      trialUsed: row?['trial_used'] == true,
    );
  }

  Future<String?> _ensureStoreId(MerchantProvider merchantProvider) async {
    final userId = Supabase.instance.client.auth.currentUser?.id;
    if (userId == null || merchantProvider.selectedMerchant?.id != userId) return null;
    final scope = await MerchantStoreScope.resolve(storeId: _storeId);
    return scope?.storeId;
  }

  @override
  Widget build(BuildContext context) {
    final merchantProvider = Provider.of<MerchantProvider>(context);
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final localeProvider = Provider.of<LocaleProvider>(context);
    final isArabic = localeProvider.locale.languageCode == 'ar';
    final isWide = MediaQuery.sizeOf(context).width >= 1200;

    return Directionality(
      textDirection: isArabic ? TextDirection.rtl : TextDirection.ltr,
      child: PopScope(
        canPop: false,
        onPopInvokedWithResult: (bool didPop, dynamic result) async {
          if (didPop) return;

          if (_selectedIndex != 0) {
            setState(() => _selectedIndex = 0);
            return;
          }

          if (context.mounted) {
            Navigator.of(context).pop(result);
          }
        },
        child: Scaffold(
          appBar: AppBar(
            automaticallyImplyLeading: !isWide,
            title: Text(
              _store?.name ?? merchantProvider.selectedMerchant?.storeName ?? 'لوحة تحكم المتجر',
            ),
            centerTitle: true,
            elevation: 0,
            bottom: _isRestaurant &&
                    _scope?.isCurrent == true &&
                    _selectedIndex != 1 &&
                    _selectedIndex != 2
                ? PreferredSize(preferredSize: const Size.fromHeight(60), child: _buildKitchenStatusToggle())
                : null,
            actions: [
              // زر العودة للرئيسية
              IconButton(
                icon: const Icon(Icons.home_outlined),
                onPressed: () {
                  Navigator.pushReplacementNamed(context, AppRoutes.home);
                },
                tooltip: 'العودة للرئيسية',
              ),
              // إشعارات التاجر
              Consumer<NotificationProvider>(
                builder: (context, notificationProvider, child) {
                  final unreadCount = notificationProvider
                      .getUnreadCountForRole('merchant');
                  return Stack(
                    children: [
                      IconButton(
                        icon: const Icon(Icons.notifications_outlined),
                        onPressed: () {
                          showModalBottomSheet(
                            context: context,
                            isScrollControlled: true,
                            useSafeArea: true,
                            backgroundColor: Colors.transparent,
                            builder: (context) => DraggableScrollableSheet(
                              initialChildSize: 0.7,
                              minChildSize: 0.5,
                              maxChildSize: 0.95,
                              builder: (context, scrollController) {
                                return Container(
                                  decoration: BoxDecoration(
                                    color: Theme.of(
                                      context,
                                    ).scaffoldBackgroundColor,
                                    borderRadius: const BorderRadius.vertical(
                                      top: Radius.circular(20),
                                    ),
                                  ),
                                  child: SafeArea(
                                    child: Column(
                                      children: [
                                        // Handle bar
                                        Container(
                                          margin: const EdgeInsets.only(
                                            top: 12,
                                          ),
                                          width: 40,
                                          height: 4,
                                          decoration: BoxDecoration(
                                            color: Colors.grey[300],
                                            borderRadius: BorderRadius.circular(
                                              2,
                                            ),
                                          ),
                                        ),
                                        // Header
                                        Padding(
                                          padding: const EdgeInsets.all(16),
                                          child: Row(
                                            children: [
                                              const Icon(
                                                Icons.notifications_rounded,
                                              ),
                                              const SizedBox(width: 8),
                                              const Text(
                                                'الإشعارات',
                                                style: TextStyle(
                                                  fontSize: 20,
                                                  fontWeight: FontWeight.bold,
                                                ),
                                              ),
                                              const Spacer(),
                                              if (unreadCount > 0)
                                                Row(
                                                  mainAxisSize:
                                                      MainAxisSize.min,
                                                  children: [
                                                    TextButton.icon(
                                                      onPressed: () async {
                                                        // الحصول على storeId
                                                        final merchantProvider =
                                                            Provider.of<
                                                              MerchantProvider
                                                            >(
                                                              context,
                                                              listen: false,
                                                            );
                                                        final storeId =
                                                            await _ensureStoreId(
                                                              merchantProvider,
                                                            );
                                                        if (storeId != null) {
                                                          await notificationProvider
                                                              .markAllAsReadForStore(
                                                                storeId,
                                                              );
                                                        }
                                                      },
                                                      icon: const Icon(
                                                        Icons.mark_email_read,
                                                        size: 18,
                                                      ),
                                                      label: const Text(
                                                        'قراءة الكل',
                                                      ),
                                                      style: TextButton.styleFrom(
                                                        padding:
                                                            const EdgeInsets.symmetric(
                                                              horizontal: 8,
                                                              vertical: 8,
                                                            ),
                                                      ),
                                                    ),
                                                    IconButton(
                                                      onPressed: () {
                                                        showDialog(
                                                          context: context,
                                                          builder: (context) => AlertDialog(
                                                            title: const Text(
                                                              'حذف جميع الإشعارات',
                                                            ),
                                                            content: const Text(
                                                              'هل أنت متأكد من حذف جميع الإشعارات؟',
                                                            ),
                                                            actions: [
                                                              TextButton(
                                                                onPressed: () =>
                                                                    Navigator.pop(
                                                                      context,
                                                                    ),
                                                                child:
                                                                    const Text(
                                                                      'إلغاء',
                                                                    ),
                                                              ),
                                                              TextButton(
                                                                onPressed: () async {
                                                                  // الحصول على storeId
                                                                  final merchantProvider =
                                                                      Provider.of<
                                                                        MerchantProvider
                                                                      >(
                                                                        context,
                                                                        listen:
                                                                            false,
                                                                      );
                                                                  final storeId =
                                                                      await _ensureStoreId(
                                                                        merchantProvider,
                                                                      );
                                                                  if (storeId !=
                                                                      null) {
                                                                    await notificationProvider
                                                                        .deleteStoreNotifications(
                                                                          storeId,
                                                                        );
                                                                    if (context
                                                                        .mounted) {
                                                                      Navigator.pop(
                                                                        context,
                                                                      );
                                                                      ScaffoldMessenger.of(
                                                                        context,
                                                                      ).showSnackBar(
                                                                        const SnackBar(
                                                                          content: Text(
                                                                            'تم حذف جميع الإشعارات',
                                                                          ),
                                                                          backgroundColor:
                                                                              Colors.red,
                                                                        ),
                                                                      );
                                                                    }
                                                                  }
                                                                },
                                                                child: const Text(
                                                                  'حذق',
                                                                  style: TextStyle(
                                                                    color: Colors
                                                                        .red,
                                                                  ),
                                                                ),
                                                              ),
                                                            ],
                                                          ),
                                                        );
                                                      },
                                                      icon: const Icon(
                                                        Icons.delete_outline,
                                                        size: 20,
                                                      ),
                                                      tooltip: 'مسح الكل',
                                                    ),
                                                  ],
                                                ),
                                            ],
                                          ),
                                        ),
                                        const Divider(height: 1),
                                        // Notifications list
                                        Expanded(
                                          child:
                                              _NotificationsBottomSheetContent(
                                                targetRole: 'merchant',
                                                scrollController:
                                                    scrollController,
                                              ),
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                          );
                        },
                        tooltip: 'الإشعارات',
                      ),
                      if (unreadCount > 0)
                        Positioned(
                          right: 8,
                          top: 8,
                          child: Container(
                            padding: const EdgeInsets.all(2),
                            decoration: BoxDecoration(
                              color: colorScheme.error,
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: colorScheme.primary,
                                width: 1.5,
                              ),
                            ),
                            constraints: const BoxConstraints(
                              minWidth: 16,
                              minHeight: 16,
                            ),
                            child: Text(
                              unreadCount > 99 ? '99+' : unreadCount.toString(),
                              style: TextStyle(
                                color: colorScheme.onError,
                                fontSize: 9,
                                fontWeight: FontWeight.bold,
                              ),
                              textAlign: TextAlign.center,
                            ),
                          ),
                        ),
                    ],
                  );
                },
              ),
            ],
          ),
          drawer: !isWide ? _buildDrawer() : null,
          body: isWide
              ? Row(
                  children: [
                    _buildMerchantSidebar(colorScheme, textTheme),
                    const VerticalDivider(width: 1),
                    Expanded(child: _buildMerchantBody()),
                  ],
                )
              : _buildMerchantBody(),
          bottomNavigationBar: !isWide
              ? MerchantDashboardNavigationBar(
                  isRestaurant: _isRestaurant,
                  selectedIndex: _selectedIndex,
                  onDestinationSelected:
                      _scope?.isCurrent == true ? _selectTab : null,
                )
              : null,
        ),
      ),
    );
  }

  Widget _buildMerchantBody() {
    final scope = _scope;
    if (scope == null || !scope.isCurrent) return _buildDashboardHome();
    final viewKey = '${scope.storeId}:${scope.store.fulfillmentType}:'
        '${scope.usesFoodDashboard}';
    return ResponsiveCenter(
      maxWidth: 1000,
      child: SafeArea(
        child: IndexedStack(
          index: _selectedIndex,
          children: [
            _buildDashboardHome(),
            if (scope.isRestaurant)
              RestaurantMenuScreen(
                key: ValueKey('menu:$viewKey'),
                scope: scope,
                isAcceptingOrders: (_store ?? scope.store).isAcceptingOrders,
                isUpdatingStore: _isLoadingStatus,
                onToggleAcceptingOrders: _toggleKitchenStatus,
              )
            else
              MerchantProductsScreen(
                key: ValueKey('inventory:$viewKey'),
                scope: scope,
              ),
            MerchantOrdersScreen(
              key: ValueKey('orders:$viewKey'),
              scope: scope,
              onKitchenOrderChanged: _refreshStoreSummary,
              isAcceptingOrders: (_store ?? scope.store).isAcceptingOrders,
              isUpdatingStore: _isLoadingStatus,
              onToggleAcceptingOrders: _toggleKitchenStatus,
            ),
            MerchantReportsScreen(key: ValueKey('reports:$viewKey'), scope: scope),
            MerchantSettingsScreen(key: ValueKey('settings:$viewKey'), storeId: scope.storeId),
          ],
        ),
      ),
    );
  }

  Widget _buildMerchantSidebar(ColorScheme colorScheme, TextTheme textTheme) {
    final merchantProvider = Provider.of<MerchantProvider>(context);
    final user = Provider.of<SupabaseProvider>(context).currentUserProfile;
    final items = [
      (Icons.dashboard_outlined, Icons.dashboard, 'الرئيسية'),
      (Icons.inventory_2_outlined, Icons.inventory_2, _productsTabLabel),
      (Icons.shopping_cart_outlined, Icons.shopping_cart, _ordersTabLabel),
      (Icons.bar_chart_outlined, Icons.bar_chart, 'التقارير'),
      (Icons.settings_outlined, Icons.settings, 'الإعدادات'),
    ];
    return Container(
      width: 240,
      color: colorScheme.surface,
      child: SafeArea(
        right: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  CircleAvatar(
                    backgroundColor: colorScheme.primaryContainer,
                    backgroundImage: user?.avatarUrl != null
                        ? NetworkImage(user!.avatarUrl!)
                        : null,
                    child: user?.avatarUrl == null
                        ? Icon(
                            Icons.store,
                            color: colorScheme.onPrimaryContainer,
                          )
                        : null,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          merchantProvider.selectedMerchant?.storeName ??
                              'المتجر',
                          style: textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.bold,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                        Text(
                          'لوحة التاجر',
                          style: textTheme.bodySmall?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: Directionality(
                textDirection: TextDirection.rtl,
                child: ListView(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  children: [
                    // علامات التبويب الرئيسية للوحة التحكم
                    ...List.generate(items.length, (index) {
                      final isSelected = _selectedIndex == index;
                      return Container(
                        margin: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        child: ListTile(
                          leading: Icon(
                            isSelected ? items[index].$2 : items[index].$1,
                            color: isSelected
                                ? colorScheme.primary
                                : colorScheme.onSurfaceVariant,
                            size: 22,
                          ),
                          title: Text(
                            items[index].$3,
                            style: TextStyle(
                              fontWeight: isSelected
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                              color: isSelected ? colorScheme.primary : null,
                              fontSize: 14,
                            ),
                          ),
                          selected: isSelected,
                          selectedTileColor: colorScheme.primary.withValues(
                            alpha: 0.1,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8),
                          ),
                          onTap: _scope == null ? null : () => _selectTab(index),
                        ),
                      );
                    }),
                    
                    const Divider(height: 24, indent: 16, endIndent: 16),
                    
                    // عنوان قسم الأدوات الإضافية للمتجر
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 4),
                      child: Text(
                        'أدوات التاجر',
                        style: textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),

                    // المحفظة
                    Container(
                      margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      child: ListTile(
                        leading: Icon(
                          Icons.account_balance_wallet_outlined,
                          color: colorScheme.onSurfaceVariant,
                          size: 22,
                        ),
                        title: const Text(
                          'المحفظة',
                          style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                        onTap: () {
                          Navigator.pushNamed(context, AppRoutes.merchantWallet);
                        },
                      ),
                    ),

                    // الكوبونات
                    Container(
                      margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      child: ListTile(
                        leading: Icon(
                          Icons.local_offer_outlined,
                          color: colorScheme.onSurfaceVariant,
                          size: 22,
                        ),
                        title: const Text(
                          'الكوبونات',
                          style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                        onTap: () {
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => const MerchantCouponsScreen(),
                            ),
                          );
                        },
                      ),
                    ),

                    // المساعدة والتعليمات
                    Container(
                      margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      child: ListTile(
                        leading: Icon(
                          Icons.help_outline,
                          color: colorScheme.onSurfaceVariant,
                          size: 22,
                        ),
                        title: const Text(
                          'المساعدة والتعليمات',
                          style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                        onTap: () {
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => const MerchantHelpScreen(),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDrawer() {
    final user = Provider.of<SupabaseProvider>(context).currentUserProfile;
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Drawer(
      child: Column(
        children: [
          UserAccountsDrawerHeader(
            accountName: Text(
              user?.fullName ?? 'التاجر',
              style: textTheme.titleMedium?.copyWith(
                color: colorScheme.onPrimary,
              ),
            ),
            accountEmail: Text(
              user?.email ?? '',
              style: textTheme.bodyMedium?.copyWith(
                color: colorScheme.onPrimary.withValues(alpha: 0.8),
              ),
            ),
            currentAccountPicture: CircleAvatar(
              backgroundColor: colorScheme.primaryContainer,
              foregroundColor: colorScheme.onPrimaryContainer,
              backgroundImage: user?.avatarUrl != null
                  ? NetworkImage(user!.avatarUrl!)
                  : null,
              child: user?.avatarUrl == null ? const Icon(Icons.store) : null,
            ),
            decoration: BoxDecoration(color: colorScheme.primary),
          ),
          Expanded(
            child: ListView(
              padding: EdgeInsets.zero,
              children: [
                if (_isRestaurant && _scope?.isCurrent == true)
                  ListTile(
                    leading: Icon(
                      Icons.restaurant_menu_outlined,
                      color: colorScheme.onSurfaceVariant,
                    ),
                    title: Text(
                      'قائمة الطعام',
                      style: textTheme.bodyLarge?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                    onTap: () {
                      Navigator.pop(context);
                      _selectTab(1);
                    },
                  ),
                ListTile(
                  leading: Icon(
                    Icons.account_balance_wallet_outlined,
                    color: colorScheme.onSurfaceVariant,
                  ),
                  title: Text(
                    'المحفظة',
                    style: textTheme.bodyLarge?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                  onTap: () {
                    Navigator.pop(context);
                    Navigator.pushNamed(context, AppRoutes.merchantWallet);
                  },
                ),
                ListTile(
                  leading: Icon(
                    Icons.local_offer_outlined,
                    color: colorScheme.onSurfaceVariant,
                  ),
                  title: Text(
                    'الكوبونات',
                    style: textTheme.bodyLarge?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                  onTap: () {
                    Navigator.pop(context);
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => const MerchantCouponsScreen(),
                      ),
                    );
                  },
                ),
                const Divider(),
                ListTile(
                  leading: Icon(
                    Icons.help_outline,
                    color: colorScheme.onSurfaceVariant,
                  ),
                  title: Text(
                    'المساعدة',
                    style: textTheme.bodyLarge?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                  onTap: () {
                    Navigator.pop(context);
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => const MerchantHelpScreen(),
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _activateFreeTrial(String merchantId) async {
    if (_isActivatingTrial) return;
    setState(() => _isActivatingTrial = true);

    // Show loading dialog
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => const Center(
        child: CircularProgressIndicator(),
      ),
    );

    try {
      await Supabase.instance.client
          .rpc('activate_free_trial', params: {'p_merchant_id': merchantId});

      if (mounted) {
        Navigator.pop(context); // Close loading dialog
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('تم تفعيل الفترة التجريبية المجانية لمدة $_freeTrialMonths أشهر بنجاح! 🎉'),
            backgroundColor: Colors.green,
          ),
        );

        // Reload dashboard data
        final merchantProvider = Provider.of<MerchantProvider>(context, listen: false);
        merchantProvider.clearData();
        setState(() {
          _isInitialized = false;
        });
        _loadData(force: true);
      }
    } catch (e) {
      if (mounted) {
        Navigator.pop(context); // Close loading dialog
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('خطأ أثناء التفعيل: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isActivatingTrial = false);
      }
    }
  }

  Widget _buildSuspendedStorePanel(MerchantModel merchant, ColorScheme colorScheme, TextTheme textTheme) {
    final showTrialClaim = !merchant.trialUsed && _freeTrialMonths > 0;

    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: colorScheme.outlineVariant, width: 1),
      ),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.lock_outline,
                  color: colorScheme.error,
                  size: 28,
                ),
                const SizedBox(width: 12),
                Text(
                  'المتجر مغلق حالياً 🔒',
                  style: textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.bold,
                    color: colorScheme.error,
                  ),
                ),
              ],
            ),
            const Divider(height: 24),
            if (showTrialClaim) ...[
              Text(
                'تفعيل الفترة التجريبية المجانية 🎁',
                style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              Text(
                'متجرك جاهز لبدء العمل، ولكن يجب تفعيل الباقة أولاً. بصفتك شريك جديد في سوق التل، يحق لك تفعيل الفترة التجريبية المجانية بالكامل لمدة $_freeTrialMonths أشهر لتجربة التطبيق بدون دفع أي رسوم مسبقة وبأوردرات غير محدودة ومجانية تماماً.',
                style: textTheme.bodyMedium?.copyWith(height: 1.5),
              ),
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: _isActivatingTrial ? null : () => _activateFreeTrial(merchant.id),
                  icon: _isActivatingTrial
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2, valueColor: AlwaysStoppedAnimation(Colors.white)),
                        )
                      : const Icon(Icons.card_giftcard),
                  label: const Text('تفعيل الفترة التجريبية المجانية الآن 🎁'),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    backgroundColor: Colors.green,
                  ),
                ),
              ),
            ] else ...[
              Text(
                'لا توجد باقة نشطة حالياً 💳',
                style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              Text(
                'متجرك مغلق حالياً لانتهاء صلاحية الفترة المجانية أو باقة الاشتراك الخاصة بك. يرجى التوجه إلى شاشة المحفظة لتفعيل أو تجديد الاشتراك الخاص بك لاستئناف تلقي الطلبات وفتح المتجر للزبائن.',
                style: textTheme.bodyMedium?.copyWith(height: 1.5),
              ),
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: () {
                    Navigator.pushNamed(context, AppRoutes.merchantWallet);
                  },
                  icon: const Icon(Icons.account_balance_wallet_outlined),
                  label: const Text('الانتقال إلى المحفظة لتفعيل الاشتراك 💳'),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    backgroundColor: colorScheme.primary,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 24),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: colorScheme.surfaceContainerHighest.withValues(alpha: 0.3),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: colorScheme.outlineVariant, width: 0.5),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.info_outline, color: colorScheme.primary, size: 20),
                      const SizedBox(width: 8),
                      Text(
                        '💡 تنبيهات وتعليمات هامة:',
                        style: textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.bold,
                          color: colorScheme.primary,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  _buildInstructionItem('1. لا توجد أي التزامات مالية أو عمولات خفية خلال الفترة المجانية.'),
                  _buildInstructionItem('2. بعد انتهاء الفترة المجانية، سيتم إيقاف المتجر مؤقتاً حتى تقوم باختيار إحدى الباقات المدفوعة المتاحة.'),
                  _buildInstructionItem('3. يمكنك شحن رصيد محفظتك وتفعيل باقتك في أي وقت لتجنب انقطاع العمل.'),
                  _buildInstructionItem('4. للمساعدة أو الاستفسار، يمكنك دائماً مراسلة الدعم الفني من صفحة المساعدة في القائمة الجانبية.'),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildInstructionItem(String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8.0),
      child: Text(
        text,
        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
          height: 1.4,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }

  Widget _buildDashboardHome() {
    final merchantProvider = Provider.of<MerchantProvider>(context);
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    AppLogger.info(
      '🔍 Dashboard State: isLoading=${merchantProvider.isLoading}, isInitialized=$_isInitialized',
    );
    AppLogger.info(
      '🔍 Merchant: ${merchantProvider.selectedMerchant?.businessName}',
    );

    // Show loading if merchant data is being loaded
    if (merchantProvider.isLoading || !_isInitialized ||
        Supabase.instance.client.auth.currentUser?.id != _currentUserId) {
      return _buildShimmerDashboard(colorScheme);
    }

    // Show error if merchant data failed to load
    if (merchantProvider.error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.all(24),
                decoration: BoxDecoration(
                  color: colorScheme.errorContainer,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.error_outline,
                  size: 64,
                  color: colorScheme.error,
                ),
              ),
              const SizedBox(height: 24),
              Text(
                'فشل تحميل بيانات المتجر',
                style: textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.bold,
                  color: colorScheme.error,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 12),
              Text(
                merchantProvider.error!,
                textAlign: TextAlign.center,
                style: textTheme.bodyMedium?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 24),
              FilledButton.icon(
                onPressed: () async {
                  merchantProvider.clearData();
                  _storeId = null;
                  _store = null;
                  if (mounted) {
                    setState(() {
                      _isInitialized = false;
                    });
                  }
                  await _loadData(force: true);
                },
                icon: const Icon(Icons.refresh),
                label: const Text('إعادة المحاولة'),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 32,
                    vertical: 16,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    // Show message if no merchant found
    if (merchantProvider.selectedMerchant == null || _storeId == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.all(24),
                decoration: BoxDecoration(
                  color: colorScheme.secondaryContainer,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.store_outlined,
                  size: 64,
                  color: colorScheme.onSecondaryContainer,
                ),
              ),
              const SizedBox(height: 24),
              Text(
                'لم يتم العثور على متجر',
                style: textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.bold,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 12),
              Text(
                'لم يتم العثور على متجر مرتبط بهذا الحساب\nيرجى التواصل مع الدعم الفني لإعداد متجرك',
                textAlign: TextAlign.center,
                style: textTheme.bodyMedium?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (_scope?.usesFoodDashboard == false) {
      return _buildWarehouseDashboardHome(merchantProvider.selectedMerchant!);
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final isWideScreen = constraints.maxWidth > 600;
        final crossAxisCount = isWideScreen ? 4 : 2;

        final merchant = merchantProvider.selectedMerchant!;
        final isSuspended = merchant.status == 'suspended';

        return RefreshIndicator(
          onRefresh: () async {
            merchantProvider.clearData();
            _storeId = null;
            _store = null;
            setState(() {
              _isInitialized = false;
            });
            await _loadData();
          },
          child: SingleChildScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // عنوان الترحيب
                _buildWelcomeHeader(merchantProvider, textTheme, colorScheme),
                const SizedBox(height: 24),

                if (isSuspended) ...[
                  _buildSuspendedStorePanel(merchant, colorScheme, textTheme),
                ] else ...[
                  // البطاقات الإحصائية
                  _buildStatsGrid(isWideScreen, crossAxisCount, colorScheme),
                  if (_summary == null)
                    TextButton.icon(
                      onPressed: () => _loadData(force: true),
                      icon: const Icon(Icons.refresh),
                      label: const Text('تعذر تحميل ملخص المتجر. إعادة المحاولة'),
                    ),
                  const SizedBox(height: 16),

                  // الطلبات الأخيرة
                  _buildSectionHeader(
                    'الطلبات الأخيرة',
                    'عرض الكل',
                    textTheme,
                    colorScheme,
                    () => setState(() => _selectedIndex = 2),
                  ),
                  const SizedBox(height: 12),
                  _buildRecentOrders(),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildWarehouseDashboardHome(MerchantModel merchant) {
    final subscription = _warehouseSubscription;
    final expiry = subscription?.expiresAt ?? merchant.packageExpiryDate;
    final status = subscription?.status ?? merchant.status;
    final expired = expiry != null && !expiry.isAfter(DateTime.now());
    final active = status == 'active' && expiry != null && !expired;
    final expiryDate = expiry == null ? null : Helpers.formatDate(expiry.toLocal());
    final tier = subscription?.tier?.trim();
    final label = tier != null && tier.isNotEmpty
        ? tier
        : (subscription?.trialUsed ?? merchant.trialUsed) && expiry != null
        ? 'الفترة التجريبية المجانية'
        : active
        ? 'الباقة الحالية'
        : 'بدون باقة نشطة';
    final subscriptionDetails = expired
        ? 'انتهت في $expiryDate'
        : active
        ? 'نشطة حتى $expiryDate'
        : 'الاشتراك غير نشط';
    final theme = Theme.of(context);

    return Directionality(
      textDirection: TextDirection.rtl,
      child: RefreshIndicator(
        onRefresh: () => _loadData(force: true),
        child: SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              WarehouseHomeOverview(
                walletBalance: _walletBalance,
                subscriptionName: label,
                subscriptionDetails: subscriptionDetails,
                report: _warehouseReport,
                alerts: _warehouseAlerts,
                recentSales: _warehouseRecentSales,
                onRetry: () => _loadData(force: true),
                onOpenProducts: () => _selectTab(1),
                onOpenSales: () => _selectTab(2),
              ),
              if (status == 'suspended') ...[
                const SizedBox(height: 16),
                _buildSuspendedStorePanel(merchant, theme.colorScheme, theme.textTheme),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildShimmerDashboard(ColorScheme colorScheme) {
    final bottomPad = MediaQuery.of(context).padding.bottom;
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + bottomPad + 24),
      children: [
        Row(
          children: [
            _shimmerBox(width: 64, height: 64, radius: 32),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _shimmerBox(width: 160, height: 16),
                  const SizedBox(height: 8),
                  _shimmerBox(width: 120, height: 14),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 24),
        GridView.count(
          physics: const NeverScrollableScrollPhysics(),
          shrinkWrap: true,
          crossAxisCount: 2,
          crossAxisSpacing: 12,
          mainAxisSpacing: 12,
          childAspectRatio: 1.4,
          children: List.generate(
            4,
            (_) => _shimmerBox(radius: 12, height: 110),
          ),
        ),
        const SizedBox(height: 24),
        _shimmerBox(radius: 12, height: 200),
        const SizedBox(height: 12),
        _shimmerBox(radius: 12, height: 200),
      ],
    );
  }

  Widget _shimmerBox({
    double width = double.infinity,
    double height = 80,
    double radius = 8,
  }) {
    return AppShimmer.wrap(
      context,
      child: AppShimmer.box(
        context,
        width: width,
        height: height,
        borderRadius: BorderRadius.circular(radius),
      ),
    );
  }

  // رأس الترحيب
  Widget _buildWelcomeHeader(
    MerchantProvider merchantProvider,
    TextTheme textTheme,
    ColorScheme colorScheme,
  ) {
    final now = DateTime.now();
    String greeting;
    if (now.hour < 12) {
      greeting = 'صباح الخير';
    } else if (now.hour < 18) {
      greeting = 'مساء الخير';
    } else {
      greeting = 'مساء الخير';
    }
    final showNegativeWalletWarning =
        _walletBalance != null && _walletBalance! < 0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    greeting,
                    style: textTheme.titleMedium?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    merchantProvider.selectedMerchant?.storeName ?? 'المتجر',
                    style: textTheme.headlineMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                      color: colorScheme.onSurface,
                    ),
                  ),
                ],
              ),
            ),
            if (!_isRestaurant && _scope?.isCurrent == true)
              Text(_store?.isOpen == true ? 'المتجر مفتوح' : 'المتجر مغلق'),
          ],
        ),
        if (showNegativeWalletWarning) ...[
          const SizedBox(height: 12),
          _buildWalletBalanceWarning(colorScheme, textTheme),
        ],
      ],
    );
  }

  // شبكة الإحصائيات المحسّنة
  Widget _buildStatsGrid(
    bool isWideScreen,
    int crossAxisCount,
    ColorScheme colorScheme,
  ) {
    final summary = _summary;
    return GridView.count(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      crossAxisCount: crossAxisCount,
      crossAxisSpacing: 12,
      mainAxisSpacing: 12,
      childAspectRatio: isWideScreen ? 1.35 : 0.9,
      children: [
        if (_isRestaurant) ...[
          _buildEnhancedStatCard(
            'طلبات اليوم',
            summary?.todayOrders.toString() ?? '—',
            'منذ بداية اليوم',
            Icons.receipt_long_outlined,
            colorScheme.primary,
            () => _selectTab(2),
          ),
          _buildEnhancedStatCard(
            'مبيعات اليوم',
            summary == null ? '—' : '${summary.todaySales.toStringAsFixed(2)} ج.م',
            'أصناف الطلبات المسلّمة اليوم',
            Icons.trending_up_outlined,
            Colors.green,
            () => _selectTab(3),
          ),
          _buildEnhancedStatCard(
            'صافي المستحقات',
            summary == null ? '—' : '${summary.netPayout.toStringAsFixed(2)} ج.م',
            'بعد الخصومات والعمولات',
            Icons.account_balance_wallet_outlined,
            colorScheme.secondary,
            null,
          ),
          _buildEnhancedStatCard(
            'أصناف القائمة المتاحة',
            summary?.availableMenuItems.toString() ?? '—',
            'أصناف جاهزة للطلب',
            Icons.restaurant_menu_outlined,
            colorScheme.tertiary,
            () => _selectTab(1),
          ),
        ] else ...[
        _buildEnhancedStatCard(
          'إجمالي مبيعات المنتجات',
          summary == null ? '—' : '${summary.totalProductSales.toStringAsFixed(2)} ج.م',
          'منتجات الطلبات المسلّمة',
          Icons.trending_up_outlined,
          Colors.green,
          () => setState(() => _selectedIndex = 3),
        ),
        _buildEnhancedStatCard(
          'صافي المستحقات',
          summary == null ? '—' : '${summary.netPayout.toStringAsFixed(2)} ج.م',
          'بعد الخصومات والعمولات',
          Icons.account_balance_wallet_outlined,
          colorScheme.secondary,
          null,
        ),
        _buildEnhancedStatCard(
          'الأصناف النشطة في المستودع',
          summary?.warehouseItems.toString() ?? '—',
          'أصناف FBS لها مخزون',
          Icons.inventory_2_outlined,
          colorScheme.primary,
          () => setState(() => _selectedIndex = 1),
        ),
        _buildEnhancedStatCard(
          'تنبيهات المخزون المنخفض',
          summary?.lowStockItems.toString() ?? '—',
          '${MerchantStoreScope.lowStockThreshold} وحدات أو أقل',
          Icons.warning_amber_rounded,
          Colors.orange,
          () => setState(() => _selectedIndex = 1),
          showBadge: (summary?.lowStockItems ?? 0) > 0,
        ),
        ],
      ],
    );
  }

  // بطاقة إحصائية محسّنة
  Widget _buildEnhancedStatCard(
    String title,
    String value,
    String subtitle,
    IconData icon,
    Color color,
    VoidCallback? onTap, {
    bool showBadge = false,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Card(
      elevation: 0,
      shadowColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: colorScheme.outlineVariant, width: 1),
      ),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: color.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(icon, color: color, size: 20),
                  ),
                  if (showBadge)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: colorScheme.error,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        'جديد',
                        style: textTheme.labelSmall?.copyWith(
                          color: colorScheme.onError,
                          fontWeight: FontWeight.bold,
                          fontSize: 9,
                        ),
                      ),
                    ),
                ],
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    value,
                    style: textTheme.headlineMedium?.copyWith(
                      color: color,
                      fontWeight: FontWeight.bold,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                      fontSize: 11,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
              Text(
                title,
                style: textTheme.titleSmall?.copyWith(
                  color: colorScheme.onSurface,
                  fontWeight: FontWeight.w600,
                  fontSize: 13,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ),
    );
  }

  // رأس القسم مع زر إجراء اختياري
  Widget _buildSectionHeader(
    String title,
    String? actionText,
    TextTheme textTheme,
    ColorScheme colorScheme,
    VoidCallback? onActionPressed,
  ) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(
          title,
          style: textTheme.titleLarge?.copyWith(
            fontWeight: FontWeight.bold,
            color: colorScheme.onSurface,
          ),
        ),
        if (actionText != null && onActionPressed != null)
          TextButton(
            onPressed: onActionPressed,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(actionText),
                const SizedBox(width: 4),
                Icon(Icons.arrow_forward, size: 16),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildWalletBalanceWarning(
    ColorScheme colorScheme,
    TextTheme textTheme,
  ) {
    return Card(
      elevation: 0,
      color: colorScheme.errorContainer,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: colorScheme.error.withValues(alpha: 0.3),
          width: 1,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: colorScheme.error),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'رصيد المحفظة بالسالب',
                    style: textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.bold,
                      color: colorScheme.error,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'يرجى شحن المحفظة لمتابعة استقبال الطلبات.',
                    style: textTheme.bodySmall?.copyWith(
                      color: colorScheme.onErrorContainer,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            TextButton(
              onPressed: () {
                Navigator.pushNamed(context, AppRoutes.merchantWallet);
              },
              child: const Text('اشحن الآن'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildRecentOrders() {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    // Get the most recent 5 orders
    final recentOrders = _recentOrders;

    if (recentOrders.isEmpty) {
      return Card(
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: colorScheme.outlineVariant),
        ),
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            children: [
              Container(
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  color: colorScheme.primaryContainer.withValues(alpha: 0.3),
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.receipt_long_outlined,
                  size: 48,
                  color: colorScheme.primary,
                ),
              ),
              const SizedBox(height: 16),
              Text(
                'لا توجد طلبات حديثة',
                style: textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.bold,
                  color: colorScheme.onSurface,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                'ستظهر هنا الطلبات الجديدة',
                style: textTheme.bodyMedium?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: colorScheme.outlineVariant),
      ),
      child: Column(
        children: List.generate(recentOrders.length, (index) {
          final order = recentOrders[index];
          final isLast = index == recentOrders.length - 1;

          return Column(
            children: [
              _buildOrderListTile(order, colorScheme, textTheme),
              if (!isLast)
                Divider(
                  color: colorScheme.outlineVariant,
                  height: 1,
                  indent: 72,
                ),
            ],
          );
        }),
      ),
    );
  }

  Widget _buildOrderListTile(
    OrderModel order,
    ColorScheme colorScheme,
    TextTheme textTheme,
  ) {
    final statusInfo = _getOrderStatusInfo(order.status, colorScheme);

    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      leading: Container(
        width: 56,
        height: 56,
        decoration: BoxDecoration(
          color: statusInfo['backgroundColor'],
          borderRadius: BorderRadius.circular(12),
        ),
        child: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(statusInfo['icon'], color: statusInfo['color'], size: 20),
              const SizedBox(height: 2),
              Text(
                '#${order.id.substring(order.id.length - 4)}',
                style: textTheme.labelSmall?.copyWith(
                  fontWeight: FontWeight.bold,
                  color: statusInfo['color'],
                  fontSize: 10,
                ),
              ),
            ],
          ),
        ),
      ),
      title: Text(
        'طلب ${order.orderNumber ?? "#${order.id.substring(0, 8)}"}',
        style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 4),
          Row(
            children: [
              Icon(
                Icons.access_time,
                size: 14,
                color: colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 4),
              Text(
                _formatOrderTime(order.createdAt),
                style: textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          _buildOrderStatusChipFromOrder(order),
        ],
      ),
      trailing: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Text(
            order.items.fold<double>(0, (total, item) => total + item.totalPrice).toStringAsFixed(2),
            style: textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.bold,
              color: colorScheme.primary,
            ),
          ),
          Text(
            'ج.م',
            style: textTheme.bodySmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
      onTap: () {
        setState(() => _selectedIndex = 2);
      },
    );
  }

  String _formatOrderTime(DateTime createdAt) {
    final now = DateTime.now();
    final difference = now.difference(createdAt);

    if (difference.inMinutes < 1) {
      return 'الآن';
    } else if (difference.inHours < 1) {
      return 'منذ ${difference.inMinutes} دقيقة';
    } else if (difference.inHours < 24) {
      return 'منذ ${difference.inHours} ساعة';
    } else if (difference.inDays < 7) {
      return 'منذ ${difference.inDays} ${difference.inDays == 1 ? "يوم" : "أيام"}';
    } else {
      return '${createdAt.day}/${createdAt.month}/${createdAt.year}';
    }
  }

  Map<String, dynamic> _getOrderStatusInfo(
    OrderStatus status,
    ColorScheme colorScheme,
  ) {
    switch (status) {
      case OrderStatus.pending:
        return {
          'color': Colors.orange,
          'backgroundColor': Colors.orange.withValues(alpha: 0.1),
          'icon': Icons.schedule,
        };
      case OrderStatus.confirmed:
        return {
          'color': Colors.blue,
          'backgroundColor': Colors.blue.withValues(alpha: 0.1),
          'icon': Icons.check_circle_outline,
        };
      case OrderStatus.preparing:
        return {
          'color': colorScheme.tertiary,
          'backgroundColor': colorScheme.tertiaryContainer,
          'icon': Icons.restaurant,
        };
      case OrderStatus.ready:
        return {
          'color': Colors.purple,
          'backgroundColor': Colors.purple.withValues(alpha: 0.1),
          'icon': Icons.done_all,
        };
      case OrderStatus.pickedUp:
        return {
          'color': Colors.indigo,
          'backgroundColor': Colors.indigo.withValues(alpha: 0.1),
          'icon': Icons.local_shipping,
        };
      case OrderStatus.inTransit:
        return {
          'color': Colors.indigo,
          'backgroundColor': Colors.indigo.withValues(alpha: 0.1),
          'icon': Icons.local_shipping,
        };
      case OrderStatus.delivered:
        return {
          'color': Colors.green,
          'backgroundColor': Colors.green.withValues(alpha: 0.1),
          'icon': Icons.task_alt,
        };
      case OrderStatus.cancelled:
        return {
          'color': colorScheme.error,
          'backgroundColor': colorScheme.errorContainer,
          'icon': Icons.cancel,
        };
    }
  }

  Widget _buildOrderStatusChipFromOrder(OrderModel order) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    Color chipColor = colorScheme.primary;
    Color backgroundColor = colorScheme.primaryContainer;

    switch (order.status) {
      case OrderStatus.pending:
        chipColor = Colors.orange;
        backgroundColor = Colors.orange.withValues(alpha: 0.15);
        break;
      case OrderStatus.confirmed:
        chipColor = Colors.blue;
        backgroundColor = Colors.blue.withValues(alpha: 0.15);
        break;
      case OrderStatus.preparing:
        chipColor = colorScheme.tertiary;
        backgroundColor = colorScheme.tertiaryContainer;
        break;
      case OrderStatus.ready:
        chipColor = Colors.purple;
        backgroundColor = Colors.purple.withValues(alpha: 0.15);
        break;
      case OrderStatus.pickedUp:
      case OrderStatus.inTransit:
        chipColor = Colors.indigo;
        backgroundColor = Colors.indigo.withValues(alpha: 0.15);
        break;
      case OrderStatus.delivered:
        chipColor = Colors.green;
        backgroundColor = Colors.green.withValues(alpha: 0.15);
        break;
      case OrderStatus.cancelled:
        chipColor = colorScheme.error;
        backgroundColor = colorScheme.errorContainer;
        break;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        order.status.displayName,
        style: textTheme.labelSmall?.copyWith(
          color: chipColor,
          fontWeight: FontWeight.bold,
          fontSize: 11,
        ),
      ),
    );
  }

  void _selectTab(int index) {
    setState(() => _selectedIndex = index);
    if (index == 0) _refreshStoreSummary();
  }

  Future<void> _refreshStoreSummary() async {
    final scope = _scope;
    if (scope == null || !scope.isCurrent) return;
    if (!scope.usesFoodDashboard) {
      if (_isLoadingData) return;
      await Future.wait([_loadWarehouseHome(scope), _loadWalletBalance(scope)]);
      return;
    }
    try {
      final summary = await scope.fetchSummary();
      if (mounted && _scope == scope && scope.isCurrent) {
        setState(() => _summary = summary);
      }
    } catch (error) {
      AppLogger.error('تعذر تحديث مؤشرات المتجر', error);
    }
  }

  void _stopWatchingStore() {
    final channel = _storeChannel;
    _storeChannel = null;
    if (channel != null) {
      unawaited(Supabase.instance.client.removeChannel(channel));
    }
  }

  void _watchStore(MerchantStoreScope scope) {
    _stopWatchingStore();
    _storeChannel = Supabase.instance.client
        .channel('merchant-store-${scope.storeId}-${identityHashCode(this)}-${++_storeSubscription}')
        .onPostgresChanges(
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
            final updated = StoreModel.fromSupabaseMap(event.newRecord);
            if (updated.fulfillmentType != scope.store.fulfillmentType ||
                updated.category != scope.store.category) {
              _loadData(force: true);
            } else {
              setState(() => _store = updated);
            }
          },
        )
        .subscribe();
  }

  @override
  void dispose() {
    _stopWatchingStore();
    super.dispose();
  }

  Widget _buildKitchenStatusToggle() {
    final accepting = _store?.isAcceptingOrders ?? false;
    return SwitchListTile.adaptive(
      secondary: Icon(accepting ? Icons.restaurant_outlined : Icons.pause_circle_outline),
      title: Text(accepting ? 'استقبال الطلبات مفتوح' : 'إيقاف مؤقت'),
      value: accepting,
      onChanged: _isLoadingStatus ? null : _toggleKitchenStatus,
    );
  }

  Future<void> _toggleKitchenStatus(bool accepting) =>
      _updateStoreAvailability((scope) => scope.setAcceptingOrders(accepting));

  Future<void> _updateStoreAvailability(
    Future<StoreModel> Function(MerchantStoreScope) update,
  ) async {
    final scope = _scope;
    if (scope == null || !scope.isCurrent || _isLoadingStatus) return;
    setState(() => _isLoadingStatus = true);
    try {
      final updated = await update(scope);
      if (mounted && _scope == scope && scope.isCurrent) setState(() => _store = updated);
    } catch (_) {
      if (mounted && _scope == scope) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('تعذر تحديث حالة المتجر. حاول مرة أخرى.')),
        );
      }
    } finally {
      if (mounted) setState(() => _isLoadingStatus = false);
    }
  }
}

class WarehouseHomeOverview extends StatelessWidget {
  const WarehouseHomeOverview({
    super.key,
    required this.walletBalance,
    required this.subscriptionName,
    required this.subscriptionDetails,
    required this.report,
    required this.alerts,
    required this.recentSales,
    required this.onRetry,
    required this.onOpenProducts,
    required this.onOpenSales,
  });

  final double? walletBalance;
  final String subscriptionName;
  final String subscriptionDetails;
  final WarehouseReport? report;
  final List<WarehouseStockAlert>? alerts;
  final List<MerchantSoldItem>? recentSales;
  final VoidCallback onRetry;
  final VoidCallback onOpenProducts;
  final VoidCallback onOpenSales;

  static const _lowWalletBalance = 10.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final balance = walletBalance;
    final dark = theme.brightness == Brightness.dark;
    final amber = dark ? Colors.orange.shade200 : Colors.orange.shade900;
    final balanceColor = balance == null
        ? colors.onSurfaceVariant
        : balance < 0
        ? colors.error
        : balance <= _lowWalletBalance
        ? amber
        : colors.primary;
    final totals = report;
    final stockAlerts = alerts;
    final sales = recentSales;
    final cards = [
      (title: 'إجمالي المبيعات', value: totals == null
          ? '—' : Helpers.formatCurrency(totals.salesRevenue),
        icon: Icons.trending_up_rounded, secondary: null),
      (title: 'القطع المباعة', value: totals?.soldUnits.toString() ?? '—',
        icon: Icons.shopping_bag_outlined, secondary: null),
      (title: 'الرصيد بالمستودع', value: totals?.warehouseUnits.toString() ?? '—',
        icon: Icons.inventory_2_outlined,
        secondary: totals == null ? null : '${totals.activeSkuCount} صنف نشط'),
      (title: 'نواقص المخزون', value: totals == null
          ? '—' : '${totals.lowStockSkuCount + totals.outOfStockSkuCount}',
        icon: Icons.warning_amber_rounded, secondary: null),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Card(
          color: colors.surfaceContainerLow,
          margin: EdgeInsets.zero,
          elevation: 0,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Icon(Icons.account_balance_wallet_outlined),
                      const SizedBox(height: 6),
                      Text('رصيد محفظة المتجر', style: theme.textTheme.labelMedium),
                      Text(
                        balance == null ? 'غير متاح' : Helpers.formatCurrency(balance),
                        style: theme.textTheme.titleLarge?.copyWith(color: balanceColor),
                      ),
                      if (balance != null && balance <= _lowWalletBalance)
                        Text(
                          balance < 0 ? 'رصيد سالب' : 'رصيد منخفض',
                          style: theme.textTheme.bodySmall?.copyWith(color: balanceColor),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Icon(Icons.workspace_premium_outlined),
                      const SizedBox(height: 6),
                      Text('اشتراك المتجر', style: theme.textTheme.labelMedium),
                      Text(subscriptionName, style: theme.textTheme.titleMedium),
                      Text(
                        subscriptionDetails,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        LayoutBuilder(
          builder: (context, constraints) {
            const spacing = 10.0;
            final columns = constraints.maxWidth >= 720 ? 4 : 2;
            final width = (constraints.maxWidth - spacing * (columns - 1)) / columns;
            return Wrap(
              spacing: spacing,
              runSpacing: spacing,
              children: [
                for (final entry in cards.indexed)
                  SizedBox(
                    width: width,
                    child: Card(
                      elevation: 0,
                      margin: EdgeInsets.zero,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                        side: BorderSide(color: colors.outlineVariant),
                      ),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(minHeight: 126),
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(entry.$2.icon,
                                color: entry.$1 == 3 ? amber : colors.primary),
                              const SizedBox(height: 8),
                              Text(entry.$2.title, style: theme.textTheme.labelMedium),
                              const SizedBox(height: 4),
                              Text(entry.$2.value, style: theme.textTheme.titleMedium),
                              if (entry.$2.secondary case final detail?)
                                Text(detail, style: theme.textTheme.bodySmall),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
        if (totals == null || stockAlerts == null || sales == null || balance == null)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(
              onPressed: onRetry,
              icon: const Icon(Icons.refresh),
              label: const Text('إعادة محاولة تحميل بيانات المستودع'),
            ),
          ),
        const SizedBox(height: 20),
        _warehouseSectionHeader(context, 'تنبيهات نواقص المخزون بالمستودع', onOpenProducts),
        const SizedBox(height: 8),
        Card(
          margin: EdgeInsets.zero,
          child: stockAlerts == null || stockAlerts.isEmpty
              ? Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(stockAlerts == null
                      ? 'تعذر تحميل تنبيهات المخزون' : 'لا توجد نواقص في المخزون'),
                )
              : Column(
                  children: [
                    for (final (index, alert) in stockAlerts.indexed) ...[
                      if (index > 0) const Divider(height: 1),
                      ListTile(
                        key: ValueKey(alert.id),
                        leading: ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: SafeNetworkImage(
                            imageUrl: alert.imageUrl ?? '',
                            width: 40,
                            height: 40,
                            defaultIcon: Icons.inventory_2_outlined,
                          ),
                        ),
                        title: Text(alert.name,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                        trailing: DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(8),
                            color: alert.stockQuantity == 0
                                ? colors.errorContainer : amber.withValues(alpha: 0.12),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                            child: Text(
                              '${alert.stockQuantity} متبقي',
                              style: theme.textTheme.labelMedium?.copyWith(
                                color: alert.stockQuantity == 0 ? colors.onErrorContainer : amber,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
        ),
        const SizedBox(height: 20),
        _warehouseSectionHeader(context, 'أحدث الأصناف المباعة', onOpenSales),
        const SizedBox(height: 8),
        Card(
          margin: EdgeInsets.zero,
          child: sales == null || sales.isEmpty
              ? Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(sales == null
                      ? 'تعذر تحميل أحدث الأصناف المباعة' : 'لا توجد أصناف مباعة'),
                )
              : Column(
                  children: [
                    for (final (index, sale) in sales.take(5).indexed) ...[
                      if (index > 0) const Divider(height: 1),
                      Padding(
                        key: ValueKey(sale.id),
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text(sale.productName, style: theme.textTheme.titleSmall),
                            const SizedBox(height: 4),
                            Wrap(
                              spacing: 12,
                              runSpacing: 4,
                              children: [
                                Text('×${sale.quantity}', textDirection: TextDirection.ltr),
                                Text(Helpers.formatCurrency(sale.totalPrice)),
                                if (sale.soldAt?.toLocal() case final date?)
                                  Text(
                                    '${Helpers.formatDate(date)} ${Helpers.formatTime(date, format: 'HH:mm')}',
                                    textDirection: TextDirection.ltr,
                                    style: theme.textTheme.bodySmall,
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
        ),
      ],
    );
  }

  Widget _warehouseSectionHeader(
    BuildContext context,
    String title,
    VoidCallback onOpen,
  ) {
    return Row(
      children: [
        Expanded(child: Text(title, style: Theme.of(context).textTheme.titleSmall)),
        TextButton(onPressed: onOpen, child: const Text('عرض الكل')),
      ],
    );
  }
}

class MerchantDashboardNavigationBar extends StatelessWidget {
  const MerchantDashboardNavigationBar({
    super.key,
    required this.isRestaurant,
    required this.selectedIndex,
    required this.onDestinationSelected,
  });

  final bool isRestaurant;
  final int selectedIndex;
  final ValueChanged<int>? onDestinationSelected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final navTheme = NavigationBarTheme.of(context);
    final destinations = [
      const NavigationDestination(
        icon: Icon(Icons.dashboard_outlined),
        selectedIcon: Icon(Icons.dashboard),
        label: 'الرئيسية',
      ),
      NavigationDestination(
        icon: const Icon(Icons.inventory_2_outlined),
        selectedIcon: const Icon(Icons.inventory_2),
        label: isRestaurant ? 'قائمة المطعم' : 'المنتجات',
      ),
      NavigationDestination(
        icon: const Icon(Icons.shopping_cart_outlined),
        selectedIcon: const Icon(Icons.shopping_cart),
        label: isRestaurant ? 'طلبات المطبخ' : 'الأصناف المباعة',
      ),
      const NavigationDestination(
        icon: Icon(Icons.bar_chart_outlined),
        selectedIcon: Icon(Icons.bar_chart),
        label: 'التقارير',
      ),
      const NavigationDestination(
        icon: Icon(Icons.settings_outlined),
        selectedIcon: Icon(Icons.settings),
        label: 'الإعدادات',
      ),
    ];

    return NavigationBar(
      selectedIndex: selectedIndex,
      onDestinationSelected: onDestinationSelected,
      labelBehavior: isRestaurant
          ? null
          : NavigationDestinationLabelBehavior.alwaysShow,
      labelPadding: isRestaurant
          ? null
          : const EdgeInsets.symmetric(horizontal: 2),
      labelTextStyle: isRestaurant
          ? null
          : WidgetStateProperty.resolveWith((states) {
              final style = navTheme.labelTextStyle?.resolve(states) ??
                  theme.textTheme.labelMedium ??
                  const TextStyle();
              final colors = theme.colorScheme;
              return style.copyWith(
                fontSize: 11,
                letterSpacing: 0,
                color: style.color ??
                    (states.contains(WidgetState.selected)
                        ? colors.onSurface
                        : colors.onSurfaceVariant),
              );
            }),
      destinations: isRestaurant
          ? destinations
          : [
              for (final destination in destinations)
                DefaultTextStyle.merge(
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  child: destination,
                ),
            ],
    );
  }
}

// ===== Bottom Sheet Content Widget =====
class _NotificationsBottomSheetContent extends StatefulWidget {
  final String? targetRole;
  final ScrollController scrollController;

  const _NotificationsBottomSheetContent({
    this.targetRole,
    required this.scrollController,
  });

  @override
  State<_NotificationsBottomSheetContent> createState() => _NotificationsBottomSheetContentState();
}

class _NotificationsBottomSheetContentState extends State<_NotificationsBottomSheetContent> {
  bool _isSelectionMode = false;
  final Set<String> _selectedIds = {};

  void _toggleSelection(String id) {
    setState(() {
      if (_selectedIds.contains(id)) {
        _selectedIds.remove(id);
        if (_selectedIds.isEmpty) {
          _isSelectionMode = false;
        }
      } else {
        _selectedIds.add(id);
      }
    });
  }

  void _confirmDeleteSelected(BuildContext context, NotificationProvider provider) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('حذف الإشافات المحددة'),
        content: Text('هل أنت متأكد من حذف ${_selectedIds.length} إشعار؟'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('إلغاء'),
          ),
          TextButton(
            onPressed: () async {
              Navigator.pop(ctx);
              final idsToDelete = _selectedIds.toList();
              setState(() {
                _isSelectionMode = false;
                _selectedIds.clear();
              });
              await provider.deleteNotifications(idsToDelete);
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('تم حذف الإشعارات المحددة'),
                    backgroundColor: Colors.red,
                    behavior: SnackBarBehavior.floating,
                  ),
                );
              }
            },
            child: const Text(
              'حذف',
              style: TextStyle(color: Colors.red),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final notificationProvider = Provider.of<NotificationProvider>(context);
    final authProvider = Provider.of<SupabaseProvider>(context);
    final userId = authProvider.currentUser?.id;

    if (userId == null) {
      return _buildLoginRequired();
    }

    if (notificationProvider.isLoading) {
      return AppShimmer.list(context);
    }

    final notifications = notificationProvider.getNotificationsForRole(
      widget.targetRole,
    );

    if (notificationProvider.error != null) {
      return _buildError(notificationProvider, userId);
    }

    if (notifications.isEmpty) {
      return _buildEmpty();
    }

    return Column(
      children: [
        if (_isSelectionMode)
          Container(
            color: Theme.of(context).primaryColor.withValues(alpha: 0.08),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: [
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () {
                    setState(() {
                      _isSelectionMode = false;
                      _selectedIds.clear();
                    });
                  },
                ),
                const SizedBox(width: 8),
                Text(
                  'تم تحديد ${_selectedIds.length}',
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                const Spacer(),
                IconButton(
                  icon: const Icon(Icons.select_all),
                  tooltip: 'تحديد الكل',
                  onPressed: () {
                    setState(() {
                      _selectedIds.addAll(notifications.map((n) => n.id));
                    });
                  },
                ),
                IconButton(
                  icon: const Icon(Icons.mark_email_read),
                  tooltip: 'تحديد كمقروء',
                  onPressed: () async {
                    for (final id in _selectedIds) {
                      await notificationProvider.markAsRead(id);
                    }
                    setState(() {
                      _isSelectionMode = false;
                      _selectedIds.clear();
                    });
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('تم تحديد الإشعارات كمقروءة'),
                          backgroundColor: Colors.green,
                        ),
                      );
                    }
                  },
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline, color: Colors.red),
                  tooltip: 'حذف المحدد',
                  onPressed: () {
                    _confirmDeleteSelected(context, notificationProvider);
                  },
                ),
              ],
            ),
          ),
        Expanded(
          child: ListView.builder(
            controller: widget.scrollController,
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            itemCount: notifications.length,
            itemBuilder: (context, index) {
              final notification = notifications[index];
              return _buildNotificationItem(
                context,
                notification,
                notificationProvider,
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildLoginRequired() {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.login, size: 80, color: Colors.grey[400]),
          const SizedBox(height: 16),
          const Text(
            'يرجى تسجيل الدخول',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 8),
          Text(
            'قم بتسجيل الدخول لعرض الإشعارات',
            style: TextStyle(color: Colors.grey[600]),
          ),
        ],
      ),
    );
  }

  Widget _buildError(NotificationProvider provider, String userId) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24.0),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.wifi_off_rounded, size: 80, color: Colors.orange[300]),
            const SizedBox(height: 16),
            const Text(
              'مشكلة في الاتصال',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 12),
            Text(
              provider.error!,
              style: const TextStyle(color: Colors.grey, fontSize: 15),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 24),
            ElevatedButton.icon(
              onPressed: () => provider.loadUserNotifications(
                userId,
                targetRole: 'merchant',
              ),
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('إعادة المحاولة'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmpty() {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.notifications_none, size: 80, color: Colors.grey[400]),
          const SizedBox(height: 16),
          const Text(
            'لا توجد إشعارات',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 8),
          Text(
            'سيتم إعلامك عند وجود إشعارات جديدة',
            style: TextStyle(color: Colors.grey[600]),
          ),
        ],
      ),
    );
  }

  Widget _buildNotificationItem(
    BuildContext context,
    NotificationModel notification,
    NotificationProvider provider,
  ) {
    return Dismissible(
      key: Key(notification.id),
      direction: _isSelectionMode ? DismissDirection.none : DismissDirection.endToStart,
      background: Container(
        margin: const EdgeInsets.symmetric(vertical: 4),
        decoration: BoxDecoration(
          color: Colors.red,
          borderRadius: BorderRadius.circular(12),
        ),
        alignment: Alignment.centerLeft,
        padding: const EdgeInsets.only(left: 20),
        child: const Icon(Icons.delete, color: Colors.white),
      ),
      onDismissed: (direction) {
        provider.deleteNotification(notification.id);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('تم حذف الإشعار'),
            backgroundColor: Colors.red,
            behavior: SnackBarBehavior.floating,
          ),
        );
      },
      child: Card(
        margin: const EdgeInsets.symmetric(vertical: 4),
        color: notification.isRead
            ? Colors.white
            : AppColors.primary.withAlpha(25),
        elevation: notification.isRead ? 1 : 2,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        child: ListTile(
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 16,
            vertical: 8,
          ),
          leading: _isSelectionMode
              ? Checkbox(
                  value: _selectedIds.contains(notification.id),
                  onChanged: (val) {
                    _toggleSelection(notification.id);
                  },
                )
              : _getNotificationIcon(
                  notification.type ?? NotificationType.system,
                ),
          title: Text(
            notification.title,
            style: TextStyle(
              fontWeight: notification.isRead
                  ? FontWeight.normal
                  : FontWeight.bold,
              fontSize: 15,
            ),
          ),
          subtitle: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SizedBox(height: 4),
              Text(
                notification.body,
                style: const TextStyle(fontSize: 13),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 6),
              Text(
                notification.createdAtRelative,
                style: TextStyle(fontSize: 11, color: Colors.grey[600]),
              ),
            ],
          ),
          trailing: notification.isRead
              ? null
              : Container(
                  width: 10,
                  height: 10,
                  decoration: const BoxDecoration(
                    color: AppColors.primary,
                    shape: BoxShape.circle,
                  ),
                ),
          onTap: () {
            if (_isSelectionMode) {
              _toggleSelection(notification.id);
            } else {
              if (!notification.isRead) {
                provider.markAsRead(notification.id);
              }
              Navigator.pop(context); // Close bottom sheet
              _handleNotificationTap(context, notification);
            }
          },
          onLongPress: () {
            if (!_isSelectionMode) {
              setState(() {
                _isSelectionMode = true;
                _selectedIds.add(notification.id);
              });
            }
          },
        ),
      ),
    );
  }

  Widget _getNotificationIcon(NotificationType type) {
    late IconData icon;
    late Color color;

    switch (type) {
      case NotificationType.order:
        icon = Icons.shopping_cart_rounded;
        color = AppColors.primary;
        break;
      case NotificationType.promotion:
        icon = Icons.local_offer_rounded;
        color = AppColors.secondary;
        break;
      case NotificationType.system:
        icon = Icons.info_rounded;
        color = AppColors.info;
        break;
    }

    return Container(
      width: 48,
      height: 48,
      decoration: BoxDecoration(
        color: color.withAlpha(25),
        shape: BoxShape.circle,
      ),
      child: Icon(icon, size: 24, color: color),
    );
  }

  void _handleNotificationTap(
    BuildContext context,
    NotificationModel notification,
  ) {
    final data = Map<String, dynamic>.from(notification.data ?? {});
    data.putIfAbsent('target_role', () => notification.targetRole);
    if (!data.containsKey('type') && notification.type != null) {
      data['type'] = notification.type!.value;
    }

    debugPrint('📬 Tapped Notification: ${notification.title}');
    debugPrint('📊 Notification Type: ${notification.type}');
    debugPrint('📦 Notification Data: $data');

    // استخدام الموجه الذكي الموحد في خدمة الإشعارات
    NotificationServiceEnhanced.instance.handleNotificationAction(data);
  }
}
