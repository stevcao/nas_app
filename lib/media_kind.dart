import 'nas_api.dart';

enum NasMediaKind { image, video }

NasMediaKind? mediaKind(NasEntry entry) {
  if (entry.directory) return null;
  final dot = entry.name.lastIndexOf('.');
  if (dot < 1) return null;
  return switch (entry.name.substring(dot + 1).toLowerCase()) {
    'jpeg' ||
    'jpg' ||
    'png' ||
    'gif' ||
    'webp' ||
    'bmp' ||
    'wbmp' => NasMediaKind.image,
    'mp4' ||
    'm4v' ||
    'mov' ||
    'mkv' ||
    'webm' ||
    'avi' ||
    'mpg' ||
    'mpeg' ||
    'ts' ||
    'm2ts' ||
    'wmv' ||
    'flv' ||
    '3gp' ||
    'ogv' => NasMediaKind.video,
    _ => null,
  };
}
