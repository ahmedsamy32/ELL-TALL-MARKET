import 'package:geocoding/geocoding.dart';
import 'package:ell_tall_market/core/logger.dart';

/// 🏠 أدوات مشتركة لمعالجة العناوين
///
/// تم استخراجها من الملفات المكررة:
/// - advanced_map_screen.dart
/// - main_navigation.dart
/// - google_maps_api_service.dart
/// - address_service.dart

class AddressUtils {
  AddressUtils._();

  static String normalizeDeliveryArea(String? input) {
    return (input ?? '')
        .trim()
        .toLowerCase()
        .replaceAll(RegExp('[أإآ]'), 'ا')
        .replaceAll('ى', 'ي')
        .replaceAll('ؤ', 'و')
        .replaceAll('ئ', 'ي')
        .replaceAll('ة', 'ه')
        .replaceAll('ـ', '')
        .replaceFirst(RegExp(r'^(محافظه|مدينه|مركز|حي|منطقه)\s+'), '')
        .replaceAll(RegExp(r'[\-–—_,،.]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  static bool matchesDeliveryArea({
    required String? city,
    required String? governorate,
    required String? storeCity,
    required String? storeGovernorate,
  }) {
    final normalizedCity = normalizeDeliveryArea(city);
    final normalizedGovernorate = normalizeDeliveryArea(governorate);
    return normalizedCity.isNotEmpty &&
        normalizedGovernorate.isNotEmpty &&
        normalizedCity == normalizeDeliveryArea(storeCity) &&
        normalizedGovernorate == normalizeDeliveryArea(storeGovernorate);
  }

  /// إزالة Plus Code من بداية النص
  /// مثال: "HQ5J+JV8، القاهرة" → "القاهرة"
  static String stripLeadingPlusCode(String input) {
    final s = input.trim();
    return s.replaceFirst(
      RegExp(r'^[A-Z0-9]{4}\+[A-Z0-9]{2,3}\s*(?:,|،)?\s*'),
      '',
    );
  }

  /// تنظيف والتحقق من صحة نص العنوان
  ///
  /// يزيل Plus Codes والرموز غير المفيدة وأرقام البريد
  /// يعيد null إذا كان النص غير صالح
  static String? cleanAndValidate(String? text) {
    if (text == null || text.trim().isEmpty) return null;

    var cleaned = stripLeadingPlusCode(text).trim();

    // ❌ رفض Plus Codes (مثل: 7PPR+J3J)
    if (RegExp(r'^[A-Z0-9]{4}\+[A-Z0-9]{2,3}$').hasMatch(cleaned)) {
      return null;
    }

    // 🧹 إزالة أرقام البريد/الضوضاء
    cleaned = cleaned.replaceAll(
      RegExp(
        r'(?<![0-9\u0660-\u0669])[0-9\u0660-\u0669]{5,7}(?![0-9\u0660-\u0669])',
      ),
      '',
    );

    // 🧹 توحيد الفواصل والمسافات
    cleaned = cleaned
        .replaceAll(RegExp(r'\s*(،|,)\s*'), '، ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceAll(RegExp(r'(،\s*){2,}'), '، ')
        .trim();

    // ❌ رفض النصوص التي تحتوي على رموز غريبة فقط
    if (RegExp(r'^[^\u0600-\u06FFa-zA-Z\s]+$').hasMatch(cleaned)) {
      return null;
    }

    // ❌ رفض النصوص القصيرة جداً
    if (cleaned.length < 2) return null;

    // ❌ رفض الأرقام فقط
    if (RegExp(r'^\d+$').hasMatch(cleaned)) return null;

    // ❌ رفض "Unnamed Road" وما شابه
    final lower = cleaned.toLowerCase();
    if (lower == 'unnamed road' ||
        lower == 'unnamed' ||
        cleaned == 'طريق بدون اسم') {
      return null;
    }

    return cleaned;
  }

  /// توحيد نص لإزالة التكرارات
  ///
  /// يزيل البادئات الإدارية ويوحد الفواصل والمسافات
  static String canonicalForDedup(String input) {
    var s = input.trim();
    if (s.isEmpty) return '';

    // إزالة التطويل العربي
    s = s.replaceAll('\u0640', '');

    // إزالة البادئات الإدارية
    s = s
        .replaceFirst(RegExp(r'^\s*محافظة\s+'), '')
        .replaceFirst(RegExp(r'^\s*مركز\s+'), '')
        .replaceFirst(RegExp(r'^\s*مدينة\s+'), '')
        .replaceFirst(RegExp(r'^\s*قرية\s+'), '')
        .replaceFirst(RegExp(r'^\s*حي\s+'), '');

    // توحيد الفواصل والمسافات
    s = s
        .replaceAll(RegExp(r'[\-–—‑]+'), ' ')
        .replaceAll(RegExp(r'\s*(،|,)\s*'), ' ')
        .replaceAll(RegExp(r'[\(\)\[\]\{\}]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim()
        .toLowerCase();

    return s;
  }

  /// توحيد الحروف العربية للمطابقة الدقيقة والتقريبية
  static String normalizeArabic(String text) {
    var s = text.trim();
    if (s.isEmpty) return '';

    // إزالة التشكيل
    s = s.replaceAll(RegExp(r'[\u064B-\u065F\u0670]'), '');
    // إزالة التطويل
    s = s.replaceAll('\u0640', '');

    // توحيد الهمزات والألف
    s = s.replaceAll(RegExp(r'[إأآا]'), 'ا');
    s = s.replaceAll('ة', 'ه');
    s = s.replaceAll('ى', 'ي');
    s = s.replaceAll('ؤ', 'و');
    s = s.replaceAll('ئ', 'ي');

    // إزالة الرموز وعلامات الترقيم
    s = s.replaceAll(RegExp(r'[^\u0600-\u06FFa-zA-Z0-9\s]'), ' ');
    s = s.replaceAll(RegExp(r'\s+'), ' ').trim().toLowerCase();

    return s;
  }

  /// فحص تطابق منطقتين أو مدينتين (الزون) بمرونة وأمان
  static bool matchesZone(String? a, String? b) {
    if (a == null || b == null) return false;
    final cleanA = canonicalForDedup(a);
    final cleanB = canonicalForDedup(b);
    final normA = normalizeArabic(cleanA);
    final normB = normalizeArabic(cleanB);
    if (normA.isEmpty || normB.isEmpty) return false;
    if (normA == normB) return true;

    // تطابق بالاحتواء للأسماء التي لا تقل عن 3 أحرف
    if (normA.length >= 3 && normB.length >= 3) {
      if (normA.contains(normB) || normB.contains(normA)) return true;
    }

    // مقارنة بدون "ال" التعريف
    final noAlA = normA.replaceAll(RegExp(r'\bال'), '');
    final noAlB = normB.replaceAll(RegExp(r'\bال'), '');
    if (noAlA.isNotEmpty && noAlB.isNotEmpty && noAlA == noAlB) return true;
    if (noAlA.length >= 3 && noAlB.length >= 3) {
      if (noAlA.contains(noAlB) || noAlB.contains(noAlA)) return true;
    }

    return false;
  }

  /// بناء عنوان عرض مع إزالة التكرارات
  ///
  /// يأخذ أجزاء العنوان ويدمجها بدون تكرار
  static String composeDisplayAddress({
    required String? governorate,
    required String? city,
    required String? district,
    required String? street,
    required String fallback,
    int maxParts = 4,
  }) {
    final parts = <String>[];

    void add(String? value) {
      final v = (value ?? '').trim();
      if (v.isEmpty) return;
      final cv = canonicalForDedup(v);
      if (cv.isEmpty) return;
      for (final p in parts) {
        final cp = canonicalForDedup(p);
        if (cp == cv || cp.contains(cv)) return;
      }
      parts.add(v);
    }

    // الأكثر تحديداً أولاً
    add(street);
    add(district);
    add(city);
    add(governorate);

    final displayParts = parts.take(maxParts).toList(growable: false);
    return displayParts.isNotEmpty ? displayParts.join('، ') : fallback;
  }

  /// Fallback: تحويل إحداثيات لعنوان باستخدام geocoding package
  ///
  /// يُستخدم كبديل لما Google Maps API يفشل
  static Future<String?> fallbackAddressFromPlacemark(
    double lat,
    double lng, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    try {
      final placemarks = await Geocoding()
          .placemarkFromCoordinates(lat, lng)
          .timeout(
            timeout,
            onTimeout: () {
              AppLogger.warning(
                '⏱️ Placemark timeout after ${timeout.inSeconds}s',
              );
              return <Placemark>[];
            },
          );
      if (placemarks.isEmpty) return null;

      final placemark = placemarks.first;
      final parts = <String>[];

      void add(String? v) {
        final cleaned = cleanAndValidate(v);
        if (cleaned == null) return;
        final cv = canonicalForDedup(cleaned);
        if (cv.isEmpty) return;
        for (final p in parts) {
          final cp = canonicalForDedup(p);
          if (cp == cv || cp.contains(cv) || cv.contains(cp)) return;
        }
        parts.add(cleaned);
      }

      add(placemark.thoroughfare);
      add(placemark.street);
      add(placemark.subLocality);
      add(placemark.locality);
      add(placemark.administrativeArea);

      const maxDisplayParts = 4;
      final displayParts = parts.take(maxDisplayParts).toList(growable: false);
      return displayParts.isEmpty ? 'موقع محدد' : displayParts.join('، ');
    } catch (e) {
      AppLogger.warning('❌ Fallback placemark error: $e');
      return null;
    }
  }

  /// إضافة قيمة لقائمة أجزاء العنوان مع تجنب التكرار
  static void addDeduplicated(List<String> parts, String? value) {
    final cleaned = cleanAndValidate(value);
    if (cleaned == null) return;
    final cv = canonicalForDedup(cleaned);
    if (cv.isEmpty) return;
    for (final p in parts) {
      final cp = canonicalForDedup(p);
      if (cp == cv || cp.contains(cv) || cv.contains(cp)) return;
    }
    parts.add(cleaned);
  }
}
