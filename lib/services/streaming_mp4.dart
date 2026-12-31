import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:chan/models/attachment.dart';
import 'package:chan/services/cloudflare.dart';
import 'package:chan/services/cookies.dart';
import 'package:chan/services/m3u8.dart';
import 'package:chan/services/media.dart';
import 'package:chan/services/attachment_cache.dart';
import 'package:chan/services/settings.dart';
import 'package:chan/services/soundposts.dart';
import 'package:chan/services/util.dart';
import 'package:chan/sites/imageboard_site.dart';
import 'package:chan/util.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:mime/mime.dart';
import 'package:mutex/mutex.dart';

extension _NullMath on int? {
	int? plus(int other) => this == null ? null : this! + other;
}

abstract class StreamingMP4ConversionResult {
	bool get hasAudio;
}

class StreamingMP4ConversionStream implements StreamingMP4ConversionResult {
	final Uri hlsStream;
	final Future<File> mp4File;
	final ValueListenable<double?> progress;
	@override
	final bool hasAudio;
	const StreamingMP4ConversionStream({
		required this.hlsStream,
		required this.mp4File,
		required this.progress,
		required this.hasAudio
	});
}

class StreamingMP4ConvertedFile implements StreamingMP4ConversionResult {
	final File mp4File;
	const StreamingMP4ConvertedFile(this.mp4File, this.hasAudio);
	@override
	final bool hasAudio;
}

class StreamingMP4ConvertingFile implements StreamingMP4ConversionResult {
	final Future<File> mp4File;
	final ValueListenable<double?> progress;
	@override
	final bool hasAudio;
	const StreamingMP4ConvertingFile({
		required this.mp4File,
		required this.progress,
		required this.hasAudio
	});
}

class CachingDownload {
	final VideoServer _server;
	final String _digest;
	final _CachingFile _transfer;
	bool _disposed = false;

	CachingDownload._(this._server, this._digest, this._transfer) {
		_transfer.users++;
	}

	Uri get url => _server._getUri(_digest, _transfer.uri);
	Future<File> get complete => _transfer.completer.future;

	Future<void> dispose() async {
		if (_disposed) {
			return;
		}
		_disposed = true;
		// Keep the transfer available to new callers until it finishes.
		if (_transfer.users == 1 && !_transfer.completer.isCompleted) {
			try {
				await complete;
			}
			catch (_) {
				// The download failed or was interrupted.
			}
		}
		if (--_transfer.users > 0) {
			return;
		}
		if (_server._caches[_digest] == _transfer) {
			_server._caches.remove(_digest);
			_transfer.dispose();
			final temporary = _server._temporaryFile(_digest);
			if (!_transfer._interrupted && _transfer.file.path == temporary.path) {
				try {
					await temporary.delete();
				}
				on PathNotFoundException {
					// Already purged.
				}
			}
		}
		await Future.wait(_transfer.children.values.map((child) => child.then(
			(download) => download.dispose(),
			onError: (Object _) {} // No handle if the request failed to start.
		)));
	}
}

class _CachingFile extends EasyListenable {
	int users = 0;
	final children = <Uri, Future<CachingDownload>>{};
	final Uri uri;
	final Dio client;
	File file;
	int totalBytes;
	final int statusCode;
	int currentBytes = 0;
	final completer = Completer<File>();
	final lock = Mutex();
	final Map<String, String> headers;
	final String extraCookie;
	CancelToken? _cancelToken;
	bool _interrupted = false;
	final RequestPriority? priority;
	({int fromByte, Uint8List buffer, Map<String, List<String>> headers})? endRange;
	String Function(String)? patchFileAsString;

	_CachingFile({
		required this.uri,
		required this.client,
		required this.file,
		required this.totalBytes,
		required this.statusCode,
		this.headers = const {},
		this.extraCookie = '',
		this.priority,
		this.patchFileAsString
	});

	Future<void> complete(CacheTarget? target) async {
		if (target != null) {
			await lock.protect(() async {
				file = await AttachmentCache.storeDownload(target, file);
			});
		}
		endRange = null;
		completer.complete(file);
	}

	@override
	String toString() => '_CachingFile(file: $file, statusCode: $statusCode, currentBytes: $currentBytes, totalBytes: $totalBytes, headers: $headers, extraCookie: $extraCookie priority: $priority, endRange.fromByte: ${endRange?.fromByte}, patchFileAsString: $patchFileAsString)';
}

typedef _RawRange = ({int start, int? inclusiveEnd});
typedef _Range = ({int start, int inclusiveEnd});

extension _Normalize on _RawRange {
	_Range normalize(int fileLength) => (
		start: start,
		inclusiveEnd: inclusiveEnd ?? (fileLength - 1)
	);
}

class VideoServer {
	static VideoServer? _server;
	final Directory temporaryDirectory;
	final Map<String, CancelToken?> _earlyTokens = {};
	final Map<String, _CachingFile> _caches = {};
	HttpServer? _httpServer;
	bool _stopped = false;
	final bool bufferOutput;
	int port = 0;
	final int insignificantByteThreshold;
	final _lock = Mutex();

	static void initializeStatic(Directory temporaryDirectory, {
		bool bufferOutput = true,
		int insignificantByteThreshold = 80 << 10 // 80 KB
	}) {
		_server = VideoServer(
			temporaryDirectory: temporaryDirectory,
			bufferOutput: bufferOutput,
			insignificantByteThreshold: insignificantByteThreshold
		);
	}

	static void teardownStatic() {
		_server?.dispose();
		_server = null;
	}

	static VideoServer get instance => _server!;

	VideoServer({
		required this.temporaryDirectory,
		required this.bufferOutput,
		required this.insignificantByteThreshold
	});

	static final _bytesRangePattern = RegExp(r'^bytes=(\d+)-(\d+)?$');
	static final _contentRangeHeaderPattern = RegExp(r'^bytes (?:(?:\d+-\d+)|\*)\/(\d+)$');

	static _RawRange? _parseRange(HttpHeaders headers) {
		final match = _bytesRangePattern.firstMatch(headers[HttpHeaders.rangeHeader]?.first ?? '');
		if (match != null) {
			return (start: match.group(1)!.parseInt, inclusiveEnd: match.group(2)?.tryParseInt);
		}
		return null;
	}

	static int? _parseContentRangeTotalLength(Headers headers) {
		return _contentRangeHeaderPattern.firstMatch(headers[HttpHeaders.contentRangeHeader]?.first ?? '')?.group(1)?.tryParseInt;
	}

	Future<void> _serveFile(HttpRequest request, File file) async {
		final fileLength = await file.length();
		request.response.headers.set(
			HttpHeaders.contentTypeHeader,
			lookupMimeType(file.path) ?? lookupMimeType(request.uri.path) ?? 'application/octet-stream'
		);
		request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
		if (request.method == 'HEAD') {
			request.response.contentLength = fileLength;
			await request.response.close();
			return;
		}
		final range = _parseRange(request.headers)?.normalize(fileLength);
		if (range != null) {
			request.response.statusCode = HttpStatus.partialContent;
			request.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes ${range.start}-${range.inclusiveEnd}/$fileLength');
			request.response.contentLength = (range.inclusiveEnd - range.start) + 1;
		}
		else {
			request.response.contentLength = fileLength;
		}
		final fd = file.openRead(range?.start, range?.inclusiveEnd.plus(1));
		await request.response.addStream(fd);
		await request.response.flush();
		await request.response.close();
		try {
			await Future.delayed(const Duration(seconds: 1));
			await fd.drain();
		}
		on FileSystemException {
			// Closed properly, drain wasn't needed
		}
	}

	Future<void> _serveProxy(_CachingFile file, HttpRequest request, int fromByte) async {
		if (file.endRange case final existing? when fromByte >= existing.fromByte) {
			final sublist = existing.buffer.sublist(fromByte - existing.fromByte);
			request.response.statusCode = HttpStatus.partialContent;
			existing.headers.forEach((key, values) {
				request.response.headers.set(key, values.first);
			});
			// Bad content length may have been in existing.headers
			request.response.contentLength = sublist.length;
			request.response.add(sublist);
			await request.response.close();
			return;
		}
		try {
			final upstream = await file.client.getUri(file.uri, options: Options(
				headers: {
					...file.headers,
					HttpHeaders.rangeHeader: 'bytes=$fromByte-'
				},
				extra: {
					// Probably image/video bytes won't work
					kRetryIfCloudflare: true,
					kPriority: file.priority,
					kExtraCookie: file.extraCookie
				},
				responseType: ResponseType.stream
			), cancelToken: file._cancelToken);
			final upstreamResponse = upstream.data as ResponseBody;
			request.response.contentLength = upstream.headers.value(Headers.contentLengthHeader)?.tryParseInt ?? -1;
			request.response.statusCode = upstream.statusCode ?? -1;
			upstreamResponse.headers.forEach((key, values) {
				request.response.headers.set(key, values.first);
			});
			final buffer = BytesBuilder();
			upstreamResponse.stream.listen((chunk) {
				buffer.add(chunk);
				request.response.add(chunk);
			}, onDone: () {
				file.endRange = (fromByte: fromByte, buffer: buffer.takeBytes(), headers: upstreamResponse.headers);
				request.response.close();
			}, onError: (Object e, StackTrace st) {
				request.response.addError(e, st);
				request.response.close();
			});
		}
		on HttpException {
			await request.response.close();
		}
	}

	Future<void> _serveDownloadingFile(HttpRequest request, _CachingFile file) async {
		request.response.bufferOutput = bufferOutput;
		request.response.headers.set(
			HttpHeaders.contentTypeHeader,
			lookupMimeType(request.uri.path) ?? 'application/octet-stream'
		);
		request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
		request.response.statusCode = file.statusCode;
		if (request.method == 'HEAD') {
			request.response.contentLength = file.totalBytes;
			await request.response.close();
			return;
		}
		final parsedRange = _parseRange(request.headers);
		final range = (parsedRange ?? (start: 0, inclusiveEnd: null)).normalize(file.totalBytes);
		if (parsedRange != null) {
			// See ffmpeg http.c about Range header, they always want it, so they request "Range: bytes=0-"
			request.response.statusCode = HttpStatus.partialContent;
			request.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes ${range.start}-${range.inclusiveEnd}/${file.totalBytes}');
		}
		request.response.contentLength = 1 + range.inclusiveEnd - range.start;
		await request.response.flush();
		final handle = await file.lock.protect(() => file.file.open());
		int lastBytes = 0;
		final completer = Completer<void>();
		final lock = Mutex();
		void listener() {
			lock.protect(() async {
				final currentBytes = file.currentBytes;
				if (lastBytes == currentBytes) {
					return;
				}
				if (currentBytes < range.start) {
					lastBytes = currentBytes;
					return;
				}
				if (lastBytes >= range.inclusiveEnd) {
					return;
				}
				final chunkStart = max(lastBytes, range.start);
				final chunkEnd = min(currentBytes, range.inclusiveEnd + 1);
				final chunk = await file.lock.protect(() async {
					await handle.setPosition(chunkStart);
					return await handle.read(chunkEnd - chunkStart);
				});
				request.response.add(chunk);
				//await request.response.flush();
				lastBytes = currentBytes;
				if (currentBytes >= range.inclusiveEnd) {
					completer.complete();
				}
			});
		}
		file.addListener(listener);
		listener();
		try {
			await Future.any([
				completer.future,
				file.completer.future,
				request.response.done
			]);
		}
		on IOException {
			// Something went wrong
		}
		finally {
			await lock.protect(() async {
				await file.lock.protect(() async {
					file.removeListener(listener);
					await handle.close();
				});
				try {
					await request.response.flush();
					await request.response.close();
				}
				on IOException {
					// We might be closing the stream prematurely
				}
			});
		}
	}

	File _temporaryFile(String digest) => temporaryDirectory.file(digest);

	File? optimisticallyGetFile(Uri uri) {
		final digest = _encodeDigest(uri);
		if (_caches[digest]?.completer.isCompleted == false) {
			return null;
		}
		if (_caches[digest] == null && _earlyTokens.containsKey(digest)) {
			return null;
		}
		return _caches[digest]?.file ?? _temporaryFile(digest);
	}
	Future<Uri> optimisticallyGetCachingUrl(Uri uri) async {
		// Make sure port is assigned
		await ensureRunning();
		return _getUri(_encodeDigest(uri), uri);
	}

	Future<void> _handleRequest(HttpRequest request) async {
		request.response.persistentConnection = request.persistentConnection;
		request.response.headers.set(HttpHeaders.connectionHeader, 'keep-alive');
		if (request.method != 'HEAD' && request.method != 'GET') {
			request.response.statusCode = 405;
			await request.response.close();
			return;
		}
		if (request.uri.pathSegments.length > 1 && request.uri.pathSegments.tryFirst == 'digest') {
			if (request.uri.pathSegments.length < 3) {
				request.response.statusCode = 404;
				await request.response.close();
				return;
			}
			final rootDigest = request.uri.pathSegments[1];
			final root = _caches[rootDigest];
			if (root == null) {
				request.response.statusCode = 404;
				await request.response.close();
				return;
			}
			final subpath = request.uri.pathSegments.sublist(2).join('/');
			final _CachingFile download;
			if (subpath.startsWith(_kRootUriName)) {
				// This is the root file
				download = root;
			}
			else {
				// The subpath is a sibling file to the root
				final subUri = root.uri.resolve('./$subpath');
				try {
					final child = await (root.children[subUri] ??= startCachingDownload(
						client: root.client,
						uri: subUri,
						headers: root.headers,
						extraCookie: root.extraCookie,
						priority: root.priority
					));
					download = child._transfer;
				}
				on Exception {
					root.children.remove(subUri);
					// Something went wrong starting the download
					request.response.statusCode = 502;
					await request.response.close();
					return;
				}
			}
			if (download.patchFileAsString != null) {
				// Wait for patch to apply
				await _serveFile(request, await download.completer.future);
			}
			else if (!download.completer.isCompleted) {
				// File is still downloading
				final range = _parseRange(request.headers);
				if (range != null && range.start > (download.currentBytes + insignificantByteThreshold) && range.inclusiveEnd == null) {
					// This is likely a request for the end of the file
					// Serve it in parallel to allow playback to start
					await _serveProxy(download, request, range.start);
				}
				else {
					// Join and wait for the main download
					await _serveDownloadingFile(request, download);
				}
			}
			else if (await download.file.exists()) {
				// File exists, just stream it
				await _serveFile(request, download.file);
			}
			else {
				// Unrecognized digest
				request.response.statusCode = 404;
				await request.response.close();
			}
		}
		else {
			final file = File('${temporaryDirectory.path}${Uri.decodeFull(request.uri.path)}');
			if (!await file.exists() || !file.parent.path.startsWith(temporaryDirectory.path)) {
				request.response.statusCode = 404;
				await request.response.close();
				return;
			}
			await _serveFile(request, file);
		}
	}

	static String _encodeDigest(Uri uri, [CacheTarget? target]) {
		final identity = target == null ? uri.toString() : '${target.threadKey}/${target.filename}';
		// This is also a filename, so use hex for case-insensitive filesystems.
		return md5.convert(utf8.encode(identity)).toString();
	}

	Future<_CachingFile> _startCaching(Dio client, Uri uri, Map<String, String> headers, String extraCookie, {
		CacheTarget? target,
		required bool force,
		required bool interruptible,
		RequestPriority? priority,
		String Function(String)? patchFileAsString
	}) async {
		final digest = _encodeDigest(uri, target);
		final file = _temporaryFile(digest);
		final stat = await file.stat();
		_CachingFile? cachingFile0;
		final interruptibleToken = interruptible ? CancelToken() : null;
		_earlyTokens[digest] = interruptibleToken;
		try {
			if (stat.type == FileSystemEntityType.file) {
				// First HEAD, to see if we have the right size file cached
				final headResponse = await client.headUri(uri, options: Options(
					headers: headers,
					extra: {
						kExtraCookie: extraCookie,
						kPriority: priority
					}
				), cancelToken: interruptibleToken);
				if ((headResponse.statusCode ?? 500) >= 400) {
					throw HTTPStatusException.fromResponse(headResponse);
				}
				cachingFile0 = _CachingFile(
					uri: uri,
					client: client,
					file: file,
					totalBytes: headResponse.headers.value(Headers.contentLengthHeader)?.tryParseInt ?? -1,
					statusCode: headResponse.statusCode ?? -1,
					headers: headers,
					extraCookie: extraCookie,
					priority: priority,
					patchFileAsString: patchFileAsString
				);
				if (!force && stat.size == cachingFile0.totalBytes && !uri.path.endsWith('m3u8')) {
					// File is already downloaded and filesize matches
					cachingFile0.currentBytes = cachingFile0.totalBytes;
					await cachingFile0.complete(target);
					return cachingFile0;
				}
				if (interruptible && !force && !uri.path.endsWith('m3u8')) {
					cachingFile0.currentBytes = stat.size;
				}
				else {
					// Corrupt file
					await file.delete();
				}
			}
			// Now GET the file for real
			final options = Options(
				headers: {
					...headers,
					if ((cachingFile0?.currentBytes ?? 0) != 0)
						HttpHeaders.rangeHeader: 'bytes=${cachingFile0?.currentBytes}-'
				},
				extra: {
					// Probably image/video bytes won't work
					kRetryIfCloudflare: true,
					kPriority: priority,
					kExtraCookie: extraCookie
				},
				responseType: ResponseType.stream,
				validateStatus: (x) => true
			);
			Response response = await client.getUri(uri, options: options, cancelToken: interruptibleToken);
			if (response.statusCode == HttpStatus.ok && options.headers?.containsKey(HttpHeaders.rangeHeader) == true) {
				// The origin ignored the range and sent the entire file.
				cachingFile0 = null;
			}
			if (response.statusCode == HttpStatus.requestedRangeNotSatisfiable && (options.headers?.containsKey(HttpHeaders.rangeHeader) ?? false)) {
				(response.data as ResponseBody).stream.drain(); // throw it away
				// Catbox will return contentLength: 0 for HEAD, but we can get real length here
				final contentLength = _parseContentRangeTotalLength(response.headers);
				if (!force && stat.size == contentLength && !uri.path.endsWith('m3u8') && cachingFile0 != null) {
					// File is already downloaded and filesize matches
					cachingFile0.totalBytes = stat.size; // totalBytes was probably zero, correct it
					cachingFile0.currentBytes = cachingFile0.totalBytes;
					await cachingFile0.complete(target);
					return cachingFile0;
				}
				// Try again without initialRange, discarding current data, server doesn't support it
				cachingFile0 = null;
				await file.delete();
				options.headers?.remove(HttpHeaders.rangeHeader);
				response = await client.getUri(uri, options: options, cancelToken: interruptibleToken);
			}
			if ((response.statusCode ?? 500) >= 400) {
				(response.data as ResponseBody).stream.drain(); // throw it away
				throw HTTPStatusException.fromResponse(response);
			}
			final totalBytes = response.headers.value(Headers.contentLengthHeader)?.tryParseInt ?? -1;
			final cachingFile = cachingFile0 ?? _CachingFile(
				uri: uri,
				client: client,
				file: file,
				totalBytes: totalBytes,
				statusCode: response.statusCode ?? -1,
				headers: headers,
				extraCookie: extraCookie,
				priority: priority,
				patchFileAsString: patchFileAsString
			);
			// cachingFile0 may have bad totalBytes from catbox HEAD (always returns 0)
			// Also, we need to add the initial bytes to the range bytes
			cachingFile.totalBytes = cachingFile.currentBytes + totalBytes;
			cachingFile._cancelToken = interruptibleToken;
			if (!file.existsSync()) {
				await file.create(recursive: true);
			}
			final handle = await file.open(mode:cachingFile.currentBytes == 0 ? FileMode.writeOnly : FileMode.writeOnlyAppend);
			() async {
				try {
					final minChunkSize = bufferOutput ? 64 * 1024 : 0; // 64 KB
					final buffer = BytesBuilder();
					Future<void> flush() => cachingFile.lock.protect(() async {
						final chunk = buffer.takeBytes();
						await handle.writeFrom(chunk);
						await handle.flush();
						cachingFile.currentBytes += chunk.length;
						cachingFile.didUpdate();
					});
					await for (final chunk in (response.data as ResponseBody).stream) {
						buffer.add(chunk);
						if (buffer.length > minChunkSize) {
							await flush();
							if (cachingFile.endRange case final existing? when cachingFile.currentBytes >= existing.fromByte) {
								final sublist = existing.buffer.sublist(cachingFile.currentBytes - existing.fromByte);
								buffer.add(sublist);
								// Cancel rest of download
								interruptibleToken?.cancel();
								break;
							}
						}
					}
					if (buffer.isNotEmpty) {
						await flush();
					}
					await handle.close();
					cachingFile._cancelToken = null;
					if (cachingFile.patchFileAsString case final patch?) {
						try {
							final unpatched = await file.readAsString();
							final patched = patch(unpatched);
							await file.writeAsString(patched, flush: true);
							final newState = await file.stat();
							cachingFile.currentBytes = newState.size;
							cachingFile.totalBytes = newState.size;
							cachingFile.endRange = null;
						}
						catch (e, st) {
							Future.error(e, st); // Crashlytics
						}
					}
					await cachingFile.complete(target);
				}
				catch (e, st) {
					cachingFile._cancelToken = null;
					try {
						await handle.close();
						if (!cachingFile._interrupted) {
							await file.delete();
						}
					}
					on PathNotFoundException {
						// Already purged.
					}
					finally {
						cachingFile.completer.completeError(e, st);
					}
				}
			}();
			if (uri.path.endsWith('m3u8')) {
				// contentLength is not trustworthy for some reason...
				await cachingFile.completer.future;
				cachingFile.totalBytes = cachingFile.currentBytes;
			}
			return cachingFile;
		}
		finally {
			_earlyTokens.remove(digest);
		}
	}

	Future<CachingDownload> startCachingDownload({
		CacheTarget? target,
		Dio? client,
		RequestPriority? priority,
		required Uri uri,
		Map<String, String> headers = const {},
		String extraCookie = '',
		void Function(File file)? onCached,
		void Function(int currentBytes, int totalBytes)? onProgressChanged,
		bool force = false,
		bool interruptible = false,
		String Function(String)? patchFileAsString
	}) async {
		await ensureRunning();
		final digest = _encodeDigest(uri, target);
		return runEphemerallyLocked(digest, (_) async {
			if (_caches[digest] case final previous? when previous._interrupted) {
				try {
					await previous.completer.future;
				}
				catch (_) {
					// Resume from the bytes that were written.
				}
				_caches.remove(digest)?.dispose();
			}
			final existing = _caches[digest];
			if (existing != null && existing.completer.isCompleted && (force || !existing.file.existsSync())) {
				_caches.remove(digest)?.dispose();
			}
			final cachingFile = _caches[digest] ??= await _startCaching(
				client ?? Settings.instance.client, uri, headers, extraCookie,
				target: target, force: force, interruptible: interruptible, priority: priority,
				patchFileAsString: patchFileAsString
			);
			final download = CachingDownload._(this, digest, cachingFile);
			if (onProgressChanged == null && onCached == null) {
				// HTTP-only consumers may never await the file.
				download.complete.ignore();
				return download;
			}
			void listener() {
				onProgressChanged?.call(cachingFile.currentBytes, cachingFile.totalBytes);
			}
			cachingFile.addListener(listener);
			unawaited(() async {
				try {
					final file = await cachingFile.completer.future;
					onCached?.call(file);
				}
				on HttpException {
					// Something went wrong
				}
				on DioError catch (e) {
					if (!CancelToken.isCancel(e)) {
						rethrow;
					}
				}
				finally {
					cachingFile.removeListener(listener);
				}
			}());
			return download;
		});
	}

	Future<void> interruptEarlyDownloadFromUri(Uri? uri, {CacheTarget? target}) async {
		if (uri == null) {
			return;
		}
		_earlyTokens[_encodeDigest(uri, target)]?.cancel();
	}

	Future<void> interruptOngoingDownloadFromUri(Uri url, {CacheTarget? target}) async {
		final digest = _encodeDigest(url, target);
		_earlyTokens[digest]?.cancel();
		final cachingFile = _caches[digest];
		if (cachingFile == null || cachingFile._cancelToken == null || cachingFile.users > 1) {
			// Not interruptible
			return;
		}
		if (cachingFile.totalBytes - cachingFile.currentBytes < insignificantByteThreshold) {
			// Just let it finish
			return;
		}
		cachingFile._interrupted = true;
		cachingFile._cancelToken?.cancel();
	}

	static const _kRootUriName = '__chanceroot';

	Uri _getUri(String digest, Uri uri) {
		final ext = FileExtension.getExtensionWithDot(uri.path) ?? '';
		return Uri.http('${InternetAddress.loopbackIPv4.address}:$port', '/digest/$digest/$_kRootUriName$ext');
	}

	Future<void> ensureRunning() => _lock.protect(() async {
		if (_httpServer == null) {
			final h = _httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, port, shared: true);
			port = h.port;
			h.listen(_handleRequest, cancelOnError: false, onDone: () => _lock.protect(() async {
				if (h == _httpServer) {
					_httpServer = null;
					if (!_stopped) {
						Future.microtask(ensureRunning);
					}
				}
			}));
		}
	});

	Future<void> restartIfRunning() => _lock.protect(() async {
		final h = _httpServer;
		if (h != null) {
			try {
				await h.close().timeout(const Duration(seconds: 1));
			}
			on TimeoutException {
				await h.close(force: true);
			}
		}
	});

	void dispose() {
		_stopped = true;
		for (final file in _caches.values) {
			file.dispose();
		}
		_httpServer?.close();
		_httpServer = null;
	}
}

class StreamingMP4Conversion {
	static bool _useWebm(Attachment a) => a.soundSource != null &&
		(a.type == AttachmentType.image || a.type == AttachmentType.webm);

	static CacheTarget? target(String? imageboardKey, Attachment attachment) {
		if (attachment.type.isNonMedia) {
			return null;
		}
		// Reddit HLS playlists are also marked as MP4.
		final isPlaylist = attachment.type.usesVideoPlayer && Uri.tryParse(attachment.url)?.path.endsWith('.m3u8') == true;
		if (attachment.type != AttachmentType.webm && attachment.soundSource == null && !isPlaylist) {
			return null;
		}
		return AttachmentCache.target(
			imageboardKey,
			attachment,
			_useWebm(attachment) ? AttachmentRepresentation.convertedWebm : AttachmentRepresentation.convertedMp4
		);
	}

	final Dio client;
	final Uri inputFile;
	final Map<String, String> headers;
	final String extraCookie;
	final bool deduplicateCookie;
	final SoundSource? soundSource;

	MediaConversion? _conversion;
	MediaConversion? _joinedConversion;
	CachingDownload? _playlistDownload;
	Directory? _conversionDirectory;
	Future<File>? _convertedFile;
	bool _disposed = false;

	StreamingMP4Conversion(this.client, this.inputFile, {
		required this.headers,
		required this.extraCookie,
		required this.deduplicateCookie,
		this.soundSource
	});

	Future<bool> _areThereTwoTSFiles(Directory parent) async {
		return await parent.list().where((c) => c.path.endsWith('.ts')).length > 2;
	}

	Future<void> _waitForTwoTSFiles(Directory parent) async {
		int times = 0;
		while (times < 300) {
			if (await _areThereTwoTSFiles(parent)) {
				// At least two ts files created
				break;
			}
			await Future.delayed(const Duration(milliseconds: 150));
			times++;
		}
	}

	Future<StreamingMP4ConversionResult> start(Attachment attachment, {
		CacheTarget? target,
		MediaScan? inputScan,
		bool force = false
	}) async {
		Future<File> cacheConversionResult(MediaConversionResult result) async {
			if (_disposed || target == null || !AttachmentCache.initialized) {
				return result.file;
			}
			return AttachmentCache.storeDownload(target, result.file);
		}

		final directory = await VideoServer.instance.temporaryDirectory.createTemp();
		if (_disposed) {
			await directory.delete(recursive: true);
			throw const MediaConversionCancelledException();
		}
		_conversionDirectory = directory;
		final inputExtension = inputFile.path.afterLast('.').toLowerCase();
		final convertToWebm = soundSource != null && _useWebm(attachment);
		if (convertToWebm && (attachment.isGif || inputExtension == 'gif')) {
			// Two stages, to avoid network + performance hit of ffmpeg looping unconvered input gif
			final conversion1 = _conversion = MediaConversion.toWebm(
				inputFile,
				headers: headers,
				extraCookie: extraCookie,
				stripAudio: false,
				targetBitrate: 400000
			)..outputFile = directory.file('video.webm');
			final conversion2 = _joinedConversion = MediaConversion.toWebm(
				conversion1.getDestination().uri,
				soundSource: soundSource,
				stripAudio: false,
				copyStreams: true
			)..outputFile = directory.file('combined.webm');
			return StreamingMP4ConvertingFile(
				mp4File: _convertedFile = conversion1.start().then((r) async {
					if (_disposed) {
						throw const MediaConversionCancelledException();
					}
					return cacheConversionResult(await conversion2.start());
				}),
				hasAudio: true,
				progress: CombiningValueListenable(
					children: [conversion1.progress, conversion2.progress],
					combine: (progresses) {
						if (progresses.every((p) => p == null)) {
							return null;
						}
						return progresses.fold<double>(0, (t, v) => t + ((v ?? 0) / progresses.length));
					}
				)
			);
		}
		else if (convertToWebm) {
			final conversion = _conversion = MediaConversion.toWebm(
				inputFile,
				headers: headers,
				extraCookie: extraCookie,
				deduplicateCookie: deduplicateCookie,
				soundSource: soundSource,
				stripAudio: false,
				copyStreams: inputExtension == 'webm'
			)..outputFile = directory.file('video.webm');
			return StreamingMP4ConvertingFile(
				mp4File: _convertedFile = conversion.start().then(cacheConversionResult),
				hasAudio: true,
				progress: conversion.progress
			);
		}
		MediaConversion convertPlaylistToMp4(Uri playlist) => _joinedConversion = MediaConversion.toMp4(playlist, copyStreams: true)
			..outputFile = directory.file('video.mp4');

		if (inputExtension == 'm3u8' && soundSource == null) {
			final download = await VideoServer.instance.startCachingDownload(
				client: client,
				uri: inputFile,
				headers: headers,
				force: force,
				patchFileAsString: trimM3u8
			);
			if (_disposed) {
				await download.dispose();
				throw const MediaConversionCancelledException();
			}
			_playlistDownload = download;
			final bouncedUri = download.url;
			final conversion = convertPlaylistToMp4(bouncedUri);
			return StreamingMP4ConversionStream(
				hlsStream: bouncedUri,
				mp4File: _convertedFile = conversion.start().then(cacheConversionResult),
				progress: conversion.progress,
				hasAudio: true, // assumption
			);
		}
		final playlist = directory.file('stream.m3u8');
		final streamingConversion = _conversion = MediaConversion.toHLS(
			inputFile,
			headers: headers,
			extraCookie: extraCookie,
			deduplicateCookie: deduplicateCookie,
			soundSource: soundSource,
			copyStreams: inputExtension == 'm3u8' || (soundSource != null && inputExtension == 'mp4')
		)
			..cachedScan = inputScan
			..outputFile = playlist;
		final streamingConversionFuture = streamingConversion.start();
		final convertedFile = _convertedFile = streamingConversionFuture.then((result) {
			if (_disposed) {
				throw const MediaConversionCancelledException();
			}
			return convertPlaylistToMp4(result.file.uri).start();
		}).then(cacheConversionResult);
		convertedFile.ignore();
		await Future.any([
			_waitForTwoTSFiles(directory),
			streamingConversionFuture
		]);
		if (await _areThereTwoTSFiles(directory)) {
			await Future.delayed(const Duration(milliseconds: 50));
			await VideoServer.instance.ensureRunning();
			return StreamingMP4ConversionStream(
				hlsStream: Uri(
					scheme: 'http',
					host: 'localhost',
					port: VideoServer.instance.port,
					pathSegments: [directory.basename, playlist.basename]
				),
				progress: streamingConversion.progress,
				mp4File: convertedFile,
				hasAudio: soundSource != null || (streamingConversion.cachedScan?.hasAudio ?? false)
			);
		}
		else {
			// Better to just wait and return the mp4
			final file = await convertedFile;
			return StreamingMP4ConvertedFile(file, soundSource != null || (streamingConversion.cachedScan?.hasAudio ?? false));
		}
	}

	Future<void> dispose() async {
		if (_disposed) {
			return;
		}
		_disposed = true;
		try {
			await Future.wait([
				for (final conversion in [_conversion, _joinedConversion])
					if (conversion != null)
						conversion.cancel()
			]);
			await _convertedFile;
		}
		catch (_) {
			// The conversion was cancelled or failed.
		}
		finally {
			await _playlistDownload?.dispose();
			if (_conversionDirectory case final directory?) {
				try {
					await directory.delete(recursive: true);
				}
				on PathNotFoundException {
					// Already removed.
				}
			}
		}
	}
}
