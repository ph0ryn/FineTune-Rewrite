import AppKit
import AudioToolbox
import Testing

@testable import FineTunePlatform

@Suite("System audio process icon rasterization and caching")
@MainActor
struct SystemAudioProcessMetadataTests {
  @Test("Rasterization downscales large icons to 28 pt (56x56 px bitmap) and preserves small ones")
  func rasterizationDownscalesLargeAndPreservesSmall() throws {
    let large = makeBitmapImage(pointSize: NSSize(width: 512, height: 512), pixels: (512, 512))
    let rasterized = SystemAudioProcessMetadata.rasterizedIcon(large)
    #expect(rasterized !== large)
    #expect(rasterized.size == NSSize(width: 28, height: 28))
    let rep = try #require(rasterized.representations.first as? NSBitmapImageRep)
    #expect(rasterized.representations.count == 1)
    #expect(rep.pixelsWide == 56)
    #expect(rep.pixelsHigh == 56)

    let wide = makeBitmapImage(pointSize: NSSize(width: 200, height: 100), pixels: (400, 200))
    let rasterizedWide = SystemAudioProcessMetadata.rasterizedIcon(wide)
    #expect(rasterizedWide.size == NSSize(width: 28, height: 14))
    let wideRep = try #require(rasterizedWide.representations.first as? NSBitmapImageRep)
    #expect(wideRep.pixelsWide == 56)
    #expect(wideRep.pixelsHigh == 28)

    let smallPointOversizedBitmap = makeBitmapImage(
      pointSize: NSSize(width: 24, height: 24), pixels: (512, 512))
    let downscaledBitmap = SystemAudioProcessMetadata.rasterizedIcon(smallPointOversizedBitmap)
    #expect(downscaledBitmap !== smallPointOversizedBitmap)
    #expect(downscaledBitmap.size == NSSize(width: 24, height: 24))
    let downscaledRep = try #require(downscaledBitmap.representations.first as? NSBitmapImageRep)
    #expect(downscaledRep.pixelsWide == 48)
    #expect(downscaledRep.pixelsHigh == 48)

    let small = makeBitmapImage(pointSize: NSSize(width: 16, height: 16), pixels: (32, 32))
    let preservedSmall = SystemAudioProcessMetadata.rasterizedIcon(small)
    #expect(preservedSmall === small)
    #expect(preservedSmall.size == NSSize(width: 16, height: 16))

    let empty = NSImage()
    #expect(SystemAudioProcessMetadata.rasterizedIcon(empty) === empty)
  }

  @Test("Icons load lazily only for queried PIDs and cache identical NSImage instances")
  func lazyLoadingAndIdenticalCachedInstance() throws {
    @MainActor
    final class LoaderState {
      var loadedPIDs: [pid_t] = []
    }
    let state = LoaderState()
    let metadata = SystemAudioProcessMetadata(
      runningApplications: {
        [
          ProcessApplicationMetadata(
            pid: 100, name: "Player", bundleID: "com.example.Player", icon: nil,
            isApplication: true),
          ProcessApplicationMetadata(
            pid: 101, name: "SilentApp", bundleID: "com.example.Silent", icon: nil,
            isApplication: true),
          ProcessApplicationMetadata(
            pid: 102, name: "Headless", bundleID: "com.example.Headless", icon: nil,
            isApplication: false),
          ProcessApplicationMetadata(
            pid: -1, name: "NoPID", bundleID: "com.example.NoPID", icon: nil, isApplication: true),
        ]
      },
      loadApplicationIcon: { pid in
        state.loadedPIDs.append(pid)
        guard pid == 100 else { return nil }
        return makeBitmapImage(pointSize: NSSize(width: 256, height: 256), pixels: (512, 512))
      })

    let apps = try metadata.applications()
    #expect(apps.allSatisfy { $0.icon == nil })
    #expect(state.loadedPIDs.isEmpty)
    #expect(metadata.cachedIconCount == 0)

    let firstIcon = try #require(metadata.applicationIcon(for: 100))
    let secondIcon = try #require(metadata.applicationIcon(for: 100))
    #expect(firstIcon === secondIcon)
    #expect(firstIcon.size == NSSize(width: 28, height: 28))
    let rep = try #require(firstIcon.representations.first as? NSBitmapImageRep)
    #expect(rep.pixelsWide == 56)
    #expect(rep.pixelsHigh == 56)

    // Nil results for live PIDs are also cached; unqueried PID 101 is never loaded.
    #expect(metadata.applicationIcon(for: 102) == nil)
    #expect(metadata.applicationIcon(for: 102) == nil)
    #expect(metadata.applicationIcon(for: -1) == nil)
    #expect(state.loadedPIDs == [100, 102])
    #expect(metadata.cachedIconCount == 2)
  }

  @Test("Exited PIDs and reused PIDs with new bundle IDs evict stale cache entries")
  func exitedAndReusedPIDsEvictCache() throws {
    @MainActor
    final class RunningState {
      var current: [(pid: pid_t, bundleID: String)] = [
        (100, "com.example.One"), (200, "com.example.Two"),
      ]
      var loadsByPID: [pid_t: Int] = [:]
    }
    let state = RunningState()
    let metadata = SystemAudioProcessMetadata(
      runningApplications: {
        state.current.map { entry in
          ProcessApplicationMetadata(
            pid: entry.pid, name: entry.bundleID, bundleID: entry.bundleID, icon: nil,
            isApplication: true)
        }
      },
      loadApplicationIcon: { pid in
        state.loadsByPID[pid, default: 0] += 1
        return makeBitmapImage(pointSize: NSSize(width: 128, height: 128), pixels: (256, 256))
      })

    _ = try metadata.applications()
    let icon100 = try #require(metadata.applicationIcon(for: 100))
    let icon200 = try #require(metadata.applicationIcon(for: 200))
    #expect(metadata.cachedIconCount == 2)

    // PID 200 exits; PID 100 stays cached.
    state.current = [(100, "com.example.One")]
    _ = try metadata.applications()
    #expect(metadata.cachedIconCount == 1)
    #expect(metadata.applicationIcon(for: 100) === icon100)
    #expect(state.loadsByPID[100] == 1)

    // PID 200 is reused by a different bundle, and PID 100 exits.
    state.current = [(200, "com.example.Three")]
    _ = try metadata.applications()
    #expect(metadata.cachedIconCount == 0)
    let reused200 = try #require(metadata.applicationIcon(for: 200))
    #expect(reused200 !== icon200)
    #expect(state.loadsByPID[200] == 2)
    #expect(metadata.cachedIconCount == 1)

    // PID 100 returns later and reloads fresh because it was evicted on exit.
    state.current = [(100, "com.example.One"), (200, "com.example.Three")]
    _ = try metadata.applications()
    let reloaded100 = try #require(metadata.applicationIcon(for: 100))
    #expect(reloaded100 !== icon100)
    #expect(state.loadsByPID[100] == 2)
    #expect(metadata.applicationIcon(for: 200) === reused200)
    #expect(metadata.cachedIconCount == 2)
  }

  @Test("Cached lazy icon identity prevents redundant AudioProcessMonitor snapshot revisions")
  func cachedLazyIconsPreventRedundantSnapshotRevisions() throws {
    @MainActor
    final class LoaderState {
      var loadedPIDs: [pid_t] = []
    }
    let state = LoaderState()
    let metadata = SystemAudioProcessMetadata(
      runningApplications: {
        [
          ProcessApplicationMetadata(
            pid: 100, name: "Player", bundleID: "Com.Player", icon: nil, isApplication: true),
          ProcessApplicationMetadata(
            pid: 200, name: "NonAudioApp", bundleID: "Com.NonAudio", icon: nil, isApplication: true),
        ]
      },
      loadApplicationIcon: { pid in
        state.loadedPIDs.append(pid)
        return makeBitmapImage(pointSize: NSSize(width: 512, height: 512), pixels: (512, 512))
      })
    let inventory = ObservationTestProcessReader()
    let observer = ObservationTestObserver()
    let clock = ObservationTestClock()
    let monitor = AudioProcessMonitor(
      inventory: inventory, metadata: metadata, observer: observer, clock: clock,
      currentPID: { 999 })

    monitor.refresh()
    let firstRevision = monitor.observation.revision
    let firstIcon = try #require(monitor.activeApps.first?.icon)

    monitor.refresh()
    #expect(monitor.observation.revision == firstRevision)
    #expect(monitor.activeApps.first?.icon === firstIcon)
    #expect(state.loadedPIDs == [100])
  }
}

@MainActor
private func makeBitmapImage(pointSize: NSSize, pixels: (Int, Int)) -> NSImage {
  let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: pixels.0, pixelsHigh: pixels.1, bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
    bytesPerRow: 0, bitsPerPixel: 0)!
  rep.size = pointSize
  let image = NSImage(size: pointSize)
  image.addRepresentation(rep)
  return image
}
