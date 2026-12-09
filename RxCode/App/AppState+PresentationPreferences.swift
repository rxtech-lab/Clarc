import RxCodeCore

extension AppState {
    func increaseFontSize() {
        guard fontSizeAdjustment < ThemeStore.maxFontSizeAdjustment else { return }
        fontSizeAdjustment += 1
    }

    func decreaseFontSize() {
        guard fontSizeAdjustment > ThemeStore.minFontSizeAdjustment else { return }
        fontSizeAdjustment -= 1
    }

    func increaseMessageFontSize() {
        guard messageFontSizeAdjustment < ThemeStore.maxFontSizeAdjustment else { return }
        messageFontSizeAdjustment += 1
    }

    func decreaseMessageFontSize() {
        guard messageFontSizeAdjustment > ThemeStore.minFontSizeAdjustment else { return }
        messageFontSizeAdjustment -= 1
    }

    /// Shipped feature cards the user has not yet seen, in display order.
    var unseenWhatsNewFeatures: [WhatsNewFeature] {
        WhatsNewFeature.all.filter { !seenWhatsNewSlugs.contains($0.slug) }
    }

    func markWhatsNewSeen(_ slug: String) {
        markWhatsNewSeen([slug])
    }

    func markWhatsNewSeen<S: Sequence>(_ slugs: S) where S.Element == String {
        var changed = false
        for slug in slugs where seenWhatsNewSlugs.insert(slug).inserted {
            changed = true
        }
        guard changed else { return }
        workspaceDefaults.set(Array(seenWhatsNewSlugs), for: Self.seenWhatsNewKey)
    }

    /// Marks every shipped feature as seen. Used for brand-new installs so the
    /// "What's New" sheet never greets a first-time user.
    func markAllWhatsNewSeen() {
        markWhatsNewSeen(WhatsNewFeature.all.map(\.slug))
    }
}
