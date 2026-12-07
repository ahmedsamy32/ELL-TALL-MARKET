import 'dart:async';
// Removed dart:io for Web compatibility
import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:ell_tall_market/models/store_model.dart';
import 'package:ell_tall_market/providers/location_provider.dart';
import 'package:ell_tall_market/utils/address_utils.dart';
import 'package:ell_tall_market/core/logger.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

/// Store Provider مع دعم Supabase حسب الوثائق الرسمية
/// https://supabase.com/docs/reference/dart/installing
/// https://supabase.com/docs/reference/dart/select
/// https://supabase.com/docs/reference/dart/insert
class StoreProvider with ChangeNotifier {
  // استخدام Supabase Client مباشرة حسب الوثائق الرسمية
  final _supabase = Supabase.instance.client;

  List<StoreModel> _stores = [];
  List<StoreModel> _filteredStores = [];
  List<StoreModel> _featuredStores = [];
  List<StoreModel> _nearbyStores = [];
  final Map<String, List<StoreModel>> _storesByCategory = {};
  final Map<String, List<Map<String, dynamic>>> _storeSectionsCache = {};
  final Map<String, StoreDetailBundle> _storeDetailCache = {};
  final Map<String, String?> _storeCoverCache = {};
  Map<String, String> _categoryMapping = {};
  StreamSubscription<List<Map<String, dynamic>>>? _storeStreamSub;
  Timer? _realtimeRetryTimer;
  bool _realtimeTemporarilyDisabled = false;
  static const Duration _realtimeRetryDelay = Duration(seconds: 45);

  /// عند تفعيل هذا الوضع، تعتمد القوائم على المتاجر القريبة فقط.
  /// هذا يمنع ظهور "كل المتاجر" ثم اختفائها بعد تطبيق الموقع.
  bool _nearbyModeEnabled = false;
  int _nearbyRequest = 0;

  bool _isLoading = false;
  String? _error;
  StoreModel? _selectedStore;

  bool _hasDisplayableAddress(StoreModel store) {
    return store.address.trim().isNotEmpty;
  }

  List<StoreModel> _filterStoresWithAddress(Iterable<StoreModel> stores) {
    return stores.where(_hasDisplayableAddress).toList(growable: false);
  }

  // ===== Helper to validate merchant subscription dynamic check =====
  bool _isMerchantSubscribed(Map<String, dynamic> data) {
    // If the query didn't even attempt to join 'merchants' (like real-time stream),
    // do not affect 'isOpen' status (default to true/whatever is in DB).
    if (!data.containsKey('merchants')) return true;
    final merchantData = data['merchants'];
    if (merchantData == null) return false;

    Map<String, dynamic> mData;
    if (merchantData is Map) {
      mData = Map<String, dynamic>.from(merchantData);
    } else if (merchantData is List && merchantData.isNotEmpty) {
      mData = Map<String, dynamic>.from(merchantData.first);
    } else {
      return false;
    }

    final currentTierId = mData['current_tier_id'];
    final remainingOrders = mData['remaining_orders'] as int? ?? 0;
    final expiryDateRaw = mData['package_expiry_date'];

    if (expiryDateRaw == null) return false;

    final expiryDate = DateTime.tryParse(expiryDateRaw.toString());
    if (expiryDate == null) return false;

    if (expiryDate.isBefore(DateTime.now())) return false;

    if (currentTierId == null) {
      return true;
    }

    if (remainingOrders <= 0 && remainingOrders != -1) return false;

    return true;
  }

  // ===== Getters =====
  List<StoreModel> get stores => _stores;
  List<StoreModel> get filteredStores => _filteredStores;
  List<StoreModel> get featuredStores => _featuredStores;
  List<StoreModel> get nearbyStores => _nearbyStores;
  bool get isLoading => _isLoading;
  String? get error => _error;
  StoreModel? get selectedStore => _selectedStore;

  void _setLoading(bool value) {
    _isLoading = value;
    // تأجيل notifyListeners إلى ما بعد انتهاء مرحلة البناء لتجنب الأخطاء
    WidgetsBinding.instance.addPostFrameCallback((_) {
      notifyListeners();
    });
  }

  void _setError(String? value) {
    _error = value;
    // تأجيل notifyListeners إلى ما بعد انتهاء مرحلة البناء لتجنب الأخطاء
    WidgetsBinding.instance.addPostFrameCallback((_) {
      notifyListeners();
    });
  }

  @override
  void dispose() {
    _storeStreamSub?.cancel();
    _storeStreamSub = null;
    _realtimeRetryTimer?.cancel();
    _realtimeRetryTimer = null;
    super.dispose();
  }

  /// جلب المتاجر من Supabase باستخدام الوثائق الرسمية
  /// https://supabase.com/docs/reference/dart/select
  Future<void> fetchStores({bool refresh = false}) async {
    if (!refresh && _stores.isNotEmpty) return;

    // العودة للوضع العام (غير مرتبط بالموقع)
    _nearbyModeEnabled = false;

    _setLoading(true);
    _setError(null);

    try {
      AppLogger.info("جلب المتاجر من Supabase...");

      final response = await _supabase
          .from('stores')
          .select(
            '*, merchants(current_tier_id, package_expiry_date, remaining_orders)',
          )
          .eq('is_active', true)
          .order('created_at', ascending: false);

      final fetchedStores = (response as List).map((data) {
        final storeMap = Map<String, dynamic>.from(data);
        final store = StoreModel.fromSupabaseMap(storeMap);
        final isSubscribed = _isMerchantSubscribed(storeMap);
        return isSubscribed ? store : store.copyWith(isOpen: false);
      }).toList();

      // لا نعرض متاجر بدون عنوان (العنوان مشتق من الحقول التفصيلية أيضاً).
      _stores = _filterStoresWithAddress(fetchedStores);

      if (_stores.isEmpty) {
        AppLogger.info("لا توجد متاجر في قاعدة البيانات");
      }

      // تصنيف المتاجر
      _filteredStores = List.from(_stores);
      _featuredStores.clear();
      // Since isFeatured doesn't exist, we'll use active stores as featured for now
      _featuredStores.addAll(_stores.where((s) => s.isActive).toList());
      _updateStoresByCategory();

      AppLogger.info("تم جلب ${_stores.length} متجر بنجاح");
      _setError(null);
    } catch (e, stack) {
      AppLogger.error("خطأ في جلب المتاجر: $e", stack);
      _stores = [];
      _filteredStores = [];
      _setError('فشل في تحميل المتاجر من قاعدة البيانات');
    } finally {
      _setLoading(false);
    }
  }

  /// جلب المتاجر في نطاق التوصيل الفعلي للعميل.
  Future<void> fetchNearbyStores({
    required double latitude,
    required double longitude,
    double maxDistanceKm = StoreModel.defaultDeliverySearchRadiusKm,
    String? categoryFilter,
  }) => _loadStoresForLocation(
    latitude: latitude,
    longitude: longitude,
    maxDistanceKm: maxDistanceKm,
    categoryFilter: categoryFilter,
  );

  /// عند غياب إحداثيات العنوان تكون النتيجة قائمة استكشاف حسب المدينة.
  Future<void> fetchStoresForDeliveryLocation(LocationProvider location) {
    final address = location.deliveryAddress;
    return _loadStoresForLocation(
      city: address?.city,
      governorate: address?.governorate,
      latitude: location.deliveryLatitude,
      longitude: location.deliveryLongitude,
      maxDistanceKm: StoreModel.defaultDeliverySearchRadiusKm,
    );
  }

  Future<void> _loadStoresForLocation({
    String? city,
    String? governorate,
    double? latitude,
    double? longitude,
    required double maxDistanceKm,
    String? categoryFilter,
  }) async {
    final request = ++_nearbyRequest;
    _nearbyModeEnabled = true;
    _setLoading(true);
    _setError(null);

    try {
      final hasCoordinates = latitude != null && longitude != null;
      final normalizedCity = AddressUtils.normalizeDeliveryArea(city);
      final normalizedGovernorate = AddressUtils.normalizeDeliveryArea(
        governorate,
      );
      final maxRadius = maxDistanceKm > 0
          ? maxDistanceKm
          : StoreModel.defaultDeliverySearchRadiusKm;
      final category = categoryFilter?.trim();
      final scopedCategory = category == null || category.isEmpty
          ? null
          : category;

      if (!hasCoordinates && normalizedCity.isEmpty) {
        _replaceNearbyStores([]);
        return;
      }

      final rows = await _readStoresForLocation(
        category: scopedCategory,
        latitude: latitude,
        maxRadius: maxRadius,
      );
      if (request != _nearbyRequest) return;

      final matches = <({StoreModel store, double? distance})>[];
      for (final row in rows) {
        final store = StoreModel.fromSupabaseMap(row);
        if (!_hasDisplayableAddress(store)) continue;

        if ((normalizedCity.isNotEmpty &&
                AddressUtils.normalizeDeliveryArea(store.city) !=
                    normalizedCity) ||
            (normalizedGovernorate.isNotEmpty &&
                AddressUtils.normalizeDeliveryArea(store.governorate) !=
                    normalizedGovernorate)) {
          continue;
        }

        double? distance;
        if (latitude != null && longitude != null) {
          distance = store.deliveryDistanceKmTo(
            customerLatitude: latitude,
            customerLongitude: longitude,
            maxDistanceKm: maxRadius,
          );
          if (distance == null) continue;
        }

        matches.add((store: store, distance: distance));
      }

      matches.sort((a, b) {
        if (a.distance != null && b.distance != null) {
          final distanceOrder = a.distance!.compareTo(b.distance!);
          if (distanceOrder != 0) return distanceOrder;
        }
        final dateOrder = b.store.createdAt.compareTo(a.store.createdAt);
        return dateOrder == 0 ? a.store.id.compareTo(b.store.id) : dateOrder;
      });
      _replaceNearbyStores(matches.map((match) => match.store).toList());
    } catch (error, stackTrace) {
      if (request != _nearbyRequest) return;
      AppLogger.error(
        'تعذر تحميل المتاجر التي تغطي موقع العميل',
        error,
        stackTrace,
      );
      _replaceNearbyStores([]);
      _setError('تعذر تحميل المتاجر القريبة حالياً');
    } finally {
      if (request == _nearbyRequest) _setLoading(false);
    }
  }

  Future<List<Map<String, dynamic>>> _readStoresForLocation({
    required String? category,
    required double? latitude,
    required double maxRadius,
  }) async {
    var query = _supabase.from('stores').select().eq('is_active', true);
    if (category != null) query = query.eq('category', category);
    if (latitude != null) {
      // Use a latitude band for the query and exact distance after loading.
      final latitudeDelta = maxRadius / 100;
      query = query
          .gte('latitude', latitude - latitudeDelta)
          .lte('latitude', latitude + latitudeDelta);
    }

    final stores = <Map<String, dynamic>>[];
    const pageSize = 500;
    for (var offset = 0; ; offset += pageSize) {
      final rows = await query.order('id').range(offset, offset + pageSize - 1);
      stores.addAll(rows);
      if (rows.length < pageSize) return stores;
    }
  }

  void _replaceNearbyStores(List<StoreModel> stores) {
    _nearbyStores = stores;
    _stores = List.from(stores);
    _featuredStores = List.from(stores);
    _filteredStores = List.from(stores);
    _updateStoresByCategory();
    notifyListeners();
  }

  /// تحديث المتاجر المميزة بناءً على موقع العميل
  void updateFeaturedStoresFromLocation() {
    if (_nearbyStores.isNotEmpty) {
      _featuredStores = List.from(_nearbyStores);
    } else {
      _featuredStores = _stores.where((s) => s.isActive).toList();
    }
    notifyListeners();
  }

  /// تحديث تصنيف المتاجر حسب الفئة
  void _updateStoresByCategory() {
    _storesByCategory.clear();
    // Since category doesn't exist, we'll categorize by name for now
    final source = _nearbyModeEnabled
        ? _nearbyStores
        : (_stores.isNotEmpty ? _stores : _nearbyStores);
    for (final store in source) {
      final category = _resolveStoreCategoryId(store);
      if (!_storesByCategory.containsKey(category)) {
        _storesByCategory[category] = [];
      }
      _storesByCategory[category]!.add(store);
    }
  }

  void updateCategoryMapping(Map<String, String> mapping) {
    _categoryMapping = mapping;
    // تأجيل notifyListeners إلى ما بعد انتهاء مرحلة البناء
    WidgetsBinding.instance.addPostFrameCallback((_) {
      notifyListeners();
    });
  }

  /// بناء قائمة الفئات المتاحة لاستخدامها في واجهة المستخدم
  Map<String, String> getStoreCategories({
    Map<String, String>? categoryMapping,
  }) {
    final categories = <String, String>{'all': 'الكل'};

    // If the app is currently scoped to nearby stores only, _stores may be empty.
    // Fall back to _nearbyStores to keep category chips working.
    final source = _nearbyModeEnabled
        ? _nearbyStores
        : (_stores.isNotEmpty ? _stores : _nearbyStores);
    for (final store in source) {
      final categoryId = _resolveStoreCategoryId(store);
      if (categoryId.isEmpty) continue;

      // Use mapping if available to get a human-readable name
      final categoryName =
          categoryMapping?[categoryId] ??
          _categoryMapping[categoryId] ??
          _formatCategoryLabel(categoryId);
      categories[categoryId] = categoryName;
    }

    return categories;
  }

  void ensureRealtimeSubscription() {
    if (_storeStreamSub != null) return;
    if (_realtimeTemporarilyDisabled) {
      AppLogger.warning(
        '⏸️ تم تعطيل بث المتاجر مؤقتاً بعد فشل الاتصال، سيتم إعادة المحاولة لاحقاً',
      );
      return;
    }

    AppLogger.info('🔄 تفعيل التحديث الفوري لقائمة المتاجر');
    _storeStreamSub = _supabase
        .from('stores')
        .stream(primaryKey: ['id'])
        .eq('is_active', true)
        .listen(
          (payload) {
            try {
              final updatedStores = payload
                  .map((row) => StoreModel.fromSupabaseMap(row))
                  .toList();
              _applyRealtimeStores(updatedStores);
            } catch (e) {
              AppLogger.error('خطأ في معالجة بث المتاجر', e);
            }
          },
          onError: (error) {
            // Don't log timeout errors as errors - they're expected with slow connections
            final isTimeoutError =
                error.toString().contains('timedOut') ||
                error.toString().contains('RealtimeSubscribeException');

            if (isTimeoutError) {
              AppLogger.warning(
                '⏱️ انتهت مهلة الاشتراك في البث الفوري - سيتم إعادة المحاولة',
                error,
              );
            } else {
              AppLogger.error('بث المتاجر الفوري توقف بسبب خطأ', error);
            }

            _storeStreamSub?.cancel();
            _storeStreamSub = null;
            // تحديث القائمة فقط إذا لم يكن في وضع النطاق الجغرافي
            // لأن fetchStores يجلب كل المتاجر بدون تصفية موقع
            if (!_nearbyModeEnabled) {
              unawaited(fetchStores(refresh: true));
            }
            _handleRealtimeError(error);
          },
        );
  }

  void _handleRealtimeError(dynamic error) {
    // معالجة أخطاء timeout في Realtime subscription
    final isTimeoutError =
        error.toString().contains('timedOut') ||
        error.toString().contains('RealtimeSubscribeException');

    final isHandshakeFailure =
        error is WebSocketChannelException ||
        error.toString().contains('HandshakeException');

    // إذا كان timeout أو handshake failure، نعطل البث مؤقتاً
    if (!isHandshakeFailure && !isTimeoutError) {
      return;
    }

    if (_realtimeTemporarilyDisabled) {
      // Don't spam logs with repeated retry attempts
      return;
    }

    _realtimeTemporarilyDisabled = true;
    _realtimeRetryTimer?.cancel();

    final errorType = isTimeoutError ? 'انتهاء المهلة الزمنية' : 'فشل المصافحة';
    AppLogger.warning(
      '⏸️ تم تعطيل البث الفوري مؤقتاً بسبب $errorType. سنعيد المحاولة خلال ${_realtimeRetryDelay.inSeconds} ثانية.',
      error,
    );

    _realtimeRetryTimer = Timer(_realtimeRetryDelay, () {
      _realtimeTemporarilyDisabled = false;
      AppLogger.info('🔁 إعادة محاولة تفعيل البث الفوري للمتاجر');
      ensureRealtimeSubscription();
    });
  }

  void _applyRealtimeStores(List<StoreModel> stores) {
    if (_nearbyModeEnabled) {
      // في وضع الزون الجغرافي: نحدّث بيانات المتاجر الموجودة فقط بدون استبدال القائمة
      // هذا يضمن تحديث حالة is_open وبيانات أخرى دون التأثير على فلترة الموقع
      bool anyChange = false;
      final updatedById = <String, StoreModel>{for (final s in stores) s.id: s};
      for (int i = 0; i < _nearbyStores.length; i++) {
        final updated = updatedById[_nearbyStores[i].id];
        if (updated != null) {
          // نحتفظ فقط بالحقول التي تتغير في الوقت الفعلي
          final merged = _nearbyStores[i].copyWith(
            isOpen: updated.isOpen,
            fulfillmentType: updated.fulfillmentType,
            isAcceptingOrders: updated.isAcceptingOrders,
            isActive: updated.isActive,
            rating: updated.rating,
            reviewCount: updated.reviewCount,
            deliveryFee: updated.deliveryFee,
            deliveryTime: updated.deliveryTime,
          );
          if (merged.isOpen != _nearbyStores[i].isOpen ||
              merged.isActive != _nearbyStores[i].isActive ||
              merged.fulfillmentType != _nearbyStores[i].fulfillmentType ||
              merged.isAcceptingOrders != _nearbyStores[i].isAcceptingOrders) {
            _nearbyStores[i] = merged;
            anyChange = true;
          }
        }
      }
      if (anyChange) {
        _stores = List.from(_nearbyStores);
        _filteredStores = List.from(_nearbyStores);
        _featuredStores = _nearbyStores.where((s) => s.isActive).toList();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          notifyListeners();
        });
      }
      return;
    }
    // في الوضع العام: استبدال القائمة بالكامل
    // لا نعرض متاجر بدون عنوان.
    _stores = _filterStoresWithAddress(stores);
    _filteredStores = List.from(_stores);
    _featuredStores = _stores.where((s) => s.isActive).toList();
    _updateStoresByCategory();
    // تأجيل notifyListeners إلى ما بعد انتهاء مرحلة البناء
    WidgetsBinding.instance.addPostFrameCallback((_) {
      notifyListeners();
    });
  }

  /// Helper method to extract category from store name
  String _getCategoryFromName(String name) {
    if (name.contains('سوبرماركت')) return 'سوبرماركت';
    if (name.contains('مطعم') || name.contains('البيك')) return 'مطاعم';
    if (name.contains('صيدلية')) return 'صيدلية';
    if (name.contains('مقهى') || name.contains('ستارباكس')) return 'مقاهي';
    if (name.contains('إلكترونيات') || name.contains('إكسترا')) {
      return 'إلكترونيات';
    }
    if (name.contains('مخبز')) return 'مخابز';
    return 'عام';
  }

  String _resolveStoreCategoryId(StoreModel store) {
    final category = store.category?.trim() ?? '';
    final name = store.name.trim();

    // 1. Unify Pharmacy under the official database UUID
    if (category == '27fb2938-4949-4720-bbe1-56816279db0a' ||
        category == 'صيدلية' ||
        category == 'صيدليات' ||
        category == 'pharmacy' ||
        name.contains('صيدلية') ||
        name.contains('صيدليه')) {
      return '27fb2938-4949-4720-bbe1-56816279db0a';
    }

    // 2. Unify Clothing under the official database UUID
    if (category == '822c0cf0-3f31-4b8b-97a6-64e50bd72cd6' ||
        category == 'clothing' ||
        category == 'ملابس' ||
        category == 'أزياء' ||
        category == 'ملابس وأزياء') {
      return '822c0cf0-3f31-4b8b-97a6-64e50bd72cd6';
    }

    if (category.isNotEmpty) {
      return category;
    }
    return _getCategoryFromName(store.name);
  }

  String _formatCategoryLabel(String raw) {
    if (raw.isEmpty) return 'عام';
    if (raw == '27fb2938-4949-4720-bbe1-56816279db0a') return 'صيدلية';
    if (raw == '822c0cf0-3f31-4b8b-97a6-64e50bd72cd6') return 'ملابس وأزياء';
    return raw;
  }

  /// واجهة خارجية لاستخدامها من الشاشات التي تعتمد على أسماء الفئات
  String getCategoryName(String? categoryId) {
    if (categoryId == null || categoryId.isEmpty) {
      return 'غير محدد';
    }

    // Fallbacks for known UUIDs
    if (categoryId == '27fb2938-4949-4720-bbe1-56816279db0a') return 'صيدلية';
    if (categoryId == '822c0cf0-3f31-4b8b-97a6-64e50bd72cd6') {
      return 'ملابس وأزياء';
    }

    // Check internal mapping first for performance
    if (_categoryMapping.containsKey(categoryId)) {
      return _categoryMapping[categoryId]!;
    }

    final categories = getStoreCategories();
    if (categories.containsKey(categoryId)) {
      return categories[categoryId]!;
    }
    // fallback if UI passes label directly
    final match = categories.entries
        .firstWhere(
          (entry) => entry.value == categoryId,
          orElse: () => const MapEntry('', 'غير محدد'),
        )
        .value;
    return match;
  }

  /// تصفية المتاجر محلياً (للأداء الأفضل)
  /// يستخدم المتاجر القريبة إذا كانت متاحة، وإلا يستخدم جميع المتاجر
  void filterStores(String searchQuery, String category) {
    // استخدام المتاجر القريبة إذا كانت متاحة
    final sourceStores = _nearbyModeEnabled
        ? _nearbyStores
        : (_nearbyStores.isNotEmpty ? _nearbyStores : _stores);
    List<StoreModel> filtered = List.from(sourceStores);

    // تصفية حسب الفئة
    final shouldFilterCategory =
        category.isNotEmpty && category != 'all' && category != 'الكل';

    if (shouldFilterCategory) {
      filtered = filtered
          .where((store) => _resolveStoreCategoryId(store) == category)
          .toList();
    }

    // تصفية حسب النص
    if (searchQuery.isNotEmpty) {
      filtered = filtered
          .where(
            (store) =>
                store.name.toLowerCase().contains(searchQuery.toLowerCase()) ||
                (store.description?.toLowerCase().contains(
                      searchQuery.toLowerCase(),
                    ) ??
                    false) ||
                (store.address.toLowerCase().contains(
                  searchQuery.toLowerCase(),
                )),
          )
          .toList();
    }

    _filteredStores = filtered;
    // تأجيل notifyListeners إلى ما بعد انتهاء مرحلة البناء
    WidgetsBinding.instance.addPostFrameCallback((_) {
      notifyListeners();
    });
  }

  /// ترتيب المتاجر بناءً على القيم الحقيقية المتوفرة في الـ StoreModel
  void sortStores(String sortBy) {
    switch (sortBy) {
      case 'الأعلى تقييماً':
        _filteredStores.sort((a, b) => b.rating.compareTo(a.rating));
        break;
      case 'الأكثر طلباً':
        _filteredStores.sort((a, b) => b.reviewCount.compareTo(a.reviewCount));
        break;
      case 'الأقل رسوم توصيل':
        _filteredStores.sort((a, b) => a.deliveryFee.compareTo(b.deliveryFee));
        break;
      case 'الأسرع توصيل':
        _filteredStores.sort(
          (a, b) => a.deliveryTime.compareTo(b.deliveryTime),
        );
        break;
      default:
        _filteredStores.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    }
    // تأجيل notifyListeners إلى ما بعد انتهاء مرحلة البناء
    WidgetsBinding.instance.addPostFrameCallback((_) {
      notifyListeners();
    });
  }

  /// إعادة تعيين التصفية
  void resetFilters() {
    // استخدام المتاجر القريبة إذا كانت متاحة
    _filteredStores = _nearbyModeEnabled
        ? List.from(_nearbyStores)
        : (_nearbyStores.isNotEmpty
              ? List.from(_nearbyStores)
              : List.from(_stores));
    // تأجيل notifyListeners إلى ما بعد انتهاء مرحلة البناء
    WidgetsBinding.instance.addPostFrameCallback((_) {
      notifyListeners();
    });
  }

  /// Get store by ID
  StoreModel? getStoreById(String id) {
    try {
      return _stores.firstWhere((store) => store.id == id);
    } catch (e) {
      return null;
    }
  }

  /// Clear data
  void clear() {
    _nearbyRequest++;
    _isLoading = false;
    // منع ظهور "كل المتاجر" عبر البث الفوري بعد مسح البيانات.
    _nearbyModeEnabled = true;
    _stores = [];
    _filteredStores = [];
    _featuredStores = [];
    _nearbyStores = [];
    _storesByCategory.clear();
    _storeSectionsCache.clear();
    _storeDetailCache.clear();
    _storeCoverCache.clear();
    _error = null;
    notifyListeners();
  }

  Future<List<Map<String, dynamic>>> fetchStoreSections(
    String storeId, {
    bool forceRefresh = false,
  }) async {
    if (!forceRefresh && _storeSectionsCache.containsKey(storeId)) {
      return _storeSectionsCache[storeId]!;
    }

    try {
      final response = await _supabase
          .from('store_sections')
          .select('id, name, description, display_order, is_active')
          .eq('store_id', storeId)
          .eq('is_active', true)
          .order('display_order')
          .timeout(const Duration(seconds: 8));

      final sections = List<Map<String, dynamic>>.from(response);
      _storeSectionsCache[storeId] = sections;
      return sections;
    } catch (e) {
      AppLogger.error('خطأ في جلب تصنيفات المتجر $storeId', e);
      return _storeSectionsCache[storeId] ?? [];
    }
  }

  Future<StoreDetailBundle> fetchStoreDetailBundle(
    String storeId, {
    required String merchantId,
    bool forceRefresh = false,
  }) async {
    if (!forceRefresh && _storeDetailCache.containsKey(storeId)) {
      return _storeDetailCache[storeId]!;
    }

    try {
      final orderWindowsFuture = _supabase
          .from('store_order_windows')
          .select('day_of_week, open_time, close_time, is_active')
          .eq('store_id', storeId)
          .eq('is_active', true)
          .order('day_of_week')
          .timeout(const Duration(seconds: 8));

      final branchesFuture = _supabase
          .from('store_branches')
          .select('id, name, address, phone, is_active')
          .eq('store_id', storeId)
          .eq('is_active', true)
          .order('name')
          .timeout(const Duration(seconds: 8));

      final paymentFuture = _supabase
          .from('store_payment_methods')
          .select('method')
          .eq('store_id', storeId)
          .eq('is_active', true)
          .timeout(const Duration(seconds: 8));

      final merchantFuture = _supabase
          .from('profiles')
          .select('full_name')
          .eq('id', merchantId)
          .maybeSingle()
          .timeout(const Duration(seconds: 8));

      final results = await Future.wait([
        orderWindowsFuture,
        branchesFuture,
        paymentFuture,
        merchantFuture,
      ]);

      final bundle = StoreDetailBundle(
        orderWindows: List<Map<String, dynamic>>.from(results[0] as List),
        branches: List<Map<String, dynamic>>.from(results[1] as List),
        paymentMethods: _mapPaymentMethods(results[2] as List),
        merchantName:
            (results[3] as Map<String, dynamic>?)?['full_name'] as String? ??
            'غير متوفر',
      );

      _storeDetailCache[storeId] = bundle;
      return bundle;
    } catch (e) {
      AppLogger.error('خطأ في جلب تفاصيل المتجر $storeId', e);
      return _storeDetailCache[storeId] ?? const StoreDetailBundle.empty();
    }
  }

  Future<String?> fetchStoreCoverUrl(
    StoreModel store, {
    bool forceRefresh = false,
  }) async {
    if (!forceRefresh && _storeCoverCache.containsKey(store.id)) {
      return _storeCoverCache[store.id];
    }

    final storage = _supabase.storage.from('stores');
    final basePath = '${store.merchantId}/stores/${store.id}';
    const candidates = ['cover.jpg', 'cover.png', 'cover.jpeg'];

    for (final candidate in candidates) {
      final path = '$basePath/$candidate';
      try {
        final signed = await storage.createSignedUrl(path, 60);
        if (signed.isNotEmpty) {
          final publicUrl = storage.getPublicUrl(path);
          _storeCoverCache[store.id] = publicUrl;
          return publicUrl;
        }
      } catch (_) {
        // تجاهل الأخطاء لكل مسار واستمر في التحقق من الامتدادات الأخرى
      }
    }

    _storeCoverCache[store.id] = null;
    return null;
  }

  List<String> _mapPaymentMethods(List<dynamic> response) {
    if (response.isEmpty) return const ['نقدي'];

    return response.map((item) {
      final method = item['method'] as String? ?? 'cash';
      switch (method) {
        case 'cash':
          return 'نقدي';
        case 'card':
          return 'بطاقة ائتمان';
        case 'wallet':
          return 'محفظة إلكترونية';
        default:
          return method;
      }
    }).toList();
  }
}

class StoreDetailBundle {
  final List<Map<String, dynamic>> orderWindows;
  final List<Map<String, dynamic>> branches;
  final List<String> paymentMethods;
  final String merchantName;

  const StoreDetailBundle({
    required this.orderWindows,
    required this.branches,
    required this.paymentMethods,
    required this.merchantName,
  });

  const StoreDetailBundle.empty()
    : orderWindows = const [],
      branches = const [],
      paymentMethods = const ['نقدي'],
      merchantName = 'غير متوفر';
}
