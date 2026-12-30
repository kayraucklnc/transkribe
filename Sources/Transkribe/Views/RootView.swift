import SwiftUI
import TranskribeCore

/// One window, two places: the library and a conversation. No sidebar.
struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(PermissionCenter.self) private var permissions
    @State private var isDropTargeted = false

    /// Setup is done but the microphone or call audio is missing, or the permissions page is still
    /// open from before a reopen: the app waits until the person presses Continue.
    private var needsPermissions: Bool {
        permissions.showsGate(completedOnboarding: model.settings.completedOnboarding)
    }

    /// Recording can't work: open the permissions page and keep it open until the person moves on.
    private var missingRequired: Bool {
        model.settings.completedOnboarding && !permissions.requiredGranted
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if let transcript = model.selectedTranscript {
                ConversationView(transcript: transcript)
                    .id(transcript.id)
                    .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity),
                                            removal: .move(edge: .trailing).combined(with: .opacity)))
            } else if let id = model.selectedPerson, let person = model.people.first(where: { $0.id == id }) {
                PersonView(person: person)
                    .id(person.id)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                LibraryView()
                    .transition(.opacity)
            }
            if model.isRecording, model.selection != model.liveRecordingID {
                RecordingCapsule()
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(Theme.spring, value: model.selection)
        .animation(Theme.spring, value: model.selectedPerson)
        .animation(Theme.spring, value: model.isRecording)
        .overlay {
            if !model.settings.completedOnboarding {
                OnboardingView()
                    .transition(.opacity.combined(with: .scale(scale: 1.02)))
            }
        }
        .animation(.easeInOut(duration: 0.5), value: model.settings.completedOnboarding)
        .overlay {
            if needsPermissions {
                PermissionsGate()
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.4), value: needsPermissions)
        .onChange(of: missingRequired, initial: true) { _, missing in
            if missing { permissions.beginReview() }
        }
        // Nothing to search or click in the toolbar until setup is done.
        .toolbar(model.settings.completedOnboarding && !needsPermissions ? .visible : .hidden, for: .windowToolbar)
        .overlay(alignment: .top) {
            if let toast = model.toast {
                Toast(message: toast)
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(Theme.spring, value: model.toast)
        .overlay {
            if isDropTargeted { DropOverlay() }
        }
        .animation(.easeOut(duration: 0.18), value: isDropTargeted)
        .onDrop(of: FileImport.acceptedTypes, isTargeted: $isDropTargeted) { providers in
            FileImport.handle(providers, model: model)
        }
        .onPasteCommand(of: FileImport.acceptedTypes) { providers in
            _ = FileImport.handle(providers, model: model)
        }
        .audioDeletionDialog()
        .alert(
            "Something went wrong",
            isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } }),
            presenting: model.alert
        ) { alert in
            if let url = alert.settingsURL {
                Button("Open System Settings") { NSWorkspace.shared.open(url) }
            }
            Button("OK", role: .cancel) {}
        } message: { alert in
            Text(alert.message)
        }
    }
}

private struct DropOverlay: View {
    @State private var pulse = false

    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.8), style: StrokeStyle(lineWidth: 2.5, dash: [9, 7]))
                .padding(16)
            VStack(spacing: 14) {
                Image(systemName: "waveform.badge.plus")
                    .font(.system(size: 56, weight: .light))
                    .symbolRenderingMode(.hierarchical)
                    .scaleEffect(pulse ? 1.07 : 1)
                    .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: pulse)
                Text("Drop to transcribe")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                Text("Any audio or video. Any language. Any length.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(Color.accentColor)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .transition(.opacity)
        .onAppear { pulse = true }
    }
}
