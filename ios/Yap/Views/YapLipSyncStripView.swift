import SwiftUI
import YapCore

/// Lip Sync Taps: letters under the lip-reading camera, to tap each word's first letter on while
/// mouthing it. Where they are on every keyboard, so that they are found without looking.
struct YapLipSyncStripView: View {
    @ObservedObject var service: YapLipReadingService

    private static let rows = ["qwertyuiop", "asdfghjkl", "zxcvbnm"].map(Array.init)
    private static let gap: CGFloat = 4
    private static let height: CGFloat = 38

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Text(service.taps.isEmpty ? "Tap each word’s first letter" : spaced)
                    .font(.yap(14, service.taps.isEmpty ? .regular : .semibold, relativeTo: .subheadline, limit: 1.25))
                    .foregroundStyle(service.taps.isEmpty ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel(service.taps.isEmpty ? "No letters tapped" : "Tapped \(spaced)")
                    .accessibilityIdentifier("lip_taps")
                Button { service.deleteTap() } label: {
                    Image(systemName: "delete.left")
                        .font(.system(size: 17, weight: .medium))
                        .frame(width: 44, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(service.taps.isEmpty)
                .opacity(service.taps.isEmpty ? 0.35 : 1)
                .accessibilityLabel("Delete Letter")
                .accessibilityIdentifier("lip_taps_delete")
            }
            GeometryReader { place in
                let width = (place.size.width - Self.gap * 9) / 10
                VStack(spacing: Self.gap) {
                    ForEach(Self.rows, id: \.self) { row in
                        HStack(spacing: Self.gap) {
                            ForEach(row, id: \.self) { letter in key(letter).frame(width: max(width, 0)) }
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            .frame(height: Self.height * 3 + Self.gap * 2)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("lip_taps_strip")
    }

    private var spaced: String { service.taps.initials.uppercased().map(String.init).joined(separator: " ") }

    private func key(_ letter: Character) -> some View {
        Button {
            YapHaptics.light()
            service.tap(letter)
        } label: {
            Text(letter.uppercased())
                .font(.system(size: 17, weight: .medium))
                .frame(maxWidth: .infinity)
                .frame(height: Self.height)
                .background(YapEditorialPalette.control, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("lip_tap_\(String(letter))")
    }
}

/// Glance Repair: the sentence in words large enough to be told apart by the eyes, no more than five
/// to a row.
struct YapGlanceSentenceCard: View {
    @ObservedObject var service: YapLipReadingService
    @ObservedObject var glance: YapGlanceTracker
    let sentence: YapGlanceSentence

    var body: some View {
        VStack(spacing: 8) {
            ForEach(YapGlanceLayout.rows(of: sentence.words.count), id: \.lowerBound) { row in
                HStack(spacing: 8) {
                    ForEach(row, id: \.self) { chip($0) }
                }
            }
            Button("Insert") { service.insertSentence() }
                .buttonStyle(YapMatteButtonStyle(height: 44))
                .accessibilityHint("Copies it and leaves it for the keyboard")
                .accessibilityIdentifier("lip_glance_insert")
        }
        .padding(12)
        .yapEditorialCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("lip_glance")
    }

    private func chip(_ index: Int) -> some View {
        let word = sentence.words[index], isMeant = glance.word == index
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Button {
            glance.touched(index)
            service.changeWord(index)
        } label: {
            Text(word.text)
                .font(.system(size: 19, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .underline(sentence.isDoubtful(index), pattern: .dot)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity)
                .frame(height: 64)
                .background(isMeant ? YapEditorialPalette.accent.opacity(0.28) : YapEditorialPalette.control, in: shape)
                .overlay { shape.strokeBorder(YapEditorialPalette.accent, lineWidth: isMeant ? 2 : 0) }
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { glance.place(index, at: $0) }
        .accessibilityLabel(word.text)
        .accessibilityValue(sentence.isDoubtful(index) ? "Not sure" : "")
        .accessibilityHint(word.canChange ? "Changes it to another word that looks the same" : "")
        .accessibilityIdentifier("lip_glance_word_\(index)")
    }
}

/// Under the thumb, over the letters: changes the word that is looked at.
struct YapGlanceChangeBar: View {
    @ObservedObject var service: YapLipReadingService
    @ObservedObject var glance: YapGlanceTracker
    let sentence: YapGlanceSentence

    private var word: YapGlanceSentence.Word? {
        glance.word.flatMap { sentence.words.indices.contains($0) ? sentence.words[$0] : nil }
    }

    private var title: String {
        guard let word else { return glance.isFollowing ? "Look at a word to change it" : "Tap a word to change it" }
        return word.canChange ? "Change “\(word.text)”" : "Nothing else looks like “\(word.text)”"
    }

    var body: some View {
        Button { service.changeWord() } label: {
            Text(title)
                .font(.yap(15, .semibold, relativeTo: .subheadline, limit: 1.25))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(YapEditorialPalette.control, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(word?.canChange == true ? 1 : 0.6)
        .disabled(word?.canChange != true)
        .accessibilityIdentifier("lip_glance_change")
    }
}
