import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';
import 'package:ell_tall_market/core/logger.dart';
import 'package:ell_tall_market/models/address_model.dart';
import 'package:ell_tall_market/services/address_service.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// Location Provider لمشاركة موقع المستخدم عبر التطبيق
/// يُستخدم لفلترة المتاجر بناءً على نطاق التوصيل
class LocationProvider with ChangeNotifier {
  double? _latitude;
  double? _longitude;
  String? _address;
  bool _isLoading = false;
  String? _error;
  bool _permissionDenied = false;
  AddressModel? _deliveryAddress;
  bool _useDeviceForDelivery = false;
  String? _deviceLocationAccount;

  // Getters
  double? get latitude => _latitude;
  double? get longitude => _longitude;
  String? get address => _address;
  bool get isLoading => _isLoading;
  String? get error => _error;
  bool get permissionDenied => _permissionDenied;
  bool get hasLocation => _latitude != null && _longitude != null;
  String? get _accountId => Supabase.instance.client.auth.currentUser?.id;
  AddressModel? get deliveryAddress {
    final address = _deliveryAddress;
    return address != null && address.clientId == _accountId ? address : null;
  }

  bool get hasDeliveryLocation => deliveryAddress != null || hasLocation;

  bool get usesDeviceForDelivery =>
      _useDeviceForDelivery && _deviceLocationAccount == _accountId;

  double? get deliveryLatitude {
    final address = deliveryAddress;
    return address == null ? _latitude : address.latitude;
  }

  double? get deliveryLongitude {
    final address = deliveryAddress;
    return address == null ? _longitude : address.longitude;
  }

  bool get requiresDeliveryAddressConfirmation {
    final address = deliveryAddress;
    return address != null &&
        (!address.hasCoordinates ||
            address.city.trim().isEmpty ||
            (address.governorate ?? '').trim().isEmpty);
  }

  void selectDeliveryAddress(AddressModel? address) {
    _deliveryAddress = address;
    _useDeviceForDelivery = address == null;
    _deviceLocationAccount = _useDeviceForDelivery ? _accountId : null;
    notifyListeners();
  }

  Future<void> resolveDefaultDeliveryAddress() async {
    final userId = _accountId;
    if (userId == null || deliveryAddress != null || usesDeviceForDelivery) {
      return;
    }
    try {
      final addresses = await AddressService.getSavedAddresses(userId);
      if (_accountId == userId &&
          deliveryAddress == null &&
          !usesDeviceForDelivery &&
          addresses.isNotEmpty) {
        selectDeliveryAddress(addresses.first);
      }
    } catch (error) {
      AppLogger.warning('تعذر تحميل عنوان التوصيل المحفوظ', error);
    }
  }

  /// الحصول على الموقع الحالي
  Future<bool> getCurrentLocation() async {
    if (_isLoading) return false;

    _isLoading = true;
    _error = null;
    notifyListeners();

    try {
      // 1. التحقق من تفعيل خدمة الموقع (GPS)
      bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        _permissionDenied = false;
        _error = 'خدمة الموقع غير مفعّلة';
        _isLoading = false;
        notifyListeners();
        return false;
      }

      // 2. التحقق من الصلاحيات
      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
        if (permission == LocationPermission.denied) {
          _permissionDenied = true;
          _error = 'تم رفض صلاحية الموقع';
          _isLoading = false;
          notifyListeners();
          return false;
        }
      }

      if (permission == LocationPermission.deniedForever) {
        _permissionDenied = true;
        _error = 'صلاحية الموقع مرفوضة نهائياً. يرجى تفعيلها من الإعدادات';
        _isLoading = false;
        notifyListeners();
        return false;
      }

      // 3. كاش مبدئي إن وُجد
      final lastPosition = await Geolocator.getLastKnownPosition();
      if (lastPosition != null) {
        _latitude = lastPosition.latitude;
        _longitude = lastPosition.longitude;
        _permissionDenied = false;
        _error = null;
        AppLogger.info(
          '📍 تم تحديد الموقع المبدئي من الكاش: ($_latitude, $_longitude)',
        );
      }

      // 4. الحصول على الموقع المباشر الدقيق
      try {
        Position position = await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(
            accuracy: LocationAccuracy.medium,
            timeLimit: Duration(seconds: 10),
          ),
        );

        _latitude = position.latitude;
        _longitude = position.longitude;
        _permissionDenied = false;
        _error = null;

        AppLogger.info('📍 تم تحديد الموقع عبر GPS: ($_latitude, $_longitude)');
      } catch (e) {
        // إذا فشل الحصول على الموقع الدقيق، ولكن تم العثور على آخر موقع معروف من الكاش
        if (_latitude != null && _longitude != null) {
          AppLogger.warning(
            '⚠️ تعذر جلب الموقع المباشر، تم الاعتماد على آخر موقع معروف.',
          );
          _isLoading = false;
          notifyListeners();
          return true;
        }
        rethrow;
      }

      _isLoading = false;
      notifyListeners();
      return true;
    } catch (e) {
      AppLogger.error('❌ خطأ في تحديد الموقع', e);
      _error = 'فشل في تحديد الموقع. يرجى التأكد من تشغيل الـ GPS والإعدادات.';
      _isLoading = false;
      notifyListeners();
      return false;
    }
  }

  /// تعيين الموقع يدوياً (من عنوان محفوظ مثلاً)
  void setLocation({
    required double latitude,
    required double longitude,
    String? address,
  }) {
    _latitude = latitude;
    _longitude = longitude;
    _address = address;
    _error = null;
    notifyListeners();
  }

  /// مسح الموقع
  void clearLocation() {
    _latitude = null;
    _longitude = null;
    _address = null;
    _error = null;
    notifyListeners();
  }
}
