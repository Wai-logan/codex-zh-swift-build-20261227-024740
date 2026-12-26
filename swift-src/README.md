# Native Swift/AppKit macOS build

This version uses only macOS system frameworks and command-line tools:

- AppKit for the UI
- SF Symbols for icons
- `/usr/bin/openssl` for certificate creation and TLS proxy processes
- `security` for login-keychain trust
- `networksetup` for HTTP/HTTPS system proxy configuration
- `launchctl` and a user LaunchAgent for login startup

It does not bundle .NET, Avalonia, Skia, or a custom runtime.

## Local build on macOS

```bash
bash swift-src/build.sh
```

Outputs:

```text
dist/swift/Codex-ZH-Swift-arm64.app
dist/swift/Codex-ZH-Swift-x64.app
dist/swift/Codex-ZH-Swift-arm64.dmg
dist/swift/Codex-ZH-Swift-x64.dmg
```

## GitHub Actions

Run the `Build native macOS Swift app` workflow manually. It uses a GitHub-hosted
macOS runner to compile both targets, ad-hoc sign both apps, verify the Mach-O
architectures and signatures, and upload separate arm64 and Intel DMG artifacts.

The build is ad-hoc signed, not Developer ID signed or notarized.
