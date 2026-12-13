import Foundation

final class DocumentFilePresenter: NSObject, NSFilePresenter, Sendable {
  let presentedItemURL: URL?
  let presentedItemOperationQueue: OperationQueue = .main

  private let onChange: @MainActor @Sendable () -> Void

  init(fileURL: URL, onChange: @escaping @MainActor @Sendable () -> Void) {
    presentedItemURL = fileURL
    self.onChange = onChange
    super.init()
  }

  func presentedItemDidChange() {
    Task { @MainActor [onChange] in
      onChange()
    }
  }
}
