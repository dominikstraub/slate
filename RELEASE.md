# Release Process

`<VERSION>` is the three-part version, e.g. `1.5.0`. It must be the same in Xcode's `MARKETING_VERSION`, in the cask, and in the tag after the `v`. The update check only recognizes tags in exactly this form, and the cask builds its download URL from it.

## 1. Prepare the version

Set `MARKETING_VERSION`, raise `CURRENT_PROJECT_VERSION` by one in the Xcode build settings, and add the release to `CHANGELOG.md`. A running Slate only notices that it was replaced if the build number changed. Commit and push before publishing, so the tag points at this commit.

## 2. Archive in Xcode

Select the `Slate` scheme (not `Slate-ASan`), then Product > Archive

## 3. Distribute and notarize

In Organizer: select archive > Distribute App > Direct Distribution
Wait for "Ready to Distribute"

## 4. Export notarized app

In Organizer: select archive > Export Notarized App

`Slate.app` must end up directly in the repo root; run steps 5–9 from there.

## 5. Check the certificate and staple the ticket

```bash
APP="$PWD/Slate.app"
(cd "$(mktemp -d)" && codesign -d --extract-certificates "$APP" && openssl x509 -inform DER -in codesign0 -noout -issuer -enddate)
xcrun stapler staple ./Slate.app
xcrun stapler validate ./Slate.app
spctl -a -vv -t execute ./Slate.app
```

The issuer should show `OU=G2`. The old authority, `OU=Apple Certification Authority`, only works until 1 February 2027. If it still shows up after that, or if the certificate expires soon, see [Replacing the certificate](#replacing-the-certificate). Releases that are already signed and notarized keep working after their certificate expires.

## 6. Try the exported app

Debug builds don't check for updates, so this is the first run of the real thing. Quit the installed Slate and open `./Slate.app`:

- Hotkeys work without granting the permission again.
- `defaults read com.slate.Slate lastUpdateCheck` shows the current time in UTC, and `defaults read com.slate.Slate latestVersion` shows the latest published version. If the last check was less than a day ago, run `defaults delete com.slate.Slate lastUpdateCheck` before you open the app.

Quit it again afterwards.

## 7. Create DMG

```bash
mkdir -p ./dmg
cp -R ./Slate.app ./dmg/
ln -s /Applications ./dmg/Applications
hdiutil create -volname "Slate" -srcfolder ./dmg -ov -format UDZO Slate.dmg
rm -rf ./dmg
```

## 8. Prepare the Homebrew cask

```bash
shasum -a 256 Slate.dmg
```

Update `Casks/slate.rb` in the `homebrew-tap` repo with the new version and SHA256, and run `brew style Casks/slate.rb` there. Don't push it yet: the download doesn't exist until step 9.

## 9. Create GitHub release

`HEAD` must be the archived commit; otherwise pass that commit's full SHA. Without `--target`, `gh` tags the latest commit on the default branch.

```bash
gh release create v<VERSION> Slate.dmg --target "$(git rev-parse HEAD)" --title "Slate <VERSION>" --notes "release notes here"
gh release verify v<VERSION>
```

- Slate's update hint opens this page, so the notes should include `brew update && brew upgrade --cask dominikstraub/tap/slate`.
- Releases are immutable: a published DMG can't be replaced and its tag can't be reused. A broken release needs a new version. `gh release verify` fails if immutability is turned off in the repo settings.

## 10. Publish the cask and the wiki

Commit and push `homebrew-tap` right away, because Slate now shows the update. Push wiki changes for this version now too, not earlier.

Then update the installed Slate. If Slate launches at login, macOS switched that to the exported app when you tried it out in step 6, so switch it back:

1. Move `Slate.app` from the repo root to the Trash.
2. Run `brew update && brew upgrade --cask dominikstraub/tap/slate`.
3. Open `/Applications/Slate.app`.
4. Check which copy launches at login:

   ```bash
   osascript -e 'tell application "System Events" to get path of every login item whose name is "Slate"'
   ```

   This should print `/Applications/Slate.app`. If it prints a different path, turn "Launch Slate on Login" off and on. No output means the option is off.

## Replacing the certificate

Without a local Developer ID certificate, Xcode signs with one that Apple manages and renews. If that one still comes from the old authority, or to use your own, the Account Holder creates one:

1. Keychain Access > Certificate Assistant > Request a Certificate From a Certificate Authority > Saved to disk.
2. [Certificates](https://developer.apple.com/account/resources/certificates/list) > + > Developer ID Application > G2 Sub-CA. Upload the request, download the certificate and double-click it.
3. Export it from Keychain Access with its private key as `.p12` and keep that off this Mac. Don't revoke the old certificate.
4. Distribute and notarize the archive again. If Xcode still uses the old certificate, choose Distribute App > Custom > Direct Distribution and sign manually.

G2 certificates are valid for one year. Users keep the Accessibility permission as long as the team and the bundle ID stay the same.
