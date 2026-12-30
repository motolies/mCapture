/// 녹화 화면에 보일 키 입력 문구
public enum RecordingKeyLabel {
    /// ⌘·⌃·⌥ 조합과 특수 키만 돌려주고, 입력 내용이 드러나는 일반 글자·숫자·기호는 nil
    public static func text(keyCode: UInt16, modifiers: KeyModifiers) -> String? {
        guard let chord = KeyChord(keyCode: keyCode, modifiers: modifiers) else { return nil }
        if !modifiers.isDisjoint(with: [.command, .control, .option]) { return chord.displayString }
        switch chord.key.group {
        case .control, .arrow, .function: return chord.displayString
        case .navigation: return chord.key.name == "forwarddelete" ? chord.displayString : nil
        case .character: return nil
        }
    }
}
