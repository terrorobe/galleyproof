import Darwin
import Dispatch
import Foundation

@MainActor
final class DocumentFileRenameWatcher {
  struct Move {
    let url: URL
    // Pin the watched file through collision retries and asynchronous editor capture. A path
    // from F_GETPATH may already be stale, and an unlinked file's inode can eventually be reused.
    fileprivate let file: FileHandle

    var isAtDestination: Bool {
      var current = stat()
      return lstat(url.path, &current) == 0 && identifies(current)
    }

    func matchesSavedBytes(_ baseline: Data) -> Bool {
      IOActivity.measure(.documentRead) {
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        let reader = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var opened = stat()
        guard fstat(descriptor, &opened) == 0, identifies(opened),
          opened.st_mode & S_IFMT == S_IFREG, opened.st_size == baseline.count
        else { return false }
        return (try? (reader.read(upToCount: baseline.count + 1) ?? Data())) == baseline
      }
    }

    private func identifies(_ current: stat) -> Bool {
      var watched = stat()
      return fstat(file.fileDescriptor, &watched) == 0
        && current.st_dev == watched.st_dev && current.st_ino == watched.st_ino
    }
  }

  private var source: DispatchSourceFileSystemObject?

  var isWatching: Bool {
    source != nil
  }
  private(set) var generation = 0
  private let onChange: () -> Void
  private let onMove: (Move) -> Bool
  private let onReplacement: () -> Void

  init(
    fileURL: URL,
    onChange: @escaping () -> Void,
    onMove: @escaping (Move) -> Bool,
    onReplacement: @escaping () -> Void
  ) {
    self.onChange = onChange
    self.onMove = onMove
    self.onReplacement = onReplacement
    watch(fileURL)
  }

  func watch(_ fileURL: URL) {
    cancel()
    let descriptor = open(fileURL.path, O_EVTONLY | O_CLOEXEC)
    guard descriptor >= 0 else { return }

    let source = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: descriptor,
      eventMask: [.write, .extend, .attrib, .rename, .delete, .revoke],
      queue: .main
    )
    source.setEventHandler { [weak self, generation] in
      guard let self, generation == self.generation, let events = self.source?.data else { return }
      if events.contains(.rename), let move = Self.move(for: descriptor),
        move.url != fileURL, onMove(move)
      {
        return
      }
      if events.contains(.rename) || events.contains(.delete) || events.contains(.revoke) {
        cancel()
        onReplacement()
      } else {
        onChange()
      }
    }
    source.setCancelHandler {
      close(descriptor)
    }
    self.source = source
    source.resume()
  }

  func cancel() {
    generation += 1
    source?.cancel()
    source = nil
  }

  private static func move(for descriptor: Int32) -> Move? {
    var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
    guard fcntl(descriptor, F_GETPATH, &buffer) == 0, let end = buffer.firstIndex(of: 0),
      let path = String(bytes: buffer[..<end], encoding: .utf8)
    else { return nil }
    let pinned = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
    guard pinned >= 0 else { return nil }
    return Move(
      url: URL(fileURLWithPath: path).canonicalFileURL,
      file: FileHandle(fileDescriptor: pinned, closeOnDealloc: true))
  }
}
