import AppKit
import Carbon.HIToolbox
import SwiftUI

/// 用户录制的全局呼出快捷键组合（基于 Carbon RegisterEventHotKey，无需辅助功能权限）。
struct HotKeyCombo: Codable, Equatable, Sendable {
    var keyCode: UInt32
    var carbonModifiers: UInt32
    var displayString: String

    /// 将 NSEvent 修饰键转换为 Carbon 修饰键掩码。
    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.command) { mask |= UInt32(cmdKey) }
        if flags.contains(.option) { mask |= UInt32(optionKey) }
        if flags.contains(.control) { mask |= UInt32(controlKey) }
        if flags.contains(.shift) { mask |= UInt32(shiftKey) }
        return mask
    }

    /// 至少包含 ⌘ / ⌥ / ⌃ 之一，避免纯字母或 Shift+字母误触打断正常输入。
    static func hasRequiredModifier(_ carbonModifiers: UInt32) -> Bool {
        let required = UInt32(cmdKey) | UInt32(optionKey) | UInt32(controlKey)
        return (carbonModifiers & required) != 0
    }

    static func symbolString(keyCode: UInt32, carbonModifiers: UInt32) -> String? {
        guard hasRequiredModifier(carbonModifiers),
              let key = keyLabel(for: keyCode) else { return nil }
        var parts = ""
        if (carbonModifiers & UInt32(controlKey)) != 0 { parts += "⌃" }
        if (carbonModifiers & UInt32(optionKey)) != 0 { parts += "⌥" }
        if (carbonModifiers & UInt32(shiftKey)) != 0 { parts += "⇧" }
        if (carbonModifiers & UInt32(cmdKey)) != 0 { parts += "⌘" }
        return parts + key
    }

    static func from(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> HotKeyCombo? {
        let mods = carbonModifiers(from: modifierFlags)
        let code = UInt32(keyCode)
        guard let display = symbolString(keyCode: code, carbonModifiers: mods) else { return nil }
        return HotKeyCombo(keyCode: code, carbonModifiers: mods, displayString: display)
    }

    private static let keyNames: [UInt32: String] = [
        UInt32(kVK_ANSI_A): "A", UInt32(kVK_ANSI_B): "B", UInt32(kVK_ANSI_C): "C", UInt32(kVK_ANSI_D): "D",
        UInt32(kVK_ANSI_E): "E", UInt32(kVK_ANSI_F): "F", UInt32(kVK_ANSI_G): "G", UInt32(kVK_ANSI_H): "H",
        UInt32(kVK_ANSI_I): "I", UInt32(kVK_ANSI_J): "J", UInt32(kVK_ANSI_K): "K", UInt32(kVK_ANSI_L): "L",
        UInt32(kVK_ANSI_M): "M", UInt32(kVK_ANSI_N): "N", UInt32(kVK_ANSI_O): "O", UInt32(kVK_ANSI_P): "P",
        UInt32(kVK_ANSI_Q): "Q", UInt32(kVK_ANSI_R): "R", UInt32(kVK_ANSI_S): "S", UInt32(kVK_ANSI_T): "T",
        UInt32(kVK_ANSI_U): "U", UInt32(kVK_ANSI_V): "V", UInt32(kVK_ANSI_W): "W", UInt32(kVK_ANSI_X): "X",
        UInt32(kVK_ANSI_Y): "Y", UInt32(kVK_ANSI_Z): "Z",
        UInt32(kVK_ANSI_0): "0", UInt32(kVK_ANSI_1): "1", UInt32(kVK_ANSI_2): "2", UInt32(kVK_ANSI_3): "3",
        UInt32(kVK_ANSI_4): "4", UInt32(kVK_ANSI_5): "5", UInt32(kVK_ANSI_6): "6", UInt32(kVK_ANSI_7): "7",
        UInt32(kVK_ANSI_8): "8", UInt32(kVK_ANSI_9): "9",
        UInt32(kVK_Space): "Space",
        UInt32(kVK_ANSI_Minus): "-", UInt32(kVK_ANSI_Equal): "=",
        UInt32(kVK_ANSI_LeftBracket): "[", UInt32(kVK_ANSI_RightBracket): "]",
        UInt32(kVK_ANSI_Semicolon): ";", UInt32(kVK_ANSI_Quote): "'",
        UInt32(kVK_ANSI_Comma): ",", UInt32(kVK_ANSI_Period): ".",
        UInt32(kVK_ANSI_Slash): "/", UInt32(kVK_ANSI_Backslash): "\\",
        UInt32(kVK_ANSI_Grave): "`",
        UInt32(kVK_F1): "F1", UInt32(kVK_F2): "F2", UInt32(kVK_F3): "F3", UInt32(kVK_F4): "F4",
        UInt32(kVK_F5): "F5", UInt32(kVK_F6): "F6", UInt32(kVK_F7): "F7", UInt32(kVK_F8): "F8",
        UInt32(kVK_F9): "F9", UInt32(kVK_F10): "F10", UInt32(kVK_F11): "F11", UInt32(kVK_F12): "F12",
    ]

    static func keyLabel(for keyCode: UInt32) -> String? {
        keyNames[keyCode]
    }

    /// 将已保存的组合键转为 SwiftUI KeyEquivalent，供菜单栏右侧原生键帽显示。
    var keyEquivalent: KeyEquivalent? {
        if keyCode == UInt32(kVK_Space) { return .space }
        guard let label = Self.keyLabel(for: keyCode), label.count == 1,
              let ch = label.lowercased().first else { return nil }
        return KeyEquivalent(ch)
    }

    var eventModifiers: SwiftUI.EventModifiers {
        var mods: SwiftUI.EventModifiers = []
        if (carbonModifiers & UInt32(controlKey)) != 0 { mods.insert(.control) }
        if (carbonModifiers & UInt32(optionKey)) != 0 { mods.insert(.option) }
        if (carbonModifiers & UInt32(shiftKey)) != 0 { mods.insert(.shift) }
        if (carbonModifiers & UInt32(cmdKey)) != 0 { mods.insert(.command) }
        return mods
    }
}

extension View {
    @ViewBuilder
    func optionalHotKeyShortcut(_ combo: HotKeyCombo?) -> some View {
        if let combo, let key = combo.keyEquivalent {
            self.keyboardShortcut(key, modifiers: combo.eventModifiers)
        } else {
            self
        }
    }
}

@MainActor
final class GlobalHotKeyManager: ObservableObject {
    static let shared = GlobalHotKeyManager()
    private static let storageKey = "globalHotKeyCombo"
    private static let signature: OSType = 0x5344_484B // 'SDHK'
    private static let hotKeyIDValue: UInt32 = 1

    @Published private(set) var combo: HotKeyCombo?
    @Published var conflictError: String?

    var onTrigger: (() -> Void)?

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?

    private init() {
        installHandlerIfNeeded()
        if let saved = loadSaved() {
            _ = applyRegistration(saved, persist: false)
        }
    }

    private func loadSaved() -> HotKeyCombo? {
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey) else { return nil }
        return try? JSONDecoder().decode(HotKeyCombo.self, from: data)
    }

    private func save(_ value: HotKeyCombo?) {
        if let value, let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.storageKey)
        }
    }

    private func installHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, event, _ in
            var id = EventHotKeyID()
            let err = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &id
            )
            if err == noErr && id.signature == GlobalHotKeyManager.signature && id.id == GlobalHotKeyManager.hotKeyIDValue {
                DispatchQueue.main.async {
                    GlobalHotKeyManager.shared.onTrigger?()
                }
            }
            return noErr
        }
        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &eventType, nil, &eventHandlerRef)
    }

    @discardableResult
    func register(_ newCombo: HotKeyCombo?) -> Bool {
        applyRegistration(newCombo, persist: true)
    }

    private func unregisterCurrent() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
    }

    private func applyRegistration(_ newCombo: HotKeyCombo?, persist: Bool) -> Bool {
        let previous = combo
        unregisterCurrent()
        conflictError = nil

        guard let newCombo else {
            combo = nil
            if persist { save(nil) }
            return true
        }

        installHandlerIfNeeded()
        let hkID = EventHotKeyID(signature: Self.signature, id: Self.hotKeyIDValue)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(newCombo.keyCode, newCombo.carbonModifiers, hkID, GetApplicationEventTarget(), 0, &ref)
        if status == noErr, let ref {
            hotKeyRef = ref
            combo = newCombo
            if persist { save(newCombo) }
            return true
        }

        // 注册失败（常见于被系统或其他应用占用），尽量恢复原快捷键并提示用户换一个。
        if let previous {
            var restored: EventHotKeyRef?
            if RegisterEventHotKey(previous.keyCode, previous.carbonModifiers, hkID, GetApplicationEventTarget(), 0, &restored) == noErr {
                hotKeyRef = restored
            }
        }
        conflictError = L("该快捷键已被系统或其他应用占用，请换一个组合")
        return false
    }
}

/// 设置页里的轻量快捷键录制按钮：点一下进入录制态，按下组合键即生效，按 Esc 取消。
struct HotKeyRecorderControl: View {
    @ObservedObject private var manager = GlobalHotKeyManager.shared
    @State private var isRecording = false
    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: 8) {
            Button {
                if isRecording { stopRecording() } else { startRecording() }
            } label: {
                Text(buttonLabel)
                    .font(.system(size: 12.5, weight: manager.combo != nil || isRecording ? .semibold : .regular, design: .rounded))
                    .foregroundStyle(isRecording ? Theme.tint : (manager.combo != nil ? .primary : .secondary))
                    .frame(minWidth: 112)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isRecording ? Theme.tint.opacity(0.12) : Theme.raised)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(isRecording ? Theme.tint : Theme.line, lineWidth: isRecording ? 1.5 : 1)
                    )
            }
            .buttonStyle(.plain)

            if manager.combo != nil {
                Button(L("清除")) {
                    stopRecording()
                    manager.register(nil)
                }
                .buttonStyle(ShandianSecondaryButtonStyle())
            }
        }
        .onDisappear { stopRecording() }
    }

    private var buttonLabel: String {
        if isRecording { return L("请按下组合键…") }
        return manager.combo?.displayString ?? L("点击录制")
    }

    private func startRecording() {
        stopRecording()
        manager.conflictError = nil
        isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Esc 取消录制
            if event.keyCode == UInt16(kVK_Escape) {
                stopRecording()
                return nil
            }
            // 无修饰键的 Delete / Backspace 清除已设快捷键
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if (event.keyCode == UInt16(kVK_Delete) || event.keyCode == UInt16(kVK_ForwardDelete)) && flags.isEmpty {
                stopRecording()
                manager.register(nil)
                return nil
            }
            if let combo = HotKeyCombo.from(keyCode: event.keyCode, modifierFlags: flags) {
                stopRecording()
                _ = manager.register(combo)
            } else {
                manager.conflictError = L("请包含 ⌘、⌥ 或 ⌃ 修饰键")
            }
            return nil
        }
    }

    private func stopRecording() {
        isRecording = false
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}
