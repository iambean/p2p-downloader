# Third-party components

The macOS application embeds Sparkle (https://sparkle-project.org/), copyright
the Sparkle Project and contributors. Its license is included as
`SPARKLE-LICENSE.txt` inside the application bundle. Sparkle provides signed
software-update delivery and installation.

Python 3, aMule, aria2, yt-dlp, FFmpeg and Deno are external runtime dependencies. They are not bundled
in the application or its release archives. Their respective licenses and
source code are available from their upstream projects:

- Python: https://www.python.org/psf/license/
- aMule: https://github.com/amule-org/amule
- aria2: https://github.com/aria2/aria2
- yt-dlp: https://github.com/yt-dlp/yt-dlp
- FFmpeg: https://ffmpeg.org/legal.html
- Deno: https://github.com/denoland/deno

The application icon is drawn by this project's AppKit build script.

Integrated local builds may also package Frame's optional QR library Segno (BSD-3-Clause). Its license is copied to the app resources when included. The Mora playback component uses AVFoundation and [SwiftVLC](https://github.com/harflabs/SwiftVLC) with [libVLC](https://www.videolan.org/legal.html).
