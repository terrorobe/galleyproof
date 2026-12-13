import AppKit
import Foundation

@main
enum GalleyProofMain {
  @MainActor
  static func main() {
    if let status = ControlCLI.runIfRequested(arguments: CommandLine.arguments) {
      exit(status)
    }

    if CommandLine.arguments.contains("--verify-resources") {
      do {
        guard try WebAssets.shell().contains("window.renderDocument") else {
          throw WebAssets.Error.unreadable("rendering shell")
        }
        guard try WebAssets.reviewShell().contains("window.prepareReviewComparison") else {
          throw WebAssets.Error.unreadable("review shell")
        }
        print("Galley Proof resources OK")
        return
      } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(1)
      }
    }

    let launchRequests: [ControlRequest]
    do {
      launchRequests = try ViewerLaunch.requests(arguments: CommandLine.arguments)
    } catch {
      FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
      exit(2)
    }

    let instanceLock: ViewerInstanceLock
    do {
      guard
        let acquired = try ViewerInstanceLock.acquire(
          at: ViewerProfile.supportDirectory.appendingPathComponent("instance.lock"))
      else {
        // A second launch must not restore state, create a window, or replace the owner's socket.
        for request in launchRequests {
          var forwarded = false
          for _ in 0..<20 {
            if let response = try? ControlClient().send(request),
              response.ok
            {
              forwarded = true
              break
            }
            Thread.sleep(forTimeInterval: 0.1)  // Owner may still be starting.
          }
          if !forwarded {
            FileHandle.standardError.write(
              Data(
                "Could not forward \(request.path ?? "request") to the running Galley Proof.\n".utf8
              ))
          }
        }
        return
      }
      instanceLock = acquired
    } catch {
      FileHandle.standardError.write(Data("Could not start Galley Proof: \(error)\n".utf8))
      exit(1)
    }

    let application = NSApplication.shared
    let delegate = AppDelegate(instanceLock: instanceLock)
    application.setActivationPolicy(.regular)
    application.delegate = delegate
    application.run()
    withExtendedLifetime(delegate) {}
  }
}

enum ViewerLaunch {
  static func requests(arguments: [String]) throws -> [ControlRequest] {
    let values = Array(arguments.dropFirst())
    if values.first == "--review" {
      guard values.count == 2 else {
        throw GitReviewError(message: "Usage: GalleyProof --review <local-checkout>")
      }
      return [
        ControlRequest(
          command: .reviewOpen, path: URL(fileURLWithPath: values[1]).canonicalFileURL.path,
          focus: true)
      ]
    }
    guard !values.contains(where: { $0.hasPrefix("-") }) else {
      throw GitReviewError(
        message: "Unknown launch option. Use --review <local-checkout> or Markdown file paths.")
    }
    return values.map {
      ControlRequest(command: .open, path: URL(fileURLWithPath: $0).canonicalFileURL.path)
    }
  }
}
