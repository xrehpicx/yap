import UIKit
import YapCore

/// Yap in the share sheet: what was shared, room for a note, and one button that saves it to
/// Ambient, or to Yap while Ambient Listening is off. Once it is saved the sheet goes by itself
/// (`YapShareSheetPresentationPolicy`).
///
/// UIKit alone, as iOS ends a share sheet that uses more than 120 MB.
final class YapShareViewController: UIViewController {
    private enum Phase {
        case staging, ready, saving, saved, failed
    }

    private let intake = YapShareIntake()
    private let isAmbientActive = YapSharedStore.shared.isAmbientActive()
    private let soundPack = YapSharedStore.shared.loadSettings().soundPack

    private var phase = Phase.staging
    private var staged: YapStagedShare?
    /// The button was pressed while a photo was still on its way from iCloud.
    private var savesOnceStaged = false
    private var policy = YapShareSheetPresentationPolicy()
    private var staging: Task<Void, Never>?
    private var dismissal: Task<Void, Never>?
    private var isClosed = false

    private let card = UIView()
    private let picture = UIImageView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let noteField = UITextField()
    private let cancelButton = UIButton(type: .system)
    private let saveButton = UIButton(type: .system)

    private static let accent = UIColor(red: 1, green: 0.42, blue: 0.173, alpha: 1)

    override func viewDidLoad() {
        super.viewDidLoad()
        layOut()
        show()
        let inputs = (extensionContext?.inputItems ?? []).compactMap { $0 as? NSExtensionItem }
        staging = Task { [weak self, intake, isAmbientActive] in
            let staged = await intake.stage(inputs, ambientWasRunning: isAmbientActive)
            guard !Task.isCancelled, let self else { return intake.discard(staged) }
            self.staged(staged)
        }
    }

    /// Swiped away. iOS may end this at any time from here on; files it leaves behind are deleted
    /// by Yap (`YapShareInboxStore.tidy`).
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard !isClosed, phase != .saving, phase != .saved else { return }
        cancel()
    }

    // MARK: - Saving

    private func staged(_ staged: YapStagedShare) {
        self.staged = staged
        phase = staged.items.isEmpty ? .failed : .ready
        if let url = staged.thumbnailURL, let image = UIImage(contentsOfFile: url.path) {
            picture.image = image
            picture.contentMode = .scaleAspectFill
        }
        show()
        if phase == .failed {
            apply(.saveFailed)
            announce()
        } else if savesOnceStaged {
            save()
        }
    }

    @objc private func saveTapped() {
        guard phase != .staging else {
            savesOnceStaged = true
            show()
            return
        }
        save()
    }

    private func save() {
        guard phase == .ready, let staged else { return }
        // Ends the note as well, which the sheet would otherwise stay open for.
        noteField.resignFirstResponder()
        phase = .saving
        show()
        let note = noteField.text ?? ""
        Task { [weak self, intake] in
            let left = await intake.save(staged, note: note)
            self?.ended(left: left)
        }
    }

    private func ended(left: [YapShareInboxItem]) {
        if left.isEmpty {
            phase = .saved
            show()
            apply(.saved)
        } else {
            // What was saved stays saved, and the button tries the rest again.
            staged?.items = left
            phase = .ready
            show()
            detailLabel.text = "Couldn’t save. Try again."
            apply(.saveFailed)
        }
        announce()
    }

    // MARK: - Closing

    private func apply(_ event: YapShareSheetPresentationPolicy.Event) {
        if let tick = policy.handle(event, at: Date(), soundPack: soundPack) { play(tick) }
        dismissal?.cancel()
        guard let date = policy.dismissAt else { return }
        // With VoiceOver on it would be gone before it has been read out.
        let wait = max(0, date.timeIntervalSinceNow) + (UIAccessibility.isVoiceOverRunning ? 1.6 : 0)
        dismissal = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.close()
        }
    }

    private func close() {
        guard !isClosed else { return }
        isClosed = true
        extensionContext?.completeRequest(returningItems: nil)
    }

    @objc private func cancel() {
        guard !isClosed, phase != .saving else { return }
        guard phase != .saved else { return close() }
        isClosed = true
        staging?.cancel()
        if let staged { intake.discard(staged) }
        extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
    }

    private func play(_ tick: YapShareHapticTick) {
        let style: UIImpactFeedbackGenerator.FeedbackStyle
        switch tick.weight {
        case .light: style = .light
        case .medium: style = .medium
        case .rigid: style = .rigid
        case .soft: style = .soft
        }
        UIImpactFeedbackGenerator(style: style).impactOccurred(intensity: CGFloat(tick.intensity))
    }

    private func announce() {
        UIAccessibility.post(notification: .announcement, argument: phase == .saved
            ? YapShareIntakePlan.savedTitle(isAmbientActive: isAmbientActive)
            : detailLabel.text)
    }

    // MARK: - What It Says

    private func show() {
        titleLabel.text = staged.map { YapShareIntakePlan.summary(of: $0.items) } ?? "Getting it ready…"
        detailLabel.text = detail
        noteField.isHidden = phase == .failed
        noteField.isEnabled = phase == .staging || phase == .ready
        cancelButton.isHidden = phase == .saving || phase == .saved
        cancelButton.configuration?.title = phase == .failed ? "Done" : "Cancel"

        var button = UIButton.Configuration.filled()
        button.baseBackgroundColor = Self.accent
        button.baseForegroundColor = .white
        button.cornerStyle = .capsule
        button.imagePadding = 8
        button.contentInsets = NSDirectionalEdgeInsets(top: 13, leading: 16, bottom: 13, trailing: 16)
        button.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFontMetrics(forTextStyle: .headline).scaledFont(for: .systemFont(ofSize: 17, weight: .semibold))
            return attributes
        }
        button.title = phase == .saved
            ? YapShareIntakePlan.savedTitle(isAmbientActive: isAmbientActive)
            : YapShareIntakePlan.title(isAmbientActive: isAmbientActive)
        if phase == .saved { button.image = UIImage(systemName: "checkmark") }
        button.showsActivityIndicator = phase == .saving || (phase == .staging && savesOnceStaged)
        saveButton.configuration = button
        saveButton.isHidden = phase == .failed
        saveButton.isUserInteractionEnabled = phase == .ready || (phase == .staging && !savesOnceStaged)
    }

    private var detail: String {
        guard phase != .failed else { return "Yap takes photos, web links, text and PDFs." }
        var lines: [String] = []
        if let staged, staged.tooLarge > 0 {
            let megabytes = 1_024 * 1_024
            lines.append(
                "\(staged.tooLarge == 1 ? "One file is" : "\(staged.tooLarge) files are") too large to keep. Photos can be "
                    + "\(YapShareIntakePlan.imageByteLimit / megabytes) MB, PDFs \(YapShareIntakePlan.pdfByteLimit / megabytes) MB."
            )
        }
        if let staged, staged.lost > 0 {
            lines.append(staged.lost == 1 ? "One item can’t be saved." : "\(staged.lost) items can’t be saved.")
        }
        if lines.isEmpty {
            // Asked again each time: the lock can go on while this is open.
            lines.append(YapSharedStore.shared.isPrivacyLockConfirmedOff()
                ? "Goes into your Ambient timeline"
                : "Stays hidden in Yap while Privacy Lock is on")
        }
        return lines.joined(separator: " ")
    }

    // MARK: - Layout

    private func layOut() {
        view.backgroundColor = .clear
        let backdrop = UIControl()
        backdrop.addTarget(self, action: #selector(backdropTapped), for: .touchUpInside)
        backdrop.isAccessibilityElement = false

        card.backgroundColor = .secondarySystemBackground
        card.layer.cornerRadius = 28
        card.layer.cornerCurve = .continuous
        card.accessibilityViewIsModal = true

        picture.image = UIImage(
            systemName: "square.and.arrow.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .medium)
        )
        picture.tintColor = Self.accent
        picture.contentMode = .center
        picture.backgroundColor = .tertiarySystemFill
        picture.layer.cornerRadius = 11
        picture.layer.cornerCurve = .continuous
        picture.clipsToBounds = true

        titleLabel.font = UIFontMetrics(forTextStyle: .headline).scaledFont(for: .systemFont(ofSize: 17, weight: .semibold))
        titleLabel.numberOfLines = 2
        titleLabel.accessibilityIdentifier = "share_title"
        detailLabel.font = .preferredFont(forTextStyle: .footnote)
        detailLabel.textColor = .secondaryLabel
        detailLabel.numberOfLines = 0
        detailLabel.accessibilityIdentifier = "share_detail"
        for label in [titleLabel, detailLabel] { label.adjustsFontForContentSizeCategory = true }

        noteField.placeholder = "Add a note"
        noteField.font = .preferredFont(forTextStyle: .body)
        noteField.adjustsFontForContentSizeCategory = true
        noteField.returnKeyType = .done
        noteField.backgroundColor = .tertiarySystemFill
        noteField.layer.cornerRadius = 12
        noteField.layer.cornerCurve = .continuous
        noteField.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 12, height: 1))
        noteField.leftViewMode = .always
        noteField.clearButtonMode = .whileEditing
        noteField.delegate = self
        noteField.accessibilityIdentifier = "share_note"

        cancelButton.configuration = .plain()
        cancelButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 8, bottom: 12, trailing: 4)
        cancelButton.tintColor = .secondaryLabel
        cancelButton.addTarget(self, action: #selector(cancel), for: .touchUpInside)
        cancelButton.accessibilityIdentifier = "share_cancel"
        cancelButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        cancelButton.setContentHuggingPriority(.required, for: .horizontal)
        saveButton.addTarget(self, action: #selector(saveTapped), for: .touchUpInside)
        saveButton.accessibilityIdentifier = "share_save"

        let words = UIStackView(arrangedSubviews: [titleLabel, detailLabel])
        words.axis = .vertical
        words.spacing = 2
        let header = UIStackView(arrangedSubviews: [picture, words, cancelButton])
        header.spacing = 12
        header.alignment = .center
        let content = UIStackView(arrangedSubviews: [header, noteField, saveButton])
        content.axis = .vertical
        content.spacing = 14

        for (child, parent) in [(backdrop, view!), (card, view!), (content, card)] {
            child.translatesAutoresizingMaskIntoConstraints = false
            parent.addSubview(child)
        }
        let fullWidth = card.widthAnchor.constraint(equalTo: view.widthAnchor, constant: -20)
        fullWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            backdrop.topAnchor.constraint(equalTo: view.topAnchor),
            backdrop.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            backdrop.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            card.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -10),
            fullWidth,
            card.widthAnchor.constraint(lessThanOrEqualToConstant: 520),
            card.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            content.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            content.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
            content.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            content.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            picture.widthAnchor.constraint(equalToConstant: 48),
            picture.heightAnchor.constraint(equalToConstant: 48),
            noteField.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
    }

    /// Puts the keyboard away. It takes Cancel to close it: a note is not lost to a stray tap.
    @objc private func backdropTapped() {
        if noteField.isFirstResponder {
            noteField.resignFirstResponder()
        } else if (noteField.text ?? "").isEmpty {
            cancel()
        }
    }
}

extension YapShareViewController: UITextFieldDelegate {
    func textFieldDidBeginEditing(_ textField: UITextField) {
        apply(.noteFocused)
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        apply(.noteEnded)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }
}
