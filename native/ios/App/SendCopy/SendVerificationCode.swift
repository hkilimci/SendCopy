import AppIntents
import Platform

struct SendVerificationCode: AppIntent {
    static let title: LocalizedStringResource = "Send Verification Code"
    static let description = IntentDescription("Find a verification code in a message and send only the code to the computers you selected in SendCopy.")
    static let openAppWhenRun = false

    @Parameter(title: "Message", description: "Choose the message content from the automation input.")
    var message: String

    static var parameterSummary: some ParameterSummary {
        Summary("Send verification code from \(\.$message)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await SendCopyApp.host.sendVerificationCode(in: message)
        return .result()
    }
}
