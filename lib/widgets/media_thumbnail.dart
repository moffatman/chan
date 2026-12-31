import 'package:chan/services/media.dart';
import 'package:chan/services/settings.dart';
import 'package:chan/util.dart';
import 'package:chan/widgets/thumbnail_image_provider.dart';
import 'package:chan/widgets/widget_decoration.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

class MediaThumbnail extends StatefulWidget {
	final Uri uri;
	final MediaScan? scan;
	final ValueChanged<MediaScan>? onScan;
	final Map<String, String> headers;
	final String extraCookie;
	final bool deduplicateCookie;
	final BoxFit? fit;
	final double? fontSize;
	const MediaThumbnail({
		required this.uri,
		this.scan,
		this.onScan,
		this.headers = const {},
		this.extraCookie = '',
		this.deduplicateCookie = false,
		this.fit,
		this.fontSize,
		Key? key
	}) : super(key: key);

	@override
	createState() => _MediaThumbnailState();
}

class _MediaThumbnailState extends State<MediaThumbnail> {
	MediaScan? scan;

	String get ext => widget.uri.path.afterLast('.').toLowerCase();

	bool get isVideo => {
		'webm', 'mp4', 'mov', 'm4v', 'mkv', 'mpeg', 'avi', '3gp', 'm2ts'
	}.contains(ext);

	Future<void> _scan() async {
		scan = widget.scan;
		if (scan == null && isVideo) {
			final uri = widget.uri;
			final result = await MediaScan.scan(uri, headers: widget.headers, extraCookie: widget.extraCookie, deduplicateCookie: widget.deduplicateCookie);
			if (mounted && widget.uri == uri && widget.scan == null) {
				setState(() => scan = result);
				widget.onScan?.call(result);
			}
		}
	}

	@override
	void initState() {
		super.initState();
		_scan();
	}

	@override
	void didUpdateWidget(MediaThumbnail old) {
		super.didUpdateWidget(old);
		if (widget.uri != old.uri || widget.scan != old.scan) {
			_scan();
		}
	}

	@override
	Widget build(BuildContext context) {
		return LayoutBuilder(
			builder: (context, constraints) {
				Widget? label;
				if (scan?.duration case final duration?) {
					final minutes = duration.inMinutes;
					final seconds = duration.inSeconds - (minutes * 60);
					if ((seconds + minutes) > 0) {
						label = Text('${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}', style: TextStyle(fontSize: widget.fontSize));
						if (Settings.instance.materialStyle) {
							label = Material(
								type: MaterialType.transparency,
								child: label
							);
						}
					}
				}
				final image = Image(
					image: ThumbnailImageProvider(
						uri: widget.uri,
						scan: scan,
						headers: widget.headers,
						extraCookie: widget.extraCookie,
						deduplicateCookie: widget.deduplicateCookie
					),
					loadingBuilder: (context, child, progress) =>
						progress == null ? child :
						const Center(
							child: CircularProgressIndicator.adaptive()
						),
					errorBuilder: (context, e, st) {
						Future.error(e, st); // crashlytics
						return const Icon(CupertinoIcons.question_square);
					},
					fit: widget.fit
				);
				if ((isVideo) && constraints.maxWidth > 50 && constraints.maxHeight > 50) {
					return WidgetDecoration(
						position: DecorationPosition.foreground,
						decoration: label != null ? Align(
							alignment: Alignment.bottomRight,
							child: Container(
								decoration: const BoxDecoration(
									borderRadius: BorderRadius.only(topLeft: Radius.circular(4)),
									color: Colors.black54
								),
								padding: const EdgeInsets.only(left: 4, top: 4, right: 2, bottom: 2),
								child: label
							)
						) : null,
						child: image
					);
				}
				else {
					return image;
				}
			}
		);
	}
}
