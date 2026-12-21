import SwiftUI
import SignKit

@MainActor
struct CertificatesView: View {
    @EnvironmentObject var store: Store
    @State private var checking = false
    @State private var banner: String?
    @State private var isError = false
    @State private var removingProfile: StoredProfile?
    @State private var removingCertificate: StoredCertificate?

    var body: some View {
        List {
            if store.certificates.isEmpty {
                Section {
                    StartPanel(symbol: "seal", title: "Add a certificate",
                               detail: "Choose a .p12 certificate and its .mobileprovision profile. Signer pairs them automatically.",
                               actionTitle: "Import from Files", actionSymbol: "folder", action: chooseFiles)
                        .bareRow()
                }
            } else {
                certificates
                checkButton
            }
            if !store.profiles.isEmpty { profiles }
        }
        .signerList()
        .navigationTitle("Certificates")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button(action: chooseFiles) {
                    Label("Import certificate or profile", systemImage: "plus")
                }
                .disabled(checking)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { Notice(text: $banner, isError: isError) }
        .alert("Remove certificate?", isPresented: Binding(
            get: { removingCertificate != nil }, set: { if !$0 { removingCertificate = nil } }
        ), presenting: removingCertificate) { cert in
            Button("Remove", role: .destructive) { store.deleteCertificate(cert) }
            Button("Cancel", role: .cancel) {}
        } message: { cert in
            Text("Remove \(cert.title) and its saved password? The profile will stay in Signer.")
        }
        .alert("Remove profile?", isPresented: Binding(
            get: { removingProfile != nil }, set: { if !$0 { removingProfile = nil } }
        ), presenting: removingProfile) { profile in
            Button("Remove", role: .destructive) { store.deleteProfile(profile) }
            Button("Cancel", role: .cancel) {}
        } message: { profile in
            Text("Certificates paired with \(profile.name) may need another profile to sign apps.")
        }
    }

    private var certificates: some View {
        Section {
            ForEach(store.certificates) { cert in
                NavigationLink {
                    CertificateDetailView(certificate: cert)
                } label: {
                    CertificateRow(cert: cert, profile: store.profile(for: cert),
                                   isSelected: cert.id == store.selectedCertificate?.id)
                }
                .swipeActions(allowsFullSwipe: false) {
                    Button(role: .destructive) { removingCertificate = cert } label: {
                        Label("Remove", systemImage: "trash")
                    }
                }
            }
        } header: {
            Text("Signing certificates")
        } footer: {
            Text("Tap a certificate to view details or choose it for signing.")
        }
    }

    private var profiles: some View {
        Section("Provisioning profiles") {
            ForEach(store.profiles) { profile in
                ToolLabel(symbol: "doc.badge.gearshape", title: profile.name, detail: profile.summary,
                          color: (profile.daysLeft ?? 1) < 0 ? Ink.danger : Ink.accent)
                    .swipeActions(allowsFullSwipe: false) {
                        Button(role: .destructive) { removingProfile = profile } label: {
                            Label("Remove", systemImage: "trash")
                        }
                    }
            }
        }
    }

    private var checkButton: some View {
        Section {
            Button {
                Task { await checkAll() }
            } label: {
                if checking {
                    HStack { ProgressView(); Text("Checking with Apple…") }
                } else {
                    Label("Check with Apple", systemImage: "checkmark.shield")
                }
            }
            .disabled(checking)
        } footer: {
            Text("Ask Apple whether any certificate has been revoked, even if it hasn’t expired.")
        }
    }

    @MainActor
    private func chooseFiles() {
        DocumentPicker.present { urls in
            guard !urls.isEmpty else { return }
            banner = nil
            ImportCoordinator.shared.take(urls)
        }
    }

    @MainActor
    private func checkAll() async {
        guard !checking else { return }
        checking = true
        banner = nil
        var problems = [String]()
        // The list can change while waiting for Apple. Never keep an index across an await.
        for cert in store.certificates {
            guard store.certificates.contains(where: { $0.id == cert.id }) else { continue }
            do {
                let identity = try store.identity(for: cert)
                guard let leaf = identity.chain.first else {
                    problems.append("\(cert.title): No certificate found.")
                    continue
                }
                let answer = await OCSP.check(certificate: leaf, chain: identity.chain)
                guard let index = store.certificates.firstIndex(where: { $0.id == cert.id }) else { continue }
                switch answer.status {
                case .good: store.certificates[index].revocationState = .good
                case .revoked: store.certificates[index].revocationState = leaf.isExpired ? .expired : .revoked
                case .unknown: store.certificates[index].revocationState = .unknown
                case .unreachable: store.certificates[index].revocationState = .offline
                }
                store.certificates[index].lastChecked = answer.checkedAt
                store.certificates[index].lastCheckDetail = answer.detail
                if answer.status != .good {
                    let detail = answer.detail.isEmpty ? store.certificates[index].statusWord : answer.detail
                    problems.append("\(cert.title): \(detail)")
                }
            } catch {
                let detail = (error as? SignKitError)?.description ?? error.localizedDescription
                problems.append("\(cert.title): \(detail)")
            }
        }
        store.save()
        checking = false
        isError = !problems.isEmpty
        banner = problems.isEmpty ? "Certificate check complete" : problems.joined(separator: "\n\n")
    }
}

/// Keep the summary, list and detail screen consistent even if a previous good check is stale.
struct CertificateStatus: View {
    let cert: StoredCertificate
    @Environment(\.dynamicTypeSize) private var typeSize

    private var color: Color {
        if !cert.isUsable { return Ink.danger }
        if (cert.daysLeft ?? 99) < 7 { return Ink.warning }
        return cert.revocationState == .good ? Ink.good : .secondary
    }

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 6))
        layout {
            Text(cert.statusWord).fontWeight(.semibold).foregroundStyle(color)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(color.opacity(0.12), in: Capsule())
            if let expires = cert.expires {
                let date = expires.formatted(date: .abbreviated, time: .omitted)
                Text(cert.isExpired ? "Ended \(date)" : "Expires \(date)").foregroundStyle(.secondary)
            } else {
                Text("No end date").foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }
}

struct CertificateRow: View {
    let cert: StoredCertificate
    let profile: StoredProfile?
    let isSelected: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            SymbolTile(symbol: isSelected ? "checkmark.seal.fill" : "seal",
                       color: isSelected ? Ink.accent : .secondary, size: 42)
            VStack(alignment: .leading, spacing: 5) {
                if isSelected {
                    Text("Selected for signing").font(.caption.bold()).foregroundStyle(Ink.accent)
                }
                Text(cert.title).font(.body.weight(.medium))
                CertificateStatus(cert: cert)
                if let profile {
                    Text(profile.bundleIDPattern ?? profile.name)
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Label("No matching profile", systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(Ink.warning)
                }
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

@MainActor
struct CertificateDetailView: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    let certificate: StoredCertificate
    @State private var password = ""
    @State private var note: String?
    @State private var noteIsError = false
    @State private var confirmingRemoval = false

    var body: some View {
        // A check started from the previous screen may have completed since navigation.
        let cert = store.certificates.first { $0.id == certificate.id } ?? certificate
        List {
            Section {
                if store.selectedCertificate?.id == cert.id {
                    ToolLabel(symbol: "checkmark.seal.fill", title: "Selected for signing")
                } else {
                    Button {
                        store.selectedCertificateID = cert.id
                        store.save()
                        noteIsError = false
                        note = "Signing certificate selected"
                    } label: {
                        Label("Use for signing", systemImage: "checkmark.seal")
                    }
                    .buttonStyle(PrimaryActionStyle())
                    .bareRow()
                }
            }
            Section("Certificate") {
                LabeledContent("Name", value: cert.commonName)
                if let team = cert.teamID { LabeledContent("Team", value: team) }
                if let apple = cert.appleID { LabeledContent("Apple ID", value: apple) }
                CertificateStatus(cert: cert)
                if let checked = cert.lastChecked {
                    LabeledContent("Checked", value: checked.formatted(date: .abbreviated, time: .shortened))
                }
                if let detail = cert.lastCheckDetail, !detail.isEmpty {
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("Profile") {
                if let profile = store.profile(for: cert) {
                    LabeledContent("Name", value: profile.name)
                    if let pattern = profile.bundleIDPattern { LabeledContent("Apps allowed", value: pattern) }
                    LabeledContent("Devices", value: profile.deviceCount.map(String.init) ?? "Any")
                    if let e = profile.expires {
                        LabeledContent("Expires", value: e.formatted(date: .abbreviated, time: .omitted))
                    }
                } else {
                    Text("Import a matching .mobileprovision file using + in Certificates.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            passwordSection
            Section("SHA-256 fingerprint") {
                Text(cert.sha256).font(.footnote.monospaced()).textSelection(.enabled)
            }
            Section {
                Button("Remove certificate", role: .destructive) { confirmingRemoval = true }
                    .confirmationDialog("Remove certificate?", isPresented: $confirmingRemoval, titleVisibility: .visible) {
                        Button("Remove certificate", role: .destructive) {
                            store.deleteCertificate(cert)
                            dismiss()
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This also removes the saved password. The profile will stay in Signer.")
                    }
            }
        }
        .signerList()
        .scrollDismissesKeyboard(.immediately)
        .navigationTitle("Certificate").navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) { Notice(text: $note, isError: noteIsError) }
    }

    private var passwordSection: some View {
        Section {
            if SecretStore.get(for: certificate.id) != nil {
                Label("Saved on this device", systemImage: "checkmark.circle")
                    .foregroundStyle(Ink.good)
            } else {
                Label("Password not saved", systemImage: "key")
                    .foregroundStyle(Ink.warning)
            }
            SecureField("Certificate password", text: $password)
                .textContentType(.password)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
            Button(action: savePassword) {
                Label("Save password", systemImage: "checkmark")
            }
            .disabled(password.isEmpty)
        } header: {
            Text("Password")
        } footer: {
            Text("Signer checks the password before saving it. If you’ve reinstalled Signer, you may need to enter it again.")
        }
    }

    @MainActor
    private func savePassword() {
        do {
            try store.setPassword(password, for: certificate)
            password = ""
            noteIsError = false
            note = "Password saved"
        } catch {
            noteIsError = true
            note = (error as? SignKitError)?.description ?? error.localizedDescription
        }
    }
}
