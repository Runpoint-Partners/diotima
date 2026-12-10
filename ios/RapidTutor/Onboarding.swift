import AuthenticationServices
import SwiftUI

/// First launch: what Diotima sends to OpenAI and ElevenLabs (Apple asks for explicit consent before
/// personal data goes to a third-party AI), then Sign in with Apple.
struct OnboardingView: View {
    @ObservedObject private var account = AccountState.shared
    @AppStorage("aiConsent") private var consented = false
    @State private var error: String?
    @State private var working = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 14) {
                    Image("Bust").resizable().scaledToFit().frame(width: 84, height: 84)
                        .shadow(color: Theme.gold.opacity(0.45), radius: 18)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Diotima").font(Theme.display(40)).foregroundStyle(Theme.parchment)
                        Text("Learn anything by answering questions.").font(.subheadline).foregroundStyle(Theme.muted)
                    }
                }
                .padding(.top, 40)

                VStack(alignment: .leading, spacing: 12) {
                    Text("Before you start").font(Theme.display(20)).foregroundStyle(Theme.parchment)
                    point("waveform", "Your voice and answers go to OpenAI, which produces Diotima's replies. Transcripts and progress stay on this iPhone.")
                    point("headphones", "Primer topics go to OpenAI to write the script and to ElevenLabs to record it.")
                    point("creditcard", "The first \(AccountState.channel == "testflight" ? "3 hours are" : "10 minutes are") free. After that, add credit (our cost plus 20%) or use your own OpenAI key.")
                    Link("Privacy policy", destination: URL(string: "https://diotima.runpoint.ai/privacy/")!)
                        .font(.footnote.weight(.semibold)).foregroundStyle(Theme.gold)
                }
                .padding(18)
                .card()

                Toggle(isOn: $consented) {
                    Text("I agree to my voice, answers and topics being sent to OpenAI and ElevenLabs as described.")
                        .font(.footnote).foregroundStyle(Theme.parchment)
                }
                .tint(Theme.gold)

                SignInWithAppleButton(.continue) { request in
                    request.requestedScopes = [.email]
                } onCompletion: { result in
                    Task { await finish(result) }
                }
                .signInWithAppleButtonStyle(.white)
                .frame(height: 50)
                .clipShape(Capsule())
                .disabled(!consented || working)
                .opacity(consented ? 1 : 0.45)

                if working { ProgressView().tint(Theme.gold).frame(maxWidth: .infinity) }
                if let error { Text(error).font(.footnote).foregroundStyle(Color(red: 1, green: 0.6, blue: 0.55)) }
            }
            .padding(20)
        }
        .background { MarbleBackground() }
    }

    private func point(_ icon: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).foregroundStyle(Theme.gold).frame(width: 22)
            Text(text).font(.subheadline).foregroundStyle(Theme.parchment.opacity(0.9))
        }
    }

    private func finish(_ result: Result<ASAuthorization, Error>) async {
        switch result {
        case .failure(let err):
            if (err as? ASAuthorizationError)?.code != .canceled { error = err.localizedDescription }
        case .success(let auth):
            guard let credential = auth.credential as? ASAuthorizationAppleIDCredential,
                  let data = credential.identityToken, let token = String(data: data, encoding: .utf8) else {
                error = "Apple didn't return a sign-in token. Try again."
                return
            }
            working = true
            do { try await account.signIn(identityToken: token, email: credential.email) } catch { self.error = error.localizedDescription }
            working = false
        }
    }
}
