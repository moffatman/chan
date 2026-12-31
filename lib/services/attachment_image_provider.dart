import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:chan/models/attachment.dart';
import 'package:chan/services/attachment_cache.dart';
import 'package:chan/services/cloudflare.dart';
import 'package:chan/sites/imageboard_site.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/widgets.dart';

class AttachmentImageProvider extends ImageProvider<AttachmentImageProvider> {
	final CacheTarget target;
	final Uri url;
	final Dio client;
	late final Map<String, String> headers;
	final RequestPriority priority;

	AttachmentImageProvider(Attachment attachment, ImageboardSite site, {
		Uri? source,
		this.priority = RequestPriority.cosmetic
	}) : target = AttachmentCache.target(site.imageboard?.key, attachment),
	     client = site.client,
	     url = source ?? Uri.parse(attachment.url) {
		headers = site.getHeaders(attachment, url);
	}

	Future<File> ensureFile({
		bool refresh = false,
		StreamController<ImageChunkEvent>? chunkEvents
	}) {
		return AttachmentCache.imageFile(
			target,
			() => _download(chunkEvents),
			refresh: refresh
		);
	}

	@override
	Future<AttachmentImageProvider> obtainKey(ImageConfiguration configuration) => SynchronousFuture(this);

	@override
	ImageStreamCompleter loadImage(AttachmentImageProvider key, ImageDecoderCallback decode) {
		final chunkEvents = StreamController<ImageChunkEvent>();
		return MultiFrameImageStreamCompleter(
			codec: key._decodeFile(decode, chunkEvents),
			scale: 1.0,
			chunkEvents: chunkEvents.stream,
			debugLabel: key.url.toString()
		);
	}

	Future<ui.Codec> _decodeFile(ImageDecoderCallback decode, StreamController<ImageChunkEvent> chunkEvents) async {
		try {
			final file = await ensureFile(chunkEvents: chunkEvents);
			return await decode(await ui.ImmutableBuffer.fromFilePath(file.path));
		}
		finally {
			unawaited(chunkEvents.close());
		}
	}

	@override
	bool operator == (Object other) =>
		identical(this, other) ||
		other is AttachmentImageProvider &&
		other.client == client &&
		other.url == url &&
		other.target == target;

	@override
	int get hashCode => Object.hash(client, url, target);

	Future<Uint8List> _download(StreamController<ImageChunkEvent>? chunkEvents) async {
		final resolved = Uri.base.resolveUri(url);
		final response = await client.getUri(
			resolved,
			options: Options(
				responseType: ResponseType.bytes,
				headers: headers,
				extra: {
					kPriority: priority,
					kRetryIfCloudflare: true
				}
			),
			onReceiveProgress: chunkEvents == null ? null : (count, total) {
				chunkEvents.add(ImageChunkEvent(
					cumulativeBytesLoaded: count,
					expectedTotalBytes: total > 0 ? total : null
				));
			}
		);
		final bytes = response.data as List<int>;
		if (bytes.isEmpty) {
			throw StateError('NetworkImage is empty file: $resolved');
		}
		return Uint8List.fromList(bytes);
	}
}
