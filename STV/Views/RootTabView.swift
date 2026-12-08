import SwiftUI

private struct HomeScrollChromeHiddenKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var homeScrollChromeHidden: Bool {
        get { self[HomeScrollChromeHiddenKey.self] }
        set { self[HomeScrollChromeHiddenKey.self] = newValue }
    }

}

/// 首页 chrome 显隐：内容上滑（offset 增大）收起顶部/底部栏，下滑或回到顶部恢复。
/// 用真实滚动偏移而不是手势方向判断，横滑翻来源、回弹、切页都不会误触发。
@MainActor
final class HomeChrome: ObservableObject {
    @Published private(set) var hidden = false
    private var lastY: CGFloat?
    private var travel: CGFloat = 0
    private var direction: CGFloat = 0
    /// 收起/展开会改变页面顶部 inset，滚动偏移随之跳变；这段时间内的报告只记录不判定。
    private var resumeAt: TimeInterval = 0

    func report(y: CGFloat) {
        guard Date().timeIntervalSinceReferenceDate >= resumeAt else { lastY = y; return }
        guard let previous = lastY else { lastY = y; return }
        let dy = y - previous
        lastY = y
        // 切页 / scrollTo 造成的跳变不是用户滚动。
        if abs(dy) > 140 { travel = 0; direction = 0; return }
        guard abs(dy) >= 0.5 else { return }
        let sign: CGFloat = dy > 0 ? 1 : -1
        if sign != direction { travel = 0; direction = sign }
        travel += dy
        if hidden {
            if travel <= -16 || y <= 4 { set(false) }
        } else if travel >= 28 && y > 56 {
            set(true)
        }
    }

    func reset() {
        lastY = nil
        travel = 0
        direction = 0
        resumeAt = 0
        set(false)
    }

    private func set(_ value: Bool) {
        travel = 0
        guard hidden != value else { return }
        resumeAt = Date().timeIntervalSinceReferenceDate + 0.45
        withAnimation(DS.select) { hidden = value }
    }
}

private struct HomeChromeKey: EnvironmentKey {
    static let defaultValue: HomeChrome? = nil
}

extension EnvironmentValues {
    /// 根页面共享的 chrome 状态；未注入时（预览 / 二级页）为 nil，滚动跟踪自动失效。
    var homeChrome: HomeChrome? {
        get { self[HomeChromeKey.self] }
        set { self[HomeChromeKey.self] = newValue }
    }
}

private struct ChromeScrollTracking: ViewModifier {
    @Environment(\.homeChrome) private var chrome
    func body(content: Content) -> some View {
        content.compatOnScrollYContinuous { y in chrome?.report(y: y) }
    }
}

extension View {
    /// 根页面滚动联动底部导航栏：与首页同一套方向判定。
    func chromeScrollTracking() -> some View { modifier(ChromeScrollTracking()) }
}

/// 五个可见根 Tab（搜索保留独立导航栈） + 窄屏底部悬浮玻璃胶囊 / 平板宽屏左侧悬浮玻璃导航轨（系统 TabBar 隐藏）。
/// 导航栏只在根页面显示；进入详情 / 播放器等二级页面时隐藏。
struct RootTabView: View {
    @State private var tab = Int(ProcessInfo.processInfo.environment["STV_TAB"] ?? "") ?? 0
    @State private var paths = [NavigationPath(), NavigationPath(), NavigationPath(), NavigationPath(), NavigationPath()]
    @StateObject private var chrome = HomeChrome()
    @AppStorage("stv.home.showFootballLive") private var showFootballLive = true

    static let allItems: [(Int, String, String)] = [
        (0, "首页", "house.fill"),
        (1, "TVBox", "tv.fill"),
        (2, "找剧", "square.grid.2x2.fill"),
        (4, "赛事", "sportscourt.fill"),
        (3, "我的", "person.crop.circle.fill")
    ]
    var body: some View {
        GeometryReader { geo in
            let metrics = LayoutMetrics(width: geo.size.width, height: geo.size.height,
                                        safeTop: geo.safeAreaInsets.top, safeBottom: geo.safeAreaInsets.bottom)
            let showFootballLiveTab = showFootballLive
            let navItems = Self.allItems.filter { $0.0 != 4 || showFootballLiveTab }
            let showNav = paths[tab].isEmpty
            let showBottomBar = showNav && !metrics.useRail && !chrome.hidden
            HStack(spacing: 0) {
                // The spring belongs to the bars alone: attached to the whole tree (as it was) every push and pop animated
                // the layout of all five navigation stacks.
                Group {
                    if showNav && metrics.useRail {
                        GlassNavigationRail(selection: $tab, items: navItems) { i in
                            if i == tab { paths[i] = NavigationPath() }
                        }
                        .transition(.move(edge: .leading).combined(with: .opacity))
                    }
                }
                .animation(DS.select, value: showNav && metrics.useRail)
                TabView(selection: $tab) {
                    Stack(path: $paths[0], reserveBottomBar: false) { HomeView() }.tag(0)
                    Stack(path: $paths[1]) { TVBoxHubView() }.tag(1)
                    Stack(path: $paths[2]) { CategoryView() }.tag(2)
                    Stack(path: $paths[3]) { ProfileView() }.tag(3)
                    // 赛事模块与 TVBox 一样是独立一级页面：根页面隐藏导航栏，
                    // 导航栏可见性由模块内的页面自己声明，不在 NavigationStack 外层覆盖。
                    Stack(path: $paths[4]) { FootballLiveModuleView() }.tag(4)
                }
                .tint(STVTheme.accent)
                .environment(\.homeScrollChromeHidden, chrome.hidden)
                .environment(\.homeChrome, chrome)
                .environmentObject(chrome)
                .overlay(alignment: .bottom) {
                    Group {
                        if showBottomBar {
                            GlassTabBar(selection: $tab, items: navItems) { i in
                                if i == tab { paths[i] = NavigationPath() }
                            }
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    .animation(DS.select, value: showBottomBar)
                }
                .compatOnChange(of: tab) { _ in
                    chrome.reset()
                }
                .compatOnChange(of: showFootballLiveTab) { enabled in
                    if !enabled && tab == 4 {
                        tab = 0
                    }
                }
                .compatOnChange(of: showNav) { visible in
                    if !visible {
                        chrome.reset()
                    }
                }
            }
            .environment(\.layoutMetrics, metrics)
        }
        .onAppear {
            Router.handler = { r in paths[tab].append(r) }
            #if DEBUG
            if ProcessInfo.processInfo.environment["STV_TD_OPEN"] == "1" { Router.push(.tdlib) }
            #endif
        }
        // Cold start: restore a saved TDLib login (no network login, nothing is sent).
        .task { await TDLibService.shared.bootstrap() }
    }
}

private struct Stack<V: View>: View {
    @Binding var path: NavigationPath
    var reserveBottomBar: Bool = true
    @ViewBuilder var content: V
    @Namespace private var ns
    var body: some View {
        NavigationStack(path: $path) {
            content
                .toolbar(.hidden, for: .tabBar)
                .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: reserveBottomBar && path.isEmpty ? GlassTabBar.clearance : 0) }
                .routes()
        }
        .environment(\.zoomNS, ns)
        .environment(\.appNavigationPath, $path)
    }
}

struct GlassTabBar: View {
    static let clearance: CGFloat = 72
    @Binding var selection: Int
    let items: [(Int, String, String)]
    var searchTag: Int? = nil
    var onReselect: (Int) -> Void = { _ in }
    @Namespace private var ns
    var body: some View {
        LiquidGlassGroup(spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    ForEach(items.indices, id: \.self) { i in
                        NavBarItem(title: items[i].1, symbol: items[i].2, on: items[i].0 == selection, height: 48, ns: ns) { pick(items[i].0) }
                            .accessibilityIdentifier("tab.\(items[i].0)")
                    }
                }
                .padding(6)
                .liquidGlassCapsule(interactive: true)

                if let searchTag {
                    NavSearchButton(on: selection == searchTag, size: 60) { pick(searchTag) }
                }
            }
        }
        .frame(maxWidth: 420)
        .padding(.horizontal, 16)
        .padding(.bottom, -8)
    }

    private func pick(_ i: Int) {
        if i == selection { onReselect(i) } else { withAnimation(DS.select) { selection = i } }
    }
}

/// One destination of the tab bar / rail; the selection thumb slides between neighbours.
private struct NavBarItem: View {
    let title: String
    let symbol: String
    let on: Bool
    let height: CGFloat
    let ns: Namespace.ID
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: symbol).font(.system(size: 17, weight: on ? .semibold : .regular)).frame(height: 20)
                Text(title).font(.system(size: 11, weight: on ? .semibold : .medium))
            }
            .foregroundStyle(on ? STVTheme.accent : STVTheme.secondary)
            .frame(maxWidth: .infinity).frame(height: height)
            .background {
                if on {
                    Capsule(style: .continuous).fill(STVTheme.glassBorder).matchedGeometryEffect(id: "pill", in: ns)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(PressScale(scale: 0.94))
        .accessibilityLabel(title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

private struct NavSearchButton: View {
    let on: Bool
    let size: CGFloat
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 19, weight: on ? .bold : .semibold))
                .foregroundStyle(on ? STVTheme.accent : STVTheme.text)
                .frame(width: size, height: size)
                .liquidGlass(Circle(), interactive: true)
                .contentShape(Circle())
        }
        .buttonStyle(PressScale(scale: 0.94))
        .accessibilityLabel("搜索")
        .accessibilityIdentifier("tab.search")
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Vertical floating glass navigation rail for Expanded iPad / Stage Manager widths (>= 840pt).
struct GlassNavigationRail: View {
    @Binding var selection: Int
    let items: [(Int, String, String)]
    var searchTag: Int? = nil
    var onReselect: (Int) -> Void = { _ in }
    @Namespace private var ns
    var body: some View {
        LiquidGlassGroup(spacing: 12) {
            VStack(spacing: 12) {
                if let searchTag {
                    NavSearchButton(on: selection == searchTag, size: 56) { pick(searchTag) }
                }
                VStack(spacing: 6) {
                    ForEach(items.indices, id: \.self) { i in
                        NavBarItem(title: items[i].1, symbol: items[i].2, on: items[i].0 == selection, height: 56, ns: ns) { pick(items[i].0) }
                            .accessibilityIdentifier("tab.\(items[i].0)")
                    }
                }
                .padding(6)
                .liquidGlass(corner: 34, interactive: true)
                Spacer()
            }
        }
        .frame(width: 84)
        .padding(.vertical, 16)
        .padding(.leading, 8)
    }

    private func pick(_ i: Int) {
        if i == selection { onReselect(i) } else { withAnimation(DS.select) { selection = i } }
    }
}
