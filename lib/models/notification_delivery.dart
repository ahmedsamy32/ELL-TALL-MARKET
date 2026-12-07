/// Delivery metadata shared by FCM, Realtime and Android local notifications.
abstract final class NotificationDelivery {
  static const androidChannelId = 'ell_tall_market';

  static String? identifier(Map<String, dynamic> data, {String? messageId}) {
    final id = data['notification_id'];
    return id is String && id.trim().isNotEmpty ? id : messageId;
  }

  static int localId(String id) {
    var hash = 0x811c9dc5;
    for (final codeUnit in id.codeUnits) {
      hash = ((hash ^ codeUnit) * 0x01000193) & 0xffffffff;
    }
    return hash & 0x7fffffff;
  }

  static String? normalizedRole(Object? role) => switch (role) {
    'delivery_office' => 'delivery_company_admin',
    String value when value.isNotEmpty => value,
    _ => null,
  };

  static bool allowsPresentation({
    required Map<String, dynamic> preferences,
    required Map<String, dynamic> data,
    required String channel,
  }) {
    if (preferences['enabled'] == false) return false;
    final channels = preferences['channels'];
    if (channels is Map &&
        (channels[channel] == false ||
            channel == 'local' && channels['push'] == false)) {
      return false;
    }

    final types = preferences['types'];
    final type = data['notification_type'] ?? data['category'];
    final event = data['event'] ?? data['type'];
    if (type == 'promotion' || event == 'promotion_published') {
      return types is Map &&
          types['promotion'] == true &&
          preferences['promotion_opted_in_at'] != null;
    }
    if (types is! Map) return true;
    if ((type == 'order' || event is String && event.startsWith('order_')) &&
        types['order'] == false) {
      return false;
    }
    if (type == 'system' && types['system'] == false) return false;
    if (event != 'order_status_changed' && event != 'order_status_change') {
      return true;
    }

    final status = data['status'] ?? data['new_status'];
    return switch (types['order_level']) {
      'important' => !const {'pending', 'confirmed', 'ready'}.contains(status),
      'delivery_only' => const {
        'in_transit',
        'on_the_way',
        'out_for_delivery',
        'picked_up',
        'delivered',
        'cancelled',
        'rejected',
      }.contains(status),
      _ => true,
    };
  }
}

/// Keeps one presentation per delivery across multiple foreground transports.
class NotificationPresentationHistory {
  NotificationPresentationHistory({this.capacity = 100});

  final int capacity;
  final Set<String> _recent = {};

  bool claim(String id) {
    if (!_recent.add(id)) return false;
    if (_recent.length > capacity) _recent.remove(_recent.first);
    return true;
  }

  void clear() => _recent.clear();
}
