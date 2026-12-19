import Foundation

struct RemoteSession: Codable, Hashable, Identifiable {
  let id: Int64
  let name: String
  var touchPaging: Bool? = nil
  var directory: String? = nil
  var managedInstance: String? = nil
  var agentContextVersion: Int? = nil
  var uploadVersion: Int? = nil
  // Optional list metadata. Keep unknown wire values decodable for older/newer agents.
  var activity: String? = nil
  var activitySample: String? = nil

  enum ActivitySignal: String { case running, waiting, idle, observing }
  var activitySignal: ActivitySignal? { activity.flatMap(ActivitySignal.init) }
}
