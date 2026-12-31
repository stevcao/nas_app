import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'media_kind.dart';
import 'nas_api.dart';

class ImageBrowser extends StatefulWidget {
  const ImageBrowser({
    super.key,
    required this.api,
    required this.images,
    required this.initial,
    required this.nextCursor,
    required this.listNext,
  });

  final NasApi api;
  final List<NasEntry> images;
  final int initial;
  final String? nextCursor;
  final Future<NasPage> Function(String cursor) listNext;

  @override
  State<ImageBrowser> createState() => _ImageBrowserState();
}

class _ImageBrowserState extends State<ImageBrowser> {
  late final List<NasEntry> _images = [...widget.images];
  late int _index = widget.initial;
  late String? _cursor = widget.nextCursor;
  late Future<Uint8List> _image = _loadImage(_index);
  final _transform = TransformationController();
  final _pointers = <int>{};
  Offset? _swipeOrigin;
  bool _findingNext = false;

  bool get _hasNext => _index + 1 < _images.length || _cursor != null;

  Future<Uint8List> _loadImage(int index) {
    final image = widget.api.imageBytes(_images[index]);
    // A local size check can fail before the next frame mounts its FutureBuilder.
    unawaited(image.then<void>((_) {}, onError: (Object _) {}));
    return image;
  }

  void _select(int index) {
    setState(() {
      _index = index;
      _image = _loadImage(index);
      _transform.value = Matrix4.identity();
    });
  }

  Future<void> _move(int direction) async {
    if (_findingNext) return;
    final target = _index + direction;
    if (target < 0) return;
    if (target < _images.length) {
      _select(target);
      return;
    }
    if (_cursor == null) return;
    setState(() => _findingNext = true);
    try {
      while (_cursor != null) {
        final cursor = _cursor!;
        final page = await widget.listNext(cursor);
        if (!mounted) return;
        final seen = _images.map((entry) => entry.id).toSet();
        _images.addAll(
          page.items.where(
            (entry) =>
                entry.access != 'offline' &&
                mediaKind(entry) == NasMediaKind.image &&
                seen.add(entry.id),
          ),
        );
        _cursor = page.cursor == cursor ? null : page.cursor;
        if (target < _images.length) {
          _select(target);
          break;
        }
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(showError(error))));
      }
    } finally {
      if (mounted) setState(() => _findingNext = false);
    }
  }

  void _toggleZoom(TapDownDetails details) {
    if (_transform.value.getMaxScaleOnAxis() > 1.01) {
      _transform.value = Matrix4.identity();
    } else {
      final point = details.localPosition;
      _transform.value = Matrix4.identity()
        ..translateByDouble(-point.dx, -point.dy, 0, 1)
        ..scaleByDouble(2, 2, 1, 1);
    }
  }

  @override
  void dispose() {
    _transform.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: {
      const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
          unawaited(_move(-1)),
      const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
          unawaited(_move(1)),
      const SingleActivator(LogicalKeyboardKey.escape): () =>
          Navigator.of(context).maybePop(),
    },
    child: Focus(
      autofocus: true,
      child: Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.black,
          foregroundColor: Colors.white,
          title: Text(_images[_index].name, overflow: TextOverflow.ellipsis),
        ),
        body: SafeArea(
          child: LayoutBuilder(
            builder: (context, bounds) {
              final pixelRatio = MediaQuery.devicePixelRatioOf(context);
              final decodeWidth = (bounds.maxWidth * pixelRatio * 2)
                  .clamp(1, 4096)
                  .round();
              TapDownDetails? doubleTap;
              return SizedBox.expand(
                child: Listener(
                  key: const ValueKey('image-viewer-surface'),
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: (event) {
                    _pointers.add(event.pointer);
                    _swipeOrigin =
                        _pointers.length == 1 &&
                            _transform.value.getMaxScaleOnAxis() <= 1.01
                        ? event.position
                        : null;
                  },
                  onPointerCancel: (event) {
                    _pointers.remove(event.pointer);
                    _swipeOrigin = null;
                  },
                  onPointerUp: (event) {
                    _pointers.remove(event.pointer);
                    final start = _swipeOrigin;
                    _swipeOrigin = null;
                    if (start == null ||
                        _pointers.isNotEmpty ||
                        _transform.value.getMaxScaleOnAxis() > 1.01) {
                      return;
                    }
                    final delta = event.position - start;
                    if (delta.dx.abs() > max(55, delta.dy.abs() * 1.5)) {
                      unawaited(_move(delta.dx < 0 ? 1 : -1));
                    }
                  },
                  child: FutureBuilder<Uint8List>(
                    key: ObjectKey(_image),
                    future: _image,
                    builder: (context, snapshot) {
                      if (snapshot.hasError) {
                        return _imageError(showError(snapshot.error!));
                      }
                      final bytes = snapshot.data;
                      if (bytes == null) {
                        return const Center(child: CircularProgressIndicator());
                      }
                      return GestureDetector(
                        onDoubleTapDown: (details) => doubleTap = details,
                        onDoubleTap: () {
                          if (doubleTap case final details?) {
                            _toggleZoom(details);
                          }
                        },
                        child: InteractiveViewer(
                          transformationController: _transform,
                          maxScale: 5,
                          child: SizedBox.expand(
                            child: Image.memory(
                              bytes,
                              fit: BoxFit.contain,
                              cacheWidth: decodeWidth,
                              semanticLabel: _images[_index].name,
                              errorBuilder: (_, _, _) =>
                                  _imageError('无法解码此图片。'),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              );
            },
          ),
        ),
        bottomNavigationBar: SafeArea(
          top: false,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              IconButton(
                tooltip: '上一张',
                color: Colors.white,
                disabledColor: Colors.white38,
                onPressed: _index > 0 && !_findingNext ? () => _move(-1) : null,
                icon: const Icon(Icons.chevron_left),
              ),
              ConstrainedBox(
                constraints: const BoxConstraints(minWidth: 85),
                child: Center(
                  heightFactor: 1,
                  child: _findingNext
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Text(
                          '${_index + 1} / ${_images.length}${_cursor == null ? '' : '+'}',
                          style: const TextStyle(color: Colors.white),
                        ),
                ),
              ),
              IconButton(
                tooltip: '下一张',
                color: Colors.white,
                disabledColor: Colors.white38,
                onPressed: _hasNext && !_findingNext ? () => _move(1) : null,
                icon: const Icon(Icons.chevron_right),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _imageError(String message) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            message,
            style: const TextStyle(color: Colors.white),
            textAlign: TextAlign.center,
          ),
          TextButton(
            onPressed: () => _select(_index),
            child: const Text('重新加载'),
          ),
        ],
      ),
    ),
  );
}
