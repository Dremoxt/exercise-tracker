import CloudKit
import Flutter
import UIKit

/// Bridges lib/services/cloudkit_sync_service.dart to the user's private
/// iCloud database. Every device signed into the same Apple ID reads and
/// writes the same records.
///
/// Records live in a custom zone so changes can be fetched incrementally.
/// A database subscription sends a silent push whenever another device
/// saves, and the push asks Dart to fetch.
public class CloudKitSyncPlugin: NSObject, FlutterPlugin {
  private static let channelName = "stackrep/cloudkit"
  private static let subscriptionID = "stackrep-changes"
  private static let methods: Set<String> = [
    "accountStatus", "identity", "subscribe", "save", "fetchChanges",
  ]

  private let channel: FlutterMethodChannel
  private let zoneID = CKRecordZone.ID(zoneName: "StackrepZone", ownerName: CKCurrentUserDefaultName)
  private let defaults = UserDefaults.standard
  private let zoneReadyKey = "cloudkit.zoneReady"
  private let subscribedKey = "cloudkit.subscribed"

  // Created on first use: CKContainer.default() raises an exception when the
  // iCloud capability is missing, and the app should still launch then.
  private lazy var container = CKContainer.default()
  private var database: CKDatabase { container.privateCloudDatabase }

  init(channel: FlutterMethodChannel) {
    self.channel = channel
  }

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: registrar.messenger())
    let instance = CloudKitSyncPlugin(channel: channel)
    registrar.addMethodCallDelegate(instance, channel: channel)
    registrar.addApplicationDelegate(instance)
    // Silent pushes from the subscription need no permission prompt.
    UIApplication.shared.registerForRemoteNotifications()
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard Self.methods.contains(call.method) else {
      result(FlutterMethodNotImplemented)
      return
    }
    guard #available(iOS 15.0, *) else {
      result(call.method == "accountStatus" ? "unsupported" : nil)
      return
    }
    Task { @MainActor in
      do {
        result(try await self.perform(call))
      } catch {
        result(FlutterError(code: "cloudkit", message: error.localizedDescription, details: nil))
      }
    }
  }

  public func application(
    _ application: UIApplication,
    didReceiveRemoteNotification userInfo: [AnyHashable: Any],
    fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
  ) -> Bool {
    guard let notification = CKNotification(fromRemoteNotificationDictionary: userInfo),
          notification.subscriptionID == Self.subscriptionID else {
      return false
    }
    // Dart fetches and applies the changes before answering.
    channel.invokeMethod("remoteChange", arguments: nil) { reply in
      completionHandler(reply is FlutterError ? .failed : .newData)
    }
    return true
  }
}

@available(iOS 15.0, *)
@MainActor
extension CloudKitSyncPlugin {
  private func perform(_ call: FlutterMethodCall) async throws -> Any? {
    switch call.method {
    case "accountStatus":
      return try await accountStatus()
    case "identity":
      let userID = try await container.userRecordID()
      return [
        "userId": userID.recordName,
        "deviceId": UIDevice.current.identifierForVendor?.uuidString ?? "",
      ]
    case "subscribe":
      try await subscribe()
      return nil
    case "save":
      try await save(call.arguments as? [[String: Any]] ?? [])
      return nil
    case "fetchChanges":
      return try await fetchChanges(since: call.arguments as? String)
    default:
      return nil
    }
  }

  private func accountStatus() async throws -> String {
    switch try await container.accountStatus() {
    case .available: return "available"
    case .noAccount: return "noAccount"
    case .restricted: return "restricted"
    case .temporarilyUnavailable: return "temporarilyUnavailable"
    default: return "unknown"
    }
  }

  private func subscribe() async throws {
    if defaults.bool(forKey: subscribedKey) { return }
    let subscription = CKDatabaseSubscription(subscriptionID: Self.subscriptionID)
    let info = CKSubscription.NotificationInfo()
    info.shouldSendContentAvailable = true // silent push, no banner
    subscription.notificationInfo = info
    _ = try await database.save(subscription)
    defaults.set(true, forKey: subscribedKey)
  }

  private func ensureZone() async throws {
    if defaults.bool(forKey: zoneReadyKey) { return }
    _ = try await database.save(CKRecordZone(zoneID: zoneID))
    defaults.set(true, forKey: zoneReadyKey)
  }

  /// Saves records of the form {type, name, fields}, overwriting what the
  /// server has. Dart serializes uploads, so the last save always wins.
  private func save(_ items: [[String: Any]]) async throws {
    let records = items.compactMap(makeRecord)
    try await withZoneRecovery {
      try await self.ensureZone()
      // CloudKit accepts at most 400 records per request.
      for start in stride(from: 0, to: records.count, by: 400) {
        let batch = Array(records[start..<min(start + 400, records.count)])
        let (saveResults, _) = try await self.database.modifyRecords(
          saving: batch, deleting: [], savePolicy: .allKeys, atomically: false)
        for (_, result) in saveResults {
          if case .failure(let error) = result { throw error }
        }
      }
    }
  }

  /// Returns every record changed since `token` and a new token to pass next
  /// time. Dart stores the token only after it has applied the records.
  private func fetchChanges(since token: String?) async throws -> [String: Any] {
    try await withZoneRecovery {
      try await self.ensureZone()
      let changes: (records: [[String: Any]], token: CKServerChangeToken?)
      do {
        changes = try await self.fetchAll(since: self.decodeToken(token))
      } catch let error as CKError where error.code == .changeTokenExpired {
        changes = try await self.fetchAll(since: nil)
      }
      return ["records": changes.records, "token": self.encodeToken(changes.token) as Any]
    }
  }

  private func fetchAll(since token: CKServerChangeToken?) async throws
    -> (records: [[String: Any]], token: CKServerChangeToken?)
  {
    var records: [[String: Any]] = []
    var token = token
    var moreComing = true
    while moreComing {
      let changes = try await database.recordZoneChanges(inZoneWith: zoneID, since: token)
      for (_, result) in changes.modificationResultsByID {
        if case .success(let modification) = result {
          records.append(encode(modification.record))
        }
      }
      token = changes.changeToken
      moreComing = changes.moreComing
    }
    return (records, token)
  }

  /// Recreates the zone once if the user deleted this app's iCloud data.
  private func withZoneRecovery<T>(_ body: () async throws -> T) async throws -> T {
    do {
      return try await body()
    } catch let error as CKError where error.isZoneMissing {
      defaults.removeObject(forKey: zoneReadyKey)
      return try await body()
    }
  }

  private func makeRecord(_ item: [String: Any]) -> CKRecord? {
    guard let type = item["type"] as? String,
          let name = item["name"] as? String,
          let fields = item["fields"] as? [String: Any] else {
      return nil
    }
    let record = CKRecord(recordType: type, recordID: CKRecord.ID(recordName: name, zoneID: zoneID))
    for (key, value) in fields {
      record[key] = value as? CKRecordValue
    }
    return record
  }

  private func encode(_ record: CKRecord) -> [String: Any] {
    var fields: [String: Any] = [:]
    for key in record.allKeys() {
      if let value = record[key] as? String {
        fields[key] = value
      } else if let value = record[key] as? NSNumber {
        fields[key] = value
      }
    }
    return ["type": record.recordType, "fields": fields]
  }

  private func encodeToken(_ token: CKServerChangeToken?) -> String? {
    guard let token,
          let data = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true) else {
      return nil
    }
    return data.base64EncodedString()
  }

  private func decodeToken(_ string: String?) -> CKServerChangeToken? {
    guard let string, let data = Data(base64Encoded: string) else { return nil }
    return try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data)
  }
}

private extension CKError {
  var isZoneMissing: Bool {
    if code == .zoneNotFound || code == .userDeletedZone { return true }
    return partialErrorsByItemID?.values.contains { ($0 as? CKError)?.isZoneMissing == true } ?? false
  }
}
