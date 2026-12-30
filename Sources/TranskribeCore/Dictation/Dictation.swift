import Foundation

/// Whether the focused accessibility element accepts typed text.
public enum PasteTarget {
    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    public static func isEditable(role: String?, valueSettable: Bool, hasEditableAncestor: Bool) -> Bool {
        guard let role else { return false }
        return textRoles.contains(role) || hasEditableAncestor || (valueSettable && role != "AXButton" && role != "AXCheckBox"
            && role != "AXSlider" && role != "AXPopUpButton")
    }
}

/// Microphone loudness for the on-screen waveform.
public enum DictationLevel {
    /// RMS amplitude → 0...1 on a decibel scale (-50 dB is silence, -10 dB is loud speech).
    public static func normalized(rms: Float) -> Double {
        guard rms > 0 else { return 0 }
        let decibels = 20 * log10(Double(rms))
        return min(1, max(0, (decibels + 50) / 40))
    }

    /// Bar heights (0...1) for a symmetric waveform: newest level in the middle, older levels
    /// ripple outwards, tapering towards the edges.
    public static func bars(count: Int, history: [Double]) -> [Double] {
        guard count > 0 else { return [] }
        let center = Double(count - 1) / 2
        return (0..<count).map { index in
            let distance = abs(Double(index) - center)
            let age = Int(distance.rounded())
            let level = age < history.count ? history[history.count - 1 - age] : 0
            let taper = exp(-pow(distance / (Double(count) * 0.3), 2))
            return level * taper
        }
    }
}
