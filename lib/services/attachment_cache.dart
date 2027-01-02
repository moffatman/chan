import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:chan/models/attachment.dart';
import 'package:chan/models/thread.dart';
import 'package:chan/services/imageboard.dart';
import 'package:chan/services/persistence.dart';
import 'package:chan/services/settings.dart';
import 'package:chan/services/soundposts.dart';
import 'package:chan/services/streaming_mp4.dart';
import 'package:chan/services/util.dart';
import 'package:chan/sites/imageboard_site.dart';
import 'package:chan/util.dart';
import 'package:chan/widgets/attachment_viewer.dart';
import 'package:crypto/crypto.dart';
import 'package:extended_image_library/extended_image_library.dart' show getCachedImageFile;
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

enum AttachmentRepresentation {
	original,
	convertedMp4,
	convertedWebm
}

typedef CacheTarget = ({String? threadKey, String filename});
typedef PreloadError = ({PersistentThreadState state, Object? firstError, int failures, int skipped});

typedef _MissingMedia = ({String? original, String? converted, String? thumbnail});

class AttachmentCache {
	static const folder = 'attachments';
	static const otherFolder = 'other';
	static bool initialized = false;
	static final _imageLocks = EphemeralLockOwner<CacheTarget>();
	static final temporaryBytes = ValueNotifier(0);
	static int get _limitBytes => Settings.instance.automaticCacheClearMB * kMB;
	static final _cached = StreamController<CacheTarget>.broadcast();
	static Stream<CacheTarget> get cached => _cached.stream;

	static Directory get temporary => Persistence.temporaryDirectory.dir(folder);
	static Directory get offline => Persistence.documentsDirectory.dir(folder);

	// Each thread is evicted as a directory. Files without a thread are independent.
	static Stream<FileSystemEntity> _cacheEntries(Directory root, {bool threadsOnly = false}) async* {
		await for (final site in root.list(followLinks: false)) {
			if (site is! Directory) {
				continue;
			}
			if (site.basename == otherFolder) {
				if (!threadsOnly) {
					yield* site.list(recursive: true, followLinks: false).where((e) => e is File);
				}
				continue;
			}
			await for (final board in site.list(followLinks: false)) {
				if (board is Directory) {
					yield* board.list(followLinks: false);
				}
			}
		}
	}

	static Future<void> initialize() async {
		await temporary.create(recursive: true);
		await offline.create(recursive: true);
		// Temporary links are removed during the startup trim.
		await for (final entry in _cacheEntries(offline, threadsOnly: true)) {
			if (entry is Link) {
				await entry.delete();
			}
		}
		if (!initialized) {
			final settings = Settings.instance;
			int days = settings.automaticCacheClearDays;
			int limitMB = settings.automaticCacheClearMB;
			settings.addListener(() {
				final smallerLimit = settings.automaticCacheClearMB > 0 && (limitMB < 0 || settings.automaticCacheClearMB < limitMB);
				final shorterAge = settings.automaticCacheClearDays < days;
				days = settings.automaticCacheClearDays;
				limitMB = settings.automaticCacheClearMB;
				if (shorterAge || (smallerLimit && temporaryBytes.value > _limitBytes)) {
					unawaited(trim());
				}
			});
			initialized = true;
		}
	}

	static Future<void> moveThreadMedia(PersistentThreadState state, {required bool keepOffline}) async {
		final Directory source;
		final Directory target;
		if (keepOffline) {
			source = temporary.dir(state.boxKey);
			target = offline.dir(state.boxKey);
		}
		else {
			source = offline.dir(state.boxKey);
			target = temporary.dir(state.boxKey);
		}
		final alias = Link(target.path);
		if (await alias.exists()) {
			await alias.delete();
		}
		if (await FileSystemEntity.type(source.path, followLinks: false) != FileSystemEntityType.directory) {
			return;
		}
		final size = keepOffline ? (await _diskUsage(source)).size : 0;
		await target.parent.create(recursive: true);
		await source.rename(target.path);
		// Existing viewers can reopen the path they received before the move.
		try {
			await Link(source.path).create(target.path);
		}
		on FileSystemException catch (e) {
			print('Could not link $source to $target: $e');
		}
		if (keepOffline) {
			temporaryBytes.value = max(0, temporaryBytes.value - size);
		}
		else {
			try {
				final thumbs = target.dir('thumbs');
				if (await thumbs.exists()) {
					await thumbs.delete(recursive: true);
					_preloads[state]?._cached.removeWhere((filename) => filename.startsWith('thumbs/'));
				}
				_addTemporaryBytes((await _diskUsage(target)).size);
			}
			on FileSystemException catch (e) {
				// The move already succeeded. Recount the temporary files.
				print('Could not clean up $target: $e');
				unawaited(trim());
			}
		}
	}

	static final _link = DynamicLibrary.process().lookupFunction<Int32 Function(Pointer<Utf8>, Pointer<Utf8>), int Function(Pointer<Utf8>, Pointer<Utf8>)>('link');

	static Future<void> storeSavedFile(SavedAttachment saved, File source) async {
		final target = saved.file;
		if (await target.exists()) {
			if (await FileSystemEntity.identical(source.path, target.path)) {
				return;
			}
			await target.delete();
		}
		await _linkOrCopy(source, target);
	}

	static Future<void> _linkOrCopy(File source, File target) async {
		if (!Platform.isWindows && using((arena) => _link(
			source.path.toNativeUtf8(allocator: arena),
			target.path.toNativeUtf8(allocator: arena)
		)) == 0) {
			return;
		}
		await source.copy(target.path);
	}

	static CacheTarget thumbnail(String? imageboardKey, Attachment a) => (
		threadKey: _threadKey(imageboardKey, a),
		filename: 'thumbs/${_hash(a.id.isEmpty ? a.thumbnailUrl : a.id)}'
	);

	static Future<void> storeOfflineThumbnail(String? imageboardKey, Attachment attachment) async {
		final key = _threadKey(imageboardKey, attachment);
		if (!initialized || key == null) {
			return;
		}
		final state = Persistence.sharedThreadStateBox.get(key);
		if (state == null || !state.keepMediaOffline) {
			return;
		}
		final target = thumbnail(imageboardKey, attachment);
		if (_preloads[state]?._cached.contains(target.filename) == true) {
			return;
		}
		final destination = file(target);
		if (await destination.exists()) {
			return;
		}
		final source = await getCachedImageFile(attachment.thumbnailUrl);
		if (source != null) {
			await destination.parent.create(recursive: true);
			await _linkOrCopy(source, destination);
			_onFileCached(target);
		}
	}

	static Future<bool> restoreThumbnail(String? imageboardKey, Attachment attachment, File destination) async {
		final target = thumbnail(imageboardKey, attachment);
		if (!initialized || !_isOffline(target)) {
			return false;
		}
		final source = file(target);
		if (!await source.exists()) {
			return false;
		}
		await destination.parent.create(recursive: true);
		await _linkOrCopy(source, destination);
		return true;
	}

	static String _hash(String value) => sha256.convert(utf8.encode(value)).toString();

	static CacheTarget url(String url) => (
		threadKey: null,
		filename: '${_hash(url)}${p.extension(Uri.parse(url).path)}'
	);

	static String? _threadKey(String? imageboardKey, Attachment a) {
		final id = a.threadId;
		if (imageboardKey == null || id == null || a.board.isEmpty) {
			return null;
		}
		return Persistence.getThreadStateBoxKey(imageboardKey, ThreadIdentifier(a.board, id));
	}

	// Within a thread the attachment ID stays the same when the URL changes on archival.
	// Without a thread, all sites share other/ so use the full URL (including the query).
	static CacheTarget target(String? imageboardKey, Attachment a, [
		AttachmentRepresentation kind = AttachmentRepresentation.original
	]) {
		final threadKey = _threadKey(imageboardKey, a);
		final ext = switch (kind) {
			AttachmentRepresentation.original => a.ext.nonEmptyOrNull ?? p.extension(Uri.parse(a.url).path),
			AttachmentRepresentation.convertedMp4 => '.mp4',
			AttachmentRepresentation.convertedWebm => '.webm'
		};
		String name = a.id;
		if (threadKey == null || name.isEmpty) {
			name = _hash(a.url);
		}
		else if (name.startsWith('.') || name.contains('/') || name.contains('\\')) {
			// Some IDs are URLs (Reddit).
			name = _hash(name);
		}
		// Some sites use the entire filename as the ID.
		if (kind != AttachmentRepresentation.original || !name.endsWith(ext)) {
			name += ext;
		}
		if (name.length > 255) {
			name = '${_hash(a.id)}$ext';
		}
		if (kind != AttachmentRepresentation.original) {
			name = 'converted/$name';
		}
		return (threadKey: threadKey, filename: name);
	}

	static bool _isOffline(CacheTarget target) => target.threadKey != null &&
		Persistence.sharedThreadStateBox.get(target.threadKey!)?.keepMediaOffline == true;

	static File file(CacheTarget target) {
		final root = _isOffline(target) ? offline : temporary;
		return root.dir(target.threadKey ?? otherFolder).file(target.filename);
	}

	static Future<File?> find(CacheTarget target) async {
		if (!initialized) {
			return null;
		}
		final cached = file(target);
		return await cached.exists() ? cached : null;
	}

	static Future<File> storeDownload(CacheTarget target, File source) async {
		final file = AttachmentCache.file(target);
		await file.parent.create(recursive: true);
		await source.rename(file.path);
		_onFileCached(target, await file.length());
		return file;
	}

	static Future<File> imageFile(CacheTarget target, Future<Uint8List> Function() fetch, {bool refresh = false}) =>
		_imageLocks.protect(target, (_) async {
			if (!refresh) {
				final hit = await find(target);
				if (hit != null) {
					return hit;
				}
			}
			final bytes = await fetch();
			final file = AttachmentCache.file(target);
			await file.parent.create(recursive: true);
			// A saved attachment may still link to the previous file.
			if (refresh && await file.exists()) {
				await file.delete();
			}
			await file.writeAsBytes(bytes);
			_onFileCached(target, bytes.length);
			return file;
		});

	static void _onFileCached(CacheTarget target, [int? size]) {
		for (final preload in _preloads.values) {
			if (target.threadKey == preload.persistentState.boxKey) {
				preload._cached.add(target.filename);
			}
		}
		_cached.add(target);
		if (size != null && !_isOffline(target)) {
			_addTemporaryBytes(size);
		}
	}

	static bool _trimQueued = false;
	static void _addTemporaryBytes(int size) {
		temporaryBytes.value += size;
		if (_limitBytes < 0 || temporaryBytes.value <= _limitBytes || _trimQueued) {
			return;
		}
		_trimQueued = true;
		unawaited(Future<void>(() => trim()).whenComplete(() => _trimQueued = false));
	}

	static Future<({int size, DateTime modified})> _diskUsage(FileSystemEntity entry) async {
		final files = entry is Directory ? entry.list(recursive: true, followLinks: false) : Stream.value(entry);
		int size = 0;
		DateTime? newest;
		await for (final file in files) {
			if (file is! File) {
				continue;
			}
			final stat = await file.stat();
			if (stat.type != FileSystemEntityType.file) {
				continue;
			}
			size += stat.size;
			if (newest == null || stat.modified.isAfter(newest)) {
				newest = stat.modified;
			}
		}
		return (size: size, modified: newest ?? (await entry.stat()).modified);
	}

	static Future<void> deleteEntry(FileSystemEntity entry, int size) async {
		final isTemporary = p.isWithin(temporary.path, entry.path);
		final root = isTemporary ? temporary : offline;
		final parts = p.split(p.relative(entry.path, from: root.path));
		// A thread may have moved to offline storage since the browser opened.
		if (parts.length >= 3 && parts.first != otherFolder && await Link(root.child(p.joinAll(parts.take(3)))).exists()) {
			return;
		}
		try {
			await entry.delete(recursive: entry is Directory);
			if (isTemporary) {
				temporaryBytes.value = max(0, temporaryBytes.value - size);
			}
		}
		on PathNotFoundException {
			// Already purged.
		}
		for (final preload in _preloads.values) {
			if (preload.persistentState.keepMediaOffline == isTemporary) {
				continue;
			}
			final directory = root.child(preload.persistentState.boxKey);
			if (directory == entry.path || p.isWithin(entry.path, directory)) {
				preload._cached.clear();
			}
			else if (p.isWithin(directory, entry.path)) {
				final relative = p.relative(entry.path, from: directory);
				preload._cached.removeWhere((filename) => filename == relative || filename.startsWith('$relative/'));
			}
		}
	}

	static void onTemporaryCacheCleared() {
		for (final preload in _preloads.values) {
			if (!preload.persistentState.keepMediaOffline) {
				preload._cached.clear();
			}
		}
		temporaryBytes.value = 0;
	}

	static Future<void> trim({Set<String>? retainedThreadKeys}) async {
		if (!initialized) {
			return;
		}
		final evictedThreadKeys = <String>{};
		Future<void> evictEntry(FileSystemEntity entry, String? threadKey) async {
			try {
				await entry.delete(recursive: true);
			}
			on PathNotFoundException {
				// Already purged.
			}
			if (threadKey != null) {
				evictedThreadKeys.add(threadKey);
			}
		}

		final evictionCandidates = <({FileSystemEntity entry, String? threadKey, int size, DateTime date})>[];
		int bytes = 0;
		await for (final entry in _cacheEntries(temporary)) {
			if (entry is Link) {
				if (retainedThreadKeys != null) {
					await entry.delete();
				}
				continue;
			}
			String? threadKey;
			if (entry is Directory) {
				threadKey = p.relative(entry.path, from: temporary.path);
				if (retainedThreadKeys != null && !retainedThreadKeys.contains(threadKey)) {
					await evictEntry(entry, threadKey);
					continue;
				}
			}
			final lastOpened = threadKey == null ? null : Persistence.sharedThreadStateBox.get(threadKey)?.lastOpenedTime;
			final usage = await _diskUsage(entry);
			bytes += usage.size;
			evictionCandidates.add((
				entry: entry,
				threadKey: threadKey,
				size: usage.size,
				date: lastOpened ?? usage.modified
			));
		}

		final limitBytes = _limitBytes;
		final days = Settings.instance.automaticCacheClearDays;
		final cutoff = days >= 100000 ? null : DateTime.now().subtract(Duration(days: days));
		int targetBytes = bytes;
		if (limitBytes > 0 && bytes > limitBytes) {
			targetBytes = limitBytes * 3 ~/ 4;
			evictionCandidates.sort((a, b) => a.date.compareTo(b.date));
		}
		// Only startup cleanup can evict media from open incognito tabs.
		final openIncognitoThreads = <String>{
			if (retainedThreadKeys == null)
				...Persistence.tabs.where((tab) => tab.incognito).tryMap((tab) => tab.threadStateBoxKey)
		};
		for (final candidate in evictionCandidates) {
			if (openIncognitoThreads.contains(candidate.threadKey)) {
				continue;
			}
			final expired = cutoff != null && candidate.date.isBefore(cutoff);
			if (!expired && bytes <= targetBytes) {
				continue;
			}
			await evictEntry(candidate.entry, candidate.threadKey);
			bytes -= candidate.size;
		}
		if (evictedThreadKeys.isNotEmpty) {
			for (final preload in _preloads.values) {
				if (evictedThreadKeys.contains(preload.persistentState.boxKey)) {
					preload._cached.clear();
				}
			}
		}
		temporaryBytes.value = bytes;
	}

	static final _preloads = <PersistentThreadState, ThreadPreload>{};
	static final _preloadChanges = StreamController<PersistentThreadState>.broadcast();
	static Stream<PersistentThreadState> get preloadChanges => _preloadChanges.stream;
	static final _preloadErrors = StreamController<PreloadError>.broadcast();
	static Stream<PreloadError> get preloadErrors => _preloadErrors.stream;

	static ThreadPreload? preloadFor(PersistentThreadState state) => _preloads[state];

	static ThreadPreload acquirePreload(PersistentThreadState state) {
		final preload = _preloads[state] ??= ThreadPreload._(state);
		preload._references++;
		return preload;
	}
}

class ThreadPreload extends ChangeNotifier {
	final PersistentThreadState persistentState;
	final _cached = <String>{};
	late final Future<void> _initialCache = _readThreadDirectory();

	// An open page retains the lookup results, even if it never requested a download.
	int _references = 0;
	Future<void>? _running;
	bool _refreshRequested = false;
	bool _warnedAboutRateLimits = false;
	Map<Attachment, _MissingMedia> _missing = {};
	final _failed = <_MissingMedia>{};
	final _queue = ListQueue<Attachment>();
	int _remainingBytes = 0;
	int _unknownSizes = 0;
	int _total = 0;

	ThreadPreload._(this.persistentState);

	bool get isRunning => _running != null;
	int get total => _total;
	int get completed => _total - _queue.length;
	int get remainingCount => isRunning ? _queue.length : _missing.length;
	int get remainingMB => (_remainingBytes / kMB).ceil();
	bool get hasUnknownSizes => _unknownSizes > 0;

	void _updateRemaining() {
		_remainingBytes = 0;
		_unknownSizes = 0;
		for (final entry in _missing.entries) {
			final attachment = entry.key;
			if (isRunning) {
				if (_failed.contains(entry.value)) {
					continue;
				}
				_queue.addLast(attachment);
			}
			if (!_needsFull(entry.value)) {
				continue;
			}
			_remainingBytes += attachment.sizeInBytes ?? 0;
			if (attachment.sizeInBytes == null) {
				_unknownSizes++;
			}
		}
	}

	void _notifyProgress() {
		AttachmentCache._preloadChanges.add(persistentState);
		if (_references > 0) {
			notifyListeners();
		}
	}

	void cancel() {
		if (!isRunning) {
			return;
		}
		_refreshRequested = false;
		_queue.clear();
		_total = 0;
		_notifyProgress();
	}

	void release() {
		_references--;
		if (_references == 0 && !persistentState.keepMediaOffline) {
			cancel();
		}
		_disposeIfIdle();
	}

	void _disposeIfIdle() {
		if (_references == 0 && _running == null) {
			AttachmentCache._preloads.remove(persistentState);
			_cached.clear();
			dispose();
		}
	}

	bool _needsFull(_MissingMedia media) => (media.original != null || media.converted != null) &&
		!_cached.contains(media.original) && !_cached.contains(media.converted);

	bool _needsThumbnail(_MissingMedia media) => media.thumbnail != null && !_cached.contains(media.thumbnail);

	Future<void> _readThreadDirectory() async {
		final root = persistentState.keepMediaOffline ? AttachmentCache.offline : AttachmentCache.temporary;
		final directory = root.dir(persistentState.boxKey);
		try {
			await for (final file in directory.list(recursive: true, followLinks: false)) {
				if (file is File) {
					_cached.add(file.path.substring(directory.path.length + 1));
				}
			}
		}
		on PathNotFoundException {
			// No media cached for this thread yet.
		}
	}

	Future<void> checkCache() async {
		final result = await _findMissing();
		if (!isRunning && _references > 0) {
			_missing = result.missing;
			_updateRemaining();
			notifyListeners();
		}
	}

	Future<({Map<Attachment, _MissingMedia> missing, int skipped})> _findMissing() async {
		await _initialCache;
		final state = persistentState;
		final key = state.imageboardKey;
		final offlineThread = state.keepMediaOffline ? state.thread : null;
		final posts = offlineThread?.posts ?? state.filteredPosts() ?? const [];
		final attachments = (offlineThread?.attachments ?? const <Attachment>[]).followedBy(
			posts.where((post) => !post.isDeleted).expand((post) => post.attachments)
		);
		final seen = <String>{};
		final missing = <Attachment, _MissingMedia>{};
		int skipped = 0;

		for (final a in attachments) {
			final original = AttachmentCache.target(key, a).filename;
			if (!seen.add(original)) {
				continue;
			}
			String? thumbnail;
			if (state.keepMediaOffline && !a.isRateLimited && a.thumbnailUrl.isNotEmpty) {
				if (a.thumbnailUrl != a.url) {
					thumbnail = AttachmentCache.thumbnail(key, a).filename;
				}
				else if (a.soundSource != null) {
					// The original image doubles as the thumbnail.
					thumbnail = original;
				}
			}
			// A WEBM may have played directly. Soundposts need the conversion with audio.
			final media = (
				original: !a.type.isNonMedia && a.soundSource == null ? original : null,
				converted: StreamingMP4Conversion.target(key, a)?.filename,
				thumbnail: thumbnail
			);
			// Too many requests can get us banned from some archives.
			if (a.isRateLimited) {
				if (_needsFull(media)) {
					skipped++;
				}
				continue;
			}
			if (_needsFull(media) || _needsThumbnail(media)) {
				missing[a] = media;
			}
		}
		return (missing: missing, skipped: skipped);
	}

	Future<void> preload({bool fromCatalog = false, bool automatic = false}) async {
		if (persistentState.imageboard == null) {
			return;
		}
		if (!automatic) {
			// Only retry failed downloads on an explicit request.
			_failed.clear();
		}
		_refreshRequested = true;
		if (_running == null) {
			_running = _runPreload(fromCatalog: fromCatalog, automatic: automatic);
			_notifyProgress();
		}
		return _running;
	}

	Future<void> _runPreload({required bool fromCatalog, required bool automatic}) async {
		final state = persistentState;
		final imageboard = state.imageboard!;
		Object? firstError;
		int failures = 0;
		int skipped = 0;
		try {
			if (fromCatalog) {
				// The catalog may only have the OP.
				try {
					await imageboard.threadWatcher.updateThread(state.identifier, priority: RequestPriority.functional);
				}
				catch (e) {
					if (_refreshRequested) {
						firstError = e;
						failures++;
					}
				}
				if (_refreshRequested && state.thread == null) {
					await state.ensureThreadLoaded(preinit: false);
				}
			}
			while (_refreshRequested || _queue.isNotEmpty) {
				if (_refreshRequested) {
					final keepMediaOffline = state.keepMediaOffline;
					final result = await _findMissing();
					if (!_refreshRequested) {
						return;
					}
					if (keepMediaOffline != state.keepMediaOffline) {
						continue;
					}
					_refreshRequested = false;
					_missing = result.missing;
					if (!_warnedAboutRateLimits) {
						skipped = result.skipped;
					}
					_total = completed;
					_queue.clear();
					_updateRemaining();
					_total += _queue.length;
					continue;
				}
				// Wi-Fi may have disconnected since the last download.
				if (automatic && !state.keepMediaOffline && !Settings.instance.autoCacheAttachments) {
					break;
				}
				_notifyProgress();
				final context = ImageboardRegistry.instance.context;
				if (context == null || !context.mounted) {
					return;
				}
				final attachment = _queue.first;
				final item = _missing[attachment]!;
				final full = _needsFull(item);
				final size = full ? attachment.sizeInBytes : 0;
				final thumbnail = _needsThumbnail(item);
				try {
					if (full || thumbnail) {
						await AttachmentViewerController.preloadThreadAttachment(
							context: context,
							imageboard: imageboard,
							attachment: attachment,
							full: full,
							thumbnail: thumbnail
						);
					}
				}
				catch (e) {
					firstError ??= e;
					failures++;
				}
				if (!_needsFull(item) && !_needsThumbnail(item)) {
					_missing.remove(attachment);
				}
				else {
					_failed.add(item);
				}
				if (_queue.isNotEmpty) {
					_queue.removeFirst();
					if (size == null) {
						_unknownSizes--;
					}
					else {
						_remainingBytes -= size;
					}
				}
				else if (!_refreshRequested) {
					return; // Cancelled
				}
			}
			if (skipped > 0) {
				_warnedAboutRateLimits = true;
			}
			if (failures > 0 || skipped > 0) {
				AttachmentCache._preloadErrors.add((state: state, firstError: firstError, failures: failures, skipped: skipped));
			}
		}
		finally {
			_running = null;
			_queue.clear();
			_total = 0;
			_updateRemaining();
			_notifyProgress();
			_disposeIfIdle();
		}
	}
}
