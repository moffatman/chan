import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:async/async.dart';
import 'package:chan/models/attachment.dart';
import 'package:chan/models/board.dart';
import 'package:chan/models/thread.dart';
import 'package:chan/services/attachment_cache.dart';
import 'package:chan/services/http_429_backoff.dart';
import 'package:chan/services/imageboard.dart';
import 'package:chan/services/launch_url_externally.dart';
import 'package:chan/services/media.dart';
import 'package:chan/services/attachment_image_provider.dart';
import 'package:chan/services/network_image_provider.dart';
import 'package:chan/services/persistence.dart';
import 'package:chan/services/report_bug.dart';
import 'package:chan/services/reverse_image_search.dart';
import 'package:chan/services/share.dart';
import 'package:chan/services/soundposts.dart';
import 'package:chan/services/storage.dart';
import 'package:chan/services/settings.dart';
import 'package:chan/services/streaming_mp4.dart';
import 'package:chan/services/text_recognition.dart';
import 'package:chan/services/theme.dart';
import 'package:chan/services/translation.dart';
import 'package:chan/services/util.dart';
import 'package:chan/sites/imageboard_site.dart';
import 'package:chan/util.dart';
import 'package:chan/widgets/adaptive.dart';
import 'package:chan/widgets/attachment_thumbnail.dart';
import 'package:chan/widgets/circular_loading_indicator.dart';
import 'package:chan/widgets/context_menu.dart';
import 'package:chan/widgets/cooperative_browser.dart';
import 'package:chan/widgets/double_tap_drag_detector.dart';
import 'package:chan/widgets/util.dart';
import 'package:chan/widgets/video_controls.dart';
import 'package:dio/dio.dart';
import 'package:extended_image/extended_image.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart' hide ContextMenu;
import 'package:media_kit_video/media_kit_video_controls/src/controls/extensions/duration.dart';
import 'package:mutex/mutex.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:provider/provider.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:url_launcher/url_launcher.dart'; 
import 'package:vector_math/vector_math_64.dart' show Vector3, Quaternion;
import 'package:wakelock_plus/wakelock_plus.dart';

final _domainLoadTimes = <(String, AttachmentType), List<Duration>>{};

void _recordUrlTime(Uri url, AttachmentType type, Duration loadTime) {
	_domainLoadTimes.putIfAbsent((url.host, type), () => []).add(loadTime);
}

const _minUrlTime = Duration(milliseconds: 500);
const _maxUrlTime = Duration(milliseconds: 1250);

// If the Hero endRect doesn't match up with the hero destination widget origin,
// flutter will keep trying to recalculate it.
// It's a lazy fix, but works, if we just cache the first result.
final Map <String, (DateTime, Rect, Rect)> _heroRectCache = {};

Duration _estimateUrlTime(Uri url, AttachmentType type) {
	final times = _domainLoadTimes[(url.host, type)] ?? <Duration>[];
	final time = (times.fold(Duration.zero, (Duration a, b) => a + b) * 1.5) ~/ max(times.length, 1);
	return time.clamp(_minUrlTime, _maxUrlTime);
}

extension _BoardKey on Attachment {
	BoardKey get boardKey => ImageboardBoard.getKey(board);
}


extension _Current on Playlist {
	Media? get current {
		if (index > medias.length - 1) {
			return null;
		}
		return medias[index];
	}
}

class CurvedRectTween extends Tween<Rect?> {
	final Curve curve;
	CurvedRectTween({
		this.curve = Curves.linear,
		super.begin,
		super.end
	});

	@override
  Rect? lerp(double t) => Rect.lerp(begin, end, curve.transform(t));
}

class AttachmentNotFoundException extends ExtendedException {
	final Attachment attachment;
	AttachmentNotFoundException(this.attachment);
	@override
	String toString() => 'Attachment not found';
	@override
	bool get isReportable => false;
}

class AttachmentNotArchivedException extends ExtendedException {
	final Attachment attachment;
	AttachmentNotArchivedException(this.attachment);
	@override
	String toString() => 'Attachment not archived';
	@override
	bool get isReportable => false;
}

class MediaPlayerException implements Exception {
	final String error;
	final Media? media;

	const MediaPlayerException(this.error, this.media);
	@override
	String toString() => 'Playback failed: $error\nFile: $media';
}

const _maxVideoControllers = 3;
final List<AttachmentViewerController> _videoControllers = [];

final _filenameBannedCharacters = RegExp(r'[|\\?*<":>+[\]/]');

extension on AttachmentViewerController {
	String get threadIdAndTitle {
		final id = thread?.id ?? attachment.threadId;
		final title = thread?.title?.replaceAll(_filenameBannedCharacters, '_').nonEmptyOrNull;
		if (title != null) {
			return '$id - $title';
		}
		return id.toString();
	}
	static String _sanitize(String string) {
		// TODO: Romanize?
		if (string.length > 200) {
			// Real limit is 255. But let's just be safe
			string = string.substring(0, 200);
		}
		// Can't end a folder in a '.'
		while (string[string.length - 1] == '.') {
			string = string.substring(0, string.length - 1);
		}
		return string;
	}
	String get threadSubfolderName => _sanitize(threadIdAndTitle);
	String get boardAndThreadSubfolderName => _sanitize('${attachment.board} - $threadIdAndTitle');
}

extension on GallerySavePathOrganizing {
	List<String> subfoldersFor(AttachmentViewerController controller) {
		final attachment = controller.attachment;
		final override = controller.imageboard.persistence.browserState.downloadSubfoldersPerBoard[attachment.boardKey];
		if (override != null) {
			return override.split('/');
		}
		if (attachment.board.isEmpty
		    && attachment.threadId == null
				&& attachment.thumbnailUrl.isEmpty
				&& this != GallerySavePathOrganizing.deprecatedNoFolder
				&& this != GallerySavePathOrganizing.noSubfolders) {
			// This is a fake attachment used to browse random images
			// Just put it in a host specific folder. Like catbox.moe?
			return [
				if (Uri.tryParse(attachment.url)?.host.nonEmptyOrNull case String host) host
			];
		}
		switch (this) {
			case GallerySavePathOrganizing.deprecatedNoFolder:
			case GallerySavePathOrganizing.noSubfolders:
				return [];
			case GallerySavePathOrganizing.boardSubfolders:
				return [attachment.board];
			case GallerySavePathOrganizing.boardAndThreadSubfolders:
				return [attachment.board, attachment.threadId.toString()];
			case GallerySavePathOrganizing.boardAndThreadNameSubfolders:
				return [attachment.board, controller.threadSubfolderName];
			case GallerySavePathOrganizing.threadNameSubfolders:
				return [controller.boardAndThreadSubfolderName];
			case GallerySavePathOrganizing.siteSubfolders:
				return [controller.imageboard.site.name];
			case GallerySavePathOrganizing.siteAndBoardSubfolders:
				return [controller.imageboard.site.name, attachment.board];
			case GallerySavePathOrganizing.siteBoardAndThreadSubfolders:
			return [controller.imageboard.site.name, attachment.board, attachment.threadId.toString()];
			case GallerySavePathOrganizing.siteBoardAndThreadNameSubfolders:
				return [controller.imageboard.site.name, attachment.board, controller.threadSubfolderName];
			case GallerySavePathOrganizing.siteAndThreadNameSubfolders:
				return [controller.imageboard.site.name, controller.boardAndThreadSubfolderName];
		}
	}
	String? albumNameFor(AttachmentViewerController controller, String? rootAlbumName) {
		final override = controller.imageboard.persistence.browserState.downloadSubfoldersPerBoard[controller.attachment.boardKey];
		if (override != null) {
			return override;
		}
		if (controller.attachment.board.isEmpty && controller.attachment.threadId == null && controller.attachment.thumbnailUrl.isEmpty) {
			// This is a fake attachment used to browse random images
			// Just put it in a general folder
			return rootAlbumName;
		}
		switch (this) {
			case GallerySavePathOrganizing.deprecatedNoFolder:
				return null;
			case GallerySavePathOrganizing.noSubfolders:
			case GallerySavePathOrganizing.threadNameSubfolders:
				return rootAlbumName;
			case GallerySavePathOrganizing.siteSubfolders:
			case GallerySavePathOrganizing.siteAndThreadNameSubfolders:
				if (rootAlbumName != null) {
					return '$rootAlbumName - ${controller.imageboard.site.name}';
				}
				return controller.imageboard.site.name;
			case GallerySavePathOrganizing.siteAndBoardSubfolders:
			case GallerySavePathOrganizing.siteBoardAndThreadSubfolders:
			case GallerySavePathOrganizing.siteBoardAndThreadNameSubfolders:
				final content = '${controller.imageboard.site.name} - ${controller.imageboard.site.formatBoardName(controller.attachment.board)}';
				if (rootAlbumName != null) {
					return '$rootAlbumName - $content';
				}
				return content;
			case GallerySavePathOrganizing.boardSubfolders:
			case GallerySavePathOrganizing.boardAndThreadSubfolders:
			case GallerySavePathOrganizing.boardAndThreadNameSubfolders:
				if (rootAlbumName != null) {
					return '$rootAlbumName - ${controller.imageboard.site.formatBoardName(controller.attachment.board)}';
				}
				return controller.imageboard.site.formatBoardName(controller.attachment.board);
		}
	}
}

extension _AspectRatio on PlayerState {
	double? get aspectRatio {
		if (width == null || height == null) {
			return null;
		}
		return width! / height!;
	}
}

enum _LongPressMode {
	zoom,
	scrub
}

class Wakelock {
	static final Set<AttachmentViewerController> _controllers = {};
	static final _mutex = Mutex();
	static Future<void> acquire(AttachmentViewerController controller) async => _mutex.protect(() async {
		final wasEmpty = _controllers.isEmpty;
		_controllers.add(controller);
		if (wasEmpty) {
			await WakelockPlus.enable();
		}
	});
	static release(AttachmentViewerController controller) => _mutex.protect(() async {
		if (_controllers.remove(controller) && _controllers.isEmpty) {
			await WakelockPlus.disable();
		}
	});
}

class AttachmentViewerController extends ChangeNotifier {
	// Parameters
	final BuildContext context;
	final Attachment attachment;
	final Listenable? redrawGestureListenable;
	final Imageboard imageboard;
	ImageboardSite get site => imageboard.site;
	final Uri? overrideSource;
	final bool checkImageCache;
	final String? overrideFilename;
	final VoidCallback? onDownloaded;

	// Private usage
	bool _isFullResolution = false;
	(Object, StackTrace)? _error;
	ui.Image? _thumbnail;
	VideoController? _videoPlayerController;
	bool _hasAudio = false;
	Uri? _goodImageSource;
	Attachment? _goodAttachment;
	File? _cachedFile;
	late final imageTarget = AttachmentCache.target(imageboard.key, attachment);
	CacheTarget? get _videoTarget => AttachmentCache.initialized ? imageTarget : null;
	bool _isPrimary = false;
	StreamingMP4Conversion? _conversion;
	CachingDownload? _videoDownload;
	CachingDownload? _audioDownload;
	bool _checkArchives = false;
	final _showLoadingProgress = ValueNotifier<bool>(false);
	_LongPressMode? _longPressMode;
	final _longPressFactor = BufferedValueNotifier<double>(const Duration(milliseconds: 50), 0);
	int _millisecondsBeforeLongPress = 0;
	bool _currentlyWithinLongPress = false;
	bool _playingBeforeLongPress = false;
	final _longPressEdgeFactor = ValueNotifier<double>(0);
	bool _currentlyWithinLongPressEdge = false;
	bool _seeking = false;
	String? _overlayText;
	bool _isDisposed = false;
	bool _isDownloaded;
	Offset? _doubleTapDragAnchor;
	bool _loadingProgressHideScheduled = false;
	ValueListenable<double?> _videoLoadingProgress = ValueNotifier(null);
	final _lock = Mutex();
	bool _hideVideoPlayerController = false;
	List<RecognizedTextBlock> _textBlocks = [];
	bool _soundSourceFailed = false;
	final _playerErrorStream = StreamController<String>.broadcast();
	({
		ValueNotifier<int> currentBytes,
		int? totalBytes,
		Uri uri
	})? _soundSourceDownload;
	bool _forceBrowserForExternalUrl = false;
	final Thread? _thread;
	bool _renderedFirstFrame = false;

	// Public API
	/// Whether loading of the full quality attachment has begun
	bool get isFullResolution => _isFullResolution || overrideSource != null || attachment.type.isNonMedia;
	/// Error that occured while loading the full quality attachment
	(Object, StackTrace)? get error => _error;
	/// Whether the loading spinner should be displayed
	ValueListenable<bool> get showLoadingProgress => _showLoadingProgress;
	/// Conversion process of a video attachment
	ValueListenable<double?> get videoLoadingProgress => _videoLoadingProgress;
	/// A VideoPlayerController to enable playing back video attachments
	VideoController? get videoPlayerController => _hideVideoPlayerController ? null : _videoPlayerController;
	/// Whether the attachment is a video that has an audio track
	bool get hasAudio => _hasAudio;
	/// The Uri to use to load the image, if needed
	Uri? get goodImageSource => _goodImageSource;
	/// Whether the attachment has been cached locally
	bool get cacheCompleted => _cachedFile != null;
	/// Whether this attachment is currently the primary one being displayed to the user
	bool get isPrimary => _isPrimary;
	/// A key to use to with ExtendedImage (to help maintain gestures when the image widget is replaced)
	final gestureKey = GlobalKey<ExtendedImageGestureState>(debugLabel: 'AttachmentViewerController.gestureKey');
	/// A key to use to with ExtendedImage (to help maintain Hero when the image widget is replaced)
	final heroKey = GlobalKey(debugLabel: 'AttachmentViewerController.heroKey');
	/// A key to use with CupertinoContextMenu share button
	final contextMenuShareButtonKey = GlobalKey(debugLabel: 'AttachmentViewerController.contextMenuShareButtonKey');
	/// A key to use with CupertinoContextMenu share button
	final contextMenuShareLinkButtonKey = GlobalKey(debugLabel: 'AttachmentViewerController.contextMenuShareLinkButtonKey');
	/// Whether archive checking is possible for this attachment
	bool get canCheckArchives => site.archives.isNotEmpty;
	/// Whether archive checking for this attachment is enabled
	bool get checkArchives => _checkArchives;
	/// Modal text which should be overlayed on the attachment
	String? get overlayText => _overlayText;
	/// Whether the image has already been downloaded
	bool get isDownloaded => _isDownloaded;
	/// Key to use for loading spinner
	final loadingSpinnerKey = GlobalKey(debugLabel: 'AttachmentViewerController.loadingSpinnerKey');
	/// Blocks of text to draw on top of image
	List<RecognizedTextBlock> get textBlocks => _textBlocks;
	/// Whether a long-press gesture is happening now
	bool get currentlyWithinLongPress => _currentlyWithinLongPress;
	/// Whether playback will be resumed after the current long-press gesture
	bool get playingBeforeLongPress => _playingBeforeLongPress;

	Uri get goodImagePublicSource {
		switch (_goodImageSource) {
			case Uri url:
				if (!url.isScheme('file')) {
					return url;
				}
		}
		return Uri.parse(attachment.url);
	}

	Thread? get thread {
		if (_thread != null) {
			return _thread;
		}
		final threadId = attachment.threadId;
		if (threadId == null) {
			return null;
		}
		final threadIdentifier = ThreadIdentifier(attachment.board, threadId);
		return imageboard.persistence.getThreadStateIfExists(threadIdentifier)?.thread ?? imageboard.site.getThreadFromCatalogCache(threadIdentifier);
	}

	bool get _isReallyImage {
		return (attachment.type == AttachmentType.image) &&
		       (attachment.soundSource == null || _soundSourceFailed);
	}


	AttachmentViewerController({
		required this.context,
		required this.attachment,
		this.redrawGestureListenable,
		required this.imageboard,
		this.overrideSource,
		this.checkImageCache = true,
		this.overrideFilename,
		Uri? initialGoodSource,
		this.onDownloaded,
		bool isPrimary = false,
		bool isDownloaded = false,
		Thread? thread,
	}) : _isPrimary = isPrimary, _isDownloaded = isDownloaded, _thread = thread {
		_longPressFactor.addListener(() => onCoalescedLongPressUpdate(_longPressFactor.value));
		// optimistic
		_goodImageSource = initialGoodSource;
		_isFullResolution = initialGoodSource != null;
		// check *other* archives, this is supposed to be archived, but it refers to original site image server
		_checkArchives = this.thread?.archiveName != null && Uri.tryParse(attachment.url)?.host == imageboard.site.imageUrl;
		if (checkImageCache && overrideSource == null && _isReallyImage) {
			AttachmentCache.find(imageTarget).then((file) {
				if (file != null && _cachedFile == null && !_isDisposed) {
					_goodImageSource = file.uri;
					_isFullResolution = true;
					_onCacheCompleted(file);
				}
			});
		}
	}

	Future<VideoController> _ensureController() async {
		final existing = _videoPlayerController;
		if (existing != null) {
			return existing;
		}
		_videoControllers.add(this);
		if (_videoControllers.length > _maxVideoControllers) {
			AttachmentViewerController removed = _videoControllers.removeAt(0);
			if (removed.isPrimary) {
				// Unlucky order, should be able to fix it by cycling
				_videoControllers.add(removed);
				removed = _videoControllers.removeAt(0);
			}
			if (!removed._isDisposed && removed != this) {
				await removed._goToThumbnail();
			}
		}
		final player = Player();
		final controller = VideoController(player, configuration: Platform.isIOS ? VideoControllerConfiguration(
			// Try to avoid bad size-getting thread lock in VideoOutput.swift
			width: attachment.width,
			height: attachment.height
		) : const VideoControllerConfiguration());
		controller.player.stream.error.listen(_onPlayerError);
		controller.player.stream.log.listen(_onPlayerLog);
		controller.player.stream.videoParams.listen(_onPlayerVideoParams);
		controller.player.stream.playing.listen(_onPlayerPlaying);
		final platformPlayer = player.platform;
		if (platformPlayer is NativePlayer) {
			await platformPlayer.setProperty('cache-on-disk', 'no');
			for (final option in Settings.instance.mpvOptions.entries) {
				await platformPlayer.setProperty(option.key, option.value);
			}
		}
		_videoPlayerController = controller;
		return controller;
	}

	void _onPlayerError(String error) {
		if (_isDisposed) {
			return;
		}
		_playerErrorStream.add(error);
	}

	void _onPlayerLog(PlayerLog log) {
		if (_isDisposed) {
			return;
		}
		if (log.level == 'error') {
			_playerErrorStream.add(log.text);
		}
		print('$log [${attachment.filename}]');
	}

	void _onPlayerVideoParams(VideoParams params) async {
		final dw = params.dw ?? 0;
		final dh = params.dh ?? 0;
		if (dw == 0 || dh == 0) {
			// Not valid
			return;
		}
		try {
			if (attachment.width != dw || attachment.height != dh) {
				Future.microtask(notifyListeners);
			}
			attachment.width = dw;
			attachment.height = dh;
			await _videoPlayerController?.setSize(height: dh, width: dw);
		}
		on UnsupportedError {
			// Not supported on all platforms
		}
	}

	void _onPlayerPlaying(bool playing) {
		if (playing) {
			Wakelock.acquire(this);
		}
		else {
			Wakelock.release(this);
		}
	}

	set isPrimary(bool val) {
		if (isPrimary == val) {
			return;
		}
		if (val && _videoControllers.remove(this)) {
			// Bump to bottom of stack
			_videoControllers.add(this);
		}
		if (val && _cachedFile == null) {
			http429Queue.prioritize(Uri.parse(attachment.thumbnailUrl));
			http429Queue.prioritize(Uri.parse(attachment.url));
			if (_goodImageSource != null) {
				http429Queue.prioritize(_goodImageSource!);
			}
		}
		_lock.protect(() async {
			if (val) {
				await videoPlayerController?.player.play();
			}
			else {
				await videoPlayerController?.player.pause();
			}
		});
		_isPrimary = val;
		notifyListeners();
	}

	Future<void> softReset() async {
		await videoPlayerController?.player.seek(Duration.zero);
	}

	AttachmentImageProvider imageProvider(Uri source, {RequestPriority priority = RequestPriority.cosmetic}) {
		return AttachmentImageProvider(
			_goodAttachment ?? attachment,
			site,
			source: source,
			priority: priority
		);
	}

	Map<String, String> getHeaders(Uri url) => site.getHeaders(_goodAttachment ?? attachment, url);

	Future<Uri> _getGoodSource({required RequestPriority priority, bool force = false}) async {
		if (overrideSource != null) {
			return overrideSource!;
		}
		if (!force && (checkImageCache || !_isReallyImage)) {
			final alreadyCached = await AttachmentCache.find(imageTarget);
			if (alreadyCached != null) {
				return alreadyCached.uri;
			}
		}
		final attachmentUrl = Uri.parse(attachment.url);
		if ((!_checkArchives && attachmentUrl.host == site.imageUrl) || site.archives.isEmpty) {
			// Just assume it's right. Avoid a useless HEAD.
			return attachmentUrl;
		}
		if (_checkArchives && attachment.threadId != null) {
			final redirectUrls = <String, Uri>{};
			final archivedThread = await site.getThreadFromArchive(ThreadIdentifier(
				attachment.board,
				attachment.threadId!
			), isArchived: true, customValidator: (thread) async {
				final newAttachment = thread.posts.expand((p) => p.attachments).tryFirstWhere((a) => a.id == attachment.id)
					?? thread.posts.expand((p) => p.attachments).tryFirstWhere((a) => a.filename == attachment.filename && a.id.contains(attachment.id));
				if (newAttachment == null) {
					throw AttachmentNotFoundException(attachment);
				}
				final check = await site.client.head(newAttachment.url.toString(), options: Options(
					validateStatus: (_) => true,
					followRedirects: false,
					headers: site.getHeaders(newAttachment),
					extra: {
						kPriority: priority
					}
				));
				if ((check.statusCode ?? 400) >= 400) {
					throw AttachmentNotArchivedException(attachment);
				}
				if (check.redirects.isNotEmpty) {
					redirectUrls[newAttachment.url] = check.redirects.last.location;
				}
				else if (check.headers.value(HttpHeaders.locationHeader) case String location) {
					redirectUrls[newAttachment.url] = Uri.parse(location);
				}
			}, priority: priority);
			final goodAttachment = archivedThread.posts.expand((p) => p.attachments).tryFirstWhere((a) => a.id == attachment.id)
				?? archivedThread.posts.expand((p) => p.attachments).tryFirstWhere((a) => a.filename == attachment.filename && a.id.contains(attachment.id))!;
			_goodAttachment = goodAttachment;
			return redirectUrls[goodAttachment.url] ?? Uri.parse(goodAttachment.url);
		}
		Response result = await site.client.requestUri(attachmentUrl, options: Options(
			method: attachmentUrl.path.endsWith('.m3u8') ? 'GET' : 'HEAD',
			validateStatus: (_) => true,
			headers: getHeaders(attachmentUrl),
			followRedirects: false,
			extra: {
				kPriority: priority
			}
		));
		if (result.statusCode == 200) {
			return attachmentUrl;
		}
		if (result.redirects.isNotEmpty) {
			return result.redirects.last.location;
		}
		if (result.headers.value(HttpHeaders.locationHeader) case String location) {
			Uri url = Uri.parse(location);
			if (url.host == 'b4k.co') {
				url = url.replace(host: 'b4k.dev');
			}
			return url;
		}
		// handle issue with timestamps in url
		bool corrected = false;
		final correctedUrl = attachment.url.toString().replaceAllMapped(RegExp(r'^(.*b4k\..*\/\d+)\d{3}(.*)$'), (match) {
			corrected = true;
			return '${match.group(1)}${match.group(2)}';
		});
		if (corrected) {
			result = await site.client.head(correctedUrl, options: Options(
				validateStatus: (_) => true,
				followRedirects: false,
				headers: getHeaders(Uri.parse(correctedUrl)),
				extra: {
					kPriority: priority
				}
			));
			if (result.statusCode == 200) {
				return Uri.parse(correctedUrl);
			}
			if (result.redirects.isNotEmpty) {
				return result.redirects.last.location;
			}
			if (result.headers.value(HttpHeaders.locationHeader) case String location) {
				Uri url = Uri.parse(location);
				if (url.host == 'b4k.co') {
					url = url.replace(host: 'b4k.dev');
				}
				return url;
			}
		}
		if (result.statusCode == 404) {
			throw AttachmentNotFoundException(attachment);
		}
		throw HTTPStatusException.fromResponse(result);
	}

	void _scheduleHidingOfLoadingProgress() async {
		if (_loadingProgressHideScheduled) return;
		_loadingProgressHideScheduled = true;
		await Future.delayed(const Duration(milliseconds: 500));
		if (_isDisposed) return;
		_showLoadingProgress.value = false;
	}

	Future<void> _goToThumbnail() async {
		_isFullResolution = false;
		_showLoadingProgress.value = false;
		VideoServer.instance.interruptEarlyDownloadFromUri(_goodImageSource, target: _videoTarget);
		_goodImageSource = null;
		_goodAttachment = null;
		notifyListeners();
		await _lock.protect(_stopPlayback);
	}

	Future<void> _stopPlayback() async {
		final player = _videoPlayerController?.player;
		_videoPlayerController = null;
		final conversion = _conversion;
		_conversion = null;
		final videoDownload = _videoDownload;
		_videoDownload = null;
		final audioDownload = _audioDownload;
		_audioDownload = null;
		try {
			await player?.dispose();
		}
		finally {
			await conversion?.dispose();
			unawaited(videoDownload?.dispose());
			unawaited(audioDownload?.dispose());
		}
	}

	Future<void> _loadFullAttachment(bool background, {bool force = false}) => _lock.protect(() async {
		if (_isDisposed) {
			return;
		}
		final priority = background ? RequestPriority.functional : RequestPriority.interactive;
		if (error != null && !(force || isExceptionReAttemptable(priority, error?.$1))) {
			// Don't keep retrying
			return;
		}
		if (attachment.type.isNonMedia) {
			return;
		}
		final isReloadOfFailed = error != null;
		if (_isReallyImage && goodImageSource != null && !force && await _cachedFile?.exists() == true) {
			return;
		}
		if (attachment.usesVideoPlayer && videoPlayerController != null && !force) {
			return;
		}
		if (_videoPlayerController != null || _conversion != null || _videoDownload != null || _audioDownload != null) {
			await _stopPlayback();
			if (_isDisposed) {
				return;
			}
		}
		final settings = Settings.instance;
		_error = null;
		_goodImageSource = null;
		_goodAttachment = null;
		_hideVideoPlayerController = true;
		_cachedFile = null;
		_isFullResolution = true;
		_showLoadingProgress.value = false;
		_loadingProgressHideScheduled = false;
		notifyListeners();
		Future.delayed(isReloadOfFailed ? Duration.zero : _estimateUrlTime(Uri.parse(attachment.thumbnailUrl), attachment.type), () {
			if (_loadingProgressHideScheduled || _isDisposed) return;
			_showLoadingProgress.value = true;
		});
		try {
			_soundSourceFailed = false;
			CacheTarget? conversionTarget;
			File? converted;
			if (attachment.usesVideoPlayer && overrideSource == null) {
				conversionTarget = StreamingMP4Conversion.target(imageboard.key, attachment);
				if (!force && conversionTarget != null) {
					converted = await AttachmentCache.find(conversionTarget);
				}
			}
			SoundSource? soundSource;
			final soundUrl = attachment.soundSource;
			if (soundUrl != null && converted == null) {
				try {
					final currentBytes = ValueNotifier<int>(0);
					_soundSourceDownload = (
						currentBytes: currentBytes,
						totalBytes: null,
						uri: soundUrl
					);
					final download = await VideoServer.instance.startCachingDownload(
						client: imageboard.site.client,
						headers: getHeaders(soundUrl),
						uri: soundUrl,
						interruptible: true,
						force: force,
						onProgressChanged: (current, total) {
							if (_isDisposed) return;
							currentBytes.value = current;
							if (_soundSourceDownload?.totalBytes != total) {
								_soundSourceDownload = (
									currentBytes: currentBytes,
									totalBytes: total,
									uri: soundUrl
								);
								notifyListeners();
							}
						}
					);
					if (_isDisposed) {
						await download.dispose();
						return;
					}
					_audioDownload = download;
					final soundFile = await download.complete;
					if (_isDisposed) return;
					final scan = await MediaScan.scan(soundFile.uri); // Validate file
					soundSource = (file: soundFile, duration: scan.duration);
				}
				catch (e) {
					if (context.mounted) {
						showToast(
							context: context,
							message: 'Soundpost not working: ${e.toStringDio()}',
							icon: CupertinoIcons.volume_off
						);
					}
					_soundSourceFailed = true;
				}
				finally {
					_soundSourceDownload?.currentBytes.dispose();
					_soundSourceDownload = null;
					if (!_isDisposed) {
						notifyListeners();
					}
				}
			}
			final startTime = DateTime.now();
			final url = _goodImageSource = converted?.uri ?? await _getGoodSource(priority: priority, force: force);
			if (converted == null && soundSource == null && attachment.type == AttachmentType.image) {
				_recordUrlTime(url, attachment.type, DateTime.now().difference(startTime));
				if (url.scheme == 'file') {
					_onCacheCompleted(File.fromUri(url));
				}
				if (_isDisposed) return;
				notifyListeners();
				if ((background || force) && url.scheme != 'file') {
					final file = await imageProvider(url, priority: priority).ensureFile(refresh: force);
					_goodImageSource = file.uri;
					_onCacheCompleted(file);
				}
			}
			else {
				bool transcode = false;
				if (attachment.type == AttachmentType.webm && url.path.endsWith('.webm')) {
					transcode |= Settings.featureWebmTranscodingForPlayback && settings.webmTranscoding == WebmTranscodingSetting.always;
				}
				transcode |= url.path.endsWith('.m3u8');
				transcode |= soundSource != null;
				MediaScan? inputScan;
				if (!transcode && Settings.featureWebmTranscodingForPlayback && settings.webmTranscoding == WebmTranscodingSetting.vp9 && attachment.type == AttachmentType.webm) {
					inputScan = await MediaScan.scan(url, headers: getHeaders(url), extraCookie: site.getExtraCookie(url), deduplicateCookie: site.requiresCookieDeduplication, force: force);
					if (_isDisposed) {
						return;
					}
					transcode |= inputScan.codec == 'vp9';
				}
				if (!transcode) {
					if (url.scheme == 'file') {
						final scan = inputScan ?? await MediaScan.scan(url, force: force);
						_hasAudio = scan.hasAudio;
						final file = File.fromUri(url);
						if (isPrimary || !background) {
							await (await _ensureController()).player.open(Media(file.path), play: false);
						}
						_onCacheCompleted(file, notify: false);
					}
					else {
						final progressNotifier = ValueNotifier<double?>(null);
						final download = await VideoServer.instance.startCachingDownload(
							target: _videoTarget,
							client: imageboard.site.client,
							priority: priority,
							uri: url,
							headers: getHeaders(url),
							onCached: _onCacheCompleted,
							onProgressChanged: (currentBytes, totalBytes) {
								progressNotifier.value = currentBytes / totalBytes;
							},
							force: force,
							interruptible: attachment.thumbnailUrl.isEmpty
						);
						if (_isDisposed) {
							await download.dispose();
							return;
						}
						_videoDownload = download;
						_videoLoadingProgress = progressNotifier;
						notifyListeners();
						final proxiedUrl = download.url;
						final scan = inputScan ?? await MediaScan.scan(proxiedUrl, force: force);
						if (_isDisposed) {
							return;
						}
						_hasAudio = scan.hasAudio;
						if ((isPrimary || !background) && !kInUnitTest) {
							await (await _ensureController()).player.open(Media(proxiedUrl.toString()), play: false);
						}
						else {
							// This is a preload or something, wait for the download to finish
							await download.complete;
						}
					}
				}
				else {
					final conversion = _conversion = StreamingMP4Conversion(
						imageboard.site.client,
						url,
						headers: getHeaders(url),
						extraCookie: site.getExtraCookie(url),
						deduplicateCookie: site.requiresCookieDeduplication,
						soundSource: soundSource
					);
					final result = await conversion.start(
						attachment,
						target: _soundSourceFailed ? null : conversionTarget,
						inputScan: inputScan,
						force: force
					);
					if (_isDisposed) return;
					_hasAudio = result.hasAudio;
					if (result is StreamingMP4ConvertedFile) {
						if (isPrimary || !background) {
							await (await _ensureController()).player.open(Media(result.mp4File.path), play: false);
						}
						_onCacheCompleted(result.mp4File, notify: false);
					}
					else if (result is StreamingMP4ConversionStream) {
						if (isPrimary || !background) {
							await (await _ensureController()).player.open(Media(result.hlsStream.toString()), play: false);
						}
						_videoLoadingProgress = result.progress;
						final conversionComplete = result.mp4File.then((mp4File) {
							if (_isDisposed) {
								return;
							}
							_videoLoadingProgress = ValueNotifier(null);
							_onCacheCompleted(mp4File);
						});
						if (!isPrimary && background) {
							// Wait for full conversion during preload
							await conversionComplete;
						}
					}
					else if (result is StreamingMP4ConvertingFile) {
						_videoLoadingProgress = result.progress;
						notifyListeners();
						final mp4File = await result.mp4File;
						if (_isDisposed) {
							return;
						}
						if (isPrimary || !background) {
							await (await _ensureController()).player.open(Media(mp4File.path), play: false);
						}
						_videoLoadingProgress = ValueNotifier(null);
						_onCacheCompleted(mp4File, notify: false);
					}
					if (_videoPlayerController == null && !_soundSourceFailed && conversionTarget != null && AttachmentCache.initialized) {
						await conversion.dispose();
						_conversion = null;
					}
				}
				if (_isDisposed) return;
				final controller = _videoPlayerController;
				if (controller != null) {
					final waitForPlaying = Completer<bool>();
					final firstFrameFuture = controller.waitUntilFirstFrameRendered
						..then((_) async {
							if (await waitForPlaying.future) {
								// Wait until it actually starts
								await controller.player.stream.position.first;
							}
							_recordUrlTime(url, attachment.type, DateTime.now().difference(startTime));
							_scheduleHidingOfLoadingProgress();
							_renderedFirstFrame = true;
							notifyListeners();
						});
					_hideVideoPlayerController = false;
					if (_isDisposed || controller != _videoPlayerController) {
						waitForPlaying.complete(false);
						return;
					}
					if (settings.muteAudio.value) {
						await controller.player.setVolume(0);
						if (_isDisposed || controller != _videoPlayerController) {
							waitForPlaying.complete(false);
							return;
						}
					}
					await controller.player.setPlaylistMode(PlaylistMode.single);
					if (_isDisposed || controller != _videoPlayerController) {
						waitForPlaying.complete(false);
						return;
					}
					waitForPlaying.complete(isPrimary);
					if (isPrimary) {
						if (Platform.isAndroid) {
							// Seems to be necessary to prevent brief freeze near beginning of video
							await Future.delayed(const Duration(milliseconds: 100));
						}
						await controller.player.seek(Duration.zero);
						if (attachment.type.isVideo) {
							final error = await Future.any<String?>([
								firstFrameFuture.then((_) => null),
								_playerErrorStream.stream.firstOrNull.then((error) async {
									if (error != null) {
										// Sometimes MPV sends bogus errors when trying different decoders
										await Future.delayed(const Duration(seconds: 10));
									}
									return error;
								})
							]);
							if (error != null) {
								throw MediaPlayerException(error, controller.player.state.playlist.current);
							}
						}
						else {
							_playerErrorStream.stream.firstOrNull.then((error) async {
								if (error == null) {
									return;
								}
								// Sometimes MPV sends bogus errors when trying different decoders
								await Future.delayed(const Duration(seconds: 10));
								if (controller.player.state.position == Duration.zero && context.mounted) {
									showToast(
										context: context,
										message: error,
										icon: CupertinoIcons.exclamationmark_triangle
									);
								}
							});
						}
						if (_isDisposed || controller != _videoPlayerController) return;
						await controller.player.play();
					}
					if (_isDisposed || controller != _videoPlayerController) return;
				}
				notifyListeners();
			}
		}
		catch (e, st) {
			_error = (e, st);
			if (_isDisposed) return;
			_scheduleHidingOfLoadingProgress();
			notifyListeners();
			if (background) {
				rethrow;
			}
		}
	});

	Future<void> loadFullAttachment() => _loadFullAttachment(false);

	Future<void> reloadFullAttachment() => _loadFullAttachment(false, force: true);

	ExtendedFileImageProvider _fileImage(File file) => ExtendedFileImageProvider(file, imageCacheName: attachment.id);

	Future<void> preloadFullAttachment({bool decodeImage = false}) async {
		await _loadFullAttachment(true);
		final file = _cachedFile;
		if (decodeImage && file != null && _isReallyImage && !_isDisposed && context.mounted) {
			await precacheImage(_fileImage(file), context);
		}
	}

	static Future<void> preloadThreadAttachment({
		required BuildContext context,
		required Imageboard imageboard,
		required Attachment attachment,
		required bool full,
		required bool thumbnail
	}) async {
		final controller = AttachmentViewerController(
			context: context,
			attachment: attachment,
			checkImageCache: false,
			imageboard: imageboard
		);
		try {
			await Future.wait([
				if (full)
					controller.preloadFullAttachment(),
				if (thumbnail)
					controller._preloadThumbnail()
			]);
		}
		finally {
			controller.dispose();
		}
	}

	Future<void> _preloadThumbnail() async {
		final url = attachment.thumbnailUrl;
		final uri = Uri.parse(url);
		if (url == attachment.url) {
			await imageProvider(uri).ensureFile();
			return;
		}
		await CNetworkImageProvider(
			url,
			cache: true,
			client: site.client,
			onCacheMiss: (file) => AttachmentCache.restoreThumbnail(imageboard.key, attachment, file),
			headers: getHeaders(uri),
			priority: RequestPriority.functional
		).getNetworkImageData();
		await AttachmentCache.storeOfflineThumbnail(imageboard.key, attachment);
	}

	void _onCacheCompleted(File file, {bool notify = true}) {
		if (_isDisposed) return;
		_cachedFile = file;
		if (attachment.soundSource == null) {
			attachment.sizeInBytes ??= file.statSync().size;
		}
		_scheduleHidingOfLoadingProgress();
		if (notify) {
			notifyListeners();
		}
	}

	Future<void> tryArchives() async {
		_checkArchives = true;
		await reloadFullAttachment();
	}

	String _formatPosition(Duration position, Duration duration) {
		return '${position.inMinutes.toString()}:${(position.inSeconds % 60).toString().padLeft(2, '0')} / ${duration.inMinutes.toString()}:${(duration.inSeconds % 60).toString().padLeft(2, '0')}';
	}

	Future<void> onLongPressStart({required bool absolute}) async {
		if (videoPlayerController == null) {
			 return;
		}
		mediumHapticFeedback();
		_playingBeforeLongPress = videoPlayerController!.player.state.playing;
		_millisecondsBeforeLongPress = absolute ? 0 : videoPlayerController!.player.state.position.inMilliseconds;
		_currentlyWithinLongPress = true;
		Future.delayed(const Duration(milliseconds: 50), () {
			if (_currentlyWithinLongPress) {
				_overlayText = _formatPosition(videoPlayerController!.player.state.position, videoPlayerController!.player.state.duration);
				notifyListeners();
			}
		});
		notifyListeners();
		await videoPlayerController!.player.pause();
	}

	void onLongPressUpdate(double factor) {
		if (_isDisposed) {
			return;
		}
		_longPressFactor.value = factor;
	}

	Future<void> onCoalescedLongPressUpdate(double factor) async {
		if (_isDisposed) {
			return;
		}
		if (_currentlyWithinLongPress) {
			final duration = videoPlayerController!.player.state.duration.inMilliseconds;
			final newPosition = Duration(milliseconds: ((_millisecondsBeforeLongPress + (duration * factor)).clamp(0, duration)).round());
			_overlayText = _formatPosition(newPosition, videoPlayerController!.player.state.duration);
			notifyListeners();
			if (!_seeking) {
				_seeking = true;
				await videoPlayerController!.player.seek(newPosition);
				_seeking = false;
			}
		}
	}

	Future<void> onLongPressEnd() async {
		if (_playingBeforeLongPress) {
			await videoPlayerController!.player.play();
		}
		_currentlyWithinLongPress = false;
		_overlayText = null;
		notifyListeners();
	}

	void _onLongPressEdgeStart(LongPressStartDetails details) async {
		lightHapticFeedback();
		await _videoPlayerController?.player.setRate(2);
		_longPressEdgeFactor.value = 0;
		_currentlyWithinLongPressEdge = true;
		notifyListeners();
	}

	void _onLongPressEdgeMoveUpdate(double offsetDown) {
		final oldValue = _longPressEdgeFactor.value;
		_longPressEdgeFactor.value = (offsetDown / 100).clamp(0, 1);
		if (_longPressEdgeFactor.value == 1 && oldValue < 1) {
			lightHapticFeedback();
		}
	}

	void _onLongPressEdgeEnd(LongPressEndDetails details) async {
		lightHapticFeedback();
		if (_longPressEdgeFactor.value < 1) {
			await _videoPlayerController?.player.setRate(1);
		}
		_longPressEdgeFactor.value = 0;
		_currentlyWithinLongPressEdge = false;
		notifyListeners();
	}

	bool get canShare {
		if (overrideSource?.isScheme('file') ?? false) {
			return true;
		}
		return _cachedFile != null;
	}

	File getFile() {
		if (overrideSource?.isScheme('file') ?? false) {
			return File.fromUri(overrideSource!);
		}
		if (_cachedFile != null) {
			return _cachedFile!;
		}
		throw Exception('No file available');
	}

	String get cacheExt {
		if (canShare) {
			return getFile().extensionWithDot ?? attachment.ext;
		}
		return attachment.ext;
	}

	String _downloadExt(bool convertForCompatibility) {
		if (convertForCompatibility && cacheExt == '.webm') {
			return '.mp4';
		}
		return cacheExt;
	}

	String _downloadFilename(bool convertForCompatibility) {
		String filename;
		if (Settings.instance.downloadUsingServerSideFilenames) {
			filename = attachment.id.afterLast('/');
		}
		else {
			filename = overrideFilename ?? attachment.filename;
		}
		if (filename.startsWith('.')) {
			// Not able to save hidden files
			filename = ' $filename';
		}
		return filename.replaceFirst(RegExp(r'\.[^.]+$'), '') + _downloadExt(convertForCompatibility);
	}

	Future<File> _moveToShareCache({required bool convertForCompatibility}) async {
		final newFilename = _downloadFilename(convertForCompatibility);
		File file = getFile();
		if (convertForCompatibility && cacheExt == '.webm') {
			file = await modalLoad(context, 'Converting...', (c) async {
				final conversion = MediaConversion.toMp4(file.uri);
				c.cancelToken.whenCancel.then((_) => conversion.cancel());
				listener() {
					c.progress.value = ('', conversion.progress.value);
				}
				conversion.progress.addListener(listener);
				try {
					return (await conversion.start()).file;
				}
				finally {
					conversion.progress.removeListener(listener);
				}
			}, cancellable: true, hideable: true);
		}
		final dir = await Persistence.createTemporaryDirectory();
		return await file.copy(dir.child(FileBasename.get(newFilename)));
	}

	Future<void> share(Rect? sharePosition) async {
		final bool convertForCompatibility;
		if (cacheExt == '.webm') {
			final choice = await showAdaptiveDialog<bool>(
				barrierDismissible: true,
				context: context,
				builder: (context) => AdaptiveAlertDialog(
					title: const Text('Which format?'),
					content: const Padding(
						padding: EdgeInsets.only(top: 16),
						child: Text('Share the video in its original WEBM form, or convert it to MP4 for compatibility with other apps and services?')
					),
					actions: [
						AdaptiveDialogAction(
							onPressed: () => Navigator.pop(context, false),
							child: const Text('WEBM')
						),
						AdaptiveDialogAction(
							onPressed: () => Navigator.pop(context, true),
							child: const Text('MP4')
						),
						AdaptiveDialogAction(
							onPressed: () => Navigator.pop(context),
							child: const Text('Cancel')
						)
					]
				)
			);
			if (!context.mounted || choice == null) {
				return;
			}
			convertForCompatibility = choice;
		}
		else {
			convertForCompatibility = false;
		}
		final path = (await _moveToShareCache(convertForCompatibility: convertForCompatibility)).path;
		if (!context.mounted) return;
		await shareOne(
			context: context,
			text: path,
			type: "file",
			sharePositionOrigin: sharePosition
		);
	}

	Future<void> translate() async {
		final rawBlocks = await recognizeText(getFile());
		final translated = await batchTranslate(rawBlocks.map((r) => r.text).toList(), toLanguage: Settings.instance.translationTargetLanguage, interactive: true);
		_textBlocks = rawBlocks.asMap().entries.map((e) => (
			text: e.key >= translated.length ? 'Nothing for ${e.key} (${translated.length}' : translated[e.key],
			rect: e.value.rect
		)).toList();
		notifyListeners();
	}

	Future<String?> download({bool force = false, bool saveAs = false, String? dir}) async {
		if (_isDownloaded && !force && dir == null) return null;
		final settings = Settings.instance;
		final convertForCompatibility = Platform.isIOS && !_isReallyImage;
		String filename = _downloadFilename(convertForCompatibility);
		final isRedownload = _isDownloaded;
		_isDownloaded = true; // Lazy lock against concurrent download
		bool successful = false;
		try {
			if (saveAs) {
				final sourcePath = Platform.isIOS ? (await _moveToShareCache(convertForCompatibility: convertForCompatibility)).path : getFile().path;
				if (!context.mounted) {
					return null;
				}
				final path = await saveFileAs(
					context: context,
					type: _isReallyImage ? SaveAsFileType.image : SaveAsFileType.video,
					sourcePath: sourcePath,
					destinationName: filename
				);
				successful = path != null;
			}
			else {
				final destination = dir ?? (Settings.gallerySavePathSetting.value ??= await pickGallerySavePath(context));
				if (destination != null) {
					if (destination.startsWith(kGallerySavePathGalleryPrefix)) {
						final albumNameFromPath = Uri.decodeFull(destination.substring(kGallerySavePathGalleryPrefix.length)).nonEmptyOrNull;
						AssetPathEntity? album;
						final albumName = dir != null ? albumNameFromPath : settings.gallerySavePathOrganizing.albumNameFor(this, albumNameFromPath);
						if (albumName != null) {
							final existingAlbums = await PhotoManager.getAssetPathList(type: RequestType.common);
							album = existingAlbums.tryFirstWhere((album) => album.name == albumName);
							album ??= await PhotoManager.editor.darwin.createAlbum(albumName);
						}
						final shareCachedFile = await _moveToShareCache(convertForCompatibility: convertForCompatibility);
						final asAsset = _isReallyImage ? 
							await PhotoManager.editor.saveImageWithPath(shareCachedFile.path, title: filename) :
							await PhotoManager.editor.saveVideo(shareCachedFile, title: filename);
						if (asAsset == null) {
							throw Exception('Failed to save to gallery');
						}
						if (album != null) {
							await PhotoManager.editor.copyAssetToPath(asset: asAsset, pathEntity: album);
						}
						successful = true;
					}
					else {
						File source = getFile();
						try {
							// saveFile may modify name if there is a collision
							filename = await saveFile(
								sourcePath: source.path,
								destinationDir: destination,
								destinationSubfolders: dir != null ? [] : settings.gallerySavePathOrganizing.subfoldersFor(this),
								destinationName: filename
							);
							_isDownloaded = true;
							successful = true;
						}
						on DirectoryNotFoundException {
							_isDownloaded = isRedownload;
							if (dir == null) {
								Settings.gallerySavePathSetting.value = null;
							}
							rethrow;
						}
						on InsufficientPermissionException {
							_isDownloaded = isRedownload;
							if (dir == null) {
								Settings.gallerySavePathSetting.value = null;
							}
							rethrow;
						}
					}
				}
			}
		}
		finally {
			_isDownloaded = successful;
		}
		if (successful) {
			onDownloaded?.call();
		}
		notifyListeners();
		return successful ? filename : null;
	}

	Future<void> _seekRelative(double factor) async {
		final controller = _videoPlayerController;
		if (controller == null) {
			return;
		}
		final totalDuration = controller.player.state.duration;
		final seekDuration = (totalDuration * factor).clamp(const Duration(seconds: -5), const Duration(seconds: 5));
		final newPosition = (controller.player.state.position + seekDuration).clamp(Duration.zero, totalDuration);
		await controller.player.seek(newPosition);
		if (_isDisposed) {
			return;
		}
		final overlayText = _overlayText = _formatPosition(newPosition, totalDuration);
		notifyListeners();
		await Future.delayed(const Duration(seconds: 1));
		if (!_isDisposed && _overlayText == overlayText) {
			_overlayText = null;
			notifyListeners();
		}
	}

	Future<void> seekForward() => _seekRelative(0.2);

	Future<void> seekBackward() => _seekRelative(-0.2);

	void _doForceBrowserForExternalUrl() {
		_forceBrowserForExternalUrl = true;
		notifyListeners();
	}

	@override
	void dispose() {
		_isDisposed = true;
		super.dispose();
		Wakelock.release(this);
		_showLoadingProgress.dispose();
		unawaited(_stopPlayback());
		_longPressFactor.dispose();
		_longPressEdgeFactor.dispose();
		_videoControllers.remove(this);
		_playerErrorStream.close();
		if (_goodImageSource case final url? when attachment.usesVideoPlayer) {
			VideoServer.instance.interruptOngoingDownloadFromUri(url, target: _videoTarget);
		}
		final downloadingSoundUri = _soundSourceDownload?.uri;
		if (downloadingSoundUri != null) {
			VideoServer.instance.interruptOngoingDownloadFromUri(downloadingSoundUri);
		}
	}

	@override
	String toString() => 'AttachmentViewerController(attachment: $attachment)';
}

class AttachmentViewer extends StatelessWidget {
	final AttachmentViewerController controller;
	final Iterable<int> semanticParentIds;
	final int postId;
	final ValueChanged<double>? onScaleChanged;
	final bool fill;
	final VoidCallback? onTap;
	final bool allowContextMenu;
	final EdgeInsets layoutInsets;
	final bool useHeroDestinationWidget;
	final bool allowGestures;
	final bool heroOtherEndIsBoxFitCover;
	final bool videoThumbnailMicroPadding;
	final bool onlyRenderVideoWhenPrimary;
	final List<ContextMenuAction> additionalContextMenuActions;
	final double? maxWidth;
	final BoxFit fit;
	final bool autoRotate;
	final bool showDownloadButtonWhenThumbnail;

	const AttachmentViewer({
		required this.controller,
		required this.semanticParentIds,
		required this.postId,
		this.onScaleChanged,
		this.onTap,
		this.fill = true,
		this.allowContextMenu = true,
		this.layoutInsets = EdgeInsets.zero,
		this.useHeroDestinationWidget = false,
		this.allowGestures = true,
		required this.heroOtherEndIsBoxFitCover,
		this.videoThumbnailMicroPadding = true,
		this.onlyRenderVideoWhenPrimary = false,
		this.additionalContextMenuActions = const [],
		this.maxWidth,
		this.fit = BoxFit.contain,
		this.autoRotate = false,
		this.showDownloadButtonWhenThumbnail = true,
		Key? key
	}) : super(key: key);

	Attachment get attachment => controller.attachment;

	Object get _tag => TaggedAttachment(
		imageboard: controller.imageboard,
		attachment: attachment,
		semanticParentIds: semanticParentIds,
		postId: postId
	);

	Widget _centeredLoader({
		required bool active,
		required double? value,
		required bool useRealKey,
		bool force = false
	}) => Builder(
		builder: (context) => Center(
			child: RotatedBox(
				quarterTurns: _rotate90DegreesClockwise ? 1 : 0,
				child: AnimatedSwitcher(
					duration: const Duration(milliseconds: 300),
					child: active ? TweenAnimationBuilder<double>(
						tween: Tween(begin: 0, end: (!force && (controller.cacheCompleted || controller._renderedFirstFrame)) ? 0 : 1),
						duration: const Duration(milliseconds: 250),
						curve: Curves.ease,
						builder: (context, v, child) => Transform.scale(
							scale: v,
							child: child
						),
						child: CircularLoadingIndicator(
							key: useRealKey ? controller.loadingSpinnerKey : null,
							value: value
						)
					) : ((controller.cacheCompleted || controller._renderedFirstFrame || !showDownloadButtonWhenThumbnail) ? const SizedBox.shrink() : Icon(
						CupertinoIcons.arrow_down_circle,
						size: 60,
						color: ChanceTheme.primaryColorOf(context)
					))
				)
			)
		)
	);

	Tween<Rect?> _createRectTween(Rect? startRect, Rect? endRect) {
		if (startRect != null &&
				endRect != null &&
				DateTime.now().difference(_heroRectCache[attachment.globalId]?.$1 ?? DateTime(2000)) > const Duration(milliseconds: 300)) {
			if (useHeroDestinationWidget) {
				// This is AttachmentViewer -> AttachmentViewer
				if (startRect.topLeft == Offset.zero) {
					// This is a pop, need to shrink the startRect as the child does not have layoutInsets
					startRect = layoutInsets.deflateRect(startRect);
				}
				else {
					// This is a push, need to grow the startRect as the child has LayoutInsets
					startRect = layoutInsets.inflateRect(startRect);
				}
			}
			else if ((attachment.type == AttachmentType.image || attachment.type.isVideo) && attachment.soundSource == null) {
				// This is AttachmentThumbnail -> AttachmentViewer
				// Need to deflate the rect as AttachmentThumbnail does not know about the layoutInsets
				endRect = layoutInsets.deflateRect(endRect);
			}
			if ((useHeroDestinationWidget ? fit == BoxFit.cover : heroOtherEndIsBoxFitCover) &&
					attachment.width != null &&
					attachment.height != null) {
				// The flight child will try to cover its rect. Need to restrict it based on the image aspect ratio.
				final fittedEndSize = applyBoxFit(BoxFit.contain, Size(attachment.width!.toDouble(), attachment.height!.toDouble()), endRect.size).destination;
				endRect = Alignment.center.inscribe(fittedEndSize, endRect);
			}
			_heroRectCache[attachment.globalId] = (DateTime.now(), startRect, endRect);
		}
		return CurvedRectTween(
			curve: Curves.ease,
			begin: _heroRectCache[attachment.globalId]?.$2 ?? startRect,
			end: _heroRectCache[attachment.globalId]?.$3 ?? endRect
		);
	}

	bool get _rotate90DegreesClockwise {
		if (!autoRotate || attachment.type.isNonMedia) {
			return false;
		}
		final displaySize = PlatformDispatcher.instance.views.first.physicalSize;
		final displayIsLandscape = displaySize.width > displaySize.height;
		return attachment.aspectRatio != 1 && displayIsLandscape != (attachment.aspectRatio > 1);
	}

	Widget _heroBuilder(Widget result) {
		return Hero(
			tag: _tag,
			flightShuttleBuilder: (ctx, animation, direction, from, to) => useHeroDestinationWidget ? to.widget : from.widget,
			createRectTween: _createRectTween,
			child: result
		);
	}

	GestureConfig _createGestureConfig() => GestureConfig(
		inPageView: true,
		gestureDetailsIsChanged: (details) {
			if (details?.totalScale != null) {
				onScaleChanged?.call(details!.totalScale!);
			}
		},
		hitTestBehavior: HitTestBehavior.translucent,
		maxScale: 5 * max(attachment.aspectRatio, 1/attachment.aspectRatio)
	);

	Widget _buildDoubleTapDragDetector({
		required Widget child,
	}) {
		void onDoubleTap(ExtendedImageGestureState state) {
			if (controller.error != null) {
				// Don't allow it
				return;
			}
			if (attachment.usesVideoPlayer && Settings.instance.doubleTapToSeekVideo) {
				final center = state.context.globalPaintBounds?.center ?? MediaQuery.sizeOf(state.context).center(Offset.zero);
				final tap = state.pointerDownPosition;
				if (tap != null) {
					if (_rotate90DegreesClockwise) {
						if (tap.dy < center.dy) {
							controller.seekBackward();
						}
						else if (center.dy < tap.dy) {
							controller.seekForward();
						}
					}
					else {
						if (tap.dx < center.dx) {
							controller.seekBackward();
						}
						else if (center.dx < tap.dx) {
							controller.seekForward();
						}
					}
				}
				return;
			}
			final old = state.gestureDetails!;
			if ((old.totalScale ?? 1) > 1) {
				state.gestureDetails = GestureDetails(
					offset: Offset.zero,
					totalScale: 1,
					actionType: ActionType.zoom
				);
			}
			else {
				double autozoomScale = 2.0;
				if (attachment.width != null && attachment.height != null) {
					double screenAspectRatio = MediaQuery.sizeOf(state.context).width / MediaQuery.sizeOf(state.context).height;
					double attachmentAspectRatio = attachment.width! / attachment.height!;
					double fillZoomScale = screenAspectRatio / attachmentAspectRatio;
					autozoomScale = max(autozoomScale, max(fillZoomScale, 1 / fillZoomScale));
				}
				autozoomScale = min(autozoomScale, 5);
				final center = Offset(MediaQuery.sizeOf(state.context).width / 2, MediaQuery.sizeOf(state.context).height / 2);
				state.gestureDetails = GestureDetails(
					offset: (state.pointerDownPosition! * autozoomScale - center).scale(-1, -1),
					totalScale: autozoomScale,
					actionType: ActionType.zoom
				);
			}
		}
		return DoubleTapDragDetector(
			shouldStart: () => attachment.type.isZoomable && controller.isFullResolution && allowGestures,
			onSingleTap: onTap,
			onDoubleTapDrag: (details) {
				if (controller.gestureKey.currentState == null) {
					return;
				}
				final state = controller.gestureKey.currentState!;
				final scaleBefore = state.gestureDetails!.totalScale!;
				final offsetBefore = state.gestureDetails!.offset!;
				final logicalAnchor = controller._doubleTapDragAnchor ??= ((details.localPosition - offsetBefore) / scaleBefore);
				if (controller._longPressMode == null) {
					if (details.offsetFromOrigin.distance > 24) {
						final dragIsHorizontal = details.offsetFromOrigin.dx.abs() > details.offsetFromOrigin.dy.abs();
						if (attachment.usesVideoPlayer && (dragIsHorizontal ^ _rotate90DegreesClockwise)) {
							lightHapticFeedback();
							controller._longPressMode = _LongPressMode.scrub;
							controller.onLongPressStart(absolute: false);
						}
						else {
							controller._longPressMode = _LongPressMode.zoom;
						}
					}
				}
				if (controller._longPressMode == _LongPressMode.zoom) {
					final anchorBefore = (logicalAnchor * scaleBefore) + offsetBefore;
					final delta = _rotate90DegreesClockwise ? details.localDelta.dx : details.localDelta.dy;
					final scaleAfter = (state.gestureDetails!.totalScale! * (1 + (0.005 * delta))).clamp(1.0, state.imageGestureConfig?.maxScale ?? 5.0);
					final offsetAfter = anchorBefore - (logicalAnchor * scaleAfter);
					state.gestureDetails = GestureDetails(
						offset: offsetAfter,
						totalScale: scaleAfter,
						actionType: ActionType.zoom
					);
				}
				else if (controller._longPressMode == _LongPressMode.scrub) {
					final factor = _rotate90DegreesClockwise
						? details.offsetFromOrigin.dy / (MediaQuery.sizeOf(controller.context).height / 2)
						: details.offsetFromOrigin.dx / (MediaQuery.sizeOf(controller.context).width / 2);
					controller.onLongPressUpdate(factor);
				}
			},
			onDoubleTapDragEnd: (details) {
				if (details.localOffsetFromOrigin.distance < 1 && controller.gestureKey.currentState != null) {
					onDoubleTap(controller.gestureKey.currentState!);
				}
				if (controller._longPressMode == _LongPressMode.scrub) {
					lightHapticFeedback();
					controller.onLongPressEnd();
				}
				controller._doubleTapDragAnchor = null;
				controller._longPressMode = null;
			},
			child: child
		);
	}

	bool _canScaleImage(GestureDetails? gestureDetails) {
		return controller.attachment.type.isZoomable && allowGestures && controller.error == null;
	}

	Widget _buildContextMenu(BuildContext context, Widget Function({required bool inContextMenu}) buildChild) {
		return ContextMenu(
			actions: [
				ContextMenuAction(
					trailingIcon: CupertinoIcons.cloud_download,
					onPressed: controller.cacheCompleted ? () async {
						final download = !controller.isDownloaded || (await confirm(context, 'Redownload?'));
						if (!download) return;
						final filename = await controller.download(force: true);
						if (filename != null && context.mounted) {
							showToast(context: context, message: 'Downloaded $filename', icon: CupertinoIcons.cloud_download);
						}
					} : null,
					child: const Text('Download')
				),
				if (isSaveFileAsSupported) ContextMenuAction(
					trailingIcon: Icons.folder,
					onPressed: controller.cacheCompleted ? () async {
						final filename = await controller.download(force: true, saveAs: true);
						if (filename != null && context.mounted) {
							showToast(context: context, message: 'Downloaded $filename', icon: Icons.folder);
						}
					} : null,
					child: const Text('Download to...')
				),
				ContextMenuAction(
					trailingIcon: Adaptive.icons.share,
					onPressed: controller.cacheCompleted ? () async {
						await controller.share(controller.contextMenuShareButtonKey.currentContext?.globalSemanticBounds);
					} : null,
					key: controller.contextMenuShareButtonKey,
					child: const Text('Share')
				),
				ContextMenuAction(
					key: controller.contextMenuShareLinkButtonKey,
					child: const Text('Share link'),
					trailingIcon: CupertinoIcons.link,
					onPressed: () async {
						final text = controller.goodImagePublicSource.toString();
						await shareOne(
							context: context,
							text: text,
							type: "text",
							sharePositionOrigin: controller.contextMenuShareLinkButtonKey.currentContext?.globalSemanticBounds
						);
					}
				),
				if (attachment.type == AttachmentType.image && isTextRecognitionSupported) ContextMenuAction(
					trailingIcon: Icons.translate,
					onPressed: () async {
						try {
							await modalLoad(context, 'Translating...', (c) => controller.translate().timeout(const Duration(seconds: 10)));
						}
						catch (e, st) {
							if (context.mounted) {
								alertError(context, e, st);
							}
						}
					},
					child: const Text('Translate')
				),
				...buildImageSearchActions(context, controller.imageboard, [attachment]),
				if (context.select<Settings, bool>((p) => p.isMD5Hidden(attachment.md5))) ContextMenuAction(
					trailingIcon: CupertinoIcons.eye_slash_fill,
					onPressed: () {
						Settings.instance.unHideByMD5s([attachment.md5]);
						Settings.instance.didEdit();
					},
					child: const Text('Unhide by image')
				)
				else ContextMenuAction(
					trailingIcon: CupertinoIcons.eye_slash,
					onPressed: () async {
						Settings.instance.hideByMD5(attachment.md5);
						Settings.instance.didEdit();
					},
					child: const Text('Hide by image')
				),
				...additionalContextMenuActions
			],
			child: buildChild(inContextMenu: false),
			trimStartRect: (rect) {
				// Remove the layoutInsets
				final laidOut = layoutInsets.deflateRect(rect);
				// Clip to aspectRatio
				final size = RenderAspectRatio(aspectRatio: _rotate90DegreesClockwise ? (1 / attachment.aspectRatio) : attachment.aspectRatio).getDryLayout(BoxConstraints.loose(laidOut.size));
				return Rect.fromCenter(
					center: laidOut.center,
					width: size.width,
					height: size.height
				);
			},
			previewBuilder: (context, child) => AspectRatio(
				aspectRatio: _rotate90DegreesClockwise ? (1 / attachment.aspectRatio) : attachment.aspectRatio,
				child: buildChild(inContextMenu: true)
			)
		);
	}

	Widget _buildImage(BuildContext context, Size? size, bool passedFirstBuild) {
		// ExtendedImage moves the Hero into the gesture widget when decoding finishes.
		Widget buildImageHero(Widget child, {bool inContextMenu = false}) => KeyedSubtree(
			key: inContextMenu ? null : controller.heroKey,
			child: _heroBuilder(child)
		);
		Uri source = controller.overrideSource ?? Uri.parse(attachment.thumbnailUrl);
		final goodSource = controller.goodImageSource;
		if (goodSource != null && (passedFirstBuild || controller._cachedFile != null || source.toString().length < 6)) {
			source = goodSource;
		}
		final theme = context.watch<SavedTheme>();
		if (source.toString().isEmpty) {
			return ExtendedImageSlidePageHandler(
				heroBuilderForSlidingPage: controller.isPrimary ? buildImageHero : null,
				child: Center(
					child: AspectRatio(
						aspectRatio: attachment.aspectRatio,
						child: ColoredBox(
							color: theme.barColor
						)
					)
				)
			);
		}
		final isThumbnail = source.toString() == attachment.thumbnailUrl && attachment.thumbnailUrl != attachment.url;
		ImageProvider image;
		if (source.scheme == 'file') {
			image = controller._fileImage(File.fromUri(source));
		}
		else if (isThumbnail) {
			image = CNetworkImageProvider(
				attachment.thumbnailUrl,
				cache: true,
				client: controller.site.client,
				onCacheMiss: (file) => AttachmentCache.restoreThumbnail(controller.imageboard.key, attachment, file),
				priority: controller.isPrimary ? RequestPriority.interactive : RequestPriority.functional,
				headers: controller.getHeaders(source)
			);
		}
		else {
			image = controller.imageProvider(
				source,
				priority: controller.isPrimary ? RequestPriority.interactive : RequestPriority.functional
			);
		}
		if (maxWidth != null) {
			image = ExtendedResizeImage(
				image,
				maxBytes: 800 << 10,
				width: maxWidth!.ceil()
			);
		}
		Widget buildChild({required bool inContextMenu}) => ValueListenableBuilder(
			valueListenable: controller.showLoadingProgress,
			builder: (context, showLoadingProgress, _) => AbsorbPointer(
				absorbing: !allowGestures,
				child: ExtendedImage(
					image: image,
					extendedImageGestureKey: inContextMenu ? null : controller.gestureKey,
					canScaleImage: _canScaleImage,
					color: const Color.fromRGBO(238, 242, 255, 1),
					colorBlendMode: BlendMode.dstOver,
					enableSlideOutPage: true,
					gaplessPlayback: true,
					fit: fit,
					mode: ExtendedImageMode.gesture,
					width: size?.width ?? double.infinity,
					height: size?.height ?? double.infinity,
					enableLoadState: true,
					handleLoadingProgress: true,
					layoutInsets: inContextMenu ? EdgeInsets.zero : layoutInsets,
					afterPaintImage: (
						key: controller.textBlocks.toString(),
						fn: (canvas, rect, image, paint) {
							final transform = Matrix4.identity();
							transform.setFromTranslationRotationScale(Vector3(rect.left, rect.top, 0), Quaternion.identity(), Vector3(rect.width / image.width, rect.height / image.height, 0));
							for (final block in controller.textBlocks) {
								// Assume the text is always one line
								final transformedRect = MatrixUtils.transformRect(transform, block.rect);
								double fontSize = 14;
								final builder1 = ui.ParagraphBuilder(ui.ParagraphStyle())..pushStyle(ui.TextStyle(fontSize: fontSize))..addText(block.text)..pop();
								final paragraph1 = builder1.build();
								paragraph1.layout(const ui.ParagraphConstraints(width: double.infinity));
								fontSize *= min(transformedRect.width / paragraph1.maxIntrinsicWidth, transformedRect.height / paragraph1.height);
								final builder2 = ui.ParagraphBuilder(ui.ParagraphStyle())..pushStyle(ui.TextStyle(fontSize: fontSize, color: Colors.black))..addText(block.text)..pop();
								final paragraph2 = builder2.build();
								paragraph2.layout(const ui.ParagraphConstraints(width: double.infinity));
								canvas.drawRect(transformedRect, Paint()..color = Colors.white.withValues(alpha: 1));
								canvas.drawParagraph(paragraph2, transformedRect.topLeft + Offset(0, max(0, (paragraph2.height - transformedRect.height) / 2)));
							}
						}
					),
					rotate90DegreesClockwise: _rotate90DegreesClockwise,
					loadStateChanged: (loadstate) {
						void tryUpdatingAttachment() {
							if (attachment.width != null && attachment.height != null) {
								return;
							}
							final image = loadstate.extendedImageInfo?.image;
							if (image != null) {
								attachment.width ??= image.width;
								attachment.height ??= image.height;
								// Now we know the dimensions of the image, maybe we want to allow more zoom
								final aspectRatio = attachment.aspectRatio;
								controller.gestureKey.currentState?.imageGestureConfig?.maxScale = 5 * max(aspectRatio, 1/aspectRatio);
							}
						}
						// We can't rely on loadstate.extendedImageLoadState because of using gaplessPlayback
						if (!controller.cacheCompleted || showLoadingProgress || loadstate.extendedImageLoadState == LoadState.failed) {
							if (loadstate.extendedImageLoadState == LoadState.failed && controller.isFullResolution) {
								// This is to handle successful download of corrupt image
								final e = loadstate.lastException;
								final st = loadstate.lastStack;
								if (e != null && st != null && !e.toStringDio().contains(attachment.thumbnailUrl)) {
									// Make sure this isn't an exception for the thumb
									controller._error ??= (e, st);
								}
							}
							double? loadingValue;
							if (controller.cacheCompleted) {
								loadingValue = 1;
							}
							else {
								final image = loadstate.extendedImageInfo?.image;
								if (isThumbnail) {
									controller._thumbnail = image;
								}
								final progress = loadstate.loadingProgress;
								if (progress == null && image != null && image != controller._thumbnail) {
									loadingValue = 1;
									tryUpdatingAttachment();
									if (source.scheme != 'file') {
										AttachmentCache.find(controller.imageTarget).then((file) {
											if (file != null) {
												controller._onCacheCompleted(file);
											}
										});
									}
								}
								else {
									loadingValue = switch (loadstate.loadingProgress) {
										ImageChunkEvent p => p.cumulativeBytesLoaded / (p.expectedTotalBytes ?? attachment.sizeInBytes ?? switch ((attachment.width, attachment.height)) {
											(int w, int h) => w * h * 0.3,
											_ => 1e6
										}),
										null => null
									};
								}
							}
							Widget buildContent(BuildContext context, Widget? _) {
								Widget child = const SizedBox.shrink();
								if (controller.error case (Object e, StackTrace st)) {
									child = Center(
										child: Padding(
											padding: const EdgeInsets.all(32),
											child: ErrorMessageCard(e.toStringDio(), remedies: {
													'Retry': () => controller.reloadFullAttachment(),
													'Open browser': () => openBrowser(context, controller._goodImageSource ?? Uri.parse(controller.attachment.url), useGalleryIfPossible: false),
													...generateBugRemedies(e, st, context, afterFix: controller.reloadFullAttachment),
													if (controller.canCheckArchives && !controller.checkArchives) 'Try archives': () => controller.tryArchives()
												}
											)
										)
									);
								}
								else if (controller.gestureKey.currentState?.extendedImageSlidePageState?.popping != true && (showLoadingProgress || !controller.isFullResolution)) {
									child = _centeredLoader(
										active: controller.isFullResolution,
										value: loadingValue,
										useRealKey: !inContextMenu
									);
								}
								return Positioned.fill(
									child: Transform.scale(
										scale: controller.gestureKey.currentState?.extendedImageSlidePageState?.scale ?? 1,
										child: Transform.translate(
											offset: controller.gestureKey.currentState?.extendedImageSlidePageState?.offset ?? Offset.zero,
											child: child
										)
									)
								);
							}
							return Stack(
								children: [
									if (loadstate.extendedImageLoadState == LoadState.completed) loadstate.completedWidget
									else Center(
										child: AspectRatio(
											aspectRatio: attachment.aspectRatio,
											child: Container(
												color: theme.barColor,
												alignment: Alignment.center
											)
										)
									),
									if (controller.redrawGestureListenable != null) AnimatedBuilder(
										animation: controller.redrawGestureListenable!,
										builder: buildContent
									)
									else buildContent(context, null)
								]
							);
						}
						else if (
							// We may load an anonymous image from disk cache, if we loaded it before
							// But the fakeAttachment will be new, need to re-fill its fields
							controller.cacheCompleted
							&& loadstate.extendedImageLoadState == LoadState.completed
							&& !isThumbnail
						) {
							tryUpdatingAttachment();
						}
						return null;
					},
					initGestureConfigHandler: (state) => _createGestureConfig(),
					heroBuilderForSlidingPage: controller.isPrimary ? (child) => buildImageHero(child, inContextMenu: inContextMenu) : null
				)
			)
		);
		return _buildDoubleTapDragDetector(
			child: !allowContextMenu ? buildChild(inContextMenu: false) : _buildContextMenu(context, buildChild)
		);
	}

	double get aspectRatio {
		final videoPlayerAspectRatio = controller.videoPlayerController?.player.state.aspectRatio;
		if (videoPlayerAspectRatio != null && videoPlayerAspectRatio != 1) {
			// Sometimes 1.00 is returned when player is not yet loaded
			return videoPlayerAspectRatio;
		}
		if (attachment.width != null && attachment.height != null) {
			return attachment.width! / attachment.height!;
		}
		return 1;
	}

	Widget _buildVideo(BuildContext context, Size? size) {
		final rotate90DegreesClockwise = _rotate90DegreesClockwise;
		final soundSourceDownload = controller._soundSourceDownload;
		Widget buildChild({required bool inContextMenu}) {
			Widget alignWithPage({required Widget child, required Alignment alignment}) => Positioned.fill(
				child: AnimatedBuilder(
					animation: controller.redrawGestureListenable ?? const AlwaysStoppedAnimation(null),
					builder: (context, _) => Padding(
						padding: inContextMenu ? EdgeInsets.zero : layoutInsets,
						child: Transform.translate(
							offset: controller.gestureKey.currentState?.extendedImageSlidePageState?.offset ?? Offset.zero,
							child: Transform.scale(
								scale: (controller.gestureKey.currentState?.extendedImageSlidePageState?.scale ?? 1),
								child: Align(
									alignment: alignment,
									child: child
								)
							)
						)
					)
				)
			);
			Widget centerWithPage({required Widget child}) => alignWithPage(child: child, alignment: Alignment.center);
			return AbsorbPointer(
				absorbing: !allowGestures,
				child: Stack(
					alignment: Alignment.center,
					children: [
						Positioned.fill(
							child: AnimatedBuilder(
								animation: controller,
								builder: (context, _) {
									if (controller.cacheCompleted || controller.overrideSource == null) {
										// Needed to enable tapping to reveal chrome via an ancestor GestureDetector
										return const AbsorbPointer();
									}
									// For reddit videos or random hotlinked stuff
									return Center(
										child: AspectRatio(
											aspectRatio: rotate90DegreesClockwise ? (1 / controller.attachment.aspectRatio) : controller.attachment.aspectRatio,
											child: Container(
												color: Settings.instance.theme.barColor
											)
										)
									);
								}
							)
						),
						if (controller.videoPlayerController != null && allowGestures && Settings.instance.doubleTapToSeekVideo) Positioned.fill(
							child: Flex(
								direction: rotate90DegreesClockwise ? Axis.vertical : Axis.horizontal,
								children: [
									Expanded(
										child: GestureDetector(
											onDoubleTap: controller.seekBackward
										)
									),
									Expanded(
										child: GestureDetector(
											onDoubleTap: controller.seekForward
										)
									)
								],
							)
						),
						Positioned.fill(
							child: ExtendedImageGestureWidget(
								heroBuilderForSlidingPage: controller.isPrimary ? _heroBuilder : null,
								key: inContextMenu ? null : controller.gestureKey,
								layoutInsets: inContextMenu ? EdgeInsets.zero : layoutInsets,
								fit: fit,
								canScaleImage: _canScaleImage,
								initGestureConfigHandler: () => _createGestureConfig(),
								child: _buildDoubleTapDragDetector(
									child: RotatedBox(
										quarterTurns: rotate90DegreesClockwise ? 1 : 0,
										child: Stack(
											alignment: Alignment.center,
											children: [
												if (controller.overrideSource == null) Padding(
													// Sometimes it's very slightly off from the video.
													// This errs to have it too small rather than too large.
													padding: videoThumbnailMicroPadding ? const EdgeInsets.all(1) : EdgeInsets.zero,
													child: AttachmentThumbnail(
														attachment: attachment,
														width: attachment.width?.toDouble(),
														height: attachment.height?.toDouble(),
														gaplessPlayback: true,
														revealSpoilers: true,
														site: controller.site,
														mayObscure: false
													)
												),
												ValueListenableBuilder(
													valueListenable: controller.videoPlayerController?.notifier ?? const StoppedValueListenable<PlatformVideoController?>(null),
													builder: (context, pvc, placeholder) {
														return ValueListenableBuilder(
															valueListenable: Combining2ValueListenable(
																child1: pvc?.id ?? const StoppedValueListenable<int?>(null),
																child2: pvc?.rect ?? const StoppedValueListenable<Rect?>(null),
																combine: (id, rect) => (id, rect)
															),
															builder: (context, data, placeholder) {
																final (id, rect) = data;
																if (id == null || rect == null || (rect.width <= 1 && rect.height <= 1)) {
																	return placeholder!;
																}
																return SizedBox(
																	width: rect.width,
																	height: rect.height,
																	child: Texture(
																		textureId: id
																	)
																);
															},
															child: placeholder
														);
													},
													child: const SizedBox.shrink()
												)
											]
										))
								)
						)),
						if (attachment.type == AttachmentType.mp3) centerWithPage(
							child: Container(
								padding: const EdgeInsets.all(8),
								decoration: const BoxDecoration(
									color: Colors.black54,
									borderRadius: BorderRadius.all(Radius.circular(8))
								),
								child: IntrinsicWidth(
									child: Column(
										mainAxisSize: MainAxisSize.min,
										children: [
											const SizedBox(height: 10),
											const Row(
												mainAxisSize: MainAxisSize.min,
												children: [
													SizedBox(width: 64),
													Icon(CupertinoIcons.waveform, size: 32, color: Colors.white),
													Text(
														'Audio only',
														style: TextStyle(
															fontSize: 32,
															color: Colors.white
														)
													),
													SizedBox(width: 64)
												]
											),
											const SizedBox(height: 10),
											VideoControls(controller: controller, showMuteButton: false),
											const SizedBox(height: 10)
										]
									)
								)
							)
						),
						centerWithPage(
							child: ValueListenableBuilder(
								valueListenable: controller.showLoadingProgress,
								builder: (context, showLoadingProgress, _) => StreamBuilder(
									stream: controller.videoPlayerController?.player.stream.buffering,
									builder: (context, buffering) => LatchedBuilder(
										value: buffering.data ?? false,
										period: const Duration(milliseconds: 300),
										builder: (context, buffering) => ((showLoadingProgress || buffering) && controller._soundSourceDownload == null) ? ValueListenableBuilder(
											valueListenable: controller.videoLoadingProgress,
											builder: (context, double? loadingProgress, child) => _centeredLoader(
												active: controller.isFullResolution,
												value: (loadingProgress == 1 && buffering) ? null : loadingProgress,
												useRealKey: !inContextMenu,
												force: buffering && !controller._currentlyWithinLongPress
											)
										) : const SizedBox.shrink()
									)
								)
							)
						),
						if (soundSourceDownload != null) centerWithPage(
							child: Container(
								margin: const EdgeInsets.all(16),
								padding: const EdgeInsets.all(24),
								decoration: const BoxDecoration(
									color: Colors.black87,
									borderRadius: BorderRadius.all(Radius.circular(10))
								),
								child: IntrinsicWidth(
									child: Column(
										mainAxisSize: MainAxisSize.min,
										children: [
											const SizedBox(height: 10),
											const Row(
												mainAxisSize: MainAxisSize.min,
												children: [
													Icon(CupertinoIcons.waveform, size: 32, color: Colors.white),
													SizedBox(width: 8),
													Text(
														'Downloading sound',
														style: TextStyle(
															fontSize: 32,
															color: Colors.white
														)
													)
												]
											),
											Text('from ${soundSourceDownload.uri.host}', style: const TextStyle(
												fontSize: 24
											)),
											const SizedBox(height: 16),
											ValueListenableBuilder(
												valueListenable: soundSourceDownload.currentBytes,
												builder: (context, currentBytes, _) => SizedBox(
													width: 350,
													child: Column(
														mainAxisSize: MainAxisSize.min,
														children: [
															LinearProgressIndicator(
																value: switch (soundSourceDownload.totalBytes) {
																	int totalBytes => currentBytes / totalBytes,
																	null => null
																},
																backgroundColor: ChanceTheme.primaryColorWithBrightness20Of(context)
															),
															const SizedBox(height: 16),
															Row(
																mainAxisSize: MainAxisSize.min,
																crossAxisAlignment: CrossAxisAlignment.start,
																children: [
																	AdaptiveFilledButton(
																		onPressed: () => VideoServer.instance.interruptOngoingDownloadFromUri(soundSourceDownload.uri),
																		child: const Text('Cancel')
																	),
																	const Spacer(),
																	if (soundSourceDownload.totalBytes case int totalBytes) Text('${formatFilesize(currentBytes)} / ${formatFilesize(totalBytes)}')
																]
															)
														]
													)
												)
											),
											const SizedBox(height: 10)
										]
									)
								)
							)
						),
						alignWithPage(
							alignment: _rotate90DegreesClockwise ? Alignment.centerRight : Alignment.topCenter,
							child: AnimatedSwitcher(
								duration: const Duration(milliseconds: 250),
								child: (controller._videoPlayerController?.player.state.rate ?? 1) > 1 ? RotatedBox(
									quarterTurns: _rotate90DegreesClockwise ? 1 : 0,
									child: Container(
										padding: const EdgeInsets.all(8),
										margin: const EdgeInsets.only(
											top: 12,
											bottom: 12
										),
										decoration: const BoxDecoration(
											color: Colors.black54,
											borderRadius: BorderRadius.all(Radius.circular(32))
										),
										child: Row(
											mainAxisSize: MainAxisSize.min,
											children: [
												AnimatedSize(
													duration: const Duration(milliseconds: 100),
													child: controller._currentlyWithinLongPressEdge ? const SizedBox.shrink() : const Icon(CupertinoIcons.lock)
												),
												Stack(
													alignment: Alignment.center,
													children: [
														ValueListenableBuilder(
															valueListenable: controller._longPressEdgeFactor,
															builder: (context, value0, _) => TweenAnimationBuilder<double>(
																tween: Tween<double>(begin: 0, end: value0),
																duration: const Duration(milliseconds: 100),
																curve: Curves.ease,
																builder: (context, value1, _) => CircularProgressIndicator(
																	value: value1
																)
															)
														),
														const Text('2x', style: CommonTextStyles.bold)
													]
												)
											]
										)
									)
								) : const SizedBox.shrink()
							)
						),
						centerWithPage(
							child: AnimatedSwitcher(
								duration: const Duration(milliseconds: 250),
								child: (controller.overlayText != null) ? RotatedBox(
									quarterTurns: _rotate90DegreesClockwise ? 1 : 0,
									child: Container(
										padding: const EdgeInsets.all(8),
										margin: const EdgeInsets.only(
											top: 12,
											bottom: 12
										),
										decoration: const BoxDecoration(
											color: Colors.black54,
											borderRadius: BorderRadius.all(Radius.circular(8))
										),
										child: IntrinsicWidth(
											child: Column(
												mainAxisSize: MainAxisSize.min,
												children: [
													Text(
														controller.overlayText!,
														style: const TextStyle(
															fontSize: 32,
															color: Colors.white
														)
													)
												]
											)
										)
									)
								) : const SizedBox.shrink()
							)
						),
						if (controller.error case (Object e, StackTrace st)) centerWithPage(
							child: ErrorMessageCard(e.toStringDio(), remedies: {
								'Retry': () => controller.reloadFullAttachment(),
								'Open browser': () => openBrowser(context, controller._goodImageSource ?? Uri.parse(controller.attachment.url), useGalleryIfPossible: false),
								...generateBugRemedies(e, st, context, afterFix: controller.reloadFullAttachment),
								if (controller.canCheckArchives && !controller.checkArchives) 'Try archives': () => controller.tryArchives()
							})
						),
						if (controller.videoPlayerController != null && allowGestures && !Settings.instance.videoContextMenuInGallery) Positioned.fill(
							child: Flex(
								direction: rotate90DegreesClockwise ? Axis.vertical : Axis.horizontal,
								children: [
									Expanded(
										child: GestureDetector(
											longPressDuration: const Duration(milliseconds: 300),
											onLongPressStart: controller._onLongPressEdgeStart,
											onLongPressMoveUpdate: (x) => controller._onLongPressEdgeMoveUpdate(_rotate90DegreesClockwise ? -x.offsetFromOrigin.dx : x.offsetFromOrigin.dy),
											onLongPressEnd: controller._onLongPressEdgeEnd
										)
									),
									Expanded(
										flex: 3,
										child: GestureDetector(
											longPressDuration: const Duration(milliseconds: 300),
											onLongPressStart: (x) {
												lightHapticFeedback();
												controller._playingBeforeLongPress = controller._videoPlayerController?.player.state.playing ?? false;
												if (controller._playingBeforeLongPress) {
													controller._videoPlayerController?.player.pause();
												}
											},
											onLongPressEnd: (x) {
												lightHapticFeedback();
												if (controller._playingBeforeLongPress) {
													controller._videoPlayerController?.player.play();
												}
											}
										)
									),
									Expanded(
										child: GestureDetector(
											longPressDuration: const Duration(milliseconds: 300),
											onLongPressStart: controller._onLongPressEdgeStart,
											onLongPressMoveUpdate: (x) => controller._onLongPressEdgeMoveUpdate(_rotate90DegreesClockwise ? -x.offsetFromOrigin.dx : x.offsetFromOrigin.dy),
											onLongPressEnd: controller._onLongPressEdgeEnd
										)
									)
								],
							)
						)
					]
				)
			);
		}
		if (!(allowContextMenu && Settings.instance.videoContextMenuInGallery)) {
			return buildChild(inContextMenu: false);
		}
		return _buildContextMenu(context, buildChild);
	}

	Widget _buildExternal(BuildContext context, Size? size) {
		return ExtendedImageSlidePageHandler(
			heroBuilderForSlidingPage: controller.isPrimary ? _heroBuilder : null,
			child: GestureDetector(
				onTap: onTap,
				child: SizedBox.fromSize(
					size: size,
					child: Stack(
						children: [
							AttachmentThumbnail(
								attachment: attachment,
								width: double.infinity,
								height: double.infinity,
								rotate90DegreesClockwise: _rotate90DegreesClockwise,
								gaplessPlayback: true,
								revealSpoilers: true,
								site: controller.site,
								mayObscure: false
							),
							Center(
								child: ErrorMessageCard(
									'${attachment.type.noun.toUpperCase()}s not viewable in-app',
									remedies: {
										'Open externally': () => shareOne(
											context: context,
											text: controller.goodImagePublicSource.toString(),
											type: 'text',
											sharePositionOrigin: null
										)
									}
								)
							)
						]
					)
				)
			)
		);
	}

	Widget _buildBrowser(BuildContext context, Size? size) {
		final isExternalUrl = attachment.shouldOpenExternally && !controller._forceBrowserForExternalUrl;
		return ExtendedImageSlidePageHandler(
			heroBuilderForSlidingPage: controller.isPrimary ? _heroBuilder : null,
			child: GestureDetector(
				onTap: onTap,
				child: SizedBox.fromSize(
					size: size,
					child: isExternalUrl ? Stack(
						alignment: Alignment.center,
						children: [
							AttachmentThumbnail(
								attachment: attachment,
								width: double.infinity,
								height: double.infinity,
								rotate90DegreesClockwise: _rotate90DegreesClockwise,
								gaplessPlayback: true,
								revealSpoilers: true,
								site: controller.site,
								mayObscure: false
							),
							Container(
								padding: const EdgeInsets.all(16),
								decoration: BoxDecoration(
									color: ChanceTheme.primaryColorOf(context),
									borderRadius: const BorderRadius.all(Radius.circular(8))
								),
								child: IntrinsicWidth(
									child: Column(
										mainAxisSize: MainAxisSize.min,
										crossAxisAlignment: CrossAxisAlignment.stretch,
										children: [
											Icon(Icons.launch_rounded, color: ChanceTheme.backgroundColorOf(context)),
											const SizedBox(height: 8),
											Flexible(
												child: Text(
													'Link to ${Uri.parse(attachment.url).host}',
													style: TextStyle(color: ChanceTheme.backgroundColorOf(context)),
													textAlign: TextAlign.center,
													overflow: TextOverflow.fade
												)
											),
											const SizedBox(height: 8),
											CupertinoButton(
												color: ChanceTheme.backgroundColorOf(context),
												onPressed: () async {
													final url = Uri.parse(attachment.url);
													if (!await launchUrl(url, mode: LaunchMode.externalNonBrowserApplication)) {
														await launchUrlExternally(url);
													}
												},
												child: Text('Open', style: TextStyle(
													color: ChanceTheme.primaryColorOf(context)
												), textAlign: TextAlign.center)
											),
											const SizedBox(height: 8),
											CupertinoButton(
												color: ChanceTheme.backgroundColorOf(context),
												onPressed: controller._doForceBrowserForExternalUrl,
												child: Text('View in-app', style: TextStyle(
													color: ChanceTheme.primaryColorOf(context)
												), textAlign: TextAlign.center)
											)
										]
									)
								)
							)
						]
					) : CooperativeInAppBrowser(
						initialUrlRequest: URLRequest(url: WebUri.uri(Uri.parse(controller.attachment.url)))
					)
				)
			)
		);
	}

	@override
	Widget build(BuildContext context) {
		return FirstBuildDetector(
			identifier: _tag,
			builder: (context, passedFirstBuild) {
				return LayoutBuilder(
					builder: (context, constraints) {
						Size? targetSize;
						if (!fill && attachment.width != null && attachment.height != null && constraints.hasBoundedHeight && constraints.hasBoundedWidth) {
							targetSize = applyBoxFit(BoxFit.scaleDown, Size(attachment.width!.toDouble(), attachment.height!.toDouble()), layoutInsets.deflateSize(constraints.biggest)).destination;
						}
						if (attachment.type == AttachmentType.image && (attachment.soundSource == null || controller._soundSourceFailed)) {
							return _buildImage(context, targetSize, passedFirstBuild);
						}
						else if (attachment.type == AttachmentType.pdf || attachment.type == AttachmentType.swf) {
							return Padding(
								padding: layoutInsets,
								child: _buildExternal(context, targetSize)
							);
						}
						else if (attachment.type == AttachmentType.url) {
							return _buildBrowser(context, targetSize);
						}
						else {
							return _buildVideo(context, targetSize);
						}
					}
				);
			}
		);
	}
}
