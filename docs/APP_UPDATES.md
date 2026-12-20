# DropDrawer app updates

Release builds check the [official update feed](https://drop.stacktao.cn/api/updates/releases.json) once a day. GitHub Releases is the fallback when the mirror is unreachable or returns an invalid list. When a newer version has a package for the platform, the drawer shows a bar with **更新**. **偏好设置 → 关于与更新** shows the version, turns automatic checks on or off and checks on demand.

| Platform | What **更新** does |
| --- | --- |
| macOS (Apple silicon and Intel) | Downloads the DMG, checks its size and SHA-256, and mounts it. If the app inside is signed by the same certificate as the running app, DropDrawer quits, replaces itself and relaunches. Otherwise it offers to open the DMG for a manual install. |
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
   | macOS | `DROPDRAWER_RELEASE_TAG=v0.2.0 ./scripts/build_macos_release.sh`. Tagged releases require a Developer ID Application identity and notarization credentials (APPLE_NOTARY_PROFILE or APPLE_ID, APPLE_TEAM_ID and APPLE_APP_PASSWORD). Keep the same signing team. | `DropDrawer-macOS-arm64.dmg` and `DropDrawer-macOS-x64.dmg` |
   | Windows | Run the **Windows installer** workflow with `release_tag`. | `DropDrawer-Windows-x64-Setup.exe` |
   | Android | Run the **Android APK** workflow with `release_tag`. It signs with the distribution key from the repository secrets below. | `DropDrawer-Android-arm64.apk` and `DropDrawer-Android-universal.apk` |
   | Linux | Run the **Linux desktop** workflow with `release_tag`. An AppImage replaces itself; a folder install made by `install.sh` (in the home folder) swaps in the tarball's folder. Other installs are not updated in the app. | `DropDrawer-Linux-x64.AppImage` and `DropDrawer-Linux-x64.tar.gz` |

4. Create a GitHub release **draft** for the tag. Collect the reviewed packages, CLI archive and both install scripts in a clean directory. Run the signing and draft upload command below before publishing. Confirm the draft contains all three signatures and the checksum list.

### Direct distribution with the v0.1.26 signing identities

For a release explicitly using the previous distribution method, pass `--apple-development` to the tagged macOS build and set `DROPDRAWER_SIGN_IDENTITY` to the SHA-1 of the Apple Development identity used for the previous app. This signs the app and the DMG locally without notarization. Verify both new apps against the previous apps’ designated requirements.

For Windows select `ed25519_only` alongside the release tag. This builds the direct installer without Authenticode or the signed Windows 11 Explorer package. The three detached update signatures and draft digest checks below are still required. Disclose the platform signing limitations in the release notes.

### Building and distributing both Mac installers

The **macOS DMG** workflow builds on native Apple silicon and Intel runners. Use the same release tag and signing identity for both. Attach both DMGs with their original filenames and include both in the release checksums. Update the mirror sync script and the website before announcing Intel support. Older unsuffixed DMGs remain eligible only on Apple silicon. The standalone CLI installer already selects the matching CPU automatically.

Local builds default to the host CPU. On Apple silicon, install Rosetta and the Rust target with `rustup target add x86_64-apple-darwin`. Obtain the Intel Dart SDK matching Flutter's engine revision from the official Flutter artifacts (`flutter_infra_release/flutter/<engine revision>/dart-sdk-darwin-x64.zip`). Then run:

```sh
DROPDRAWER_MACOS_ARCH=x64 DROPDRAWER_TARGET_DART=/absolute/path/to/dart-sdk/bin/dart ./scripts/build_macos_release.sh
```

Build sequentially in one checkout. Apps are staged under `dist/arm64/` and `dist/x64/`. The packager checks every Mach-O image, reports deployment targets and verifies signatures. The Runner targets macOS 12. Flutter's Objective-C dependency targets 13 and the embedded AI helper targets 14 with Flutter 3.44.0. Use macOS 14 or later for full functionality. Verify older systems on hardware before advertising support.

For a notarized build, the delivery launcher invokes the bundled Dart runtime with a separately signed Mach-O AOT snapshot. Keep all three files together. The build checks the Developer ID, signing team, timestamp, hardened runtime and designated requirement, loads all Dart FFI symbols from a signed test process and checks the bundled MCP helper before creating the DMG. Check that an existing Accessibility grant still works after upgrading on a Mac with the permission already granted.

Before release, test clean launch, sign-in, drag and drop, clipboard, shortcuts, LAN transfer between architectures, cloud transfer and Skill delivery. Upgrade a signed test build on each CPU and verify the app reopens with the existing account. Check that a wrong-architecture image is rejected.

### Windows and Linux release signatures

Windows and Linux releases through v0.1.26 need one manual upgrade to a build containing the public key. Subsequent signed updates can install in the app. Missing signatures keep the manual download option. Invalid signatures stop installation. The client tries the official mirror first for both signatures and packages.

Both official builds read the same base64 Ed25519 public key from `scripts/update_public_key.txt` at build time. Keep the matching PEM private key at `~/.config/dropdrawer-release/update-ed25519.pem` on the signing machine with mode 0600. Keep an encrypted offline backup. Never upload the private key to GitHub, CI or the mirror. Replacing the public key without a migration requires another manual upgrade. To rotate keys, add the new public key as a second line and ship at least one release still signed with the old key; once users have that release, sign with the new key and later drop the old line. Builds pass every listed key to the app, which accepts a signature from any of them, and `sign_updates.py` accepts a private key that matches any listed key. Independent distributors must use their own key pair.

For an overlapping release, leave the old private key in place and add --next-private /path/to/new.pem to the signing command. Each existing .sig remains readable by old clients. New clients also check .next.sig if the primary signature fails. UPDATE-KEYS.json records the SHA-256 of each raw public key by signature suffix. Verification checks both signatures and their key IDs against the pinned keys. The mirror emits channel=direct and rollout_percent, retaining rollout for older clients.

Run these commands from the tagged checkout with OpenSSL 3 and GitHub CLI. Set `OPENSSL` to the executable path if needed. Use an empty draft or a draft containing only matching files.

```sh
tag=$(git describe --tags --exact-match)
python3 scripts/sign_updates.py "$tag" "dist/DropDrawer-$tag" --upload-draft
python3 scripts/sign_updates.py "$tag" "dist/DropDrawer-$tag" --verify
```

The first command signs the Windows installer and both Linux packages, verifies the signatures, regenerates `SHA256SUMS.txt`, uploads missing draft files and checks GitHub digests. Omit `--upload-draft` to prepare files locally. Neither command publishes. Each 64-byte `.sig` covers the UTF-8 tag, exact filename and lowercase SHA-256 digest with an LF after each field. After publishing, confirm all three signatures appear in the official feed.

### Upgrading a Linux preview installation

Run the new tarball's `install.sh` once when upgrading from the preview that installed the executable in `$XDG_DATA_HOME/dropdrawer` (normally `~/.local/share/dropdrawer`). Do this before using the old preview's built-in updater. The installer puts the program in `~/.local/lib/dropdrawer` and leaves preferences, node keys and shared files at their original paths. Subsequent releases can update in the app.

### Android distribution key

Set these repository Actions secrets for tagged Android builds:

- `DROPDRAWER_ANDROID_KEYSTORE_BASE64`: base64-encoded release keystore
- `DROPDRAWER_ANDROID_STORE_PASSWORD`
- `DROPDRAWER_ANDROID_KEY_ALIAS`
- `DROPDRAWER_ANDROID_KEY_PASSWORD`

Keep the keystore backed up and reuse it for every release. Untagged CI builds use the debug key, and Android does not install an update signed with a different key over an existing install. Publish both APKs: an install from the split arm64 APK has a higher version code than the universal APK, so it keeps updating from the arm64 APK.

Gradle rejects a nonempty release tag without distribution signing. Before uploading artifacts, the tagged workflow verifies the signatures and application IDs of both APKs against the latest public release and checks that each version code increases. To repeat this offline, put the previous release and candidate APKs in separate directories with their release filenames and run `python3 scripts/check_android_upgrade.py "$ANDROID_HOME/build-tools/36.0.0" previous candidate`.

### Staged rollout

To offer a release to part of the installs first, add a line to its release notes:

```text
DropDrawer-Rollout: 20%
```

Automatic checks then offer it to about that share of installs; the rest keep seeing the previous release. Each install draws a random bucket for every new tag, so the same installs are not always first. Raise the number by editing the notes (the mirror picks it up on its next sync), remove the line to release to everyone, or set `0` to pause. A manual "Check for updates" always sees the newest release.

### Store builds

Builds distributed by a store set `--dart-define=DROPDRAWER_CHANNEL=play`, `appstore`, `msstore` or `flathub`. They never check for or install updates themselves; the store delivers them. Builds without the flag use `direct` and update in the app. A Flatpak install (`FLATPAK_ID` set) never updates itself either.

The Android workflow emits a separate Play AAB without installer permission, alongside the direct APKs.

For Windows direct releases, set Actions secrets DROPDRAWER_WINDOWS_PFX_BASE64 and DROPDRAWER_WINDOWS_PFX_PASSWORD on the disposable signing runner. The workflow signs the app, helper, P2P DLL, Explorer DLL, sparse identity package, installer and uninstaller. The signed installer registers the Explorer command on Windows 11. Verify both file and directory selections after install and upgrade, then verify the command disappears after uninstall. Untagged builds retain the legacy shell menu. To also build the unsigned Store submission, enable pack_store and set repository variables MSSTORE_IDENTITY, MSSTORE_PUBLISHER and MSSTORE_PUBLISHER_DISPLAY to the values in Partner Center. Increment the pubspec build number for each submission.

On Linux x64, run scripts/build_linux_release.sh and then flatpak-builder build-dir deploy/flatpak/com.dropdrawer.DropDrawer.yml with the indicated GNOME runtime and SDK installed. The package reuses the same tarball, with self-update disabled by FLATPAK_ID. Tagged CI also runs python3 scripts/prepare_flathub.py "$tag" to generate a manifest under dist/flathub with the GitHub release URL and SHA-256 of the exact tarball. Publish that tarball before submitting the generated manifest.

## Limits

- The mirror copies GitHub’s SHA-256 digests. They detect damaged downloads. The app retains platform signature checks for installation.
- Downloads try the official mirror first and retry GitHub on a missing, unreachable or corrupt mirror file. Older clients that query GitHub directly may need a manual upgrade to v0.1.23.

## Official download mirror

`scripts/sync_update_mirror.py` reads public releases for this repository and mirrors allowed assets from the two most recent releases returned by GitHub, within a 768 MiB cache budget. It checks size and SHA-256 before switching the Nginx download directory. The version list and files switch together. A failed sync keeps the previous snapshot available, so clients can temporarily see an older version.

The official deployment uses [a dedicated Compose service](../deploy/compose.update-mirror.yml) to run the sync every five minutes. Nginx serves the verified files with [the Nginx update location](../deploy/reverse-proxy/dropdrawer-update-mirror.conf). Check that this path returns the correct size after publishing a release. Packages outside the cache window continue to use GitHub.

The production Compose file is installed under `/srv/dropdrawer/update-mirror` alongside the sync script as `sync.py` and the `cache/` directory. The sync container publishes no ports.
