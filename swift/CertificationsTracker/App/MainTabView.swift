import SwiftUI

struct MainTabView: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    TabView {
      Tab(L("navCertifications"), systemImage: "checkmark.seal") {
        NavigationStack { CertificationsView() }
      }
      Tab(L("navCourses"), systemImage: "graduationcap") {
        NavigationStack { CoursesView() }
      }
      Tab(L("navDashboard"), systemImage: "chart.bar.xaxis") {
        NavigationStack { DashboardView() }
      }
      Tab(L("searchCertifications"), systemImage: "magnifyingglass", role: .search) {
        NavigationStack { SearchView() }
      }
    }
    .tabBarMinimizeBehavior(.onScrollDown)
  }
}

struct SettingsToolbar: ToolbarContent {
  var body: some ToolbarContent {
    ToolbarItemGroup(placement: .topBarLeading) {
      NavigationLink {
        SettingsView()
      } label: {
        Image(systemName: "gearshape")
      }
      .accessibilityLabel(L("settings"))
      SyncToolbarButton()
    }
  }
}
