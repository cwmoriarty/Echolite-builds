# Echolite-builds

> **Unofficial repository:** This project is an **unofficial, independent** build distribution maintained by `@cwmoriarty`. It is not affiliated with or endorsed by [`@WilliamSchack`](https://github.com/WilliamSchack) or the upstream [WilliamSchack/Echolite](https://github.com/WilliamSchack/Echolite) project.

Upstream Echolite macOS releases are distributed unsigned, which causes macOS Gatekeeper to block them by default. This repository downloads the official macOS DMGs from [WilliamSchack/Echolite](https://github.com/WilliamSchack/Echolite), signs them inside-out with an Apple Developer ID Application certificate, notarizes and staples them with Apple, verifies that zero non-signature edits were made inside `Echolite.app`, and publishes them with GitHub build provenance attestations.

If upstream begins signing and notarizing its own macOS releases, this workflow detects the stapled ticket and stops re-signing automatically.

## Downloads

Download the latest signed macOS release from the [**Releases**](https://github.com/cwmoriarty/Echolite-builds/releases) page:

- **Apple Silicon (`arm64`)**: `Echolite-<version>-macos-arm64.dmg`
- **Intel (`x86_64`)**: `Echolite-<version>-macos-x86_64.dmg`
- **Upstream Source (GPL-3.0)**: `Echolite-<version>-source.tar.gz`
- **Checksums**: `SHA256SUMS.txt`

## Verification

You do not need to trust these builds blindly. You can verify both the GitHub Actions build provenance and bit-for-bit bundle equivalence against the upstream DMG.

### 1. Verify GitHub Build Provenance

Confirm that the downloaded DMG was built and attested by this repository's GitHub Actions workflow:

```bash
gh attestation verify Echolite-<version>-macos-arm64.dmg --repo cwmoriarty/Echolite-builds
```

### 2. Verify Bundle Equivalence Against Upstream

Download the matching upstream DMG (`Echolite-MacOS-arm64.dmg` or `Echolite-MacOS-x86_64.dmg`) from [WilliamSchack/Echolite Releases](https://github.com/WilliamSchack/Echolite/releases) and run `scripts/verify-upstream.sh` on macOS:

```bash
git clone https://github.com/cwmoriarty/Echolite-builds.git
cd Echolite-builds
./scripts/verify-upstream.sh /path/to/Echolite-MacOS-arm64.dmg /path/to/Echolite-<version>-macos-arm64.dmg
```

`scripts/verify-upstream.sh` mounts both DMGs read-only and verifies that every file, directory, symlink, plist, QML file, icon, and Mach-O binary inside `Echolite.app` matches upstream after stripping only Apple code signatures (`_CodeSignature`, `CodeResources`, `LC_CODE_SIGNATURE`, and normalized `__LINKEDIT` file sizes). The release workflow runs this check as a hard gate before publishing any release.

You can also check Apple notarization and SHA-256 digests directly:

```bash
spctl --assess --type open --context context:primary-signature --verbose Echolite-<version>-macos-arm64.dmg
shasum -a 256 -c SHA256SUMS.txt
```

## License & Source Compliance

Echolite is licensed under the **GNU General Public License v3.0** (see [`COPYING`](COPYING)).

- **Application source code**: Every release in this repository includes `Echolite-<version>-source.tar.gz`, fetched from the exact commit SHA tagged in [WilliamSchack/Echolite](https://github.com/WilliamSchack/Echolite). No source or binary modifications are made.
- **Qt 6.9.3 frameworks (LGPLv3 / GPLv3)**: Upstream macOS builds link dynamically against unmodified Qt 6.9.3 modules (`qtbase`, `qtdeclarative`, `qtwebchannel`, `qtpositioning`, `qtserialport`, and `qtwebengine`, including Chromium third-party components) installed via [`jurplel/install-qt-action`](https://github.com/jurplel/install-qt-action) from official Qt 6.9.3 releases. Official Qt 6.9.3 source archives are available at <https://download.qt.io/archive/qt/6.9/6.9.3/single/>.
- **Written source offer & relinking**: In accordance with GPLv3 Section 6 and LGPLv3 Section 4, complete corresponding source code for any binary release published here will also be provided on request via this repository's issue tracker for at least three years after publication. Because Qt frameworks in `Echolite.app/Contents/Frameworks` are dynamically linked, users may inspect or replace them and re-sign locally with `codesign --force --deep --sign - Echolite.app`.

## Maintainer Reference

`.github/workflows/release.yml` runs in two stages:

1. `check` (`ubuntu-latest`) runs daily via cron or manually via `workflow_dispatch` and invokes `scripts/check-upstream.sh` to detect new upstream releases with both `arm64` and `x86_64` macOS DMGs.
2. `sign-and-release` (`macos-15`) runs inside the protected **`apple-signing`** GitHub Environment (gated by required reviewer approval) to re-sign (`scripts/resign-dmg.sh`), verify (`scripts/verify-upstream.sh`), attest (`actions/attest-build-provenance`), and publish the GitHub Release.

Configure the following 5 secrets in the **`apple-signing`** GitHub Environment:

| Secret | Description |
| :--- | :--- |
| `DEVELOPER_ID_CERT_BASE64` | Base64-encoded `.p12` certificate and private key for `Developer ID Application`. |
| `DEVELOPER_ID_CERT_PASSWORD` | Password protecting the exported `.p12` bundle. |
| `APPLE_NOTARY_KEY_BASE64` | Base64-encoded App Store Connect API `.p8` private key for `notarytool`. |
| `APPLE_NOTARY_KEY_ID` | App Store Connect API Key ID (e.g. `ABC1234567`). |
| `APPLE_NOTARY_ISSUER_ID` | App Store Connect API Issuer UUID. |

All signing credentials (`echolite-signing.keychain-db`, `.p12`, and `.p8`) are created inside `$RUNNER_TEMP` and deleted in an `if: always()` cleanup step at the end of the job.
