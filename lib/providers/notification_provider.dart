import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../core/logger.dart';
import '../models/notification_delivery.dart';
import '../models/notification_model.dart';
import '../services/notification_service.dart';

typedef _NotificationScope = ({String userId, String role, String? storeId});

class NotificationProvider with ChangeNotifier {
  final _supabase = Supabase.instance.client;
  late final StreamSubscription<AuthState> _authSubscription;
  RealtimeChannel? _notificationsChannel;
  _NotificationScope? _scope;

  List<NotificationModel> _notifications = [];
  bool _isLoading = false;
  String? _error;
  bool _disposed = false;
  int _request = 0;
  int _subscription = 0;
  final Map<String, NotificationModel?> _liveChanges = {};

  NotificationProvider() {
    _authSubscription = _supabase.auth.onAuthStateChange.listen((state) {
      final scope = _scope;
      if (scope != null && state.session?.user.id != scope.userId) {
        clearData();
      }
    });
  }

  List<NotificationModel> get notifications =>
      List.unmodifiable(_notifications);
  bool get isLoading => _isLoading;
  String? get error => _error;
  int get unreadCount => _notifications.where((item) => !item.isRead).length;

  List<NotificationModel> getNotificationsForRole(String? role) => role == null
      ? notifications
      : _notifications.where((item) => _matchesRole(item, role)).toList();

  int getUnreadCountForRole(String? role) =>
      getNotificationsForRole(role).where((item) => !item.isRead).length;

  bool _matchesRole(NotificationModel item, String role) {
    return NotificationDelivery.normalizedRole(item.targetRole) == role ||
        NotificationDelivery.normalizedRole(item.data?['audience']) == role;
  }

  bool _matchesScope(NotificationModel item, _NotificationScope scope) {
    if (_supabase.auth.currentUser?.id != scope.userId ||
        !_matchesRole(item, scope.role)) {
      return false;
    }
    if (item.userId == scope.userId) {
      return scope.storeId == null ||
          item.storeId == null ||
          item.storeId == scope.storeId;
    }
    return item.userId == null &&
        scope.storeId != null &&
        item.storeId == scope.storeId;
  }

  Future<void> loadUserNotifications(
    String userId, {
    String targetRole = 'client',
  }) {
    final oldScope = _scope;
    return _load((
      userId: userId,
      role: targetRole,
      storeId: targetRole == 'merchant' && oldScope?.userId == userId
          ? oldScope?.storeId
          : null,
    ));
  }

  Future<void> loadStoreNotifications(String storeId) async {
    final userId = _supabase.auth.currentUser?.id;
    if (userId == null) return;
    await _load((userId: userId, role: 'merchant', storeId: storeId));
  }

  Future<void> _load(_NotificationScope scope) async {
    if (_disposed || _supabase.auth.currentUser?.id != scope.userId) return;
    final request = ++_request;
    _isLoading = true;
    _error = null;
    _liveChanges.clear();

    if (_scope != scope || _notificationsChannel == null) {
      _notifications = [];
      _scope = scope;
      _subscribe(scope);
    }
    notifyListeners();

    try {
      final query = _supabase.from('notifications').select();
      final storeId = scope.storeId;
      final receiverId = scope.userId;
      final scopedQuery = storeId == null
          ? query.eq('user_id', receiverId)
          : query.or(
              'user_id.eq.$receiverId,and(store_id.eq.$storeId,user_id.is.null)',
            );
      final rows = await scopedQuery.order('created_at', ascending: false);
      if (request != _request || _disposed) return;

      final items = <String, NotificationModel>{};
      for (final row in rows) {
        final item = NotificationModel.fromMap(row);
        if (_matchesScope(item, scope)) items[item.id] = item;
      }
      for (final entry in _liveChanges.entries) {
        final item = entry.value;
        if (item == null) {
          items.remove(entry.key);
        } else {
          items[entry.key] = item;
        }
      }
      _notifications = items.values.toList()
        ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    } catch (error, stackTrace) {
      if (request != _request || _disposed) return;
      AppLogger.error('تعذر تحميل الإشعارات', error, stackTrace);
      _error = 'تعذر تحميل الإشعارات. حاول مرة أخرى.';
    } finally {
      if (request == _request && !_disposed) {
        _liveChanges.clear();
        _isLoading = false;
        notifyListeners();
      }
    }
  }

  void _subscribe(_NotificationScope scope) {
    _removeChannel();
    final generation = _subscription;
    void receive(PostgresChangePayload payload) {
      if (_disposed || generation != _subscription || _scope != scope) return;
      _applyChange(payload, scope);
    }

    final channel = _supabase.channel(
      [
        'notifications',
        scope.userId,
        scope.role,
        scope.storeId ?? '',
        generation,
      ].join(':'),
    );
    channel.onPostgresChanges(
      event: PostgresChangeEvent.all,
      schema: 'public',
      table: 'notifications',
      filter: PostgresChangeFilter(
        type: PostgresChangeFilterType.eq,
        column: 'user_id',
        value: scope.userId,
      ),
      callback: receive,
    );
    final storeId = scope.storeId;
    if (storeId != null) {
      channel.onPostgresChanges(
        event: PostgresChangeEvent.all,
        schema: 'public',
        table: 'notifications',
        filter: PostgresChangeFilter(
          type: PostgresChangeFilterType.eq,
          column: 'store_id',
          value: storeId,
        ),
        callback: receive,
      );
    }
    _notificationsChannel = channel;
    channel.subscribe((status, error) {
      if (status == RealtimeSubscribeStatus.subscribed &&
          generation == _subscription &&
          !_isLoading &&
          !_disposed) {
        unawaited(_load(scope));
      }
    });
  }

  void _removeChannel() {
    _subscription++;
    final channel = _notificationsChannel;
    _notificationsChannel = null;
    if (channel != null) unawaited(_supabase.removeChannel(channel));
  }

  void _applyChange(PostgresChangePayload payload, _NotificationScope scope) {
    if (payload.eventType == PostgresChangeEvent.delete) {
      final id = payload.oldRecord['id'];
      if (id is String) _removeItems({id});
      return;
    }
    if (payload.newRecord.isEmpty) return;
    try {
      final item = NotificationModel.fromMap(payload.newRecord);
      if (!_matchesScope(item, scope)) return;
      final index = _notifications.indexWhere((row) => row.id == item.id);
      if (payload.eventType == PostgresChangeEvent.insert) {
        if (index != -1) return;
        _notifications.insert(0, item);
        if (!item.isRead) {
          unawaited(
            NotificationServiceEnhanced.instance.handleRealtimeNotification(
              item,
            ),
          );
        }
      } else if (index != -1) {
        _notifications[index] = item;
      } else if (!_isLoading) {
        return;
      }
      if (_isLoading) _liveChanges[item.id] = item;
      notifyListeners();
    } catch (error, stackTrace) {
      AppLogger.error('تعذر تحديث الإشعار اللحظي', error, stackTrace);
    }
  }

  void _removeItems(Set<String> ids) {
    if (_isLoading) {
      for (final id in ids) {
        _liveChanges[id] = null;
      }
    }
    final previousLength = _notifications.length;
    _notifications.removeWhere((item) => ids.contains(item.id));
    if (_notifications.length != previousLength) notifyListeners();
  }

  Future<void> markAsRead(String notificationId) => _markRead({notificationId});

  Future<void> markAllAsRead(String userId) async {
    if (_scope?.userId != userId) return;
    await _markRead(
      _notifications
          .where((item) => !item.isRead)
          .map((item) => item.id)
          .toSet(),
    );
  }

  Future<void> markAllAsReadForStore(String storeId) async {
    if (_scope?.storeId != storeId) return;
    await markAllAsRead(_scope!.userId);
  }

  Future<void> _markRead(Set<String> ids) async {
    final scope = _scope;
    if (scope == null) return;
    final affected = _activeIds(ids, scope);
    if (affected.isEmpty) return;
    try {
      for (final batch in _batches(affected)) {
        await _supabase
            .from('notifications')
            .update({'is_read': true})
            .inFilter('id', batch);
        if (_scope != scope || _disposed) return;
        for (var index = 0; index < _notifications.length; index++) {
          final item = _notifications[index];
          if (!batch.contains(item.id)) continue;
          final updated = item.copyWith(isRead: true);
          _notifications[index] = updated;
          if (_isLoading) _liveChanges[item.id] = updated;
        }
        notifyListeners();
      }
    } catch (error, stackTrace) {
      _reportMutationError(scope, error, stackTrace);
    }
  }

  Future<void> deleteNotification(String notificationId) =>
      deleteNotifications([notificationId]);

  Future<void> deleteAllNotifications() async {
    final userId = _supabase.auth.currentUser?.id;
    if (userId != null) await deleteUserNotifications(userId);
  }

  Future<void> deleteUserNotifications(String userId) async {
    if (_scope?.userId == userId) {
      await deleteNotifications(_notifications.map((item) => item.id).toList());
    }
  }

  Future<void> deleteStoreNotifications(String storeId) async {
    if (_scope?.storeId == storeId) {
      await deleteNotifications(_notifications.map((item) => item.id).toList());
    }
  }

  Future<void> deleteNotifications(List<String> notificationIds) async {
    final scope = _scope;
    if (scope == null) return;
    final affected = _activeIds(notificationIds.toSet(), scope);
    if (affected.isEmpty) return;
    try {
      for (final batch in _batches(affected)) {
        await _supabase.from('notifications').delete().inFilter('id', batch);
        if (_scope != scope || _disposed) return;
        _removeItems(batch.toSet());
      }
    } catch (error, stackTrace) {
      _reportMutationError(scope, error, stackTrace);
    }
  }

  List<String> _activeIds(Set<String> ids, _NotificationScope scope) {
    return [
      for (final item in _notifications)
        if (ids.contains(item.id) && _matchesScope(item, scope)) item.id,
    ];
  }

  Iterable<List<String>> _batches(List<String> ids) sync* {
    const size = 50;
    for (var start = 0; start < ids.length; start += size) {
      final end = start + size;
      yield ids.sublist(start, end < ids.length ? end : ids.length);
    }
  }

  void _reportMutationError(
    _NotificationScope scope,
    Object error,
    StackTrace stackTrace,
  ) {
    if (_scope != scope || _disposed) return;
    AppLogger.error('تعذر تحديث حالة الإشعارات', error, stackTrace);
    _error = 'تعذر تحديث الإشعارات. حاول مرة أخرى.';
    notifyListeners();
  }

  void clearData() {
    _request++;
    _scope = null;
    _notifications = [];
    _liveChanges.clear();
    _isLoading = false;
    _error = null;
    _removeChannel();
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_authSubscription.cancel());
    clearData();
    super.dispose();
  }
}
