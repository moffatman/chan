import 'dart:ui';

import 'package:chan/services/media.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';

class ThumbnailImageProvider extends ImageProvider<ThumbnailImageProvider> {
	final Uri uri;
	final MediaScan? scan;
	final Map<String, String> headers;
	final String extraCookie;
	final bool deduplicateCookie;
	final double scale;

	ThumbnailImageProvider({
		required this.uri,
		this.scan,
		this.headers = const {},
		this.extraCookie = '',
		this.deduplicateCookie = false,
		this.scale = 1.0
	});

	@override
	ImageStreamCompleter loadImage(ThumbnailImageProvider key, ImageDecoderCallback decode) {
		return MultiFrameImageStreamCompleter(
			codec: () async {
				assert(key == this);
				final conversion = MediaConversion.extractThumbnail(uri, headers: headers, extraCookie: extraCookie, deduplicateCookie: deduplicateCookie);
				Uint8List bytes;
				if (await conversion.getDestination().exists()) {
					bytes = await conversion.getDestination().readAsBytes();
				}
				else {
					conversion.cachedScan = scan;
					final result = await conversion.start();
					bytes = await result.file.readAsBytes();
				}
				return await decode(await ImmutableBuffer.fromUint8List(bytes));
			}(),
			scale: key.scale
		);
	}

	@override
	Future<ThumbnailImageProvider> obtainKey(ImageConfiguration configuration) => SynchronousFuture<ThumbnailImageProvider>(this);

	@override
	bool operator == (Object other) =>
		identical(this, other) ||
		(other is ThumbnailImageProvider) &&
		(other.uri == uri) &&
		mapEquals(other.headers, headers) &&
		(other.extraCookie == extraCookie) &&
		(other.scale == scale);

	@override
	int get hashCode => Object.hash(uri, scale);

	@override
	String toString() => 'ThumbnailImageProvider(uri: $uri, scale; $scale)';
}