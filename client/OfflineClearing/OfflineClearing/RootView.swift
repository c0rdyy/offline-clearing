import SwiftUI
import ClearingProtocol
import ClientNetwork

/// Разделы приложения. На iPhone три из них доступны как вкладки, на Mac все пять находятся
/// в боковой панели.
enum AppSection: String, CaseIterable, Identifiable {
    case wallet, journal, sync, profile, service

    var id: String { rawValue }

    /// Вкладки на iPhone. Синхронизация открывается с главного экрана, «Служебное» из профиля.
    static let phoneTabs: [AppSection] = [.wallet, .journal, .profile]

    var title: String {
        switch self {
        case .wallet: return "Кошелёк"
        case .journal: return "Журнал"
        case .sync: return "Синхронизация"
        case .profile: return "Профиль"
        case .service: return "Служебное"
        }
    }

    var icon: Icon {
        switch self {
        case .wallet: return .wallet
        case .journal: return .clock
        case .sync: return .sync
        case .profile: return .profile
        case .service: return .service
        }
    }
}

/// Корневой экран: регистрация, а после нее разделы приложения.
///
/// Здесь хранится профиль участника. Его обновляют регистрация, синхронизация, пополнение
/// резерва и сброс регистрации.
struct RootView: View {
    @State private var profile: ParticipantProfile? = AppProfile.load()
    /// Сообщение о том, что регистрация прежней установки удалена.
    @State private var installNotice: String? = AppProfile.takeInstallNotice()
    @State private var section: AppSection = .wallet
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if profile != nil {
                #if os(macOS)
                MacShell(profile: $profile, section: $section)
                #else
                PhoneShell(profile: $profile, section: $section)
                #endif
            } else {
                NavigationStack {
                    RegistrationView(profile: $profile)
                }
            }
        }
        .overlay(alignment: .top) { NoticeBanner() }
        .alert("Регистрация", isPresented: Binding(get: { installNotice != nil },
                                                    set: { if !$0 { installNotice = nil } })) {
            Button("Понятно", role: .cancel) {}
        } message: {
            Text(installNotice ?? "")
        }
        // После регистрации или сброса показываем главный экран.
        .onChange(of: profile?.participantId) { section = .wallet }
        // Если приложение запустилось в фоне на заблокированном iPhone, профиль прочитать не
        // удалось. Читаем его снова после разблокировки.
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            if installNotice == nil { installNotice = AppProfile.takeInstallNotice() }
            let fresh = AppProfile.load()
            if fresh != profile { profile = fresh }
        }
        // Синхронизация могла сохранить в профиле новый сертификат.
        .onReceive(NotificationCenter.default.publisher(for: .journalChanged)) { _ in
            let fresh = AppProfile.load()
            if fresh != profile { profile = fresh }
        }
    }
}

/// Содержимое раздела с собственной навигацией.
private struct SectionContent: View {
    let section: AppSection
    @Binding var profile: ParticipantProfile?
    /// Открывает другой раздел, например журнал с главного экрана.
    var open: (AppSection) -> Void = { _ in }

    var body: some View {
        if let current = profile {
            switch section {
            case .wallet:
                WalletView(profile: $profile, open: open)
            case .journal:
                JournalView(profile: current) { profile = $0 }
            case .sync:
                // Это корневой экран раздела, возвращаться с него некуда.
                SyncView(profile: current, showsBack: false) { profile = $0 }
            case .profile:
                ProfileView(profile: $profile)
            case .service:
                ServiceView(profile: $profile, showsBack: false)
            }
        }
    }
}

// MARK: - iPhone

#if os(iOS)
/// Три вкладки приложения на iPhone.
///
/// Вкладка создается при первом открытии и сохраняет свое состояние. Панель вкладок видна
/// только на корневых экранах.
private struct PhoneShell: View {
    @Binding var profile: ParticipantProfile?
    @Binding var section: AppSection
    @State private var opened: Set<AppSection> = [.wallet]

    var body: some View {
        ZStack {
            ForEach(AppSection.phoneTabs) { tab in
                if opened.contains(tab) {
                    NavigationStack {
                        SectionContent(section: tab, profile: $profile) { section = $0 }
                            .safeAreaInset(edge: .bottom, spacing: 0) {
                                PhoneTabBar(selection: $section)
                            }
                    }
                    .opacity(section == tab ? 1 : 0)
                    .allowsHitTesting(section == tab)
                    .accessibilityHidden(section != tab)
                }
            }
        }
        .animation(Theme.tabTransition, value: section)
        .onChange(of: section, initial: true) { _, tab in
            // У синхронизации и «Служебного» нет своей вкладки на iPhone.
            if !AppSection.phoneTabs.contains(tab) { section = .wallet; return }
            opened.insert(tab)
        }
    }
}

/// Панель вкладок внизу экрана.
struct PhoneTabBar: View {
    @Binding var selection: AppSection

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Theme.line).frame(height: 1)
            HStack(spacing: 0) {
                ForEach(AppSection.phoneTabs) { tab in
                    let selected = tab == selection
                    Button {
                        selection = tab
                    } label: {
                        VStack(spacing: 4) {
                            AppIcon(icon: tab.icon, size: 23)
                            Text(tab.title)
                                .font(selected ? Theme.smallBold : Theme.small)
                                .tracking(-0.26)
                        }
                        .foregroundStyle(selected ? Theme.primary : Theme.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 13)
                        .padding(.bottom, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
        .background(Color.white.ignoresSafeArea(edges: .bottom))
    }
}
#endif

// MARK: - Mac

#if os(macOS)
/// Окно на Mac: боковая панель слева, выбранный раздел справа.
///
/// Выбор пункта в боковой панели, в том числе уже открытого, показывает раздел с начала.
private struct MacShell: View {
    @Binding var profile: ParticipantProfile?
    @Binding var section: AppSection
    /// Увеличивается при каждом выборе раздела, чтобы его навигация создавалась заново.
    @State private var visit = 0

    var body: some View {
        HStack(spacing: 0) {
            MacSidebar(profile: profile, selection: section) { item in
                section = item
                visit += 1
            }
            .frame(width: 254)
            Divider().overlay(Theme.line)
            NavigationStack {
                SectionContent(section: section, profile: $profile) { item in
                    section = item
                    visit += 1
                }
            }
            .id("\(section.rawValue)-\(visit)")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.white)
        }
        .toolbar(.hidden, for: .windowToolbar)
        .frame(minWidth: 900, minHeight: 640)
    }
}

/// Боковая панель с именем участника и списком разделов.
private struct MacSidebar: View {
    let profile: ParticipantProfile?
    let selection: AppSection
    let onSelect: (AppSection) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let profile {
                HStack(spacing: 14) {
                    InitialsAvatar(name: profile.name)
                    Text(profile.name).font(Theme.font(17, .bold)).tracking(-0.37)
                        .foregroundStyle(Theme.text).lineLimit(1)
                }
                .padding(.horizontal, 26)
                .padding(.top, 52)
                .padding(.bottom, 30)
            }
            VStack(spacing: 9) {
                ForEach(Array(AppSection.allCases.enumerated()), id: \.element) { index, item in
                    row(item)
                        // Разделы открываются сочетаниями от ⌘1 до ⌘5.
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                        .help("\(item.title) (⌘\(index + 1))")
                }
            }
            .padding(.horizontal, 16)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.surface)
    }

    private func row(_ item: AppSection) -> some View {
        let selected = item == selection
        return Button {
            onSelect(item)
        } label: {
            HStack(spacing: 14) {
                AppIcon(icon: item.icon, size: 20)
                    .foregroundStyle(selected ? Theme.primary : Theme.text)
                Text(item.title)
                    .font(selected ? Theme.bodyBold : Theme.body)
                    .tracking(-0.35)
                    .foregroundStyle(selected ? Theme.primary : Theme.text)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 17)
            .frame(height: 48)
            .background(selected ? Theme.sidebarSelection : .clear,
                        in: RoundedRectangle(cornerRadius: 13))
            .contentShape(RoundedRectangle(cornerRadius: 13))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
#endif

// MARK: - Баннер исполнения

/// Баннер об исполнении платежа. Скрывается по нажатию или через несколько секунд.
private struct NoticeBanner: View {
    var body: some View {
        if let notice = AppNotifications.shared.banner {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(notice.title).font(.headline)
                    Text(notice.body).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .shadow(radius: 6, y: 2)
            .padding(.horizontal)
            .padding(.top, 4)
            .transition(.move(edge: .top).combined(with: .opacity))
            .onTapGesture { AppNotifications.shared.dismissBanner() }
            .accessibilityElement(children: .combine)
        }
    }
}

#Preview {
    RootView()
}
