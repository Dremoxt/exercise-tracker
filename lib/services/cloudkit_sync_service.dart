import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:hive/hive.dart';

import '../config/environment.dart';
import '../models/models.dart';
import 'database_service.dart';
import 'secure_logger.dart';

/// iCloud availability on this device.
enum ICloudStatus { checking, available, noAccount, unavailable }

/// Syncs exercise data between the user's iPhones through their private
/// iCloud (CloudKit) database. Devices signed into the same Apple ID share
/// the same data. The native side is ios/Runner/CloudKitSyncPlugin.swift.
///
/// Rep counts never conflict: each device uploads only its own share of a
/// day's count for a category, and the count shown is the sum of all
/// devices' shares. Two phones adding reps offline therefore both keep them.
/// Categories, settings and weekday goals use last-write-wins.
class CloudKitSyncService with WidgetsBindingObserver {
  CloudKitSyncService(this._db);

  static const _channel = MethodChannel('stackrep/cloudkit');
  static const _tag = 'CloudKitSync';

  // Settings and goals first, so days created by incoming reps get the
  // right targets.
  static const _applyOrder = ['Settings', 'WeekdayGoals', 'Category', 'RepCount'];

  /// iCloud sync runs in production builds on iPhone; QA stays local-only.
  static bool get isSupported =>
      EnvironmentConfig.isProduction && EnvironmentConfig.isIOS;

  final DatabaseService _db;

  // Bookkeeping, keyed by:
  //   owner                   Apple ID + device the state belongs to
  //   adopted                 local history has been merged with iCloud
  //   localSnapshot           this device's counts from before the first sync
  //   token                   CloudKit change token for the next fetch
  //   pending                 upload key -> change version
  //   own|<date>|<category>   this device's share of the count
  //   remote|<date>|<category> other device ID -> its share
  //   modified|<upload key>   last change time of a category/settings/goals
  Box? _state;
  String _deviceId = '';
  bool _observing = false;
  bool _fetching = false;
  bool _fetchAgain = false;
  bool _uploading = false;

  ICloudStatus status = ICloudStatus.checking;
  DateTime? lastSyncTime;

  /// Called after changes from another device were saved locally.
  VoidCallback? onDataChanged;

  /// Called when [status] or [lastSyncTime] changes.
  VoidCallback? onStatusChanged;

  Future<void> start() async {
    _state ??= await _db.openSyncStateBox();
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'remoteChange') await _fetch();
    });
    if (!_observing) {
      WidgetsBinding.instance.addObserver(this);
      _observing = true;
    }
    await _connect();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(syncNow());
  }

  /// Fetches other devices' changes and uploads this device's.
  Future<void> syncNow() async {
    if (_state == null) return;
    // The user may have signed into iCloud while the app was in the background.
    await (status == ICloudStatus.available ? _sync() : _connect());
  }

  // ============ Local changes ============

  /// Call after the user changed a rep count on [date].
  Future<void> repsChanged(DateTime date, String categoryId) async {
    final state = _state;
    if (state == null || state.get('adopted') != true) return;

    final record = _db.getOrCreateRecord(date);
    final key = '${record.id}|$categoryId';
    final shown = record.categoryProgress
        .firstWhere(
          (cp) => cp.categoryId == categoryId,
          orElse: () => CategoryProgress(categoryId: categoryId),
        )
        .strokesCompleted;

    // This device's share is what the user now sees minus what the other
    // devices contributed. It goes negative if they remove someone else's rep.
    await state.put('own|$key', shown - _remoteTotal(key));
    await _markPending('rep|$key');
    await _uploadPending();
  }

  /// Call after categories changed. Pass the changed IDs, or nothing for all.
  Future<void> categoriesChanged([Iterable<String>? ids]) async {
    for (final id in ids ?? _db.getAllCategories().map((c) => c.id)) {
      await _touch('category|$id');
    }
    await _uploadPending();
  }

  Future<void> settingsChanged() async {
    await _touch('settings');
    await _uploadPending();
  }

  Future<void> weekdayGoalsChanged() async {
    await _touch('goals');
    await _uploadPending();
  }

  // ============ Sync ============

  Future<void> _connect() async {
    final state = _state!;
    try {
      final account = await _channel.invokeMethod<String>('accountStatus');
      if (account != 'available') {
        _setStatus(account == 'noAccount'
            ? ICloudStatus.noAccount
            : ICloudStatus.unavailable);
        return;
      }

      final identity =
          await _channel.invokeMapMethod<String, String>('identity') ?? {};
      _deviceId = identity['deviceId'] ?? '';
      if (_deviceId.isEmpty) {
        _setStatus(ICloudStatus.unavailable);
        return;
      }

      // A reinstall, a phone restored from a backup, or another Apple ID:
      // start this device's bookkeeping over and rebuild it from iCloud.
      final owner = '${identity['userId']}/$_deviceId';
      if (state.get('owner') != owner) {
        await state.clear();
        await state.put('owner', owner);
      }

      await _channel.invokeMethod('subscribe');
      _setStatus(ICloudStatus.available);
      await _sync();
    } on PlatformException catch (e, s) {
      SecureLogger.error(_tag, e, s);
      _setStatus(ICloudStatus.unavailable);
    } on MissingPluginException {
      // CloudKitSyncPlugin isn't registered in AppDelegate.swift.
      _setStatus(ICloudStatus.unavailable);
    }
  }

  Future<void> _sync() async {
    final state = _state!;
    if (state.get('adopted') != true && state.get('localSnapshot') == null) {
      // The first fetch replaces counts for days iCloud already has, so
      // remember this device's counts for the merge.
      await state.put('localSnapshot', _localCounts());
    }
    final fetched = await _fetch();
    // Merge local history only once iCloud's copy is fully known.
    if (fetched && state.get('adopted') != true) await _adoptLocalData();
    await _uploadPending();
  }

  /// Downloads changes from other devices. Returns false if the fetch failed.
  Future<bool> _fetch() async {
    if (status != ICloudStatus.available) return false;
    if (_fetching) {
      _fetchAgain = true;
      return false;
    }
    _fetching = true;
    try {
      do {
        _fetchAgain = false;
        final result = await _channel.invokeMapMethod<String, dynamic>(
          'fetchChanges',
          _state!.get('token'),
        );
        final records = List<Map>.from(result?['records'] as List? ?? [])
          ..sort((a, b) => _applyOrder
              .indexOf(a['type'] as String)
              .compareTo(_applyOrder.indexOf(b['type'] as String)));

        var changed = false;
        for (final record in records) {
          final fields = Map<String, dynamic>.from(record['fields'] as Map);
          if (await _applyRemote(record['type'] as String, fields)) {
            changed = true;
          }
        }
        await _state!.put('token', result?['token']);

        lastSyncTime = DateTime.now();
        if (changed) onDataChanged?.call();
        onStatusChanged?.call();
      } while (_fetchAgain);
      return true;
    } on PlatformException catch (e, s) {
      SecureLogger.error(_tag, e, s);
      return false;
    } finally {
      _fetching = false;
    }
  }

  /// Uploads everything marked pending, one request at a time so a newer
  /// count can never be overwritten by an older one.
  Future<void> _uploadPending() async {
    if (status != ICloudStatus.available || _uploading) return;
    _uploading = true;
    try {
      while (true) {
        final pending = _pending();
        if (pending.isEmpty) break;

        final records = pending.keys
            .map(_recordFor)
            .whereType<Map<String, Object?>>()
            .toList();
        await _channel.invokeMethod('save', records);

        // Keep keys that changed again while the upload was running.
        final latest = _pending()
          ..removeWhere((key, version) => pending[key] == version);
        await _state!.put('pending', latest);
      }
      lastSyncTime = DateTime.now();
      onStatusChanged?.call();
    } on PlatformException catch (e, s) {
      // Pending uploads stay queued and retry on the next change or resume.
      SecureLogger.error(_tag, e, s);
    } finally {
      _uploading = false;
    }
  }

  /// First sync on this device: for days both iCloud and this device have,
  /// the higher count wins; days only this device knows about are uploaded
  /// as its own reps.
  Future<void> _adoptLocalData() async {
    final state = _state!;
    final snapshot =
        Map<String, int>.from(state.get('localSnapshot') as Map? ?? {});
    final current = _localCounts();

    for (final key in {...snapshot.keys, ...current.keys}) {
      if (state.get('own|$key') != null) continue;
      // iCloud's copy has replaced the shown count for days it has, so use
      // the count from before the first fetch for those.
      final inCloud = _remoteCounts(key).isNotEmpty;
      final mine = (inCloud ? snapshot[key] : current[key]) ?? 0;

      // Contribute only what this device has beyond iCloud's count.
      final share = max(0, mine - _remoteTotal(key));
      await state.put('own|$key', share);
      if (share > 0) await _markPending('rep|$key');
      if (inCloud) await _writeTotal(key);
    }

    // Anything iCloud didn't already have is uploaded from this device.
    final keys = [
      for (final category in _db.getAllCategories()) 'category|${category.id}',
      'settings',
      'goals',
    ];
    for (final key in keys) {
      if (state.get('modified|$key') == null) await _touch(key);
    }
    await state.put('adopted', true);
    await state.delete('localSnapshot');
  }

  // ============ Applying remote records ============

  Future<bool> _applyRemote(String type, Map<String, dynamic> fields) async {
    switch (type) {
      case 'RepCount':
        return _applyRepCount(fields);
      case 'Category':
        final id = fields['categoryId'] as String;
        if (!await _acceptNewer('category|$id', fields)) return false;
        await _db.updateCategory(ExerciseCategory(
          id: id,
          name: fields['name'] as String,
          icon: fields['icon'] as String,
          displayOrder: (fields['displayOrder'] as num).toInt(),
          isActive: _flag(fields['isActive']),
        ));
        return true;
      case 'Settings':
        if (!await _acceptNewer('settings', fields)) return false;
        await _db.updateSettings(_db.getSettings().copyWith(
          targetSetsPerCategory:
              (fields['targetSetsPerCategory'] as num).toInt(),
          repsPerSet: (fields['repsPerSet'] as num).toInt(),
          darkMode: _flag(fields['darkMode']),
        ));
        return true;
      case 'WeekdayGoals':
        if (!await _acceptNewer('goals', fields)) return false;
        final sets = jsonDecode(fields['weekdaySets'] as String) as Map;
        await _db.updateWeekdayGoals(WeekdayGoals(
          useWeekdayGoals: _flag(fields['useWeekdayGoals']),
          defaultSetsPerCategory:
              (fields['defaultSetsPerCategory'] as num).toInt(),
          weekdaySets: sets.map(
            (day, count) => MapEntry(int.parse(day as String), (count as num).toInt()),
          ),
        ));
        return true;
    }
    return false;
  }

  Future<bool> _applyRepCount(Map<String, dynamic> fields) async {
    final state = _state!;
    final dateKey = fields['date'] as String;
    final categoryId = fields['categoryId'] as String;
    final deviceId = fields['deviceId'] as String;
    final count = (fields['count'] as num).toInt();
    final key = '$dateKey|$categoryId';

    if (deviceId == _deviceId) {
      // Our own upload coming back. Only use it when local bookkeeping for
      // this day is gone, e.g. after a reinstall.
      if (state.get('own|$key') != null) return false;
      await state.put('own|$key', count);
    } else {
      await state.put('remote|$key', _remoteCounts(key)..[deviceId] = count);
    }

    await _writeTotal(key);
    return true;
  }

  /// Shows the sum of all devices' shares for '<date>|<category>', capped
  /// at the day's target.
  Future<void> _writeTotal(String key) async {
    final separator = key.indexOf('|');
    final date = DateTime.parse(key.substring(0, separator));
    final target = _db.getOrCreateRecord(date).targetSetsPerCategory;
    final total = _own(key) + _remoteTotal(key);
    await _db.updateStrokes(
      date: date,
      categoryId: key.substring(separator + 1),
      strokes: total.clamp(0, target).toInt(),
    );
  }

  /// Accepts a remote category/settings/goals record if it is newer than
  /// the local copy, and remembers its time.
  Future<bool> _acceptNewer(String key, Map<String, dynamic> fields) async {
    final remote = (fields['modifiedAt'] as num?)?.toInt() ?? 0;
    final local = _state!.get('modified|$key') as int?;
    if (local != null && remote <= local) return false;
    await _state!.put('modified|$key', remote);
    return true;
  }

  // ============ Building records to upload ============

  Map<String, Object?>? _recordFor(String key) {
    final separator = key.indexOf('|');
    final kind = separator == -1 ? key : key.substring(0, separator);
    final rest = separator == -1 ? '' : key.substring(separator + 1);
    final modifiedAt = _state!.get('modified|$key');

    switch (kind) {
      case 'rep':
        final dateKey = rest.substring(0, rest.indexOf('|'));
        final categoryId = rest.substring(rest.indexOf('|') + 1);
        return _record('RepCount', 'rep-${_safeName('$rest|$_deviceId')}', {
          'date': dateKey,
          'categoryId': categoryId,
          'deviceId': _deviceId,
          'count': _own(rest),
        });
      case 'category':
        final category =
            _db.getAllCategories().where((c) => c.id == rest).firstOrNull;
        if (category == null) return null;
        return _record('Category', 'category-${_safeName(rest)}', {
          'categoryId': category.id,
          'name': category.name,
          'icon': category.icon,
          'displayOrder': category.displayOrder,
          'isActive': category.isActive ? 1 : 0,
          'modifiedAt': modifiedAt,
        });
      case 'settings':
        final settings = _db.getSettings();
        return _record('Settings', 'settings', {
          'targetSetsPerCategory': settings.targetSetsPerCategory,
          'repsPerSet': settings.repsPerSet,
          'darkMode': settings.darkMode ? 1 : 0,
          'modifiedAt': modifiedAt,
        });
      case 'goals':
        final goals = _db.getWeekdayGoals();
        return _record('WeekdayGoals', 'weekdayGoals', {
          'useWeekdayGoals': goals.useWeekdayGoals ? 1 : 0,
          'defaultSetsPerCategory': goals.defaultSetsPerCategory,
          'weekdaySets': jsonEncode(
            goals.weekdaySets.map((day, count) => MapEntry('$day', count)),
          ),
          'modifiedAt': modifiedAt,
        });
    }
    return null;
  }

  Map<String, Object?> _record(
    String type,
    String name,
    Map<String, Object?> fields,
  ) =>
      {'type': type, 'name': name, 'fields': fields};

  /// CloudKit record names must be ASCII; category names may not be.
  String _safeName(String value) =>
      base64Url.encode(utf8.encode(value)).replaceAll('=', '');

  // ============ Helpers ============

  void _setStatus(ICloudStatus value) {
    status = value;
    onStatusChanged?.call();
  }

  Future<void> _touch(String key) async {
    await _state?.put('modified|$key', DateTime.now().millisecondsSinceEpoch);
    await _markPending(key);
  }

  Future<void> _markPending(String key) async {
    final state = _state;
    if (state == null) return;
    final pending = _pending();
    pending[key] = (pending[key] ?? 0) + 1;
    await state.put('pending', pending);
  }

  Map<String, int> _pending() =>
      Map<String, int>.from(_state!.get('pending') as Map? ?? {});

  int _own(String key) => _state!.get('own|$key') as int? ?? 0;

  /// Non-zero rep counts in local storage, keyed '<date>|<category>'.
  Map<String, int> _localCounts() => {
        for (final record in _db.getAllRecords())
          for (final progress in record.categoryProgress)
            if (progress.strokesCompleted > 0)
              '${record.id}|${progress.categoryId}': progress.strokesCompleted,
      };

  Map<String, int> _remoteCounts(String key) =>
      Map<String, int>.from(_state!.get('remote|$key') as Map? ?? {});

  int _remoteTotal(String key) =>
      _remoteCounts(key).values.fold(0, (sum, count) => sum + count);

  bool _flag(Object? value) => value == true || value == 1;
}
