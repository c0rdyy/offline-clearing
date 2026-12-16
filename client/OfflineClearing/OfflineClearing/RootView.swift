// Каркас нового дизайна (docs/12_Новый_дизайн.md, шаг 2). До регистрации — экран
// регистрации. После — на iPhone три вкладки «Кошелёк», «Журнал», «Профиль» с панелью
// вкладок из макета; на Mac — боковая панель шириной 254 pt с разделами «Кошелёк»,
// «Журнал», «Синхронизация», «Профиль», «Служебное» (кадр «macOS · mac»).
// Профиль участника хранится здесь: его обновляют регистрация, синхронизация,
// пополнение резерва и сброс в «Служебном».
import SwiftUI
import ClearingProtocol
import ClientNetwork

/// Разделы приложения: на iPhone первые три — вкладки, на Mac все пять — в боковой панели.
enum AppSection: String, CaseIterable, Identifiable {
    case wallet, journal, sync, profile, service

    var id: String { rawValue }

    /// Вкладки iPhone (кадр «Кошелёк · home»). Синхронизация открывается с карточки
    /// на главном экране, «Служебное» — из профиля.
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

struct RootView: View {
    @State private var profile: ParticipantProfile? = AppProfile.load()
    /// Сообщение проверки после установки (прежняя регистрация удалена).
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
        // Сброс регистрации или новая регистрация: начать снова с «Кошелька».
        .onChange(of: profile?.participantId) { section = .wallet }
        // Приложение могло запуститься в фоне на заблокированном iPhone (этап E9): тогда
        // профиль не читался. После разблокировки прочитать его заново.
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            if installNotice == nil { installNotice = AppProfile.takeInstallNotice() }
            let fresh = AppProfile.load()
            if fresh != profile { profile = fresh }
        }
        // Автосинхронизация кладет новый сертификат в профиль и сообщает об изменении журнала.
        .onReceive(NotificationCenter.default.publisher(for: .journalChanged)) { _ in
            let fresh = AppProfile.load()
            if fresh != profile { profile = fresh }
        }
    }
}

/// Содержимое раздела в собственном стеке навигации.
private struct SectionContent: View {
    let section: AppSection
    @Binding var profile: ParticipantProfile?
    /// Переход в другой раздел: «Все записи» на главном экране, аватар — в профиль.
    var open: (AppSection) -> Void = { _ in }

    var body: some View {
        if let current = profile {
            switch section {
            case .wallet:
                WalletView(profile: $profile, open: open)
            case .journal:
                JournalView(profile: current) { profile = $0 }
            case .sync:
                SyncView(profile: current) { profile = $0 }
            case .profile:
                ProfileView(profile: $profile)
            case .service:
                ServiceView(profile: $profile)
            }
        }
    }
}

// MARK: - iPhone

#if os(iOS)
/// Три вкладки. Каждая держит свой стек навигации и создается при первом открытии;
/// при возврате на вкладку позиция в журнале сохраняется. Смена вкладок — растворение
/// за 160 мс. Панель вкладок видна только на корневых экранах, вложенные экраны ее закрывают.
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
            // Разделы Mac без своей вкладки на iPhone открываются из «Кошелька».
            if !AppSection.phoneTabs.contains(tab) { section = .wallet; return }
            opened.insert(tab)
        }
    }
}

/// Панель вкладок из макета: высота 56 pt над полосой жестов, линия сверху #E6E9F1,
/// значки 23 pt, подписи 12 pt; выбранная вкладка — синим и полужирным.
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
/// Окно Mac: боковая панель и раздел справа. Колонка «Сведения» справа от раздела
/// появится на шаге 11.
private struct MacShell: View {
    @Binding var profile: ParticipantProfile?
    @Binding var section: AppSection

    var body: some View {
        NavigationSplitView {
            MacSidebar(profile: profile, selection: $section)
                .navigationSplitViewColumnWidth(254)
                .toolbar(removing: .sidebarToggle)
        } detail: {
            NavigationStack {
                SectionContent(section: section, profile: $profile) { section = $0 }
            }
            .id(section)
        }
        .frame(minWidth: 900, minHeight: 640)
    }
}

/// Боковая панель из макета: фон #F4F5F9, аватар 42 pt с именем и коротким кодом,
/// пункты 48 pt со значками 20 pt; выбранный — на #E1E5FF синим полужирным.
private struct MacSidebar: View {
    let profile: ParticipantProfile?
    @Binding var selection: AppSection

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let profile {
                HStack(spacing: 14) {
                    InitialsAvatar(name: profile.name)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(profile.name).font(Theme.font(17, .bold)).tracking(-0.37)
                            .foregroundStyle(Theme.text).lineLimit(1)
                        Text(shortCode(profile.participantId)).font(Theme.footnote)
                            .foregroundStyle(Theme.secondary)
                    }
                }
                .padding(.horizontal, 26)
                .padding(.top, 16)
                .padding(.bottom, 30)
            }
            VStack(spacing: 9) {
                ForEach(AppSection.allCases) { item in
                    row(item)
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
            selection = item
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

/// Уведомление об исполнении, пока приложение на экране (этап E10). Скрывается само через
/// несколько секунд или по нажатию.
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
