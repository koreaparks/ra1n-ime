import Cocoa
import Carbon

/// 다른 앱이 입력 소스를 잠깐 바꿨다가 ra1nIME로 되돌린 뒤, 원래 입력창이
/// ra1nIME에 다시 연결되지 않는 문제를 감지해 복구한다.
///
/// 재현 경로: Raycast의 "입력 소스 자동 전환"(열 때 ABC, 닫을 때 원래대로).
/// 1. Raycast가 열리며 ABC로 바꾼다 → 쓰던 입력창(예: Orca)의 ra1nIME 연결이 끊긴다.
/// 2. Raycast가 닫히며 ra1nIME로 되돌린다. 그런데 Raycast 패널은 앱을 활성화하지
///    않고 키보드 포커스만 잠시 가져가므로, 원래 앱 입장에서는 포커스를 잃었다가
///    되찾은 일이 없다. 그래서 원래 입력창에 activateServer가 다시 오지 않는다.
/// 3. 시스템 입력 소스는 ra1nIME인데 그 입력창은 계속 ABC로 입력된다.
///    토글은 내부 한/영만 바꾸므로 소용없고, 입력창을 다시 클릭해야 풀린다.
///
/// 이 상태에서 메뉴 막대로 ABC→ra1nIME를 다시 고르면 풀리는 것을 확인했다(2026-12-07).
/// 같은 동작을 자동으로 수행한다.
///
/// 개입 조건을 좁게 잡는다. 입력 소스가 ra1nIME를 떠나는 순간 실제로 끊긴 연결이 있고,
/// 돌아온 뒤에도 그 앱이 여전히 전면인데 재연결이 없을 때만 움직인다. 메뉴 막대로
/// 입력 소스를 바꾸는 평소 상황에서는 activateServer가 곧바로 오므로 아무 것도 하지 않는다.
final class InputSourceReconnector: NSObject {
    /// 돌아온 뒤 재연결을 기다리는 시간. 정상적인 재연결은 수 ms 안에 온다.
    private static let checkDelay: TimeInterval = 0.3
    /// 복구 전환(다른 소스 → ra1nIME) 사이 간격. 너무 붙이면 앱이 두 전환을
    /// 하나로 합쳐 "변화 없음"으로 처리할 수 있다.
    private static let hopDelay: TimeInterval = 0.1
    /// 전환 알림은 비동기로 오므로, 복구가 일으킨 알림이 지나갈 때까지 감시를 멈추는 시간.
    private static let settleDelay: TimeInterval = 0.2
    /// 복구 시도 횟수. 패널이 아직 닫히는 중이라 첫 시도가 빗나갈 수 있어 한 번 더 둔다.
    private static let maxAttempts = 2

    /// 직전에 본 입력 소스가 ra1nIME였는지.
    private var wasOurs = false
    /// ra1nIME를 떠난 시각과 떠나 있는 동안의 입력 소스 ID.
    private var away: (at: CFAbsoluteTime, sourceID: String)?
    /// 복구 중 스스로 일으킨 전환 알림을 무시하기 위한 플래그.
    private var repairing = false

    func start() {
        wasOurs = InputSources.currentIsOurs()
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(selectedSourceChanged),
            name: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            // 입력기는 전면 앱이 되는 일이 없어, 기본 동작이면 알림이 보류된다.
            suspensionBehavior: .deliverImmediately)
    }

    deinit {
        DistributedNotificationCenter.default().removeObserver(self)
    }

    @objc private func selectedSourceChanged() {
        if Thread.isMainThread {
            handleChange()
        } else {
            DispatchQueue.main.async { [weak self] in self?.handleChange() }
        }
    }

    private func handleChange() {
        guard !repairing, let id = InputSources.currentID() else { return }
        let ours = InputSources.isOurs(id)
        defer { wasOurs = ours }

        if !ours {
            if wasOurs {
                away = (CFAbsoluteTimeGetCurrent(), id)
            } else if let left = away {
                // 다른 소스끼리 옮겨 다닌 경우 마지막 소스를 복구 경유지로 쓴다.
                away = (left.at, id)
            }
            return
        }

        guard !wasOurs, let left = away else { return }
        away = nil

        // 떠나는 순간 끊긴 연결이 없었다면 되살릴 입력창도 없다.
        guard let lost = HangulInputController.lastDeactivation,
              abs(lost.at - left.at) < 1.0 else { return }

        let serial = HangulInputController.activationSerial
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.checkDelay) { [weak self] in
            self?.verify(bundleID: lost.bundleID, viaID: left.sourceID,
                         serial: serial, attempt: 0)
        }
    }

    /// 재연결 여부를 확인하고, 없으면 복구를 시도한다.
    /// `serial`은 ra1nIME로 돌아온 시점의 활성화 카운터로, 이후 activateServer가
    /// 한 번이라도 오면 값이 달라진다.
    private func verify(bundleID: String, viaID: String, serial: UInt64, attempt: Int) {
        if HangulInputController.activationSerial != serial {
            if attempt > 0 {
                DebugLogger.shared.event(
                    "입력 소스 복귀 후 재연결 복구 성공 (app=\(bundleID), 시도 \(attempt)회)")
            }
            return
        }

        // 그 사이 다른 앱으로 갔거나 입력 소스를 또 바꿨다면 손대지 않는다.
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID,
              InputSources.currentIsOurs() else { return }

        guard attempt < Self.maxAttempts else {
            DebugLogger.shared.event(
                "입력 소스 복귀 후 재연결 복구 실패 (app=\(bundleID), 시도 \(attempt)회)")
            return
        }

        DebugLogger.shared.event(
            "입력 소스 복귀 후 재연결 없음 → \(viaID) 경유 재선택 (app=\(bundleID), 시도 \(attempt + 1))")
        hop(viaID: viaID) { [weak self] in
            self?.verify(bundleID: bundleID, viaID: viaID, serial: serial, attempt: attempt + 1)
        }
    }

    /// 다른 입력 소스를 잠깐 거쳐 ra1nIME를 다시 선택한다.
    /// 사용자가 메뉴 막대로 ABC→ra1nIME를 고르는 것과 같은 동작이다.
    private func hop(viaID: String, completion: @escaping () -> Void) {
        let via = InputSources.isOurs(viaID) ? nil : InputSources.find(id: viaID)
        guard let ours = InputSources.ours(),
              let via = via ?? InputSources.asciiLayout() else {
            completion()
            return
        }

        repairing = true
        let viaErr = TISSelectInputSource(via)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hopDelay) { [weak self] in
            let oursErr = TISSelectInputSource(ours)
            if viaErr != noErr || oursErr != noErr {
                DebugLogger.shared.event(
                    "재연결 복구 중 TISSelectInputSource 오류 via=\(viaErr) ours=\(oursErr)")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelay) {
                guard let self else { return }
                self.repairing = false
                self.wasOurs = InputSources.currentIsOurs()
                completion()
            }
        }
    }
}

/// TIS 입력 소스 조회 헬퍼.
enum InputSources {
    static func currentID() -> String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
            return nil
        }
        return id(of: source)
    }

    static func currentIsOurs() -> Bool {
        currentID().map(isOurs) ?? false
    }

    /// 등록된 입력 소스 ID는 모두 번들 ID로 시작한다.
    static func isOurs(_ id: String) -> Bool {
        id.hasPrefix(bundleId)
    }

    static func find(id: String) -> TISInputSource? {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource]
        return list?.first
    }

    /// ra1nIME의 한국어 입력 모드.
    static func ours() -> TISInputSource? {
        find(id: kKoreanModeID)
    }

    /// 복구 경유지를 못 찾았을 때 쓰는 영문 자판(보통 ABC).
    static func asciiLayout() -> TISInputSource? {
        TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
    }

    private static func id(of source: TISInputSource) -> String? {
        guard let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else {
            return nil
        }
        return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
    }
}
