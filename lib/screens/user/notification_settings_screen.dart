import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:ell_tall_market/services/notification_service.dart';
import 'package:ell_tall_market/utils/responsive_helper.dart';

enum NotificationLevel {
  all, // كل التحديثات
  important, // المهم فقط
  deliveryOnly, // التوصيل فقط
}

class NotificationSettingsScreen extends StatefulWidget {
  const NotificationSettingsScreen({super.key});

  @override
  State<NotificationSettingsScreen> createState() =>
      _NotificationSettingsScreenState();
}

class _NotificationSettingsScreenState
    extends State<NotificationSettingsScreen> {
  bool orderNotifications = true;
  bool offersNotifications = false;
  bool newsNotifications = true;
  NotificationLevel _notificationLevel = NotificationLevel.all;
  bool _isLoading = true;
  bool _isSaving = false;

  @override
  void initState() {
    super.initState();
    _loadPreferences();
  }

  Future<void> _loadPreferences() async {
    final userId = Supabase.instance.client.auth.currentUser?.id;
    if (userId == null) {
      if (mounted) setState(() => _isLoading = false);
      return;
    }
    final preferences = await NotificationServiceEnhanced.instance
        .getUserPreferences(userId);
    if (!mounted) return;
    final rawTypes = preferences['types'];
    final types = rawTypes is Map ? rawTypes : const {};
    setState(() {
      orderNotifications = types['order'] != false;
      offersNotifications =
          types['promotion'] == true &&
          preferences['promotion_opted_in_at'] != null;
      newsNotifications = types['system'] != false;
      _notificationLevel = switch (types['order_level']) {
        'important' => NotificationLevel.important,
        'delivery_only' => NotificationLevel.deliveryOnly,
        _ => NotificationLevel.all,
      };
      _isLoading = false;
    });
  }

  Future<void> _savePreference(
    Map<String, dynamic> changes,
    VoidCallback onSaved,
  ) async {
    final userId = Supabase.instance.client.auth.currentUser?.id;
    if (userId == null || _isSaving) return;
    setState(() => _isSaving = true);
    final saved = await NotificationServiceEnhanced.instance
        .updateUserPreferences(userId, changes);
    if (!mounted) return;
    setState(() {
      _isSaving = false;
      if (saved) onSaved();
    });
    if (!saved) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('تعذر حفظ تفضيلات الإشعارات. حاول مرة أخرى.'),
        ),
      );
    }
  }

  Future<void> _saveNotificationLevel(NotificationLevel level) {
    final code = switch (level) {
      NotificationLevel.all => 'all',
      NotificationLevel.important => 'important',
      NotificationLevel.deliveryOnly => 'delivery_only',
    };
    return _savePreference({
      'types': {'order_level': code},
    }, () => _notificationLevel = level);
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return Scaffold(
        appBar: AppBar(title: const Text("إعدادات الإشعارات")),
        body: const Center(child: CircularProgressIndicator()),
      );
    }

    return Scaffold(
      appBar: AppBar(title: const Text("إعدادات الإشعارات")),
      body: ResponsiveCenter(
        maxWidth: 600,
        child: ListView(
          children: [
            // مستوى تفاصيل الإشعارات
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'مستوى تفاصيل إشعارات الطلبات',
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'اختر مستوى التفاصيل التي تريد استقبالها عن حالة طلباتك',
                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(color: Colors.grey[600]),
                  ),
                ],
              ),
            ),
            RadioGroup<NotificationLevel>(
              groupValue: _notificationLevel,
              onChanged: (value) {
                if (value != null) _saveNotificationLevel(value);
              },
              child: Column(
                children: [
                  _buildNotificationLevelTile(
                    title: 'كل التحديثات',
                    subtitle: 'إشعار عند تغيّر حالة طلبك',
                    value: NotificationLevel.all,
                    icon: Icons.notifications_active,
                  ),
                  _buildNotificationLevelTile(
                    title: 'المهم فقط (موصى به)',
                    subtitle: 'إشعارات بالمراحل الرئيسية للطلب',
                    value: NotificationLevel.important,
                    icon: Icons.notifications,
                  ),
                  _buildNotificationLevelTile(
                    title: 'التوصيل فقط',
                    subtitle: 'إشعارات الاستلام والتوصيل والإلغاء',
                    value: NotificationLevel.deliveryOnly,
                    icon: Icons.notifications_none,
                  ),
                ],
              ),
            ),
            const Divider(height: 32),
            // إعدادات أخرى
            _buildSwitchTile(
              title: "إشعارات الطلبات",
              subtitle: "تلقي إشعارات عن حالة طلباتك",
              value: orderNotifications,
              onChanged: (val) => _savePreference({
                'types': {'order': val},
              }, () => orderNotifications = val),
            ),
            _buildSwitchTile(
              title: "إشعارات العروض",
              subtitle: "عروض وخصومات من المتاجر",
              value: offersNotifications,
              onChanged: (val) => _savePreference({
                'types': {'promotion': val},
                'promotion_opted_in_at': val
                    ? DateTime.now().toUtc().toIso8601String()
                    : null,
              }, () => offersNotifications = val),
            ),
            _buildSwitchTile(
              title: "إشعارات الأخبار",
              subtitle: "أخبار وتحديثات التطبيق",
              value: newsNotifications,
              onChanged: (val) => _savePreference({
                'types': {'system': val},
              }, () => newsNotifications = val),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildNotificationLevelTile({
    required String title,
    required String subtitle,
    required NotificationLevel value,
    required IconData icon,
  }) {
    final isSelected = _notificationLevel == value;
    return ListTile(
      leading: Icon(
        icon,
        color: isSelected ? Theme.of(context).colorScheme.primary : null,
      ),
      title: Text(
        title,
        style: TextStyle(
          fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
          color: isSelected ? Theme.of(context).colorScheme.primary : null,
        ),
      ),
      subtitle: Text(subtitle),
      trailing: Radio<NotificationLevel>(value: value),
      onTap: () => _saveNotificationLevel(value),
    );
  }

  Widget _buildSwitchTile({
    required String title,
    String? subtitle,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    return SwitchListTile(
      title: Text(title),
      subtitle: subtitle != null ? Text(subtitle) : null,
      value: value,
      onChanged: _isSaving ? null : onChanged,
    );
  }
}
