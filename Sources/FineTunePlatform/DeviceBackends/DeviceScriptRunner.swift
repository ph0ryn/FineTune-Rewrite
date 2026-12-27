import Foundation

public struct DeviceScriptResult: Equatable, Sendable {
  public let status: Int32
  /// Both stdout and stderr are drained through one pipe, including diagnostics on nonzero exit.
  public let output: String

  public init(status: Int32, output: String) {
    self.status = status
    self.output = output
  }
}

public protocol DeviceScriptRunning: Sendable {
  func run(script: String) async throws -> DeviceScriptResult
  /// Complete earlier issued scripts before performing the synchronous termination restore.
  func runBlocking(script: String) throws -> DeviceScriptResult
}

/// Explicit public-command host. Construction never starts a process or requests permission.
/// The queue serializes complete executions, not just Process.run(), so old writes cannot overtake.
public final class SystemDeviceScriptRunner: DeviceScriptRunning, Sendable {
  private let queue = DispatchQueue(label: "com.finetune-rewrite.alert-script", qos: .utility)

  public init() {}

  public func run(script: String) async throws -> DeviceScriptResult {
    let execution = ScriptExecution()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        queue.async {
          continuation.resume(with: Result { try execution.run(script: script) })
        }
      }
    } onCancel: {
      execution.cancel()
    }
  }

  /// The AppKit termination turn cannot await. This queue completes the child process
  /// independently of the MainActor, including any cancelled write already in flight.
  public func runBlocking(script: String) throws -> DeviceScriptResult {
    try queue.sync { try ScriptExecution().run(script: script) }
  }
}

/// Only cancellation state and the owned child reference cross threads; all are under this lock.
private final class ScriptExecution: @unchecked Sendable {
  private let lock = NSLock()
  private var cancelled = false
  private var process: Process?

  func run(script: String) throws -> DeviceScriptResult {
    let child = Process()
    let output = Pipe()
    child.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    child.arguments = ["-e", script]
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = output
    child.standardError = output
    defer { finish() }
    do {
      try prepare(child)
      try child.run()
      didStart()
      // A single stream avoids the stdout/stderr pipe-backpressure deadlock.
      let data = try output.fileHandleForReading.readToEnd() ?? Data()
      child.waitUntilExit()
      try checkCancellation()
      return DeviceScriptResult(
        status: child.terminationStatus, output: String(decoding: data, as: UTF8.self))
    } catch {
      if child.isRunning {
        child.terminate()
        child.waitUntilExit()
      }
      throw error
    }
  }

  private func prepare(_ process: Process) throws {
    lock.lock()
    defer { lock.unlock() }
    guard !cancelled else { throw CancellationError() }
    self.process = process
  }

  private func didStart() {
    lock.lock()
    defer { lock.unlock() }
    if cancelled, let process, process.isRunning { process.terminate() }
  }

  func cancel() {
    lock.lock()
    defer { lock.unlock() }
    cancelled = true
    if let process, process.isRunning { process.terminate() }
  }

  private func checkCancellation() throws {
    lock.lock()
    defer { lock.unlock() }
    if cancelled { throw CancellationError() }
  }

  private func finish() {
    lock.lock()
    defer { lock.unlock() }
    process = nil
  }
}
