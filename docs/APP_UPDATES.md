# DropDrawer app updates

Release builds check the public [GitHub Releases](https://github.com/StackTao/DropDrawer/releases) once a day. When a newer version has a package for the platform, the drawer shows a bar with **更新**. **偏好设置 → 关于与更新** shows the version, turns automatic checks on or off and checks on demand.

| Platform | What **更新** does |
| --- | --- |
| macOS (Apple silicon) | Downloads the DMG, checks its size and SHA-256, and mounts it. If the app inside is signed by the same certificate as the running app, DropDrawer quits, replaces itself and relaunches. Otherwise it offers to open the DMG for a manual install. |
| Windows (x64) | Verifies a detached Ed25519 release signature, downloads the installer, checks its size and SHA-256, and runs it with `/SILENT /UPDATE=1`. The installer closes DropDrawer, upgrades it and starts the new version. |
| Android | Downloads the APK, checks its size and SHA-256, and opens the system installer. If the APK is signed with a different key than the installed app, DropDrawer explains that the old version must be uninstalled first. |
| Native iOS | Opens the release page. Download and sign the IPA before installing. |

Only **release builds** take part. A release build embeds its tag with `--dart-define=DROPDRAWER_RELEASE_TAG=vX.Y.Z[-prerelease]`. A build without a tag is a development build: it shows its version and never checks, because `0.1.0` would otherwise rank above every `0.1.0-preview.N` and never be offered one.

## Publishing an update

1. Set `version:` in `app/pubspec.yaml`. Increase the build number (`+N`) for every Android build that should replace an earlier one.
2. Pick the tag: `vX.Y.Z` for a final release or `vX.Y.Z-preview.N` for a preview. `scripts/check_release_tag.sh` rejects a tag that does not match `pubspec.yaml`, and every build path runs it.
3. Build each platform with that tag:

   | Platform | Build | Release asset |
   | --- | --- | --- |
   | macOS | `DROPDRAWER_RELEASE_TAG=v0.2.0 ./scripts/build_macos_release.sh`. A release build must be signed with a certificate (set `DROPDRAWER_SIGN_IDENTITY` if needed); always use the same one, or installed apps cannot update themselves. | `DropDrawer-macOS-arm64.dmg`, or the script's own output name `DropDrawer-macOS.dmg` |
   | Windows | Run the **Windows installer** workflow with `release_tag`. | `DropDrawer-Windows-x64-Setup.exe` |
   | Android | Run the **Android APK** workflow with `release_tag`. It signs with the distribution key from the repository secrets below. | `DropDrawer-Android-arm64.apk` and `DropDrawer-Android-universal.apk` |
   | Linux | Run the **Linux desktop** workflow with `release_tag`. An AppImage replaces itself; a folder install made by `install.sh` (in the home folder) swaps in the tarball's folder. Other installs are not updated in the app. | `DropDrawer-Linux-x64.AppImage` and `DropDrawer-Linux-x64.tar.gz` |

4. Create a public, non-draft GitHub release for the tag and attach the assets under exactly these names. GitHub records each asset's SHA-256 digest, which clients check after downloading. Assets without a digest are ignored.

### Windows and Linux release signatures

Set the build variable `DROPDRAWER_UPDATE_PUBLIC_KEY` to the base64-encoded raw 32-byte Ed25519 public key. The Windows and Linux workflows embed this repository variable at build time. Builds without a pinned key support manual upgrades. Keep the private key in the independent release-signing environment.

After reviewing the built package there, sign its tag, exact filename and lowercase SHA-256 digest as UTF-8, with one LF after each field. With OpenSSL 3 and a PEM Ed25519 private key, the following creates the detached signature. Upload the 64-byte `.sig` alongside the original asset.

```sh
name=$(basename "$package")
digest=$(openssl dgst -sha256 -r "$package" | cut -d' ' -f1)
printf '%s\n' "$tag" "$name" "$digest" > "$workdir/manifest"
openssl pkeyutl -sign -rawin -inkey "$signing_key" -in "$workdir/manifest" -out "$package.sig"
```

### Upgrading a Linux preview installation

Run the new tarball's `install.sh` once when upgrading from the preview that installed the executable in `$XDG_DATA_HOME/dropdrawer` (normally `~/.local/share/dropdrawer`). Do this before using the old preview's built-in updater. The installer puts the program in `~/.local/lib/dropdrawer` and leaves preferences, node keys and shared files at their original paths. Subsequent releases can update in the app.

### Android distribution key

Set these repository Actions secrets for tagged Android builds:

- `DROPDRAWER_ANDROID_KEYSTORE_BASE64`: base64-encoded release keystore
- `DROPDRAWER_ANDROID_STORE_PASSWORD`
- `DROPDRAWER_ANDROID_KEY_ALIAS`
- `DROPDRAWER_ANDROID_KEY_PASSWORD`

Keep the keystore backed up and reuse it for every release. Untagged CI builds use the debug key, and Android does not install an update signed with a different key over an existing install. Publish both APKs: an install from the split arm64 APK has a higher version code than the universal APK, so it keeps updating from the arm64 APK.

## Limits

- The SHA-256 digest comes from GitHub, so it detects damaged downloads, not a tampered release. On macOS the code-signature check also rejects a bundle signed by anyone else. The Windows installer is not Authenticode-signed yet, so Windows relies on the digest alone.
- The version list and expected SHA-256 still come from `api.github.com`. The app tries the official DropDrawer server for installer downloads first. It retries directly from GitHub if the mirror is unavailable, is missing the file, or serves bytes that fail validation.

## Official download mirror

`scripts/sync_update_mirror.py` reads public releases for this repository and mirrors allowed assets from the two most recent releases returned by GitHub, within a 768 MiB cache budget. It checks size and SHA-256 before switching the Nginx download directory. A failed sync keeps the previous cache available.

The official deployment uses [a dedicated Compose service](../deploy/compose.update-mirror.yml) to run the sync every five minutes. Nginx serves the verified files with [the Nginx update location](../deploy/reverse-proxy/dropdrawer-update-mirror.conf). Check that this path returns the correct size after publishing a release. Packages outside the cache window continue to use GitHub.

The production Compose file is installed under `/srv/dropdrawer/update-mirror` alongside the sync script as `sync.py` and the `cache/` directory. The sync container publishes no ports.
