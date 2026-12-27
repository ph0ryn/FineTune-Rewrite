import Foundation

/// MainActor-isolated FIFO async serialization gate with task-cancellation support.
@MainActor
final class AsyncSerialGate {
  private var locked = false
  private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []

  func acquire(onCancel: () -> any Error) async throws {
    while locked {
      guard !Task.isCancelled else { throw onCancel() }
      let waiterID = UUID()
      await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
          if !locked || Task.isCancelled {
            continuation.resume()
          } else {
            waiters.append((id: waiterID, continuation: continuation))
          }
        }
      } onCancel: {
        Task { @MainActor [weak self] in
          self?.cancelWaiter(waiterID)
        }
      }
    }
    guard !Task.isCancelled else {
      wakeNextIfIdle()
      throw onCancel()
    }
    locked = true
  }

  func release() {
    locked = false
    wakeNextIfIdle()
  }

  private func cancelWaiter(_ id: UUID) {
    guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
    waiters.remove(at: index).continuation.resume()
  }

  private func wakeNextIfIdle() {
    guard !locked, !waiters.isEmpty else { return }
    waiters.removeFirst().continuation.resume()
  }
}
