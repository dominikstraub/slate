# Release Process

`<VERSION>` is the full three-part version, e.g. `1.4.0`. The tag must be exactly `v` plus the cask's `version`, because the cask builds its download URL from it. Xcode's `MARKETING_VERSION` may use the short form (`1.4`); don't copy that into the tag.

## 1. Prepare the version

Bump `MARKETING_VERSION` (and `CURRENT_PROJECT_VERSION` if needed) in the Xcode build settings and add the release to `CHANGELOG.md`. Commit and push both before publishing, so the tag points at this commit.

## 2. Archive in Xcode

Product > Archive

## 3. Distribute and notarize

In Organizer: select archive > Distribute App > Direct Distribution
Wait for "Ready to Distribute"

## 4. Export notarized app

In Organizer: select archive > Export Notarized App

`Slate.app` must end up directly in the repo root; run steps 5–8 from there.

## 5. Staple the ticket to the app

```bash
xcrun stapler staple ./Slate.app
xcrun stapler validate ./Slate.app
spctl -a -vv -t execute ./Slate.app
```

## 6. Create DMG

```bash
mkdir -p ./dmg
cp -R ./Slate.app ./dmg/
ln -s /Applications ./dmg/Applications
hdiutil create -volname "Slate" -srcfolder ./dmg -ov -format UDZO Slate.dmg
rm -rf ./dmg
```

## 7. Create GitHub release

`HEAD` must be the archived commit; otherwise pass that commit's full SHA. Without `--target`, `gh` tags the latest commit on the default branch.

```bash
gh release create v<VERSION> Slate.dmg --target "$(git rev-parse HEAD)" --title "Slate <VERSION>" --notes "release notes here"
```

## 8. Get hash for Homebrew

```bash
shasum -a 256 Slate.dmg
```

## 9. Update Homebrew tap

Update `Casks/slate.rb` in the `homebrew-tap` repo with the new version and SHA256, then commit and push.
