import AppKit
import FineTuneControl
import FineTuneDomain
import Foundation
import NativeAudio
import Testing

@testable import FineTunePlatform

@Suite("Native audio factory boundary")
struct NativeAudioRoutingRuntimeTests {
  private func request(_ intent: AudioCaptureIntent, app: String = "fixture.app")
    -> AudioRouteRequest
  {
    AudioRouteRequest(
      key: AudioRouteKey(appIdentifier: app, deviceUID: "fixture-output", generation: 1),
      processRevision: 17,
      initialState: AudioOutputState(
        revision: 1, effectiveGain: 0.25, isMuted: false, processing: TapInitialState()),
      captureIntent: intent)
  }

  @Test @MainActor
  func constructionAndMissingIntentNeverResolveOrAcquire() async {
    var resolutions = 0
    let runtime = NativeAudioRoutingRuntime(resolveApp: { identifier, _ in
      resolutions += 1
      throw AudioAppObservationResolutionError.unavailable(identifier)
    })
    #expect(resolutions == 0)
    for intent in [AudioCaptureIntent.none, .userInitiated(sessionID: 0)] {
      do {
        _ = try await runtime.prepare(request(intent))
        Issue.record("Capture without an explicit nonzero session was accepted")
      } catch let error as AudioRouteFailure {
        #expect(error.kind == .captureNotRequested)
      } catch {
        Issue.record("Unexpected error: \(error)")
      }
    }
    #expect(resolutions == 0)
  }

  @Test @MainActor
  func unavailableSnapshotStopsBeforeTheNativeBoundary() async {
    var resolutions = 0
    let runtime = NativeAudioRoutingRuntime(resolveApp: { identifier, revision in
      resolutions += 1
      #expect(identifier == "fixture.app")
      #expect(revision == 17)
      throw AudioAppObservationResolutionError.unavailable(identifier)
    })
    do {
      _ = try await runtime.prepare(request(.userInitiated(sessionID: 7)))
      Issue.record("An unavailable app group was accepted")
    } catch let error as AudioRouteFailure {
      #expect(error.kind == .bindingChanged)
      #expect(error.stage == "resolveProcess")
    } catch {
      Issue.record("Unexpected error: \(error)")
    }
    #expect(resolutions == 1)
  }

  @Test @MainActor
  func emptyProcessGroupInvalidatesTheBindingBeforeNativePreparation() async {
    let runtime = NativeAudioRoutingRuntime(resolveApp: { identifier, _ in
      AudioApp(
        id: 101, processBindings: [], name: identifier, icon: NSImage(), bundleID: identifier)
    })
    do {
      _ = try await runtime.prepare(request(.userInitiated(sessionID: 7)))
      Issue.record("An empty process group was accepted")
    } catch let error as AudioRouteFailure {
      #expect(error.kind == .bindingChanged)
      #expect(error.stage == "resolveProcess")
    } catch {
      Issue.record("Unexpected error: \(error)")
    }
  }

  @Test @MainActor
  func concurrentPreparationsAreSerializedAndCancelledWaitersSkipNative() async {
    let probe = SerialPrepareProbe()
    let runtime = NativeAudioRoutingRuntime(
      resolveApp: { identifier, _ in
        AudioApp(
          id: 101, processBindings: [.init(objectID: 501, pid: 201)], name: identifier,
          icon: NSImage(),
          bundleID: identifier, isHelperBacked: true)
      },
      retirementPool: .shared,
      cleanupOwnerID: UUID(),
      executePrepare: { request, bindings, _, _, _ in
        #expect(bindings == [.init(objectID: 501, pid: 201)])
        return await probe.run(app: request.key.appIdentifier)
      }
    )

    let first = Task {
      do {
        _ = try await runtime.prepare(request(.userInitiated(sessionID: 7), app: "app.one"))
        return AudioRouteFailureKind?.none
      } catch let failure as AudioRouteFailure {
        return failure.kind
      } catch {
        return AudioRouteFailureKind?.none
      }
    }
    await probe.waitUntilStarted("app.one")

    let cancelled = Task {
      do {
        _ = try await runtime.prepare(request(.userInitiated(sessionID: 7), app: "app.two"))
        return AudioRouteFailureKind?.none
      } catch let failure as AudioRouteFailure {
        return failure.kind
      } catch {
        return AudioRouteFailureKind?.none
      }
    }
    let third = Task {
      do {
        _ = try await runtime.prepare(request(.userInitiated(sessionID: 7), app: "app.three"))
        return AudioRouteFailureKind?.none
      } catch let failure as AudioRouteFailure {
        return failure.kind
      } catch {
        return AudioRouteFailureKind?.none
      }
    }
    // Yield so both queued tasks enter the preparation waiter queue while app.one holds the slot.
    await Task.yield()
    await Task.yield()
    #expect(await probe.startedApps == ["app.one"])

    cancelled.cancel()
    let cancelledResult = await cancelled.value
    #expect(cancelledResult == .cancelled)

    await probe.release("app.one")
    await probe.waitUntilStarted("app.three")
    await probe.release("app.three")

    #expect(await first.value == .bindingChanged)
    #expect(await third.value == .bindingChanged)
    #expect(await probe.startedApps == ["app.one", "app.three"])
    #expect(await probe.maxConcurrent == 1)
  }

  @Test @MainActor
  func staleBindingStopsBeforeTheNativeBoundary() async {
    let runtime = NativeAudioRoutingRuntime(resolveApp: { identifier, _ in
      throw AudioAppObservationResolutionError.bindingChanged(identifier)
    })
    do {
      _ = try await runtime.prepare(request(.userInitiated(sessionID: 7)))
      Issue.record("A stale app group was accepted")
    } catch let error as AudioRouteFailure {
      #expect(error.kind == .bindingChanged)
    } catch {
      Issue.record("Unexpected error: \(error)")
    }
  }
}

actor SerialPrepareProbe {
  private var inFlight = 0
  private(set) var maxConcurrent = 0
  private(set) var startedApps: [String] = []
  private var startWaiters: [String: CheckedContinuation<Void, Never>] = [:]
  private var gates: [String: CheckedContinuation<Void, Never>] = [:]
  private var preReleased: Set<String> = []

  func run(app: String) async -> NativePreparationPacket {
    inFlight += 1
    if inFlight > maxConcurrent { maxConcurrent = inFlight }
    startedApps.append(app)
    startWaiters.removeValue(forKey: app)?.resume()
    if preReleased.remove(app) == nil {
      await withCheckedContinuation { continuation in
        gates[app] = continuation
      }
    }
    inFlight -= 1
    return NativePreparationPacket(
      result: FT_NATIVE_FAILED,
      pointer: nil,
      snapshot: FTNativeRouteSnapshot(),
      failure: FTNativeError(
        kind: FT_NATIVE_BINDING_CHANGED, operation: FT_NATIVE_CREATE_TAP,
        code: Int32(FT_NATIVE_TAP_NOT_FOUND)),
      invalidation: nil)
  }

  func waitUntilStarted(_ app: String) async {
    if startedApps.contains(app) { return }
    await withCheckedContinuation { continuation in
      startWaiters[app] = continuation
    }
  }

  func release(_ app: String) {
    if let gate = gates.removeValue(forKey: app) {
      gate.resume()
    } else {
      preReleased.insert(app)
    }
  }
}
