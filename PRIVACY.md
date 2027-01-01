# glickr Privacy Policy

_Last updated 2027-01-01 for v1.4.1_

glickr is an open-source Android, macOS and Linux app for preparing photo
and video albums and publishing them to a public GitHub repository you
choose. There is no glickr server, separate account, analytics or crash
reporting.

## Before you publish

**Anyone can read a public repository.** A file can be found through
GitHub even if your site never links to it. Deleting an album removes the
current files, but older commits can still contain the media, captions and
notes. A failed site build can also leave a successful commit public.

Review faces, signs, addresses, spoken audio and captions before you publish.
Removing metadata cannot hide anything visible or audible in the recording.

## The Inbox and drafts

- **Sharing to glickr on Android** copies the selected media into private
  app storage so it remains available after the sending app’s temporary
  permission expires. These copies can contain the original location and
  camera metadata and take up space on your phone. They can wait locally
  through sign-in or an interrupted import. A local fingerprint of each shared
  file helps detect exact copies. Dismissing the destination picker
  puts the selection in the Inbox.
- **Choosing media in glickr** records gallery IDs on Android or file paths
  on desktop. Keep those originals accessible until upload. Removing an
  item from a draft leaves your source files alone.
- **Drafts autosave locally.** Stored details include your selections, order,
  cover, captions, notes and available dates for sorting. Drafts are grouped
  by repository, branch and album folder on this device. They do not sync
  between devices.
- **Publishing** queues the kept items and album edits for GitHub. The queue
  can resume automatically after an interruption. A failed upload retains
  the draft. Cancelling a queued draft keeps it for editing. Cancellation
  cannot undo a commit already made.
- Items added during an upload stay in a local draft for the next edit.
  After publication or discard, glickr cleans up Android share copies when
  no other draft needs them. To free space before
  publishing, remove unwanted items, use **Discard draft** or **Empty Inbox**.
  **Leave out** keeps a local item available for reconsideration.

## What reaches GitHub

glickr prepares media on your device. Photos become JPEG files with EXIF
removed, including GPS tags. Videos become MP4 files, with a 40 MB limit
per video. glickr clears the movie-level `udta` and `meta` boxes commonly
used for location and camera details. A preparation error stops the draft
from being published.

New filenames use a prefix of the prepared file’s Git blob ID. They do not
encode the source filename, gallery ID, capture date or location. Identical
prepared files in one album reuse the existing filename. The public
`album.json` records filenames, display order, cover, captions and summary.
The optional Markdown note is published as `album.md`.

## Network requests

- `github.com` and `api.github.com` handle sign-in, repository access, uploads
  and deployment checks. glickr sends your GitHub credentials only to GitHub.
- Published media loads from `raw.githubusercontent.com` by default or
  `cdn.jsdelivr.net` if you select jsDelivr.
- glickr can request `deployment.json` and public pages from the configured
  website to check whether the latest save is live. These requests use a
  separate client without your GitHub token.

## Storage and sign-out

The built-in GitHub sign-in requests `public_repo` access. You can instead
provide a fine-grained personal access token restricted to the album
repository. glickr stores credentials in Android Keystore-backed encrypted
preferences, the macOS login keychain or a Linux Secret Service keyring.

The local database holds your repository settings, cached album details,
drafts, pending viewer captions and upload queue. Prepared uploads wait in
app storage. The media cache budget applies to downloaded media, separate
from drafts, shared originals and pending uploads. Android backups are
disabled in the app manifest.

**Signing out leaves drafts and the Inbox on the device.** Anyone who
reopens the same library on that device may see them. Empty the Inbox
and discard private drafts before sharing the device. Sign-out clears
the local session token, queue, pending viewer captions, cached albums and
media cache. The public OAuth client ID is retained. Clearing cached media
alone only clears the media cache.

To revoke authorization on GitHub, visit **Settings → Applications →
Authorized OAuth Apps** and revoke glickr, or delete the personal access
token under **Settings → Developer settings**. Signing out or clearing
local data leaves published files untouched.

Uninstalling on desktop can leave behind the `com.glickr.glickr` keychain
or keyring entry and the following directories. Remove them if you also
want to delete local drafts and cached data.

- macOS uses `~/Library/Application Support/com.glickr.glickr` and
  `~/Library/Caches/com.glickr.glickr`.
- Linux uses `~/.local/share/com.glickr.glickr` and `~/.cache/com.glickr.glickr`
  or the corresponding `XDG_DATA_HOME` and `XDG_CACHE_HOME` directories.

## Permissions

Android requests network access and network state for GitHub and the
upload queue. The gallery picker requests access to photos and videos
to show thumbnails and read selected media. Android’s limited selection
mode is supported. You can also share from another app without granting
full gallery access. Desktop users choose files, select a folder or drop
media into glickr. glickr does not request camera, location or contacts
access.

## Contact

See the [current policy](https://github.com/ganeshapp/glickr/blob/main/PRIVACY.md)
or [open an issue](https://github.com/ganeshapp/glickr/issues) with questions.
