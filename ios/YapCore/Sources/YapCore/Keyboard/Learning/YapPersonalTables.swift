import Foundation

// The storage behind `YapPersonalKeyboardModel`: plain arrays of small numbers, so that ten
// thousand words and forty thousand word pairs and triples stay under a megabyte. Nothing
// here locks, reads a clock or touches the disk. The model does all three.

/// How a weight fades: it halves every `halfLifeDays`, so a word used daily last spring
/// gives way to the one used this week.
enum YapRecencyDecay {
    static let halfLifeDays: Float = 30
    /// No weight grows past this, however often something is typed.
    static let maximumWeight: Float = 1_000

    /// Days since 2001, which is what every table stamps its entries with.
    static func day(of date: Date) -> UInt16 {
        let days = date.timeIntervalSinceReferenceDate / 86_400
        guard days.isFinite else { return 0 }
        return UInt16(min(max(days, 0), Double(UInt16.max)))
    }

    @inline(__always)
    static func bounded(_ weight: Float) -> Float {
        min(max(weight, 0), maximumWeight)
    }

    /// `weight`, last touched on `day`, as it counts on `today`. A clock set back ages nothing.
    @inline(__always)
    static func decayed(_ weight: Float, from day: UInt16, to today: UInt16) -> Float {
        guard today > day else { return weight }
        return weight * exp2(-Float(today - day) / halfLifeDays)
    }
}

/// Weights filed by number, in order: the word pairs and the word triples.
///
/// Three arrays side by side and no dictionary. The followers of a word are one run of
/// neighbouring keys, found by binary search. At capacity the tenth that counts least goes.
struct YapWeightTable<Key: FixedWidthInteger & UnsignedInteger & Sendable>: Equatable, Sendable {
    private(set) var keys: [Key] = []
    private(set) var weights: [Float] = []
    private(set) var days: [UInt16] = []
    let capacity: Int

    /// More than any table of the model holds: a backstop, whatever is asked for.
    static var maximumCapacity: Int { 50_000 }

    init(capacity: Int) {
        self.capacity = min(max(capacity, 1), Self.maximumCapacity)
    }

    /// Rebuilds a table read from disk. `nil` unless it is one this type could have written.
    init?(capacity: Int, keys: [Key], weights: [Float], days: [UInt16]) {
        self.init(capacity: capacity)
        guard keys.count == weights.count, keys.count == days.count, keys.count <= self.capacity,
              weights.allSatisfy({ $0.isFinite && $0 >= 0 }),
              zip(keys, keys.dropFirst()).allSatisfy({ $0 < $1 })
        else { return nil }
        self.keys = keys
        self.weights = weights
        self.days = days
    }

    var count: Int { keys.count }

    var byteCount: Int {
        keys.capacity * MemoryLayout<Key>.stride
            + weights.capacity * MemoryLayout<Float>.stride
            + days.capacity * MemoryLayout<UInt16>.stride
    }

    /// Where `key` is, or where it would go.
    func lowerBound(_ key: Key) -> Int {
        var low = 0
        var high = keys.count
        while low < high {
            let middle = (low + high) / 2
            if keys[middle] < key { low = middle + 1 } else { high = middle }
        }
        return low
    }

    func weight(of key: Key, today: UInt16) -> Float {
        let place = lowerBound(key)
        guard place < keys.count, keys[place] == key else { return 0 }
        return weight(at: place, today: today)
    }

    @inline(__always)
    func weight(at place: Int, today: UInt16) -> Float {
        YapRecencyDecay.decayed(weights[place], from: days[place], to: today)
    }

    mutating func add(_ amount: Float, to key: Key, today: UInt16) {
        var place = lowerBound(key)
        if place < keys.count, keys[place] == key {
            weights[place] = YapRecencyDecay.bounded(weight(at: place, today: today) + amount)
            days[place] = max(days[place], today)
            return
        }
        guard amount > 0 else { return }
        if keys.count >= capacity {
            evict(max(capacity / 10, 1), today: today)
            place = lowerBound(key)
        }
        reserveForOneMore()
        keys.insert(key, at: place)
        weights.insert(amount, at: place)
        days.insert(today, at: place)
    }

    /// Doubles like any array, but never past the capacity: a full table wastes nothing.
    private mutating func reserveForOneMore() {
        guard keys.count == keys.capacity || weights.count == weights.capacity || days.count == days.capacity
        else { return }
        let wanted = min(max(keys.count * 2, 256), capacity)
        keys.reserveCapacity(wanted)
        weights.reserveCapacity(wanted)
        days.reserveCapacity(wanted)
    }

    /// Drops the `number` entries that count least today, the lowest keys first among equals.
    mutating func evict(_ number: Int, today: UInt16) {
        guard number > 0, !keys.isEmpty else { return }
        let current = keys.indices.map { weight(at: $0, today: today) }
        let dropped = YapEviction.lightest(number, of: current)
        filter { !dropped[$0] }
    }

    private mutating func filter(_ keeps: (Int) -> Bool) {
        var kept = 0
        for place in keys.indices where keeps(place) {
            keys[kept] = keys[place]
            weights[kept] = weights[place]
            days[kept] = days[place]
            kept += 1
        }
        keys.removeLast(keys.count - kept)
        weights.removeLast(weights.count - kept)
        days.removeLast(days.count - kept)
    }

    /// Renames every key, dropping those `rename` gives nothing for. The new names must
    /// keep the order of the old ones.
    mutating func remap(_ rename: (Key) -> Key?) {
        var kept = 0
        for place in keys.indices {
            guard let renamed = rename(keys[place]) else { continue }
            keys[kept] = renamed
            weights[kept] = weights[place]
            days[kept] = days[place]
            kept += 1
        }
        keys.removeLast(keys.count - kept)
        weights.removeLast(weights.count - kept)
        days.removeLast(days.count - kept)
    }
}

enum YapEviction {
    /// Marks the `number` smallest of `weights`, the earlier ones first among equals.
    static func lightest(_ number: Int, of weights: [Float]) -> [Bool] {
        var marked = [Bool](repeating: false, count: weights.count)
        guard number > 0, !weights.isEmpty else { return marked }
        let number = min(number, weights.count)
        let cutoff = weights.sorted()[number - 1]
        var left = number
        for (index, weight) in weights.enumerated() where weight < cutoff {
            marked[index] = true
            left -= 1
        }
        for (index, weight) in weights.enumerated() where weight == cutoff && left > 0 {
            marked[index] = true
            left -= 1
        }
        return marked
    }
}

/// The words the model knows, each with a number, how it is written and what it weighs.
///
/// The letters of every word sit one after another in one array of bytes, and a word is
/// found by hashing it into a table of numbers. A `String` is only made for a word that is
/// about to be shown.
struct YapPersonalVocabulary: Equatable, Sendable {
    /// The longest word that is kept, in bytes. Nothing longer is a word anyone types twice.
    static let maximumWordBytes = 32
    private static let emptySlot = UInt16.max

    private(set) var bytes: [UInt8] = []
    private(set) var starts: [UInt32] = []
    private(set) var lengths: [UInt8] = []
    private(set) var weights: [Float] = []
    private(set) var days: [UInt16] = []
    private var slots: [UInt16]
    let capacity: Int

    init(capacity: Int) {
        // A word's number has to fit in sixteen bits, with one left over for "no word".
        self.capacity = min(max(capacity, 4), 60_000)
        var size = 16
        while size * 5 < self.capacity * 8 { size *= 2 }
        slots = [UInt16](repeating: Self.emptySlot, count: size)
    }

    /// Rebuilds a vocabulary read from disk. `nil` unless every word in it is whole.
    init?(capacity: Int, bytes: [UInt8], lengths: [UInt8], weights: [Float], days: [UInt16]) {
        self.init(capacity: capacity)
        guard lengths.count == weights.count, lengths.count == days.count, lengths.count <= self.capacity,
              weights.allSatisfy({ $0.isFinite && $0 >= 0 })
        else { return nil }
        var starts: [UInt32] = []
        starts.reserveCapacity(lengths.count)
        var offset = 0
        for length in lengths {
            let end = offset + Int(length)
            guard length > 0, Int(length) <= Self.maximumWordBytes, end <= bytes.count,
                  String(validatingUTF8Bytes: bytes[offset..<end]) != nil
            else { return nil }
            starts.append(UInt32(offset))
            offset = end
        }
        guard offset == bytes.count else { return nil }
        self.bytes = bytes
        self.starts = starts
        self.lengths = lengths
        self.weights = weights
        self.days = days
        rebuildSlots()
    }

    var count: Int { lengths.count }

    var byteCount: Int {
        bytes.capacity + starts.capacity * 4 + lengths.capacity + weights.capacity * 4
            + days.capacity * 2 + slots.capacity * 2
    }

    /// The word as it is written.
    func word(_ id: Int) -> String {
        String(decoding: wordBytes(id), as: UTF8.self)
    }

    func weight(_ id: Int, today: UInt16) -> Float {
        YapRecencyDecay.decayed(weights[id], from: days[id], to: today)
    }

    private func wordBytes(_ id: Int) -> ArraySlice<UInt8> {
        let start = Int(starts[id])
        return bytes[start..<(start + Int(lengths[id]))]
    }

    /// The number of the word whose normalized form is `key`.
    func id(of key: String) -> Int? {
        let wanted = Array(key.utf8)
        guard !wanted.isEmpty, wanted.count <= Self.maximumWordBytes else { return nil }
        var slot = Self.hash(wanted) & (slots.count - 1)
        while slots[slot] != Self.emptySlot {
            let id = Int(slots[slot])
            if matches(id, wanted) { return id }
            slot = (slot + 1) & (slots.count - 1)
        }
        return nil
    }

    /// Adds `amount` to a word, taking it in if it is new. The caller makes room first.
    ///
    /// - Parameter keepsSpelling: What was typed says nothing about the word's own capitals:
    ///   it began a sentence. A word already known stays as it is written.
    /// - Returns: the word's number, or `nil` for one too long to keep or with no room left.
    @discardableResult
    mutating func add(
        _ amount: Float, to display: String, key: String, keepsSpelling: Bool, today: UInt16
    ) -> Int? {
        let written = Array(display.utf8)
        guard !written.isEmpty, written.count <= Self.maximumWordBytes else { return nil }
        if let id = id(of: key) {
            weights[id] = YapRecencyDecay.bounded(weight(id, today: today) + amount)
            days[id] = max(days[id], today)
            if !keepsSpelling, written.count == Int(lengths[id]) {
                bytes.replaceSubrange(Int(starts[id])..<(Int(starts[id]) + written.count), with: written)
            }
            return id
        }
        guard amount > 0, count < capacity else { return nil }
        if lengths.count == lengths.capacity || starts.count == starts.capacity {
            let wanted = min(max(count * 2, 256), capacity)
            starts.reserveCapacity(wanted)
            lengths.reserveCapacity(wanted)
            weights.reserveCapacity(wanted)
            days.reserveCapacity(wanted)
        }
        if bytes.count + written.count > bytes.capacity {
            bytes.reserveCapacity(min(max(bytes.count * 2, 2_048), capacity * Self.maximumWordBytes))
        }
        let id = count
        starts.append(UInt32(bytes.count))
        lengths.append(UInt8(written.count))
        weights.append(amount)
        days.append(today)
        bytes.append(contentsOf: written)
        place(id, hash: Self.hash(Array(key.utf8)))
        return id
    }

    /// Drops the `number` words that count least today.
    ///
    /// - Returns: each old number's new one, `nil` for a word that went. The order holds.
    mutating func evict(_ number: Int, today: UInt16) -> [UInt16?] {
        let dropped = YapEviction.lightest(number, of: (0..<count).map { weight($0, today: today) })
        var renamed = [UInt16?](repeating: nil, count: count)
        var kept = 0
        var end = 0
        for id in 0..<count where !dropped[id] {
            let start = Int(starts[id])
            for offset in 0..<Int(lengths[id]) { bytes[end + offset] = bytes[start + offset] }
            starts[kept] = UInt32(end)
            end += Int(lengths[id])
            lengths[kept] = lengths[id]
            weights[kept] = weights[id]
            days[kept] = days[id]
            renamed[id] = UInt16(kept)
            kept += 1
        }
        let gone = count - kept
        starts.removeLast(gone)
        lengths.removeLast(gone)
        weights.removeLast(gone)
        days.removeLast(gone)
        bytes.removeLast(bytes.count - end)
        rebuildSlots()
        return renamed
    }

    /// The numbers of the words that begin with `prefix` (normalized) and go on after it.
    func ids(withPrefix prefix: String) -> [Int] {
        let wanted = Array(prefix.utf8)
        guard let first = wanted.first else { return [] }
        guard wanted.allSatisfy({ $0 < 0x80 }) else {
            return (0..<count).filter {
                Int(lengths[$0]) > wanted.count && YapKeyboardEditDistance.normalized(word($0)).hasPrefix(prefix)
            }
        }
        // Every word is looked at, on each key press: raw memory, and the first letter alone
        // rules most of them out.
        let raised = first >= 97 && first <= 122 ? first - 32 : first
        var found: [Int] = []
        bytes.withUnsafeBufferPointer { bytes in
            starts.withUnsafeBufferPointer { starts in
                lengths.withUnsafeBufferPointer { lengths in
                    var id = 0
                    while id < starts.count {
                        let start = Int(starts[id])
                        if bytes[start] == first || bytes[start] == raised, Int(lengths[id]) > wanted.count {
                            var offset = 1
                            while offset < wanted.count, Self.lowered(bytes[start + offset]) == wanted[offset] {
                                offset += 1
                            }
                            if offset == wanted.count { found.append(id) }
                        }
                        id += 1
                    }
                }
            }
        }
        return found
    }

    // MARK: Hashing

    private static func hash(_ key: [UInt8]) -> Int {
        var value: UInt32 = 2_166_136_261
        for byte in key { value = (value ^ UInt32(byte)) &* 16_777_619 }
        return Int(value ^ (value >> 15))
    }

    @inline(__always)
    private static func lowered(_ byte: UInt8) -> UInt8 {
        byte >= 65 && byte <= 90 ? byte + 32 : byte
    }

    private func matches(_ id: Int, _ key: [UInt8]) -> Bool {
        let stored = wordBytes(id)
        var isASCII = true
        if stored.count == key.count {
            var same = true
            for (a, b) in zip(stored, key) {
                if a >= 0x80 { isASCII = false }
                if Self.lowered(a) != b { same = false }
            }
            if same { return true }
        } else {
            isASCII = stored.allSatisfy { $0 < 0x80 }
        }
        // Capitals outside ASCII only match once the whole word has been lowercased.
        return !isASCII && Array(YapKeyboardEditDistance.normalized(word(id)).utf8) == key
    }

    private mutating func place(_ id: Int, hash: Int) {
        var slot = hash & (slots.count - 1)
        while slots[slot] != Self.emptySlot { slot = (slot + 1) & (slots.count - 1) }
        slots[slot] = UInt16(id)
    }

    private mutating func rebuildSlots() {
        for slot in slots.indices { slots[slot] = Self.emptySlot }
        for id in 0..<count {
            place(id, hash: Self.hash(Array(YapKeyboardEditDistance.normalized(word(id)).utf8)))
        }
    }
}

/// A few hundred weights filed by text: swipe corrections, refused autocorrections, emoji.
struct YapWeightedStrings: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        var weight: Float
        var day: UInt16
    }

    /// Joins the two halves of a pair. No key on the keyboard types it.
    static let separator: Character = "\u{1F}"

    private(set) var entries: [String: Entry] = [:]
    let capacity: Int

    /// More than any table of the model holds: a backstop, whatever is asked for.
    static let maximumCapacity = 2_000

    init(capacity: Int) {
        self.capacity = min(max(capacity, 1), Self.maximumCapacity)
    }

    static func pair(_ first: String, _ second: String) -> String {
        first + String(separator) + second
    }

    static func halves(of key: String) -> (String, String)? {
        guard let middle = key.firstIndex(of: separator) else { return nil }
        return (String(key[..<middle]), String(key[key.index(after: middle)...]))
    }

    var count: Int { entries.count }

    /// An estimate: the dictionary's own storage, and what keys too long to sit in it take.
    var byteCount: Int {
        let stride = MemoryLayout<String>.stride + MemoryLayout<Entry>.stride + 1
        return entries.capacity * 4 / 3 * stride
            + entries.keys.reduce(0) { $0 + ($1.utf8.count > 15 ? $1.utf8.count + 48 : 0) }
    }

    func weight(of key: String, today: UInt16) -> Float {
        guard let entry = entries[key] else { return 0 }
        return YapRecencyDecay.decayed(entry.weight, from: entry.day, to: today)
    }

    /// Adds to a weight, or takes from it. One that falls to nothing is forgotten.
    @discardableResult
    mutating func add(_ amount: Float, to key: String, today: UInt16) -> Float {
        let next = min(weight(of: key, today: today) + amount, YapRecencyDecay.maximumWeight)
        guard next > 0.05 else {
            entries[key] = nil
            return 0
        }
        if entries[key] == nil, entries.count >= capacity { evict(today: today) }
        entries[key] = Entry(weight: next, day: max(entries[key]?.day ?? 0, today))
        return next
    }

    /// Adds one to a count that does not fade, and returns it.
    @discardableResult
    mutating func count(_ key: String, today: UInt16) -> Int {
        if entries[key] == nil, entries.count >= capacity { evict(today: today) }
        let next = min((entries[key]?.weight ?? 0) + 1, YapRecencyDecay.maximumWeight)
        entries[key] = Entry(weight: next, day: max(entries[key]?.day ?? 0, today))
        return Int(next)
    }

    mutating func remove(_ key: String) {
        entries[key] = nil
    }

    /// Takes in an entry read from disk.
    mutating func restore(_ key: String, _ entry: Entry) -> Bool {
        guard entries.count < capacity, !key.isEmpty, entry.weight.isFinite, entry.weight >= 0 else { return false }
        entries[key] = entry
        return true
    }

    private mutating func evict(today: UInt16) {
        let ranked = entries.keys.map { ($0, weight(of: $0, today: today)) }
            .sorted { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0 < $1.0 }
        for (key, _) in ranked.prefix(max(capacity / 10, 1)) { entries[key] = nil }
    }
}

// MARK: - Disk format

extension String {
    /// `nil` where `bytes` is not whole, valid UTF-8, rather than a string with the bad parts replaced.
    init?(validatingUTF8Bytes bytes: ArraySlice<UInt8>) {
        let text = String(decoding: bytes, as: UTF8.self)
        guard text.utf8.elementsEqual(bytes) else { return nil }
        self = text
    }
}

/// Writes the model's file: little-endian numbers, and lists with their length in front.
struct YapByteWriter {
    private(set) var data = Data()

    mutating func write<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    mutating func write(_ value: Float) {
        write(value.bitPattern)
    }

    mutating func write(_ value: UUID) {
        withUnsafeBytes(of: value.uuid) { data.append(contentsOf: $0) }
    }

    mutating func write(_ text: String) {
        let bytes = Array(text.utf8.prefix(Int(UInt16.max)))
        write(UInt16(bytes.count))
        data.append(contentsOf: bytes)
    }

    /// Every device this runs on is little-endian, so a list goes out as it sits in memory.
    mutating func write<T>(list: [T]) {
        write(UInt32(list.count))
        list.withUnsafeBytes { data.append(contentsOf: $0) }
    }
}

/// Reads it back. Every read is checked against what is left, so a cut-off or altered file
/// gives `nil` and never a trap.
struct YapByteReader {
    private let bytes: [UInt8]
    private var offset = 0

    init(_ data: Data) {
        bytes = [UInt8](data)
    }

    var isAtEnd: Bool { offset == bytes.count }

    private mutating func take(_ count: Int) -> ArraySlice<UInt8>? {
        guard count >= 0, count <= bytes.count - offset else { return nil }
        defer { offset += count }
        return bytes[offset..<(offset + count)]
    }

    mutating func read<T: FixedWidthInteger>(_ type: T.Type) -> T? {
        guard let slice = take(MemoryLayout<T>.size) else { return nil }
        return slice.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(as: T.self)) }
    }

    mutating func readFloat() -> Float? {
        read(UInt32.self).map(Float.init(bitPattern:))
    }

    mutating func readUUID() -> UUID? {
        guard let slice = take(MemoryLayout<uuid_t>.size) else { return nil }
        return slice.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    mutating func readString() -> String? {
        guard let count = read(UInt16.self), let slice = take(Int(count)) else { return nil }
        return String(validatingUTF8Bytes: slice)
    }

    /// - Parameter limit: The most elements the caller can hold.
    mutating func readList<T: Numeric>(of type: T.Type, limit: Int) -> [T]? {
        guard let count = read(UInt32.self), Int(count) <= limit,
              let slice = take(Int(count) * MemoryLayout<T>.stride)
        else { return nil }
        return slice.withUnsafeBytes { raw in
            (0..<Int(count)).map { raw.loadUnaligned(fromByteOffset: $0 * MemoryLayout<T>.stride, as: T.self) }
        }
    }
}
