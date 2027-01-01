import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../../core/theme/app_theme.dart';
import '../../../core/utils/external_url.dart';

/// glickr's OWN repository - never the album repo the user configured.
///
/// Hardcoded on purpose. An earlier version of this screen built the link from
/// `config.repoSlug`, so "source on GitHub" opened whichever site repo happened
/// to be selected and the app appeared to be authored by whoever owned it.
const String _repoUrl = 'https://github.com/ganeshapp/glickr';
const String _issuesUrl = '$_repoUrl/issues';
const String _privacyUrl = '$_repoUrl/blob/main/PRIVACY.md';
const String _creatorUrl = 'https://www.gapp.in';

/// In-app guide to drafts, publication and the album folder format.
class AboutScreen extends StatelessWidget {
  const AboutScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('about')),
      body: DecoratedBox(
        decoration: AppTheme.backgroundGradient(context),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 48),
          children: const [
            _Wordmark(),
            SizedBox(height: 34),

            _Section(
              icon: Icons.info_outline_rounded,
              title: 'What it is',
              children: [
                _Paragraph(
                  'Collect photos and videos, arrange an album and publish it '
                  'to your own site. glickr writes ordinary files to GitHub '
                  'without cloning the repository on your device.',
                ),
              ],
            ),
            SizedBox(height: 16),

            _Section(
              icon: Icons.inbox_outlined,
              title: 'Collect now, publish later',
              children: [
                _Paragraph(
                  'Sign in with GitHub and choose your public repository and '
                  'album folder. On Android, pick media here or share it to '
                  'glickr from another app. On desktop, choose files, select '
                  'a folder or drop photos and videos into glickr.',
                ),
                _Paragraph(
                  'Choose an album or use Save for later to put the selection '
                  'in your Inbox. Move the shots you want into an album when '
                  'you’re ready. Drafts autosave on this device. Reopen them '
                  'under Continue editing.',
                ),
              ],
            ),
            SizedBox(height: 16),

            _Section(
              icon: Icons.play_circle_outline_rounded,
              title: 'Review and arrange',
              children: [
                _Paragraph(
                  'Review new media full screen. Use Compare to hold one shot '
                  'in place while browsing others. Tap Leave out to skip an '
                  'item when publishing and keep it in the draft for now.',
                ),
                _Paragraph(
                  'Hold and drag one item or a group. You can also tap an '
                  'item to move it, write a caption or choose a photo as the '
                  'cover. Oldest first sorts dated imports and leaves published '
                  'and undated items in place.',
                ),
                _Paragraph(
                  'Use Edit album to change a published album without adding '
                  'media. Tap Publish changes to send your edits and any new '
                  'media together in one commit. The album list shows when '
                  'the site goes live.',
                ),
              ],
            ),
            SizedBox(height: 16),

            _Section(
              icon: Icons.folder_outlined,
              title: 'How your albums are stored',
              children: [
                _Paragraph(
                  'Each album has its own folder. New JPEG and MP4 filenames '
                  'come from the prepared file contents. Reimporting an '
                  'identical file in the same album reuses its existing URL.',
                ),
                _PathNote(
                  path: '<album_folder>/album.json',
                  note:
                      'The summary, captions, display order and cover photo. '
                      'Your site generator needs to read these fields to '
                      'show the same layout.',
                ),
                _PathNote(
                  path: '<album_folder>/album.md',
                  note: 'An optional longer note in Markdown.',
                ),
                _Paragraph(
                  'Older albums use filename order and the first photo as '
                  'cover. Unlisted files appear at the end. The cover '
                  'stays in the gallery. Rearranging items or changing the '
                  'cover keeps existing media URLs intact.',
                ),
              ],
            ),
            SizedBox(height: 16),

            _Section(
              icon: Icons.warning_amber_rounded,
              title: 'Before publishing',
              children: [
                _Paragraph(
                  'Keep gallery originals and desktop files accessible until '
                  'the upload finishes. Videos are limited to 40 MB each '
                  'after conversion. Linux needs FFmpeg.',
                ),
                _Paragraph(
                  'The storage estimate counts current files. Your built site '
                  'may differ in size. Deleting an album reduces current files '
                  'but older versions can remain in Git history. Renaming an '
                  'album changes its links.',
                ),
                _Paragraph(
                  'If an upload is interrupted, reopen glickr to resume. '
                  'A failed draft stays on this device for retry.',
                ),
              ],
            ),
            SizedBox(height: 16),

            _Section(
              icon: Icons.privacy_tip_outlined,
              title: 'Privacy',
              actions: [_SectionAction('Read privacy policy', _privacyUrl)],
              children: [
                _Paragraph(
                  'Anyone can read your public repository. glickr removes '
                  'photo EXIF and clears common location metadata in MP4 '
                  'videos. Check the pictures, audio and captions for private '
                  'details before you publish.',
                ),
                _Paragraph(
                  'Android shares are copied into private app storage and can '
                  'contain original metadata. Sign-out leaves drafts and the '
                  'Inbox on this device. Discard private drafts and empty the '
                  'Inbox before handing it to someone else.',
                ),
                _Paragraph(
                  'glickr has no server or analytics. It uses GitHub for '
                  'publishing and can check your public site for deployment '
                  'status. Your token is stored in secure device storage.',
                ),
              ],
            ),
            SizedBox(height: 16),

            _Section(
              icon: Icons.code_rounded,
              title: 'Open source',
              actions: [
                _SectionAction('View on GitHub', _repoUrl),
                _SectionAction('Report an issue', _issuesUrl),
              ],
              children: [
                _Paragraph('glickr is MIT-licensed and developed in the open.'),
              ],
            ),
            SizedBox(height: 28),

            _CreatorCard(),
            SizedBox(height: 28),

            _Licence(),
          ],
        ),
      ),
    );
  }
}

/// Mark, wordmark, tagline and version - the same lockup as the login screen,
/// so arriving here from the album list still feels like the app that signed
/// you in.
class _Wordmark extends StatelessWidget {
  const _Wordmark();

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Image.asset(
          'assets/brand/glickr_mark.png',
          width: 88,
          // The wordmark right below says the name; a screen reader announcing
          // it twice is noise.
          excludeFromSemantics: true,
        ),
        Text(
          'glickr',
          style: AppTheme.mono(
            context,
            size: 32,
            weight: FontWeight.w700,
            letterSpacing: -1.5,
            color: context.colorScheme.onSurface,
          ),
        ),
        const SizedBox(height: 6),
        Text('albums, versioned.', style: context.textTheme.bodyMedium),
        const SizedBox(height: 10),
        const _Version(),
      ],
    );
  }
}

class _Version extends StatefulWidget {
  const _Version();

  @override
  State<_Version> createState() => _VersionState();
}

class _VersionState extends State<_Version> {
  /// Held in a field rather than created in build: PackageInfo.fromPlatform is
  /// a platform-channel call, and a fresh future per rebuild would flicker the
  /// line back to blank.
  late final Future<PackageInfo> _info = PackageInfo.fromPlatform();

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<PackageInfo>(
      future: _info,
      builder: (context, snapshot) {
        final info = snapshot.data;
        return Text(
          info == null ? '' : 'Version ${info.version} (${info.buildNumber})',
          style: AppTheme.mono(context, size: 12),
        );
      },
    );
  }
}

/// A labelled link rendered as a full-width button at the foot of a section.
/// Carries a URL rather than a callback so the whole screen stays const.
class _SectionAction {
  final String label;
  final String url;

  const _SectionAction(this.label, this.url);
}

/// One titled card: icon chip, heading, body, and any links it offers.
class _Section extends StatelessWidget {
  final IconData icon;
  final String title;
  final List<Widget> children;
  final List<_SectionAction> actions;

  const _Section({
    required this.icon,
    required this.title,
    required this.children,
    this.actions = const [],
  });

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;

    return Container(
      padding: const EdgeInsets.fromLTRB(18, 18, 18, 6),
      decoration: BoxDecoration(
        color: scheme.surfaceContainer,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: scheme.outline.withValues(alpha: 0.4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  // Decorative tint only - the icon itself carries full-strength
                  // primary against the card, and the heading says the same
                  // thing in words.
                  color: scheme.primary.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, size: 18, color: scheme.primary),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(title, style: context.textTheme.titleMedium),
              ),
            ],
          ),
          const SizedBox(height: 16),
          ...children,
          for (final action in actions) ...[
            const SizedBox(height: 4),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: () => openExternalUrl(context, action.url),
                icon: const Icon(Icons.open_in_new_rounded, size: 18),
                label: Text(action.label),
              ),
            ),
            const SizedBox(height: 8),
          ],
        ],
      ),
    );
  }
}

class _Paragraph extends StatelessWidget {
  final String text;
  const _Paragraph(this.text);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Text(text, style: context.textTheme.bodyMedium),
    );
  }
}

/// One repo path and what lives at it. The path is set in the same monospace
/// face the rest of the app uses for repo data, so someone reading this can go
/// and type it into their own repository.
class _PathNote extends StatelessWidget {
  final String path;
  final String note;

  const _PathNote({required this.path, required this.note});

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;

    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: scheme.outline.withValues(alpha: 0.35)),
            ),
            child: Text(
              path,
              style: AppTheme.mono(
                context,
                size: 12.5,
                color: scheme.onSurface,
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(note, style: context.textTheme.bodySmall),
        ],
      ),
    );
  }
}

class _CreatorCard extends StatelessWidget {
  const _CreatorCard();

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;

    return Semantics(
      button: true,
      label: 'Made by Gapp - opens www.gapp.in',
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          onTap: () => openExternalUrl(context, _creatorUrl),
          borderRadius: BorderRadius.circular(16),
          child: Container(
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              // Flat surface rather than a primary-tinted gradient: the link
              // line below is set in `primary`, and primary on primaryContainer
              // is under 4.5:1 in both themes.
              color: scheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: scheme.primary.withValues(alpha: 0.35)),
            ),
            child: Row(
              children: [
                Container(
                  width: 52,
                  height: 52,
                  decoration: BoxDecoration(
                    color: scheme.primary,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Center(
                    child: Text(
                      'G',
                      style: AppTheme.mono(
                        context,
                        size: 26,
                        weight: FontWeight.w700,
                        color: scheme.onPrimary,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Made by', style: context.textTheme.bodySmall),
                      const SizedBox(height: 2),
                      Text('Gapp', style: context.textTheme.titleLarge),
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          Icon(
                            Icons.language_rounded,
                            size: 14,
                            color: scheme.primary,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            'www.gapp.in',
                            style: AppTheme.mono(
                              context,
                              size: 12.5,
                              color: scheme.primary,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                Icon(
                  Icons.arrow_forward_ios_rounded,
                  size: 16,
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Licence extends StatelessWidget {
  const _Licence();

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: scheme.outline.withValues(alpha: 0.4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: context.appColors.info.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  Icons.gavel_rounded,
                  size: 18,
                  color: context.appColors.info,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  'MIT licence',
                  style: context.textTheme.titleMedium,
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Text(
            'Copyright (c) 2026 Ganesh Attangudi Perichiappan Perichappan\n\n'
            'Permission is hereby granted, free of charge, to any person '
            'obtaining a copy of this software and associated documentation '
            'files, to deal in the Software without restriction, including '
            'without limitation the rights to use, copy, modify, merge, '
            'publish, distribute, sublicense, and/or sell copies of the '
            'Software.',
            // Full-strength variant colour rather than a dimmed one: this is
            // the smallest type on the screen and has the least contrast to
            // spare.
            style: AppTheme.mono(context, size: 11.5),
          ),
        ],
      ),
    );
  }
}
