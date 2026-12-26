import UIKit
import YapCore

/// The deck, as far as its gestures go.
@MainActor
protocol YapDeckGestureHost: AnyObject {
    var snapshot: YapKeyLayoutSnapshot { get }
    var session: YapKeyboardTypingSession { get }
    /// The typing arbiter forgets a finger: it types nothing.
    func withdraw(_ touchID: UInt64, at time: TimeInterval)
    /// It is told of a finger it was not told of when it landed, and of its lift if it has.
    func replay(_ touchID: UInt64, at point: CGPoint, began: TimeInterval, ended: (point: CGPoint, time: TimeInterval)?)
    func show(_ key: YapKeyID?, pressedBy touchID: UInt64)
    func show(_ wheel: YapRadialWheel?)
}

/// The marks round the radial key while a finger is on it.
struct YapRadialWheel: Equatable {
    /// The keycap it opened from.
    var keyFrame: CGRect
    var key: YapRadialPunctuationKey
    var selection: YapRadialPunctuationKey.Selection
}

/// Looks at each finger before the typing arbiter does, for what the Studio put on the deck:
/// keys that act instead of typing, flicks on the big keys, taps of two fingers, and letters
/// reached from a held Space.
///
/// Which gesture a path is and what it does are `YapGestureResolver`'s, `YapSpaceLeaderChordEngine`'s
/// and `YapRadialPunctuationKey`'s to say. This keeps the fingers, and takes one from the
/// arbiter once it turns out to be a gesture. With nothing on the deck and nothing mapped it
/// passes every finger on after one test.
@MainActor
final class YapDeckGestures {
    enum Verdict {
        /// The arbiter's.
        case pass
        /// Not the arbiter's, now or from the start.
        case taken
    }

    private enum Role {
        /// The arbiter has it, and it may yet be a gesture.
        case typing(YapKeyRole)
        case action(YapKeySpec, YapKeyAction)
        case radial(YapKeySpec)
        /// Space was held and the finger is among the letters.
        case leading
        /// Space is the canvas: up and down change its gears, and are no flick or chord. The
        /// arbiter has it until it lifts.
        case canvas
        /// One of two that landed together, kept back until it is known what they are.
        case pair
        case spent
    }

    private struct Finger {
        var id: UInt64
        var role: Role
        var origin: CGPoint
        var point: CGPoint
        var began: TimeInterval
        var moved: CGFloat = 0
        var ended: (point: CGPoint, time: TimeInterval)?
        var selection: YapRadialPunctuationKey.Selection?
        /// Silent & Fast Typing had nothing to do for its flick: it is not asked again.
        var passes = false
    }

    private unowned let host: YapDeckGestureHost
    private var fingers: [Finger] = []
    private var leader = YapSpaceLeaderChordEngine()
    private var map = YapGestureMapConfig.default
    /// What each gesture is for in this field: the user's map, and Silent & Fast Typing where
    /// that leaves room.
    private var owners: [YapKeyboardGesture: YapGestureAction] = [:]
    private var radialKey = YapRadialPunctuationKey.default
    /// Nothing is mapped, bound or on the deck.
    private var isIdle = true
    private var pairTaps = YapTapCounter()
    private var spaceTaps = YapTapCounter()
    /// What Delete took out as it was pressed, for a flick that was never meant to delete it.
    private var takenByDelete: String?

    private var repeatDeadline: (id: UInt64, at: TimeInterval)?
    private var holdDeadline: (id: UInt64, at: TimeInterval)?
    private var pairDeadline: TimeInterval?
    private var singleTapDeadline: TimeInterval?

    private static let firstRepeat: TimeInterval = 0.42
    private static let nextRepeat: TimeInterval = 0.075

    init(host: YapDeckGestureHost) {
        self.host = host
    }

    /// The Studio's settings, or the deck, changed.
    func configure(_ customization: YapKeyboardCustomization, hasActionKeys: Bool) {
        map = customization.gestures
        radialKey = customization.layout.radialKey
        if leader.config != customization.spaceLeader { leader.config = customization.spaceLeader }
        owners = host.session.silent.gestureOwners(map: map)
        isIdle = owners.isEmpty && !leader.config.isEnabled && !hasActionKeys
        // Idle, it is not told that a finger lifts, and one that stayed would be in the way of the next.
        if isIdle, !fingers.isEmpty { cancelAll() }
    }

    var nextDeadline: TimeInterval? {
        guard !isIdle else { return nil }
        return [repeatDeadline?.at, holdDeadline?.at, pairDeadline, singleTapDeadline].compactMap { $0 }.min()
    }

    private func claims(_ gesture: YapKeyboardGesture) -> Bool { owners[gesture] != nil }

    private func index(of id: UInt64) -> Int? { fingers.firstIndex { $0.id == id } }

    // MARK: Down

    func began(_ id: UInt64, at point: CGPoint, time: TimeInterval) -> Verdict {
        guard !isIdle, let key = host.snapshot.hitKey(at: point) else { return .pass }
        // A third finger arriving while two rapid thumbs are held in `.pair` means fast typing,
        // not a two-finger gesture. Replay the first two in landing order before this finger
        // reaches the arbiter, and do not immediately re-trap the remaining finger with this one.
        let hadPair = fingers.contains { if case .pair = $0.role { return true } else { return false } }
        if hadPair {
            releasePair()
        }
        var finger = Finger(id: id, role: .typing(key.role), origin: point, point: point, began: time)
        if let action = key.action {
            finger.role = action == .radialPunctuation ? .radial(key) : .action(key, action)
            fingers.append(finger)
            press(key, action: action, by: id, at: time)
            return .taken
        }
        if !hadPair, isPair(with: finger, role: key.role) {
            host.withdraw(fingers[0].id, at: time)
            fingers[0].role = .pair
            finger.role = .pair
            fingers.append(finger)
            pairDeadline = min(fingers[0].began, time) + (mayActInMemory(.twoFingerHold) && isOnLetters(fingers[0]) && isOnLetters(finger)
                ? YapGestureResolver.holdDuration + 0.001 : YapGestureResolver.twoFingerTapDuration)
            return .taken
        }
        switch key.role {
        case .space:
            leader.began(at: point, time: time)
        case .delete:
            let maps = claims(.deleteUp) || claims(.deleteDown)
            takenByDelete = maps ? characterBeforeCursor() : nil
        case .return where claims(.returnHold):
            holdDeadline = (id, time + YapGestureResolver.holdDuration)
        default: break
        }
        fingers.append(finger)
        return .pass
    }

    private func characterBeforeCursor() -> String? {
        guard host.session.bridge.selectedText?.isEmpty != false else { return nil }
        return host.session.coordinator.typingContext.text.last.map(String.init)
    }

    private func press(_ key: YapKeySpec, action: YapKeyAction, by id: UInt64, at time: TimeInterval) {
        host.session.feedback.keyDown(.modifier, x: YapKeySwitchAudioEngine.panPosition(of: key, in: host.snapshot))
        host.show(key.id, pressedBy: id)
        if action == .radialPunctuation, let index = index(of: id) {
            fingers[index].selection = .center
            host.show(YapRadialWheel(keyFrame: key.visualFrame, key: radialKey, selection: .center))
        } else if YapKeyboardStudio.repeats(action) {
            // The cursor moves as the finger lands, as Delete deletes.
            host.session.studio.perform(action)
            repeatDeadline = (id, time + Self.firstRepeat)
        }
        if action == .emoji { voiceKeyDown[id] = (.emoji, time) }
        if action == .control { voiceKeyDown[id] = (.code, time) }
    }

    /// Fast in-memory check (zero XPC, zero disk I/O) for whether a claimed two-finger gesture
    /// could possibly fire right now. Used on `touchesBegan` so fast two-thumb typing is never
    /// intercepted when Undo/Redo isn't available or the field is restricted/locked.
    private func mayActInMemory(_ gesture: YapKeyboardGesture) -> Bool {
        guard let action = owners[gesture], action != .none else { return false }
        let session = host.session
        switch action {
        case .undo: return session.studio.canUndo
        case .redo: return session.studio.canRedo
        case .dismiss, .insertNewline: return true
        default:
            return !session.isPrivacyLocked && !session.coordinator.policy.isRestricted
        }
    }

    /// Two fingers on typing keys that came down as one, where a tap of two means something.
    private func isPair(with finger: Finger, role: YapKeyRole) -> Bool {
        let canTap = (mayActInMemory(.twoFingerTap) || mayActInMemory(.twoFingerDoubleTap))
        let canHold = mayActInMemory(.twoFingerHold)
        guard canTap || canHold, fingers.count == 1,
              finger.began - fingers[0].began <= YapGestureResolver.twoFingerWindow, fingers[0].moved <= 10,
              case .typing(let first) = fingers[0].role else { return false }
        // Held, it is only for letters: Space held is the cursor.
        return canTap ? Self.isTyping(first) && Self.isTyping(role) : first == .character && role == .character
    }

    /// Whether the finger came down on a letter. With Space in it a pair is never held for anything.
    private func isOnLetters(_ finger: Finger) -> Bool {
        host.snapshot.hitKey(at: finger.origin)?.role == .character
    }

    private static func isTyping(_ role: YapKeyRole) -> Bool { role == .character || role == .space }

    // MARK: Moved

    func moved(_ id: UInt64, to point: CGPoint, time: TimeInterval) -> Verdict {
        guard !isIdle, let index = index(of: id) else { return .pass }
        let origin = fingers[index].origin
        let dx = point.x - origin.x, dy = point.y - origin.y
        fingers[index].point = point
        fingers[index].moved = max(fingers[index].moved, (dx * dx + dy * dy).squareRoot())
        switch fingers[index].role {
        case .typing(let role):
            if role == .space, case .leading(let letter) = leader.moved(to: point, time: time, in: host.snapshot) {
                host.withdraw(id, at: time)
                fingers[index].role = .leading
                lead(to: letter, by: id)
                return .taken
            }
            if fingers[index].moved > 10, holdDeadline?.id == id { holdDeadline = nil }
            // Shorthand's flick is a quick one. Slower, the finger is on its way to a letter, or lost.
            if role == .space, map[.spaceUp] == .none, dy <= -YapGestureResolver.flickDistance,
               time - fingers[index].began >= YapSpaceLeaderChordEngine.holdDelay { fingers[index].passes = true }
            guard !fingers[index].passes, let gesture = YapGestureResolver.flick(from: role, dx: dx, dy: dy) else { return .pass }
            return perform(gesture, by: index, at: time) ? .taken : .pass
        case .action(let key, _):
            let isInside = key.hitFrame.insetBy(dx: -8, dy: -8).contains(host.snapshot.clampedToDeck(point))
            host.show(isInside ? key.id : nil, pressedBy: id)
            if !isInside, repeatDeadline?.id == id { repeatDeadline = nil }
        case .radial(let key):
            let next = radialKey.selection(dx: dx, dy: dy, current: fingers[index].selection)
            guard next != fingers[index].selection else { break }
            fingers[index].selection = next
            host.session.feedback.selectionChanged(now: time)
            host.show(YapRadialWheel(keyFrame: key.visualFrame, key: radialKey, selection: next))
        case .leading:
            if case .leading(let letter) = leader.moved(to: point, time: time, in: host.snapshot) { lead(to: letter, by: id) }
        case .pair:
            // A finger that travels is typing, or gliding, and not tapping.
            if fingers[index].moved > 10 { releasePair() }
        case .canvas: return .pass
        case .spent: break
        }
        return .taken
    }

    /// The finger has Space for the canvas now.
    func canvasLatched(_ id: UInt64) {
        guard !isIdle, let index = index(of: id), case .typing(.space) = fingers[index].role else { return }
        leader.canvasLatched()
        fingers[index].role = .canvas
    }

    private var ledLetter: String?

    /// Lights the letter the finger is over, if it stands for something.
    private func lead(to letter: String?, by id: UInt64) {
        guard letter != ledLetter else { return }
        ledLetter = letter
        host.show(letter.map(YapKeyID.character), pressedBy: id)
        if letter != nil { host.session.feedback.selectionChanged(now: YapKeyboardTypingSession.now()) }
    }

    // MARK: Up

    func ended(_ id: UInt64, at point: CGPoint, time: TimeInterval) -> Verdict {
        guard !isIdle, let place = index(of: id) else { return .pass }
        if fingers[place].point != point { _ = moved(id, to: point, time: time) }
        noteVoiceKey(id, at: time)
        // The pair may have been let go of just now, and its fingers with it.
        guard let index = index(of: id) else { return .pass }
        let finger = fingers[index]
        if repeatDeadline?.id == id { repeatDeadline = nil }
        if holdDeadline?.id == id { holdDeadline = nil }
        switch finger.role {
        case .typing(let role):
            fingers.remove(at: index)
            leader.cancelled()
            return role == .space && isSecondTap(finger, at: time) ? .taken : .pass
        case .action(let key, let action):
            fingers.remove(at: index)
            host.show(nil, pressedBy: id)
            let isInside = key.hitFrame.insetBy(dx: -8, dy: -8).contains(host.snapshot.clampedToDeck(point))
            if isInside, !YapKeyboardStudio.repeats(action) { host.session.studio.perform(action) }
        case .radial:
            fingers.remove(at: index)
            host.show(nil, pressedBy: id)
            host.show(nil as YapRadialWheel?)
            if let mark = finger.selection.flatMap(radialKey.mark) {
                host.session.character(mark, isShiftChord: false, now: time)
            }
        case .leading:
            fingers.remove(at: index)
            ledLetter = nil
            host.show(nil as YapKeyID?, pressedBy: id)
            if let binding = leader.ended() { host.session.studio.insert(binding) }
        case .canvas:
            fingers.remove(at: index)
            leader.cancelled()
            return .pass
        case .pair:
            fingers[index].ended = (point, time)
            let isTap = (claims(.twoFingerTap) || claims(.twoFingerDoubleTap))
                && time - finger.began <= YapGestureResolver.twoFingerTapDuration
            // One has lifted: they are not being held, and if it was no tap they are two letters.
            if isTap {
                // If the second finger does not lift within `twoFingerWindow`, it is staggered
                // rollover typing: shorten the deadline instead of waiting out a hold/tap timer.
                let liftWindow = time + YapGestureResolver.twoFingerWindow + 0.001
                pairDeadline = min(pairDeadline ?? liftWindow, liftWindow)
                finishPair(at: time)
            } else {
                releasePair()
            }
        case .spent:
            fingers.remove(at: index)
        }
        return .taken
    }

    func cancelled(_ id: UInt64) -> Verdict {
        voiceKeyDown[id] = nil
        guard !isIdle, let index = index(of: id) else { return .pass }
        let finger = fingers.remove(at: index)
        if repeatDeadline?.id == id { repeatDeadline = nil }
        if holdDeadline?.id == id { holdDeadline = nil }
        switch finger.role {
        case .typing, .canvas:
            leader.cancelled()
            return .pass
        case .radial: host.show(nil as YapRadialWheel?)
        case .leading:
            leader.cancelled()
            ledLetter = nil
        case .pair: releasePair()
        case .action, .spent: break
        }
        host.show(nil as YapKeyID?, pressedBy: id)
        return .taken
    }

    /// Everything is dropped: the keyboard is leaving, or the keys have moved.
    func cancelAll() {
        fingers.removeAll()
        leader.cancelled()
        ledLetter = nil
        repeatDeadline = nil
        holdDeadline = nil
        pairDeadline = nil
        singleTapDeadline = nil
        takenByDelete = nil
        voiceKeyDown.removeAll()
        host.show(nil as YapRadialWheel?)
    }

    // MARK: What It Was

    /// Does what is mapped to a gesture, where the field allows it. The finger types nothing
    /// then.
    private func perform(_ gesture: YapKeyboardGesture, by index: Int, at time: TimeInterval) -> Bool {
        let studio = host.session.studio
        guard let (action, answer) = resolve(gesture) else {
            fingers[index].passes = owners[gesture]?.silentFeature != nil
            return false
        }
        let id = fingers[index].id
        host.withdraw(id, at: time)
        fingers[index].role = .spent
        if gesture == .deleteUp || gesture == .deleteDown, let taken = takenByDelete { studio.insert(taken) }
        takenByDelete = nil
        host.session.feedback.gestureRecognized()
        carryOut(action, answer)
        return true
    }

    /// What a gesture does here and now. Silent & Fast Typing says so before the finger is taken
    /// from its key: with nothing to write out, Space is a space.
    private func resolve(_ gesture: YapKeyboardGesture) -> (YapGestureAction, YapSilentAnswer)? {
        let session = host.session
        guard claims(gesture), let action = YapGestureResolver.action(
            for: gesture, map: map, context: session.studio.gestureContext(), silent: session.silent.gate
        ) else { return nil }
        guard action.silentFeature != nil else { return (action, .pass) }
        let answer = session.silent.answer(to: action)
        return answer == .pass ? nil : (action, answer)
    }

    private func carryOut(_ action: YapGestureAction, _ answer: YapSilentAnswer) {
        if action.silentFeature != nil {
            host.session.silent.carryOut(action, answer)
        } else {
            host.session.studio.perform(action)
        }
    }

    /// A second quick tap of Space, where that means something. The space the first one typed
    /// goes again: it was half of a gesture.
    private func isSecondTap(_ finger: Finger, at time: TimeInterval) -> Bool {
        guard claims(.spaceDoubleTap), finger.moved <= 10, time - finger.began < YapGestureResolver.twoFingerTapDuration
        else { return false }
        guard spaceTaps.tapped(at: time) else { return false }
        guard let (action, answer) = resolve(.spaceDoubleTap) else { return false }
        host.withdraw(finger.id, at: time)
        if host.session.coordinator.typingContext.text.last == " " {
            host.session.backspaceDown(now: time)
            host.session.backspaceUp(now: time)
        }
        host.session.feedback.gestureRecognized()
        carryOut(action, answer)
        return true
    }

    private func finishPair(at time: TimeInterval) {
        let pair = fingers.filter { if case .pair = $0.role { return true } else { return false } }
        guard pair.count == 2, let firstEnd = pair[0].ended, let secondEnd = pair[1].ended else { return }
        // Staggered lifts are fast two-thumb rollover typing, not a simultaneous two-finger tap.
        guard abs(firstEnd.time - secondEnd.time) <= YapGestureResolver.twoFingerWindow,
              YapTapCounter.isTwoFingerTap(
                  began: pair[0].began, pair[1].began, ended: time, moved: max(pair[0].moved, pair[1].moved)
              ) else { return releasePair() }
        let isSecond = pairTaps.tapped(at: time)
        if isSecond {
            guard let resolved = resolve(.twoFingerDoubleTap) else {
                pairTaps = YapTapCounter()
                return releasePair()
            }
            fingers.removeAll { finger in pair.contains { $0.id == finger.id } }
            pairDeadline = nil
            singleTapDeadline = nil
            host.session.feedback.gestureRecognized()
            carryOut(resolved.0, resolved.1)
        } else if !claims(.twoFingerDoubleTap) {
            guard let resolved = resolve(.twoFingerTap) else {
                pairTaps = YapTapCounter()
                return releasePair()
            }
            fingers.removeAll { finger in pair.contains { $0.id == finger.id } }
            pairDeadline = nil
            pairTaps = YapTapCounter()
            host.session.feedback.gestureRecognized()
            carryOut(resolved.0, resolved.1)
        } else if resolve(.twoFingerTap) == nil && resolve(.twoFingerDoubleTap) == nil {
            pairTaps = YapTapCounter()
            return releasePair()
        } else {
            fingers.removeAll { finger in pair.contains { $0.id == finger.id } }
            pairDeadline = nil
            // It may be the first of two.
            singleTapDeadline = time + YapGestureResolver.doubleTapInterval + 0.01
        }
    }

    private func performTap(_ gesture: YapKeyboardGesture) {
        guard let (action, answer) = resolve(gesture) else { return }
        host.session.feedback.gestureRecognized()
        carryOut(action, answer)
    }

    /// Both fingers are still where they landed. Returns whether that was for something.
    private func performHold(at time: TimeInterval) -> Bool {
        let pair = fingers.indices.filter { if case .pair = fingers[$0].role { return true } else { return false } }
        guard pair.count == 2, pair.allSatisfy({ fingers[$0].ended == nil && isOnLetters(fingers[$0]) }),
              let gesture = YapGestureResolver.twoFingerHold(
                  began: fingers[pair[0]].began, fingers[pair[1]].began, now: time,
                  moved: max(fingers[pair[0]].moved, fingers[pair[1]].moved)
              ),
              let (action, answer) = resolve(gesture) else { return false }
        pairDeadline = nil
        for index in pair { fingers[index].role = .spent }
        host.session.feedback.gestureRecognized()
        carryOut(action, answer)
        return true
    }

    /// They were two quick letters after all: both are typed, in the order they landed.
    private func releasePair() {
        pairDeadline = nil
        for index in fingers.indices {
            guard case .pair = fingers[index].role else { continue }
            let finger = fingers[index]
            fingers[index].role = .typing(host.snapshot.hitKey(at: finger.origin)?.role ?? .character)
            host.replay(finger.id, at: finger.origin, began: finger.began, ended: finger.ended)
        }
        fingers.removeAll { $0.ended != nil }
    }

    // MARK: Time

    func tick(now: TimeInterval) {
        guard !isIdle else { return }
        if let due = repeatDeadline, due.at <= now {
            repeatDeadline = (due.id, now + Self.nextRepeat)
            if let index = index(of: due.id), case .action(_, let action) = fingers[index].role {
                host.session.studio.perform(action)
                host.session.feedback.selectionChanged(now: now)
            }
        }
        if let due = holdDeadline, due.at <= now {
            holdDeadline = nil
            if let index = index(of: due.id), case .typing(let role) = fingers[index].role,
               let gesture = YapGestureResolver.hold(on: role, for: now - fingers[index].began, moved: fingers[index].moved) {
                _ = perform(gesture, by: index, at: now)
            }
        }
        if let due = pairDeadline, due <= now, !performHold(at: now) { releasePair() }
        if let due = singleTapDeadline, due <= now {
            singleTapDeadline = nil
            if pairTaps.isSingle(at: now) { performTap(.twoFingerTap) }
        }
    }

    // MARK: Keys Held While Talking

    private var voiceKeyDown: [UInt64: (key: YapVoiceModifierKey, at: TimeInterval)] = [:]
    /// Held at least this long, a key was held to change what is said and not to be pressed.
    static let voiceKeyHold: TimeInterval = 0.25

    /// The key under a finger that landed while the microphone is live, if holding it changes
    /// what is said. `nil` for any other.
    static func voiceKey(for key: YapKeySpec) -> YapVoiceModifierKey? {
        switch key.role {
        case .shift: return .shift
        case .layerToggle(let target): return target == .symbols ? .code : .numbers
        default: return nil
        }
    }

    private func noteVoiceKey(_ id: UInt64, at time: TimeInterval) {
        guard let held = voiceKeyDown.removeValue(forKey: id), host.session.voicePhase.isListening,
              time - held.at >= Self.voiceKeyHold else { return }
        host.session.studio.voiceKeyHeld(held.key)
        // It was held for the voice: it does not open its drawer or arm Ctrl as well.
        if let index = index(of: id) {
            host.show(nil as YapKeyID?, pressedBy: id)
            fingers[index].role = .spent
        }
    }
}
