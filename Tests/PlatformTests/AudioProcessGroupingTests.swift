import AppKit
import AudioToolbox
import Testing

@testable import FineTunePlatform

@Suite("Audio process owner grouping")
@MainActor
struct AudioProcessGroupingTests {
  @Test("Fixture revision stays zero; persistence preserves exact spelling")
  func processRevisionContract() {
    let fixture = AudioApp(
      id: 10, processBindings: [.init(objectID: 20, pid: 10)], name: "Display Name",
      icon: NSImage(), bundleID: "Com.Player")
    #expect(fixture.processRevision == 0)
    #expect(fixture.persistenceIdentifier == "Com.Player")
    let observed = AudioApp(
      id: 10, processBindings: [.init(objectID: 20, pid: 10), .init(objectID: 21, pid: 10)],
      name: "Display Name", icon: NSImage(),
      bundleID: "Com.Player", processRevision: 7)
    #expect(observed.processRevision == 7)
    #expect(
      AudioApp(id: 11, processBindings: [], name: "Exact Case", icon: NSImage(), bundleID: nil)
        .persistenceIdentifier == "name:Exact Case")
  }

  @Test("Unobserved resolution and constructor IO are rejected independently")
  func coldAndUnobserved() {
    let source = ProcessObservationFixture()
    #expect(source.inventory.reads == 0)
    #expect(source.metadata.reads == 0)
    #expect(source.observer.registrations.isEmpty)
    #expect(source.clock.schedules == 0)
    #expect(source.monitor.observation.health == .notStarted)
    #expect(throws: AudioAppObservationResolutionError.unavailable("Com.Player")) {
      try source.monitor.resolveApp(identifier: "Com.Player", processRevision: 7)
    }
  }

  @Test(
    "AppKit's documented no-PID application does not reject an unrelated HAL process frame",
    arguments: [false, true])
  func noPIDWorkspaceEntryDoesNotRejectFrame(running: Bool) throws {
    let source = ProcessObservationFixture()
    // Minimized read-only OS sample: a .app/accessory workspace entry had PID -1 while
    // HAL object 99/PID 884 was valid and inactive. `true` is controlled test activity,
    // not evidence of live playback. Display metadata is anonymized.
    source.metadata.apps = [
      observationApp(pid: -1, name: "Unbound App", bundle: "Com.Unbound"),
      observationApp(pid: 884),
    ]
    source.inventory.processes = [observationProcess(99, pid: 884, running: running)]

    source.monitor.refresh()

    #expect(source.monitor.observation.health == .healthy)
    #expect(source.monitor.lastError == nil)
    #expect(source.monitor.activeApps.count == (running ? 1 : 0))
    if running {
      let app = try #require(source.monitor.activeApps.only)
      #expect(app.id == 884)
      #expect(app.processBindings.map(\.objectID) == [99])
      #expect(app.processRevision > 0)
      #expect(
        try source.monitor.resolveApp(
          identifier: "Com.Player", processRevision: app.processRevision
        ).processBindings.map(\.objectID) == [99])
    }
  }

  @Test("Malformed and duplicate process-bearing application metadata still fail closed")
  func invalidApplicationMetadataStillFailsClosed() throws {
    let source = ProcessObservationFixture()
    source.monitor.refresh()
    let good = try #require(source.monitor.activeApps.only)
    let malformed = [
      [observationApp(), observationApp(pid: 0)],
      [observationApp(), observationApp(pid: -2)],
      [observationApp(), observationApp(name: "Conflicting App", bundle: "Com.Other")],
    ]
    for apps in malformed {
      source.metadata.apps = apps
      source.monitor.refresh()
      #expect(
        source.monitor.observation.health
          == .failed("Application metadata has an invalid or duplicate process identity."))
      #expect(source.monitor.activeApps.only?.processBindings == good.processBindings)
      #expect(source.monitor.activeApps.only?.processRevision == good.processRevision)
      #expect(throws: AudioAppObservationResolutionError.unavailable(good.persistenceIdentifier)) {
        try source.monitor.resolveApp(
          identifier: good.persistenceIdentifier, processRevision: good.processRevision)
      }
    }
  }

  @Test("AppKit's no-PID sentinel never legitimizes an invalid HAL process binding")
  func invalidHALBindingStillFailsClosed() throws {
    let source = ProcessObservationFixture()
    source.monitor.refresh()
    let good = try #require(source.monitor.activeApps.only)
    for process in [
      observationProcess(11, pid: -1), observationProcess(0, pid: 101),
      observationProcess(10, pid: 101),
    ] {
      source.inventory.processes = [observationProcess(10, pid: 100), process]
      source.monitor.refresh()
      #expect(source.monitor.lastError != nil)
      #expect(source.monitor.activeApps.only?.processBindings == good.processBindings)
      #expect(source.monitor.activeApps.only?.processRevision == good.processRevision)
      #expect(throws: AudioAppObservationResolutionError.unavailable(good.persistenceIdentifier)) {
        try source.monitor.resolveApp(
          identifier: good.persistenceIdentifier, processRevision: good.processRevision)
      }
    }
  }

  @Test("Chrome/Electron parent fallback and WebKit responsibility share owner metadata")
  func ownerProjection() throws {
    for (name, responsible) in [("Chrome", false), ("Electron", false), ("WebKit", true)] {
      let source = ProcessObservationFixture()
      source.metadata.apps = [observationApp(pid: 100, name: name, bundle: "Com.Owner")]
      source.inventory.processes = [
        observationProcess(42, pid: 200), observationProcess(41, pid: 201),
        observationProcess(42, pid: 200),
      ]
      if responsible {
        source.metadata.responsibility = [200: 100, 201: 100]
      } else {
        source.metadata.parents = [200: 100, 201: 100]
      }
      source.monitor.refresh()
      let app = try #require(source.monitor.activeApps.only)
      #expect(app.id == 100)
      #expect(app.name == name)
      #expect(app.bundleID == "Com.Owner")
      #expect(
        app.processBindings == [.init(objectID: 41, pid: 201), .init(objectID: 42, pid: 200)])
      #expect(app.isHelperBacked)
      #expect(app.processRevision > 0)
    }
  }

  @Test("Instances sharing a saved identity expose one complete, stable capture group")
  func simultaneousInstancesShareRoute() throws {
    let source = ProcessObservationFixture()
    source.metadata.apps = [
      observationApp(pid: 100, name: "Idle Player"),
      observationApp(pid: 101, name: "Player"),
      observationApp(pid: 102, name: "Other Player"),
      observationApp(pid: 103, name: "Unrelated", bundle: "Com.Other"),
    ]
    source.metadata.parents = [201: 102]
    source.inventory.processes = [
      observationProcess(13, pid: 201), observationProcess(12, pid: 101),
      observationProcess(11, pid: 100, running: false), observationProcess(14, pid: 103),
    ]
    source.monitor.refresh()
    #expect(source.monitor.activeApps.count == 2)
    #expect(source.monitor.observation.presentApps.count == 2)
    let first = try #require(source.monitor.activeApps.first { $0.bundleID == "Com.Player" })
    #expect(first.id == 101 && first.name == "Player")
    #expect(
      first.processBindings == [
        .init(objectID: 11, pid: 100), .init(objectID: 12, pid: 101), .init(objectID: 13, pid: 201),
      ])
    #expect(first.isHelperBacked)
    source.inventory.processes.reverse()
    source.metadata.apps.reverse()
    source.monitor.refresh()
    let resolved = try source.monitor.resolveApp(
      identifier: "Com.Player", processRevision: first.processRevision)
    #expect(resolved.processBindings == first.processBindings)
    source.inventory.processes.removeAll { $0.pid == 201 }
    source.monitor.refresh()
    let updated = try #require(source.monitor.activeApps.first { $0.bundleID == "Com.Player" })
    #expect(updated.processRevision != first.processRevision)
    #expect(updated.processBindings.map(\.objectID) == [11, 12] && !updated.isHelperBacked)
  }

  @Test("Two idle instances keep their full membership when the first one starts")
  func idleInstancesSharePrewarm() throws {
    let source = ProcessObservationFixture()
    source.metadata.apps = [observationApp(pid: 100), observationApp(pid: 101)]
    source.inventory.processes = [
      observationProcess(12, pid: 101, running: false),
      observationProcess(11, pid: 100, running: false),
    ]
    source.monitor.refresh()
    let idle = try #require(source.monitor.observation.presentApps.only)
    #expect(idle.processBindings.map(\.objectID) == [11, 12] && !idle.isRunning)
    source.inventory.processes[1] = observationProcess(11, pid: 100)
    source.monitor.refresh()
    let active = try #require(source.monitor.activeApps.only)
    #expect(active.processBindings.map(\.objectID) == [11, 12])
    #expect(active.processRevision == idle.processRevision)
  }

  @Test("Helper enumeration order does not change a nameless owner's identity")
  func helperOrderDoesNotRenameOwner() throws {
    let source = ProcessObservationFixture()
    source.metadata.apps = [
      ProcessApplicationMetadata(
        pid: 100, name: nil, bundleID: nil, icon: NSImage(), isApplication: true)
    ]
    source.metadata.responsibility = [200: 100, 201: 100]
    source.metadata.names = [200: "Helper A", 201: "Helper B"]
    source.inventory.processes = [
      observationProcess(41, pid: 200), observationProcess(42, pid: 201),
    ]
    source.monitor.refresh()
    let first = try #require(source.monitor.activeApps.only)
    source.inventory.processes = [
      observationProcess(42, pid: 201), observationProcess(41, pid: 200),
    ]
    source.monitor.refresh()
    let second = try #require(source.monitor.activeApps.only)
    #expect(first.persistenceIdentifier == second.persistenceIdentifier)
    #expect(first.processRevision == second.processRevision)
  }

  @Test("Helpers of a bundleless owner cannot override its saved identity")
  func bundlelessOwnerUsesNameIdentityForAllHelpers() throws {
    let source = ProcessObservationFixture()
    source.metadata.apps = [observationApp(pid: 100, bundle: nil)]
    source.metadata.responsibility = [200: 100, 201: 100]
    source.inventory.processes = [
      observationProcess(41, pid: 200, bundle: "Com.HelperA"),
      observationProcess(42, pid: 201, bundle: "Com.HelperB"),
    ]
    source.monitor.refresh()
    let app = try #require(source.monitor.activeApps.only)
    #expect(app.id == 100)
    #expect(app.bundleID == nil)
    #expect(app.persistenceIdentifier == "name:Player")
    #expect(app.processBindings.map(\.objectID) == [41, 42])
    #expect(source.monitor.observation.health == .healthy)
  }

  @Test("Self, own helpers, original daemons and nonrunning objects never enter grouped apps")
  func exclusions() {
    let source = ProcessObservationFixture()
    source.metadata.apps = [
      observationApp(pid: 100), observationApp(pid: 999, name: "Self", bundle: "Com.Self"),
    ]
    source.metadata.responsibility = [998: 999]
    source.inventory.processes = [
      observationProcess(1, pid: 999), observationProcess(2, pid: 998),
      observationProcess(3, pid: 666, bundle: "com.apple.siri.agent"),
      observationProcess(4, pid: 777, running: false), observationProcess(5, pid: 100),
    ]
    source.monitor.refresh()
    #expect(source.monitor.activeApps.map(\.id) == [100])
    #expect(source.monitor.activeApps.first?.processBindings.map(\.objectID) == [5])
  }

  @Test("Cycle and invalid responsibility answers fall back without inventing a main owner")
  func unresolvedAndInvalidResponsibility() throws {
    let source = ProcessObservationFixture()
    source.inventory.processes = [observationProcess(41, pid: 200, bundle: "Com.Unresolved")]
    source.metadata.names = [200: "Unresolved Helper"]
    source.metadata.parents = [200: 201, 201: 200]
    source.metadata.responsibility = [200: -1]
    source.monitor.refresh()
    let unresolved = try #require(source.monitor.activeApps.only)
    #expect(unresolved.id == 200)
    #expect(unresolved.bundleID == "Com.Unresolved")
    #expect(!unresolved.isHelperBacked)
    #expect(source.metadata.parentReads <= 3)
    source.metadata.apps = [observationApp(pid: 100)]
    source.metadata.parents = [200: 100]
    for invalid in [pid_t(0), -1, 200] {
      source.metadata.responsibility = [200: invalid]
      source.monitor.refresh()
      #expect(source.monitor.activeApps.only?.id == 100)
    }
  }

  @Test("Only identity, normalized membership or main binding changes advance process revision")
  func revisions() throws {
    let source = ProcessObservationFixture()
    source.monitor.refresh()
    let first = try #require(source.monitor.activeApps.only)
    let firstObservation = source.monitor.observation.revision
    source.metadata.apps = [observationApp(pid: 100, name: "Display Rename", icon: NSImage())]
    source.inventory.processes = [
      observationProcess(10, pid: 100), observationProcess(10, pid: 100),
    ]
    source.monitor.refresh()
    #expect(source.monitor.activeApps.only?.processRevision == first.processRevision)
    #expect(source.monitor.observation.revision > firstObservation)
    source.inventory.processes.append(observationProcess(11, pid: 100))
    source.monitor.refresh()
    let members = try #require(source.monitor.activeApps.only)
    #expect(members.processRevision != first.processRevision)
    source.metadata.apps = [observationApp(pid: 100, name: "First", bundle: nil)]
    source.monitor.refresh()
    let fallback = try #require(source.monitor.activeApps.only)
    source.metadata.apps = [observationApp(pid: 100, name: "Second", bundle: nil)]
    source.monitor.refresh()
    #expect(source.monitor.activeApps.only?.persistenceIdentifier == "name:Second")
    #expect(source.monitor.activeApps.only?.processRevision != fallback.processRevision)
  }

  @Test("Read and metadata failure retain last good; valid empty is a different observation")
  func failureAndEmpty() {
    let source = ProcessObservationFixture()
    source.monitor.refresh()
    let previous = source.monitor.activeApps
    source.inventory.failure = ObservationTestError.reader
    source.monitor.refresh()
    #expect(source.monitor.activeApps.map(\.id) == previous.map(\.id))
    #expect(source.monitor.lastError != nil)
    if case .failed = source.monitor.observation.health {
    } else {
      Issue.record("Read failure was called healthy")
    }
    source.inventory.failure = nil
    source.metadata.failure = ObservationTestError.metadata
    source.monitor.refresh()
    #expect(source.monitor.activeApps.map(\.id) == previous.map(\.id))
    if case .failed = source.monitor.observation.health {
    } else {
      Issue.record("Metadata failure was called healthy")
    }
    source.metadata.failure = nil
    source.inventory.processes = []
    source.monitor.refresh()
    #expect(source.monitor.activeApps.isEmpty)
    #expect(source.monitor.observation.health == .healthy)
  }

  @Test("Exact current resolution rejects spelling, stale binding and failed observations")
  func exactResolution() throws {
    let source = ProcessObservationFixture()
    source.monitor.refresh()
    let app = try #require(source.monitor.activeApps.only)
    #expect(
      try source.monitor.resolveApp(identifier: "Com.Player", processRevision: app.processRevision)
        .id == 100)
    #expect(throws: AudioAppObservationResolutionError.unavailable("com.player")) {
      try source.monitor.resolveApp(identifier: "com.player", processRevision: app.processRevision)
    }
    source.inventory.processes.append(observationProcess(11, pid: 100))
    source.monitor.refresh()
    #expect(throws: AudioAppObservationResolutionError.bindingChanged("Com.Player")) {
      try source.monitor.resolveApp(identifier: "Com.Player", processRevision: app.processRevision)
    }
    source.inventory.failure = ObservationTestError.reader
    source.monitor.refresh()
    #expect(throws: AudioAppObservationResolutionError.unavailable("Com.Player")) {
      try source.monitor.resolveApp(
        identifier: "Com.Player", processRevision: source.monitor.activeApps[0].processRevision)
    }
  }

  @Test("Unchanged unresolved metadata does not fabricate a new observation on each safety poll")
  func unchangedFallbackObservation() {
    let source = ProcessObservationFixture()
    source.metadata.apps = []
    source.metadata.names = [100: "CLI Player"]
    source.monitor.refresh()
    let revision = source.monitor.observation.revision
    let binding = source.monitor.activeApps.first?.processRevision
    source.monitor.refresh()
    #expect(source.monitor.observation.revision == revision)
    #expect(source.monitor.activeApps.first?.processRevision == binding)
  }

  @Test("Reusing a HAL object for a different helper of the same app expires the old binding")
  func helperBindingChange() throws {
    let source = ProcessObservationFixture()
    source.metadata.parents = [200: 100, 201: 100]
    source.inventory.processes = [observationProcess(10, pid: 200)]
    source.monitor.refresh()
    let old = try #require(source.monitor.activeApps.only)
    source.inventory.processes = [observationProcess(10, pid: 201)]
    source.monitor.refresh()
    let replacement = try #require(source.monitor.activeApps.only)
    #expect(replacement.id == old.id)
    #expect(replacement.processBindings == [.init(objectID: 10, pid: 201)])
    #expect(replacement.processRevision != old.processRevision)
    #expect(throws: AudioAppObservationResolutionError.bindingChanged(old.persistenceIdentifier)) {
      try source.monitor.resolveApp(
        identifier: old.persistenceIdentifier, processRevision: old.processRevision)
    }
  }

  @Test("A new main PID is a new process binding even with the same saved identity and raw member")
  func mainBindingChange() throws {
    let source = ProcessObservationFixture()
    source.inventory.processes = [observationProcess(10, pid: 200)]
    source.metadata.parents = [200: 100]
    source.monitor.refresh()
    let old = try #require(source.monitor.activeApps.only)
    source.metadata.apps = [observationApp(pid: 101)]
    source.metadata.parents = [200: 101]
    source.monitor.refresh()
    let new = try #require(source.monitor.activeApps.only)
    #expect(new.persistenceIdentifier == old.persistenceIdentifier)
    #expect(new.id == 101)
    #expect(new.processBindings == old.processBindings)
    #expect(new.processRevision != old.processRevision)
  }

  @Test(
    "Public self-parent fallback and daemon executable names are excluded without private lookup")
  func publicSelfAndDaemonName() {
    let source = ProcessObservationFixture()
    source.metadata.apps.append(observationApp(pid: 999, name: "Self", bundle: "Com.Self"))
    source.metadata.parents = [200: 999]
    source.metadata.names = [300: "COREAUDIOD"]
    source.inventory.processes = [
      observationProcess(10, pid: 100), observationProcess(20, pid: 200),
      observationProcess(30, pid: 300),
    ]
    source.monitor.refresh()
    #expect(source.monitor.activeApps.map(\.id) == [100])
  }

  @Test("A PID notification rebinds a reused helper object even when playback stays active")
  func runningHelperReplacement() async throws {
    let source = ProcessObservationFixture()
    source.metadata.parents = [200: 100, 201: 100]
    source.inventory.processes = [
      observationProcess(10, pid: 200), observationProcess(20, pid: 100),
    ]
    source.monitor.start()
    defer { source.monitor.stop() }
    let old = try #require(source.monitor.activeApps.only)
    source.inventory.partialReads.removeAll()
    source.inventory.processes[0] = observationProcess(10, pid: 201)
    let index = try #require(
      source.observer.registrations.firstIndex {
        $0.object == 10 && $0.selector == kAudioProcessPropertyPID
      })
    source.observer.callbacks[index]()
    await drainNotifications()
    #expect(source.inventory.partialReads == [[10]])
    let new = try #require(source.monitor.activeApps.only)
    #expect(new.processRevision != old.processRevision)
    #expect(new.processBindings == [.init(objectID: 10, pid: 201), .init(objectID: 20, pid: 100)])
  }

  @Test("A burst of running notifications reads only the affected process once")
  func runningBurst() async throws {
    let source = ProcessObservationFixture()
    source.metadata.apps.append(observationApp(pid: 200, name: "Other", bundle: "Com.Other"))
    source.inventory.processes = [
      observationProcess(10, pid: 100), observationProcess(20, pid: 200),
    ]
    source.monitor.start()
    source.inventory.partialReads.removeAll()
    let reads = source.inventory.reads
    let index = try #require(
      source.observer.registrations.firstIndex {
        $0.object == 10 && $0.selector == kAudioProcessPropertyIsRunningOutput
      })
    source.inventory.processes[0] = observationProcess(10, pid: 100, running: false)
    for _ in 0..<100 { source.observer.callbacks[index]() }
    await drainNotifications()
    #expect(source.inventory.reads == reads)
    #expect(source.inventory.partialReads == [[10]])
    #expect(source.monitor.activeApps.map(\.id) == [200])
    source.monitor.stop()
  }

  @Test("Process churn does not query unchanged clients, including after listener registration")
  func processChurn() async throws {
    let source = ProcessObservationFixture()
    source.metadata.apps.append(observationApp(pid: 200, name: "Other", bundle: "Com.Other"))
    source.monitor.start()
    let list = try #require(
      source.observer.registrations.firstIndex {
        $0.selector == kAudioHardwarePropertyProcessObjectList
      })
    source.inventory.partialReads.removeAll()
    source.inventory.processes.append(observationProcess(20, pid: 200))
    source.observer.callbacks[list]()
    await drainNotifications()
    #expect(Set(source.inventory.partialReads.joined()) == [20])
    #expect(Set(source.monitor.activeApps.map(\.id)) == [100, 200])
    source.inventory.partialReads.removeAll()
    source.inventory.processes.removeLast()
    source.observer.callbacks[list]()
    await drainNotifications()
    #expect(source.inventory.partialReads.isEmpty)
    #expect(source.monitor.activeApps.map(\.id) == [100])
    source.monitor.stop()
  }

  @Test("A list change preserves a simultaneous running change on an existing client")
  func simultaneousChanges() async throws {
    let source = ProcessObservationFixture()
    source.monitor.start()
    source.inventory.processes[0] = observationProcess(10, pid: 100, running: false)
    for callback in source.observer.callbacks { callback() }
    await drainNotifications()
    #expect(source.monitor.activeApps.isEmpty)
    #expect(source.monitor.observation.presentApps.map(\.id) == [100])
    source.monitor.stop()
  }

  @Test("A process list event supersedes running events and stop cancels pending reads")
  func processListBurst() async throws {
    let source = ProcessObservationFixture()
    source.monitor.start()
    source.inventory.partialReads.removeAll()
    let reads = source.inventory.reads
    let running = try #require(
      source.observer.registrations.firstIndex {
        $0.object == 10 && $0.selector == kAudioProcessPropertyIsRunningOutput
      })
    let list = try #require(
      source.observer.registrations.firstIndex {
        $0.selector == kAudioHardwarePropertyProcessObjectList
      })
    source.observer.callbacks[running]()
    source.inventory.processes = []
    for _ in 0..<10 { source.observer.callbacks[list]() }
    await drainNotifications()
    #expect(source.inventory.reads == reads + 1)
    #expect(source.inventory.partialReads.isEmpty)
    #expect(source.monitor.observation.presentApps.isEmpty)
    source.observer.callbacks[list]()
    source.monitor.stop()
    await drainNotifications()
    #expect(source.inventory.reads == reads + 1)
  }

  private func drainNotifications() async {
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
  }

  @Test("A per-process running event republishes valid disappearance; clock failure stays failed")
  func runningAndClockFailure() async throws {
    let source = ProcessObservationFixture()
    source.monitor.start()
    let index = try #require(
      source.observer.registrations.firstIndex {
        $0.selector == kAudioProcessPropertyIsRunningOutput
      })
    source.inventory.processes = [observationProcess(10, pid: 100, running: false)]
    source.observer.callbacks[index]()
    await drainNotifications()
    #expect(source.monitor.activeApps.isEmpty)
    #expect(source.monitor.observation.health == .healthy)
    source.clock.tick?(.failure(ObservationTestError.clock))
    if case .failed = source.monitor.observation.health {
    } else {
      Issue.record("Clock failure was hidden")
    }
    source.monitor.stop()
  }

  @Test("Output starting before listener registration is published without waiting for a poll")
  func publishesOutputStartedBeforeListenerRegistration() async throws {
    let source = ProcessObservationFixture()
    source.inventory.processes = []
    source.monitor.start()
    let listListener = try #require(
      source.observer.registrations.firstIndex {
        $0.selector == kAudioHardwarePropertyProcessObjectList
      })

    source.inventory.processes = [observationProcess(10, pid: 100, running: false)]
    source.inventory.afterRead = { [weak inventory = source.inventory] in
      inventory?.processes = [observationProcess(10, pid: 100)]
    }
    source.observer.callbacks[listListener]()
    await drainNotifications()

    #expect(source.monitor.activeApps.map(\.id) == [100])
    source.clock.fire()
    #expect(source.monitor.activeApps.map(\.id) == [100])
  }

  @Test("Deinitialization owns listener and timer cancellation without a self-retaining callback")
  func deinitializationCancels() {
    let reader = ObservationTestProcessReader()
    let metadata = ObservationTestMetadata()
    let observer = ObservationTestObserver()
    let clock = ObservationTestClock()
    var monitor: AudioProcessMonitor? = AudioProcessMonitor(
      inventory: reader, metadata: metadata, observer: observer, clock: clock, currentPID: { 999 })
    weak let lifetime = monitor
    monitor?.start()
    monitor = nil
    #expect(lifetime == nil)
    #expect(observer.cancelled == observer.registrations.count)
    #expect(clock.cancelled == 1)
  }

  @Test("Published snapshots precede callbacks; running listeners, timer and late stop are owned")
  func publicationAndLifetime() {
    let source = ProcessObservationFixture()
    var published = [UInt64]()
    source.monitor.onObservationChanged = { published.append(source.monitor.observation.revision) }
    source.monitor.start()
    #expect(published == [1])
    #expect(source.clock.schedules == 1)
    #expect(
      source.observer.registrations.contains {
        $0.selector == kAudioProcessPropertyIsRunningOutput
      })
    #expect(
      !source.observer.registrations.contains {
        $0.selector == kAudioProcessPropertyIsRunning
      })
    let readsBeforePoll = source.inventory.reads
    source.clock.fire()
    #expect(source.inventory.reads == readsBeforePoll + 1)
    let callbacks = source.observer.callbacks
    let lateTick = source.clock.tick
    source.monitor.stop()
    let reads = source.inventory.reads
    let count = published.count
    for callback in callbacks { callback() }
    lateTick?(.success(()))
    source.clock.fire()
    #expect(source.inventory.reads == reads)
    #expect(published.count == count)
    #expect(source.observer.cancelled == source.observer.registrations.count)
    #expect(source.clock.cancelled == 1)
  }

  @Test("Idle app-backed processes are exposed in presentApps without polluting activeApps")
  func idleAppExposedForPrewarmAndKeepsRevisionOnStart() throws {
    let source = ProcessObservationFixture()
    source.metadata.apps = [observationApp(pid: 100, name: "Chrome", bundle: "com.google.Chrome")]
    source.metadata.parents = [101: 100]
    source.inventory.processes = [
      observationProcess(10, pid: 100, running: false),
      observationProcess(11, pid: 101, running: false),
    ]

    source.monitor.refresh()

    #expect(source.monitor.observation.health == .healthy)
    #expect(source.monitor.activeApps.isEmpty)
    let idle = try #require(source.monitor.observation.presentApps.only)
    #expect(idle.id == 100)
    #expect(idle.isRunning == false)
    #expect(idle.processBindings.map(\.objectID) == [10, 11])
    #expect(idle.processRevision > 0)
    #expect(
      try source.monitor.resolveApp(
        identifier: "com.google.Chrome", processRevision: idle.processRevision
      ).processBindings.map(\.objectID) == [10, 11])

    // Transitioning helper to running keeps the same processRevision so a prewarmed route is reused.
    source.inventory.processes = [
      observationProcess(10, pid: 100, running: false),
      observationProcess(11, pid: 101, running: true),
    ]
    source.monitor.refresh()

    let active = try #require(source.monitor.activeApps.only)
    #expect(active.id == 100)
    #expect(active.isRunning == true)
    #expect(active.processBindings.map(\.objectID) == [10, 11])
    #expect(active.processRevision == idle.processRevision)
  }

  @Test("Idle daemons, standalone processes, and empty bundle IDs are skipped without failing")
  func idleDaemonsAndEmptyBundlesAreSkipped() throws {
    let source = ProcessObservationFixture()
    source.metadata.apps = [
      observationApp(pid: 100, name: "Chrome", bundle: "com.google.Chrome"),
      observationApp(pid: 200, name: "Control Center", bundle: "com.apple.controlcenter"),
    ]
    source.metadata.names = [300: "avconferenced", 400: "bare-daemon"]
    source.inventory.processes = [
      observationProcess(10, pid: 100, running: false),
      observationProcess(20, pid: 200, running: false),
      observationProcess(30, pid: 300, bundle: "com.apple.avconferenced", running: false),
      observationProcess(40, pid: 400, bundle: "", running: false),
    ]

    source.monitor.refresh()

    #expect(source.monitor.observation.health == .healthy)
    #expect(source.monitor.activeApps.isEmpty)
    #expect(
      source.monitor.observation.presentApps.map(\.persistenceIdentifier) == [
        "com.google.Chrome"
      ])
  }
}

extension Array {
  fileprivate var only: Element? { count == 1 ? first : nil }
}

enum ObservationTestError: Error { case reader, metadata, registration, clock }

@MainActor
func observationApp(
  pid: pid_t = 100, name: String = "Player", bundle: String? = "Com.Player",
  icon: NSImage = NSImage()
) -> ProcessApplicationMetadata {
  ProcessApplicationMetadata(
    pid: pid, name: name, bundleID: bundle, icon: icon, isApplication: true)
}

func observationProcess(
  _ object: AudioObjectID, pid: pid_t, bundle: String? = nil, running: Bool = true
) -> AudioProcessRecord {
  AudioProcessRecord(objectID: object, pid: pid, bundleID: bundle, isRunning: running)
}

@MainActor
final class ObservationTestProcessReader: AudioProcessInventoryReading {
  var processes = [observationProcess(10, pid: 100)]
  var failure: (any Error)?
  var reads = 0
  var partialReads: [Set<AudioObjectID>] = []
  func readProcesses(ids: Set<AudioObjectID>) throws -> [AudioProcessRecord] {
    partialReads.append(ids)
    if let failure { throw failure }
    let snapshot = processes.filter { ids.contains($0.objectID) }
    afterRead?()
    return snapshot
  }
  var afterRead: (() -> Void)?
  func readProcessIDs() throws -> Set<AudioObjectID> {
    reads += 1
    if let failure { throw failure }
    return Set(processes.map(\.objectID))
  }
}

@MainActor
final class ObservationTestMetadata: AudioProcessMetadataReading {
  var apps = [observationApp()]
  var parents: [pid_t: pid_t] = [:]
  var responsibility: [pid_t: pid_t] = [:]
  var names: [pid_t: String] = [:]
  var failure: (any Error)?
  var reads = 0
  var parentReads = 0
  func applications() throws -> [ProcessApplicationMetadata] {
    reads += 1
    if let failure { throw failure }
    return apps
  }
  func processName(for pid: pid_t) throws -> String? { names[pid] }
  func parentPID(of pid: pid_t) throws -> pid_t? {
    parentReads += 1
    return parents[pid]
  }
  func responsiblePID(for pid: pid_t) -> pid_t? { responsibility[pid] }
}

@MainActor
final class ObservationTestObserver: AudioDevicePropertyObserving {
  struct Registration {
    let object: AudioObjectID
    let selector: AudioObjectPropertySelector
    let scope: AudioObjectPropertyScope
  }
  var registrations: [Registration] = []
  var callbacks: [@MainActor @Sendable () -> Void] = []
  var cancelled = 0
  var failure: (any Error)?
  var failureAfter: Int?
  func observe(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope,
    onChange: @escaping @MainActor @Sendable () -> Void
  ) throws -> DevicePropertyObservation {
    if let failure { throw failure }
    if let failureAfter, registrations.count >= failureAfter {
      throw ObservationTestError.registration
    }
    registrations.append(Registration(object: object, selector: selector, scope: scope))
    callbacks.append(onChange)
    return DevicePropertyObservation { self.cancelled += 1 }
  }
}

@MainActor
final class ObservationTestClock: AudioObservationScheduling {
  var schedules = 0
  var cancelled = 0
  var tick: (@MainActor @Sendable (Result<Void, any Error>) -> Void)?
  func schedule(
    every interval: Duration, tick: @escaping @MainActor @Sendable (Result<Void, any Error>) -> Void
  ) -> DevicePropertyObservation {
    schedules += 1
    self.tick = tick
    return DevicePropertyObservation {
      self.cancelled += 1
      self.tick = nil
    }
  }
  func fire() { tick?(.success(())) }
}

@MainActor
final class ProcessObservationFixture {
  let inventory = ObservationTestProcessReader()
  let metadata = ObservationTestMetadata()
  let observer = ObservationTestObserver()
  let clock = ObservationTestClock()
  let monitor: AudioProcessMonitor
  init() {
    monitor = AudioProcessMonitor(
      inventory: inventory, metadata: metadata, observer: observer, clock: clock,
      currentPID: { 999 })
  }
}
