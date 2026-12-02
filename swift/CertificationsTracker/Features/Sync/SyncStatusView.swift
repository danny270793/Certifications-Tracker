import CertsCore
import CertsData
import SwiftUI

/// Everything about syncing in one place: the state of the connection, the changes still
/// waiting to be sent, and the ones that hit a problem, with a way out for each.
struct SyncStatusView: View {
  @Environment(AppModel.self) private var model
  @State private var discarding: PendingOp?

  var body: some View {
    List {
      statusSection
      let attention = model.outbox.filter { $0.status != .pending }
      if !attention.isEmpty {
        Section {
          ForEach(attention) { row($0) }
        } header: {
          HStack {
            Text(L("syncAttentionSection"))
            Spacer()
            if attention.contains(where: { $0.status == .failed }) {
              Button(L("syncRetryAll")) { Task { await model.retryAllFailed() } }
                .font(.footnote).textCase(nil)
            }
          }
        }
      }
      let waiting = model.outbox.filter { $0.status == .pending }
      if !waiting.isEmpty {
        Section {
          ForEach(waiting) { row($0) }
        } header: {
          Text(L("syncWaitingSection"))
        } footer: {
          Text(L("syncWaitingBody"))
        }
      }
      if model.filesMissing > 0 {
        Section(L("syncFilesSection")) {
          Text(L("syncFilesMissing", model.filesMissing))
          if !model.downloadOnCellular {
            Text(L("syncFilesCellularHint")).font(.footnote).foregroundStyle(.secondary)
          }
        }
      }
    }
    .navigationTitle(L("syncTitle"))
    .navigationBarTitleDisplayMode(.inline)
    .refreshable { await model.reload() }
    .confirmationDialog(
      L("syncDiscardTitle"), isPresented: Binding(get: { discarding != nil }, set: { if !$0 { discarding = nil } }),
      titleVisibility: .visible, presenting: discarding
    ) { op in
      Button(L("syncDiscard"), role: .destructive) { Task { await model.discard(op) } }
    } message: { _ in
      Text(L("syncDiscardMessage"))
    }
  }

  // MARK: Status

  private var statusSection: some View {
    Section {
      HStack {
        Label(statusText, systemImage: statusSymbol)
          .foregroundStyle(statusColor)
        Spacer()
        if model.isSyncing { ProgressView() }
      }
      LabeledContent(
        L("syncLastSync"),
        value: model.lastSyncAt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? L("syncNever"))
      Button {
        Task { await model.reload() }
      } label: {
        Label(L("syncNow"), systemImage: "arrow.triangle.2.circlepath")
      }
      .disabled(model.isSyncing || !model.isOnline)
    } footer: {
      if case .failed(let message) = model.phase { Text(message) }
    }
  }

  private var statusText: String {
    switch model.phase {
    case .syncing: L("syncStatusSyncing")
    case .offline: L("syncStatusOffline")
    case .failed: L("syncStatusFailed")
    case .idle:
      model.attentionCount > 0 ? L("syncStatusAttention") : model.waitingCount > 0 ? L("syncStatusWaiting") : L("syncStatusUpToDate")
    }
  }

  private var statusSymbol: String {
    switch model.phase {
    case .syncing: "arrow.triangle.2.circlepath"
    case .offline: "icloud.slash"
    case .failed: "exclamationmark.icloud"
    case .idle: model.attentionCount > 0 ? "exclamationmark.triangle.fill" : model.waitingCount > 0 ? "icloud.and.arrow.up" : "checkmark.icloud"
    }
  }

  private var statusColor: Color {
    switch model.phase {
    case .failed: .red
    case .offline: .secondary
    default: model.attentionCount > 0 ? .orange : .primary
    }
  }

  // MARK: One change

  private func row(_ op: PendingOp) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .firstTextBaseline) {
        VStack(alignment: .leading, spacing: 2) {
          Text(op.title.isEmpty ? "—" : op.title).font(.headline)
          Text("\(kindText(op)) · \(actionText(op))").font(.footnote).foregroundStyle(.secondary)
        }
        Spacer()
        Image(systemName: symbol(op)).foregroundStyle(color(op))
      }
      switch op.status {
      case .pending:
        EmptyView()
      case .failed:
        Text(op.lastError ?? L("syncFailedBody")).font(.footnote).foregroundStyle(.red)
        actions(op) {
          Button(L("retry")) { Task { await model.retry(op) } }
          discardButton(op)
        }
      case .conflict:
        let deleted = op.conflict?.serverDeleted == true
        Text(L(deleted ? "syncDeletedBody" : "syncConflictBody")).font(.footnote).foregroundStyle(.orange)
        actions(op) {
          Button(L(deleted ? "syncRecreate" : "syncKeepMine")) { Task { await model.keepMine(op) } }
          Button(L(deleted ? "syncDeleteHere" : "syncUseServer")) { Task { await model.useServer(op) } }
          discardButton(op)
        }
      }
    }
    .padding(.vertical, 2)
    .swipeActions(edge: .trailing) {
      if op.status == .pending { Button(L("syncDiscard"), role: .destructive) { discarding = op } }
    }
  }

  private func actions(_ op: PendingOp, @ViewBuilder _ buttons: () -> some View) -> some View {
    HStack(spacing: 8) { buttons() }
      .buttonStyle(.bordered)
      .controlSize(.small)
  }

  private func discardButton(_ op: PendingOp) -> some View {
    Button(L("syncDiscard"), role: .destructive) { discarding = op }
  }

  private func kindText(_ op: PendingOp) -> String {
    op.kind == .certification ? L("syncKindCertification") : L("syncKindCourse")
  }

  private func actionText(_ op: PendingOp) -> String {
    op.action == .delete ? L("opDelete") : op.isCreate ? L("opCreate") : L("opEdit")
  }

  private func symbol(_ op: PendingOp) -> String {
    switch op.status {
    case .pending: "clock"
    case .failed: "exclamationmark.circle.fill"
    case .conflict: "arrow.triangle.branch"
    }
  }

  private func color(_ op: PendingOp) -> Color {
    switch op.status {
    case .pending: .secondary
    case .failed: .red
    case .conflict: .orange
    }
  }
}

// MARK: Toolbar button, banner and row marker

/// The cloud icon next to the settings gear. Its look says what is going on at a glance.
struct SyncToolbarButton: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    NavigationLink {
      SyncStatusView()
    } label: {
      Image(systemName: symbol)
        .symbolEffect(.rotate, isActive: model.isSyncing)
        .foregroundStyle(model.attentionCount > 0 ? Color.orange : Color.primary)
        .overlay(alignment: .topTrailing) {
          if count > 0 {
            Text("\(count)")
              .font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
              .padding(.horizontal, 4).frame(minWidth: 14, minHeight: 14)
              .background(model.attentionCount > 0 ? Color.orange : Color.accentColor, in: Capsule())
              .offset(x: 8, y: -6)
          }
        }
    }
    .accessibilityLabel(L("syncTitle"))
  }

  private var count: Int { model.attentionCount > 0 ? model.attentionCount : model.waitingCount }

  private var symbol: String {
    if model.attentionCount > 0 { return "exclamationmark.icloud" }
    if model.isSyncing { return "arrow.triangle.2.circlepath.icloud" }
    if !model.isOnline || model.phase == .offline { return "icloud.slash" }
    if model.waitingCount > 0 { return "icloud.and.arrow.up" }
    return "checkmark.icloud"
  }
}

/// A strip at the top of the lists, only when there is something to say.
struct SyncBanner: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    if let info {
      NavigationLink {
        SyncStatusView()
      } label: {
        Label(info.text, systemImage: info.symbol)
          .font(.footnote)
          .foregroundStyle(info.warning ? Color.orange : Color.primary)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 16)
          .padding(.vertical, 8)
          .background(.tertiary.opacity(0.25))
      }
      .buttonStyle(.plain)
    }
  }

  private var info: (text: String, symbol: String, warning: Bool)? {
    if model.attentionCount > 0 {
      return (L("bannerAttention", model.attentionCount), "exclamationmark.triangle.fill", true)
    }
    if !model.isOnline || model.phase == .offline {
      let text = model.waitingCount > 0 ? L("bannerOfflineWaiting", model.waitingCount) : L("bannerOffline")
      return (text, "icloud.slash", false)
    }
    if model.filesTotal > model.filesDone, model.isSyncing {
      return (L("bannerFiles", model.filesDone, model.filesTotal), "arrow.down.circle", false)
    }
    return nil
  }
}

/// The little marker on a record that hasn't been sent yet, or has a problem.
struct SyncMarker: View {
  @Environment(AppModel.self) private var model
  let kind: EntityKind
  let id: String

  var body: some View {
    switch model.badge(kind, id) {
    case .none:
      EmptyView()
    case .waiting:
      Image(systemName: "icloud.and.arrow.up").foregroundStyle(.secondary).font(.caption)
        .accessibilityLabel(L("badgeWaiting"))
    case .failed:
      Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red).font(.caption)
        .accessibilityLabel(L("badgeProblem"))
    case .conflict:
      Image(systemName: "arrow.triangle.branch").foregroundStyle(.orange).font(.caption)
        .accessibilityLabel(L("badgeProblem"))
    }
  }
}

/// Shown instead of the lists on a brand-new install, until the first download is done.
struct FirstSyncView: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    Group {
      if let error = model.loadError {
        ContentUnavailableView {
          Label(error, systemImage: "wifi.exclamationmark")
        } actions: {
          Button(L("retry")) { Task { await model.reload() } }.buttonStyle(.glassProminent)
        }
      } else {
        ProgressView(L("downloadingData")).frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
  }
}
