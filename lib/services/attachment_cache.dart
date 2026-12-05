import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:chan/models/attachment.dart';
import 'package:chan/services/media.dart';
import 'package:chan/services/persistence.dart';
import 'package:chan/services/streaming_mp4.dart';
import 'package:chan/services/util.dart';
import 'package:chan/util.dart';
import 'package:crypto/crypto.dart';
import 'package:extended_image_library/extended_image_library.dart';

class AttachmentCache {
	static final _streamController = StreamController<(Attachment, Object)>.broadcast();
	static Stream<(Attachment, Object)> get stream => _streamController.stream;
	static onCached(Attachment attachment, Object source) {
		_streamController.add((attachment, source));
	}

	static File _permanentFileForUrl(String url) {
		return Persistence.permanentAttachmentsDirectory.file(base64Url.encode(md5.convert(utf8.encode(url)).bytes));
	}

	/// Copy an already-cached temp file for [attachment] into the permanent
	/// store (documents directory), so it survives OS-level temp cleaning.
	static Future<File?> cachePermanently(Attachment attachment) async {
		final source = await optimisticallyFindFile(attachment, permanentOnly: false);
		if (source == null) {
			return null;
		}
		final destination = _permanentFileForUrl(attachment.url);
		if (source.path == destination.path) {
			return destination;
		}
		try {
			if (!await destination.exists()) {
				await destination.parent.create(recursive: true);
				await source.copy(destination.path);
			}
			// Also keep the thumbnail permanently if it is cached
			if (attachment.thumbnailUrl.isNotEmpty) {
				final thumbSource = await getCachedImageFile(attachment.thumbnailUrl);
				final thumbDestination = _permanentFileForUrl(attachment.thumbnailUrl);
				if (thumbSource != null && thumbSource.path != thumbDestination.path && !await thumbDestination.exists()) {
					await thumbDestination.parent.create(recursive: true);
					await thumbSource.copy(thumbDestination.path);
				}
			}
			return destination;
		}
		catch (e, st) {
			Future.error(e, st);
			return null;
		}
	}

	/// Check the permanent store for the file corresponding to [url].
	static File? findPermanentFile(String url) {
		final file = _permanentFileForUrl(url);
		if (file.existsSync()) {
			return file;
		}
		return null;
	}

	static Future<File?> optimisticallyFindFile(Attachment attachment, {bool permanentOnly = false}) async {
		if (attachment.type == AttachmentType.pdf || attachment.type == AttachmentType.url) {
			// Not cacheable
			return null;
		}
		if (permanentOnly) {
			return findPermanentFile(attachment.url);
		}
		if (attachment.type == AttachmentType.image) {
			return await getCachedImageFile(attachment.url) ?? findPermanentFile(attachment.url);
		}
		final uri = Uri.parse(attachment.url);
		final isM3u8 = uri.path.afterLast('.').toLowerCase() == 'm3u8';
		if (attachment.type == AttachmentType.webm || isM3u8) {
			final conversion = MediaConversion.toMp4(uri);
			final file = conversion.getDestination();
			if (await file.exists()) {
				return file;
			}
			final permanent = findPermanentFile(attachment.url);
			if (permanent != null) {
				return permanent;
			}
			if (isM3u8) {
				// If we don't have the converted file, the m3u8 alone is useless
				return null;
			}
			// Fall through in case WEBM is directly playing
		}
		final file = VideoServer.instance.optimisticallyGetFile(uri);
		if (file != null && await file.exists()) {
			return file;
		}
		return findPermanentFile(attachment.url);
	}
}
