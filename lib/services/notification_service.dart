import 'dart:async';
import 'dart:convert';
// Removed dart:io for Web compatibility
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:ell_tall_market/models/notification_model.dart';
import 'package:provider/provider.dart';
import '../models/notification_delivery.dart';
import '../providers/supabase_provider.dart';
import 'package:uuid/uuid.dart';
import '../core/logger.dart';
import '../utils/navigation_service.dart';
import '../utils/app_routes.dart';

/// Enhanced NotificationService with comprehensive smart features
class NotificationServiceEnhanced {
  static const String _logTag = '🔔 NotificationService';

  // ===== Singleton Pattern =====
  static NotificationServiceEnhanced? _instance;
  static NotificationServiceEnhanced get instance =>
      _instance ??= NotificationServiceEnhanced._internal();

  NotificationServiceEnhanced._internal();

  // ===== Core Dependencies =====
  FirebaseMessaging get _firebaseMessaging => FirebaseMessaging.instance;
  final FlutterLocalNotificationsPlugin _localNotifications =
      FlutterLocalNotificationsPlugin();
  final SupabaseClient _supabase = Supabase.instance.client;

  // ===== State Management =====
  Future<bool>? _initialization;
  StreamSubscription<AuthState>? _authSubscription;
  StreamSubscription<String>? _tokenSubscription;
  StreamSubscription<RemoteMessage>? _foregroundSubscription;
  StreamSubscription<RemoteMessage>? _openedSubscription;
  String? _preferenceUserId;
  bool _navigationReady = false;
  Map<String, dynamic>? _pendingAction;
  String? _fcmToken;
  Map<String, dynamic> _userPreferences = {};
  final List<String> _subscribedTopics = [];

  /// Track roles that have been registered for this device
  final Map<String, String?> _activeRoles = {};
  String? _tokenOwnerId;
  Future<void> _tokenRegistrations = Future.value();
  static const _deviceOwnerKey = 'notification_device_owner';

  /// Expose FCM token availability
  String? get fcmToken => _fcmToken;

  /// حماية من تكرار الإشعارات - تتبع الإشعارات المعروضة مؤخراً
  final _presentationHistory = NotificationPresentationHistory();
  final _systemTapHistory = NotificationPresentationHistory();

  // ===== Initialization =====

  bool get _supportsLocalNotifications =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  Future<bool> initialize() => _initialization ??= _initialize();

  Future<bool> _initialize() async {
    try {
      _authSubscription = _supabase.auth.onAuthStateChange.listen((state) {
        final userId = state.session?.user.id;
        if (userId != _preferenceUserId) {
          _presentationHistory.clear();
          _systemTapHistory.clear();
          unawaited(_loadUserPreferences());
        }
      });
      await _loadUserPreferences();

      if (_supportsLocalNotifications) {
        await _initializeLocalNotifications();
      }
      if (_supportsLocalNotifications || kIsWeb) {
        try {
          await _initializeFirebaseMessaging();
          await _setupNotificationHandlers();
        } catch (error, stackTrace) {
          AppLogger.error('تعذر تشغيل إشعارات Firebase', error, stackTrace);
        }
      }
      await _initializeAnalytics();
      return true;
    } catch (error, stackTrace) {
      AppLogger.error('تعذر تهيئة الإشعارات', error, stackTrace);
      return false;
    }
  }

  Future<void> _initializeFirebaseMessaging() async {
    _tokenSubscription = _firebaseMessaging.onTokenRefresh.listen(_onTokenRefresh);
    final settings = await _firebaseMessaging.requestPermission(
      alert: true,
      badge: true,
      sound: true,
    );
    if (settings.authorizationStatus == AuthorizationStatus.authorized ||
        settings.authorizationStatus == AuthorizationStatus.provisional) {
      _fcmToken = await _getFcmToken();
    }
  }

  Future<void> _initializeLocalNotifications() async {
    const initSettings = InitializationSettings(
      android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      iOS: DarwinInitializationSettings(
        requestAlertPermission: false,
        requestBadgePermission: false,
        requestSoundPermission: false,
      ),
    );
    await _localNotifications.initialize(
      settings: initSettings,
      onDidReceiveNotificationResponse: _onLocalNotificationTapped,
    );

    final android = _localNotifications
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    if (android != null) {
      await android.createNotificationChannel(
        const AndroidNotificationChannel(
          NotificationDelivery.androidChannelId,
          'سوق التل',
          description: 'إشعارات سوق التل',
          importance: Importance.high,
        ),
      );
    }

    if (defaultTargetPlatform == TargetPlatform.iOS) {
      await _firebaseMessaging.setForegroundNotificationPresentationOptions(
        alert: false,
        badge: false,
        sound: false,
      );
    }

    final launch = await _localNotifications.getNotificationAppLaunchDetails();
    if (launch?.didNotificationLaunchApp == true) {
      final response = launch?.notificationResponse;
      if (response != null) _onLocalNotificationTapped(response);
    }
  }

  Future<void> _setupNotificationHandlers() async {
    _foregroundSubscription = FirebaseMessaging.onMessage.listen(
      (message) => unawaited(_handleForegroundMessage(message)),
    );
    _openedSubscription = FirebaseMessaging.onMessageOpenedApp.listen(_handleRemoteTap);

    final initialMessage = await _firebaseMessaging.getInitialMessage();
    if (initialMessage != null) _handleRemoteTap(initialMessage);
  }

  // ===== Smart Notification Management =====

  /// Send smart notification with AI-powered personalization
  Future<bool> sendSmartNotification({
    required String clientId,
    required String title,
    required String message,
    NotificationType type = NotificationType.system,
    Map<String, dynamic>? data,
    String? imageUrl,
    String? actionUrl,
    NotificationPriority priority = NotificationPriority.normal,
    DateTime? scheduledTime,
    List<String>? tags,
    String? campaignId,
    String? targetRole,
    String? sourceLabel,
  }) async {
    try {
      AppLogger.info('Sending smart notification to client: $clientId');

      // Personalize notification content
      final personalizedContent = await _personalizeNotification(
        clientId: clientId,
        title: title,
        message: message,
        type: type,
      );

      final finalMessage = _appendSourceLabel(
        personalizedContent['message'] ?? message,
        sourceLabel,
      );

      // Check delivery preferences
      final canDeliver = await _checkDeliveryPreferences(clientId, type);
      if (!canDeliver) {
        AppLogger.warning('⚠️ Notification blocked by user preferences');
        return false;
      }

      // Create notification record
      final notification = NotificationModel(
        id: _generateNotificationId(),
        userId: clientId,
        title: personalizedContent['title'] ?? title,
        body: finalMessage,
        type: type,
        isRead: false,
        createdAt: DateTime.now(),
      );

      // Merge targetRole into data if provided
      final finalData = Map<String, dynamic>.from(data ?? {});
      if (targetRole != null) {
        finalData['target_role'] = targetRole;
      }
      if (sourceLabel != null && sourceLabel.trim().isNotEmpty) {
        finalData['source_label'] = sourceLabel.trim();
      }

      // Save to database → DB trigger sends FCM push automatically
      // NO local notification here! The target device receives via FCM.
      await _saveNotificationToDatabase(
        notification,
        finalData,
        imageUrl,
        actionUrl,
        priority,
        tags,
        campaignId,
        targetRole: targetRole,
      );

      // Schedule if needed (future implementation)
      if (scheduledTime != null && scheduledTime.isAfter(DateTime.now())) {
        await _scheduleNotification(notification, scheduledTime, finalData);
      }

      // Track analytics (fail silently if RLS blocks it)
      try {
        await _trackNotificationSent(notification, campaignId);
      } catch (e) {
        AppLogger.warning('⚠️ Analytics tracking failed (RLS policy): $e');
        // Don't fail the entire notification flow
      }

      return true;
    } catch (e) {
      AppLogger.error('❌ Failed to send smart notification', e);
      return false;
    }
  }

  /// Send bulk notifications with intelligent batching
  Future<Map<String, dynamic>> sendBulkNotifications({
    required List<String> clientIds,
    required String title,
    required String message,
    NotificationType type = NotificationType.system,
    Map<String, dynamic>? data,
    String? imageUrl,
    String? actionUrl,
    String? campaignId,
    String? targetRole,
    int batchSize = 100,
  }) async {
    final results = <String, dynamic>{
      'total': clientIds.length,
      'sent': 0,
      'failed': 0,
      'errors': <String>[],
    };

    try {
      AppLogger.info(
        'Sending bulk notifications to ${clientIds.length} clients',
      );

      // Process in batches
      for (int i = 0; i < clientIds.length; i += batchSize) {
        final batch = clientIds.skip(i).take(batchSize).toList();

        final batchResults = await Future.wait(
          batch.map(
            (clientId) => sendSmartNotification(
              clientId: clientId,
              title: title,
              message: message,
              type: type,
              data: data,
              imageUrl: imageUrl,
              actionUrl: actionUrl,
              campaignId: campaignId,
              targetRole: targetRole,
            ),
          ),
        );

        // Update results
        for (int j = 0; j < batchResults.length; j++) {
          if (batchResults[j]) {
            results['sent']++;
          } else {
            results['failed']++;
            results['errors'].add('Failed to send to client: ${batch[j]}');
          }
        }

        // Prevent rate limiting
        if (i + batchSize < clientIds.length) {
          await Future.delayed(const Duration(milliseconds: 100));
        }
      }

      AppLogger.info(
        '✅ Bulk notifications completed: ${results['sent']} sent, ${results['failed']} failed',
      );
    } catch (e) {
      AppLogger.error('❌ Bulk notification error', e);
      results['errors'].add('Bulk operation failed: $e');
    }

    return results;
  }

  /// Send notification campaign with A/B testing
  Future<String> createNotificationCampaign({
    required String name,
    required List<String> targetClientIds,
    required String title,
    required String message,
    NotificationType type = NotificationType.promotion,
    Map<String, dynamic>? data,
    String? imageUrl,
    String? actionUrl,
    DateTime? scheduledTime,
    Map<String, dynamic>? abTestVariants,
    List<String>? segmentationRules,
  }) async {
    try {
      final campaignId = _generateCampaignId();

      AppLogger.info('Creating notification campaign: $name ($campaignId)');

      // Create campaign record
      await _supabase.from('notification_campaigns').insert({
        'id': campaignId,
        'name': name,
        'type': type.value,
        'title': title,
        'message': message,
        'target_count': targetClientIds.length,
        'scheduled_time': scheduledTime?.toIso8601String(),
        'status': 'created',
        'created_at': DateTime.now().toIso8601String(),
        'data': data != null ? jsonEncode(data) : null,
        'image_url': imageUrl,
        'action_url': actionUrl,
        'ab_test_variants': abTestVariants != null
            ? jsonEncode(abTestVariants)
            : null,
        'segmentation_rules': segmentationRules != null
            ? jsonEncode(segmentationRules)
            : null,
      });

      // Process A/B testing if enabled
      final clientGroups = abTestVariants != null
          ? _splitClientsForABTesting(targetClientIds, abTestVariants)
          : {'default': targetClientIds};

      // Schedule campaign execution
      if (scheduledTime != null && scheduledTime.isAfter(DateTime.now())) {
        await _scheduleCampaign(campaignId, clientGroups, scheduledTime);
      } else {
        await _executeCampaign(campaignId, clientGroups);
      }

      return campaignId;
    } catch (e) {
      AppLogger.error('❌ Failed to create campaign', e);
      rethrow;
    }
  }

  // ===== Smart Features & AI =====

  /// Personalize notification content using AI analysis
  Future<Map<String, String>> _personalizeNotification({
    required String clientId,
    required String title,
    required String message,
    required NotificationType type,
  }) async {
    try {
      // Get user behavior data
      final userData = await _getUserBehaviorData(clientId);
      if (userData.isEmpty) return {'title': title, 'message': message};

      // Apply personalization rules
      String personalizedTitle = title;
      String personalizedMessage = message;

      // Personalize based on user preferences and behavior
      if (userData['preferred_language'] == 'en') {
        // Could add English translations here
      }

      // Add user-specific content
      if (userData['name'] != null && userData['name'].isNotEmpty) {
        if (type == NotificationType.promotion) {
          personalizedTitle = 'مرحباً ${userData['name']}، $title';
        }
      }

      // Time-based personalization
      final hour = DateTime.now().hour;
      if (type == NotificationType.promotion) {
        if (hour < 12) {
          personalizedMessage = 'صباح الخير! $message';
        } else if (hour < 18) {
          personalizedMessage = 'مساء الخير! $message';
        } else {
          personalizedMessage = 'مساء النور! $message';
        }
      }

      // Behavior-based personalization
      final lastOrderDays = userData['days_since_last_order'] as int? ?? 30;
      if (type == NotificationType.promotion && lastOrderDays > 7) {
        personalizedMessage += ' عرض خاص للعملاء المميزين!';
      }

      return {'title': personalizedTitle, 'message': personalizedMessage};
    } catch (e) {
      AppLogger.warning('⚠️ Personalization failed', e);
      return {'title': title, 'message': message};
    }
  }

  /// Get smart notification recommendations
  Future<List<Map<String, dynamic>>> getSmartRecommendations(
    String clientId,
  ) async {
    try {
      AppLogger.info('Getting smart recommendations for client: $clientId');

      final recommendations = <Map<String, dynamic>>[];

      // Get user behavior analysis
      final behaviorData = await _analyzeUserBehavior(clientId);

      // Recommend based on order history
      if (behaviorData['days_since_last_order'] > 14) {
        recommendations.add({
          'type': 'comeback',
          'title': 'نشتاق لك! 💙',
          'message': 'عروض خاصة في انتظارك، اكتشفها الآن',
          'priority': 'high',
          'suggested_time': _getBestDeliveryTime(clientId),
        });
      }

      // Recommend based on browsing behavior
      if (behaviorData['favorite_category'] != null) {
        recommendations.add({
          'type': 'category_update',
          'title': 'منتجات جديدة في ${behaviorData['favorite_category']}',
          'message': 'اكتشف أحدث المنتجات في قسمك المفضل',
          'priority': 'medium',
          'category': behaviorData['favorite_category'],
        });
      }

      // Recommend based on cart abandonment
      final abandonedCart = await _checkAbandonedCart(clientId);
      if (abandonedCart['has_items'] == true) {
        recommendations.add({
          'type': 'cart_reminder',
          'title': 'لا تنسى مشترياتك! 🛒',
          'message': '${abandonedCart['items_count']} منتج في انتظارك',
          'priority': 'high',
          'action_url': '/cart',
        });
      }

      // Weather-based recommendations
      final weatherRecommendation = await _getWeatherBasedRecommendation(
        clientId,
      );
      if (weatherRecommendation != null) {
        recommendations.add(weatherRecommendation);
      }

      // Special occasions recommendations
      final occasionRecommendation = await _getOccasionBasedRecommendation(
        clientId,
      );
      if (occasionRecommendation != null) {
        recommendations.add(occasionRecommendation);
      }

      return recommendations;
    } catch (e) {
      AppLogger.error('❌ Failed to get recommendations', e);
      return [];
    }
  }

  /// Analyze notification performance and user engagement
  Future<Map<String, dynamic>> analyzeNotificationPerformance({
    String? campaignId,
    DateTime? startDate,
    DateTime? endDate,
    NotificationType? type,
  }) async {
    try {
      AppLogger.info('Analyzing notification performance...');

      var query = _supabase
          .from('notification_analytics')
          .select(type == null ? '*' : '*, notifications!inner(type)');

      if (campaignId != null) {
        query = query.eq('campaign_id', campaignId);
      }

      if (startDate != null) {
        query = query.gte('created_at', startDate.toIso8601String());
      }

      if (endDate != null) {
        query = query.lte('created_at', endDate.toIso8601String());
      }

      if (type != null) {
        query = query.eq('notifications.type', type.value);
      }

      final analyticsData = await query;
      final analytics = analyticsData as List;

      // Calculate metrics
      final totalSent = analytics.length;
      final totalOpened = analytics.where((a) => a['opened'] == true).length;
      final totalClicked = analytics.where((a) => a['clicked'] == true).length;

      final openRate = totalSent > 0 ? (totalOpened / totalSent * 100) : 0.0;
      final clickRate = totalSent > 0 ? (totalClicked / totalSent * 100) : 0.0;
      final ctr = totalOpened > 0 ? (totalClicked / totalOpened * 100) : 0.0;

      // Engagement analysis by time
      final hourlyEngagement = <int, int>{};
      for (final item in analytics) {
        if (item['opened'] == true && item['opened_at'] != null) {
          final hour = DateTime.parse(item['opened_at']).hour;
          hourlyEngagement[hour] = (hourlyEngagement[hour] ?? 0) + 1;
        }
      }

      // Device analysis
      final deviceStats = <String, int>{};
      for (final item in analytics) {
        final device = item['device_type'] ?? 'unknown';
        deviceStats[device] = (deviceStats[device] ?? 0) + 1;
      }

      return {
        'summary': {
          'total_sent': totalSent,
          'total_opened': totalOpened,
          'total_clicked': totalClicked,
          'open_rate': double.parse(openRate.toStringAsFixed(2)),
          'click_rate': double.parse(clickRate.toStringAsFixed(2)),
          'click_through_rate': double.parse(ctr.toStringAsFixed(2)),
        },
        'engagement': {
          'hourly_distribution': hourlyEngagement,
          'best_hour': hourlyEngagement.entries
              .reduce((a, b) => a.value > b.value ? a : b)
              .key,
        },
        'devices': deviceStats,
        'trends': await _calculateEngagementTrends(analytics),
      };
    } catch (e) {
      AppLogger.error('❌ Failed to analyze performance', e);
      return {};
    }
  }

  // ===== Advanced Notification Features =====

  /// Send location-based notification
  Future<bool> sendLocationBasedNotification({
    required double latitude,
    required double longitude,
    required double radiusKm,
    required String title,
    required String message,
    NotificationType type = NotificationType.promotion,
    Map<String, dynamic>? data,
  }) async {
    try {
      AppLogger.info('Sending location-based notification...');

      // Get clients in the specified location
      final nearbyClients = await _getClientsInRadius(
        latitude,
        longitude,
        radiusKm,
      );

      if (nearbyClients.isEmpty) {
        AppLogger.info('No clients found in specified location');
        return false;
      }

      // Send to all nearby clients
      final results = await sendBulkNotifications(
        clientIds: nearbyClients,
        title: title,
        message: message,
        type: type,
        data: data,
        campaignId: _generateCampaignId(),
      );

      AppLogger.info(
        'Location-based notification sent to ${results['sent']} clients',
      );

      return results['sent'] > 0;
    } catch (e) {
      AppLogger.error('❌ Failed to send location-based notification', e);
      return false;
    }
  }

  /// Send interactive notification with action buttons
  Future<bool> sendInteractiveNotification({
    required String clientId,
    required String title,
    required String message,
    required List<NotificationAction> actions,
    NotificationType type = NotificationType.system,
    Map<String, dynamic>? data,
    String? imageUrl,
    String? sourceLabel,
  }) async {
    try {
      AppLogger.info('Sending interactive notification...');

      final messageWithSource = _appendSourceLabel(message, sourceLabel);
      final finalData = Map<String, dynamic>.from(data ?? {});
      if (sourceLabel != null && sourceLabel.trim().isNotEmpty) {
        finalData['source_label'] = sourceLabel.trim();
      }

      // Create notification with actions
      final notification = NotificationModel(
        id: _generateNotificationId(),
        userId: clientId,
        title: title,
        body: messageWithSource,
        type: type,
        isRead: false,
        createdAt: DateTime.now(),
      );

      // Save to database with actions
      await _supabase.from('notifications').insert({
        'id': notification.id,
        'user_id': notification.userId,
        'title': notification.title,
        'body': notification.body,
        'type': notification.type?.value,
        'is_read': notification.isRead,
        'created_at': notification.createdAt.toIso8601String(),
        'data': finalData,
      });

      // Send push notification with actions
      await _sendInteractivePushNotification(
        clientId: clientId,
        title: title,
        message: messageWithSource,
        actions: actions,
        data: finalData,
        imageUrl: imageUrl,
      );

      return true;
    } catch (e) {
      AppLogger.error('❌ Failed to send interactive notification', e);
      return false;
    }
  }

  /// Send rich media notification
  Future<bool> sendRichMediaNotification({
    required String clientId,
    required String title,
    required String message,
    String? imageUrl,
    String? videoUrl,
    String? audioUrl,
    NotificationType type = NotificationType.promotion,
    Map<String, dynamic>? data,
    String? actionUrl,
    String? sourceLabel,
  }) async {
    try {
      AppLogger.info('Sending rich media notification...');

      final messageWithSource = _appendSourceLabel(message, sourceLabel);
      final finalData = Map<String, dynamic>.from(data ?? {});
      if (sourceLabel != null && sourceLabel.trim().isNotEmpty) {
        finalData['source_label'] = sourceLabel.trim();
      }

      // Create rich notification
      final notification = NotificationModel(
        id: _generateNotificationId(),
        userId: clientId,
        title: title,
        body: messageWithSource,
        type: type,
        isRead: false,
        createdAt: DateTime.now(),
      );

      // Save with media attachments
      // Note: image_url, video_url, audio_url, action_url not in current schema
      await _supabase.from('notifications').insert({
        'id': notification.id,
        'user_id': notification.userId,
        'title': notification.title,
        'body': notification.body,
        'type': notification.type?.value,
        'is_read': notification.isRead,
        'created_at': notification.createdAt.toIso8601String(),
        'data': finalData,
      });

      // Send with media attachments
      await _sendRichMediaPushNotification(
        clientId: clientId,
        title: title,
        message: messageWithSource,
        imageUrl: imageUrl,
        videoUrl: videoUrl,
        audioUrl: audioUrl,
        data: finalData,
        actionUrl: actionUrl,
      );

      return true;
    } catch (e) {
      AppLogger.error('❌ Failed to send rich media notification', e);
      return false;
    }
  }

  // ===== User Preferences & Settings =====

  /// Update user notification preferences
  Future<bool> updateUserPreferences(
    String clientId,
    Map<String, dynamic> preferences,
  ) async {
    if (_supabase.auth.currentUser?.id != clientId) return false;
    try {
      final merged = _mergePreferences(
        _preferenceUserId == clientId ? _userPreferences : await getUserPreferences(clientId),
        preferences,
      );
      if (_supabase.auth.currentUser?.id != clientId) return false;
      await _supabase.from('client_notification_preferences').upsert({
        'client_id': clientId,
        'enabled': merged['enabled'],
        'types': merged['types'],
        'channels': merged['channels'],
        'quiet_hours': merged['quiet_hours'],
        'frequency_limits': merged['frequency_limits'],
        'promotion_opted_in_at': merged['promotion_opted_in_at'],
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      });
      if (_supabase.auth.currentUser?.id == clientId) {
        _userPreferences = merged;
        _preferenceUserId = clientId;
      }
      return true;
    } catch (error) {
      AppLogger.warning('تعذر حفظ تفضيلات الإشعارات', error);
      return false;
    }
  }

  Future<Map<String, dynamic>> getUserPreferences(String clientId) async {
    if (_supabase.auth.currentUser?.id != clientId) return _getDefaultPreferences();
    try {
      final row = await _supabase
          .from('client_notification_preferences')
          .select('enabled,types,channels,quiet_hours,frequency_limits,promotion_opted_in_at')
          .eq('client_id', clientId)
          .maybeSingle();
      return _mergePreferences(_getDefaultPreferences(), row ?? {});
    } catch (error) {
      AppLogger.warning('تعذر تحميل تفضيلات الإشعارات', error);
      return _getDefaultPreferences();
    }
  }

  Map<String, dynamic> _mergePreferences(
    Map<String, dynamic> previous,
    Map<String, dynamic> changes,
  ) {
    final defaults = _getDefaultPreferences();
    return {
      'enabled': changes['enabled'] ?? previous['enabled'] ?? true,
      'promotion_opted_in_at': changes.containsKey('promotion_opted_in_at')
          ? changes['promotion_opted_in_at']
          : previous['promotion_opted_in_at'],
      for (final key in ['types', 'channels', 'quiet_hours', 'frequency_limits'])
        key: {
          ...(defaults[key] as Map),
          if (previous[key] is Map) ...(previous[key] as Map),
          if (changes[key] is Map) ...(changes[key] as Map),
        },
    };
  }

  /// Subscribe to notification topic
  Future<bool> subscribeToTopic(String topic) async {
    try {
      await _firebaseMessaging.subscribeToTopic(topic);
      _subscribedTopics.add(topic);
      AppLogger.info('✅ Subscribed to topic: $topic');
      return true;
    } catch (e) {
      AppLogger.error('$_logTag ❌ Failed to subscribe to topic $topic', e);
      return false;
    }
  }

  /// Unsubscribe from notification topic
  Future<bool> unsubscribeFromTopic(String topic) async {
    try {
      await _firebaseMessaging.unsubscribeFromTopic(topic);
      _subscribedTopics.remove(topic);
      AppLogger.info('$_logTag ✅ Unsubscribed from topic: $topic');
      return true;
    } catch (e) {
      AppLogger.error('$_logTag ❌ Failed to unsubscribe from topic $topic', e);
      return false;
    }
  }

  void Function(NotificationModel)? _onNewNotificationCallback;

  void onNewNotification(void Function(NotificationModel) callback) {
    _onNewNotificationCallback = callback;
  }

  Future<void> handleRealtimeNotification(NotificationModel notification) async {
    _onNewNotificationCallback?.call(notification);
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    await _presentNotification(
      id: notification.id,
      title: notification.title,
      body: notification.body,
      data: notification.actionData,
    );
  }

  // ===== Analytics & Tracking =====

  /// Track notification interaction
  Future<void> trackNotificationInteraction({
    required String notificationId,
    required String action, // 'opened', 'clicked', 'dismissed'
    Map<String, dynamic>? additionalData,
  }) async {
    try {
      // Validate UUID format (notification_analytics.notification_id expects UUID)
      // FCM message IDs like "0:1770409046999692%d1912ae5d1912ae5" are not valid UUIDs
      final uuidRegex = RegExp(
        r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
        caseSensitive: false,
      );

      if (!uuidRegex.hasMatch(notificationId)) {
        // Skip analytics for non-UUID notification IDs (FCM message IDs)
        AppLogger.info(
          '⏭️ Skipped analytics for non-UUID notification: $notificationId',
        );
        return;
      }

      await _supabase.from('notification_analytics').insert({
        'notification_id': notificationId,
        'action': action,
        'timestamp': DateTime.now().toIso8601String(),
        'additional_data': additionalData != null
            ? jsonEncode(additionalData)
            : null,
      });

      AppLogger.info('📊 Tracked interaction: $action for $notificationId');
    } catch (e) {
      AppLogger.warning('⚠️ Failed to track interaction', e);
    }
  }

  /// Get notification statistics for admin dashboard
  Future<Map<String, dynamic>> getNotificationStatistics({
    DateTime? startDate,
    DateTime? endDate,
  }) async {
    try {
      final start =
          startDate ?? DateTime.now().subtract(const Duration(days: 30));
      final end = endDate ?? DateTime.now();

      AppLogger.info('Getting notification statistics...');

      // Get basic stats
      final totalSentData = await _supabase
          .from('notifications')
          .select('id')
          .gte('created_at', start.toIso8601String())
          .lte('created_at', end.toIso8601String());

      final totalReadData = await _supabase
          .from('notifications')
          .select('id')
          .gte('created_at', start.toIso8601String())
          .lte('created_at', end.toIso8601String())
          .eq('is_read', true);

      final totalSent = (totalSentData as List).length;
      final totalRead = (totalReadData as List).length;

      // Get type distribution
      final typeStatsData = await _supabase
          .from('notifications')
          .select('type')
          .gte('created_at', start.toIso8601String())
          .lte('created_at', end.toIso8601String());

      final typeStats = typeStatsData as List;
      final typeDistribution = <String, int>{};
      for (final item in typeStats) {
        final type = item['type'] as String;
        typeDistribution[type] = (typeDistribution[type] ?? 0) + 1;
      }

      // Calculate engagement metrics
      final readRate = totalSent > 0 ? (totalRead / totalSent * 100) : 0.0;

      return {
        'period': {
          'start': start.toIso8601String(),
          'end': end.toIso8601String(),
        },
        'totals': {
          'sent': totalSent,
          'read': totalRead,
          'unread': totalSent - totalRead,
        },
        'rates': {'read_rate': double.parse(readRate.toStringAsFixed(2))},
        'type_distribution': typeDistribution,
        'daily_breakdown': await _getDailyNotificationBreakdown(start, end),
      };
    } catch (e) {
      AppLogger.error('❌ Failed to get statistics', e);
      return {};
    }
  }

  // ===== Helper Methods =====

  /// Generate unique notification ID
  String _generateNotificationId() {
    return const Uuid().v4();
  }

  /// Generate unique campaign ID
  String _generateCampaignId() {
    return 'camp_${DateTime.now().millisecondsSinceEpoch}_${Random().nextInt(9999)}';
  }

  /// Get default notification preferences
  Map<String, dynamic> _getDefaultPreferences() {
    return {
      'enabled': true,
      'types': {'order': true, 'promotion': false, 'system': true, 'order_level': 'all'},
      'channels': {'push': true, 'local': true, 'in_app': true},
      'quiet_hours': {'enabled': false, 'start': '22:00', 'end': '08:00'},
      'frequency_limits': {'daily_max': 10, 'weekly_max': 50},
    };
  }

  Future<void> _saveDeviceToken(
    String token, {
    required String userId,
    required String role,
    String? storeId,
  }) async {
    if (_supabase.auth.currentUser?.id != userId) return;
    await _supabase.from('device_tokens').upsert({
      'client_id': userId,
      'token': token,
      'platform': kIsWeb ? 'web' : 'mobile',
      'role': role,
      'store_id': storeId,
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    }, onConflict: 'client_id,token,role');
  }

  Future<String?> _getFcmToken() async {
    if (!kIsWeb && !_supportsLocalNotifications) return null;
    try {
      if (kIsWeb) {
        final key = dotenv.env['FCM_VAPID_KEY']?.trim();
        return await _firebaseMessaging.getToken(
          vapidKey: key == null || key.isEmpty ? null : key,
        );
      }
      return await _firebaseMessaging.getToken();
    } catch (error) {
      AppLogger.warning('تعذر الحصول على معرّف جهاز الإشعارات', error);
      return null;
    }
  }

  Future<void> saveTokenForCurrentUser({String role = 'client'}) =>
      _registerToken(role);

  Future<void> saveDeviceTokenForStore(String storeId) =>
      _registerToken('merchant', storeId: storeId);

  Future<void> saveDeviceTokenForRole(String role) => _registerToken(role);

  Future<void> _registerToken(String role, {String? storeId}) {
    final userId = _supabase.auth.currentUser?.id;
    if (userId == null || (!kIsWeb && !_supportsLocalNotifications)) {
      return Future.value();
    }
    _tokenRegistrations = _tokenRegistrations.then(
      (_) => _registerTokenForUser(userId, role, storeId),
    );
    return _tokenRegistrations;
  }

  Future<void> _registerTokenForUser(String userId, String role, String? storeId) async {
    if (_supabase.auth.currentUser?.id != userId) return;
    try {
      final preferences = await SharedPreferences.getInstance();
      final previousOwner = preferences.getString(_deviceOwnerKey);
      if (previousOwner != null && previousOwner != userId) {
        _activeRoles.clear();
        _tokenOwnerId = null;
        _fcmToken = null;
        await _firebaseMessaging.deleteToken();
      }
      _fcmToken ??= await _getFcmToken();
      final token = _fcmToken;
      if (token == null || _supabase.auth.currentUser?.id != userId) return;
      if (_tokenOwnerId != userId) {
        _activeRoles.clear();
        _tokenOwnerId = userId;
      }
      final scopedStoreId = storeId ?? _activeRoles[role];
      _activeRoles[role] = scopedStoreId;
      await _saveDeviceToken(
        token,
        userId: userId,
        role: role,
        storeId: scopedStoreId,
      );
      if (_supabase.auth.currentUser?.id == userId) {
        await preferences.setString(_deviceOwnerKey, userId);
      }
    } catch (error) {
      AppLogger.warning('تعذر تسجيل الجهاز لدور الإشعارات', error);
    }
  }

  Future<void> removeDeviceTokenForCurrentUser() async {
    await _tokenRegistrations;
    final userId = _supabase.auth.currentUser?.id;
    final token = _fcmToken;
    _tokenOwnerId = null;
    _fcmToken = null;
    _activeRoles.clear();
    _pendingAction = null;
    _presentationHistory.clear();
    _systemTapHistory.clear();
    if (!_supportsLocalNotifications && !kIsWeb) return;

    if (userId != null && token != null) {
      try {
        await _supabase
            .from('device_tokens')
            .delete()
            .eq('client_id', userId)
            .eq('token', token);
      } catch (error) {
        AppLogger.warning('تعذر إزالة تسجيل جهاز الإشعارات', error);
      }
    }
    try {
      await _firebaseMessaging.deleteToken();
      final preferences = await SharedPreferences.getInstance();
      await preferences.remove(_deviceOwnerKey);
      if (_supportsLocalNotifications) await _localNotifications.cancelAll();
    } catch (error) {
      AppLogger.warning('تعذر إبطال تسجيل الجهاز في Firebase', error);
    }
  }

  Future<void> unsubscribeFromAllTopics() async {
    if (!_supportsLocalNotifications) return;
    for (final topic in List<String>.of(_subscribedTopics)) {
      try {
        await _firebaseMessaging.unsubscribeFromTopic(topic);
        _subscribedTopics.remove(topic);
      } catch (error) {
        AppLogger.warning('تعذر إلغاء تسجيل موضوع الإشعارات', error);
      }
    }
  }

  Future<void> _onTokenRefresh(String token) async {
    final previous = _fcmToken;
    _fcmToken = token;
    final userId = _supabase.auth.currentUser?.id;
    if (userId == null || _tokenOwnerId != userId) return;
    try {
      for (final scope in Map<String, String?>.of(_activeRoles).entries) {
        await _saveDeviceToken(
          token,
          userId: userId,
          role: scope.key,
          storeId: scope.value,
        );
      }
      if (previous != null && previous != token && _supabase.auth.currentUser?.id == userId) {
        await _supabase
            .from('device_tokens')
            .delete()
            .eq('client_id', userId)
            .eq('token', previous);
      }
    } catch (error) {
      AppLogger.warning('تعذر تحديث معرّف جهاز الإشعارات', error);
    }
  }

  Future<void> _handleForegroundMessage(RemoteMessage message) async {
    final id = NotificationDelivery.identifier(message.data, messageId: message.messageId);
    if (id == null) return;
    final data = await _authorizedNotificationData(message.data);
    if (data == null) return;
    final notification = message.notification;
    final title = notification?.title ?? data['title'];
    final body = notification?.body ?? data['body'] ?? data['message'];
    if (body is! String || body.isEmpty) return;
    await _presentNotification(
      id: id,
      title: title is String ? title : 'سوق التل',
      body: body,
      data: data,
    );
  }

  Future<Map<String, dynamic>?> _authorizedNotificationData(
    Map<String, dynamic> data,
  ) async {
    final userId = _supabase.auth.currentUser?.id;
    if (userId == null) return null;
    final recipient = data['user_id'];
    if (recipient is String && recipient.isNotEmpty) {
      return recipient == userId ? data : null;
    }

    // Older pushes have a row id but may have no recipient in their payload.
    final rowId = NotificationDelivery.identifier(data);
    if (rowId == null) return null;
    try {
      final row = await _supabase
          .from('notifications')
          .select()
          .eq('id', rowId)
          .maybeSingle();
      if (row == null || _supabase.auth.currentUser?.id != userId) return null;
      return NotificationModel.fromMap(row).actionData;
    } catch (error) {
      AppLogger.warning('تعذر التحقق من مستلم الإشعار', error);
      return null;
    }
  }

  Future<void> _presentNotification({
    required String id,
    required String title,
    required String body,
    required Map<String, dynamic> data,
  }) async {
    final userId = _supabase.auth.currentUser?.id;
    if (userId == null || (data['user_id'] != null && data['user_id'] != userId)) {
      return;
    }
    final channel = _supportsLocalNotifications ? 'local' : 'in_app';
    if (!NotificationDelivery.allowsPresentation(
          preferences: _preferenceUserId == userId ? _userPreferences : _getDefaultPreferences(),
          data: data,
          channel: channel,
        ) ||
        !_presentationHistory.claim(id)) {
      return;
    }

    try {
      if (_supportsLocalNotifications) {
        const details = NotificationDetails(
          android: AndroidNotificationDetails(
            NotificationDelivery.androidChannelId,
            'سوق التل',
            channelDescription: 'إشعارات سوق التل',
            importance: Importance.high,
            priority: Priority.high,
            icon: '@mipmap/ic_launcher',
          ),
          iOS: DarwinNotificationDetails(
            presentAlert: true,
            presentBadge: true,
            presentSound: true,
          ),
        );
        await _localNotifications.show(
          id: NotificationDelivery.localId(id),
          title: title,
          body: body,
          notificationDetails: details,
          payload: jsonEncode(data),
        );
      } else {
        final context = NavigationService.navigatorKey.currentContext;
        if (context == null || !context.mounted) return;
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text('$title\n$body'),
            action: SnackBarAction(
              label: 'عرض',
              onPressed: () => handleNotificationAction(data),
            ),
          ),
        );
      }
    } catch (error, stackTrace) {
      AppLogger.error('تعذر عرض الإشعار', error, stackTrace);
    }
  }

  void _handleRemoteTap(RemoteMessage message) {
    _queueSystemTap(message.data, messageId: message.messageId);
  }

  void _onLocalNotificationTapped(NotificationResponse response) {
    final payload = response.payload;
    if (payload == null) return;
    try {
      final data = jsonDecode(payload);
      if (data is Map<String, dynamic>) _queueSystemTap(data);
    } on FormatException {
      AppLogger.warning('تعذر قراءة بيانات الإشعار');
    }
  }

  void _queueSystemTap(Map<String, dynamic> data, {String? messageId}) {
    final id = NotificationDelivery.identifier(data, messageId: messageId);
    if (id != null && !_systemTapHistory.claim(id)) return;
    handleNotificationAction(data);
  }

  void completeStartupNavigation() {
    _navigationReady = true;
    flushPendingNotificationAction();
  }

  void flushPendingNotificationAction() {
    final pending = _pendingAction;
    if (pending == null) return;
    _pendingAction = null;
    handleNotificationAction(pending);
  }

  void handleNotificationAction(Map<String, dynamic> data) {
    final context = NavigationService.navigatorKey.currentContext;
    final recipient = data['user_id'];
    final userId = _supabase.auth.currentUser?.id;
    if (userId != null && recipient is String && recipient != userId) return;
    if (!_navigationReady || context == null || !context.mounted) {
      _pendingAction = data;
      return;
    }
    if (userId == null) return;
    final profile = context.read<SupabaseProvider>().currentProfile;
    if (profile == null || profile.id != userId) {
      _pendingAction = data;
      return;
    }
    final role = profile.role.value;
    final targetRole = NotificationDelivery.normalizedRole(
      data['target_role'] ?? data['audience'],
    );
    if (targetRole != null && targetRole != role) return;

    final event = data['event'] ?? data['type'];
    final category = data['notification_type'] ?? data['category'];
    final orderId = data['order_id'];
    final orderGroupId = data['order_group_id'];
    final isOrder = orderId is String &&
        orderId.isNotEmpty &&
        (category == 'order' ||
            event is String && (event.startsWith('order_') ||
                event.startsWith('delivery_company_order_') ||
                event == 'new_order' ||
                event == 'available_order'));

    var route = AppRoutes.notifications;
    Object? arguments;
    switch (role) {
      case 'client':
        if (event == 'order_created' && orderGroupId is String && orderGroupId.isNotEmpty) {
          route = AppRoutes.orderTracking;
          arguments = {'orderGroupId': orderGroupId};
        } else if (isOrder) {
          route = AppRoutes.orderTracking;
          arguments = {
            'orderId': orderId,
            if (data['order_number'] case final String orderNumber)
              'orderNumber': orderNumber,
          };
        } else if (event is String && event.startsWith('order_')) {
          route = AppRoutes.orderHistory;
        } else if (event == 'promotion_published') {
          route = AppRoutes.home;
        }
      case 'merchant':
        if (isOrder || event == 'fbs_product_sold') {
          route = AppRoutes.merchantOrders;
        } else if (event is String &&
            (event.startsWith('wallet_') || event.startsWith('store_wallet_'))) {
          route = AppRoutes.merchantWallet;
        } else if (event is String &&
            (event.startsWith('product_') || event.startsWith('warehouse_stock_'))) {
          route = AppRoutes.merchantProducts;
        } else if (event is String &&
            (event.startsWith('subscription_') || event.startsWith('merchant_'))) {
          route = AppRoutes.merchantDashboard;
        }
        final storeId = data['store_id'];
        if (storeId is String && storeId.isNotEmpty) {
          arguments = {'storeId': storeId};
        }
      case 'captain':
        if (isOrder) {
          route = AppRoutes.orderDelivery;
          arguments = {'orderId': orderId};
        } else if (event == 'captain_settlement_paid') {
          route = AppRoutes.captainWallet;
        }
      case 'delivery_company_admin':
        route = AppRoutes.deliveryCompanyDashboard;
      case 'admin':
        if (isOrder) {
          route = AppRoutes.manageOrders;
        } else if (event is String &&
            (event.contains('topup') || event == 'financial_transaction')) {
          route = AppRoutes.storeWalletTopups;
        } else if (event is String && event.startsWith('product_')) {
          route = AppRoutes.manageProducts;
        } else if (event is String &&
            (event.startsWith('merchant_') || event == 'store_registration')) {
          route = AppRoutes.manageUsers;
        }
    }
    if (AppRoutes.canAccessRoute(context, route)) {
      unawaited(NavigationService.navigateTo(route, arguments: arguments));
    }
  }

  Future<void> _loadUserPreferences() async {
    final userId = _supabase.auth.currentUser?.id;
    _preferenceUserId = userId;
    _userPreferences = _getDefaultPreferences();
    if (userId == null) return;
    final preferences = await getUserPreferences(userId);
    if (_supabase.auth.currentUser?.id == userId) _userPreferences = preferences;
  }

  Future<void> _initializeAnalytics() async {
    try {
      // Setup analytics tables if needed
      // This would be handled by database migrations
      AppLogger.info('✅ Analytics system initialized');
    } catch (e) {
      AppLogger.warning('⚠️ Failed to initialize analytics', e);
    }
  }

  // ===== Additional Helper Methods =====
  // These methods would contain the actual implementation logic
  // for various features like user behavior analysis, location-based
  // targeting, A/B testing, etc.

  Future<Map<String, dynamic>> _getUserBehaviorData(String clientId) async {
    // Implementation for getting user behavior data
    return {};
  }

  Future<Map<String, dynamic>> _analyzeUserBehavior(String clientId) async {
    // Implementation for analyzing user behavior
    return {};
  }

  Future<DateTime> _getBestDeliveryTime(String clientId) async {
    // Implementation for calculating optimal delivery time
    return DateTime.now().add(const Duration(hours: 1));
  }

  Future<Map<String, dynamic>> _checkAbandonedCart(String clientId) async {
    // Implementation for checking abandoned cart
    return {'has_items': false, 'items_count': 0};
  }

  Future<Map<String, dynamic>?> _getWeatherBasedRecommendation(
    String clientId,
  ) async {
    // Implementation for weather-based recommendations
    return null;
  }

  Future<Map<String, dynamic>?> _getOccasionBasedRecommendation(
    String clientId,
  ) async {
    // Implementation for occasion-based recommendations
    return null;
  }

  Future<bool> _checkDeliveryPreferences(
    String clientId,
    NotificationType type,
  ) async {
    try {
      // Get user preferences (use cached if available for current user)
      final preferences =
          (clientId == _supabase.auth.currentUser?.id &&
              _userPreferences.isNotEmpty)
          ? _userPreferences
          : await getUserPreferences(clientId);

      // Check if notifications are enabled
      if (preferences['enabled'] != true) return false;

      // Check type-specific preferences
      final typePrefs = preferences['types'] as Map<String, dynamic>? ?? {};
      if (typePrefs[type.value] != true) return false;

      // Check quiet hours
      final quietHours =
          preferences['quiet_hours'] as Map<String, dynamic>? ?? {};
      if (quietHours['enabled'] == true) {
        final now = DateTime.now();
        final hour = now.hour;
        final startHour =
            int.tryParse(
              (quietHours['start'] as String? ?? '22:00').split(':')[0],
            ) ??
            22;
        final endHour =
            int.tryParse(
              (quietHours['end'] as String? ?? '08:00').split(':')[0],
            ) ??
            8;

        if (startHour > endHour) {
          // Overnight quiet hours (e.g., 22:00 to 08:00)
          if (hour >= startHour || hour < endHour) return false;
        } else {
          // Same day quiet hours
          if (hour >= startHour && hour < endHour) return false;
        }
      }

      return true;
    } catch (e) {
      if (kDebugMode) {
        AppLogger.warning('⚠️ Failed to check delivery preferences', e);
      }
      return true; // Default to allowing delivery
    }
  }

  Future<void> _saveNotificationToDatabase(
    NotificationModel notification,
    Map<String, dynamic>? data,
    String? imageUrl,
    String? actionUrl,
    NotificationPriority priority,
    List<String>? tags,
    String? campaignId, {
    String? targetRole,
    String? storeId,
  }) async {
    try {
      final finalData = Map<String, dynamic>.from(data ?? {});
      if (imageUrl != null) finalData['image_url'] = imageUrl;
      if (actionUrl != null) finalData['action_url'] = actionUrl;
      finalData['priority'] = priority.name;
      if (tags != null) finalData['tags'] = tags;
      if (campaignId != null) finalData['campaign_id'] = campaignId;

      final insertData = <String, dynamic>{
        'id': notification.id,
        'title': notification.title,
        'body': notification.body,
        'type': notification.type?.value,
        'data': finalData,
        'is_read': notification.isRead,
        'created_at': notification.createdAt.toIso8601String(),
        'target_role': targetRole ?? 'client',
      };

      // إشعارات المتجر تستخدم store_id بدل user_id
      if (storeId != null) {
        insertData['store_id'] = storeId;
      } else {
        insertData['user_id'] = notification.userId;
      }

      await _supabase.from('notifications').insert(insertData);
      AppLogger.info('✅ Notification saved to database: ${notification.id}');
    } catch (e) {
      AppLogger.warning('⚠️ Failed to save notification to database', e);
    }
  }

  Future<void> _scheduleNotification(
    NotificationModel notification,
    DateTime scheduledTime,
    Map<String, dynamic>? data,
  ) async {
    // Implementation for scheduling notification
  }

  Future<void> _trackNotificationSent(
    NotificationModel notification,
    String? campaignId,
  ) async {
    try {
      final authUser = _supabase.auth.currentUser;
      if (authUser == null) {
        AppLogger.warning('تخطي تحليل الإشعار لعدم وجود تسجيل دخول');
        return;
      }
      final deviceType = kIsWeb ? 'web' : 'mobile';
      // Use deviceType for analytics insert if needed
      await _supabase.from('notification_analytics').insert({
        'notification_id': notification.id,
        'user_id': notification.userId,
        'campaign_id': campaignId,
        'device_type': deviceType,
        'created_at': DateTime.now().toIso8601String(),
      });
    } on PostgrestException catch (e) {
      if (e.code == '42501') {
        // RLS policy blocks insert - this is expected if user doesn't have permission
        AppLogger.warning(
          '⚠️ RLS policy blocks notification analytics insert: ${e.message}',
        );
      } else {
        AppLogger.warning(
          '⚠️ Failed to track notification analytics: ${e.message}',
          e,
        );
      }
    } catch (e) {
      AppLogger.warning('⚠️ Failed to track notification analytics', e);
    }
  }

  Map<String, List<String>> _splitClientsForABTesting(
    List<String> clientIds,
    Map<String, dynamic> variants,
  ) {
    // Implementation for A/B testing client splitting
    return {'default': clientIds};
  }

  Future<void> _scheduleCampaign(
    String campaignId,
    Map<String, List<String>> clientGroups,
    DateTime scheduledTime,
  ) async {
    // Implementation for scheduling campaign
  }

  Future<void> _executeCampaign(
    String campaignId,
    Map<String, List<String>> clientGroups,
  ) async {
    // Implementation for executing campaign
  }

  Future<List<String>> _getClientsInRadius(
    double latitude,
    double longitude,
    double radiusKm,
  ) async {
    // Implementation for getting clients in geographic radius
    return [];
  }

  Future<void> _sendInteractivePushNotification({
    required String clientId,
    required String title,
    required String message,
    required List<NotificationAction> actions,
    Map<String, dynamic>? data,
    String? imageUrl,
  }) async {
    // Implementation for sending interactive push notifications
  }

  Future<void> _sendRichMediaPushNotification({
    required String clientId,
    required String title,
    required String message,
    String? imageUrl,
    String? videoUrl,
    String? audioUrl,
    Map<String, dynamic>? data,
    String? actionUrl,
  }) async {
    // Implementation for sending rich media push notifications
  }

  Future<Map<String, dynamic>> _calculateEngagementTrends(
    List<dynamic> analytics,
  ) async {
    // Implementation for calculating engagement trends
    return {};
  }

  Future<Map<String, int>> _getDailyNotificationBreakdown(
    DateTime start,
    DateTime end,
  ) async {
    // Implementation for getting daily notification breakdown
    return {};
  }

  String _appendSourceLabel(String message, String? sourceLabel) {
    final trimmed = sourceLabel?.trim();
    if (trimmed == null || trimmed.isEmpty) return message;
    return '$message - المصدر: $trimmed';
  }

  // ===== Merchant Notification Helpers =====

  /// إرسال إشعار للتاجر عند استلام طلب جديد
  Future<bool> notifyMerchantOfNewOrder({
    required String storeId,
    required String orderId,
    required double totalAmount,
    String? clientName,
  }) async {
    try {
      AppLogger.info('Sending new order notification to store: $storeId');

      // جلب معلومات المتجر
      final storeResponse = await _supabase
          .from('stores')
          .select('name')
          .eq('id', storeId)
          .maybeSingle();

      if (storeResponse == null) {
        AppLogger.warning('Store not found: $storeId');
        return false;
      }

      final storeName = storeResponse['name'] as String? ?? 'متجرك';
      final sourceLabel = (clientName != null && clientName.trim().isNotEmpty)
          ? 'عميل ${clientName.trim()}'
          : 'عميل';
      final bodyText = _appendSourceLabel(
        'لديك طلب جديد بقيمة ${totalAmount.toStringAsFixed(0)} ج.م',
        sourceLabel,
      );

      // إشعار المتجر: يستخدم store_id بدل user_id
      // الـ trigger بيبعت store_id للـ Edge Function
      // الـ Edge Function بيدور على device_tokens WHERE store_id = X
      await _supabase.from('notifications').insert({
        'title': '🛒 طلب جديد!',
        'body': bodyText,
        'type': NotificationType.order.value,
        'target_role': 'merchant',
        'store_id': storeId,
        'data': {
          'type': 'new_order',
          'target_role': 'merchant',
          'order_id': orderId,
          'store_id': storeId,
          'store_name': storeName,
          'total_amount': totalAmount,
          'source_label': sourceLabel,
          'action_url': '/merchant/orders/$orderId',
        },
        'created_at': DateTime.now().toIso8601String(),
      });

      AppLogger.info('✅ Notification sent to store: $storeId');
      return true;
    } catch (e) {
      AppLogger.error('❌ Failed to send store notification', e);
      return false;
    }
  }

  Future<bool> notifyMerchantOfTopupStatus({
    required String storeId,
    required String topupId,
    required double amount,
    required String status,
  }) async {
    try {
      final statusLabel = status == 'approved' ? 'مقبول' : 'مرفوض';
      final title = status == 'approved'
          ? '✅ تم قبول طلب الشحن'
          : '❌ تم رفض طلب الشحن';
      final bodyText = _appendSourceLabel(
        'طلب الشحن بقيمة ${amount.toStringAsFixed(0)} ج.م $statusLabel',
        'الإدارة',
      );

      await _supabase.from('notifications').insert({
        'title': title,
        'body': bodyText,
        'type': NotificationType.system.value,
        'target_role': 'merchant',
        'store_id': storeId,
        'data': {
          'type': 'store_wallet_topup_$status',
          'target_role': 'merchant',
          'topup_id': topupId,
          'store_id': storeId,
          'amount': amount,
          'status': status,
          'source_label': 'الإدارة',
          'action_url': '/merchant/wallet',
        },
        'created_at': DateTime.now().toIso8601String(),
      });

      AppLogger.info('✅ Topup status notification sent to store: $storeId');
      return true;
    } catch (e) {
      AppLogger.error('❌ Failed to send topup status notification', e);
      return false;
    }
  }

  Future<bool> notifyMerchantOfWalletAdjustment({
    required String storeId,
    required String storeName,
    required double amount,
    required bool isCredit,
    String? notes,
  }) async {
    try {
      final verb = isCredit ? 'إضافة' : 'خصم';
      final title = isCredit
          ? '✅ إضافة رصيد من الإدارة'
          : '➖ تم خصم رصيد من الإدارة';
      final notesText = notes != null && notes.trim().isNotEmpty
          ? ' - ملاحظة: ${notes.trim()}'
          : '';
      final bodyText = _appendSourceLabel(
        'تم $verb رصيد بقيمة ${amount.toStringAsFixed(0)} ج.م$notesText',
        'الإدارة',
      );

      await _supabase.from('notifications').insert({
        'title': title,
        'body': bodyText,
        'type': NotificationType.system.value,
        'target_role': 'merchant',
        'store_id': storeId,
        'data': {
          'type': 'store_wallet_adjustment',
          'target_role': 'merchant',
          'store_id': storeId,
          'store_name': storeName,
          'amount': amount,
          'is_credit': isCredit,
          if (notes != null && notes.trim().isNotEmpty) 'notes': notes.trim(),
          'source_label': 'الإدارة',
          'action_url': '/merchant/wallet',
        },
        'created_at': DateTime.now().toIso8601String(),
      });

      AppLogger.info(
        '✅ Wallet adjustment notification sent to store: $storeId',
      );
      return true;
    } catch (e) {
      AppLogger.error('❌ Failed to send wallet adjustment notification', e);
      return false;
    }
  }

  // ===== Admin Notification Helpers =====

  Future<List<String>> _getAdminIds() async {
    final adminsResponse = await _supabase
        .from('profiles')
        .select('id')
        .eq('role', 'admin');
    return (adminsResponse as List)
        .map((row) => row['id'] as String?)
        .whereType<String>()
        .toList();
  }

  Future<bool> _sendNotificationToAdmins({
    required String title,
    required String message,
    required NotificationType type,
    NotificationPriority priority = NotificationPriority.normal,
    Map<String, dynamic>? data,
    String? actionUrl,
    String? sourceLabel,
  }) async {
    final adminIds = await _getAdminIds();
    if (adminIds.isEmpty) {
      AppLogger.warning('⚠️ No admin users found to notify');
      return false;
    }

    bool anySent = false;
    for (final adminId in adminIds) {
      final sent = await sendSmartNotification(
        clientId: adminId,
        title: title,
        message: message,
        type: type,
        priority: priority,
        targetRole: 'admin',
        data: data,
        actionUrl: actionUrl,
        sourceLabel: sourceLabel,
      );
      if (sent) anySent = true;
    }

    AppLogger.info('✅ Admin notifications sent to ${adminIds.length} admins');
    return anySent;
  }

  /// إرسال إشعار للمديرين عند استلام طلب جديد في النظام
  Future<bool> notifyAdminOfNewOrder({
    required String orderId,
    required String storeName,
    required double totalAmount,
  }) async {
    try {
      AppLogger.info(
        'Sending new order notification to admins for order: $orderId',
      );
      return await _sendNotificationToAdmins(
        title: '📊 طلب جديد في النظام',
        message: 'طلب جديد بقيمة ${totalAmount.toStringAsFixed(0)} ج.م',
        type: NotificationType.order,
        priority: NotificationPriority.normal,
        data: {
          'type': 'new_order',
          'target_role': 'admin',
          'order_id': orderId,
          'store_name': storeName,
          'total_amount': totalAmount,
        },
        actionUrl: '/admin/orders/$orderId',
        sourceLabel: _formatStoreSourceName(storeName),
      );
    } catch (e) {
      AppLogger.error('❌ Failed to send admin notification', e);
      return false;
    }
  }

  Future<bool> notifyAdminOfTopupRequested({
    required String topupId,
    required String storeId,
    required String storeName,
    required double amount,
  }) async {
    try {
      AppLogger.info('Sending topup request notification to admins');
      return await _sendNotificationToAdmins(
        title: '💰 طلب شحن محفظة جديد',
        message: 'طلب شحن جديد بقيمة ${amount.toStringAsFixed(0)} ج.م',
        type: NotificationType.system,
        priority: NotificationPriority.high,
        data: {
          'type': 'store_wallet_topup_requested',
          'target_role': 'admin',
          'topup_id': topupId,
          'store_id': storeId,
          'store_name': storeName,
          'amount': amount,
        },
        actionUrl: '/store-wallet-topups',
        sourceLabel: _formatStoreSourceName(storeName),
      );
    } catch (e) {
      AppLogger.error('❌ Failed to send topup request notification', e);
      return false;
    }
  }

  Future<bool> notifyAdminOfTopupReviewed({
    required String topupId,
    required String storeId,
    required String storeName,
    required double amount,
    required String status,
  }) async {
    try {
      AppLogger.info('Sending topup review notification to admins');
      final statusLabel = status == 'approved' ? 'قبول' : 'رفض';
      return await _sendNotificationToAdmins(
        title: '🧾 مراجعة طلب شحن',
        message:
            'تم $statusLabel طلب الشحن بقيمة ${amount.toStringAsFixed(0)} ج.م',
        type: NotificationType.system,
        priority: NotificationPriority.normal,
        data: {
          'type': 'store_wallet_topup_reviewed',
          'target_role': 'admin',
          'topup_id': topupId,
          'store_id': storeId,
          'store_name': storeName,
          'amount': amount,
          'status': status,
        },
        actionUrl: '/store-wallet-topups',
        sourceLabel: _formatStoreSourceName(storeName),
      );
    } catch (e) {
      AppLogger.error('❌ Failed to send topup review notification', e);
      return false;
    }
  }

  Future<bool> notifyAdminOfDeliveryCompanyTopupRequested({
    required String topupId,
    required String companyId,
    required String companyName,
    required double amount,
  }) async {
    try {
      AppLogger.info('Sending delivery office topup request notification');
      return await _sendNotificationToAdmins(
        title: '💼 طلب شحن مكتب توصيل',
        message: 'طلب شحن جديد بقيمة ${amount.toStringAsFixed(0)} ج.م',
        type: NotificationType.system,
        priority: NotificationPriority.high,
        data: {
          'type': 'delivery_company_wallet_topup_requested',
          'target_role': 'admin',
          'topup_id': topupId,
          'company_id': companyId,
          'company_name': companyName,
          'amount': amount,
        },
        actionUrl: '/store-wallet-topups',
        sourceLabel: 'مكتب $companyName',
      );
    } catch (e) {
      AppLogger.error('Failed to send delivery office topup request', e);
      return false;
    }
  }

  Future<bool> notifyAdminOfDeliveryCompanyTopupReviewed({
    required String topupId,
    required String companyId,
    required String companyName,
    required double amount,
    required String status,
  }) async {
    try {
      final statusLabel = status == 'approved' ? 'مقبول' : 'مرفوض';
      AppLogger.info('Sending delivery office topup review notification');
      return await _sendNotificationToAdmins(
        title: '🧾 تحديث طلب شحن مكتب',
        message:
            'طلب الشحن بقيمة ${amount.toStringAsFixed(0)} ج.م $statusLabel',
        type: NotificationType.system,
        priority: NotificationPriority.high,
        data: {
          'type': 'delivery_company_wallet_topup_$status',
          'target_role': 'admin',
          'topup_id': topupId,
          'company_id': companyId,
          'company_name': companyName,
          'amount': amount,
          'status': status,
        },
        actionUrl: '/store-wallet-topups',
        sourceLabel: 'مكتب $companyName',
      );
    } catch (e) {
      AppLogger.error('Failed to send delivery office topup review', e);
      return false;
    }
  }

  Future<bool> notifyDeliveryOfficeOfTopupStatus({
    required String adminId,
    required String companyId,
    required String companyName,
    required String topupId,
    required double amount,
    required String status,
  }) async {
    try {
      final statusLabel = status == 'approved' ? 'مقبول' : 'مرفوض';
      final title = status == 'approved'
          ? '✅ تم قبول طلب الشحن'
          : '❌ تم رفض طلب الشحن';
      final bodyText = _appendSourceLabel(
        'طلب الشحن بقيمة ${amount.toStringAsFixed(0)} ج.م $statusLabel',
        'الإدارة',
      );

      await sendSmartNotification(
        clientId: adminId,
        title: title,
        message: bodyText,
        type: NotificationType.system,
        targetRole: 'delivery_company_admin',
        sourceLabel: 'الإدارة',
        data: {
          'type': 'delivery_company_wallet_topup_$status',
          'target_role': 'delivery_company_admin',
          'topup_id': topupId,
          'company_id': companyId,
          'company_name': companyName,
          'amount': amount,
          'status': status,
          'source_label': 'الإدارة',
          'action_url': '/delivery-company-dashboard',
        },
        actionUrl: '/delivery-company-dashboard',
      );

      return true;
    } catch (e) {
      AppLogger.error('Failed to send delivery office topup status', e);
      return false;
    }
  }

  Future<bool> notifyDeliveryOfficeOfWalletAdjustment({
    required String adminId,
    required String companyId,
    required String companyName,
    required double amount,
    required bool isCredit,
    String? notes,
  }) async {
    try {
      final verb = isCredit ? 'إضافة' : 'خصم';
      final title = isCredit
          ? '✅ إضافة رصيد للمكتب'
          : '➖ تم خصم رصيد من المكتب';
      final notesText = notes != null && notes.trim().isNotEmpty
          ? ' - ملاحظة: ${notes.trim()}'
          : '';
      final bodyText = _appendSourceLabel(
        'تم $verb رصيد بقيمة ${amount.toStringAsFixed(0)} ج.م$notesText',
        'الإدارة',
      );

      await sendSmartNotification(
        clientId: adminId,
        title: title,
        message: bodyText,
        type: NotificationType.system,
        targetRole: 'delivery_company_admin',
        sourceLabel: 'الإدارة',
        data: {
          'type': 'delivery_company_wallet_adjustment',
          'target_role': 'delivery_company_admin',
          'company_id': companyId,
          'company_name': companyName,
          'amount': amount,
          'is_credit': isCredit,
          if (notes != null && notes.trim().isNotEmpty) 'notes': notes.trim(),
          'source_label': 'الإدارة',
          'action_url': '/delivery-company-dashboard',
        },
        actionUrl: '/delivery-company-dashboard',
      );

      return true;
    } catch (e) {
      AppLogger.error('Failed to send delivery office adjustment', e);
      return false;
    }
  }

  Future<bool> notifyAdminOfStoreRegistration({
    required String storeName,
    required String ownerName,
    String? storeId,
  }) async {
    try {
      AppLogger.info('Sending store registration notification to admins');
      return await _sendNotificationToAdmins(
        title: '🏪 تسجيل متجر جديد',
        message: 'تم تسجيل متجر جديد: $storeName بواسطة $ownerName',
        type: NotificationType.system,
        priority: NotificationPriority.high,
        data: {
          'type': 'store_registration',
          'target_role': 'admin',
          'store_id': storeId,
          'store_name': storeName,
          'owner_name': ownerName,
        },
        actionUrl: '/admin/users',
        sourceLabel: _formatStoreSourceName(storeName),
      );
    } catch (e) {
      AppLogger.error('❌ Failed to send store registration notification', e);
      return false;
    }
  }

  Future<bool> notifyAdminOfTransaction({
    required String storeId,
    required String storeName,
    required String transactionId,
    required String transactionType,
    required double amount,
  }) async {
    try {
      final transactionLabel = switch (transactionType) {
        'deposit' || 'topup' => 'إيداع في المحفظة',
        'withdrawal' => 'سحب من المحفظة',
        'commission' => 'خصم عمولة',
        'settlement' => 'تسوية مالية',
        'credit' => 'إضافة رصيد',
        'debit' => 'خصم رصيد',
        _ => 'معاملة مالية',
      };
      AppLogger.info('Sending transaction notification to admins');
      return await _sendNotificationToAdmins(
        title: '💳 معاملة مالية جديدة',
        message:
            'تم تسجيل $transactionLabel بقيمة ${amount.toStringAsFixed(2)} ج.م',
        type: NotificationType.system,
        priority: NotificationPriority.normal,
        data: {
          'type': 'financial_transaction',
          'target_role': 'admin',
          'transaction_id': transactionId,
          'transaction_type': transactionType,
          'store_id': storeId,
          'store_name': storeName,
          'amount': amount,
        },
        actionUrl: '/store-wallet-topups',
        sourceLabel: _formatStoreSourceName(storeName),
      );
    } catch (e) {
      AppLogger.error('❌ Failed to send transaction notification', e);
      return false;
    }
  }

  Future<bool> notifyAdminOfSystemIssue({
    required String issueType,
    required String description,
    Map<String, dynamic>? additionalData,
  }) async {
    try {
      String sourceLabel = '';
      if (additionalData != null) {
        final storeName = additionalData['store_name'] as String?;
        final captainName = additionalData['captain_name'] as String?;
        final deliveryOfficeName =
            additionalData['delivery_office_name'] as String?;
        final deliveryCompanyName =
            additionalData['delivery_company_name'] as String?;
        final merchantName = additionalData['merchant_name'] as String?;

        if (storeName != null && storeName.trim().isNotEmpty) {
          sourceLabel = _formatStoreSourceName(storeName);
        } else if (captainName != null && captainName.trim().isNotEmpty) {
          sourceLabel = 'الكابتن ${captainName.trim()}';
        } else if (deliveryOfficeName != null &&
            deliveryOfficeName.trim().isNotEmpty) {
          sourceLabel = 'مكتب التوصيل ${deliveryOfficeName.trim()}';
        } else if (deliveryCompanyName != null &&
            deliveryCompanyName.trim().isNotEmpty) {
          sourceLabel = 'شركة التوصيل ${deliveryCompanyName.trim()}';
        } else if (merchantName != null && merchantName.trim().isNotEmpty) {
          sourceLabel = 'التاجر ${merchantName.trim()}';
        }
      }

      AppLogger.info('Sending system issue notification to admins');
      return await _sendNotificationToAdmins(
        title: '🚨 مشكلة في النظام',
        message: description.trim().isEmpty
            ? 'تم تسجيل بلاغ يحتاج إلى مراجعة.'
            : description.trim(),
        type: NotificationType.system,
        priority: NotificationPriority.high,
        data: {
          'type': 'system_issue',
          'target_role': 'admin',
          'issue_type': issueType,
          'description': description,
          'additional_data': additionalData,
        },
        actionUrl: '/admin',
        sourceLabel: sourceLabel.isNotEmpty ? sourceLabel : null,
      );
    } catch (e) {
      AppLogger.error('❌ Failed to send system issue notification', e);
      return false;
    }
  }

  // ===== Captain Notification Helpers =====

  // ===== Captain Notification Helpers =====
  /// إرسال إشعار لمكتب شركة التوصيل عن طلب متاح للتوصيل
  ///
  /// ملاحظة مهمة:
  /// - لا يتم الإرسال المباشر للكباتن هنا.
  /// - المكتب هو من يعيّن الكابتن المتاح.
  /// - في حال انتهاء المهلة، يتم التعيين التلقائي من لوحة شركة التوصيل.
  Future<bool> notifyCaptainsOfAvailableOrder({
    required String orderId,
    required String storeName,
    String? storeId,
    double? totalAmount,
    double? deliveryFee,
    String? area,
  }) async {
    try {
      AppLogger.info('Sending available order notification to delivery office');

      final areaText = area != null ? ' في منطقة $area' : '';
      bool anySent = false;

      // جلب معلومات المتجر والعميل والمدينة لتصفية مكاتب التوصيل
      var orderQuery = _supabase
          .from('orders')
          .select('store_id, client_id, stores(city, governorate)')
          .eq('id', orderId);
      if (storeId != null) orderQuery = orderQuery.eq('store_id', storeId);
      final orderResponse = await orderQuery.maybeSingle();
      if (storeId != null && orderResponse == null) return false;

      String? storeCity;
      String? storeGov;
      String? clientCity;
      String? clientGov;

      if (orderResponse != null) {
        if (orderResponse['stores'] != null) {
          final storeData = orderResponse['stores'] as Map<String, dynamic>;
          storeCity = storeData['city'] as String?;
          storeGov = storeData['governorate'] as String?;
        }
        final clientId = orderResponse['client_id'] as String?;
        if (clientId != null) {
          final addressResponse = await _supabase
              .from('addresses')
              .select('city, governorate')
              .eq('client_id', clientId)
              .eq('is_default', true)
              .maybeSingle();
          if (addressResponse != null) {
            clientCity = addressResponse['city'] as String?;
            clientGov = addressResponse['governorate'] as String?;
          }
        }
      }

      final cities = <String>{};
      final governorates = <String>{};
      if (storeCity != null && storeCity.trim().isNotEmpty) {
        cities.add(storeCity.trim());
      }
      if (clientCity != null && clientCity.trim().isNotEmpty) {
        cities.add(clientCity.trim());
      }
      if (storeGov != null && storeGov.trim().isNotEmpty) {
        governorates.add(storeGov.trim());
      }
      if (clientGov != null && clientGov.trim().isNotEmpty) {
        governorates.add(clientGov.trim());
      }

      List<dynamic> deliveryAdmins = [];
      if (cities.isNotEmpty || governorates.isNotEmpty) {
        var query = _supabase.from('delivery_companies').select('admin_id');
        final clauses = <String>[];
        for (final c in cities) {
          clauses.add('city.ilike.%$c%');
        }
        for (final g in governorates) {
          clauses.add('governorate.ilike.%$g%');
        }
        if (clauses.isNotEmpty) {
          query = query.or(clauses.join(','));
          final matchedCompanies = await query;
          if (matchedCompanies.isNotEmpty) {
            deliveryAdmins = matchedCompanies
                .map((c) => {'id': c['admin_id']})
                .where((c) => c['id'] != null)
                .toList();
          }
        }
      }

      // Fallback: إذا لم نجد أي مكتب للمدينة المحددة، نرسل لجميع المكاتب
      if (deliveryAdmins.isEmpty) {
        final allAdmins = await _supabase
            .from('profiles')
            .select('id')
            .eq('role', 'delivery_company_admin');
        deliveryAdmins = allAdmins as List;
      }

      final totalProducts = totalAmount ?? 0.0;
      final totalDelivery = deliveryFee ?? 0.0;
      final totalOverall = totalProducts + totalDelivery;

      final messageBody = 'طلب جديد من $storeName$areaText متاح للاستلام.\n'
          'قيمة المنتجات: ${totalProducts.toStringAsFixed(0)} ج.م | التوصيل: ${totalDelivery.toStringAsFixed(0)} ج.م\n'
          'الإجمالي الكلي: ${totalOverall.toStringAsFixed(0)} ج.م';

      for (final admin in deliveryAdmins) {
        final adminId = admin['id'] as String?;
        if (adminId == null) continue;

        final sent = await sendSmartNotification(
          clientId: adminId,
          title: '🚗 طلب جديد متاح للتوصيل',
          message: messageBody,
          type: NotificationType.order,
          priority: NotificationPriority.high,
          targetRole: 'delivery_company_admin',
          sourceLabel: storeName,
          data: {
            'type': 'available_order',
            'target_role': 'delivery_company_admin',
            'order_id': orderId,
            'store_name': storeName,
            'total_amount': totalProducts,
            'delivery_fee': totalDelivery,
            'audience': 'delivery_office',
            'area': area,
          },
        );
        if (sent) anySent = true;
      }

      AppLogger.info(
        '✅ Available order notification sent to ${deliveryAdmins.length} delivery admins',
      );
      return anySent;
    } catch (e) {
      AppLogger.error('❌ Failed to send captains notification', e);
      return false;
    }
  }

  /// إرسال إشعار لمكتب شركة التوصيل عند إلغاء طلب من قبل التاجر أو النظام
  Future<bool> notifyDeliveryOfficeOfOrderCancellation({
    required String orderId,
    required String storeName,
    String? orderNumber,
  }) async {
    try {
      AppLogger.info('Sending order cancellation notification to delivery office: $orderId');

      // جلب معلومات المتجر والعميل والمدينة لتصفية مكاتب التوصيل
      final orderResponse = await _supabase
          .from('orders')
          .select('store_id, client_id, stores(city, governorate)')
          .eq('id', orderId)
          .maybeSingle();

      String? storeCity;
      String? storeGov;
      String? clientCity;
      String? clientGov;

      if (orderResponse != null) {
        if (orderResponse['stores'] != null) {
          final storeData = orderResponse['stores'] as Map<String, dynamic>;
          storeCity = storeData['city'] as String?;
          storeGov = storeData['governorate'] as String?;
        }
        final clientId = orderResponse['client_id'] as String?;
        if (clientId != null) {
          final addressResponse = await _supabase
              .from('addresses')
              .select('city, governorate')
              .eq('client_id', clientId)
              .eq('is_default', true)
              .maybeSingle();
          if (addressResponse != null) {
            clientCity = addressResponse['city'] as String?;
            clientGov = addressResponse['governorate'] as String?;
          }
        }
      }

      final cities = <String>{};
      final governorates = <String>{};
      if (storeCity != null && storeCity.trim().isNotEmpty) {
        cities.add(storeCity.trim());
      }
      if (clientCity != null && clientCity.trim().isNotEmpty) {
        cities.add(clientCity.trim());
      }
      if (storeGov != null && storeGov.trim().isNotEmpty) {
        governorates.add(storeGov.trim());
      }
      if (clientGov != null && clientGov.trim().isNotEmpty) {
        governorates.add(clientGov.trim());
      }

      List<dynamic> deliveryAdmins = [];
      if (cities.isNotEmpty || governorates.isNotEmpty) {
        var query = _supabase.from('delivery_companies').select('admin_id');
        final clauses = <String>[];
        for (final c in cities) {
          clauses.add('city.ilike.%$c%');
        }
        for (final g in governorates) {
          clauses.add('governorate.ilike.%$g%');
        }
        if (clauses.isNotEmpty) {
          query = query.or(clauses.join(','));
          final matchedCompanies = await query;
          if (matchedCompanies.isNotEmpty) {
            deliveryAdmins = matchedCompanies
                .map((c) => {'id': c['admin_id']})
                .where((c) => c['id'] != null)
                .toList();
          }
        }
      }

      // Fallback: إذا لم نجد أي مكتب للمدينة المحددة، نرسل لجميع المكاتب
      if (deliveryAdmins.isEmpty) {
        final allAdmins = await _supabase
            .from('profiles')
            .select('id')
            .eq('role', 'delivery_company_admin');
        deliveryAdmins = allAdmins as List;
      }

      final label = orderNumber != null && orderNumber.trim().isNotEmpty
          ? '#$orderNumber'
          : '#${orderId.substring(0, 8)}';
      final messageBody = 'تم إلغاء الطلب $label من متجر $storeName';

      bool anySent = false;
      for (final admin in deliveryAdmins) {
        final adminId = admin['id'] as String?;
        if (adminId == null) continue;

        final sent = await sendSmartNotification(
          clientId: adminId,
          title: '❌ تم إلغاء طلب',
          message: messageBody,
          type: NotificationType.order,
          priority: NotificationPriority.high,
          targetRole: 'delivery_company_admin',
          sourceLabel: storeName,
          data: {
            'type': 'order_cancelled',
            'target_role': 'delivery_company_admin',
            'order_id': orderId,
            'store_name': storeName,
            'order_number': orderNumber,
          },
        );
        if (sent) anySent = true;
      }

      return anySent;
    } catch (e) {
      AppLogger.error('❌ Failed to send order cancellation notification to delivery office', e);
      return false;
    }
  }

  /// إرسال إشعار لكابتن معين عند تعيين طلب له
  Future<bool> notifyCaptainOfOrderAssignment({
    required String captainId,
    required String orderId,
    required String storeName,
    double? totalAmount,
    double? deliveryFee,
  }) async {
    final totalProducts = totalAmount ?? 0.0;
    final totalDelivery = deliveryFee ?? 0.0;
    final totalOverall = totalProducts + totalDelivery;

    final messageBody = 'تم تعيين طلب جديد لك من $storeName.\n'
        'قيمة المنتجات: ${totalProducts.toStringAsFixed(0)} ج.م | التوصيل: ${totalDelivery.toStringAsFixed(0)} ج.م\n'
        'الإجمالي الكلي: ${totalOverall.toStringAsFixed(0)} ج.م. يرجى استلام الطلب.';

    return await sendSmartNotification(
      clientId: captainId,
      title: '📦 تم تعيين طلب لك',
      message: messageBody,
      type: NotificationType.order,
      priority: NotificationPriority.high,
      targetRole: 'captain',
      sourceLabel: storeName,
      data: {
        'type': 'order_assigned',
        'target_role': 'captain',
        'order_id': orderId,
        'store_name': storeName,
        'total_amount': totalProducts,
        'delivery_fee': totalDelivery,
      },
    );
  }

  /// إرسال إشعار للتاجر عند تغيير حالة الطلب
  Future<bool> notifyMerchantOfOrderStatusChange({
    required String storeId,
    required String orderId,
    required String newStatus,
    String? clientName,
  }) async {
    try {
      // جلب معلومات المتجر والتاجر
      final storeResponse = await _supabase
          .from('stores')
          .select('merchant_id, name')
          .eq('id', storeId)
          .maybeSingle();

      if (storeResponse == null) return false;

      final merchantId = storeResponse['merchant_id'] as String?;
      if (merchantId == null) return false;

      // تحديد الرسالة حسب الحالة
      String statusMessage;
      switch (newStatus) {
        case 'preparing':
          statusMessage = 'تم قبول الطلب وبدأ التحضير 👨‍🍳';
          break;
        case 'in_transit':
          statusMessage = 'الطلب جاهز وخرج للتوصيل 🚗';
          break;
        case 'delivered':
          statusMessage = 'تم تسليم الطلب بنجاح ✅';
          break;
        case 'cancelled':
          statusMessage = 'تم إلغاء الطلب ❌';
          break;
        case 'on_the_way':
          statusMessage = 'الطلب في الطريق 🚗';
          break;
        default:
          statusMessage = 'تم تحديث حالة الطلب';
      }

      final sourceLabel = (clientName != null && clientName.trim().isNotEmpty)
          ? 'عميل ${clientName.trim()}'
          : 'النظام';

      return await sendSmartNotification(
        clientId: merchantId,
        title: 'تحديث الطلب',
        message: statusMessage,
        type: NotificationType.order,
        targetRole: 'merchant',
        sourceLabel: sourceLabel,
        data: {
          'type': 'order_status_change',
          'target_role': 'merchant',
          'order_id': orderId,
          'store_id': storeId,
          'new_status': newStatus,
        },
      );
    } catch (e) {
      AppLogger.error('❌ Failed to send order status notification', e);
      return false;
    }
  }

  /// إرسال إشعار للعميل عند تغيير حالة طلبه
  Future<bool> notifyClientOfOrderStatusChange({
    required String clientId,
    required String orderId,
    required String newStatus,
    String? storeName,
  }) async {
    try {
      // تحميل إعدادات الإشعارات للمستخدم
      final prefs = await SharedPreferences.getInstance();
      final notificationLevelIndex =
          prefs.getInt('notification_level') ?? 1; // default: important

      // تحديد مستوى الإشعار من الإعدادات
      // 0 = all, 1 = important, 2 = deliveryOnly
      final shouldSkip = _shouldSkipNotification(
        newStatus,
        notificationLevelIndex,
      );
      if (shouldSkip) {
        AppLogger.info(
          '⏭️ تم تخطي إشعار الحالة $newStatus بناءً على تفضيلات المستخدم',
        );
        return true; // Not an error, just skipped
      }

      // دمج الإشعارات الذكي (للمستويات important و all)
      String statusMessage;
      String title;

      switch (newStatus) {
        case 'confirmed':
          // دمج Confirmed + Preparing في إشعار واحد
          title = 'تم قبول طلبك وجاري تحضيره ✅👨‍🍳';
          statusMessage =
              'تم تأكيد طلبك${storeName != null ? ' من $storeName' : ''} وبدأ التحضير الآن';
          break;
        case 'preparing':
          // التاجر قبل وبدأ التحضير مباشرة (التدفق الجديد المبسط)
          title = 'تم قبول طلبك وجاري تحضيره ✅👨‍🍳';
          statusMessage =
              'تم قبول طلبك${storeName != null ? ' من $storeName' : ''} وبدأ التحضير الآن';
          break;
        case 'ready':
          title = 'طلبك جاهز 📦';
          statusMessage =
              'طلبك جاهز${storeName != null ? ' من $storeName' : ''} وسيتم التوصيل قريباً';
          break;
        case 'on_the_way':
        case 'in_transit':
          title = 'طلبك في الطريق! 🚗';
          statusMessage = 'الطلب في طريقه إليك الآن';
          break;
        case 'delivered':
          title = 'تم التوصيل! 🎉';
          statusMessage = 'تم توصيل طلبك بنجاح. نتمنى لك تجربة ممتعة!';
          break;
        case 'cancelled':
          title = 'تم إلغاء الطلب ❌';
          statusMessage =
              'تم إلغاء طلبك${storeName != null ? ' من $storeName' : ''}';
          break;
        default:
          title = 'تحديث الطلب';
          statusMessage = 'تم تحديث حالة طلبك';
      }

      final sourceLabel = (storeName != null && storeName.trim().isNotEmpty)
          ? _formatStoreSourceName(storeName)
          : 'النظام';

      return await sendSmartNotification(
        clientId: clientId,
        title: title,
        message: statusMessage,
        type: NotificationType.order,
        priority: NotificationPriority.high,
        targetRole: 'client',
        sourceLabel: sourceLabel,
        data: {
          'type': 'order_status_change',
          'target_role': 'client',
          'order_id': orderId,
          'new_status': newStatus,
        },
        actionUrl: '/orders/$orderId',
      );
    } catch (e) {
      AppLogger.error('❌ Failed to send client order notification', e);
      return false;
    }
  }

  /// تحديد ما إذا كان يجب تخطي الإشعار بناءً على تفضيلات المستخدم
  bool _shouldSkipNotification(String status, int notificationLevel) {
    // Level 0 (all): لا تخطي أي إشعار
    if (notificationLevel == 0) return false;

    // Level 2 (deliveryOnly): فقط in_transit, delivered و cancelled
    if (notificationLevel == 2) {
      return !(status == 'in_transit' ||
          status == 'on_the_way' ||
          status == 'delivered' ||
          status == 'cancelled');
    }

    // Level 1 (important): preparing, in_transit, delivered, cancelled
    // تخطي: pending, confirmed, ready (حالات وسيطة مدمجة)
    if (notificationLevel == 1) {
      return status == 'pending' || status == 'confirmed' || status == 'ready';
    }

    return false;
  }

  String _formatStoreSourceName(String storeName) {
    final trimmed = storeName.trim();
    if (trimmed.startsWith('متجر')) {
      return trimmed;
    }
    return 'متجر $trimmed';
  }

  Future<void> dispose() async {
    await _authSubscription?.cancel();
    await _tokenSubscription?.cancel();
    await _foregroundSubscription?.cancel();
    await _openedSubscription?.cancel();
    _initialization = null;
  }
}

/// Notification priority levels
enum NotificationPriority { low, normal, high, urgent }

/// Notification action for interactive notifications
class NotificationAction {
  final String id;
  final String title;
  final String? icon;
  final Map<String, dynamic>? data;

  const NotificationAction({
    required this.id,
    required this.title,
    this.icon,
    this.data,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'icon': icon,
    'data': data,
  };
}
