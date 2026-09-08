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

// MARK: - AppListView

/// 번들 ID 목록을 "체크박스 + 아이콘 + 앱 이름" 행으로 보여주는 리스트박스.
/// 두 앱 목록 탭이 같은 모양을 공유한다.
///
/// 항목이 많아야 십수 개라 셀 재사용은 하지 않고 행마다 새로 만든다.
final class AppListView: NSScrollView, NSTableViewDataSource, NSTableViewDelegate {
    private let table = NSTableView()
    private(set) var items: [String] = []

    /// 행의 체크 상태를 묻는다.
    var isChecked: (String) -> Bool = { _ in true }
    /// 사용자가 체크를 바꿨을 때 호출.
    var onCheck: (String, Bool) -> Void = { _, _ in }
    /// 선택이 바뀔 때 호출 — 제거 버튼 활성화 판단용.
    var onSelectionChange: (String?) -> Void = { _ in }
    /// 목록이 비었을 때 보여줄 문구.
    var emptyMessage = "항목 없음"

    var selectedItem: String? {
        let row = table.selectedRow
        return items.indices.contains(row) ? items[row] : nil
    }

    init(height: CGFloat) {
        super.init(frame: .zero)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("app"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 22
        table.usesAlternatingRowBackgroundColors = true
        table.style = .inset
        table.dataSource = self
        table.delegate = self

        documentView = table
        hasVerticalScroller = true
        borderType = .bezelBorder
        autohidesScrollers = true
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(greaterThanOrEqualToConstant: 380),
            heightAnchor.constraint(equalToConstant: height)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func reload(_ newItems: [String]) {
        items = newItems
        table.reloadData()
        onSelectionChange(selectedItem)
    }

    // MARK: NSTableView

    func numberOfRows(in tableView: NSTableView) -> Int {
        items.isEmpty ? 1 : items.count
    }

    func tableView(_ tableView: NSTableView,
                   viewFor tableColumn: NSTableColumn?,
                   row: Int) -> NSView? {
        guard !items.isEmpty else {
            let label = NSTextField(labelWithString: emptyMessage)
            label.font = NSFont.systemFont(ofSize: 11)
            label.textColor = .tertiaryLabelColor
            return label
        }

        let bundleID = items[row]
        let cell = NSStackView()
        cell.orientation = .horizontal
        cell.alignment = .centerY
        cell.spacing = 6

        let check = NSButton(checkboxWithTitle: "", target: self, action: #selector(checkToggled(_:)))
        check.state = isChecked(bundleID) ? .on : .off
        check.tag = row
        cell.addArrangedSubview(check)

        if let icon = AppListView.icon(for: bundleID) {
            let iconView = NSImageView(image: icon)
            iconView.imageScaling = .scaleProportionallyDown
            iconView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                iconView.widthAnchor.constraint(equalToConstant: 16),
                iconView.heightAnchor.constraint(equalToConstant: 16)
            ])
            cell.addArrangedSubview(iconView)
        }

        let label = NSTextField(labelWithString: AppListView.name(for: bundleID))
        label.font = NSFont.systemFont(ofSize: 12)
        // 같은 이름의 앱(예: Chrome 앱 여러 개)을 구분할 수 있도록.
        label.toolTip = bundleID
        cell.addArrangedSubview(label)

        return cell
    }

    /// 목록이 비었을 때는 안내 문구 한 줄이므로 선택을 막는다.
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        !items.isEmpty
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        onSelectionChange(selectedItem)
    }

    @objc private func checkToggled(_ sender: NSButton) {
        guard items.indices.contains(sender.tag) else { return }
        onCheck(items[sender.tag], sender.state == .on)
    }

    // MARK: 앱 메타데이터

    /// 설치되어 있지 않으면(제거된 앱 등) 번들 ID를 그대로 보여준다.
    static func name(for bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return bundleID
        }
        return FileManager.default.displayName(atPath: url.path)
    }

    static func icon(for bundleID: String) -> NSImage? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return nil
        }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }

    static func isInstalled(_ bundleID: String) -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil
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

    /// 첫 표시에서 한 번만 창을 중앙에 다시 놓기 위한 플래그.
    /// 이후에는 사용자가 옮긴 위치를 존중한다.
    private var didInitialSize = false

    /// 최초 표시에는 창 생성 시의 contentRect가 그대로 남아 내용보다 큰 창이 뜬다.
    /// 탭을 전환하면 그때 NSTabViewController가 크기를 다시 잡기 때문에
    /// "처음엔 컸다가 탭을 옮기면 줄어드는" 것처럼 보인다. 표시 직전에 직접 맞춘다.
    override func viewWillAppear() {
        super.viewWillAppear()
        sizeWindowToSelectedTab()
    }

    func sizeWindowToSelectedTab() {
        guard let window = view.window,
              tabViewItems.indices.contains(selectedTabViewItemIndex),
              let pane = tabViewItems[selectedTabViewItemIndex].viewController?.view
        else { return }

        pane.layoutSubtreeIfNeeded()
        // setContentSize는 좌하단을 고정한 채 크기를 바꾸므로,
        // 처음 줄어들 때는 중앙 정렬을 다시 해줘야 화면 가운데에 뜬다.
        window.setContentSize(pane.fittingSize)
        if !didInitialSize {
            didInitialSize = true
            window.center()
        }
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
    /// 내장 목록(설치된 것만)과 사용자가 직접 추가한 목록.
    /// 키 통과 앱 — 한/영도 전환하고 이벤트도 흘려보낸다.
    private let passList = AppListView(height: 140)
    private let passRemoveBtn = NSButton(title: "제거", target: nil, action: nil)
    /// 제외 앱 — 한/영을 전환하지 않고 흘려보내기만 한다. 내장 목록이 여기 붙는다.
    private let excludeList = AppListView(height: 140)
    private let excludeRemoveBtn = NSButton(title: "제거", target: nil, action: nil)
    private let debugCheckbox = NSButton(checkboxWithTitle: "디버그 로그",
                                         target: nil, action: nil)
    private let mouseLogCheckbox = NSButton(checkboxWithTitle: "마우스 로그 포함",
                                            target: nil, action: nil)
    private let focusLogCheckbox = NSButton(checkboxWithTitle: "창 전환 로그 포함",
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

        tabs.addTabViewItem(pane("키 통과", symbol: "arrow.right", content: passPane()))
        tabs.addTabViewItem(pane("제외 앱", symbol: "hand.raised", content: excludePane()))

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
        // 탭마다 선호 크기를 알려야 NSTabViewController가 전환 시 창을 맞춘다.
        container.layoutSubtreeIfNeeded()
        vc.preferredContentSize = container.fittingSize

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

    private func passPane() -> NSStackView {
        let s = NSStackView()

        let hint = NSTextField(wrappingLabelWithString:
            "한/영을 전환하면서 토글 키를 그대로 흘려보냅니다. "
            + "로컬과 원격이 함께 전환되므로 Mac에서 Mac으로 접속해 양쪽 상태를 "
            + "같이 맞추고 싶을 때 씁니다.\n"
            + "알려진 원격·가상화 앱 중 설치된 것이 처음에 등록되어 있습니다.")
        hint.font = NSFont.systemFont(ofSize: 11)
        hint.textColor = .tertiaryLabelColor
        hint.preferredMaxLayoutWidth = 380
        s.addArrangedSubview(hint)
        s.setCustomSpacing(12, after: hint)

        passList.emptyMessage = "등록된 앱 없음"
        passList.isChecked = { !Preferences.shared.disabledExclusions.contains($0) }
        passList.onCheck = { id, on in Preferences.shared.setExclusion(id, enabled: on) }
        passList.onSelectionChange = { [weak self] item in
            self?.passRemoveBtn.isEnabled = (item != nil)
        }
        s.addArrangedSubview(passList)
        s.setCustomSpacing(8, after: passList)

        s.addArrangedSubview(listButtons(add: #selector(addPassApp(_:)),
                                         remove: #selector(removePassApp(_:)),
                                         reset: #selector(resetPassApps(_:)),
                                         removeBtn: passRemoveBtn,
                                         resetTip: "알려진 원격·가상화 앱으로 되돌립니다."))
        return s
    }

    private func excludePane() -> NSStackView {
        let s = NSStackView()

        let hint = NSTextField(wrappingLabelWithString:
            "한/영을 전환하지 않고 토글 키를 그대로 흘려보냅니다. "
            + "원격 OS의 입력기로 전환할 때 씁니다. 기본으로 등록된 앱은 없습니다.")
        hint.font = NSFont.systemFont(ofSize: 11)
        hint.textColor = .tertiaryLabelColor
        hint.preferredMaxLayoutWidth = 380
        s.addArrangedSubview(hint)
        s.setCustomSpacing(12, after: hint)

        excludeList.emptyMessage = "등록된 앱 없음"
        excludeList.isChecked = { !Preferences.shared.disabledExclusions.contains($0) }
        excludeList.onCheck = { id, on in Preferences.shared.setExclusion(id, enabled: on) }
        excludeList.onSelectionChange = { [weak self] item in
            self?.excludeRemoveBtn.isEnabled = (item != nil)
        }
        s.addArrangedSubview(excludeList)
        s.setCustomSpacing(8, after: excludeList)

        s.addArrangedSubview(listButtons(add: #selector(addExcludeApp(_:)),
                                         remove: #selector(removeExcludeApp(_:)),
                                         reset: #selector(resetExcludeApps(_:)),
                                         removeBtn: excludeRemoveBtn,
                                         resetTip: "목록을 비웁니다."))
        return s
    }

    /// 두 탭이 같은 모양의 추가/제거/초기화 버튼 줄을 쓴다.
    private func listButtons(add: Selector,
                             remove: Selector,
                             reset: Selector,
                             removeBtn: NSButton,
                             resetTip: String) -> NSStackView {
        let addBtn = button("추가…", add)
        addBtn.controlSize = .small
        addBtn.toolTip = "현재 실행 중인 앱 중에서 고릅니다."

        removeBtn.target = self
        removeBtn.action = remove
        removeBtn.bezelStyle = .rounded
        removeBtn.controlSize = .small
        removeBtn.isEnabled = false

        let resetBtn = button("초기화", reset)
        resetBtn.controlSize = .small
        resetBtn.toolTip = resetTip

        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 8
        row.addArrangedSubview(addBtn)
        row.addArrangedSubview(removeBtn)
        row.addArrangedSubview(resetBtn)
        return row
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

        mouseLogCheckbox.target = self
        mouseLogCheckbox.action = #selector(mouseLoggingChanged(_:))
        mouseLogCheckbox.toolTip = "클릭마다 로그가 남아 양이 많습니다. 필요할 때만 켜세요."
        focusLogCheckbox.target = self
        focusLogCheckbox.action = #selector(focusLoggingChanged(_:))
        focusLogCheckbox.toolTip = "앱이나 창을 옮길 때마다 로그가 남습니다. 필요할 때만 켜세요."

        s.addArrangedSubview(debugCheckbox)
        // 디버그 로그에 딸린 옵션임을 들여쓰기로 나타낸다.
        let subRows = NSStackView()
        subRows.orientation = .vertical
        subRows.alignment = .leading
        subRows.spacing = 4
        subRows.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)
        subRows.addArrangedSubview(mouseLogCheckbox)
        subRows.addArrangedSubview(focusLogCheckbox)
        s.addArrangedSubview(subRows)
        s.setCustomSpacing(8, after: subRows)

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
        mouseLogCheckbox.state = Preferences.shared.includeMouseLogs ? .on : .off
        focusLogCheckbox.state = Preferences.shared.includeFocusLogs ? .on : .off
        syncSubLogEnabled()
        reloadAppLists()
    }

    // MARK: - 앱 목록

    func show() {
        loadFromPrefs()
        // 설정 창이 열린 동안만 에이전트(LSUIElement)에서 일반 앱으로 승격.
        // Dock 타일과 ⌘Tab에 표시되며, Apple의 메뉴 바 앱 "설정…"과 동일한 방식.
        // windowWillClose에서 되돌림.
        NSApp.setActivationPolicy(.regular)
        NSApp.mainMenu = makeMainMenu()
        NSApp.activate(ignoringOtherApps: true)
        // 창을 닫았다 다시 여는 경우 viewWillAppear가 다시 오지 않을 수 있다.
        (window?.contentViewController as? PrefsTabController)?.sizeWindowToSelectedTab()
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

    /// 두 리스트를 저장된 설정으로 다시 채운다.
    /// 알려진 앱 목록은 최초 실행 때 키 통과 목록에 심어지므로 여기서는 섞지 않는다.
    private func reloadAppLists() {
        passList.reload(Preferences.shared.passthroughBundleIDs)
        excludeList.reload(Preferences.shared.excludedBundleIDs)
    }

    /// 실행 중인 앱을 메뉴로 띄워 고르게 한다. 파일 선택 방식보다
    /// 원격 데스크톱 창을 띄워둔 채로 바로 등록하기 편하다.
    ///
    /// 두 목록은 배타적이므로, 이미 어느 한쪽에 등록된 앱은 후보에서 뺀다.
    private func showAppPicker(from sender: NSButton, action: Selector) {
        let taken = Set(Preferences.shared.excludedBundleIDs)
            .union(Preferences.shared.passthroughBundleIDs)

        let candidates = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app -> (String, String)? in
                guard let id = app.bundleIdentifier,
                      id != Bundle.main.bundleIdentifier,
                      !taken.contains(id) else { return nil }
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
                let item = NSMenuItem(title: name, action: action, keyEquivalent: "")
                item.target = self
                item.representedObject = id
                item.toolTip = id
                item.image = AppListView.icon(for: id)
                menu.addItem(item)
            }
        }
        menu.popUp(positioning: nil,
                   at: NSPoint(x: 0, y: sender.bounds.height + 4),
                   in: sender)
    }

    @objc private func addPassApp(_ sender: NSButton) {
        showAppPicker(from: sender, action: #selector(pickPassApp(_:)))
    }

    @objc private func addExcludeApp(_ sender: NSButton) {
        showAppPicker(from: sender, action: #selector(pickExcludeApp(_:)))
    }

    @objc private func pickPassApp(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        var ids = Preferences.shared.passthroughBundleIDs
        guard !ids.contains(id) else { return }
        ids.append(id)
        Preferences.shared.passthroughBundleIDs = ids
        reloadAppLists()
    }

    @objc private func pickExcludeApp(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        var ids = Preferences.shared.excludedBundleIDs
        guard !ids.contains(id) else { return }
        ids.append(id)
        Preferences.shared.excludedBundleIDs = ids
        reloadAppLists()
    }

    @objc private func removePassApp(_ sender: NSButton) {
        guard let id = passList.selectedItem else { return }
        Preferences.shared.passthroughBundleIDs =
            Preferences.shared.passthroughBundleIDs.filter { $0 != id }
        // 지운 앱의 체크 상태까지 남겨둘 이유가 없다.
        Preferences.shared.setExclusion(id, enabled: true)
        reloadAppLists()
    }

    @objc private func removeExcludeApp(_ sender: NSButton) {
        guard let id = excludeList.selectedItem else { return }
        Preferences.shared.excludedBundleIDs =
            Preferences.shared.excludedBundleIDs.filter { $0 != id }
        Preferences.shared.setExclusion(id, enabled: true)
        reloadAppLists()
    }

    @objc private func resetPassApps(_ sender: NSButton) {
        guard confirmReset("키 통과 목록을 초기화할까요?",
                           "알려진 원격·가상화 앱 중 설치된 것으로 되돌립니다. "
                           + "직접 추가한 앱은 사라집니다.") else { return }
        Preferences.shared.resetPassthroughApps()
        reloadAppLists()
    }

    @objc private func resetExcludeApps(_ sender: NSButton) {
        guard confirmReset("제외 앱 목록을 초기화할까요?",
                           "등록한 앱이 모두 사라집니다.") else { return }
        Preferences.shared.resetExcludedApps()
        reloadAppLists()
    }

    /// 초기화는 되돌릴 수 없으므로 한 번 묻는다.
    private func confirmReset(_ title: String, _ detail: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: "초기화")
        alert.addButton(withTitle: "취소")
        return alert.runModal() == .alertFirstButtonReturn
    }

    @objc private func mouseLoggingChanged(_ sender: NSButton) {
        Preferences.shared.includeMouseLogs = (sender.state == .on)
    }

    @objc private func focusLoggingChanged(_ sender: NSButton) {
        Preferences.shared.includeFocusLogs = (sender.state == .on)
    }

    /// 하위 로그 옵션들은 디버그 로그에 딸려 있으므로 상위가 꺼져 있으면 만질 수 없다.
    /// 체크 상태 자체는 그대로 두고, 로거가 두 값을 모두 확인해 출력을 막는다.
    private func syncSubLogEnabled() {
        let on = Preferences.shared.debugLogging
        mouseLogCheckbox.isEnabled = on
        focusLogCheckbox.isEnabled = on
    }

    @objc private func debugLoggingChanged(_ sender: NSButton) {
        Preferences.shared.debugLogging = (sender.state == .on)
        syncSubLogEnabled()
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
