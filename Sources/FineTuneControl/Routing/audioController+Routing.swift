import FineTuneDomain
import Foundation
import os

private let routeRebuildLogger = Logger(subsystem: "com.finetune-rewrite", category: "AudioRoute")
private let routeRebuildDiagnosticsEnabled =
  ProcessInfo.processInfo.environment["FINETUNE_AUDIO_DIAGNOSTICS"] == "1"

extension AudioController {
  func changed(_ identifiers: [String], explicitRetry: Bool = false) {
    revision &+= 1
    let targets = Set(identifiers)
    for identifier in targets {
      if explicitRetry {
        routeRetryRevisions[identifier, default: 0] &+= 1
        captureRetryFailures[identifier] = nil
      }
      appRevisions[identifier] = revision
    }
    for record in owned.values where targets.contains(record.key.appIdentifier) {
      deliverLevels(record)
      enqueueUpdate(record)
    }
    for identifier in targets {
      reconcile(identifier, explicitRetry: explicitRetry)
    }
  }

  // One timer per failed app. A passive inventory refresh must neither trigger a retry
  // nor restart the backoff. Leave the failure visible to diagnostics until commit.
  private func scheduleRecovery(_ identifier: String) {
    guard recoveryTasks[identifier] == nil, canRecover(identifier) else { return }
    recoveryTasks[identifier] = Task { [weak self] in
      var seconds = 1
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
        guard let self, !Task.isCancelled else { return }
        guard self.canRecover(identifier) else {
          self.recoveryTasks[identifier] = nil
          return
        }
        if self.routingTasks[identifier] == nil, self.applicationObservationFailure == nil,
          self.outputObservationFailure == nil
        {
          self.captureRetryFailures[identifier] = nil
          self.exhaustedBindingPlans[identifier] = nil
          self.retryFailedRetirements(for: identifier)
          self.reconcile(identifier, retryOnBindingChange: false)
        }
        seconds = min(seconds * 2, 60)
      }
    }
  }

  private func canRecover(_ identifier: String) -> Bool {
    guard captureIntent != .none, !knownPermissionDenied, app(identifier) != nil,
      !settingsStore.isIgnored(identifier),
      let failure = captureRetryFailures[identifier]?.failure ?? routeFailures[identifier]
    else { return false }
    switch failure.kind {
    case .unavailable: return failure.stage != "capture-metadata"
    case .nativeFailure, .bindingChanged: return true
    case .permissionDenied, .captureNotRequested, .unsupported, .cancelled: return false
    }
  }

  func reconcileAll(force: Bool = false, explicitRetry: Bool = false) {
    for application in applications {
      reconcile(application.identifier, force: force, explicitRetry: explicitRetry)
    }
  }

  func reconcile(
    _ identifier: String, force: Bool = false, explicitRetry: Bool = false,
    retryOnBindingChange: Bool = true, supersedeHandoff: Bool = false
  ) {
    if explicitRetry { exhaustedBindingPlans[identifier] = nil }
    guard let application = app(identifier), !settingsStore.isIgnored(identifier),
      case .userInitiated(let sessionID) = captureIntent
    else {
      stopRoutes(for: identifier, cancelPending: false)
      return
    }
    guard hasApplications, hasOutputs, applicationObservationFailure == nil,
      outputObservationFailure == nil, !knownPermissionDenied
    else { return }
    let available = outputsByUID
    let wanted: Set<String>
    let followsDefault = settingsStore.isFollowingDefault(for: identifier)
    if followsDefault {
      wanted = Set(defaultRoutingUID().map { [$0] } ?? [])
    } else {
      wanted =
        settingsStore.getSelectedDeviceUIDs(for: identifier)
        ?? Set(settingsStore.getDeviceRouting(for: identifier).map { [$0] } ?? [])
    }
    var chosen = orderedUIDs(wanted).compactMap { available[$0] }
    if settingsStore.getDeviceSelectionMode(for: identifier) != .multi {
      chosen = Array(chosen.prefix(1))
    }
    if chosen.isEmpty, !followsDefault, let fallback = defaultOutputUID.flatMap({ available[$0] }) {
      chosen = [fallback]
    }
    if let failure = captureRetryFailures[identifier], chosen.isEmpty || failure.blocks(chosen) {
      scheduleRecovery(identifier)
      return
    }
    guard !chosen.isEmpty else {
      stopRoutes(for: identifier, cancelPending: false)
      if application.isRunning {
        routeFailures[identifier] = AudioRouteFailure(
          kind: .unavailable, stage: "outputs",
          message: "No output is currently available for \(identifier).")
      }
      return
    }
    if !application.isRunning,
      !shouldPrewarm(identifier: identifier, followsDefault: followsDefault, outputs: chosen)
    {
      stopRoutes(for: identifier, cancelPending: false)
      return
    }
    let plan = AudioRoutePlan(
      processRevision: application.processRevision, sessionID: sessionID, outputs: chosen)
    if let exhausted = exhaustedBindingPlans[identifier] {
      guard !plan.hasSameBindings(as: exhausted) else { return }
      exhaustedBindingPlans[identifier] = nil
    }
    if routeRebuildDiagnosticsEnabled, let previous = plans[identifier],
      !plan.hasSameBindings(as: previous)
    {
      let priorBindings = Dictionary(
        uniqueKeysWithValues: previous.outputs.map { ($0.uid, $0.bindingRevision) })
      let bindingChanges = plan.outputs.compactMap { output -> String? in
        guard let before = priorBindings[output.uid] else { return "\(output.uid):added" }
        return before == output.bindingRevision
          ? nil : "\(output.uid):\(before)->\(output.bindingRevision)"
      }
      let uidChanged = Set(previous.outputs.map(\.uid)) != Set(plan.outputs.map(\.uid))
      routeRebuildLogger.notice(
        "rebuild app=\(identifier, privacy: .public) processRevision=\(previous.processRevision)->\(application.processRevision) uidChanged=\(uidChanged) bindings=\(bindingChanges.joined(separator: ","), privacy: .public) force=\(force) explicitRetry=\(explicitRetry) defaultUID=\(self.defaultOutputUID ?? "none", privacy: .public) followsDefault=\(followsDefault)"
      )
    }
    if !force, let previous = plans[identifier], plan.hasSameBindings(as: previous),
      (!explicitRetry && !supersedeHandoff && routingTasks[identifier] != nil)
        || ((active[identifier] ?? [:]).count == plan.outputs.count
          && usableActiveRoutes(identifier, plan: plan).count == plan.outputs.count)
    {
      return
    }
    if !explicitRetry, inFlightPreparations.contains(where: { $0.identifier == identifier }) {
      // Task cancellation cannot cancel an OS permission call. Keep its actual result and only
      // invalidate stale activation; the latest observed binding replaces one pending plan.
      generations[identifier] = (generations[identifier] ?? 0) &+ 1
      plans[identifier] = plan
      pendingReconciliations[identifier] = force || pendingReconciliations[identifier] == true
      return
    }
    guard let runtime else {
      routeFailures[identifier] = AudioRouteFailure(
        kind: .unavailable, stage: "prepare", message: "The live audio runtime is unavailable.")
      return
    }
    cancelPreparation(for: identifier)
    let generation = (generations[identifier] ?? 0) &+ 1
    generations[identifier] = generation
    plans[identifier] = plan
    let workID = AudioRouteWorkID(identifier: identifier, generation: generation)
    let retryRevision = (
      capture: captureRetryRevision, route: routeRetryRevisions[identifier] ?? 0
    )
    let task = Task { [weak self] in
      guard let self else { return }
      let bindingFailure = await self.apply(
        plan, identifier: identifier, generation: generation, runtime: runtime, force: force,
        retryRevision: retryRevision)
      self.finishRoutingWork(workID)
      defer {
        if self.plans[identifier] != nil { self.scheduleRecovery(identifier) }
      }
      guard let bindingFailure, self.generations[identifier] == generation else { return }
      if retryOnBindingChange {
        // The native binding may stabilize without another inventory notification.
        self.reconcile(identifier, force: force, retryOnBindingChange: false)
      } else {
        self.exhaustedBindingPlans[identifier] = plan
        self.routeFailures[identifier] = bindingFailure
      }
    }
    routingTaskIDs[identifier] = workID
    routingTasks[identifier] = task
    allRoutingTasks[workID] = task
  }

  func finishRoutingWork(_ workID: AudioRouteWorkID) {
    let identifier = workID.identifier
    if routingTaskIDs[identifier] == workID {
      routingTaskIDs[identifier] = nil
      routingTasks[identifier] = nil
    }
    allRoutingTasks[workID] = nil
    guard routingTasks[identifier] == nil,
      !inFlightPreparations.contains(where: { $0.identifier == identifier }),
      let force = pendingReconciliations.removeValue(forKey: identifier)
    else { return }
    reconcile(identifier, force: force)
  }

  func prepareRoute(
    _ request: AudioRouteRequest, runtime: any AudioRoutingRuntime
  ) async throws -> any PreparedAudioRoute {
    let workID = AudioRouteWorkID(
      identifier: request.key.appIdentifier, generation: request.key.generation)
    inFlightPreparations.insert(workID)
    defer { inFlightPreparations.remove(workID) }
    return try await runtime.prepare(request)
  }

  func defaultRoutingUID() -> String? {
    let decision = readDefaultRoutingDecision()
    if observedRoutingDecision != decision { observedRoutingDecision = decision }
    return switch decision {
    case .followObserved: defaultOutputUID
    case .routeToApprovedUID(let uid): uid
    }
  }

  /// A passive snapshot may arrive after the approved target changed without an output change;
  /// that snapshot is the only re-evaluation point, so it must not be skipped.
  func routingDecisionChanged() -> Bool {
    observedRoutingDecision != readDefaultRoutingDecision()
  }

  func defaultPlanIsCurrent(_ identifier: String) -> Bool {
    guard settingsStore.isFollowingDefault(for: identifier) else { return true }
    guard let plan = plans[identifier] else { return false }
    return plan.outputs.map(\.uid) == (defaultRoutingUID().map { [$0] } ?? [])
  }

  func usableActiveRoutes(_ identifier: String, plan: AudioRoutePlan) -> [String: AudioRouteKey] {
    (active[identifier] ?? [:]).filter { uid, key in
      guard let record = owned[key], !record.isClosing, let state = routeObservations[key],
        state.phase == .committed || state.phase == .firstApplied,
        state.failure == nil, state.cleanupFailure == nil,
        let output = plan.outputs.first(where: { $0.uid == uid })
      else { return false }
      return record.processRevision == plan.processRevision && record.sessionID == plan.sessionID
        && record.output.bindingRevision == output.bindingRevision
    }
  }

  func apply(
    _ plan: AudioRoutePlan, identifier: String, generation: UInt64,
    runtime: any AudioRoutingRuntime, force: Bool,
    retryRevision: (capture: UInt64, route: UInt64)
  ) async -> AudioRouteFailure? {
    var candidates: [ManagedAudioRoute] = []
    var attemptedAcquisition = false
    var operationOutput: AudioOutputDescriptor?
    var operationSessionID = plan.sessionID
    let reusable = force ? [:] : usableActiveRoutes(identifier, plan: plan)
    let retained = Set(reusable.values)
    // An early retired ACK can remove ownership before retire() returns its receipt. Capture
    // those settlement tasks before preparation suspends so their current errors cannot be lost.
    let previousRetirements = retirementTasks.filter { $0.key.appIdentifier == identifier }
    let previous = owned.values.filter {
      $0.key.appIdentifier == identifier && !retained.contains($0.key)
    }
    do {
      for output in plan.outputs where reusable[output.uid] == nil {
        try current(identifier, generation: generation)
        let key = AudioRouteKey(
          appIdentifier: identifier, deviceUID: output.uid, generation: generation)
        let state = try makeState(identifier: identifier, output: currentOutput(output))
        attemptedAcquisition = true
        operationOutput = output
        let handle = try await prepareRoute(
          AudioRouteRequest(
            key: key, processRevision: plan.processRevision, initialState: state,
            captureIntent: .userInitiated(sessionID: plan.sessionID)), runtime: runtime)
        guard handle.key == key else {
          handle.cancel()
          _ = await handle.retire()
          throw AudioRouteFailure(
            kind: .bindingChanged, stage: "prepare",
            message: "The prepared owner returned a different route binding.")
        }
        let record = ManagedAudioRoute(
          handle: handle, processRevision: plan.processRevision, sessionID: plan.sessionID,
          output: output)
        candidates.append(record)
        owned[key] = record
        setRouteObservation(AudioRouteObservation(key: key, phase: .prepared), for: key)
        handle.onObservation = { [weak self] observation in self?.receive(observation) }
        try current(identifier, generation: generation)
      }
      // A binding-invalidated owner is already retiring and provides no playback to preserve.
      if previous.contains(where: { routeObservations[$0.key]?.failure?.kind != .bindingChanged }) {
        for record in candidates {
          operationOutput = record.output
          if let observation = routeObservations[record.key] { try receiptSucceeded(observation) }
          let receipt = try await record.handle.startMuted(state: makeState(record))
          receive(receipt)
          try receiptSucceeded(receipt)
          try current(identifier, generation: generation)
        }
        for record in candidates {
          operationOutput = record.output
          try await waitUntilArmed(record.key)
          try current(identifier, generation: generation)
        }
      }
      operationOutput = nil
      for record in previous {
        operationSessionID = record.sessionID
        try await retire(record)
      }
      for task in previousRetirements.values { try await task.value }
      operationSessionID = plan.sessionID
      try current(identifier, generation: generation)
      var committed = reusable
      for record in candidates {
        operationOutput = record.output
        if let observation = routeObservations[record.key] { try receiptSucceeded(observation) }
        let receipt = try await record.handle.commit(state: makeState(record))
        receive(receipt)
        try receiptSucceeded(receipt)
        try current(identifier, generation: generation)
        guard let phase = routeObservations[record.key]?.phase,
          phase == .committed || phase == .firstApplied
        else {
          throw AudioRouteFailure(
            stage: "commit", message: "The runtime did not confirm the render-permit commit.")
        }
        committed[record.key.deviceUID] = record.key
        deliverLevels(record)
        enqueueUpdate(record)
      }
      // A candidate can invalidate while another output is being committed.
      for record in candidates {
        operationOutput = record.output
        if let observation = routeObservations[record.key] { try receiptSucceeded(observation) }
      }
      active[identifier] = committed
      captureRetryFailures[identifier] = nil
      // Reused owners can fail while a new output commits; partial success is not recovery.
      if usableActiveRoutes(identifier, plan: plan).count == plan.outputs.count {
        routeFailures[identifier] = nil
        recoveryTasks.removeValue(forKey: identifier)?.cancel()
      }
    } catch {
      let isCurrent = generations[identifier] == generation && captureIntent != .none
      var reason = failure(error, stage: "route")
      if reason.kind == .cancelled, !Task.isCancelled,
        let invalidation = candidates.compactMap({ routeObservations[$0.key]?.failure })
          .first(where: { $0.kind == .bindingChanged })
      {
        // An observation can cancel admission before the operation returns its receipt.
        reason = invalidation
      }
      if routeRebuildDiagnosticsEnabled, reason.kind != .cancelled {
        routeRebuildLogger.notice(
          "route failed app=\(identifier, privacy: .public) generation=\(generation) processRevision=\(plan.processRevision) current=\(isCurrent) stage=\(reason.stage, privacy: .public) kind=\(String(describing: reason.kind), privacy: .public) code=\(reason.code.map(String.init) ?? "none", privacy: .public)"
        )
      }
      let sameRetry =
        captureIntent == .userInitiated(sessionID: plan.sessionID)
        && captureRetryRevision == retryRevision.capture
        && (routeRetryRevisions[identifier] ?? 0) == retryRevision.route
      if sameRetry, attemptedAcquisition, !(error is CancellationError), reason.kind != .cancelled,
        reason.kind != .bindingChanged,
        reason.kind != .permissionDenied || operationSessionID == plan.sessionID
      {
        // Preserve the actual failure even if it arrived late. Output rejection only blocks
        // another attempt on the failed physical binding; capture/cleanup failures stay latched.
        let output = reason.scope == .outputBinding ? operationOutput : nil
        captureRetryFailures[identifier] = AudioCaptureRetryFailure(
          failure: reason, output: output.map { ($0.uid, $0.bindingRevision) })
        routeFailures[identifier] = reason
        if reason.kind == .permissionDenied { knownPermissionDenied = true }
      }
      if isCurrent, sameRetry,
        reason.kind != .bindingChanged,
        !(error is CancellationError && !defaultPlanIsCurrent(identifier))
      {
        routeFailures[identifier] = reason
        if reason.kind == .permissionDenied,
          captureIntent == .userInitiated(sessionID: operationSessionID)
        {
          knownPermissionDenied = true
        }
      }
      // Callback-closed candidates cannot provide continuity: their OS IO still runs and their
      // taps still mute the source. Retire them without waiting for the next app to produce data.
      for record in candidates {
        record.cancel()
        scheduleRetirement(record)
      }
      if isCurrent, sameRetry, operationOutput != nil, reason.kind == .bindingChanged {
        return reason
      }
    }
    return nil
  }

  func current(_ identifier: String, generation: UInt64) throws {
    try Task.checkCancellation()
    guard generations[identifier] == generation, captureIntent != .none,
      app(identifier) != nil, !settingsStore.isIgnored(identifier), defaultPlanIsCurrent(identifier)
    else { throw CancellationError() }
  }

  func currentOutput(_ previous: AudioOutputDescriptor) -> AudioOutputDescriptor {
    guard let output = outputsByUID[previous.uid],
      output.bindingRevision == previous.bindingRevision
    else { return previous }
    return output
  }

  func makeState(_ record: ManagedAudioRoute) throws -> AudioOutputState {
    try makeState(identifier: record.key.appIdentifier, output: currentOutput(record.output))
  }

  /// Prewarm an idle app only when raw audio would differ from FineTune's configured output.
  func shouldPrewarm(
    identifier: String, followsDefault: Bool, outputs: [AudioOutputDescriptor]
  ) -> Bool {
    if !followsDefault { return true }
    if isMuted(for: identifier) || gain(for: identifier) != 1 || boost(for: identifier) != .x1 {
      return true
    }
    let eq = settingsStore.getEQSettings(for: identifier)
    if eq.isEnabled && !eq.isFlat { return true }
    let settings = settingsStore.appSettings
    if settings.loudnessCompensationEnabled || settings.loudnessEqualizationEnabled { return true }
    return outputs.contains { output in
      if output.processingGain != 1 || (output.isMuted == true && !output.muteHandledByHardware) {
        return true
      }
      guard output.supportsAutoEQ,
        let selection = settingsStore.getAutoEQSelection(for: output.uid), selection.isEnabled
      else { return false }
      return profileLookup(selection.profileID) != nil
    }
  }

  func makeState(identifier: String, output: AudioOutputDescriptor) throws -> AudioOutputState {
    let appGain = gain(for: identifier)
    let profile: AutoEQProfile?
    if output.supportsAutoEQ, let selection = settingsStore.getAutoEQSelection(for: output.uid),
      selection.isEnabled
    {
      profile = profileLookup(selection.profileID)
    } else {
      profile = nil
    }
    let settings = settingsStore.appSettings
    if settings.loudnessCompensationEnabled && output.volume == nil {
      throw AudioRouteFailure(
        kind: .unavailable, stage: "loudness",
        message: "The unboosted device volume is unavailable for \(output.uid).")
    }
    var loudness = LoudnessEqualizerSettings()
    loudness.enabled = settings.loudnessEqualizationEnabled
    return AudioOutputState(
      revision: appRevisions[identifier] ?? revision,
      effectiveGain: appGain * boost(for: identifier).rawValue * output.processingGain,
      isMuted: isMuted(for: identifier) || output.isMuted == true,
      processing: TapInitialState(
        eqSettings: settingsStore.getEQSettings(for: identifier), autoEQProfile: profile,
        autoEQPreampEnabled: settingsStore.autoEQPreampEnabled,
        // Unity is only an unused input while loudness is disabled, never an observed scalar.
        loudnessVolume: appGain * (output.volume ?? 1),
        loudnessCompensationEnabled: settings.loudnessCompensationEnabled,
        loudnessEqualizerSettings: loudness))
  }

  func deliverLevels(_ record: ManagedAudioRoute) {
    let output = currentOutput(record.output)
    let identifier = record.key.appIdentifier
    record.handle.requestLevels(
      AudioOutputLevels(
        revision: appRevisions[identifier] ?? revision,
        effectiveGain: gain(for: identifier) * boost(for: identifier).rawValue
          * output.processingGain,
        isMuted: isMuted(for: identifier) || output.isMuted == true,
        effectiveLoudnessVolume: gain(for: identifier)
          * (output.volume ?? record.output.volume ?? 1)))
  }

  func enqueueUpdate(_ record: ManagedAudioRoute) {
    guard !record.isClosing, updateTasks[record.key] == nil else { return }
    updateTasks[record.key] = Task { [weak self] in
      guard let self else { return }
      defer { self.updateTasks[record.key] = nil }
      do {
        while self.owned[record.key] != nil && !record.isClosing && self.captureIntent != .none {
          let state = try self.makeState(record)
          let receipt = try await record.handle.update(state: state)
          self.receive(receipt)
          try self.receiptSucceeded(receipt)
          if (self.appRevisions[record.key.appIdentifier] ?? self.revision) == state.revision {
            break
          }
        }
      } catch {
        let reason = self.failure(error, stage: "update")
        if self.owned[record.key] != nil && !(error is CancellationError)
          && !(record.isClosing && reason.kind == .cancelled)
        {
          self.receive(AudioRouteObservation(key: record.key, phase: .failed, failure: reason))
        }
      }
    }
  }

  func routeFailureForDisplay(
    _ value: AudioRouteObservation, record: ManagedAudioRoute
  ) -> AudioRouteFailure? {
    if record.isClosing && value.failure?.kind == .cancelled { return value.cleanupFailure }
    return value.failure ?? value.cleanupFailure
  }

  func receive(_ incoming: AudioRouteObservation) {
    guard let record = owned[incoming.key] else { return }
    let prior = routeObservations[incoming.key]
    let phase: AudioRoutePhase
    if let prior, incoming.phase != .failed, prior.phase == .failed, incoming.phase != .retired {
      phase = prior.phase
    } else if let prior, incoming.phase != .failed,
      phaseOrder(prior.phase) > phaseOrder(incoming.phase)
    {
      phase = prior.phase
    } else {
      phase = incoming.phase
    }
    let missingFailure =
      incoming.phase == .failed && incoming.failure == nil && prior?.failure == nil
        && incoming.cleanupFailure == nil && prior?.cleanupFailure == nil
      ? AudioRouteFailure(stage: "route", message: "Audio processing stopped.") : nil
    let failure = incoming.failure ?? prior?.failure ?? missingFailure
    let cleanupFailure = incoming.cleanupFailure ?? prior?.cleanupFailure
    let hasPeak =
      (phase == .committed || phase == .firstApplied) && failure == nil && cleanupFailure == nil
    let merged = AudioRouteObservation(
      key: incoming.key, phase: phase,
      acceptedRevision: maxRevision(prior?.acceptedRevision, incoming.acceptedRevision),
      appliedRevision: maxRevision(prior?.appliedRevision, incoming.appliedRevision),
      failure: failure, cleanupFailure: cleanupFailure,
      peakLevel: hasPeak ? incoming.peakLevel : nil)
    setRouteObservation(merged, for: incoming.key)
    if let error = merged.failure ?? merged.cleanupFailure {
      armWaiters.removeValue(forKey: incoming.key)?.resume(throwing: error)
    } else {
      if phase == .armed || phase == .committed || phase == .firstApplied {
        armWaiters.removeValue(forKey: incoming.key)?.resume()
      }
      if phase == .retired {
        armWaiters.removeValue(forKey: incoming.key)?.resume(throwing: CancellationError())
      }
    }
    if let attempt = record.retirementAttempt, !attempt.isFinished {
      // The merged observation is diagnostic history. Only this attempt's incoming events can
      // introduce a new teardown failure; success must not replay an earlier failed attempt.
      if let error = retirementFailure(incoming, priorFailure: attempt.priorFailure) {
        attempt.failure = attempt.failure ?? error
      }
      if let error = attempt.failure {
        retirementWaiters.removeValue(forKey: incoming.key)?.resume(throwing: error)
      } else if phase == .retired {
        retirementWaiters.removeValue(forKey: incoming.key)?.resume()
      }
    }
    if let error = routeFailureForDisplay(incoming, record: record) ?? missingFailure {
      let isActive = active[incoming.key.appIdentifier]?[incoming.key.deviceUID] == incoming.key
      let relevant = generations[incoming.key.appIdentifier] == incoming.key.generation || isActive
      if relevant {
        routeFailures[incoming.key.appIdentifier] = error
        if isActive && !record.isClosing { scheduleRecovery(incoming.key.appIdentifier) }
        if error.kind == .permissionDenied,
          captureIntent == .userInitiated(sessionID: record.sessionID)
        {
          knownPermissionDenied = true
        }
        if incoming.failure?.kind == .bindingChanged, prior?.failure != error,
          phase != .retiring, phase != .retired, retirementTasks[incoming.key] == nil,
          captureIntent != .none
        {
          // An invalidated route cannot render, but its tap can still mute the source.
          record.cancel()
          scheduleRetirement(record)
          // In-flight candidates report through the handoff's bounded retry.
          if isActive { reconcile(record.key.appIdentifier, supersedeHandoff: true) }
        }
      }
    }
    // A retired acknowledgement releases ownership even when the same observation reports an error.
    if phase == .retired {
      owned[incoming.key] = nil
      // An acknowledgement can precede the retire() receipt. Keep joining that in-flight task
      // until its result is checked, including any error attached to the same acknowledgement.
      if record.retirementAttempt?.isFinished != false { retirementTasks[incoming.key] = nil }
      unresolvedRetirementFailures[incoming.key] = nil
      if active[incoming.key.appIdentifier]?[incoming.key.deviceUID] == incoming.key {
        active[incoming.key.appIdentifier]?[incoming.key.deviceUID] = nil
      }
    }
    if prior?.phase != phase,
      phase == .retired
        || ((phase == .committed || phase == .firstApplied) && merged.failure == nil
          && merged.cleanupFailure == nil)
    {
      pruneRetiredRouteObservations(for: incoming.key.appIdentifier, preserving: incoming.key)
    }
  }

  func receiptSucceeded(_ value: AudioRouteObservation) throws {
    let observed = routeObservations[value.key]
    if let error = observed?.failure ?? observed?.cleanupFailure ?? value.failure
      ?? value.cleanupFailure
    {
      throw error
    }
  }

  func waitUntilArmed(_ key: AudioRouteKey) async throws {
    if let value = routeObservations[key] {
      try receiptSucceeded(value)
      if value.phase == .armed || value.phase == .committed || value.phase == .firstApplied {
        return
      }
    }
    try await withCheckedThrowingContinuation { armWaiters[key] = $0 }
  }

  func retirementFailure(
    _ value: AudioRouteObservation, priorFailure: AudioRouteFailure?
  ) -> AudioRouteFailure? {
    // Closing admission may make an in-flight start/commit record cancellation after the baseline.
    // Neither that cancellation nor the historical primary fault is a teardown failure.
    if let error = value.cleanupFailure { return error }
    guard let error = value.failure, error != priorFailure, error.kind != .cancelled else {
      return nil
    }
    return error
  }

  func retire(_ record: ManagedAudioRoute) async throws {
    if let existing = retirementTasks[record.key] {
      try await existing.value
      return
    }
    if let value = routeObservations[record.key], value.phase == .retired {
      if let attempt = record.retirementAttempt {
        if let error = attempt.failure { throw error }
      } else if let error = value.cleanupFailure {
        throw error
      }
      return
    }
    try await retirement(record).value
  }

  /// Recovery replaces only completed failed tasks. In-flight/PENDING work
  /// is still joined, and unresolved warnings stay until the owner's actual retirement ACK.
  func retryFailedRetirements(for identifier: String? = nil) {
    for record in owned.values {
      if let identifier, record.key.appIdentifier != identifier { continue }
      guard let attempt = record.retirementAttempt, attempt.isFinished, attempt.failure != nil
      else { continue }
      retirementTasks[record.key] = nil
      _ = retirement(record, explicitRetry: true)
    }
  }

  /// Register before the first await: handoff, stop and shutdown join one native retirement.
  func retirement(_ record: ManagedAudioRoute, explicitRetry: Bool = false) -> Task<Void, any Error>
  {
    record.isClosing = true
    if let existing = retirementTasks[record.key] { return existing }
    let previous = routeObservations[record.key]
    let attempt = AudioRetirementAttempt(
      priorFailure: previous?.failure,
      cleanupFailure: explicitRetry ? nil : previous?.cleanupFailure)
    record.retirementAttempt = attempt
    let task = Task<Void, any Error> {
      // A terminal failure is retained for passive handoffs, but not confused with errors from
      // the next explicitly requested operation on the same still-owned native route.
      defer {
        attempt.isFinished = true
        if self.owned[record.key] == nil { self.retirementTasks[record.key] = nil }
      }
      do {
        self.updateTasks[record.key]?.cancel()
        switch await record.handle.retire() {
        case .retired: self.receive(AudioRouteObservation(key: record.key, phase: .retired))
        case .failed(let error): throw error
        case .pending:
          if let error = attempt.failure { throw error }
          if self.routeObservations[record.key]?.phase == .retired { return }
          try await withCheckedThrowingContinuation {
            self.retirementWaiters[record.key] = $0
          }
        }
        if let error = attempt.failure { throw error }
      } catch {
        let failure = self.failure(error, stage: "retire")
        attempt.failure = failure
        self.routeFailures[record.key.appIdentifier] = failure
        if self.owned[record.key] != nil {
          self.unresolvedRetirementFailures[record.key] = failure
        }
        throw error
      }
    }
    retirementTasks[record.key] = task
    return task
  }

  func scheduleRetirement(_ record: ManagedAudioRoute) {
    guard owned[record.key] != nil, routeObservations[record.key]?.phase != .retired else { return }
    _ = retirement(record)
  }

  func cancelPreparation(for identifier: String) {
    routingTasks[identifier]?.cancel()
    routingTasks[identifier] = nil
    routingTaskIDs[identifier] = nil
    pendingReconciliations[identifier] = nil
    for key in Array(armWaiters.keys) where key.appIdentifier == identifier {
      armWaiters.removeValue(forKey: key)?.resume(throwing: CancellationError())
    }
    for record in owned.values
    where record.key.appIdentifier == identifier
      && active[identifier]?[record.key.deviceUID] != record.key
    {
      record.cancel()
      scheduleRetirement(record)
    }
  }

  func stopRoutes(for identifier: String, cancelPending: Bool = true) {
    generations[identifier] = (generations[identifier] ?? 0) &+ 1
    if cancelPending || !inFlightPreparations.contains(where: { $0.identifier == identifier }) {
      cancelPreparation(for: identifier)
    }
    pendingReconciliations[identifier] = nil
    recoveryTasks.removeValue(forKey: identifier)?.cancel()
    plans[identifier] = nil
    exhaustedBindingPlans[identifier] = nil
    for record in owned.values where record.key.appIdentifier == identifier {
      record.cancel()
      scheduleRetirement(record)
    }
  }

  func maxRevision(_ first: UInt64?, _ second: UInt64?) -> UInt64? {
    switch (first, second) {
    case (let a?, let b?): max(a, b)
    case (let a?, nil): a
    case (nil, let b?): b
    case (nil, nil): nil
    }
  }

  func phaseOrder(_ phase: AudioRoutePhase) -> Int {
    switch phase {
    case .prepared: 0
    case .accepted: 1
    case .started: 2
    case .armed: 3
    case .committed: 4
    case .firstApplied: 5
    case .retiring, .failed: 6
    case .retired: 7
    }
  }
}
