import 'dart:io';

import 'package:exercise_tracker/models/models.dart';
import 'package:exercise_tracker/services/cloudkit_sync_service.dart';
import 'package:exercise_tracker/services/database_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:intl/intl.dart';

/// Stands in for the user's private iCloud database behind the
/// stackrep/cloudkit channel. [device] selects which phone is talking.
class FakeICloud {
  final records = <String, Map<String, Object?>>{};
  final changeLog = <String>[];
  final deviceIds = {'A': 'device-a', 'B': 'device-b'};
  String device = 'A';
  bool online = true;

  Future<Object?> handle(MethodCall call) async {
    switch (call.method) {
      case 'accountStatus':
        return 'available';
      case 'identity':
        return {'userId': 'user-1', 'deviceId': deviceIds[device]};
      case 'subscribe':
        return null;
    }
    if (!online) throw PlatformException(code: 'cloudkit', message: 'offline');
    switch (call.method) {
      case 'save':
        for (final item in (call.arguments as List).cast<Map>()) {
          final name = item['name'] as String;
          records[name] = {'type': item['type'], 'fields': item['fields']};
          changeLog.add(name);
        }
        return null;
      case 'fetchChanges':
        final since = int.parse(call.arguments as String? ?? '0');
        return {
          'records': [
            for (final name in changeLog.sublist(since).toSet()) records[name],
          ],
          'token': '${changeLog.length}',
        };
    }
    return null;
  }
}

/// In-memory local storage for one phone.
class FakeDatabase implements DatabaseService {
  FakeDatabase(this.syncBoxName);

  final String syncBoxName;
  final records = <String, DailyRecord>{};
  final categories = <String, ExerciseCategory>{
    'chest': ExerciseCategory(
        id: 'chest', name: 'Chest', icon: 'fitness_center', displayOrder: 0),
    'hát': ExerciseCategory(
        id: 'hát', name: 'Hát', icon: 'back_hand', displayOrder: 1),
  };
  AppSettings settings = AppSettings();
  WeekdayGoals goals = WeekdayGoals();

  int strokes(DateTime day, String categoryId) => getOrCreateRecord(day)
      .categoryProgress
      .firstWhere((cp) => cp.categoryId == categoryId)
      .strokesCompleted;

  @override
  Future<Box> openSyncStateBox() => Hive.openBox(syncBoxName);

  @override
  DailyRecord getOrCreateRecord(DateTime date) {
    final key = DateFormat('yyyy-MM-dd').format(date);
    return records.putIfAbsent(
      key,
      () => DailyRecord(
        id: key,
        date: date,
        categoryProgress: [
          for (final c in categories.values) CategoryProgress(categoryId: c.id),
        ],
        targetSetsPerCategory: goals.getSetsForDate(date),
        totalCategories: categories.length,
      ),
    );
  }

  @override
  Future<void> updateStrokes({
    required DateTime date,
    required String categoryId,
    required int strokes,
  }) async {
    final progress = getOrCreateRecord(date).categoryProgress;
    final index = progress.indexWhere((cp) => cp.categoryId == categoryId);
    if (index == -1) {
      progress.add(CategoryProgress(categoryId: categoryId, strokesCompleted: strokes));
    } else {
      progress[index].strokesCompleted = strokes;
    }
  }

  @override
  List<DailyRecord> getAllRecords() => records.values.toList();

  @override
  List<ExerciseCategory> getAllCategories() => categories.values.toList();

  @override
  Future<void> updateCategory(ExerciseCategory category) async =>
      categories[category.id] = category;

  @override
  AppSettings getSettings() => settings;

  @override
  Future<void> updateSettings(AppSettings value) async => settings = value;

  @override
  WeekdayGoals getWeekdayGoals() => goals;

  @override
  Future<void> updateWeekdayGoals(WeekdayGoals value) async => goals = value;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// One simulated iPhone: local storage plus its sync service.
class Phone {
  Phone(this.name, this.cloud, {String? syncBox})
      : db = FakeDatabase(syncBox ?? 'sync_$name') {
    sync = CloudKitSyncService(db);
  }

  final String name;
  final FakeICloud cloud;
  final FakeDatabase db;
  late final CloudKitSyncService sync;

  Future<void> start() => _as(sync.start);
  Future<void> syncNow() => _as(sync.syncNow);
  Future<void> settingsChanged() => _as(sync.settingsChanged);
  Future<void> goalsChanged() => _as(sync.weekdayGoalsChanged);

  /// What the provider does when the user taps + or -.
  Future<void> changeReps(DateTime day, String categoryId, int delta) => _as(() async {
        final target = db.getOrCreateRecord(day).targetSetsPerCategory;
        final next = (db.strokes(day, categoryId) + delta).clamp(0, target);
        await db.updateStrokes(date: day, categoryId: categoryId, strokes: next);
        await sync.repsChanged(day, categoryId);
      });

  Future<void> _as(Future<void> Function() action) {
    cloud.device = name;
    return action();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('stackrep/cloudkit');
  final day = DateTime(2026, 12, 16);
  late FakeICloud cloud;
  late Directory hiveDir;

  setUp(() async {
    hiveDir = await Directory.systemTemp.createTemp('cloudkit_test');
    Hive.init(hiveDir.path);
    cloud = FakeICloud();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, cloud.handle);
  });

  tearDown(() async {
    await Hive.deleteFromDisk();
    await hiveDir.delete(recursive: true);
  });

  test('a rep added on one phone appears on the other', () async {
    final a = Phone('A', cloud), b = Phone('B', cloud);
    await a.start();
    await b.start();

    await a.changeReps(day, 'chest', 1);
    await b.syncNow();

    expect(b.db.strokes(day, 'chest'), 1);
    expect(a.sync.status, ICloudStatus.available);
  });

  test('reps added on both phones while offline are all kept', () async {
    final a = Phone('A', cloud), b = Phone('B', cloud);
    await a.start();
    await b.start();
    await a.changeReps(day, 'chest', 1);
    await b.syncNow();

    cloud.online = false;
    await a.changeReps(day, 'chest', 1);
    await b.changeReps(day, 'chest', 1);
    cloud.online = true;
    await a.syncNow();
    await b.syncNow();
    await a.syncNow();

    expect(a.db.strokes(day, 'chest'), 3);
    expect(b.db.strokes(day, 'chest'), 3);
  });

  test('removing a rep the other phone added syncs back', () async {
    final a = Phone('A', cloud), b = Phone('B', cloud);
    await a.start();
    await b.start();
    await a.changeReps(day, 'hát', 2);
    await b.syncNow();

    await b.changeReps(day, 'hát', -1);
    await a.syncNow();

    expect(a.db.strokes(day, 'hát'), 1);
    expect(b.db.strokes(day, 'hát'), 1);
  });

  test('counts from both phones are capped at the day target', () async {
    final a = Phone('A', cloud), b = Phone('B', cloud);
    await a.start();
    await b.start();

    cloud.online = false;
    await a.changeReps(day, 'chest', 4);
    await b.changeReps(day, 'chest', 3);
    cloud.online = true;
    await a.syncNow();
    await b.syncNow();
    await a.syncNow();

    expect(a.db.strokes(day, 'chest'), 4);
    expect(b.db.strokes(day, 'chest'), 4);
  });

  test('first sync keeps the higher count of the two phones', () async {
    final yesterday = day.subtract(const Duration(days: 1));
    final a = Phone('A', cloud), b = Phone('B', cloud);
    await a.db.updateStrokes(date: day, categoryId: 'chest', strokes: 3);
    await a.db.updateStrokes(date: day, categoryId: 'hát', strokes: 1);
    await b.db.updateStrokes(date: day, categoryId: 'chest', strokes: 1);
    await b.db.updateStrokes(date: day, categoryId: 'hát', strokes: 4);
    await b.db.updateStrokes(date: yesterday, categoryId: 'chest', strokes: 2);

    await a.start();
    await b.start();
    await a.syncNow();

    // Both had today: higher count wins. Yesterday only B knew about.
    for (final phone in [a, b]) {
      expect(phone.db.strokes(day, 'chest'), 3, reason: phone.name);
      expect(phone.db.strokes(day, 'hát'), 4, reason: phone.name);
      expect(phone.db.strokes(yesterday, 'chest'), 2, reason: phone.name);
    }

    // Later changes add up normally on top of the merged counts.
    await a.changeReps(day, 'hát', -1);
    await b.syncNow();
    expect(a.db.strokes(day, 'hát'), 3);
    expect(b.db.strokes(day, 'hát'), 3);
  });

  test('a reinstalled phone gets all its reps back from iCloud', () async {
    final a = Phone('A', cloud), b = Phone('B', cloud);
    await a.start();
    await b.start();
    await a.changeReps(day, 'chest', 1);
    await b.changeReps(day, 'chest', 2);

    final reinstalled = Phone('B', cloud, syncBox: 'sync_B_reinstalled');
    await reinstalled.start();

    expect(reinstalled.db.strokes(day, 'chest'), 3);
    await reinstalled.changeReps(day, 'chest', -1);
    await a.syncNow();
    expect(a.db.strokes(day, 'chest'), 2);
  });

  test('settings and goals sync, and the newest change wins', () async {
    final a = Phone('A', cloud), b = Phone('B', cloud);
    await a.start();
    await b.start();

    a.db.goals = a.db.goals.copyWith(useWeekdayGoals: true, weekdaySets: {
      for (var d = 1; d <= 7; d++) d: d == 7 ? 0 : 6,
    });
    await a.goalsChanged();
    await b.syncNow();
    expect(b.db.goals.useWeekdayGoals, isTrue);
    expect(b.db.goals.getSetsForWeekday(7), 0);
    expect(b.db.goals.getSetsForWeekday(1), 6);

    cloud.online = false;
    a.db.settings = a.db.settings.copyWith(repsPerSet: 10);
    await a.settingsChanged();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    b.db.settings = b.db.settings.copyWith(repsPerSet: 30);
    await b.settingsChanged();
    cloud.online = true;
    await b.syncNow();
    await a.syncNow();
    await b.syncNow();

    expect(a.db.settings.repsPerSet, 30);
    expect(b.db.settings.repsPerSet, 30);
  });
}
