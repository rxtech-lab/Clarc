import os
import RxAuthSwift
import RxAuthSwiftUI
import SwiftUI

private let signInLogger = Logger(subsystem: "com.claudework", category: "MobileSignIn")

/// The app's first screen until the user signs in with their rxlab account.
/// Pairing with a Mac is only offered once a session exists.
struct MobileSignInView: View {
    @Environment(MobileCloudState.self) private var cloud

    var body: some View {
        let manager = cloud.auth.manager
        RxSignInView(
            manager: manager,
            appearance: RxSignInAppearance(
                title: "Welcome to Flowcy",
                subtitle: "Projects, automation, and your agent. Sign in with your RxLab account.",
                accentColor: .accentColor
            ),
            style: .native,
            onAuthSuccess: { [cloud] in
                signInLogger.info("rxauth sign-in succeeded")
                Task { await cloud.refresh() }
            },
            onAuthFailed: { error in
                signInLogger.error("rxauth sign-in failed")
            }
        )
        .accessibilityIdentifier("mobile-sign-in")
    }
}

/// Shown while the stored rxlab session is being restored at launch, so a
/// signed-in user never sees the sign-in screen flash by.
struct MobileRestoringSessionView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var startedAt = Date()

    private let indigo = Color(red: 0.31, green: 0.32, blue: 0.86)
    private let turquoise = Color(red: 0.12, green: 0.79, blue: 0.81)

    var body: some View {
        VStack(spacing: 24) {
            ZStack {
                Circle()
                    .strokeBorder(indigo.opacity(0.16), lineWidth: 1)

                TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion || scenePhase != .active)) { context in
                    let turns = context.date.timeIntervalSince(startedAt) / 3.6
                    Circle()
                        .trim(from: 0, to: 0.28)
                        .stroke(
                            AngularGradient(colors: [.clear, turquoise, indigo], center: .center,
                                            startAngle: .zero, endAngle: .degrees(101)),
                            style: StrokeStyle(lineWidth: 3, lineCap: .round)
                        )
                        .rotationEffect(.degrees(reduceMotion ? -110 : turns * 360 - 110))
                }

                Image(systemName: "key.fill")
                    .font(.system(size: 32, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 76, height: 76)
                    .background(
                        LinearGradient(colors: [turquoise, indigo], startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: .rect(cornerRadius: 23)
                    )
                    .overlay { RoundedRectangle(cornerRadius: 23).strokeBorder(.white.opacity(0.32)) }
                    .shadow(color: indigo.opacity(0.25), radius: 12, y: 6)
            }
            .frame(width: 124, height: 124)
            .accessibilityHidden(true)

            Text("Restoring session…")
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RadialGradient(colors: [indigo.opacity(0.14), turquoise.opacity(0.06), .clear],
                           center: .center, startRadius: 16, endRadius: 340)
                .background(Color(uiColor: .systemBackground))
                .ignoresSafeArea()
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("mobile-restoring-session")
    }
}
