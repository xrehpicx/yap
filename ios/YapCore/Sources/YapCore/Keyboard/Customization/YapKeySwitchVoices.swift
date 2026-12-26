import Foundation

// What a key sounds like in each pack.
//
// A pack that is a tap is its own key: down is its Press and up its Release. The packs that swell,
// slide or flurry are not. Their loudest moment comes as late as 95 ms after they start, which
// says "listening" well and would make every key feel late. So those have a short stroke of the
// same material for the keys, at its loudest within a few milliseconds.

extension YapSoundPack {
    /// 44.1 kHz mono samples of one key going down or coming up.
    func keySamples(for stroke: YapKeyStroke) -> [Float] {
        let pack = SoundSynth.Pack.named(rawValue)
        return SoundSynth.ownKey(pack, isDown: stroke == .down) ?? samples(for: stroke == .down ? .press : .release)
    }
}

extension SoundSynth {
    /// The key of a pack that needs one apart from its cues. The levels make each as loud as
    /// Classic's Press going down and its Release coming up.
    static func ownKey(_ pack: Pack, isDown: Bool) -> [Float]? {
        switch pack {
        case .classic, .shutter, .walnut, .detent, .transport, .frostTap, .feltHalo, .ceramic, .brass, .ribbon,
             .typewriter, .marimba:
            return nil
        case .pencil:
            // A dot, and the lead lifting off.
            var buffer = Struck.silence(seconds: isDown ? 0.044 : 0.036)
            Pencil.addStroke(
                to: &buffer, at: 0, length: isDown ? 0.042 : 0.034, from: isDown ? 3_300 : 2_500,
                to: isDown ? 2_100 : 3_100, lean: 0.10, gain: 1, seed: isDown ? 0x9E_4C11_0011 : 0x9E_4C11_0012)
            return Struck.master(buffer, level: isDown ? 0.71 : 0.43, fade: 0.008)
        case .droplet:
            var buffer = Struck.silence(seconds: isDown ? 0.064 : 0.052)
            Droplet.addBubble(
                to: &buffer, at: 0, from: isDown ? 820 : 620, to: isDown ? 2_150 : 1_250, over: 0.030,
                decay: isDown ? 0.013 : 0.011, gain: 1, swell: 0.0010)
            return Struck.master(buffer, level: isDown ? 0.40 : 0.32, fade: 0.012)
        case .singingBowl:
            var buffer = Struck.silence(seconds: isDown ? 0.110 : 0.088)
            SingingBowl.addBowl(
                to: &buffer, at: 0, note: isDown ? 1_567.98 : 1_174.66, hum: isDown ? 392.00 : 293.66,
                swell: 0.0016, decay: isDown ? 0.042 : 0.032, gain: 1)
            return Struck.master(buffer, level: isDown ? 0.44 : 0.37, fade: 0.040)
        case .splitFlap:
            // The first card lands at once and two more settle behind it; one alone as the key comes up.
            return SplitFlap.render(
                isDown ? [0, 9, 20] : [0], gains: isDown ? [1, 0.80, 0.62] : [0.90], tone: isDown ? 1 : 0.74, seconds: 0.050,
                level: isDown ? 0.80 : 0.64, seed: isDown ? 0xF1A9_0011 : 0xF1A9_0012)
        case .pixel:
            return Pixel.render([(isDown ? 987.77 : 659.26, isDown ? 0.030 : 0.024)], width: 0.25, level: isDown ? 0.45 : 0.36)
        }
    }
}
