import Foundation
import os

/// Shared process-level diagnostic configuration and logger for native audio routes.
enum NativeAudioDiagnostics {
  static let isEnabled =
    ProcessInfo.processInfo.environment["FINETUNE_AUDIO_DIAGNOSTICS"] == "1"
  static let logger = Logger(subsystem: "com.finetune-rewrite", category: "AudioRoute")
}
