import Foundation

public enum ContactSheet {
    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// A self-contained page of thumbnails; `thumbs` maps a frame's file name to its thumbnail path.
    public static func html(roll: String, holder: String, manifest: HolderManifest, thumbs: [String: String]) -> String {
        let cells = manifest.frames.map { f -> String in
            let clip = f.clippedLowPct + f.clippedHighPct
            let note = (f.partial ? "неповний кадр · " : "") + String(format: "обрізано %.3f%%", clip)
            return """
            <figure>
              <a href="\(escape(f.file))"><img src="\(escape(thumbs[f.file] ?? ""))" alt="кадр \(f.number)" loading="lazy"></a>
              <figcaption><b>\(f.number)</b> \(escape(f.file))<br><span>\(note)</span></figcaption>
            </figure>
            """
        }.joined(separator: "\n")
        return """
        <!DOCTYPE html>
        <html lang="uk">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escape(roll)) — \(escape(holder))</title>
        <style>
          body { margin: 0; padding: 24px; background: #1b1b1b; color: #ddd; font: 13px/1.4 -apple-system, sans-serif; }
          h1 { font-size: 16px; font-weight: 600; margin: 0 0 4px; }
          p { margin: 0 0 20px; color: #999; }
          main { display: grid; grid-template-columns: repeat(auto-fill, minmax(280px, 1fr)); gap: 16px; }
          figure { margin: 0; }
          img { display: block; width: 100%; height: auto; background: #000; }
          figcaption { padding-top: 6px; }
          figcaption span { color: #888; }
          a { color: inherit; }
        </style>
        </head>
        <body>
        <h1>\(escape(roll))</h1>
        <p>\(escape(holder)) · \(manifest.frames.count) кадрів · \(Int(manifest.ppi)) ppi · різкість: \(escape(manifest.sharpen)) · тон: \(escape(manifest.tone ?? "flat"))</p>
        <main>
        \(cells)
        </main>
        </body>
        </html>
        """
    }
}
