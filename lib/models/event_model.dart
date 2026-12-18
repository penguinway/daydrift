class EventModel {
  final String id;
  final String name;
  final DateTime date;
  final bool reminderEnabled;
  final int reminderDaysBefore;
  final int reminderHour;
  final int reminderMinute;

  /// 由心愿转化而来时的心愿 ID，用于避免重复转化。
  final String? sourceWishId;

  const EventModel({
    required this.id,
    required this.name,
    required this.date,
    this.reminderEnabled = false,
    this.reminderDaysBefore = 0,
    this.reminderHour = 8,
    this.reminderMinute = 0,
    this.sourceWishId,
  });

  EventModel copyWith({
    String? id,
    String? name,
    DateTime? date,
    bool? reminderEnabled,
    int? reminderDaysBefore,
    int? reminderHour,
    int? reminderMinute,
    String? sourceWishId,
  }) {
    return EventModel(
      id: id ?? this.id,
      name: name ?? this.name,
      date: date ?? this.date,
      reminderEnabled: reminderEnabled ?? this.reminderEnabled,
      reminderDaysBefore: reminderDaysBefore ?? this.reminderDaysBefore,
      reminderHour: reminderHour ?? this.reminderHour,
      reminderMinute: reminderMinute ?? this.reminderMinute,
      sourceWishId: sourceWishId ?? this.sourceWishId,
    );
  }

  /// 提醒是各自手机上的设置，同步时不上传，收到对方的修改时沿用本机的。
  static const localKeys = {
    'reminderEnabled',
    'reminderDaysBefore',
    'reminderHour',
    'reminderMinute',
  };

  EventModel withReminderFrom(EventModel other) => copyWith(
    reminderEnabled: other.reminderEnabled,
    reminderDaysBefore: other.reminderDaysBefore,
    reminderHour: other.reminderHour,
    reminderMinute: other.reminderMinute,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'date': date.toIso8601String(),
    'reminderEnabled': reminderEnabled,
    'reminderDaysBefore': reminderDaysBefore,
    'reminderHour': reminderHour,
    'reminderMinute': reminderMinute,
    'sourceWishId': sourceWishId,
  };

  factory EventModel.fromJson(Map<String, dynamic> json) => EventModel(
    id: json['id'] as String,
    name: json['name'] as String,
    date: DateTime.parse(json['date'] as String),
    reminderEnabled: json['reminderEnabled'] as bool? ?? false,
    reminderDaysBefore: json['reminderDaysBefore'] as int? ?? 0,
    reminderHour: json['reminderHour'] as int? ?? 8,
    reminderMinute: json['reminderMinute'] as int? ?? 0,
    sourceWishId: json['sourceWishId'] as String?,
  );

  /// 当天提醒的通知 ID，恒为偶数；提前提醒用相邻奇数，不同事件不会因相邻而碰撞。
  int get notificationId => _stableHash(id) * 2;

  int get advanceNotificationId => notificationId + 1;

  /// 30 位 FNV-1a。String.hashCode 不保证跨版本稳定，而通知 ID 会留存在系统中。
  static int _stableHash(String value) {
    var hash = 0x811c9dc5;
    for (final unit in value.codeUnits) {
      hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
    }
    return (hash ^ (hash >> 30)) & 0x3fffffff;
  }
}
