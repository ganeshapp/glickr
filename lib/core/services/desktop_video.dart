import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:pool/pool.dart';
import 'package:video_compress/video_compress.dart';

import '../platform.dart';

/// Decode on demand, sharing Flutter's image cache between the grid and review.
/// Limit decoder processes even when scrolling through a folder full of clips.
class DesktopVideoPoster extends ImageProvider<DesktopVideoPoster> {
  const DesktopVideoPoster(this.path);
  final String path;
  static final _slots = Pool(2);

  @override
  Future<DesktopVideoPoster> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    DesktopVideoPoster key,
    ImageDecoderCallback decode,
  ) => MultiFrameImageStreamCompleter(
    codec: _slots.withResource(() async {
      final bytes = await _frame();
      if (bytes == null || bytes.isEmpty) {
        throw const FormatException('No video preview available');
      }
      return decode(await ui.ImmutableBuffer.fromUint8List(bytes));
    }),
    scale: 1,
  );

  Future<Uint8List?> _frame() async {
    if (!isDesktop) return VideoCompress.getByteThumbnail(path, quality: 75);
    if (isMacOS) {
      return const MethodChannel(
        'glickr/video',
      ).invokeMethod<Uint8List>('poster', path);
    }
    final result = await Process.run(
      'ffmpeg',
      [
        '-nostdin',
        '-v',
        'error',
        '-i',
        path,
        '-map',
        '0:V:0',
        '-frames:v',
        '1',
        '-vf',
        'scale=240:240:force_original_aspect_ratio=decrease',
        '-c:v',
        'mjpeg',
        '-threads',
        '1',
        '-f',
        'image2pipe',
        'pipe:1',
      ],
      stdoutEncoding: null,
      stderrEncoding: null,
    );
    return result.exitCode == 0 ? result.stdout as Uint8List : null;
  }

  @override
  bool operator ==(Object other) =>
      other is DesktopVideoPoster && path == other.path;
  @override
  int get hashCode => path.hashCode;
}

/// A single encoder belongs to one upload queue. Both system tools stream
/// directly to the batch staging directory and leave the original untouched.
class DesktopVideoEncoder {
  Process? _active;

  void cancel() => _active?.kill(ProcessSignal.sigkill);

  Future<void> encode({
    required String source,
    required String output,
    required int width,
    required int height,
    required int bitrateKbps,
    required Duration duration,
    required bool Function() isCancelled,
    void Function(double)? onProgress,
  }) async {
    final mac = isMacOS;
    final process = await Process.start(
      mac ? '/usr/bin/avconvert' : 'ffmpeg',
      mac
          ? [
            '--source',
            source,
            '--output',
            output,
            '--preset',
            'Preset${width}x$height',
            '--progress',
            '--replace',
          ]
          : [
            '-nostdin', '-v', 'error', '-y', '-i', source,
            // Skip cover artwork, data tracks, chapters and source metadata.
            '-map', '0:V:0', '-map', '0:a:0?', '-map_metadata', '-1',
            '-map_metadata:s', '-1', '-map_chapters', '-1',
            // FFmpeg autorotates first. Fit portrait or landscape inside the
            // selected bounds, with even dimensions for H.264 4:2:0.
            '-vf',
            "scale=w='min(iw,if(gte(iw,ih),$width,$height))'"
                ":h='min(ih,if(gte(iw,ih),$height,$width))'"
                ':force_original_aspect_ratio=decrease:force_divisible_by=2,setsar=1',
            '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-b:v', '${bitrateKbps}k',
            '-c:a', 'aac', '-b:a', '96k', '-ac', '2', '-movflags', '+faststart',
            '-progress', 'pipe:1', '-nostats', output,
          ],
    );
    // Cancellation can arrive while the OS is starting the process.
    if (isCancelled()) {
      process.kill(ProcessSignal.sigkill);
    } else {
      _active = process;
    }
    try {
      final percent = RegExp(r'(\d+(?:\.\d+)?)%');
      Future<void> drain(Stream<List<int>> stream) async {
        final lines = stream
            .transform(const Utf8Decoder(allowMalformed: true))
            .transform(const LineSplitter());
        await for (final line in lines) {
          if (onProgress == null || isCancelled()) continue;
          if (mac) {
            final match = percent.firstMatch(line);
            if (match != null) onProgress(double.parse(match[1]!) / 100);
          } else if (line.startsWith('out_time_us=') &&
              duration > Duration.zero) {
            final us = int.tryParse(line.substring('out_time_us='.length));
            if (us != null) {
              onProgress((us / duration.inMicroseconds).clamp(0.0, 1.0));
            }
          }
        }
      }

      await Future.wait([drain(process.stdout), drain(process.stderr)]);
      final status = await process.exitCode;
      if (isCancelled()) throw const FormatException('Cancelled');
      if (status != 0) {
        throw const FormatException(
          "This video's format couldn't be converted",
        );
      }
      onProgress?.call(1);
    } finally {
      if (identical(_active, process)) _active = null;
    }
  }
}
