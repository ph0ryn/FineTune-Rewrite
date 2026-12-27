/// Device direction shared by priority, visibility, default selection, and UI sections.
public enum AudioDeviceScope: String, Codable, Sendable, CaseIterable {
  case output, input
}

/// Deterministic device-priority selection shared by output and input routing policies.
public enum DevicePrioritySelection {
  public static func highestPriority(availableUIDs: [String], priorityOrder: [String]) -> String? {
    let available = Set(availableUIDs)
    return priorityOrder.first(where: available.contains) ?? availableUIDs.first
  }
}
