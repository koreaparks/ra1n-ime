import Cocoa
import Carbon

// HangulInputController에서도 동일한 태그를 사용해
// 재주입한 이벤트를 걸러낸다.
private let kSyntheticTag: Int64 = 0x5241314E494D45  // "RA1NIME" ASCII

/// 시스템 전역 CGEventTap. 모든 키 입력을 감시하여 사용자가 지정한
/// 한영 토글 키가 눌리면 한/영 전환을 실행한다.
/// IMK의 per-controller 핸들러보다 먼저 동작하므로, 어떤 앱이 포커스를
/// 가지고 있든 토글 키가 작동한다.
///
/// 단, Input Monitoring 권한이 필요하다. 권한이 없으면 start()가 실패하고
/// 포커스가 있는 텍스트 필드에서만 IMK handle() 경로로 동작한다.
///
/// 참고: Karabiner-Elements 등은 드라이버 레벨에서 이벤트를 변경하므로
/// 이 탭에서는 이미 Karabiner가 적용된 이벤트만 볼 수 있다.
final class GlobalKeyTap {
    /// KeyRecorderView가 녹화 중일 때 true. 녹화 중에는 토글 키가
    /// 자기 자신을 다시 발동하지 않도록 이벤트를 통과시킨다.
    static var isRecordingActive: Bool = false

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    /// 물리적으로 눌려 있는 토글 modifier의 키코드. 안 눌려 있으면 nil.
    /// 눌림 순간에 토글을 발동한다(일반 모드는 flagsChanged까지 삼키고,
    /// "키 통과" 모드는 삼키지 않고 흘려보낸다).
    /// 키가 눌린 상태에서 다른 키가 눌리면 해당 이벤트에서 토글 키의
    /// modifier 플래그를 제거해 ⌘+A가 일반 A로 전달되게 한다.
    /// 토글 키를 여러 개 등록할 수 있으므로 어느 키가 눌렸는지까지 기억한다.
    private var heldBindingKeyCode: UInt16?

    /// 현재 전면 앱에 적용할 동작. handle()은 이 값만 읽는다.
    ///
    /// 이벤트 콜백에서 `NSWorkspace.frontmostApplication`을 직접 조회하면
    /// 키 입력마다 프로세스 간 통신이 일어나 콜백이 느려지고, 결국 탭이
    /// `tapDisabledByTimeout`으로 죽는다. 앱 전환·설정 변경 시점에만
    /// 다시 계산해 값 하나로 들고 있는다.
    private var frontAppMode: AppKeyMode = .normal
    private var frontAppBundleID: String?
    private var appObserver: NSObjectProtocol?
    private var prefsObserver: NSObjectProtocol?

    @discardableResult
    func start() -> Bool {
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()

        guard let machPort = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { (_, type, event, info) -> Unmanaged<CGEvent>? in
                guard let info = info else { return Unmanaged.passUnretained(event) }
                let me = Unmanaged<GlobalKeyTap>.fromOpaque(info).takeUnretainedValue()
                return me.handle(type: type, event: event)
            },
            userInfo: userInfo)
        else {
            DebugLogger.shared.event("GlobalKeyTap: tapCreate 실패 — 입력 모니터링 권한 필요")
            return false
        }

        self.tap = machPort
        self.runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, machPort, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: machPort, enable: true)
        startWatchingFrontmostApp()
        DebugLogger.shared.event(
            "GlobalKeyTap 설치됨 (session level, pid=\(ProcessInfo.processInfo.processIdentifier))")
        return true
    }

    deinit {
        if let o = appObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        if let o = prefsObserver { NotificationCenter.default.removeObserver(o) }
    }

    /// 실행 시점에 입력 모니터링 권한이 없어 탭 생성이 실패했을 수 있다.
    /// 권한을 나중에 켠 경우 프로세스 재시작 없이 살아나도록, 입력기 활성화
    /// 시점에 이 메서드로 재시도한다. 이미 붙어 있으면 아무 것도 하지 않는다.
    /// (탭 생성은 메인 런루프에 소스를 등록하므로 항상 메인 스레드에서 수행)
    func ensureStarted() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.tap == nil else { return }
            self.start()
        }
    }

    // MARK: - 제외 앱 추적

    /// 전면 앱 변화와 제외 목록 변경을 구독해 `frontAppExcluded`를 갱신한다.
    /// 탭 콜백과 이 알림들은 모두 메인 런루프에서 처리되므로 별도 동기화가 필요 없다.
    private func startWatchingFrontmostApp() {
        guard appObserver == nil else { return }

        appObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.updateFrontApp(app?.bundleIdentifier)
        }

        prefsObserver = NotificationCenter.default.addObserver(
            forName: Preferences.excludedAppsDidChange,
            object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.updateFrontApp(self.frontAppBundleID, force: true)
        }

        updateFrontApp(NSWorkspace.shared.frontmostApplication?.bundleIdentifier, force: true)
    }

    /// `force`는 번들 ID가 그대로여도 재계산이 필요한 경우(설정 변경)에 쓴다.
    private func updateFrontApp(_ bundleID: String?, force: Bool = false) {
        if !force, bundleID == frontAppBundleID { return }
        frontAppBundleID = bundleID

        let mode = bundleID.map { Preferences.shared.appKeyMode($0) } ?? .normal
        guard mode != frontAppMode else { return }
        frontAppMode = mode

        // 모드가 바뀌는 순간 눌림 추적을 리셋한다. 통과 구간에서는 modifier
        // 해제를 놓칠 수 있고, 그 상태가 남으면 복귀 후 엉뚱한 이벤트에서
        // 플래그가 제거된다.
        heldBindingKeyCode = nil

        DebugLogger.shared.event(
            "GlobalKeyTap 앱 모드 \(mode): \(bundleID ?? "?")")
    }

    // MARK: - Event handling

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if GlobalKeyTap.isRecordingActive { return pass }

        // 콜백이 느리거나 권한이 해제되면 탭이 비활성화될 수 있음. 방어적으로 재활성화.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return pass
        }

        // 제외 앱(원격 데스크톱·VM 등)이 전면이면 아무 것도 건드리지 않는다.
        // 토글 키까지 그대로 흘려보내야 원격/게스트 OS가 그 키를 받을 수 있다.
        if frontAppMode == .passthrough { return pass }

        let kc = UInt16(event.getIntegerValueField(.keyboardEventKeycode))

        // 원격 데스크톱 호스트처럼 CGEventPost로 합성한 이벤트는 물리 키보드와
        // 타입·플래그가 다를 수 있다(모디파이어가 flagsChanged가 아니라 keyDown으로
        // 오거나, device 비트 없이 generic 비트만 실리는 등). 토글 키가 먹지 않는
        // 상황을 사후에 구분할 수 있도록 modifier 관련 이벤트만 남긴다.
        // 주입한 프로세스 pid를 함께 남겨 물리 키보드와 합성 입력을 구분한다.
        // debugLogging이 꺼져 있으면 문자열 생성 비용조차 들지 않는다.
        if type == .flagsChanged || KeyBinding.isModifierKey(kc) {
            DebugLogger.shared.notice(String(
                format: "tap type=%d kc=0x%02X flags=0x%llX srcPid=%lld",
                type.rawValue, Int(kc), event.flags.rawValue,
                event.getIntegerValueField(.eventSourceUnixProcessID)))
        }

        // 등록된 토글 키는 전부 같은 동작을 하므로 목록 중 하나만 맞으면 발동.
        let bindings = Preferences.shared.activeToggleBindings
        // 토글 키가 하나도 없으면 모든 이벤트를 그대로 통과.
        guard !bindings.isEmpty else { return pass }
        let flags = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))

        // 복구: 포커스 변경이나 절전 등으로 modifier 해제를 놓쳤을 때
        // 플래그 상태를 보고 즉시 복구. 두 모드 모두 눌림을 추적한다.
        if let held = heldBindingKeyCode, !KeyBinding.isModifierKeyDown(held, in: flags) {
            heldBindingKeyCode = nil
        }

        // "키 통과" 앱: 한/영은 전환하되 토글 키 이벤트 자체는 삼키지 않는다.
        // 그래야 원격/게스트 OS도 같은 키를 받아 함께 전환된다.
        //
        // 다만 눌림 추적과 플래그 제거는 일반 모드와 똑같이 한다. 토글 키가
        // ⌘처럼 단축키의 modifier이기도 하면, 누른 채 다른 키를 쳤을 때
        // ⌘+A 같은 단축키가 그대로 발동해 버리기 때문이다. 토글 키는 누르는
        // 순간 눌렀다 뗀 것으로 취급하고, 뒤따르는 이벤트에서는 그 비트를 지운다.
        if frontAppMode == .toggleAndPass {
            switch type {
            case .flagsChanged:
                guard KeyBinding.isModifierKey(kc) else { return pass }

                if bindings.contains(where: { $0.kind == .modifierTap && $0.keyCode == kc }) {
                    if KeyBinding.isModifierKeyDown(kc, in: flags) {
                        heldBindingKeyCode = kc
                        DispatchQueue.main.async { Self.fireToggle() }
                    } else {
                        heldBindingKeyCode = nil
                    }
                    return pass  // 삼키지 않고 원본을 그대로 넘긴다
                }

                // 토글 키가 눌린 상태에서 눌린 다른 modifier에서도 비트를 제거.
                if let held = heldBindingKeyCode {
                    stripBindingModFlags(from: event, kc: held)
                }
                return pass

            case .keyDown:
                guard kc != 0xFFFF,
                      event.getIntegerValueField(.eventSourceUserData) != kSyntheticTag
                else { return pass }

                if let held = heldBindingKeyCode {
                    stripBindingModFlags(from: event, kc: held)
                }

                let sided = Preferences.shared.distinguishSidedModifiers
                if bindings.contains(where: { $0.matchesCombo(keyCode: kc,
                                                              rawFlags: UInt(event.flags.rawValue),
                                                              distinguishSided: sided) }) {
                    DispatchQueue.main.async { Self.fireToggle() }
                }
                return pass

            default:
                return pass
            }
        }

        switch type {
        case .flagsChanged:
            guard KeyBinding.isModifierKey(kc) else { return pass }
            let isDown = KeyBinding.isModifierKeyDown(kc, in: flags)

            if bindings.contains(where: { $0.kind == .modifierTap && $0.keyCode == kc }) {
                // 눌림 순간에 토글 발동. 이후 해제까지 양쪽 이벤트를 삼켜
                // OS가 modifier 전환을 감지하지 못하게 한다.
                if isDown {
                    heldBindingKeyCode = kc
                    DispatchQueue.main.async { Self.fireToggle() }
                } else {
                    heldBindingKeyCode = nil
                }
                return nil
            }

            // 토글 키가 눌린 상태에서 다른 modifier가 눌리면
            // 해당 modifier의 플래그에서 토글 키 비트를 제거.
            if let held = heldBindingKeyCode {
                stripBindingModFlags(from: event, kc: held)
            }
            return pass

        case .keyDown:
            // Karabiner가 가끔 보내는 sentinel 키. 무시.
            if kc == 0xFFFF { return pass }

            // 우리가 재주입한 이벤트는 다시 가로채지 않고 그대로 통과.
            if event.getIntegerValueField(.eventSourceUserData) == kSyntheticTag { return pass }

            // 토글 modifier가 눌린 상태에서는 후속 이벤트에서
            // 해당 modifier 비트를 제거해 단축키 오동작을 막는다.
            if let held = heldBindingKeyCode {
                stripBindingModFlags(from: event, kc: held)
            }

            let sided = Preferences.shared.distinguishSidedModifiers
            if bindings.contains(where: { $0.matchesCombo(keyCode: kc,
                                                          rawFlags: UInt(event.flags.rawValue),
                                                          distinguishSided: sided) }) {
                DispatchQueue.main.async { Self.fireToggle() }
                return nil  // 삼킴
            }

            // 조합 중 Enter/Tab/Home/화살표 등은 여기서 원본을 제거한다.
            // IMK handle()에서 소비(true)해도 Chromium 계열은 원본 keyDown을
            // 웹 뷰까지 전달해 재주입분과 합쳐 두 번 처리되기 때문.
            // (자세한 배경은 HangulInputController.interceptTimingCriticalKey 주석)
            // 플래그는 stripBindingModFlags 적용 후 값을 다시 읽는다.
            let curFlags = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
            if HangulInputController.interceptTimingCriticalKey(keyCode: kc, flags: curFlags) {
                return nil  // 삼킴 — 커밋 후 재주입한 키만 앱에 도달
            }
            return pass

        default:
            return pass
        }
    }

    /// 이벤트 플래그에서 토글 키의 modifier 비트를 제거.
    /// 반대쪽 modifier(예: Left⌘)가 동시에 눌려 있지 않을 때만
    /// generic 비트(⌘)도 제거한다.
    private func stripBindingModFlags(from event: CGEvent, kc: UInt16) {
        let (dev, otherDev, gen) = KeyBinding.modifierFlagBits(kc)
        if dev == 0 { return }  // Caps Lock 등은 제거할 것 없음
        var f = event.flags.rawValue
        f &= ~dev
        if (f & otherDev) == 0 {
            f &= ~gen
        }
        event.flags = CGEventFlags(rawValue: f)
    }

    // MARK: - Toggle action

    /// 한/영 토글 실행. 전역 탭과 상태 표시줄 클릭이 공유하는 단일 경로.
    ///
    /// 진행 중인 조합을 먼저 커밋한다. IMK 경로(`HangulInputController.toggleMode`)는
    /// 이미 그렇게 하지만, 전역 탭이 토글 키를 삼켜 IMK 경로가 실행되지 않으므로
    /// 여기서 커밋하지 않으면 조합이 오토마톤에 남는다. 그 상태로 다시 한글 모드로
    /// 돌아오면 남은 조합에 새 입력이 이어붙어("ㅎ" 잔류 후 ㅏ → "하") 모드가
    /// 바뀌지 않은 것처럼 보인다. `test_cases.md` E1이 요구하는 동작.
    static func fireToggle() {
        // 조합 중이 아니면 commitCurrent가 아무 것도 하지 않으므로 무조건 호출해도 안전.
        HangulInputController.current?.commitCurrent()

        let switchToSelf = Preferences.shared.switchToSelfOnToggle
        let isOurs = isCurrentSourceRa1nIME()

        // 아이콘은 바뀌는데 실제 입력 언어가 안 바뀌는 증상은 재현이 어려우므로,
        // 토글 시점의 판단 근거를 debugLogging과 무관하게 남긴다.
        // pid를 함께 남겨 중복 인스턴스가 각자 토글하는 상황을 구분한다.
        DebugLogger.shared.event(
            "toggle pid=\(ProcessInfo.processInfo.processIdentifier) "
            + "front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?") "
            + "mode=\(CurrentMode.shared.mode.rawValue) "
            + "switchToSelf=\(switchToSelf) isOurs=\(isOurs)")

        if switchToSelf, !isOurs {
            activateRa1nIME()
            CurrentMode.shared.set(.korean)
            return
        }

        CurrentMode.shared.toggle()
    }

    // MARK: - Input source switching

    private static func isCurrentSourceRa1nIME() -> Bool {
        guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let idPtr = TISGetInputSourceProperty(current, kTISPropertyInputSourceID) else {
            return false
        }
        let sourceID = Unmanaged<CFString>.fromOpaque(idPtr).takeUnretainedValue() as String
        return sourceID.hasPrefix(bundleId)
    }

    private static func activateRa1nIME() {
        guard let list = TISCreateInputSourceList(nil, true)?.takeRetainedValue() else {
            DebugLogger.shared.event("TISCreateInputSourceList가 nil 반환")
            return
        }
        let count = CFArrayGetCount(list)
        for i in 0..<count {
            let source = unsafeBitCast(CFArrayGetValueAtIndex(list, i), to: TISInputSource.self)
            guard let idPtr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { continue }
            let sourceID = Unmanaged<CFString>.fromOpaque(idPtr).takeUnretainedValue() as String
            DebugLogger.shared.notice("RA1N source #\(i) id=\(sourceID)")
            if sourceID.hasPrefix(bundleId) {
                // 전환 실패는 "아이콘만 바뀌고 입력 언어는 그대로"의 직접 원인이 되므로
                // 결과 코드를 반드시 남긴다.
                let err = TISSelectInputSource(source)
                DebugLogger.shared.event("TISSelectInputSource \(sourceID) err=\(err)")
                refreshInputContext()
                return
            }
        }
        DebugLogger.shared.event("입력 소스 목록(\(count)개)에서 \(bundleId) 를 찾지 못함")
    }

    /// 입력 소스를 전환해도 현재 포커스 클라이언트는 다음 포커스 변경 전까지
    /// 이전 IME와 계속 통신할 수 있다. 아무 효과 없는 키 이벤트를 보내
    /// NSTextInputContext가 활성 입력 소스를 즉시 재평가하도록 유도.
    private static func refreshInputContext() {
        let src = CGEventSource(stateID: .combinedSessionState)
        let key: CGKeyCode = 0x3F // Function 키 — 대부분의 앱이 무시
        if let down = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: true) {
            down.setIntegerValueField(.eventSourceUserData, value: kSyntheticTag)
            down.post(tap: .cgAnnotatedSessionEventTap)
        }
        if let up = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false) {
            up.setIntegerValueField(.eventSourceUserData, value: kSyntheticTag)
            up.post(tap: .cgAnnotatedSessionEventTap)
        }
        DebugLogger.shared.notice("RA1N refreshInputContext sent synthetic Function key")
    }
}
