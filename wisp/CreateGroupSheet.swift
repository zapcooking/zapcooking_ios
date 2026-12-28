import SwiftUI

struct CreateGroupSheet: View {
    @Bindable var viewModel: GroupListViewModel
    let onClose: () -> Void

    @State private var name: String = ""
    @State private var about: String = ""
    @State private var picture: String = ""
    @State private var relay: String = Nip29.defaultGroupRelay
    @State private var isPrivate = false
    @State private var isClosed = false
    @State private var isRestricted = false
    @State private var isHidden = false
    @State private var isSubmitting = false
    @State private var error: String?
    /// Set once the relay made the room but didn't save its name and privacy. The button then only sends those.
    @State private var created: GroupRoom?
    @State private var roomIds = NewRoomIds()

    var body: some View {
        NavigationStack {
            ScrollViewReader { form in
                Form {
                    // At the top, because the keyboard covers the end of the form.
                    if let error {
                        Section { Text(error).font(.caption).foregroundStyle(.red) }
                            .id("error")
                    }
                    Section("Group") {
                        TextField("Name", text: $name)
                        TextField("About", text: $about)
                        TextField("Picture URL", text: $picture)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                    }
                    Section("Relay") {
                        TextField("wss://pantry.zap.cooking", text: $relay)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            .disabled(created != nil)
                    }
                    Section("Privacy") {
                        Toggle("Private (members only read)", isOn: $isPrivate)
                        Toggle("Closed (no open joins)", isOn: $isClosed)
                        Toggle("Restricted (members only post)", isOn: $isRestricted)
                        Toggle("Hidden (not in discovery)", isOn: $isHidden)
                    }
                }
                .onChange(of: error) { _, new in if new != nil { form.scrollTo("error") } }
            }
            .navigationTitle("New room")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(created == nil ? "Cancel" : "Close") { onClose() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(created == nil ? "Create" : "Try again") { Task { await create() } }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || isSubmitting)
                }
            }
        }
    }

    private func create() async {
        isSubmitting = true
        error = nil
        defer { isSubmitting = false }
        if let created {
            show(settings: await viewModel.updateMetadataOnRelay(
                relayUrl: created.relayUrl, groupId: created.groupId, name: name,
                isPrivate: isPrivate, isClosed: isClosed, isRestricted: isRestricted, isHidden: isHidden))
            return
        }
        let res = await viewModel.createGroup(relayUrl: relay, groupId: roomIds.id(on: relay), name: name,
                                              isPrivate: isPrivate, isClosed: isClosed,
                                              isRestricted: isRestricted, isHidden: isHidden)
        switch res {
        case .success(let group):
            created = group.room
            show(settings: group.settingsError.map { .failure($0) } ?? .success(()))
        case .failure(let e): error = GroupRoomViewModel.describe(e, action: "Create")
        }
    }

    private func show(settings result: Result<Void, AdminError>) {
        switch result {
        case .success: onClose()
        case .failure(let e): error = GroupRoomViewModel.describeSettings(e)
        }
    }
}
