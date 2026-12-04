import SwiftUI

@main
struct MaroApp: App {
    @StateObject private var vm = MaroViewModel()
    @StateObject private var updates = AppUpdates()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if vm.state.signedIn {
                    // Round 2 F and I: "Checking your accounts" while the other
                    // devices and the account are asked, the listen question only
                    // with no service at all, else the app.
                    switch vm.state.listenGate {
                    case "checking":
                        CheckingAccountsScreen(vm: vm)
                            .fullScreenCover(item: $vm.signIn) { ServiceSignInSheet(signIn: $0) }
                    case "pick":
                        ListenScreen(vm: vm)
                            .fullScreenCover(item: $vm.signIn) { ServiceSignInSheet(signIn: $0) }
                    default:
                        HomeScreen(vm: vm)
                            .fullScreenCover(item: $vm.signIn) { ServiceSignInSheet(signIn: $0) }
                    }
                } else {
                    LoginScreen(vm: vm)
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let release = updates.available {
                    Text(release.banner)
                        .font(Omp.font(12, bold: true))
                        .foregroundColor(Omp.foreground)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(Omp.row)
                        .overlay(alignment: .bottom) { Rectangle().fill(Omp.themeAccent).frame(height: 1) }
                }
            }
            .task { await updates.monitor() }
            // A jam link: jukebox://jam/<code> (and the share link, once universal links are set up).
            .onOpenURL { vm.openLink($0) }
            .preferredColorScheme(.dark)
            .tint(Omp.themeAccent)
            // Restore the local route and check for an update after suspension.
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    vm.appActive(true)
                    Task { await updates.checkIfDue() }
                } else if phase == .background { vm.appActive(false) }
            }
        }
    }
}

/**
 * "Checking your accounts" (round 2 I): Spotify, YouTube Music and SoundCloud,
 * each resolving to where it comes from - another device, the account, or not
 * connected. A service only an unreachable device has offers "I can't reach
 * my other devices" (sign in here).
 */
struct CheckingAccountsScreen: View {
    @ObservedObject var vm: MaroViewModel

    var body: some View {
        let state = vm.state
        ZStack {
            Color("SplashBackground").ignoresSafeArea()
            VStack(spacing: 14) {
                Image("LaunchNote").resizable().scaledToFit().frame(width: 64, height: 64)
                Text("Checking your accounts\u{2026}")
                    .font(Omp.font(17, bold: true)).foregroundColor(Omp.foreground)
                VStack(spacing: 0) {
                    // The one service order: YouTube, Spotify, SoundCloud.
                    row("ytm", "YouTube Music", state)
                    row("spotify", "Spotify", state)
                    row("soundcloud", "SoundCloud", state)
                }
                .frame(maxWidth: 380)
                if !state.unreachableServices.isEmpty {
                    MButton("I can't reach my other devices", kind: .primary, small: false, expand: true, height: 44) { vm.cantReachDevices() }
                        .frame(maxWidth: 380)
                    MButton("Continue", kind: .ghost, small: false, expand: true, height: 40) { vm.skipAccountCheck() }
                        .frame(maxWidth: 380)
                }
            }
            .padding(.horizontal, 24)
        }
    }

    private func row(_ key: String, _ label: String, _ state: UiState) -> some View {
        let source = state.accountSources[key] ?? ""
        let known = !source.isEmpty
        let on = key == "ytm" ? state.services.contains(ServiceSessions.ytm) : known && source != "Not connected"
        return HStack(spacing: 10) {
            BrandLogo(key: key, size: 16)
            OmpText(label, size: 13, color: Omp.foreground, bold: true)
            Spacer(minLength: 8)
            if !known {
                OmpSpinner(size: 12, color: Omp.t2)
            } else {
                OmpText(on ? source + " \u{2713}" : source, size: 11.5, color: on ? Omp.ok : Omp.t3, maxLines: 3)
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .overlay(alignment: .bottom) { Rectangle().fill(Omp.line).frame(height: 1) }
    }
}

/**
 * Sign in or create an account: the usual shape (logo, a Sign in / Create
 * account switch, labelled fields, one big button), in the panel's colours
 * and font, at phone sizes rather than the panel's desktop ones.
 */
struct LoginScreen: View {
    @ObservedObject var vm: MaroViewModel
    @State private var creating = false
    @State private var forgot = false // "Forgot password?": email only, sends a reset link
    @State private var notice: String?
    @State private var sending = false
    @State private var email = ""
    @State private var password = ""
    @State private var confirm = ""
    @State private var showPassword = false
    @State private var problem: String?

    var body: some View {
        let state = vm.state
        let error = problem ?? (forgot ? nil : state.error)
        ScrollView {
            VStack(spacing: 0) {
                Image("LaunchNote").resizable().scaledToFit().frame(width: 84, height: 84)
                Spacer().frame(height: 16)
                text("Jukebox", 22, Omp.foreground, bold: true)
                Spacer().frame(height: 6)
                text("Your music, on every device", 14, Omp.muted)
                Spacer().frame(height: 28)

                if forgot {
                    text("Forgot your password? Enter your email and we'll send you a link to choose a new one.", 14, Omp.foreground, align: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    modeSwitch
                }
                Spacer().frame(height: 22)

                field("Email", $email, secure: false, keyboard: .emailAddress, submitsForm: forgot)
                if !forgot {
                    Spacer().frame(height: 14)
                    field("Password", $password, secure: !showPassword, trailing: showPassword ? "Hide" : "Show",
                          onTrailing: { showPassword.toggle() }, submitsForm: !creating)
                    if creating {
                        Spacer().frame(height: 14)
                        field("Confirm password", $confirm, secure: !showPassword, submitsForm: true)
                    }
                    if !creating {
                        Spacer().frame(height: 10)
                        Button { setMode(creating: false, forgot: true) } label: {
                            text("Forgot password?", 13, Omp.muted).padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    Spacer().frame(height: 8)
                    text(creating ? "At least 8 characters." : "The same account as Hourglass. Your other devices use it too.",
                         12, Omp.muted, align: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if let notice {
                    Spacer().frame(height: 14)
                    text(notice, 13, Omp.themeAccent, align: .leading).frame(maxWidth: .infinity, alignment: .leading)
                }

                if let error {
                    Spacer().frame(height: 14)
                    text(error, 13, Omp.urgent, align: .leading).frame(maxWidth: .infinity, alignment: .leading)
                }

                Spacer().frame(height: 22)
                Button(action: submit) {
                    HStack(spacing: 10) {
                        if state.busy || sending { ProgressView().tint(.white) }
                        text(buttonTitle(state.busy), 16, .white, bold: true)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(Omp.themeAccent.opacity(state.busy || sending ? 0.45 : 1), in: Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(state.busy || sending)

                Spacer().frame(height: 18)
                HStack(spacing: 0) {
                    text(forgot ? "Remembered it? " : creating ? "Already have an account? " : "New here? ", 14, Omp.muted)
                    Button {
                        setMode(creating: !creating && !forgot, forgot: false)
                    } label: {
                        text(forgot || creating ? "Sign in" : "Create an account", 14, Omp.themeAccent, bold: true)
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: 440)
            .padding(.horizontal, 24)
            .padding(.vertical, 32)
            .frame(maxWidth: .infinity, minHeight: UIScreen.main.bounds.height * 0.85)
        }
        .onAppear { if email.isEmpty { email = vm.state.email } }
        .scrollDismissesKeyboard(.interactively)
        .background(Omp.background.ignoresSafeArea())
    }

    private func buttonTitle(_ busy: Bool) -> String {
        if forgot { return sending ? "Sending…" : "Send reset link" }
        return busy ? (creating ? "Creating account…" : "Signing in…") : (creating ? "Create account" : "Sign in")
    }

    private func setMode(creating: Bool, forgot: Bool) {
        self.creating = creating
        self.forgot = forgot
        problem = nil
        notice = nil
    }

    // Checked here first, so the common mistakes never make a round trip.
    private func submit() {
        if vm.state.busy || sending { return }
        let e = email.trimmingCharacters(in: .whitespaces)
        notice = nil
        if forgot {
            if e.range(of: #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#, options: .regularExpression) == nil {
                problem = "Enter a valid email address."
                return
            }
            problem = nil
            sending = true
            Task {
                let err = await vm.forgotPassword(e)
                problem = err
                if err == nil { notice = "If \(e) has an account, a reset link is on its way. Open it on any device; it works for one hour." }
                sending = false
            }
            return
        }
        if e.range(of: #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#, options: .regularExpression) == nil {
            problem = "Enter a valid email address."
        } else if password.count < 8 {
            problem = "The password needs at least 8 characters."
        } else if creating && confirm != password {
            problem = "The passwords do not match."
        } else {
            problem = nil
            if creating { vm.register(e, password) } else { vm.login(e, password) }
        }
    }

    private func text(_ s: String, _ size: CGFloat, _ color: Color, bold: Bool = false, align: TextAlignment = .center) -> some View {
        Text(s).font(Omp.font(size, bold: bold)).foregroundColor(color).multilineTextAlignment(align)
    }

    /** The two-way Sign in / Create account switch. */
    private var modeSwitch: some View {
        HStack(spacing: 0) {
            ForEach([(false, "Sign in"), (true, "Create account")], id: \.1) { value, label in
                let on = creating == value
                Button {
                    creating = value
                    problem = nil
                } label: {
                    text(label, 14, on ? Omp.foreground : Omp.muted, bold: on)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(on ? Omp.foreground.opacity(0.10) : Color.clear, in: Rectangle())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .frame(height: 44)
        .background(Omp.page, in: Rectangle())
        .overlay(Rectangle().strokeBorder(Omp.line, lineWidth: 1))
    }

    private func field(_ label: String, _ value: Binding<String>, secure: Bool, keyboard: UIKeyboardType = .default,
                       trailing: String? = nil, onTrailing: @escaping () -> Void = {}, submitsForm: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            text(label.uppercased(), 10, Omp.t2).padding(.leading, 2)
            HStack(spacing: 10) {
                Group {
                    if secure {
                        SecureField("", text: value)
                    } else {
                        TextField("", text: value).keyboardType(keyboard)
                    }
                }
                .font(Omp.font(16))
                .foregroundColor(Omp.foreground)
                .tint(Omp.themeAccent)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .submitLabel(submitsForm ? .go : .next)
                .onSubmit { if submitsForm { submit() } }
                .onChange(of: value.wrappedValue) { problem = nil }
                if let trailing {
                    Button(action: onTrailing) { text(trailing, 13, Omp.muted) }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 52)
            .background(Omp.page, in: Rectangle())
            .overlay(Rectangle().strokeBorder(Omp.edge, lineWidth: 1))
        }
    }
}

/** The launch screen's look (the logo on the splash colour), while the account is asked. */
struct SplashScreen: View {
    var body: some View {
        ZStack {
            Color("SplashBackground").ignoresSafeArea()
            Image("LaunchNote").resizable().scaledToFit().frame(width: 84, height: 84)
        }
    }
}

/**
 * "How do you want to listen?" (round 2 F): only when the Jukebox account has
 * no music service at all. A service signed in here goes onto the account and
 * the app opens; Continue as guest is remembered on the account. No "Sign in
 * to Jukebox" here: that is done already.
 */
struct ListenScreen: View {
    @ObservedObject var vm: MaroViewModel

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                Image("LaunchNote").resizable().scaledToFit().frame(width: 64, height: 64)
                    .padding(.top, 56)
                Text("How do you want to listen?")
                    .font(Omp.font(20, bold: true)).foregroundColor(Omp.foreground)
                    .multilineTextAlignment(.center)
                Text("Spotify and SoundCloud are shared through your Jukebox account. Sign in to YouTube Music on this iPhone.")
                    .font(Omp.font(13)).foregroundColor(Omp.muted)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 14)
                MButton("Sign in with Spotify", icon: .spotify, iconSize: 18, iconColor: Omp.spotify, small: false, expand: true, height: 46) {
                    vm.connectService("spotify")
                }
                MButton("Sign in with YouTube Music", icon: .ytm, iconSize: 18, iconColor: Omp.ytm, small: false, expand: true, height: 46) {
                    vm.connectService("ytm")
                }
                MButton("Sign in with SoundCloud", icon: .sc, iconSize: 18, iconColor: Omp.sc, small: false, expand: true, height: 46) {
                    vm.connectService("sc")
                }
                MButton("Continue as guest", kind: .ghost, small: false, expand: true, height: 46) {
                    vm.continueAsGuest()
                }
                .padding(.top, 6)
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: 440)
            .frame(maxWidth: .infinity)
        }
        .background(Omp.page.ignoresSafeArea())
    }
}
