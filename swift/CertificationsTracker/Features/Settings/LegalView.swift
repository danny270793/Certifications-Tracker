import SwiftUI

enum LegalKind: String, Identifiable, Hashable {
  case about, privacy, terms
  var id: String { rawValue }
  var title: String {
    switch self {
    case .about: L("settingsAboutApp")
    case .privacy: L("settingsPrivacyPolicy")
    case .terms: L("settingsTermsOfUse")
    }
  }
}

struct LegalView: View {
  var kind: LegalKind

  private var version: String {
    let info = Bundle.main.infoDictionary
    return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
  }

  var body: some View {
    List {
      switch kind {
      case .about:
        Section {
          VStack(spacing: 10) {
            Image("AppIconImage").resizable().frame(width: 84, height: 84).clipShape(.rect(cornerRadius: 19))
            Text(L("appTitle")).font(.title2.bold())
            Text(L("settingsAboutTagline")).foregroundStyle(.secondary).multilineTextAlignment(.center)
          }
          .frame(maxWidth: .infinity)
          .listRowBackground(Color.clear)
        }
        Section {
          LabeledContent(L("settingsAboutVersionLabel"), value: version)
        }
        Section {
          Label(L("settingsAboutBulletList"), systemImage: "checkmark.seal")
          Label(L("settingsAboutBulletTags"), systemImage: "tag")
          Label(L("settingsAboutBulletPDF"), systemImage: "doc.richtext")
          Label(L("settingsAboutBulletCourses"), systemImage: "graduationcap")
          Label(L("settingsAboutBulletDashboard"), systemImage: "chart.bar.xaxis")
        } header: {
          Text(L("settingsAboutFeaturesHeading"))
        }
        Section {
          Text(L("settingsAboutDataBody"))
        } header: {
          Text(L("settingsAboutDataHeading"))
        }
        Section {
          DeveloperCard()
          DeveloperLink(L("settingsAboutDeveloperGithub"), image: "brand-github", url: "https://github.com/danny270793")
          DeveloperLink(L("settingsAboutDeveloperYoutube"), image: "brand-youtube", url: "https://www.youtube.com/channel/UC5MAQWU2s2VESTXaUo-ysgg")
          DeveloperLink(L("settingsAboutDeveloperLinkedin"), image: "brand-linkedin", url: "https://www.linkedin.com/in/danny270793/")
          DeveloperLink(L("settingsAboutDeveloperWebsite"), systemImage: "globe", url: "https://danny270793.github.io/")
        } header: {
          Text(L("settingsAboutDeveloperHeading"))
        }
      case .privacy:
        Text(L("settingsPrivacyTagline")).font(.footnote).foregroundStyle(.secondary)
        section(L("settingsPrivacyDataTitle"), L("settingsPrivacyDataBody"))
        section(L("settingsPrivacyInfraTitle"), L("settingsPrivacyInfraBody"))
        section(L("settingsPrivacySharingTitle"), L("settingsPrivacySharingBody"))
        section(L("settingsPrivacyNoticeTitle"), L("settingsPrivacyNoticeBody"))
      case .terms:
        Text(L("settingsTermsTagline")).font(.footnote).foregroundStyle(.secondary)
        section(L("settingsTermsAcceptanceTitle"), L("settingsTermsAcceptanceBody"))
        section(L("settingsTermsResponsibilitiesTitle"), L("settingsTermsResponsibilitiesBody"))
        section(L("settingsTermsDisclaimerTitle"), L("settingsTermsDisclaimerBody"))
        section(L("settingsTermsLiabilityTitle"), L("settingsTermsLiabilityBody"))
        section(L("settingsTermsNoticeTitle"), L("settingsTermsNoticeBody"))
      }
    }
    .navigationTitle(kind.title)
  }

  private func section(_ title: String, _ body: String) -> some View {
    Section {
      Text(body)
    } header: {
      Text(title)
    }
  }
}

private struct DeveloperCard: View {
  var body: some View {
    HStack(spacing: 16) {
      AsyncImage(url: URL(string: "https://danny270793.github.io/astro/profile.BnB2PHPK_1xtFya.webp")) { image in
        image.resizable().scaledToFill()
      } placeholder: {
        Color.secondary.opacity(0.2)
      }
      .frame(width: 64, height: 64)
      .clipShape(Circle())
      VStack(alignment: .leading, spacing: 2) {
        Text("Danny Vaca").font(.headline)
        Link("danny270793@icloud.com", destination: URL(string: "mailto:danny270793@icloud.com")!)
          .font(.subheadline)
      }
    }
    .padding(.vertical, 4)
  }
}

private struct DeveloperLink: View {
  enum Icon {
    case asset(String)
    case system(String)
  }

  let title: String
  let icon: Icon
  let url: URL

  init(_ title: String, image: String, url: String) {
    self.title = title
    self.icon = .asset(image)
    self.url = URL(string: url)!
  }

  init(_ title: String, systemImage: String, url: String) {
    self.title = title
    self.icon = .system(systemImage)
    self.url = URL(string: url)!
  }

  var body: some View {
    Link(destination: url) {
      switch icon {
      case .asset(let name):
        Label { Text(title) } icon: { Image(name) }
      case .system(let name):
        Label(title, systemImage: name)
      }
    }
  }
}
