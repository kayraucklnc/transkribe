import SwiftUI
import TranskribeCore

/// Asks before audio is deleted for good. Shown in whichever window is in front.
private struct AudioDeletionDialog: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(\.controlActiveState) private var windowState
    @State private var ids: [Transcript.ID]?

    func body(content: Content) -> some View {
        content
            .onChange(of: model.audioToDelete) { _, asked in
                guard let asked, windowState == .key else { return }
                ids = asked
                model.audioToDelete = nil
            }
            .confirmationDialog(title, isPresented: Binding(get: { ids != nil }, set: { if !$0 { ids = nil } }), presenting: ids) { ids in
                Button("Delete Audio", role: .destructive) { model.deleteAudio(of: ids) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("The text, times, speakers and summaries stay. You won't be able to play it back or transcribe it again. This can't be undone.")
            }
    }

    private var title: String {
        guard let ids, ids.count != 1 else { return "Delete this conversation's audio?" }
        return "Delete the audio of \(ids.count) conversations?"
    }
}

extension View {
    func audioDeletionDialog() -> some View { modifier(AudioDeletionDialog()) }
}
