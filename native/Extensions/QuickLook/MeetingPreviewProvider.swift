import Foundation
import QuickLookUI
import UniformTypeIdentifiers

/// Space on a meeting in the Yap Meetings folder shows its transcript.
///
/// It runs in a sandbox of its own and gets to read what is previewed and nothing else. What it
/// may show is decided in `MeetingPackage`, which the app has as well.
final class MeetingPreviewProvider: QLPreviewProvider, QLPreviewingController {
    func providePreview(for request: QLFilePreviewRequest) async throws -> QLPreviewReply {
        let page = Data(try MeetingPackage.preview(of: request.fileURL).utf8)
        let reply = QLPreviewReply(dataOfContentType: .html, contentSize: CGSize(width: 760, height: 900)) { reply in
            reply.stringEncoding = .utf8
            return page
        }
        reply.title = request.fileURL.deletingPathExtension().lastPathComponent
        return reply
    }
}
