import Combine
import Foundation
import UniformTypeIdentifiers

struct FeedbackDraftAttachment: Identifiable {
    let id = UUID()
    let fileName: String
    let mimeType: String
    let data: Data
    var uploadedID: String?
    var uploadedAt: Date?
    var duration: TimeInterval?
    var levels: [Float] = []

    var isVoice: Bool { duration != nil }

    func uploaded(using client: APIClient) async throws -> Self {
        if uploadedID != nil, let uploadedAt, Date().timeIntervalSince(uploadedAt) < 50 * 60 { return self }
        let result = try await client.uploadAttachment(data: data, fileName: fileName, mimeType: mimeType)
        var file = self
        file.uploadedID = result.attachmentId
        file.uploadedAt = Date()
        return file
    }
}

/// A sheet owns its draft and request state; networking and storage are shared with macOS.
@MainActor
final class FeedbackModel: ObservableObject {
    @Published var name: String
    @Published var email: String
    @Published var category: FeedbackCategory
    @Published var voiceCategory: FeedbackCategory
    @Published var message = ""
    @Published var attachments: [FeedbackDraftAttachment] = []
    @Published var errorMessage: String?
    @Published private(set) var conversationError: String?
    @Published private(set) var isSubmitting = false
    @Published private(set) var didSubmit = false
    @Published private(set) var conversations: [ConversationSummary] = []
    @Published private(set) var isLoading = false
    @Published private(set) var hasMore = false
    private var page = 0

    let voiceEnabled: Bool
    var recording: FeedbackDraftAttachment? { attachments.first(where: \.isVoice) }
    var otherFiles: [FeedbackDraftAttachment] { attachments.filter { !$0.isVoice } }
    var remainingVoiceBytes: Int { min(5 * 1024 * 1024, 10 * 1024 * 1024 - otherFiles.reduce(0) { $0 + $1.data.count }) }

    func setRecording(_ file: FeedbackDraftAttachment?) {
        guard !isSubmitting else { return }
        guard let file else { attachments = otherFiles; return }
        guard voiceEnabled, file.isVoice, !file.data.isEmpty, otherFiles.count < 3,
              file.data.count <= remainingVoiceBytes else { errorMessage = L10n.attachTotalTooLarge; return }
        attachments = otherFiles + [file]
        errorMessage = nil
    }

    let client: APIClient?
    private let store: ConversationStore?
    private let context: StorePalFeedbackContext
    var contextNotice: String? { context.notice }

    init(context: StorePalFeedbackContext = .init()) {
        self.context = context
        let sdk = StorePalFeedback.shared
        voiceEnabled = sdk.config?.voiceFeedbackEnabled == true
        client = sdk.apiClient
        store = sdk.store
        name = sdk.store?.resolveName(configName: sdk.config?.userName) ?? ""
        email = sdk.store?.resolveEmail(configEmail: sdk.config?.userEmail) ?? ""
        category = StorePalFeedback.defaultCategory.flatMap(FeedbackCategory.init(rawValue:)) ?? .bug
        voiceCategory = StorePalFeedback.defaultCategory.flatMap(FeedbackCategory.init(rawValue:)) ?? .other
        addPreparedAttachments(context.attachments)
    }

    // The API requires a display name. Never store a derived name as user input.
    private var submissionName: String {
        let supplied = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard recording != nil, supplied.isEmpty || supplied.utf16.count > 200 else { return supplied }
        return String(email.trimmingCharacters(in: .whitespacesAndNewlines).prefix { $0 != "@" }.prefix(100))
    }

    var validEmail: Bool {
        let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
        return address.utf16.count <= 320 && address.range(of: #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#, options: .regularExpression) != nil
    }

    var canSubmit: Bool {
        !submissionName.isEmpty && submissionName.utf16.count <= 200 && validEmail
            && (recording != nil || message.trimmingCharacters(in: .whitespacesAndNewlines).count >= 10)
            && message.utf16.count <= 5000 && !isSubmitting
    }

    func addPreparedAttachments(_ files: [StorePalFeedbackAttachment]) {
        for file in files {
            guard attachments.count < 3 else { errorMessage = String(format: L10n.attachMaxFiles, 3); return }
            guard !file.data.isEmpty, file.data.count <= 5 * 1024 * 1024,
                  attachments.reduce(0, { $0 + $1.data.count }) + file.data.count <= 10 * 1024 * 1024 else {
                errorMessage = L10n.attachTotalTooLarge; return
            }
            guard !file.fileName.isEmpty,
                  !file.fileName.contains(where: { "/\\\r\n\"".contains($0) }),
                  ["image/png", "image/jpeg", "image/gif", "image/webp", "application/pdf", "text/plain"].contains(file.mimeType) else {
                errorMessage = L10n.string("form.attach.unsupported"); return
            }
            attachments.append(FeedbackDraftAttachment(fileName: file.fileName, mimeType: file.mimeType, data: file.data))
        }
    }

    func addAttachments(_ urls: [URL]) {
        errorMessage = nil
        for url in urls {
            guard attachments.count < 3 else {
                errorMessage = String(format: L10n.attachMaxFiles, 3)
                return
            }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
                guard let size = values.fileSize, size > 0, size <= 5 * 1024 * 1024 else {
                    errorMessage = String(format: L10n.attachTooLarge, url.lastPathComponent)
                    return
                }
                guard attachments.reduce(0, { $0 + $1.data.count }) + size <= 10 * 1024 * 1024 else {
                    errorMessage = L10n.attachTotalTooLarge
                    return
                }
                let mime = url.pathExtension.lowercased() == "log"
                    ? "text/plain" : values.contentType?.preferredMIMEType ?? "application/octet-stream"
                guard ["image/png", "image/jpeg", "image/gif", "image/webp", "application/pdf", "text/plain"].contains(mime) else {
                    errorMessage = L10n.string("form.attach.unsupported")
                    return
                }
                let data = try Data(contentsOf: url)
                guard !data.isEmpty, data.count <= 5 * 1024 * 1024,
                      attachments.reduce(0, { $0 + $1.data.count }) + data.count <= 10 * 1024 * 1024 else {
                    errorMessage = L10n.attachTotalTooLarge
                    return
                }
                attachments.append(FeedbackDraftAttachment(fileName: url.lastPathComponent, mimeType: mime, data: data))
            } catch {
                errorMessage = L10n.attachReadFailed
            }
        }
    }

    func submit() async {
        guard canSubmit else { return }
        guard let client else { errorMessage = L10n.string("sdk.not_configured"); return }
        let generation = store?.generation
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }
        do {
            // Retain successful uploads if a later upload or submission needs a retry.
            for index in attachments.indices {
                attachments[index] = try await attachments[index].uploaded(using: client)
            }
            let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
            let result = try await client.submitFeedback(
                category: (recording == nil ? category : voiceCategory).rawValue,
                message: text.isEmpty ? L10n.string("voice.label") : text,
                name: submissionName,
                email: email.trimmingCharacters(in: .whitespacesAndNewlines),
                metadata: context.mergedMetadata(device: DeviceMetadata.collect()),
                attachmentIds: attachments.compactMap(\.uploadedID)
            )
            guard generation == store?.generation, StorePalFeedback.shared.apiClient === client else { throw CancellationError() }
            if !name.isEmpty && name.utf16.count <= 200 { store?.savedName = name.trimmingCharacters(in: .whitespacesAndNewlines) }
            store?.savedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
            store?.saveToken(result.conversationToken)
            attachments.removeAll(where: \.isVoice)
            didSubmit = true
        } catch {
            errorMessage = Self.message(for: error)
        }
    }

    func resetDraft() {
        message = ""
        attachments = []
        errorMessage = nil
        didSubmit = false
        voiceCategory = StorePalFeedback.defaultCategory.flatMap(FeedbackCategory.init(rawValue:)) ?? .other
        addPreparedAttachments(context.attachments)
    }

    func loadConversations(reset: Bool = true) async {
        guard !isLoading else { return }
        guard let client, let store else { conversationError = L10n.string("sdk.not_configured"); return }
        isLoading = true
        conversationError = nil
        defer { isLoading = false }
        do {
            let nextPage = reset ? 1 : page + 1
            let result = try await store.loadInbox(client: client, page: nextPage)
            try Task.checkCancellation()
            conversations = reset ? result.conversations : conversations + result.conversations
            page = result.page
            hasMore = conversations.count < result.total
        } catch is CancellationError {
        } catch {
            conversationError = Self.message(for: error)
        }
    }

    func markConversationSeen(_ token: String) {
        conversations = conversations.map { item in
            guard item.conversationToken == token else { return item }
            return ConversationSummary(id: item.id, conversationToken: item.conversationToken, category: item.category,
                message: item.message, replyCount: item.replyCount, lastReplyAt: item.lastReplyAt,
                hasUnreadReply: false, createdAt: item.createdAt)
        }
    }

    static func message(for error: any Error) -> String {
        L10n.errorMessage(error)
    }
}
