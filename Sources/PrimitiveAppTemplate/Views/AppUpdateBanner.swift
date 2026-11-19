import SwiftUI

/// The "update available / recommended" banner: shown at the top of the
/// window, on the login screen and inside the app alike, while
/// `AppUpdateModel.notice` is set. Dismiss hides it on this device until a
/// new reason appears; Update opens the policy's `updateUrl` when it has one.
///
/// To remove it, delete this file and its `.safeAreaInset` line in
/// `ContentView`. The model keeps following the policy without it.
struct AppUpdateBanner: View {
    @ObservedObject var model: AppUpdateModel
    @Environment(\.openURL) private var openURL

    var body: some View {
        if let notice = model.notice {
            HStack(spacing: 12) {
                Image(systemName: notice.kind == .recommended ? "exclamationmark.circle.fill" : "arrow.down.circle.fill")
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.tint)
                Text(notice.message)
                    .font(.subheadline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("primitive.appUpdate.banner.message")
                if let url = notice.updateURL {
                    Button("Update") { openURL(url) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .accessibilityIdentifier("primitive.appUpdate.banner.update")
                }
                Button("Dismiss") { model.dismiss() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("primitive.appUpdate.banner.dismiss")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
            .overlay(alignment: .bottom) { Divider() }
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}
