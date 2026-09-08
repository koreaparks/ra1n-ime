import Cocoa
import Carbon

// MARK: - KeyRecorderView

/// 클릭하면 키 입력 대기 모드로 전환. 단일 modifier 탭(Right ⌘, Caps Lock 등) 또는
/// modifier 조합(⇧+Space, F13, ⌘+Tab 등)을 받아 바인딩으로 저장. ESC는 바인딩을 비움.
final class KeyRecorderView: NSView {
    var binding: KeyBinding { didSet { updateDisplay() } }
    var onChange: ((KeyBinding) -> Void)?

    private let label = NSTextField(labelWithString: "")
    private var isRecording = false { didSet { updateDisplay() } }
    private var modDownAt: (keyCode: UInt16, time: Date)?
    private var localMonitor: Any?

    init(binding: KeyBinding) {
        self.binding = binding
        super.init(frame: .zero)
        setupLayout()
        updateDisplay()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setupLayout() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        layer?.borderColor     = NSColor.separatorColor.cgColor
        layer?.borderWidth     = 1
        layer?.cornerRadius    = 5

        label.translatesAutoresizingMaskIntoConstraints = false
        label.alignment = .center
        label.font = NSFont.systemFont(ofSize: 13)
        addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 32),
        ])
    }

    private func updateDisplay() {
        if isRecording {
            label.stringValue = "키 입력 대기…  (ESC: 비우기)"
            label.textColor = .systemBlue
            layer?.borderColor = NSColor.systemBlue.cgColor
            layer?.borderWidth = 2
        } else {
            label.stringValue = binding.displayString
            label.textColor = .labelColor
            layer?.borderColor = NSColor.separatorColor.cgColor
            layer?.borderWidth = 1
        }
    }

    override func mouseDown(with event: NSEvent) {
        if isRecording { stopRecording() } else { startRecording() }
    }

    private func startRecording() {
        isRecording = true
        modDownAt = nil
        // 녹화 중에는 글로벌 탭을 일시 정지해 현재 바인딩이 자기 자신을 재발동하지 않게 함.
        GlobalKeyTap.isRecordingActive = true
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] e in
            self?.processCapture(e)
            return nil   // 녹화 필드가 깨끗이 캡처하도록 소비
        }
    }

    private func stopRecording() {
        if let m = localMonitor {
            NSEvent.removeMonitor(m)
            localMonitor = nil
        }
        isRecording = false
        GlobalKeyTap.isRecordingActive = false
    }

    private func processCapture(_ event: NSEvent) {
        switch event.type {
        case .keyDown:
            // ESC: 바인딩 비우기.
            if Int(event.keyCode) == kVK_Escape {
                commit(.empty)
                return
            }
            // Karabiner/IOKit sentinel — 의미 있는 바인딩이 될 수 없음.
            if event.keyCode == 0xFFFF { return }

            // NSEvent.modifierFlags는 device 비트를 제거하므로,
            // 기저 CGEvent를 통해 L/R 구분 정보를 가져옴.
            // 둘 다 저장하고 매칭 시 설정에 따라 선택.
            let raw = UInt(event.cgEvent?.flags.rawValue ?? UInt64(event.modifierFlags.rawValue))
            let generic = raw & KeyBinding.genericModifierMask
            let device  = raw & KeyBinding.deviceModifierMask
            commit(KeyBinding(kind: .keyCombo, keyCode: event.keyCode,
                              modifiers: generic, deviceModifiers: device))

        case .flagsChanged:
            let kc = event.keyCode
            guard KeyBinding.isModifierKey(kc) else { return }
            let down = KeyBinding.isModifierKeyDown(kc, in: event.modifierFlags)
            if down {
                modDownAt = (kc, Date())
            } else if let s = modDownAt, s.keyCode == kc,
                      Date().timeIntervalSince(s.time) < 0.5 {
                commit(KeyBinding(kind: .modifierTap, keyCode: kc, modifiers: 0))
                modDownAt = nil
            } else {
                modDownAt = nil
            }

        default:
            break
        }
    }

    private func commit(_ newBinding: KeyBinding) {
        binding = newBinding
        stopRecording()
        onChange?(newBinding)
    }
}

// MARK: - Preferences Window

/// Esc 키로 창을 닫도록 함. 기본 responder 체인은 cancelOperation:을
/// NSWindowController에 자동 라우팅하지 않으므로 NSWindow에서 직접 오버라이드.
private final class PrefsWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) {
        performClose(nil)
    }
}

/// `.toolbar` 스타일의 NSTabViewController는 선택된 탭 이름으로 창 제목을 덮어쓴다.
/// Finder 설정처럼 창 제목은 앱 이름으로 고정하고 싶으므로 무시한다.
private final class PrefsTabController: NSTabViewController {
    override var title: String? {
        get { "ra1n IME 환경설정" }
        set { }
    }
}

final class PreferencesWindowController: NSWindowController, NSWindowDelegate {
    static let shared = PreferencesWindowController()

    /// 설정 창에 노출하는 토글 키 슬롯 수. 비어 있는 슬롯은 "없음"으로 표시된다.
    private static let toggleSlotCount = 2

    private let recorders: [KeyRecorderView] = {
        let saved = Preferences.shared.toggleBindings
        return (0..<PreferencesWindowController.toggleSlotCount).map { index in
            KeyRecorderView(binding: index < saved.count ? saved[index] : .empty)
        }
    }()
    private let startModeSeg = NSSegmentedControl(labels: ["한글", "영문"],
                                                  trackingMode: .selectOne,
                                                  target: nil, action: nil)
    private let sidedCheckbox = NSButton(checkboxWithTitle: "조합 키 좌/우 구분 (예: L⇧+Space ≠ R⇧+Space)",
                                         target: nil, action: nil)
    private let switchSelfCheckbox = NSButton(
        checkboxWithTitle: "다른 입력기에서 토글 키 입력 시 ra1n 입력기로 전환",
        target: nil, action: nil)
    private let activateKoreanCheckbox = NSButton(
        checkboxWithTitle: "다른 입력기에서 전환 시 한글 모드로 시작",
        target: nil, action: nil)
    private let rememberModePerAppCheckbox = NSButton(
        checkboxWithTitle: "앱별 입력 모드 기억하기 (A앱 영문, B앱 한글 자동 전환)",
        target: nil, action: nil)
    /// 제외 앱 목록을 행 단위로 그리는 컨테이너. 항목이 몇 개 안 되므로
    /// NSTableView 대신 스택뷰를 매번 다시 구성한다.
    private let excludedListStack = NSStackView()
    /// 목록 길이에 따라 탭 높이를 다시 알려주기 위한 참조.
    /// 탭 아이템이 강하게 들고 있으므로 weak로 충분하다.
    private weak var excludedPaneController: NSViewController?
    private let debugCheckbox = NSButton(checkboxWithTitle: "디버그 로그",
                                         target: nil, action: nil)
    private let debugViewBtn = NSButton(title: "로그 보기", target: nil, action: nil)

    private convenience init() {
        let window = PrefsWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 400),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: false)
        window.title = "ra1n IME 환경설정"
        window.isReleasedWhenClosed = false
        window.center()
        self.init(window: window)
        window.delegate = self
        buildUI()
        loadFromPrefs()
    }

    /// Finder 설정처럼 상단 툴바 탭으로 큰 갈래를 나눈다.
    /// 탭 전환과 그에 따른 창 크기 조정은 NSTabViewController(.toolbar)가 맡는다.
    private func buildUI() {
        let tabs = PrefsTabController()
        tabs.tabStyle = .toolbar

        tabs.addTabViewItem(pane("일반", symbol: "gearshape", content: generalPane()))
        tabs.addTabViewItem(pane("토글 키", symbol: "keyboard", content: toggleKeyPane()))

        // 제외 앱 탭은 목록 길이에 따라 높이가 변하므로 컨트롤러를 들고 있다가
        // 목록을 다시 그릴 때 preferredContentSize를 갱신한다.
        let excluded = pane("제외 앱", symbol: "hand.raised", content: excludedPane())
        excludedPaneController = excluded.viewController
        tabs.addTabViewItem(excluded)

        tabs.addTabViewItem(pane("고급", symbol: "wrench.and.screwdriver", content: advancedPane()))

        window?.contentViewController = tabs
        // NSTabViewController가 붙인 툴바를 설정 창 스타일(아이콘+라벨 중앙 정렬)로.
        window?.toolbarStyle = .preference
    }

    /// 스택뷰를 탭 하나로 감싼다. 컨테이너를 한 겹 두는 이유는
    /// NSViewController.view가 상위에서 프레임으로 관리되기 때문이다.
    /// 스택뷰를 그대로 view로 쓰면 edgeInsets와 오토레이아웃이 충돌한다.
    private func pane(_ title: String, symbol: String, content: NSStackView) -> NSTabViewItem {
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 4
        content.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        content.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            content.topAnchor.constraint(equalTo: container.topAnchor),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            // 탭마다 폭이 달라 전환할 때 창이 출렁이지 않도록 최소 폭을 맞춘다.
            content.widthAnchor.constraint(greaterThanOrEqualToConstant: 420)
        ])

        let vc = NSViewController()
        vc.view = container
        vc.title = title

        let item = NSTabViewItem(viewController: vc)
        item.label = title
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        return item
    }

    /// 섹션 제목 + 아래 간격.
    private func section(_ stack: NSStackView, _ title: String) {
        let label = formLabel(title)
        stack.addArrangedSubview(label)
        stack.setCustomSpacing(6, after: label)
    }

    // MARK: - 탭별 내용

    private func generalPane() -> NSStackView {
        let s = NSStackView()

        section(s, "시작 모드")
        startModeSeg.target = self
        startModeSeg.action = #selector(startModeChanged(_:))
        s.addArrangedSubview(startModeSeg)
        s.setCustomSpacing(20, after: startModeSeg)

        section(s, "입력기 전환")
        switchSelfCheckbox.target = self
        switchSelfCheckbox.action = #selector(switchSelfChanged(_:))
        activateKoreanCheckbox.target = self
        activateKoreanCheckbox.action = #selector(activateKoreanChanged(_:))
        rememberModePerAppCheckbox.target = self
        rememberModePerAppCheckbox.action = #selector(rememberModePerAppChanged(_:))
        s.addArrangedSubview(switchSelfCheckbox)
        s.addArrangedSubview(activateKoreanCheckbox)
        s.addArrangedSubview(rememberModePerAppCheckbox)
        s.setCustomSpacing(20, after: rememberModePerAppCheckbox)

        // 별도 "정보" 창 없이 여기서 버전을 확인한다.
        s.addArrangedSubview(versionLabel())
        return s
    }

    private func toggleKeyPane() -> NSStackView {
        let s = NSStackView()

        section(s, "한영 토글 키 (둘 다 등록하면 어느 쪽을 눌러도 전환)")
        for (index, rec) in recorders.enumerated() {
            // 한 칸만 바뀌어도 전체 슬롯을 그대로 저장해야 인덱스가 밀리지 않는다.
            rec.onChange = { [weak self] _ in self?.saveToggleBindings() }
            rec.setContentHuggingPriority(.defaultLow, for: .horizontal)
            s.addArrangedSubview(rec)
            // 슬롯 사이는 좁게, 마지막 슬롯 뒤에는 섹션 간격.
            s.setCustomSpacing(index == recorders.count - 1 ? 20 : 6, after: rec)
        }

        section(s, "옵션")
        sidedCheckbox.target = self
        sidedCheckbox.action = #selector(sidedDistinctionChanged(_:))
        s.addArrangedSubview(sidedCheckbox)
        return s
    }

    private func excludedPane() -> NSStackView {
        let s = NSStackView()

        section(s, "토글 키를 가로채지 않을 앱")

        let hint = NSTextField(wrappingLabelWithString:
            "원격 데스크톱·가상머신처럼 키를 그대로 전달해야 하는 앱을 등록하세요. "
            + "등록한 앱이 전면에 있으면 토글 키가 원격/게스트 OS로 넘어가고, ra1n IME는 개입하지 않습니다.")
        hint.font = NSFont.systemFont(ofSize: 11)
        hint.textColor = .tertiaryLabelColor
        hint.preferredMaxLayoutWidth = 380
        s.addArrangedSubview(hint)
        s.setCustomSpacing(10, after: hint)

        excludedListStack.orientation = .vertical
        excludedListStack.alignment = .leading
        excludedListStack.spacing = 4
        s.addArrangedSubview(excludedListStack)
        s.setCustomSpacing(10, after: excludedListStack)

        let addBtn = button("앱 추가…", #selector(addExcludedApp(_:)))
        addBtn.controlSize = .small
        addBtn.toolTip = "현재 실행 중인 앱 중에서 고릅니다."
        s.addArrangedSubview(addBtn)
        return s
    }

    private func advancedPane() -> NSStackView {
        let s = NSStackView()

        section(s, "권한")
        let permRow = NSStackView()
        permRow.orientation = .horizontal
        permRow.spacing = 8
        permRow.addArrangedSubview(button("입력 모니터링", #selector(openInputMonitoring)))
        permRow.addArrangedSubview(button("손쉬운 사용", #selector(openAccessibility)))
        s.addArrangedSubview(permRow)
        s.setCustomSpacing(20, after: permRow)

        section(s, "디버그")
        debugCheckbox.target = self
        debugCheckbox.action = #selector(debugLoggingChanged(_:))
        debugViewBtn.target = self
        debugViewBtn.action = #selector(viewDebugLog(_:))
        debugViewBtn.bezelStyle = .rounded
        debugViewBtn.controlSize = .small
        debugViewBtn.toolTip = "터미널에서 실시간 로그 스트림을 엽니다. 상세 로그를 보려면 '디버그 로그'를 켜세요."

        s.addArrangedSubview(debugCheckbox)
        s.setCustomSpacing(8, after: debugCheckbox)
        s.addArrangedSubview(debugViewBtn)
        return s
    }

    /// 슬롯 상태를 그대로 설정에 반영. 빈 슬롯(.empty)도 자리를 지킨 채 저장된다.
    private func saveToggleBindings() {
        Preferences.shared.toggleBindings = recorders.map { $0.binding }
    }

    /// 저장된 바인딩을 슬롯에 다시 채운다. 슬롯 수보다 적게 저장돼 있으면 나머지는 비운다.
    private func loadToggleRecorders() {
        let saved = Preferences.shared.toggleBindings
        for (index, rec) in recorders.enumerated() {
            rec.binding = index < saved.count ? saved[index] : .empty
        }
    }

    /// 번들에 새겨진 버전. 빌드 시 `VERSION` 파일과 git 커밋 수에서 주입되므로
    /// 소스 Info.plist의 템플릿 값이 아니라 실제 설치된 번들의 값이 표시된다.
    private func versionLabel() -> NSTextField {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build   = info["CFBundleVersion"] as? String ?? "?"
        let label = NSTextField(labelWithString: "버전 \(version) (build \(build))")
        label.font = NSFont.systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.toolTip = "ra1n IME — 두벌식 한글 입력기"
        return label
    }

    private func formLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        return b
    }

    private func loadFromPrefs() {
        loadToggleRecorders()
        startModeSeg.selectedSegment = (Preferences.shared.startMode == .korean) ? 0 : 1
        sidedCheckbox.state = Preferences.shared.distinguishSidedModifiers ? .on : .off
        switchSelfCheckbox.state = Preferences.shared.switchToSelfOnToggle ? .on : .off
        activateKoreanCheckbox.state = Preferences.shared.activateInKorean ? .on : .off
        rememberModePerAppCheckbox.state = Preferences.shared.rememberModePerApp ? .on : .off
        debugCheckbox.state = Preferences.shared.debugLogging ? .on : .off
        rebuildExcludedList()
    }

    // MARK: - 제외 앱 목록

    /// 저장된 목록으로 행을 다시 그린다. 행 수에 따라 창 높이가 달라지므로
    /// 마지막에 창 크기를 내용에 맞춰 다시 잡는다.
    private func rebuildExcludedList() {
        for view in excludedListStack.arrangedSubviews {
            excludedListStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        let ids = Preferences.shared.excludedBundleIDs
        if ids.isEmpty {
            let empty = NSTextField(labelWithString: "등록된 앱 없음")
            empty.font = NSFont.systemFont(ofSize: 11)
            empty.textColor = .tertiaryLabelColor
            excludedListStack.addArrangedSubview(empty)
        } else {
            for id in ids {
                excludedListStack.addArrangedSubview(excludedRow(for: id))
            }
        }

        // 행 수가 바뀌면 탭 높이도 달라진다. NSTabViewController가
        // 창 크기를 다시 잡도록 선호 크기를 갱신한다.
        if let vc = excludedPaneController {
            vc.preferredContentSize = vc.view.fittingSize
        }
    }

    private func excludedRow(for bundleID: String) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6

        if let icon = appIcon(for: bundleID) {
            let iconView = NSImageView(image: icon)
            iconView.imageScaling = .scaleProportionallyDown
            iconView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                iconView.widthAnchor.constraint(equalToConstant: 16),
                iconView.heightAnchor.constraint(equalToConstant: 16)
            ])
            row.addArrangedSubview(iconView)
        }

        let name = NSTextField(labelWithString: appName(for: bundleID))
        name.font = NSFont.systemFont(ofSize: 12)
        // 같은 이름의 앱(예: Chrome 앱 여러 개)을 구분할 수 있도록 번들 ID를 툴팁에.
        name.toolTip = bundleID
        row.addArrangedSubview(name)

        let removeBtn = NSButton(title: "제거", target: self, action: #selector(removeExcludedApp(_:)))
        removeBtn.bezelStyle = .rounded
        removeBtn.controlSize = .small
        removeBtn.identifier = NSUserInterfaceItemIdentifier(bundleID)
        row.addArrangedSubview(removeBtn)

        return row
    }

    /// 설치되어 있지 않으면(제거된 앱 등) 번들 ID를 그대로 보여준다.
    private func appName(for bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return bundleID
        }
        return FileManager.default.displayName(atPath: url.path)
    }

    private func appIcon(for bundleID: String) -> NSImage? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return nil
        }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }

    /// 실행 중인 앱을 메뉴로 띄워 고르게 한다. 파일 선택 방식보다
    /// 원격 데스크톱 창을 띄워둔 채로 바로 등록하기 편하다.
    @objc private func addExcludedApp(_ sender: NSButton) {
        let already = Set(Preferences.shared.excludedBundleIDs)
        let candidates = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app -> (String, String)? in
                guard let id = app.bundleIdentifier,
                      id != Bundle.main.bundleIdentifier,
                      !already.contains(id) else { return nil }
                return (id, app.localizedName ?? id)
            }
            .sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }

        let menu = NSMenu()
        if candidates.isEmpty {
            let item = NSMenuItem(title: "추가할 수 있는 앱 없음", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        } else {
            for (id, name) in candidates {
                let item = NSMenuItem(title: name,
                                      action: #selector(pickExcludedApp(_:)),
                                      keyEquivalent: "")
                item.target = self
                item.representedObject = id
                item.toolTip = id
                item.image = appIcon(for: id)
                menu.addItem(item)
            }
        }
        menu.popUp(positioning: nil,
                   at: NSPoint(x: 0, y: sender.bounds.height + 4),
                   in: sender)
    }

    @objc private func pickExcludedApp(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        var ids = Preferences.shared.excludedBundleIDs
        guard !ids.contains(id) else { return }
        ids.append(id)
        Preferences.shared.excludedBundleIDs = ids
        rebuildExcludedList()
    }

    @objc private func removeExcludedApp(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        Preferences.shared.excludedBundleIDs =
            Preferences.shared.excludedBundleIDs.filter { $0 != id }
        rebuildExcludedList()
    }

    func show() {
        loadFromPrefs()
        // 설정 창이 열린 동안만 에이전트(LSUIElement)에서 일반 앱으로 승격.
        // Dock 타일과 ⌘Tab에 표시되며, Apple의 메뉴 바 앱 "설정…"과 동일한 방식.
        // windowWillClose에서 되돌림.
        NSApp.setActivationPolicy(.regular)
        NSApp.mainMenu = makeMainMenu()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        // Dock 슬롯을 영구 차지하지 않도록 에이전트로 복귀.
        NSApp.mainMenu = nil
        NSApp.setActivationPolicy(.accessory)
    }

    /// 설정 창이 열린 동안만 존재하는 최소 메인 메뉴.
    /// 없으면 AppKit이 ⌘W/⌘M 등을 responder로 라우팅하지 못해 삼킴.
    /// Quit은 의도적으로 제외 — 설정 창을 닫아도 IME 프로세스는 종료되지 않아야 함.
    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()

        // 앱 서브메뉴 (맨 왼쪽 볼드체 — 제목은 AppKit이 CFBundleName에서 읽음).
        // 항목은 비어 있지만 자리는 유지해야 한다. AppKit은 메인 메뉴의 첫 항목을
        // 무조건 앱 메뉴로 렌더링하므로, 이걸 빼면 "파일"이 앱 이름 자리로 올라간다.
        // 버전은 설정 창 하단에 있고 Quit은 의도적으로 없으므로 넣을 항목이 없다.
        let appItem = NSMenuItem()
        main.addItem(appItem)
        appItem.submenu = NSMenu()

        // 파일 메뉴: 닫기 ⌘W
        let fileItem = NSMenuItem()
        main.addItem(fileItem)
        let fileMenu = NSMenu(title: "파일")
        fileItem.submenu = fileMenu
        fileMenu.addItem(NSMenuItem(title: "닫기",
                                    action: #selector(NSWindow.performClose(_:)),
                                    keyEquivalent: "w"))

        // 윈도우 메뉴: ⌘M(최소화)를 자동 제공. NSApp.windowsMenu로 연결하면
        // AppKit이 윈도우 목록을 자동으로 채움.
        let winItem = NSMenuItem()
        main.addItem(winItem)
        let winMenu = NSMenu(title: "윈도우")
        winItem.submenu = winMenu
        winMenu.addItem(NSMenuItem(title: "최소화",
                                   action: #selector(NSWindow.performMiniaturize(_:)),
                                   keyEquivalent: "m"))
        NSApp.windowsMenu = winMenu

        return main
    }

    @objc private func startModeChanged(_ sender: NSSegmentedControl) {
        Preferences.shared.startMode = (sender.selectedSegment == 0) ? .korean : .english
    }
    @objc private func sidedDistinctionChanged(_ sender: NSButton) {
        Preferences.shared.distinguishSidedModifiers = (sender.state == .on)
        // displayString이 L/R 접두사를 읽어오므로,
        // 설정 변경 후 recorder 라벨을 강제 갱신.
        loadToggleRecorders()
    }
    @objc private func switchSelfChanged(_ sender: NSButton) {
        Preferences.shared.switchToSelfOnToggle = (sender.state == .on)
    }
    @objc private func activateKoreanChanged(_ sender: NSButton) {
        Preferences.shared.activateInKorean = (sender.state == .on)
    }
    @objc private func rememberModePerAppChanged(_ sender: NSButton) {
        Preferences.shared.rememberModePerApp = (sender.state == .on)
    }
    @objc private func debugLoggingChanged(_ sender: NSButton) {
        Preferences.shared.debugLogging = (sender.state == .on)
    }

    /// 터미널에서 실시간 로그 스트림을 연다.
    /// 자동화(Apple Events) 권한을 요구하지 않도록, 임시 `.command` 스크립트를
    /// 만들어 기본 앱(Terminal)으로 여는 방식을 사용. 실패 시 명령어를
    /// 클립보드에 복사하고 안내한다.
    @objc private func viewDebugLog(_ sender: NSButton) {
        // subsystem으로 필터해야 우리 로그만 나온다. process 기준으로 하면
        // InputMethodKit 프레임워크가 같은 프로세스에서 찍는 내부 로그
        // ("Activate Server" 등)가 전부 섞여, 디버그 로그를 꺼도 계속 출력되는
        // 것처럼 보인다. `docs/`의 로그 명령과 같은 기준.
        //
        // zsh에는 `log` 빌트인이 있어 클립보드로 복사해 붙여넣으면 가로채이므로
        // 절대 경로를 쓴다.
        let cmd = "/usr/bin/log stream --predicate 'subsystem == \"\(DebugLogger.subsystem)\"' --info"

        // 폴백 대비 항상 클립보드에 복사.
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)

        let script = """
        #!/bin/bash
        echo "ra1n IME 로그 스트림 — 종료하려면 Ctrl+C"
        echo
        \(cmd)
        """
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ra1nIME-logs.command")
        do {
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                                  ofItemAtPath: url.path)
            NSWorkspace.shared.open(url)
        } catch {
            let alert = NSAlert()
            alert.messageText = "로그 명령어를 클립보드에 복사했습니다"
            alert.informativeText = "터미널을 열고 붙여넣기(⌘V) 후 실행하세요.\n\n\(cmd)"
            alert.alertStyle = .informational
            alert.addButton(withTitle: "확인")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }
    @objc private func openInputMonitoring() {
        NSWorkspace.shared.open(SystemSettingsURL.inputMonitoring)
    }
    @objc private func openAccessibility() {
        NSWorkspace.shared.open(SystemSettingsURL.accessibility)
    }
}
