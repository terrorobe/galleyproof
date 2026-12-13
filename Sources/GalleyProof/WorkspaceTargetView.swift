import SwiftUI

struct WorkspaceTargetBadge: View {
  @ObservedObject var status: WorkspaceTargetStatus

  var body: some View {
    if let badge = status.badge {
      Text(badge.text)
        .font(.caption)
        .workspaceBadge(badge.tone)
        .fixedSize()
        .accessibilityLabel(([badge.text] + status.badgeReasons).joined(separator: ", "))
        .help(
          ([badge.text] + status.badgeReasons + [status.badgeError].compactMap { $0 }).joined(
            separator: "\n"))
    }
  }
}

/// The link stays in the same toolbar slot on every inner tab. Opening the target and
/// acknowledging activity are separate actions.
struct WorkspaceTargetControl: View {
  @ObservedObject var status: WorkspaceTargetStatus

  var body: some View {
    HStack(spacing: 4) {
      if let target = status.target {
        Link(destination: target.url) {
          HStack(spacing: 4) {
            Image(systemName: "arrow.up.right.square")
            if status.isTrackingIssue {
              Text(
                "Tracking issue: \(target.owner)/\(target.repository)#\(String(target.number)) · \(status.linkState.styledText)"
              )
            } else {
              Text("\(target.kind == .issue ? "Issue" : "PR") #\(String(target.number))")
            }
          }
        }.help(target.url.absoluteString)
      }
      Button {
        status.showingEditor.toggle()
      } label: {
        if status.target != nil {
          Image(systemName: status.error == nil ? "chevron.down" : "exclamationmark.triangle")
            .foregroundStyle(status.error == nil ? Color.primary : WorkspaceTone.attention.ink)
        } else {
          HStack(spacing: 4) {
            Image(systemName: "link")
            Text("Link issue or PR…")
          }
        }
      }
      .accessibilityLabel("Workspace link and status")
      .help("View posting status, mark activity seen, or change the workspace link")
    }
    .font(.callout).buttonStyle(.borderless).fixedSize()
    .popover(isPresented: $status.showingEditor, arrowEdge: .bottom) {
      WorkspaceTargetEditor(status: status).id(status.target)
    }
  }
}

extension WorkspaceTargetLabel {
  fileprivate var styledText: Text { Text(text).foregroundColor(tone.ink) }
}

private struct WorkspaceTargetEditor: View {
  @ObservedObject var status: WorkspaceTargetStatus
  @State private var url = ""
  @State private var names = ""
  @State private var showSettings = false

  private var proposed: GitHubWorkspaceTarget? {
    URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines))
      .flatMap(GitHubWorkspaceTarget.init(url:))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Workspace issue or pull request").font(.headline)
      TextField("https://github.com/owner/repo/pull/123", text: $url)
        .textFieldStyle(.roundedBorder).accessibilityLabel("Issue or pull request URL")
      HStack {
        Button("Set link") { if let proposed { status.bind(proposed) } }
          .disabled(proposed == nil || proposed == status.target)
        if status.canUsePrimary { Button("Use primary body") { status.usePrimary() } }
        if status.target != nil { Button("Remove link") { status.bind(nil) } }
      }
      if let target = status.target {
        Divider()
        Text(
          "\(target.kind == .issue ? "Issue" : "PR") #\(String(target.number)) · \(status.linkState.styledText)"
        ).font(.headline)
        ForEach(status.reasons, id: \.text) { $0.styledText }
        if let date = status.lastChecked {
          Text("Last checked: \(date.formatted())").font(.caption).foregroundStyle(.secondary)
        }
        HStack {
          Button("Mark seen") { status.markSeen() }.disabled(!status.unread)
          Button(status.refreshing ? "Checking…" : "Refresh") { status.refresh() }
            .disabled(status.refreshing)
        }
        Divider()
        DisclosureGroup(
          "Ignored required checks for \(target.host)/\(target.owner)", isExpanded: $showSettings
        ) {
          VStack(alignment: .leading) {
            Text("One exact check name per line. Applies to every workspace in this organization.")
              .font(.caption)
            TextEditor(text: $names).font(.system(.caption, design: .monospaced)).frame(height: 62)
              .accessibilityLabel("Ignored required checks")
            Button("Save check names") {
              status.settings.setNames(names.components(separatedBy: .newlines), for: target)
              showSettings = false
            }
          }
        }
        .onChange(of: showSettings) { _, open in
          if open { names = status.settings.names(for: target).joined(separator: "\n") }
        }
      }
      if let error = status.error {
        Text(error).font(.callout).foregroundStyle(WorkspaceTone.negative.ink)
      }
    }
    .onAppear { url = status.target?.url.absoluteString ?? "" }
    .padding(16).frame(width: 415)
  }
}
