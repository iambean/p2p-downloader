import CryptoKit
import Foundation

public enum FrameDriveCompletionPage {
    public enum Outcome {
        case connected, cancelled, failed
    }

    public static let returnURL = "com.xinfan.mora://google-drive/return"

    public static func isReturnURL(_ url: URL) -> Bool { url.absoluteString == returnURL }

    private static let cleanAddress = "history.replaceState(null, '', '/oauth2complete');"
    private static let scriptHash = Data(SHA256.hash(data: Data(cleanAddress.utf8))).base64EncodedString()

    public static func response(for outcome: Outcome, localization: L10n) -> Data {
        let body = html(for: outcome, localization: localization)
        let policy = "default-src 'none'; style-src 'unsafe-inline'; script-src 'sha256-\(scriptHash)'; " +
                     "base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
        let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n" +
                     "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n" +
                     "X-Content-Type-Options: nosniff\r\nContent-Security-Policy: \(policy)\r\n" +
                     "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
        return Data((header + body).utf8)
    }

    private static func html(for outcome: Outcome, localization l: L10n) -> String {
        let title: String
        let message: String
        let state: String
        switch outcome {
        case .connected:
            title = l.text("Google Drive 已连接")
            message = l.text("回到 Mora，在「云盘」中浏览你的文件。")
            state = "connected"
        case .cancelled:
            title = l.text("Google Drive 授权已取消")
            message = l.text("你可以回到 Mora 的「账号」设置重新连接。")
            state = "cancelled"
        case .failed:
            title = l.text("未能连接 Google Drive")
            message = l.text("回到 Mora 的「账号」设置查看详情或重试。")
            state = "failed"
        }
        return """
        <!doctype html>
        <html lang="\(l.language.rawValue)">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <meta name="color-scheme" content="dark">
          <title>\(escaped(title)) · Mora</title>
          <script>\(cleanAddress)</script>
          <style>
            :root { color-scheme: dark; color: #f6eee5; background: #231f26; font: 16px/1.55 -apple-system, BlinkMacSystemFont, sans-serif; }
            * { box-sizing: border-box; }
            body { margin: 0; min-height: 100vh; min-height: 100dvh; padding: 36px 20px; display: grid; place-items: center;
                   background: radial-gradient(ellipse at 50% 15%, #442b36 0%, #231f26 65%); }
            main { width: min(100%, 460px); padding: clamp(28px, 7vw, 48px); border: 1px solid #4d3d47;
                   border-radius: 20px; background: #2c252d; box-shadow: 0 22px 64px #100c1266; text-align: center; }
            .brand { margin: 0 0 26px; color: #f6eee5; font: italic 44px/1 Georgia, serif; letter-spacing: -.05em; }
            .status { width: 50px; height: 50px; margin: 0 auto 18px; display: grid; place-items: center;
                      border: 1px solid #79505a; border-radius: 50%; color: #f0aa9c; background: #4a303b; }
            .status::before { content: ''; width: 18px; border-top: 2px solid currentColor; }
            .connected .status::before { width: 21px; height: 11px; border: 2px solid currentColor;
                                        border-width: 0 0 2px 2px; transform: translateY(-2px) rotate(-45deg); }
            .failed .status::before { content: '!'; width: auto; border: 0; font-size: 25px; font-weight: 650; }
            h1 { margin: 0; font-size: clamp(24px, 5vw, 30px); line-height: 1.24; text-wrap: balance; }
            .message { margin: 12px 0 26px; color: #c6b8c2; text-wrap: pretty; }
            a { display: inline-flex; align-items: center; justify-content: center; min-height: 44px; padding: 9px 22px;
                border-radius: 9px; background: #eb9d90; color: #291b23; font-weight: 650; text-decoration: none; }
            a:hover { background: #f5b0a4; }
            a:focus-visible { outline: 2px solid #f6eee5; outline-offset: 4px; }
            .close-hint { margin: 18px 0 0; color: #b7a8b2; font-size: 13px; }
          </style>
        </head>
        <body>
          <main class="\(state)">
            <p class="brand">Mora</p>
            <div class="status" aria-hidden="true"></div>
            <h1>\(escaped(title))</h1>
            <p class="message">\(escaped(message))</p>
            <a href="\(returnURL)">\(escaped(l.text("返回 Mora")))</a>
            <p class="close-hint">\(escaped(l.text("可以关闭此标签页。")))</p>
          </main>
        </body>
        </html>
        """
    }

    private static func escaped(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
