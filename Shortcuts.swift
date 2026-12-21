import AppKit
import Carbon.HIToolbox

enum ShortcutAction: String, CaseIterable {
    case history, pin, visibility, passThrough

    var title: String {
        switch self {
        case .history: "打开剪贴板历史"
        case .pin: "贴出剪贴板内容"
        case .visibility: "隐藏或显示全部贴图"
        case .passThrough: "切换鼠标穿透"
        }
    }
    var standard: ShortcutKey {
        switch self {
        case .history: ShortcutKey(code: kVK_ANSI_C, modifiers: cmdKey | shiftKey, name: "C")
        case .pin: ShortcutKey(code: kVK_F3, modifiers: 0, name: "F3")
        case .visibility: ShortcutKey(code: kVK_F3, modifiers: shiftKey, name: "F3")
        case .passThrough: ShortcutKey(code: kVK_F3, modifiers: optionKey, name: "F3")
        }
    }
}

struct ShortcutKey: Codable, Equatable {
    let code: Int
    let modifiers: Int
    let name: String

    private static let functions = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
    ]
    private static let flags: [(NSEvent.ModifierFlags, Int, String)] = [
        (.control, controlKey, "⌃"),
        (.option, optionKey, "⌥"), (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘"),
    ]
    private static let reserved =
        [
            kVK_ANSI_W, kVK_ANSI_Comma, kVK_ANSI_F, kVK_ANSI_P, kVK_ANSI_S, kVK_ANSI_C,
            kVK_ANSI_V, kVK_ANSI_Q, kVK_ANSI_A, kVK_ANSI_X, kVK_ANSI_H, kVK_ANSI_M, kVK_Delete, kVK_Tab,
        ]
        + [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]

    var label: String {
        Self.flags.filter { modifiers & $0.1 != 0 }.map(\.2).joined() + name
    }
    var valid: Bool {
        (0...127).contains(code) && code != kVK_Escape && !name.isEmpty && name.count <= 16
            && modifiers & ~(cmdKey | controlKey | optionKey | shiftKey) == 0
            && (Self.functions.contains(code) || modifiers & (cmdKey | controlKey | optionKey) != 0)
            && !(modifiers == cmdKey && Self.reserved.contains(code))
            && !(modifiers == (cmdKey | shiftKey) && code == kVK_ANSI_F)
    }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.code == rhs.code && lhs.modifiers == rhs.modifiers }

    static func from(_ event: NSEvent) -> Self? {
        let code = Int(event.keyCode)
        let mask = flags.reduce(0) { $0 | (event.modifierFlags.contains($1.0) ? $1.1 : 0) }
        let symbols = [
            kVK_Space: "空格", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫",
            kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
            kVK_ANSI_KeypadEnter: "⌅", kVK_ForwardDelete: "⌦", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_LeftArrow: "←",
            kVK_RightArrow: "→",
        ]
        let characters = event.charactersIgnoringModifiers?.uppercased() ?? ""
        let printable =
            !characters.isEmpty && characters.count <= 16
            && !characters.unicodeScalars.contains {
                CharacterSet.controlCharacters.contains($0) || (0xF700...0xF8FF).contains($0.value)
            }
        let name =
            functions.firstIndex(of: code).map { "F\($0 + 1)" } ?? symbols[code]
            ?? (printable ? characters : "键 \(code)")
        let result = Self(code: code, modifiers: mask, name: name)
        return result.valid ? result : nil
    }
}

final class GlobalShortcuts {
    private struct Registration {
        let token: UInt32
        let ref: EventHotKeyRef
    }
    private static let signature: UInt32 = 0x434C_5043
    private let defaults: UserDefaults
    private var bindings: [ShortcutAction: ShortcutKey] = [:]
    private var registrations: [ShortcutAction: Registration] = [:]
    private var retired: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?
    private var serial: UInt32 = 0
    private var onPress: ((ShortcutAction) -> Void)?
    private(set) var started = false

    init(defaults: UserDefaults) {
        self.defaults = defaults
        for action in ShortcutAction.allCases {
            if let data = defaults.data(forKey: preference(action)),
                let key = try? JSONDecoder().decode(ShortcutKey.self, from: data), key.valid
            {
                bindings[action] = key
            }
        }
    }
    deinit {
        for registration in registrations.values { UnregisterEventHotKey(registration.ref) }
        for ref in retired { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
    }
    private func preference(_ action: ShortcutAction) -> String { "shortcut.\(action.rawValue)" }
    func key(_ action: ShortcutAction) -> ShortcutKey { bindings[action] ?? action.standard }
    func active(_ action: ShortcutAction) -> Bool { registrations[action] != nil }

    func start(_ onPress: @escaping (ShortcutAction) -> Void) {
        guard !started else { return }
        started = true
        self.onPress = onPress
        let result = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, context in
                guard let context, let event else { return OSStatus(eventNotHandledErr) }
                let owner = Unmanaged<GlobalShortcuts>.fromOpaque(context).takeUnretainedValue()
                var id = EventHotKeyID()
                guard
                    GetEventParameter(
                        event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                        nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                    id.signature == GlobalShortcuts.signature,
                    let action = owner.registrations.first(where: { $0.value.token == id.id })?.key
                else { return OSStatus(eventNotHandledErr) }
                owner.onPress?(action)
                return noErr
            }, 1, [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))],
            Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard result == noErr else {
            handler = nil
            return
        }
        for action in ShortcutAction.allCases { registrations[action] = register(key(action)) }
    }

    private func register(_ key: ShortcutKey) -> Registration? {
        serial &+= 1
        var ref: EventHotKeyRef?
        let result = RegisterEventHotKey(
            UInt32(key.code), UInt32(key.modifiers),
            EventHotKeyID(signature: Self.signature, id: serial), GetApplicationEventTarget(),
            OptionBits(kEventHotKeyExclusive), &ref)
        guard result == noErr, let ref else { return nil }
        return Registration(token: serial, ref: ref)
    }

    func assign(_ key: ShortcutKey, to action: ShortcutAction) -> String? {
        guard key.valid else { return "此组合不能用作全局快捷键。" }
        if let other = ShortcutAction.allCases.first(where: { $0 != action && self.key($0) == key }) {
            return "\(key.label) 已用于「\(other.title)」。"
        }
        guard handler != nil else { return "全局快捷键服务当前不可用。" }
        if key == self.key(action), active(action) { return nil }
        retired.removeAll { UnregisterEventHotKey($0) == noErr }
        guard let registration = register(key) else { return "无法注册 \(key.label)，请换一个组合。" }
        if let old = registrations[action], UnregisterEventHotKey(old.ref) != noErr {
            if UnregisterEventHotKey(registration.ref) != noErr { retired.append(registration.ref) }
            return "无法替换原快捷键，请重试。"
        }
        registrations[action] = registration
        if key == action.standard {
            bindings.removeValue(forKey: action)
            defaults.removeObject(forKey: preference(action))
        } else {
            bindings[action] = key
            defaults.set(try? JSONEncoder().encode(key), forKey: preference(action))
        }
        return nil
    }
}
