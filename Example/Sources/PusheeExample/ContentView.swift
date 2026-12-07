#if os(iOS)
import Pushee
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var model: ExampleModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationView {
            Form {
                Section("Device") {
                    LabeledRow(label: "Permission", value: model.permission.rawValue)
                    LabeledRow(label: "Subscriber", value: model.subscriberId ?? "not registered yet")
                    Button("Ask for notification permission") {
                        Task { await model.requestPermission() }
                    }
                    .disabled(model.permission != .notDetermined)
                }

                Section("User") {
                    TextField("External id (your user id)", text: $model.externalId)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Log in") { Task { await model.login() } }
                    Button("Log out", role: .destructive) { Task { await model.logout() } }
                }

                Section("Tags") {
                    Button("plan = free") { Task { await model.setPlan("free") } }
                    Button("plan = pro") { Task { await model.setPlan("pro") } }
                }

                if let link = model.lastDeepLink {
                    Section("Last deep link") { Text(link).font(.footnote.monospaced()) }
                }

                Section("Log") {
                    ForEach(Array(model.log.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.footnote)
                    }
                }
            }
            .navigationTitle("Pushee example")
        }
        .task { await model.refresh() }
        .onChange(of: scenePhase) { phase in
            if phase == .active { Task { await model.refresh() } }
        }
    }
}

private struct LabeledRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack {
            Text(label)
            Spacer()
            Text(value).foregroundColor(.secondary).font(.footnote.monospaced()).lineLimit(1).truncationMode(.middle)
        }
    }
}
#endif
