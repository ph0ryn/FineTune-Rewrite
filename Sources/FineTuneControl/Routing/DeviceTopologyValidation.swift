import FineTuneDomain

/// Shared UID topology validation and error helpers for output/input device policy controllers.
enum DeviceTopologyValidation {
  static func validate(
    availableUIDs: [String], subsets: [Set<String>],
    disjointPair: (Set<String>, Set<String>)? = nil,
    stage: String, label: String
  ) -> Result<Set<String>, AudioRouteFailure> {
    let current = Set(availableUIDs)
    guard current.count == availableUIDs.count, !current.contains(""),
      subsets.allSatisfy({ $0.isSubset(of: current) }),
      disjointPair.map({ $0.0.isDisjoint(with: $0.1) }) ?? true
    else {
      return .failure(
        AudioRouteFailure(
          kind: .bindingChanged, stage: stage,
          message: "\(label) observation contains invalid or inconsistent UID bindings."))
    }
    return .success(current)
  }
}
