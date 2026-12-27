import Foundation

/// Only a documented missing-file error means absence; permission/path/I/O failures stay thrown.
func allowingMissingFile<Value>(_ operation: () throws -> Value) throws -> Value? {
  do {
    return try operation()
  } catch let error as CocoaError
    where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
  {
    return nil
  }
}
