import CertsCore
import CertsData
import SwiftUI

/// Downloads a certificate file once and shows it: PDFs with PDFKit, scans as images.
struct FileViewerView: View {
  let title: String
  /// Returns the local copy of the file (downloading it if needed).
  let load: () async throws -> URL
  /// Downloads the file again, ignoring the saved copy. Without it there is no refresh button.
  var refresh: (() async throws -> URL)?
  @Environment(\.dismiss) private var dismiss
  @State private var file: URL?
  @State private var failed = false
  @State private var offlineMissing = false
  @State private var refreshing = false
  @State private var refreshFailed = false
  /// Bumped after a refresh: the file keeps its path, so the viewers must be rebuilt to show the new bytes.
  @State private var version = 0

  var body: some View {
    NavigationStack {
      Group {
        if let file {
          Group {
            if file.pathExtension.lowercased() == "pdf" {
              PDFKitView(url: file).ignoresSafeArea(edges: .bottom)
            } else if let image = UIImage(contentsOfFile: file.path) {
              ScrollView([.horizontal, .vertical]) {
                Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: .infinity)
              }
            } else {
              ContentUnavailableView(L("pdfLoadFailed"), systemImage: "doc.badge.ellipsis")
            }
          }
          .id(version)
        } else if failed {
          ContentUnavailableView {
            Label(L(offlineMissing ? "fileNotAvailableOffline" : "pdfLoadFailed"), systemImage: offlineMissing ? "icloud.slash" : "doc.badge.ellipsis")
          } actions: {
            Button(L("retry")) { Task { await fetch() } }.buttonStyle(.glassProminent)
          }
        } else {
          ProgressView()
        }
      }
      .navigationTitle(title)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) { Button(L("done")) { dismiss() } }
        if let file {
          ToolbarItem(placement: .primaryAction) { ShareLink(item: file) }
        }
        if refresh != nil, file != nil {
          ToolbarItem(placement: .primaryAction) {
            if refreshing {
              ProgressView()
            } else {
              Button(L("refreshFile"), systemImage: "arrow.clockwise") { Task { await reload() } }
            }
          }
        }
      }
      .alert(L("refreshFailed"), isPresented: $refreshFailed) {
        Button(L("ok"), role: .cancel) {}
      } message: {
        Text(L("refreshFailedMessage"))
      }
    }
    .task { await fetch() }
  }

  /// Downloads the file again. If that fails the file already on screen stays.
  private func reload() async {
    guard let refresh, !refreshing else { return }
    refreshing = true
    defer { refreshing = false }
    do {
      file = try await refresh()
      version += 1
    } catch {
      CertsLog.error("refresh file", error)
      refreshFailed = true
    }
  }

  private func fetch() async {
    failed = false
    offlineMissing = false
    do {
      file = try await load()
    } catch {
      CertsLog.error("open file", error)
      offlineMissing = (error as? FileAccessError) == .notAvailableOffline
      failed = true
    }
  }
}
