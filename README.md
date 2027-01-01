<div align="center">

<img src="assets/brand/glickr_icon_1024.png" width="112" alt="glickr">

# glickr

**albums, versioned.**

Publish photo and video albums from Android, macOS or Linux to a GitHub repository.

</div>

---

glickr lets you collect photos and videos, arrange an album and publish it to your
site in one Git commit. It uses GitHub’s API, so you can work from your phone or
computer without cloning the repository.

It was built for [gapp.in](https://gapp.in), which stores albums in
`assets/albums` inside a Jekyll site. You can use a dedicated public repository
or a folder in your own site repository.

## Preparing an album

1. **Collect.** Choose media in glickr or share photos and clips from an Android
   app such as Google Photos. On desktop, pick files, choose a folder or drop
   files into glickr. Start a new album, continue a draft, or add to a published
   album. **Save for later** puts the selection in your local **Inbox**.
2. **Review.** Open a photo or video full screen. Use **Compare** to hold one
   shot in place while paging through the others. Mark new items **Keep** or
   **Leave out**. From the Inbox, move a selection or all kept items to an album.
3. **Arrange.** Hold and drag an item or group, or use **Move to position**.
   **Oldest first** sorts dated imports while leaving published and undated
   items in place. On desktop, the file’s modification time is the fallback
   when the capture date is unavailable.
4. **Finish.** Tap an item to write a caption or choose a photo as the cover.
   Add a short summary and a longer Markdown note. To change an existing album
   without adding media, open it and choose **Edit album**.
5. **Publish.** Choose a quality preset for new media, then **Publish album** or
   **Publish changes**. glickr prepares JPEG photos and MP4 videos locally.
   Media and edits land together in one commit. If a file cannot be prepared,
   tap the upload to see which one needs attention. **Stop and edit draft**
   returns to the selection before the final save.

On Android, repeating a share into the same draft or Inbox skips exact copies.
If an album is already uploading, you can still choose it as the destination.
The current upload finishes with the original selection. New additions stay
under **Continue editing** for review and a separate **Publish changes**.

Drafts autosave on this device. Reopen them under **Continue editing**. Keep
desktop files and gallery originals accessible until publication. Android shares
are copied into private app storage, so sharing also works with temporary access
from another app. Dismissing the Android destination picker saves the selection
in the Inbox. Neither sharing nor autosaving publishes anything.

In the picker, tap to select and hold to preview. On desktop, click to select
and right-click to preview. During full-screen review, use the arrow keys to
browse and **K** to toggle a pick. In the picker, choose **Done** to apply your
choices. In a draft or the Inbox each choice saves immediately.

## How albums are stored

Each album is one folder. A mix of older and new files might look like this.

```text
assets/albums/cycling_trip/
  0001.jpg
  video-b811f75b68b0e9d1.mp4
  photo-83d804977ac0ff16.jpg
  album.json
  album.md
```

A site generator can read the following fields from `album.json`.

```json
{
  "summary": "Sunday ride to the lake",
  "order": ["0001.jpg", "video-b811f75b68b0e9d1.mp4", "photo-83d804977ac0ff16.jpg"],
  "cover": "photo-83d804977ac0ff16.jpg",
  "items": {"0001.jpg": "Setting off at dawn"}
}
```

- **Order** lists filenames, including extensions. Ignore missing names and
  duplicates, then append unlisted media in filename order. Albums without an
  order use filename order throughout.
- **Cover** names a photo. It stays in the gallery at its chosen position. A
  missing or invalid cover falls back to the first photo in display order.
  Video-only albums have no photo cover.
- **Names** for new files use the first 16 characters of the prepared file’s
  Git blob ID, extended if needed to avoid a collision. Identical prepared
  files in one album reuse the existing filename, including a legacy name.
  Changing the order or cover leaves media URLs and captions intact.
- **Notes** live in an optional `album.md` alongside the media. The folder
  `cycling_trip` becomes “Cycling Trip” at `/albums/cycling-trip/` on gapp.in.

Your site generator must read `order` and `cover` to display a custom layout.
A generator that sorts only by filename will show a different sequence.
See [the gapp.in Jekyll generator](https://github.com/ganeshapp/ganeshapp.github.io/blob/main/_plugins/albums.rb).

## Setup

### 1. Sign in

Choose **Sign in with GitHub** and approve the code on github.com. The app
includes a public OAuth client ID. Forks can supply their own at build time.

```bash
flutter build apk --release --dart-define=GITHUB_CLIENT_ID=Ov23li...
```

The GitHub sign-in requests `public_repo` access. For access limited to a
single repository, use a fine-grained personal access token.

### 2. Point it at a repo and a folder

Choose a public repository and branch. Leave the album folder at the root
for a dedicated repository, or select a directory such as `assets/albums` in
a site repository. The generator reads only files directly inside each album.

### Building from source

```bash
flutter pub get
dart run build_runner build --delete-conflicting-outputs
flutter run
```

Use Flutter 3.29.3 to match the version pinned in CI.

## Desktop (macOS / Linux)

Find the DEB and DMG alongside the Android APKs on the
[releases page](https://github.com/ganeshapp/glickr/releases).

**Linux** supports x64 on Ubuntu 24.04, Debian 13, Fedora 40 or newer. On Ubuntu
or Debian, install the DEB with apt so dependencies are included.

```bash
sudo apt install ./glickr-<version>-linux-x64.deb
```

Elsewhere, extract `glickr-<version>-linux-x64.tar.gz` and run `glickr/glickr` (needs GTK 3,
libsecret and FFmpeg with libx264 for video uploads). Staying signed in needs a Secret Service
keyring like GNOME Keyring on Ubuntu or KWallet on KDE. Without one, glickr can't store your token.

On **macOS** 10.15 or newer (Apple silicon or Intel), open `glickr-<version>-macos.dmg` and drag
glickr to Applications. The app is not notarized, so the first launch says Apple could not verify
it. Close that, then open **System Settings → Privacy & Security** (on macOS 12 and earlier,
**System Preferences → Security & Privacy**) and click **Open Anyway**.
You may need to repeat this step after an update and approve keychain access.

### Working on desktop

- Drop photos and videos on the album list, an open album or a draft.
  **Add media** also lets you choose files or a folder.
- Both desktops accept JPEG, PNG and WebP photos and MP4, MOV and M4V videos. macOS also accepts
  HEIC and HEIF photos. You can mix videos with photos or upload videos on their own.
- Videos are converted locally to MP4 using the selected quality preset. macOS uses Apple's
  built-in encoder. On Ubuntu, installing the DEB with apt also installs FFmpeg.
- **Linux** opens clips in your default player. Local clips show thumbnails
  during selection and review. Published videos use a play icon in the grid.
- In the viewer, ← and → page and Esc closes. The album list has a Refresh button, and a
  right-click on an album or a photo does what a long-press does on the phone.

Uninstalling the desktop app leaves local data and the sign-in entry behind.
See [PRIVACY.md](PRIVACY.md) for their locations.

To build locally, use `flutter build macos` with Xcode and CocoaPods, or
`flutter build linux` with the packages listed in [ci.yml](.github/workflows/ci.yml).

## How publishing works

glickr creates the media blobs first and saves each returned ID in the upload
queue. It then uses the Git Data API to write a single tree and commit. If the
branch moves, it rebuilds the changes against the latest tree and reuses
uploaded blobs. The local media cache also uses blob IDs, so unchanged files
can be reused across commits.

After a save, the home screen follows **Saved → Building → Live**. A build
failure links to GitHub’s log. Checks pause after ten minutes. **Check again**
resumes them, including after a restart. A status check never repeats a save.

The gapp.in site provides a `deployment.json` file identifying the deployed
commit and public pages. Other sites can use GitHub Pages deployment status.
The GitHub API checks need **Actions** and **Deployments** read permissions.

## Cutting a release

Bump `version:` in `pubspec.yaml`, add a `CHANGELOG.md` entry, bump the version line at the top
of `PRIVACY.md` if it changed, then run the release script.

```bash
tool/release.sh --upload
```

The script builds four APKs (`arm64-v8a`, `armeabi-v7a`, `x86_64` and
`universal`). Omit `--upload` to stage them in `build/release/<version>/`
without touching the tag.

Publishing the release on GitHub runs
[`desktop-release.yml`](.github/workflows/desktop-release.yml), which builds the macOS and Linux
downloads with [`tool/package_desktop.sh`](tool/package_desktop.sh) and attaches them. To rebuild
them for an existing tag, run that workflow by hand from the Actions tab.

## Limitations

- No iOS or Windows build.
- Album repos must be public, so anything you upload is readable by anyone with the link.
- glickr estimates current file size on the selected branch. It warns at
  800 MiB and blocks new media at 980 MiB. The built site can differ in size.
  Deleting an album reduces current files. The estimate excludes Git history.
- Renaming an album changes its web address and breaks old links.
- Videos are re-encoded to H.264 MP4 and capped at 40 MB each. AVI can't be converted on Android.
- Keep glickr open while uploading. If it's interrupted it resumes next launch.

## Privacy

A public album can be read by anyone. Git history can retain media and text
after deletion. Before upload, glickr removes photo EXIF and clears MP4
metadata boxes that commonly hold location details. Check the picture, audio
and captions for anything private.

Drafts and the Inbox stay on the device, including after sign-out. Discard
drafts and empty the Inbox before handing the device to someone else.
See [PRIVACY.md](PRIVACY.md) for details on local copies and network requests.

## License

MIT. See [LICENSE](LICENSE).
