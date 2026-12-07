import Cocoa
import Carbon
import InputMethodKit
import OSLog

/// `Preferences.shared.debugLogging`을 존중하는 os.Logger 래퍼.
///
/// `@autoclosure` 파라미터로 인해 디버그가 꺼져 있을 때는
/// 문자열 보간 비용이 전혀 들지 않음.
///
/// 로그는 os_log 서브시스템으로만 출력한다. 설정 창의 "로그 보기" 버튼이
/// `log stream`으로 이 출력을 터미널에 실시간 표시한다.
///
/// 단, OSLog의 컴파일 타임 보간/Redaction 기능은 사용할 수 없음.
/// 사용자가 명시적으로 켜는 진단 로그이므로 문제 없음.
/// 로그 종류. `general` 외에는 발생 빈도가 높아 각자 별도 스위치를 둔다.
enum LogKind {
    /// 기본 — `debugLogging`만 보면 된다.
    case general
    /// 마우스 클릭이 유발한 로그.
    case mouse
    /// 앱·창 포커스 전환이 유발한 로그.
    case focus
}

final class DebugLogger {
    /// 로그 조회에 쓰는 os_log 서브시스템.
    /// 설정 창의 "로그 보기"와 `docs/`의 로그 명령이 이 값으로 필터한다.
    /// `process` 기준으로 필터하면 InputMethodKit 프레임워크가 같은 프로세스에서
    /// 찍는 내부 로그가 전부 섞이므로 항상 이 서브시스템으로 걸러야 한다.
    static let subsystem = "kr.ra1n.inputmethod.ra1nime"

    static let shared = DebugLogger(subsystem: DebugLogger.subsystem,
                                    category: "debug")

    private let logger: Logger
    /// `debugLogging`과 무관하게 항상 남는 로거. 서브시스템은 위와 동일하게 두어
    /// 기존 로그 조회 명령으로 함께 잡힌다.
    private let eventLogger: Logger

    init(subsystem: String, category: String) {
        self.logger = Logger(subsystem: subsystem, category: category)
        self.eventLogger = Logger(subsystem: subsystem, category: "event")
    }

    /// `kind`로 분류하면 해당 종류의 스위치까지 켜야 출력된다.
    /// 어느 경우든 `debugLogging`이 꺼져 있으면 아무 것도 남지 않는다.
    func notice(_ message: @autoclosure () -> String, kind: LogKind = .general) {
        guard Preferences.shared.debugLogging else { return }
        switch kind {
        case .general: break
        case .mouse: guard Preferences.shared.includeMouseLogs else { return }
        case .focus: guard Preferences.shared.includeFocusLogs else { return }
        }
        // Logger가 @escaping 보간 빌더를 사용하므로,
        // 비escaping autoclosure를 넘기기 전에 문자열을 구체화.
        let msg = message()
        logger.notice("\(msg, privacy: .public)")
    }

    /// 마우스 클릭처럼 양이 많은 로그.
    func mouse(_ message: @autoclosure () -> String) {
        notice(message(), kind: .mouse)
    }

    /// 앱·창 전환처럼 양이 많은 로그.
    func focus(_ message: @autoclosure () -> String) {
        notice(message(), kind: .focus)
    }

    /// 드물게 일어나지만 사후 진단에 꼭 필요한 사건(모드 토글, 중복 인스턴스 감지,
    /// 이벤트 탭 설치 결과)을 기록. `debugLogging`이 꺼져 있어도 남는다.
    ///
    /// NSLog를 쓰지 않는 이유: NSLog 출력이 통합 로깅에 수집되지 않아
    /// `log show`로 사후 조회가 불가능한 환경이 확인되었다. 재현이 어려운
    /// 증상을 추적하려면 반드시 os_log로 남겨야 한다.
    func event(_ message: String) {
        eventLogger.notice("\(message, privacy: .public)")
    }
}

private let imeLog = DebugLogger.shared

// Info.plist에 등록된 유일한 입력 모드. 한/영 전환은 낶部 처리이며
// 입력 소스 자체를 바꾸지 않으므로 시스템은 항상 동일한 활성 소스를 봄.
let kKoreanModeID = "kr.ra1n.inputmethod.ra1nime.korean"

// 재주입한 CGEvent에 찍는 마커. handle()에서 이 값을 보고
// 순환을 방지 — 그렇지 않으면 재주입 이벤트가 또다시 커밋을 유발해
// "cascade"가 발생함. 임의의 고유값.
private let kSyntheticTag: Int64 = 0x5241314E494D45  // "RA1NIME" ASCII

@objc(HangulInputController)
final class HangulInputController: IMKInputController {
    private let automaton = HangulAutomaton()

    // 제네릭 modifier 탭 감지용 상태.
    private var modDownAt: (keyCode: UInt16, time: Date)?
    private var modTapSolo: Bool = false

    // 컨트롤러 생애 1회만 로깅 — 클라이언트별 특성 비교용.
    private var attrsLogged: Bool = false

    // 현재 활성 컨트롤러/클이언트를 추적.
    // ClickMonitor가 포커스 변경 클릭 직전에 선제 커밋할 수 있게 함.
    nonisolated(unsafe) static weak var current: HangulInputController?
    private weak var currentClient: AnyObject?

    /// activateServer가 불릴 때마다 1씩 오른다. "어느 시점 이후 다시 연결됐는가"를
    /// 값 비교만으로 판정하려고 둔다(`InputSourceReconnector`).
    nonisolated(unsafe) static var activationSerial: UInt64 = 0
    /// 가장 최근에 연결이 끊긴 클라이언트의 번들 ID와 그 시각.
    nonisolated(unsafe) static var lastDeactivation: (bundleID: String, at: CFAbsoluteTime)?

    /// 조합 커밋이 늦게 도착하면 클라이언트가 먼저 소비해버리는 키들.
    /// 조합 중이면 선제 커밋 후 짧은 딜레이를 두고 원본 키를 재주입한다.
    /// GlobalKeyTap과 IMK 경로가 같은 목록을 봐야 하므로 타입 상수로 둔다.
    static let timingCriticalKeyCodes: Set<Int> = [
        kVK_Return, kVK_ANSI_KeypadEnter,
        kVK_Tab,
        kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete,
        kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
    ]

    override init!(server: IMKServer!, delegate: Any!, client inputClient: Any!) {
        super.init(server: server, delegate: delegate, client: inputClient)
        imeLog.notice("RA1N init controller")
    }

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event = event else { return false }

        imeLog.notice("RA1N handle type=\(event.type.rawValue) kc=\(event.keyCode)")

        // 우리가 재주입한 이벤트인지 확인.
        // 맞다면 다시 처리하지 않고 그대로 통과 — 그렇지 않으면 중간에
        // 조합된 내용이 또 커밋되는 순환(cascade)이 생김.
        let isSynthetic = (event.cgEvent?.getIntegerValueField(.eventSourceUserData) ?? 0) == kSyntheticTag
        if isSynthetic { return false }

        switch event.type {
        case .flagsChanged:
            return handleFlagsChanged(event, sender: sender)
        case .keyDown:
            return handleKeyDown(event, sender: sender)
        default:
            return false
        }
    }

    // MARK: - Toggle key handling

    private func handleFlagsChanged(_ event: NSEvent, sender: Any!) -> Bool {
        let kc = event.keyCode
        let modsRaw = event.modifierFlags.rawValue
        imeLog.notice("RA1N flagsChanged kc=\(kc) mods=0x\(String(modsRaw, radix: 16))")
        guard KeyBinding.isModifierKey(kc) else {
            imeLog.notice("RA1N flagsChanged: not a modifier key, return")
            return false
        }

        let bindings = Preferences.shared.activeToggleBindings
        let isDown = KeyBinding.isModifierKeyDown(kc, in: event.modifierFlags)
        imeLog.notice("RA1N flagsChanged isDown=\(isDown)")

        // NSEvent.modifierFlags.contains(.command)로 직접 확인.
        // isDown 헬퍼는 device-specific 비트(0x0008 등)를 보는데,
        // NSEvent에는 generic 비트(0x100000)만 있으므로 여기서는 직접 체크.
        let isCmdKey = (kc == kVK_Command || kc == kVK_RightCommand)
        let cmdAsserted = event.modifierFlags.contains(.command)
        if isCmdKey && cmdAsserted {
            imeLog.notice("RA1N cmd-down → preemptive commit")
            endComposition(sender: sender)
        }

        if isDown {
            if modDownAt != nil { modTapSolo = false }
            modDownAt = (kc, Date())
            modTapSolo = (modDownAt?.keyCode == kc)
        } else {
            defer { modDownAt = nil; modTapSolo = false }
            guard bindings.contains(where: { $0.kind == .modifierTap && $0.keyCode == kc })
            else { return false }
            guard modTapSolo, let state = modDownAt, state.keyCode == kc else { return false }
            guard Date().timeIntervalSince(state.time) < 0.4 else { return false }
            toggleMode(sender: sender)
        }
        return false
    }

    private func handleKeyDown(_ event: NSEvent, sender: Any!) -> Bool {
        if event.keyCode == 0xFFFF { return false }
        modTapSolo = false

        let flags = event.modifierFlags
        let keyCode = event.keyCode
        let shift = flags.contains(.shift)

        let mods = flags.intersection(.deviceIndependentFlagsMask).rawValue
        imeLog.notice("RA1N kd kc=\(keyCode) mods=0x\(String(mods, radix: 16))")

        if !attrsLogged, let client = sender as? IMKTextInput {
            attrsLogged = true
            let attrs = (client.validAttributesForMarkedText() as? [String]) ?? []
            let bundleID = client.bundleIdentifier() ?? "?"
            imeLog.notice("RA1N CLIENT bundle=\(bundleID) attrs=[\(attrs.joined(separator: ","))]")
        }

        // 키 콤보 토글 바인딩 매칭. GlobalKeyTap과 동일한 KeyBinding.matchesCombo 사용.
        // 등록된 토글 키 중 하나만 맞아도 전환한다.
        let rawFlags = UInt(event.cgEvent?.flags.rawValue ?? UInt64(flags.rawValue))
        let sided = Preferences.shared.distinguishSidedModifiers
        if Preferences.shared.activeToggleBindings.contains(where: {
            $0.matchesCombo(keyCode: keyCode, rawFlags: rawFlags, distinguishSided: sided)
        }) {
            toggleMode(sender: sender)
            return true
        }

        if CurrentMode.shared.mode == .english {
            endComposition(sender: sender)
            return false
        }

        if flags.contains(.command) || flags.contains(.control) || flags.contains(.option) {
            // Cmd+Tab만 예외: 합성 이벤트 재주입이 포커스 복귀 후
            // Monaco의 stale-marker 상태를 유발함. 그냥 조합을 닫고 이벤트 통과.
            // 나머지 Cmd/Ctrl 조합은 조합 중일 때 선제 커밋 후 재주입.
            // Monaco 등은 커밋이 먼저 정착한 뒤 단축키가 등록되길 기대함.
            if Int(keyCode) == kVK_Tab && flags.contains(.command) {
                endComposition(sender: sender)
                return false
            }
            if commitAndRepost(event: event, sender: sender, delay: 0.03) { return true }
            return false
        }

        if Self.timingCriticalKeyCodes.contains(Int(keyCode)) {
            // Terminal 등은 raw stdin으로 키를 먼저 소비해,
            // IME 커밋이 늦게 도착하면 키를 두 번 눌러야 동작하는 문제가 있음.
            // IntelliJ의 Shift+Arrow 선택 확장도 동일.
            // 선제 커밋 후 짧은 딜레이로 원본 키를 재주입.
            // 조합 중이 아니면 commitAndRepost가 false를 반환하고 자연스럽게 통과.
            //
            // 전역 탭이 살아 있으면 원본은 이미 interceptTimingCriticalKey에서
            // 삼켜져 여기까지 오지 않는다. 이 분기는 입력 모니터링 권한이 없어
            // 탭을 못 붙였을 때의 폴백 경로다.
            if commitAndRepost(event: event, sender: sender, delay: 0.03) { return true }
            return false
        }

        switch Int(keyCode) {
        case kVK_Space, kVK_Escape:
            // 타이밍에 덜 민감한 키: 조합만 닫고 이벤트는 통과.
            endComposition(sender: sender)
            return false

        case kVK_Delete:
            if let updated = automaton.backspace() {
                if updated.isEmpty {
                    // 조합이 완전히 지워짐. 마커가 실제 문서에 커밋된 적 없으므로
                    // 명시적으로 지우고, BS가 앞 글자를 삭제하지 않도록 소비.
                    clearMarker(sender: sender)
                    automaton.reset()
                    return true
                } else {
                    setMarker(updated, sender: sender)
                    return true
                }
            }
            return false

        default:
            break
        }

        guard let chars = event.charactersIgnoringModifiers, let first = chars.first else {
            endComposition(sender: sender)
            return false
        }

        guard let jamo = Keymap.toJamo(first, shift: shift) else {
            endComposition(sender: sender)
            return false
        }

        switch automaton.input(jamo) {
        case .composing(let s):
            setMarker(s, sender: sender)
        case .commit(let committed, let composing):
            commitMarker(committed: committed, composing: composing, sender: sender)
        }
        return true
    }

    private func toggleMode(sender: Any!) {
        endComposition(sender: sender)
        CurrentMode.shared.toggle()
    }

    override func commitComposition(_ sender: Any!) {
        imeLog.notice("RA1N commitComposition")
        endComposition(sender: sender)
    }

    override func activateServer(_ sender: Any!) {
        // 어떤 앱에 대해 활성화되었는지 남긴다. 특정 앱에서만 입력이 안 되는
        // 증상을 추적할 때 이 값 없이는 로그만으로 앱을 특정할 수 없다.
        let client = sender as? IMKTextInput
        let bundleID = client?.bundleIdentifier()
        imeLog.focus("RA1N activateServer bundle=\(bundleID ?? "?")")
        Self.activationSerial &+= 1
        super.activateServer(sender)
        automaton.reset()
        // 포커스 이동 시 새 클라이언트의 속성을 다시 로깅.
        attrsLogged = false
        // ClickMonitor가 선제 커밋할 수 있도록 현재 컨트롤러 등록.
        HangulInputController.current = self
        currentClient = sender as AnyObject?

        // 실행 시점에 입력 모니터링 권한이 없어 이벤트 탭이 안 붙었을 수 있으므로,
        // 입력기가 활성화될 때마다 재시도한다. 권한을 나중에 켠 경우 프로세스
        // 재시작(killall/재로그인) 없이 다음 활성화에서 전역 토글이 살아난다.
        if let app = NSApp.delegate as? AppDelegate {
            app.globalTap?.ensureStarted()
            app.clickMonitor?.ensureStarted()
        }

        // 클라이언트 캐스팅이 실패한 경우에는 activeBundleID를 건드리지 않는다
        // (nil로 덮으면 앱별 모드 기억이 엉뚱한 앱에 저장된다).
        if client != nil {
            CurrentMode.shared.appChanged(to: bundleID)
        }
    }

    override func deactivateServer(_ sender: Any!) {
        let bundleID = (sender as? IMKTextInput)?.bundleIdentifier()
        imeLog.focus("RA1N deactivateServer bundle=\(bundleID ?? "?")")
        if let bundleID {
            Self.lastDeactivation = (bundleID, CFAbsoluteTimeGetCurrent())
        }
        endComposition(sender: sender)
        if HangulInputController.current === self {
            HangulInputController.current = nil
        }
        currentClient = nil
        super.deactivateServer(sender)
    }

    /// 시스템 수준 마우스 다운 훅에서 호출.
    /// 포커스 변경 클릭이 전파되기 전에 진행 중인 조합을 먼저 커밋.
    /// handleFlagsChanged의 Cmd-down 선제 커밋과 대응하는 마우스 버전.
    /// - Parameter fromMouse: ClickMonitor가 부른 경우 true.
    ///   클릭마다 호출되므로 이 경로의 로그는 마우스 로그로 분류한다.
    ///   토글 키 경로에서는 조합 상태가 진단에 중요하므로 그대로 남긴다.
    func commitCurrent(fromMouse: Bool = false) {
        guard let sender = currentClient else {
            imeLog.notice("RA1N commitCurrent: no currentClient", kind: fromMouse ? .mouse : .general)
            return
        }
        // 포커스를 잃으려는 클라이언트에게 이유 없는 insertText를 호출하면
        // VSCode가 크래시난 적이 있으므로, 실제로 조합 중일 때만 호출.
        guard !automaton.currentComposition().isEmpty else {
            imeLog.notice("RA1N commitCurrent: nothing composing", kind: fromMouse ? .mouse : .general)
            return
        }
        imeLog.notice("RA1N commitCurrent: committing", kind: fromMouse ? .mouse : .general)
        endComposition(sender: sender)
    }

    // IMK에게 마우스 다운 이벤트도 받고 싶다고 알림.
    //
    // 기본 IMK 마우스 처리(NSKeyDownMask만 선언한 IME)는
    // 마커 밖에 찍힌 클릭을 삼킴 — 커밋은 하지만 클릭이 클라이언트의
    // 커서 이동까지 전달되지 않아 "첫 클릭은 커밋, 두 번째 클릭이 커서 이동"이 됨.
    override func recognizedEvents(_ sender: Any!) -> Int {
        // .flagsChanged: modifier 전환(Cmd down 등)을 handle()로 받기 위해 필요.
        // 없으면 IMK가 modifier 이벤트를 전달하지 않아 Cmd-down 선제 커밋이 동작하지 않음.
        let mask: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .flagsChanged]
        return Int(bitPattern: UInt(mask.rawValue))
    }

    override func mouseDown(onCharacterIndex index: Int,
                            coordinate point: NSPoint,
                            withModifier flags: Int,
                            continueTracking keepTracking: UnsafeMutablePointer<ObjCBool>!,
                            client sender: Any!) -> Bool {
        imeLog.mouse("RA1N mouseDown idx=\(index)")
        endComposition(sender: sender)
        if let kt = keepTracking { kt.pointee = false }
        return false  // 클릭이 클라이언트에 전파되도록 허용.
    }

    // MARK: - Status bar menu

    override func menu() -> NSMenu! {
        let menu = NSMenu()

        let prefsItem = NSMenuItem(title: "ra1n IME 설정",
                                   action: #selector(menuOpenPreferences),
                                   keyEquivalent: ",")
        // ⌘⌥, — 상태 표시줄 메뉴와 일치. IME 활성 중에도 입력할 가능성이 낮음.
        prefsItem.keyEquivalentModifierMask = [.command, .option]
        prefsItem.target = self
        menu.addItem(prefsItem)

        // 버전은 설정 창 하단에 표시하므로 별도 "정보" 항목을 두지 않는다.
        return menu
    }

    @objc private func menuOpenPreferences() {
        PreferencesWindowController.shared.show()
    }

    // MARK: - Marker-based composition
    //
    // IMK 표준 마커 흐름(setMarkedText / insertText) 사용.
    // 시스템 한국어 IME와 동일한 패턴이며,
    // NSTextView, NSTextField, WKWebView 등이 기본적으로 지원하는 방식.
    //
    //   - setMarkedText(s, replacementRange: NSNotFound): 활성 선택 영역을 마커로 교체.
    //     Cmd+A 후 한글 입력이 선택 영역을 깔끔히 대체함.
    //   - insertText(s, replacementRange: NSNotFound): 활성 마커를 커밋하고
    //     s를 일반 문서 텍스트로 기록.
    //   - Chromium contenteditable 등은 실제 IMK 조합 생명주기를 보고
    //     포커스 변경 시 깔끔하게 커밋 — 이중 커밋 없음.

    /// 진행 중 음절을 IMK 마커로 표시.
    /// replacementRange: NSNotFound로 두면 현재 선택 영역(또는 커서) 위치에 배치.
    private func setMarker(_ s: String, sender: Any?) {
        guard let client = sender as? IMKTextInput else { return }
        // backgroundColor: .clear만 지정.
        // NSMarkedClauseSegment나 NSUnderlineStyle은 제외해
        // Monaco 등에서 포커스 복귀 시 stale-state 문제를 방지.
        // selectionRange도 기본값(defaultRange) 사용.
        let attrs: [NSAttributedString.Key: Any] = [.backgroundColor: NSColor.clear]
        let attributed = NSAttributedString(string: s, attributes: attrs)
        client.setMarkedText(attributed,
                             selectionRange: NSRange(location: NSNotFound, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        imeLog.notice("RA1N setMarker s=\(s)")
    }

    /// 마커 오버레이 제거. 백스페이스로 조합을 완전히 지웠을 때 사용.
    /// 안 하면 마지막 자모가 클라이언트에 그대로 남음.
    private func clearMarker(sender: Any?) {
        guard let client = sender as? IMKTextInput else { return }
        client.setMarkedText("",
                             selectionRange: NSRange(location: 0, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        imeLog.notice("RA1N clearMarker")
    }

    /// 현재 마커를 일반 문서 텍스트로 커밋한 뒤, 다음 음절 마커가 있으면 설정.
    /// insertText가 활성 마커 범위를 자동 교체하므로
    /// Chromium 등의 포커스 변경 시 이중 커밋을 방지.
    private func commitMarker(committed: String, composing: String, sender: Any?) {
        guard let client = sender as? IMKTextInput else { return }
        imeLog.notice("RA1N commit committed=\(committed) composing=\(composing)")
        client.insertText(committed, replacementRange: NSRange(location: NSNotFound, length: 0))
        if !composing.isEmpty {
            DispatchQueue.main.async { [weak self] in
                self?.setMarker(composing, sender: sender)
            }
        }
    }

    /// GlobalKeyTap이 원본 키를 앱에 넘기기 전에 호출한다.
    /// 조합 중인 timing-critical 키면 커밋 + 재주입을 예약하고 true를 반환하며,
    /// 호출한 탭은 원본 이벤트를 삼킨다.
    ///
    /// IMK `handle()`이 true를 반환해 키를 "소비"해도, 그 규약을 지키지 않는
    /// 클라이언트가 있다. Chromium(Electron) 계열은 IME 처리 여부와 무관하게
    /// 원본 keyDown을 웹 뷰까지 전달하므로, 우리가 재주입한 키와 합쳐 Enter가
    /// 두 번 처리된다(Electron 터미널에서 조합 중 Shift+Enter → 두 줄).
    /// CGEventTap 단계에서 원본을 지우면 클라이언트 종류와 무관하게 항상 한 번만 남는다.
    ///
    /// 탭 콜백에서 실행되므로 여기서 insertText(IPC)를 동기로 호출하지 않는다.
    /// 콜백이 길어지면 시스템이 이벤트 탭을 비활성화한다.
    static func interceptTimingCriticalKey(keyCode: UInt16,
                                           flags: NSEvent.ModifierFlags) -> Bool {
        guard timingCriticalKeyCodes.contains(Int(keyCode)) else { return false }
        // Cmd/Ctrl/Opt 조합은 클라이언트 자체 단축키일 수 있으므로 탭이 건드리지 않는다.
        // 조합 중이라면 기존 IMK 경로가 그대로 커밋·재주입한다.
        guard flags.intersection([.command, .control, .option]).isEmpty else { return false }
        guard let controller = current,
              let client = controller.currentClient as? IMKTextInput else { return false }
        let composing = controller.automaton.currentComposition()
        guard !composing.isEmpty else { return false }

        // 다음 키가 남은 조합에 이어붙지 않도록 오토마톤은 즉시 비운다(로컬 상태라 IPC 없음).
        controller.automaton.reset()
        imeLog.notice("RA1N tap-intercept kc=\(keyCode) composing=\(composing)")
        DispatchQueue.main.async {
            client.insertText(composing,
                              replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak controller] in
            controller?.repostKey(modifierFlags: flags, keyCode: CGKeyCode(keyCode))
        }
        return true
    }

    /// 진행 중인 조합을 즉시 커밋하고 원본 키 이벤트를 `delay` 초 후 재주입.
    /// 실제로 커밋이 일어났을 때만 true를 반환 — 호출처는 이를 보고
    /// 원본 이벤트를 소비할지 결정.
    @discardableResult
    private func commitAndRepost(event: NSEvent, sender: Any!, delay: TimeInterval) -> Bool {
        let composing = automaton.currentComposition()
        guard !composing.isEmpty else { return false }
        endComposition(sender: sender)
        let mods = event.modifierFlags
        let key = CGKeyCode(event.keyCode)
        imeLog.notice("RA1N commitAndRepost kc=\(event.keyCode) delay=\(delay)")
        let post: () -> Void = { [weak self] in
            self?.repostKey(modifierFlags: mods, keyCode: key)
        }
        if delay <= 0 {
            DispatchQueue.main.async(execute: post)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: post)
        }
        return true
    }

    private func repostKey(modifierFlags: NSEvent.ModifierFlags, keyCode: CGKeyCode) {
        // 이벤트 소스에 태그를 찍어 handle()의 isSynthetic 체크에서 걸러내게 함.
        let src = CGEventSource(stateID: .combinedSessionState)
        src?.userData = kSyntheticTag
        var cgFlags: CGEventFlags = []
        if modifierFlags.contains(.shift)   { cgFlags.insert(.maskShift) }
        if modifierFlags.contains(.option)  { cgFlags.insert(.maskAlternate) }
        if modifierFlags.contains(.command) { cgFlags.insert(.maskCommand) }
        if modifierFlags.contains(.control) { cgFlags.insert(.maskControl) }
        if let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true) {
            down.setIntegerValueField(.eventSourceUserData, value: kSyntheticTag)
            down.flags = cgFlags
            down.post(tap: .cgAnnotatedSessionEventTap)
        }
        if let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) {
            up.setIntegerValueField(.eventSourceUserData, value: kSyntheticTag)
            up.flags = cgFlags
            up.post(tap: .cgAnnotatedSessionEventTap)
        }
    }

    /// 조합 종료(Enter, Space, Cmd 조합, 포커스 변경, 모드 전환, 마우스 클릭 등).
    /// 마커가 있으면 insertText로 일반 텍스트로 커밋.
    ///
    /// IMK 사양상 insertText는 활성 마커를 자동 커밋하고 해제함.
    /// 추가로 setMarkedText("")를 호출하면 Chromium contenteditable이
    /// 이를 별도 조합 생명주기로 해석해 포커스 복귀 시 mirror buffer를
    /// 자동 커밋하여 "마마" 중복이 발생할 수 있으므로 하지 않음.
    private func endComposition(sender: Any?) {
        defer { automaton.reset() }
        guard let client = sender as? IMKTextInput else { return }
        let composing = automaton.currentComposition()
        // 포커스가 바뀔 때마다 불리므로, 삽입할 것이 없으면 로그도 남기지 않는다.
        // 빈 조합까지 찍으면 클릭·앱 전환만으로 로그가 가득 찬다.
        if !composing.isEmpty {
            imeLog.notice("RA1N endComposition composing=\(composing)")
            client.insertText(composing, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
    }
}
