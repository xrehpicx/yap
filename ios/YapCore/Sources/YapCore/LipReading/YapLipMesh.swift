import Foundation

/// Finds the opening of the mouth in a face mesh, to draw the lips over the preview.
///
/// ARKit does not say which of its 1,220 points are the lips. But its mesh is open at the
/// eyes and between the lips, and only there and at its rim does a triangle have an edge to
/// itself. Those edges join up into loops: the longest is the rim, and the lowest of the
/// others is the mouth.
public enum YapLipMesh {
    /// The points around the opening, in order. Empty for a mesh that has none.
    ///
    /// - Parameters:
    ///   - vertices: with `y` pointing to the forehead.
    ///   - triangles: three indices each.
    public static func mouthLoop(vertices: [YapLipPoint], triangles: [Int]) -> [Int] {
        struct Edge: Hashable {
            var a: Int
            var b: Int
        }
        var uses: [Edge: Int] = [:]
        for start in stride(from: 0, to: triangles.count - 2, by: 3) {
            let corners = triangles[start..<start + 3]
            guard corners.allSatisfy(vertices.indices.contains) else { return [] }
            for (a, b) in [(start, start + 1), (start + 1, start + 2), (start + 2, start)] {
                uses[Edge(a: min(triangles[a], triangles[b]), b: max(triangles[a], triangles[b])), default: 0] += 1
            }
        }
        var neighbours: [Int: [Int]] = [:]
        for (edge, count) in uses where count == 1 {
            neighbours[edge.a, default: []].append(edge.b)
            neighbours[edge.b, default: []].append(edge.a)
        }

        var loops: [[Int]] = []
        var visited = Set<Int>()
        for start in neighbours.keys.sorted() where !visited.contains(start) {
            var loop: [Int] = []
            var next: Int? = start
            while let point = next, visited.insert(point).inserted {
                loop.append(point)
                next = neighbours[point]?.sorted().first { !visited.contains($0) }
            }
            if loop.count >= 6 { loops.append(loop) }
        }
        func length(_ loop: [Int]) -> Double {
            loop.indices.reduce(0) { $0 + vertices[loop[$1]].distance(to: vertices[loop[($1 + 1) % loop.count]]) }
        }
        func height(_ loop: [Int]) -> Double { loop.reduce(0) { $0 + vertices[$1].y } / Double(loop.count) }
        guard loops.count > 1, let rim = loops.indices.max(by: { length(loops[$0]) < length(loops[$1]) }) else { return [] }
        loops.remove(at: rim)
        return loops.min { height($0) < height($1) } ?? []
    }
}
