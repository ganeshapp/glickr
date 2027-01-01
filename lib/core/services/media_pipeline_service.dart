import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:path/path.dart' as p;
import 'package:photo_manager/photo_manager.dart';
import 'package:uuid/uuid.dart';

import '../models/app_config.dart';
import '../platform.dart';
import '../utils/album_conventions.dart';
import 'desktop_media.dart';
import 'desktop_video.dart';
import 'mp4_metadata.dart';

/// Concrete numbers behind Low / Medium / High.
class PresetSpec {
  /// Cap on the image's LONG edge, in pixels.
  final int imageMaxEdge;
  final int jpegQuality;

  final int videoWidth;
  final int videoHeight;
  String get videoLabel => '${videoWidth}x$videoHeight';

  /// Rough output rate, MiB per minute, used for the size projection shown
  /// before a transcode starts.
  final double videoMibPerMinute;

  /// Rough output bytes per megapixel of source, for the photo projection.
  final double imageBytesPerPixel;

  const PresetSpec({
    required this.imageMaxEdge,
    required this.jpegQuality,
    required this.videoWidth,
    required this.videoHeight,
    required this.videoMibPerMinute,
    required this.imageBytesPerPixel,
  });
}

/// One processed file, ready to upload.
class ProcessedMedia {
  final File file;
  final int bytes;
  final int sourceBytes;
  final bool isVideo;

  const ProcessedMedia({
    required this.file,
    required this.bytes,
    required this.sourceBytes,
    required this.isVideo,
  });

  double get savedFraction =>
      sourceBytes == 0 ? 0 : 1 - (bytes / sourceBytes).clamp(0.0, 1.0);
}

/// A preparation failure the queue can show against the affected item.
class MediaProcessingException implements Exception {
  final String message;
  const MediaProcessingException(this.message);
  @override
  String toString() => message;
}

/// Compresses and converts device media into the two formats the site
/// renders: JPEG and MP4.
class MediaPipelineService {
  /// Hard per-file ceiling.
  ///
  /// GitHub blocks any file over 100 MB outright, and a browser has to download
  /// whatever is on the page in one go - so this is a "will the album actually
  /// be pleasant to open" limit rather than a platform one. 40 MB is roughly
  /// four minutes of video at the High preset, which is already a lot to put on
  /// a web page, and it stays well clear of the base64 inflation on the way up.
  static const int maxFileBytes = 40 * 1024 * 1024;

  /// Conservative upload budget based on the current branch's file sizes.
  /// This excludes Git history and is not the generated site's size. GitHub
  /// Pages limits the published site to 1 GB; exclusions and generated pages
  /// mean the actual deployment may be smaller or larger than this estimate.
  /// Deleting files reduces this meter and the next deployment, while their
  /// old versions remain in Git history.
  static const int repoCeilingBytes = 1024 * 1024 * 1024;
  static const int repoWarnBytes = 800 * 1024 * 1024;
  static const int repoBlockBytes = 980 * 1024 * 1024;

  /// Three at a time. The native side runs an 8-thread pool so these really do
  /// overlap, but each holds a decoded bitmap, so this is a memory ceiling as
  /// much as a throughput choice.
  static const int photoConcurrency = 3;

  static const Map<QualityPreset, PresetSpec> presets = {
    QualityPreset.low: PresetSpec(
      imageMaxEdge: 1024,
      jpegQuality: 75,
      videoWidth: 640,
      videoHeight: 480,
      videoMibPerMinute: 8.3,
      imageBytesPerPixel: 0.126,
    ),
    QualityPreset.medium: PresetSpec(
      imageMaxEdge: 1600,
      jpegQuality: 85,
      videoWidth: 960,
      videoHeight: 540,
      videoMibPerMinute: 16.9,
      imageBytesPerPixel: 0.145,
    ),
    QualityPreset.high: PresetSpec(
      imageMaxEdge: 1600,
      jpegQuality: 92,
      videoWidth: 1280,
      videoHeight: 720,
      videoMibPerMinute: 29.1,
      imageBytesPerPixel: 0.19,
    ),
  };

  static PresetSpec specFor(QualityPreset preset) => presets[preset]!;

  /// Containers Android's MediaExtractor cannot demux.
  ///
  /// AVI generally cannot be opened at all, and the codecs usually inside it
  /// (DivX, Xvid, MJPEG) often cannot be decoded. Reject these up front.
  static const Set<String> unsupportedVideoExtensions = {
    '.avi',
    '.wmv',
    '.flv',
  };

  static const _channel = MethodChannel('com.glickr.glickr/video');
  static const _uuid = Uuid();
  final Duration _stallLimit;
  final Duration _exportLimit;
  final Duration _readLimit;
  final _desktopEncoder = DesktopVideoEncoder();
  Completer<void>? _cancel;

  MediaPipelineService({
    Duration stallLimit = const Duration(seconds: 90),
    Duration exportLimit = const Duration(minutes: 10),
    Duration readLimit = const Duration(minutes: 2),
  }) : _stallLimit = stallLimit,
       _exportLimit = exportLimit,
       _readLimit = readLimit;

  bool get isCompressingVideo => _cancel != null;

  static Future<void> _discard(File output) async {
    try {
      await output.delete();
    } on FileSystemException {
      // The encoder may have already cleaned up, or never created the file.
    }
  }

  /// Compress [asset] to JPEG at [preset], writing to [targetPath].
  ///
  /// [targetPath] must end in .jpg or .jpeg; the plugin validates the
  /// extension and throws otherwise.
  Future<ProcessedMedia> processPhoto({
    required AssetEntity asset,
    required QualityPreset preset,
    required String targetPath,
  }) async {
    // A plugin timeout cannot stop its background thread. Give the attempt
    // its own output file so a late write cannot overwrite a retry.
    final temp = File('$targetPath.${_uuid.v4()}.jpg');
    final pending = _preparePhoto(asset, preset, temp.path, targetPath);
    try {
      final photo = await pending.timeout(_readLimit);
      final staged = await temp.rename(targetPath);
      return ProcessedMedia(
        file: staged,
        bytes: photo.bytes,
        sourceBytes: photo.sourceBytes,
        isVideo: false,
      );
    } on TimeoutException {
      unawaited(
        pending.then<void>(
          (_) => _discard(temp),
          onError: (Object _) => _discard(temp),
        ),
      );
      throw const MediaProcessingException(
        'Preparing this photo took too long. Retry or leave it out of the draft.',
      );
    } on FileSystemException {
      throw const MediaProcessingException("Couldn't read or save this photo");
    } finally {
      await _discard(temp);
    }
  }

  Future<ProcessedMedia> _preparePhoto(
    AssetEntity asset,
    QualityPreset preset,
    String targetPath,
    String destination,
  ) async {
    final spec = specFor(preset);

    // The ORIGINAL file, not a picker-normalised copy: some pickers strip
    // metadata before the app ever sees it, and once the EXIF orientation tag
    // is gone the compressor cannot bake in the rotation, so portrait photos
    // come out sideways.
    final source = await assetSourceFile(asset);
    if (source == null || !await source.exists()) {
      throw MediaProcessingException(
        isDesktop
            ? "Couldn't read this photo - it may have been moved or deleted"
            : "Couldn't read this photo from your gallery",
      );
    }
    if (p.equals(source.absolute.path, File(destination).absolute.path)) {
      throw const MediaProcessingException(
        'The original photo must be kept separate.',
      );
    }
    final sourceBytes = await source.length();

    final target = _targetDimensions(
      width: asset.orientatedWidth,
      height: asset.orientatedHeight,
      maxEdge: spec.imageMaxEdge,
    );

    File? out;
    try {
      if (isDesktop) {
        out = await encodeJpeg(
          source.path,
          targetPath,
          maxEdge: spec.imageMaxEdge,
          quality: spec.jpegQuality,
        );
      } else {
        final result = await FlutterImageCompress.compressAndGetFile(
          source.absolute.path,
          targetPath,
          // NOT a max-dimension box: the plugin computes
          // scale = max(1, min(w/minWidth, h/minHeight)), which makes both
          // output axes >= what is passed. Passing the same value twice
          // therefore pins the SHORT edge, so a 4032x3024 photo asked for
          // "1600" comes back 2133x1600. An exact target pair is the only way
          // to actually cap the long edge.
          minWidth: target.width,
          minHeight: target.height,
          quality: spec.jpegQuality,
          format: CompressFormat.jpeg,
          // Strip EXIF: GPS coordinates in a public repo are forever, and git
          // history keeps them even after the photo is deleted.
          keepExif: false,
          // Bakes the EXIF rotation into the pixels AND transposes the target
          // dimensions for 90/270 sources. Turning it off is what produces
          // sideways portraits.
          autoCorrectionAngle: true,
          // Decode downsampled. Without it a 48 MP photo is decoded at full
          // ARGB_8888 - 192 MB - and the plugin's OOM recovery path ends in a
          // bare `return` that writes nothing, so Dart receives an EMPTY file
          // rather than an error.
          inSampleSize: _sampleSize(
            math.max(asset.orientatedWidth, asset.orientatedHeight),
            spec.imageMaxEdge,
          ),
          numberOfRetries: 5,
        );
        out = result == null ? null : File(result.path);
      }
    } catch (e) {
      throw MediaProcessingException(_photoErrorMessage(asset, e));
    }

    if (out == null || !await out.exists()) {
      throw MediaProcessingException(_photoErrorMessage(asset, null));
    }
    final bytes = await out.length();
    // Guard the silent-OOM path described above.
    if (bytes == 0) {
      await out.delete().catchError((_) => out!);
      throw const MediaProcessingException(
        'This photo was too large for this device to process',
      );
    }

    return ProcessedMedia(
      file: out,
      bytes: bytes,
      sourceBytes: sourceBytes,
      isVideo: false,
    );
  }

  /// Transcode [asset] to H.264/AAC MP4 at [preset].
  ///
  /// Run one clip at a time. Each attempt uses an isolated file and token,
  /// including after timeouts. The source is never opened for writing.
  Future<ProcessedMedia> processVideo({
    required AssetEntity asset,
    required QualityPreset preset,
    required String targetPath,
    void Function(double progress)? onProgress,
  }) async {
    if (_cancel != null) {
      throw const MediaProcessingException('Another video is being prepared.');
    }
    final stop = _cancel = Completer<void>();
    bool isCancelled() => stop.isCompleted;
    void checkCancelled() {
      if (isCancelled()) throw const MediaProcessingException('Cancelled');
    }

    final output = File('$targetPath.${_uuid.v4()}.mp4');
    try {
      final source = await Future.any<File?>([
        assetSourceFile(asset).timeout(_readLimit),
        stop.future.then((_) => null),
      ]);
      checkCancelled();
      if (source == null || !await source.exists()) {
        throw MediaProcessingException(
          isDesktop
              ? "Couldn't read this video - it may have been moved or deleted"
              : "Couldn't read this video from your gallery",
        );
      }
      if (p.equals(source.absolute.path, File(targetPath).absolute.path)) {
        throw const MediaProcessingException(
          'The original video must be kept separate.',
        );
      }
      final ext = p.extension(source.path).toLowerCase();
      if (unsupportedVideoExtensions.contains(ext)) {
        throw MediaProcessingException(
          '${ext.substring(1).toUpperCase()} videos cannot be converted by '
          'glickr - convert it to MP4 first',
        );
      }
      final sourceBytes = await source.length();
      checkCancelled();
      final spec = specFor(preset);
      // Reserve roughly 96 kb/s of the estimated output rate for audio.
      final kbps =
          (spec.videoMibPerMinute * 1024 * 1024 * 8 / 60000).round() - 96;
      if (isDesktop) {
        try {
          await _desktopEncoder
              .encode(
                source: source.absolute.path,
                output: output.absolute.path,
                width: spec.videoWidth,
                height: spec.videoHeight,
                bitrateKbps: kbps,
                duration: asset.videoDuration,
                isCancelled: isCancelled,
                onProgress: onProgress,
              )
              .timeout(
                _exportLimit,
                onTimeout: () {
                  if (!stop.isCompleted) stop.complete();
                  _desktopEncoder.cancel();
                  throw const MediaProcessingException(
                    'Video conversion took too long. Try a shorter clip or lower quality.',
                  );
                },
              );
        } on ProcessException {
          throw MediaProcessingException(
            isLinux
                ? "Couldn't start FFmpeg. Install the ffmpeg package and retry."
                : "Couldn't start the Mac video converter",
          );
        } on FormatException catch (e) {
          throw MediaProcessingException(e.message);
        }
      } else {
        await _compressMobile(
          source,
          spec,
          kbps * 1000,
          output,
          stop,
          onProgress,
        );
      }
      checkCancelled();

      // Only a verified and scrubbed file can become the staged upload.
      try {
        await stripMp4Metadata(output);
      } catch (_) {
        throw const MediaProcessingException(
          "Couldn't remove this video's location data, so it wasn't uploaded",
        );
      }
      final bytes = await output.length();
      checkCancelled();
      final staged = await output.rename(targetPath);
      if (!isDesktop) onProgress?.call(1);
      return ProcessedMedia(
        file: staged,
        bytes: bytes,
        sourceBytes: sourceBytes,
        isVideo: true,
      );
    } on TimeoutException {
      throw const MediaProcessingException(
        'Opening this video took too long. Retry or share the clip again.',
      );
    } on FileSystemException {
      throw const MediaProcessingException("Couldn't save the converted video");
    } finally {
      await _discard(output);
      _cancel = null;
    }
  }

  Future<void> _compressMobile(
    File source,
    PresetSpec spec,
    int bitrate,
    File output,
    Completer<void> stop,
    void Function(double)? onProgress,
  ) async {
    final elapsed = Stopwatch()..start();
    for (final software in [false, true]) {
      if (stop.isCompleted) throw const MediaProcessingException('Cancelled');
      final remaining = _exportLimit - elapsed.elapsed;
      if (remaining <= Duration.zero) break;
      final id = _uuid.v4();
      final attempt = File('${output.path}.$id.mp4');
      final done = Completer<void>();
      Timer? watchdog;
      Timer? deadline;
      var percent = 0;
      var converted = false;
      void expired() {
        if (!done.isCompleted) {
          done.completeError(TimeoutException('Encoder stalled'));
        }
      }

      void arm() {
        watchdog?.cancel();
        watchdog = Timer(_stallLimit, expired);
      }

      void failed(Object error) {
        if (!done.isCompleted) done.completeError(error);
      }

      _channel.setMethodCallHandler((call) async {
        if (done.isCompleted || stop.isCompleted || call.method != 'progress') {
          return;
        }
        final args = call.arguments;
        if (args is! Map || args['id'] != id) return;
        final value = args['percent'];
        if (value is! int || value <= percent || value > 100) return;
        percent = value;
        // Repeated values and old exports cannot keep a broken codec alive.
        arm();
        onProgress?.call(math.min(percent, 99) / 100);
      });
      try {
        arm();
        deadline = Timer(remaining, expired);
        unawaited(
          stop.future.then((_) {
            failed(const MediaProcessingException('Cancelled'));
          }),
        );
        unawaited(
          _channel
              .invokeMethod<void>('encode', {
                'id': id,
                'source': source.absolute.path,
                'output': attempt.absolute.path,
                'width': spec.videoWidth,
                'height': spec.videoHeight,
                'bitrate': bitrate,
                'software': software,
              })
              .then<void>((_) {
                if (done.isCompleted) {
                  unawaited(_discard(attempt));
                } else {
                  done.complete();
                }
              }, onError: failed),
        );
        await done.future;
        if (stop.isCompleted) throw const MediaProcessingException('Cancelled');
        await attempt.rename(output.path);
        converted = true;
        return;
      } on TimeoutException {
        if (software || elapsed.elapsed >= _exportLimit) break;
      } on PlatformException catch (error) {
        if (error.code == 'cancelled' || stop.isCompleted) {
          throw const MediaProcessingException('Cancelled');
        }
        if (software) {
          throw const MediaProcessingException(
            "This video couldn't be converted. Try lower quality or leave it out of the draft.",
          );
        }
      } on MissingPluginException {
        throw const MediaProcessingException(
          'The video encoder is unavailable.',
        );
      } finally {
        watchdog?.cancel();
        deadline?.cancel();
        _channel.setMethodCallHandler(null);
        if (!converted) {
          // Do not wait for a stuck native codec to acknowledge cancellation.
          unawaited(
            _channel
                .invokeMethod<void>('cancel', {'id': id})
                .timeout(const Duration(seconds: 2))
                .catchError((Object _) {}),
          );
          await _discard(attempt);
        }
      }
      if (!stop.isCompleted) onProgress?.call(0);
    }
    throw const MediaProcessingException(
      'Video conversion stopped progressing. Retry or leave this clip out of the draft.',
    );
  }

  /// Also interrupts a pending gallery read before a codec has been started.
  Future<void> cancelVideo() async {
    final stop = _cancel;
    if (stop == null || stop.isCompleted) return;
    stop.complete();
    if (isDesktop) _desktopEncoder.cancel();
  }

  /// Projected output size for a video of [duration] at [preset].
  int projectedVideoBytes(Duration duration, QualityPreset preset) {
    final minutes = duration.inMilliseconds / 60000.0;
    return (specFor(preset).videoMibPerMinute * minutes * 1024 * 1024).round();
  }

  /// Projected output size for one photo at [preset].
  int projectedPhotoBytes({
    required int width,
    required int height,
    required QualityPreset preset,
  }) {
    final spec = specFor(preset);
    final target = _targetDimensions(
      width: width,
      height: height,
      maxEdge: spec.imageMaxEdge,
    );
    final pixels = target.width * target.height;
    return (pixels * spec.imageBytesPerPixel).round();
  }

  /// Exact output dimensions capping the LONG edge at [maxEdge], never
  /// upscaling.
  static ({int width, int height}) _targetDimensions({
    required int width,
    required int height,
    required int maxEdge,
  }) {
    // Some MediaStore rows report 0x0. Falling back to a square target is
    // safe: it merely overshoots to short-edge = maxEdge rather than
    // producing a broken file.
    if (width <= 0 || height <= 0) {
      return (width: maxEdge, height: maxEdge);
    }
    final longEdge = math.max(width, height);
    if (longEdge <= maxEdge) return (width: width, height: height);
    final scale = longEdge / maxEdge;
    return (
      width: math.max(1, (width / scale).round()),
      height: math.max(1, (height / scale).round()),
    );
  }

  /// Largest power of two that still leaves the long edge at or above
  /// [maxEdge], so the decode is cheap but the final resize is not upscaling.
  static int _sampleSize(int longEdge, int maxEdge) {
    if (longEdge <= 0) return 1;
    var sample = 1;
    while (longEdge ~/ (sample * 2) >= maxEdge) {
      sample *= 2;
      if (sample >= 16) break;
    }
    return sample;
  }

  String _photoErrorMessage(AssetEntity asset, Object? error) {
    final mime = asset.mimeType?.toLowerCase() ?? '';
    if (mime.contains('avif')) {
      return 'AVIF photos need Android 12 or newer';
    }
    // encodeJpeg's own refusals - HEIC off macOS, sips failing, not an
    // image - are written for the user: show them as they are.
    if (error is FormatException) return error.message;
    if (kDebugMode && error != null) {
      return "Couldn't convert this photo ($error)";
    }
    return "Couldn't convert this photo";
  }
}

/// Human-readable byte count, e.g. "1.4 MB".
String formatBytes(int bytes, {int decimals = 1}) {
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB'];
  var value = bytes / 1024;
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  final fixed = value >= 100 ? 0 : decimals;
  return '${value.toStringAsFixed(fixed)} ${units[unit]}';
}

/// "1:47" for a clip length.
String formatDuration(Duration d) {
  final minutes = d.inMinutes;
  final seconds = d.inSeconds % 60;
  if (minutes >= 60) {
    final hours = d.inHours;
    return '$hours:${(minutes % 60).toString().padLeft(2, '0')}'
        ':${seconds.toString().padLeft(2, '0')}';
  }
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
}

/// The extension glickr will give an asset once converted: everything becomes
/// .jpg or .mp4, matching the two formats the site renders reliably.
String targetExtensionFor(AssetEntity asset) =>
    asset.type == AssetType.video ? '.mp4' : '.jpg';

/// True when the asset is one the pipeline can handle at all.
bool isSupportedAsset(AssetEntity asset) {
  if (asset.type == AssetType.video) {
    final mime = asset.mimeType?.toLowerCase() ?? '';
    return !mime.contains('avi') && !mime.contains('x-msvideo');
  }
  return asset.type == AssetType.image;
}

/// Sanity guard so nothing ever writes a nested path into the repo - the site
/// only renders files exactly one level inside an album folder.
String repoPathFor(String folder, String fileName) {
  assert(!fileName.contains('/'), 'file name must not contain a path');
  assert(!folder.contains('/'), 'album folder must be a single segment');
  return '$folder/$fileName';
}

/// Convenience re-export so callers do not need both imports for one check.
bool isRenderable(String name) => isRenderableName(name);

/// Projected upload size for [assets] at [preset].
///
/// Top-level and shared with the picker on purpose: the grid's "about 17 MB at
/// Medium" caption and this sheet's numbers describe the same batch one tap
/// apart, and two estimates that disagree by a megabyte read as a bug in both.
int projectedBatchBytes(
  MediaPipelineService media,
  List<AssetEntity> assets,
  QualityPreset preset,
) {
  var total = 0;
  for (final asset in assets) {
    total += projectedAssetBytes(media, asset, preset);
  }
  return total;
}

/// Projected output size of one asset, used for the per-file ceiling check.
int projectedAssetBytes(
  MediaPipelineService media,
  AssetEntity asset,
  QualityPreset preset,
) {
  if (asset.type == AssetType.video) {
    return media.projectedVideoBytes(asset.videoDuration, preset);
  }
  return media.projectedPhotoBytes(
    width: asset.orientatedWidth,
    height: asset.orientatedHeight,
    preset: preset,
  );
}
