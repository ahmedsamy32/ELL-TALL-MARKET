import 'package:ell_tall_market/models/notification_delivery.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Realtime and FCM claim the same row only once', () {
    final history = NotificationPresentationHistory();
    final realtimeId = NotificationDelivery.identifier({
      'notification_id': 'row-a',
    });
    final fcmId = NotificationDelivery.identifier({
      'notification_id': 'row-a',
    }, messageId: 'transport-a');

    expect(history.claim(realtimeId!), isTrue);
    expect(history.claim(fcmId!), isFalse);
    expect(history.claim('row-b'), isTrue);
    expect(
      NotificationDelivery.localId(realtimeId),
      NotificationDelivery.localId(fcmId),
    );
  });

  test('promotion delivery requires an explicit consent timestamp', () {
    const data = {'event': 'promotion_published'};
    expect(
      NotificationDelivery.allowsPresentation(
        preferences: const {
          'types': {'promotion': true},
        },
        data: data,
        channel: 'local',
      ),
      isFalse,
    );
    expect(
      NotificationDelivery.allowsPresentation(
        preferences: const {
          'types': {'promotion': true},
          'promotion_opted_in_at': '2026-12-07T08:00:00Z',
        },
        data: data,
        channel: 'local',
      ),
      isTrue,
    );
  });

  test('order preferences mute presentation selectively', () {
    const data = {'event': 'order_status_changed', 'status': 'ready'};
    expect(
      NotificationDelivery.allowsPresentation(
        preferences: const {},
        data: data,
        channel: 'local',
      ),
      isTrue,
    );
    expect(
      NotificationDelivery.allowsPresentation(
        preferences: const {
          'types': {'order_level': 'delivery_only'},
        },
        data: data,
        channel: 'local',
      ),
      isFalse,
    );
    expect(
      NotificationDelivery.allowsPresentation(
        preferences: const {
          'types': {'order_level': 'delivery_only'},
        },
        data: const {'event': 'order_status_changed', 'status': 'picked_up'},
        channel: 'local',
      ),
      isTrue,
    );
  });
}
